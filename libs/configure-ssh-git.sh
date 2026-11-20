#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2025 Digg - Agency for Digital Government
#
# SPDX-License-Identifier: MIT

if [[ -z "${DEVBASE_ROOT:-}" ]]; then
  echo "ERROR: DEVBASE_ROOT not set. This script must be sourced from setup.sh" >&2
  return 1
fi

source "${DEVBASE_ROOT}/libs/git-config.sh"

# Brief: Initialize host trust once, including both organization seed locations
setup_ssh_known_hosts() (
  local target_file="${HOME}/.ssh/known_hosts"
  local -a sources=("${DEVBASE_FILES:-${DEVBASE_ROOT}/devbase_files}/ssh/known_hosts")
  [[ -n "${_DEVBASE_CUSTOM_TEMPLATES:-}" && -f "${_DEVBASE_CUSTOM_TEMPLATES}/known_hosts.append" ]] && sources+=("${_DEVBASE_CUSTOM_TEMPLATES}/known_hosts.append")
  [[ -n "${_DEVBASE_CUSTOM_SSH:-}" && -f "${_DEVBASE_CUSTOM_SSH}/known_hosts.append" ]] && sources+=("${_DEVBASE_CUSTOM_SSH}/known_hosts.append")
  if [[ -e "$target_file" || -L "$target_file" ]]; then
    if [[ ${#sources[@]} -gt 1 ]]; then
      show_progress info "Preserving SSH known_hosts; review organization host-key changes manually"
    fi
    return 0
  fi

  local candidate source_file
  candidate=$(mktemp "${HOME}/.ssh/.known_hosts.XXXXXX") || return 1
  trap 'rm -f -- "$candidate"' EXIT
  for source_file in "${sources[@]}"; do
    [[ -f "$source_file" ]] || continue
    cat "$source_file" >>"$candidate" || return 1
    printf '\n' >>"$candidate" || return 1
  done
  install_file_if_missing "$candidate" "$target_file"
)

# Brief: Setup SSH config includes (user.config and custom.config)
# Params: None
# Uses: _DEVBASE_CUSTOM_SSH (global, optional), HOME, XDG_CONFIG_HOME (globals)
# Returns: 0 on success, 1 if HOME or XDG_CONFIG_HOME is not set
# Side-effects: Creates ~/.ssh and XDG ssh config dir, sets permissions 700/600
setup_ssh_config_includes() {
  validate_var_set "HOME" || return 1
  validate_var_set "XDG_CONFIG_HOME" || return 1

  local ssh_config_dir="${XDG_CONFIG_HOME}/ssh"
  mkdir -p "${HOME}/.ssh" "$ssh_config_dir" || return 1
  chmod 700 "${HOME}/.ssh" "$ssh_config_dir" || return 1
  setup_ssh_known_hosts || return 1

  if validate_custom_dir "_DEVBASE_CUSTOM_SSH" "Custom SSH directory"; then
    require_env _DEVBASE_CUSTOM_SSH || return 1
    for file in "${_DEVBASE_CUSTOM_SSH}"/*; do
      [[ -f "$file" ]] || continue

      local filename
      filename=$(basename "$file")

      case "$filename" in
      README.md | README*)
        continue
        ;;
      user.config)
        # Organization defaults may seed a personal config, never replace one.
        install_file_if_missing "$file" "${ssh_config_dir}/user.config" || return 1
        ;;
      *.config)
        cp "$file" "${ssh_config_dir}/${filename}" || return 1
        chmod 600 "${ssh_config_dir}/${filename}" || return 1
        ;;
      known_hosts.append)
        # Both organization locations were included during first initialization.
        continue
        ;;
      *.append)
        local target_name="${filename%.append}"
        local target_file="${HOME}/.ssh/${target_name}"
        touch "$target_file"

        # Note: 'read' returns non-zero at EOF even if it read data, so we check
        # for content with '|| [[ -n "$line" ]]' to handle files without trailing newline
        while IFS= read -r line || [[ -n "$line" ]]; do
          if [[ -n "$line" ]] && ! grep -qF "$line" "$target_file" 2>/dev/null; then
            printf '%s\n' "$line" >>"$target_file"
          fi
        done <"$file"
        ;;
      *.pub | *.pem | id_* | identity)
        # Allowlisted: public keys, PEM keys, standard OpenSSH key files (incl. legacy 'identity')
        cp "$file" "${HOME}/.ssh/${filename}"
        chmod 600 "${HOME}/.ssh/${filename}"
        ;;
      *)
        # Blocklist is inherently incomplete (e.g. authorized_keys2, environment,
        # rc all have special SSH meaning). Skip anything not in the allowlist.
        show_progress warning "Skipping unrecognised SSH file from custom dir (not in allowlist): $filename"
        ;;
      esac
    done
  fi

  # Personal config is initialized here, not deployed with managed dotfiles.
  install_file_if_missing "${DEVBASE_FILES:-${DEVBASE_ROOT}/devbase_files}/ssh/user.config" "${ssh_config_dir}/user.config"
}

# Brief: Configure SSH keys and config
# Params: None
# Uses: DEVBASE_SSH_KEY_ACTION, DEVBASE_SSH_PASSPHRASE, DEVBASE_GIT_EMAIL,
#       HOME, XDG_CONFIG_HOME, DEVBASE_SSH_KEY_TYPE, DEVBASE_SSH_KEY_NAME (globals)
# Modifies: DEVBASE_NEW_SSH_KEY (exported if key generated)
# Returns: 0 on success, 1 if required variables are not set
# Side-effects: Generates SSH keys, enables ssh-agent service
configure_ssh() {
  validate_var_set "HOME" || return 1
  validate_var_set "XDG_CONFIG_HOME" || return 1
  validate_var_set "DEVBASE_SSH_KEY_TYPE" || return 1
  validate_var_set "DEVBASE_SSH_KEY_NAME" || return 1

  local ssh_key_path="${HOME}/.ssh/${DEVBASE_SSH_KEY_NAME}"

  # Always set up SSH config includes (known_hosts, custom configs, etc.)
  # This must happen regardless of key generation action
  setup_ssh_config_includes || return 1

  if [[ -f "${HOME}/.ssh/config" ]]; then
    chmod 600 "${HOME}/.ssh/config"
  else
    show_progress warning "SSH config not found - template may not have been copied from dot/.ssh/config"
  fi

  # Handle key generation based on action
  if [[ "$DEVBASE_SSH_KEY_ACTION" == "new" ]]; then
    validate_var_set "DEVBASE_GIT_EMAIL" || return 1
    show_progress info "Configuring SSH..."

    if [[ -f "$ssh_key_path" ]]; then
      local backup_name="${ssh_key_path}.backup.$(date +%Y%m%d_%H%M%S)"
      mv "$ssh_key_path" "$backup_name" || die "Failed to backup SSH key: $ssh_key_path"
      if [[ -f "${ssh_key_path}.pub" ]]; then
        mv "${ssh_key_path}.pub" "${backup_name}.pub" || die "Failed to backup SSH public key"
      fi
    fi

    local passphrase="${DEVBASE_SSH_PASSPHRASE:-}"
    case "${DEVBASE_SSH_KEY_TYPE}" in
    ecdsa)
      ssh-keygen -t ecdsa -b 521 -C "${DEVBASE_GIT_EMAIL}" -f "$ssh_key_path" -N "$passphrase" -q
      ;;
    ed25519 | ed25519-sk | ecdsa-sk)
      ssh-keygen -t "${DEVBASE_SSH_KEY_TYPE}" -C "${DEVBASE_GIT_EMAIL}" -f "$ssh_key_path" -N "$passphrase" -q
      ;;
    *)
      show_progress error "Unknown SSH key type '${DEVBASE_SSH_KEY_TYPE}'"
      show_progress info "Supported types: ed25519, ecdsa, ed25519-sk, ecdsa-sk"
      return 1
      ;;
    esac

    export DEVBASE_NEW_SSH_KEY="${ssh_key_path}.pub"

    # Enable ssh-agent service if available
    local agent_enabled=false
    if [[ -f "${XDG_CONFIG_HOME}/systemd/user/ssh-agent.service" ]]; then
      enable_user_service "ssh-agent.service" &>/dev/null && agent_enabled=true
    fi

    local msg="SSH configured (${DEVBASE_SSH_KEY_TYPE^^} key at ${ssh_key_path}"
    [[ -n "$passphrase" ]] && msg="${msg}, passphrase protected"
    [[ "$agent_enabled" == true ]] && msg="${msg}, agent enabled"
    show_progress success "${msg})"
  fi

  return 0
}

# Brief: Configure Git user name and email
# Params: None
# Uses: DEVBASE_GIT_AUTHOR, DEVBASE_GIT_EMAIL, USER, hostname (globals)
# Returns: Echoes "true" if configured, "existing" if unchanged
# Side-effects: Sets global git config
configure_git_user() {
  validate_var_set "USER" || return 1

  local existing_name
  existing_name=$(devbase_git_config --get user.name 2>/dev/null) || existing_name=''
  local existing_email
  existing_email=$(devbase_git_config --get user.email 2>/dev/null) || existing_email=''

  # DEVBASE_GIT_AUTHOR and DEVBASE_GIT_EMAIL are always set from GIT_NAME/GIT_EMAIL
  # (which have defaults in setup.sh IMPORT section)
  if [[ "${DEVBASE_GIT_AUTHOR}" != "$existing_name" ]] || [[ "${DEVBASE_GIT_EMAIL}" != "$existing_email" ]]; then
    devbase_git_config user.name "${DEVBASE_GIT_AUTHOR}" || return 1
    devbase_git_config user.email "${DEVBASE_GIT_EMAIL}" || return 1
    echo "true"
  else
    echo "existing"
  fi
}

# Brief: Configure Git to use proxy for HTTP(S) operations
# Params: None
# Uses: DEVBASE_PROXY_HOST, DEVBASE_PROXY_PORT, DEVBASE_NO_PROXY_DOMAINS (globals)
# Returns: 0 if configured, 1 if no proxy set
# Side-effects: Sets global git config for proxy
configure_git_proxy() {
  [[ -z "${DEVBASE_PROXY_HOST:-}" || -z "${DEVBASE_PROXY_PORT:-}" ]] && return 1

  local proxy_url="http://${DEVBASE_PROXY_HOST}:${DEVBASE_PROXY_PORT}"

  devbase_git_config --replace-all http.proxy "$proxy_url" || return 1
  devbase_git_config --replace-all https.proxy "$proxy_url" || return 1

  if [[ -n "${DEVBASE_NO_PROXY_DOMAINS:-}" ]]; then
    IFS=',' read -ra NO_PROXY_ARRAY <<<"${DEVBASE_NO_PROXY_DOMAINS}"
    for domain in "${NO_PROXY_ARRAY[@]}"; do
      # Trim leading and trailing whitespace
      domain="${domain#"${domain%%[![:space:]]*}"}"
      domain="${domain%"${domain##*[![:space:]]}"}"
      [[ -z "$domain" ]] && continue

      # Convert .domain.com to *.domain.com for git config
      if [[ "$domain" == .* ]] && [[ "$domain" != *"*"* ]]; then
        domain="*${domain}"
      fi

      # Set empty proxy for this domain pattern
      devbase_git_config "http.https://${domain}/.proxy" "" || return 1
    done
  fi

  return 0
}

# Brief: Configure Git commit signing with SSH key
# Params: None
# Uses: DEVBASE_GIT_EMAIL, HOME (globals)
# Returns: 0 if configured, 1 if SSH key doesn't exist
# Side-effects: Sets global git config, creates/updates allowed_signers file
configure_git_signing() {
  validate_var_set "HOME" || return 1
  validate_var_set "DEVBASE_GIT_EMAIL" || return 1
  validate_var_set "DEVBASE_SSH_KEY_NAME" || return 1

  local git_signing_key="${HOME}/.ssh/${DEVBASE_SSH_KEY_NAME}.pub"

  [[ ! -f "$git_signing_key" ]] && return 1

  devbase_git_config gpg.format ssh || return 1
  devbase_git_config user.signingkey "$git_signing_key" || return 1

  local allowed_signers="${XDG_CONFIG_HOME:-$HOME/.config}/ssh/allowed_signers"
  mkdir -p "$(dirname "$allowed_signers")"

  local git_pub_signingkey
  git_pub_signingkey=$(cat "$git_signing_key")

  # Create file with header if it doesn't exist
  if [[ ! -f "$allowed_signers" ]]; then
    cat >"$allowed_signers" <<'EOF'
# SSH allowed signers for Git commit verification
# Add trusted signers: email ssh-key-type key-data [comment]
EOF
  fi

  # Append key if not already in allowed_signers
  if ! grep -qF "$git_pub_signingkey" "$allowed_signers"; then
    echo "${DEVBASE_GIT_EMAIL} ${git_pub_signingkey}" >>"$allowed_signers"
  fi

  devbase_git_config gpg.ssh.allowedSignersFile "$allowed_signers" || return 1

  return 0
}

# Brief: Match the signing requirement to the signing key that is available
# Params: $1 - "true" when configure_git_signing set up a DevBase key
# Uses: show_progress (function)
# Returns: 0 always
# Side-effects: Writes or removes the managed commit/tag signing defaults
configure_git_signing_policy() {
  local signing_configured="$1"

  if [[ "$signing_configured" == true ]]; then
    # Undo only a `false` that an earlier keyless run wrote; a user's own
    # opt-out has no marker and stays.
    local git_dir="${XDG_CONFIG_HOME:-$HOME/.config}/git" config
    for config in "$git_dir/"{devbase.conf,config,.gitconfig}; do
      [[ -f "$config" && ! -L "$config" ]] || continue
      [[ "$(git config --file "$config" --no-includes --get devbase.signingDisabled)" == true ]] || continue
      if [[ "$config" == "$git_dir/devbase.conf" ]]; then
        devbase_git_config commit.gpgsign true || return 1
        devbase_git_config tag.gpgsign true || return 1
      else
        remove_git_config_value "$config" commit.gpgsign false || return 1
        remove_git_config_value "$config" tag.gpgsign false || return 1
      fi
      remove_git_config_value "$config" devbase.signingDisabled true || return 1
    done
    return 0
  fi

  # A personal signing key that still exists satisfies the template's requirement.
  local key
  key=$(git config --global --includes --get user.signingkey 2>/dev/null)
  if [[ "$key" == key::* ]] || { [[ -n "$key" ]] && [[ -f "${key/#\~/$HOME}" ]]; }; then
    return 0
  fi

  # The shipped template turns signing on; with no key every commit would fail.
  devbase_git_config commit.gpgsign false || return 1
  devbase_git_config tag.gpgsign false || return 1
  devbase_git_config devbase.signingDisabled true || return 1
  show_progress warning "Commit signing disabled: no signing key configured (set user.signingkey and commit.gpgsign=true, or rerun setup with an SSH key)"
  return 0
}

# Brief: Configure Git (user, proxy, signing)
# Params: None
# Uses: HOME (global)
# Returns: 0 always
# Side-effects: Calls configure_git_user, configure_git_proxy, configure_git_signing, configure_git_signing_policy
configure_git() {
  validate_var_set "HOME" || return 1

  show_progress info "Configuring Git..."

  configure_git_includes || return 1

  local user_status
  user_status=$(configure_git_user) || return 1

  local proxy_configured=false
  configure_git_proxy && proxy_configured=true

  local signing_configured=false
  configure_git_signing && signing_configured=true
  configure_git_signing_policy "$signing_configured" || return 1

  local msg="Git configured ("
  local details=()
  [[ "$user_status" == "true" ]] && details+=("user: ${DEVBASE_GIT_EMAIL}")
  [[ "$proxy_configured" == true ]] && details+=("proxy: enabled")
  if [[ "$signing_configured" == true ]]; then
    details+=("SSH signing: enabled")
  elif [[ "$(git config --global --includes --get commit.gpgsign 2>/dev/null)" == "false" ]]; then
    details+=("signing: disabled, no key")
  fi

  local joined=""
  local detail
  for detail in "${details[@]}"; do
    [[ -n "$joined" ]] && joined+=", "
    joined+="$detail"
  done
  msg="${msg}${joined})"

  show_progress success "$msg"
  return 0
}
