#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2025 Digg - Agency for Digital Government
#
# SPDX-License-Identifier: MIT

if [[ -z "${DEVBASE_ROOT:-}" ]]; then
  echo "ERROR: DEVBASE_ROOT not set. This script must be sourced from setup.sh" >&2
  return 1
fi

source "${DEVBASE_ROOT}/libs/install-context.sh"
source "${DEVBASE_ROOT}/libs/git-config.sh"

# Brief: Install custom certificates and collect Git trust domains
# Params: None
# Uses: _DEVBASE_CUSTOM_CERTS (global, optional), validate_custom_dir (function)
# Returns: 0 always
# Side-effects: Copies certs to system, updates trust store, configures Git
install_certificates() {
  _DEVBASE_GIT_CERT_DOMAINS=()
  validate_custom_dir "_DEVBASE_CUSTOM_CERTS" "Custom certificates directory" || return 0
  require_env _DEVBASE_CUSTOM_CERTS || return 1

  local cert_src="${_DEVBASE_CUSTOM_CERTS}"

  local cert_files=()
  while IFS= read -r -d '' cert; do
    cert_files+=("$cert")
  done < <(find "${cert_src}" -maxdepth 1 -name "*.crt" -type f -print0 2>/dev/null)

  local cert_count=${#cert_files[@]}
  [[ $cert_count -eq 0 ]] && return 0

  show_progress info "Found $cert_count certificate(s) in custom config"

  local valid_certs=()
  local skipped=0
  local invalid_certs=()
  for cert in "${cert_files[@]}"; do
    if ! openssl x509 -in "$cert" -noout 2>/dev/null; then
      skipped=$((skipped + 1))
      invalid_certs+=("$(basename "$cert")")
      continue
    fi
    valid_certs+=("$cert")
  done

  if [[ ${#valid_certs[@]} -eq 0 ]]; then
    if [[ ${#invalid_certs[@]} -gt 0 ]]; then
      add_install_warning "Invalid certificates skipped: ${invalid_certs[*]}"
    fi
    add_install_warning "No valid certificates to install"
    return 0
  fi

  if ! sudo -n true 2>/dev/null; then
    show_progress info "Sudo access required to install certificates"
    if ! sudo -v; then
      show_progress error "Sudo access denied - cannot install certificates"
      return 1
    fi
  fi

  local newly_installed=0
  local already_exists=0
  local updated=0
  local skipped=$skipped

  for cert in "${valid_certs[@]}"; do

    local cert_name
    cert_name=$(basename "$cert")
    local cert_basename="${cert_name%.crt}"
    local target_cert="/usr/local/share/ca-certificates/${cert_name}"

    # Check if certificate already exists and compare
    if [[ -f "$target_cert" ]]; then
      if cmp -s "$cert" "$target_cert"; then
        already_exists=$((already_exists + 1))
        [[ "$DEVBASE_DEBUG" == "1" ]] && echo "    Already installed: $cert_name"
      else
        sudo cp "$cert" "$target_cert"
        updated=$((updated + 1))
        [[ "$DEVBASE_DEBUG" == "1" ]] && echo "    Updated: $cert_name"
      fi
    else
      sudo cp "$cert" "$target_cert"
      newly_installed=$((newly_installed + 1))
      [[ "$DEVBASE_DEBUG" == "1" ]] && echo "    Newly installed: $cert_name"
    fi

    # Configure Git for this certificate's domain
    local cert_domain=""
    cert_domain=$(openssl x509 -in "$cert" -noout -subject 2>/dev/null |
      grep -oP 'CN\s*=\s*\K[^\s,]+' | head -1 || true)

    if [[ -z "$cert_domain" ]] && [[ "$cert_basename" =~ \. ]]; then
      cert_domain="$cert_basename"
    fi

    [[ "$cert_domain" == *.* ]] && _DEVBASE_GIT_CERT_DOMAINS+=("$cert_domain")
  done

  # Only update system certificates if there were changes
  if [[ $newly_installed -gt 0 ]] || [[ $updated -gt 0 ]]; then
    show_progress info "Updating system trust store..."
    update_system_certificates

    # Build status message based on what happened
    local msg=""
    if [[ $newly_installed -gt 0 ]]; then
      msg="Installed $newly_installed new certificate(s)"
    fi
    if [[ $updated -gt 0 ]]; then
      [[ -n "$msg" ]] && msg="${msg}, updated $updated" || msg="Updated $updated certificate(s)"
    fi
    if [[ $already_exists -gt 0 ]]; then
      [[ -n "$msg" ]] && msg="${msg}, $already_exists unchanged" || msg="$already_exists unchanged"
    fi
    [[ $skipped -gt 0 ]] && msg="${msg} ($skipped invalid skipped)"

    show_progress success "$msg"
  elif [[ $already_exists -gt 0 ]]; then
    show_progress success "All $already_exists certificate(s) already installed (no changes needed)"
  else
    add_install_warning "No valid certificates to install"
  fi
}

# Brief: Configure Git to trust certificate for specific domain
# Params: $1 - cert_domain
# Returns: 0 on success, 1 if invalid domain
# Side-effects: Sets Git global config for domain
configure_git_certificate() {
  local cert_domain="$1"

  validate_not_empty "$cert_domain" "certificate domain" || return 1
  [[ ! "$cert_domain" =~ \. ]] && return 1

  devbase_git_config "http.https://${cert_domain}/.sslCAInfo" /etc/ssl/certs/ca-certificates.crt || return 1

  if [[ "$cert_domain" =~ ^[^.]+\.(.+)$ ]]; then
    local base_domain="${BASH_REMATCH[1]}"
    devbase_git_config "http.https://*.${base_domain}/.sslCAInfo" /etc/ssl/certs/ca-certificates.crt || return 1
  fi

  return 0
}

configure_git_certificates() {
  local domain
  for domain in ${_DEVBASE_GIT_CERT_DOMAINS[@]+"${_DEVBASE_GIT_CERT_DOMAINS[@]}"}; do
    configure_git_certificate "$domain" || return 1
  done
}

# Brief: Update system certificate trust store
# Params: None
# Returns: 0 always
# Side-effects: Rebuilds system cert bundle, configures snap certs
update_system_certificates() {
  if [[ "$DEVBASE_DEBUG" == "1" ]]; then
    sudo update-ca-certificates 2>&1 | sed 's/^/    /'
  else
    # Capture the summary line from update-ca-certificates
    local result
    result=$(sudo update-ca-certificates 2>&1)
    local added=$(echo "$result" | grep -oP '\d+(?= added)' || echo "0")
    local removed=$(echo "$result" | grep -oP '\d+(?= removed)' || echo "0")

    if [[ "$added" != "0" ]] || [[ "$removed" != "0" ]]; then
      show_progress info "System trust store: $added added, $removed removed"
    fi
  fi

  # Configure snap certificates if function is available
  # (install-snap.sh may not be loaded in all contexts, e.g., tests)
  if declare -f configure_snap_certificates &>/dev/null; then
    configure_snap_certificates
  fi

  return 0
}
