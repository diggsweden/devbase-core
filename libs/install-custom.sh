#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2025 Digg - Agency for Digital Government
#
# SPDX-License-Identifier: MIT
# shellcheck disable=SC2153 # DEVBASE_ROOT and DEVBASE_DOT are set in setup.sh before this file is sourced

source "${DEVBASE_ROOT}/libs/defaults.sh"
source "${DEVBASE_ROOT}/libs/install-context.sh"
source "${DEVBASE_ROOT}/libs/font-registry.sh"

# Global: Cached tool versions from packages.yaml (populated by _setup_custom_parser)
declare -gA TOOL_VERSIONS 2>/dev/null || true

# Global: Package format (deb or rpm) - set by _setup_custom_parser
_CUSTOM_PKG_FORMAT=""

# Brief: Get the package format for current distro (deb or rpm)
# Returns: deb or rpm
_get_custom_pkg_format() {
  if [[ -n "$_CUSTOM_PKG_FORMAT" ]]; then
    printf '%s' "$_CUSTOM_PKG_FORMAT"
    return
  fi

  declare -f get_pkg_format &>/dev/null || source "${DEVBASE_ROOT:?}/libs/distro.sh"
  _CUSTOM_PKG_FORMAT=$(get_pkg_format)
  printf '%s' "$_CUSTOM_PKG_FORMAT"
}

# Brief: Install a package based on format (deb or rpm)
# Params: $1 - package file path
# Returns: 0 on success, 1 on failure
_install_pkg_file() {
  local pkg_file="$1"
  local pkg_format
  pkg_format=$(_get_custom_pkg_format)

  if [[ ! -f "$pkg_file" ]]; then
    show_progress error "Package file not found: $pkg_file"
    return 1
  fi

  if [[ "$pkg_format" == "deb" ]]; then
    if sudo dpkg -i "$pkg_file"; then
      return 0
    fi
    add_install_warning "Package installation failed - trying to fix dependencies"
    if ! sudo apt-get install -f -y -q; then
      add_install_warning "Dependency fix also failed — package not installed"
      return 1
    fi
    return 0
  else
    # RPM installation (try dnf, then rpm directly)
    if sudo dnf install -y "$pkg_file" 2>/dev/null ||
      sudo rpm -i "$pkg_file" 2>/dev/null; then
      return 0
    else
      add_install_warning "RPM installation failed"
      return 1
    fi
  fi
}

# Brief: Set up parser and load tool versions into TOOL_VERSIONS array
# Uses: DEVBASE_DOT, DEVBASE_LIBS, SELECTED_PACKS (globals)
# Returns: 0 on success
# Side-effects: Sources parse-packages.sh, populates TOOL_VERSIONS
_setup_custom_parser() {
  require_env DEVBASE_DOT DEVBASE_LIBS || return 1

  # Set up package configuration
  export PACKAGES_YAML="${DEVBASE_DOT}/.config/devbase/packages.yaml"
  export SELECTED_PACKS="${DEVBASE_SELECTED_PACKS:-$(get_default_packs)}"

  # Check for custom packages override
  if [[ -n "${_DEVBASE_CUSTOM_PACKAGES:-}" ]]; then
    require_env _DEVBASE_CUSTOM_PACKAGES || return 1
    if [[ -f "${_DEVBASE_CUSTOM_PACKAGES}/packages-custom.yaml" ]]; then
      export PACKAGES_CUSTOM_YAML="${_DEVBASE_CUSTOM_PACKAGES}/packages-custom.yaml"
    fi
  fi

  # Source parser if not already loaded
  if ! declare -f get_custom_packages &>/dev/null; then
    # shellcheck source=parse-packages.sh
    source "${DEVBASE_LIBS}/parse-packages.sh" || die "Failed to load package parser"
  fi

  # Populate TOOL_VERSIONS array from packages.yaml
  # Format: "tool|version|installer|tags"
  TOOL_VERSIONS=()
  _MERGED_YAML=""
  local packages
  packages=$(get_custom_packages) || return 1
  local tool version _installer _tags
  while IFS='|' read -r tool version _installer _tags; do
    [[ -z "$tool" || -z "$version" ]] && continue
    TOOL_VERSIONS[$tool]="$version"
  done <<<"$packages"

  return 0
}

# Brief: Fetch VS Code package SHA256 checksum from official API
# Params: $1 - version (e.g. "1.85.1"), $2 - platform (default: "linux-deb-x64")
# Uses: command_exists, validate_not_empty (functions)
# Returns: 0 with checksum on stdout if found, 1 if jq missing or checksum not found
# Side-effects: Makes curl request to update.code.visualstudio.com
get_vscode_checksum() {
  local version="$1"
  local platform="${2:-linux-deb-x64}"

  validate_not_empty "$version" "VS Code version" || return 1

  if ! command_exists jq; then
    return 1
  fi

  # The /sha index only lists current releases; use versioned metadata for pins.
  local sha_api="${DEVBASE_URL_VSCODE_SHA_API}/${version}/${platform}/stable"
  local checksum
  if ! checksum=$(retry_command curl -fsSL --connect-timeout 10 --max-time 30 "$sha_api" |
    jq -er --arg ver "$version" \
      'select(.productVersion == $ver) | .sha256hash | select(type == "string") | select(test("^[0-9a-fA-F]{64}$"))'); then
    return 1
  fi

  printf '%s\n' "$checksum"
}

# Brief: Fetch OpenShift CLI package SHA256 checksum from official mirror
# Params: $1 - version (e.g. "4.15.33")
# Uses: validate_not_empty (function)
# Returns: 0 with checksum on stdout if found, 1 if not found
# Side-effects: Makes curl request to mirror.openshift.com
get_oc_checksum() {
  local version="$1"

  validate_not_empty "$version" "OpenShift version" || return 1

  local checksum_url="${DEVBASE_URL_OCP_MIRROR}/${version}/sha256sum.txt"
  local checksum
  local filename="openshift-client-linux-${version}.tar.gz"

  if checksum=$(retry_command get_checksum_from_manifest "$checksum_url" "$filename" "30"); then
    if [[ -n "$checksum" ]]; then
      echo "$checksum"
      return 0
    fi
  fi

  return 1
}

# Brief: Initialize LazyVim only when no Neovim configuration exists
# Params: None
# Uses: XDG_CONFIG_HOME, DEVBASE_INSTALL_LAZYVIM, DEVBASE_THEME, DEVBASE_DOT, TOOL_VERSIONS, validate_var_set, show_progress, envsubst_preserve_undefined, safe_rm_rf (globals/functions)
# Returns: 0 on success/skip, 1 on failure
# Side-effects: Stages a configured starter and publishes it without replacing existing paths
install_lazyvim() (
  if [[ "${DEVBASE_INSTALL_LAZYVIM:-}" != "true" ]]; then
    show_progress info "LazyVim installation skipped by user preference"
    return 0
  fi

  validate_var_set "XDG_CONFIG_HOME" || return 1
  local nvim_config="${XDG_CONFIG_HOME}/nvim"
  # Even an empty directory, a file, or a dangling symlink belongs to the user.
  if [[ -e "$nvim_config" || -L "$nvim_config" ]]; then
    show_progress info "Existing nvim configuration preserved; skipping LazyVim initialization"
    return 0
  fi

  validate_var_set "DEVBASE_THEME" || return 1
  validate_var_set "DEVBASE_DOT" || return 1

  if ! command -v git &>/dev/null; then
    show_progress error "git not found, cannot install LazyVim"
    return 1
  fi

  # A private sibling keeps publication on the same filesystem. The subshell's
  # EXIT trap cleans only our staging directory and leaves caller traps intact.
  mkdir -p -- "$XDG_CONFIG_HOME" || return 1
  local staging_dir
  staging_dir=$(mktemp -d "${XDG_CONFIG_HOME}/.nvim.XXXXXX") || return 1
  trap 'safe_rm_rf "$XDG_CONFIG_HOME" "$staging_dir" || exit 1' EXIT
  local staged_config="${staging_dir}/nvim"
  local lazyvim_version="${TOOL_VERSIONS[lazyvim]:-main}"

  show_progress info "Cloning LazyVim starter (version: $lazyvim_version)..."
  local git_output
  if ! git_output=$(git clone --quiet "$DEVBASE_URL_LAZYVIM_STARTER" "$staged_config" 2>&1); then
    show_progress error "Failed to clone LazyVim starter"
    if [[ -n "$git_output" ]]; then
      show_progress info "Error details: $git_output"
    fi
    return 1
  fi

  # A failed pin must never publish the default branch instead.
  if [[ "$lazyvim_version" != "main" ]]; then
    if ! git -C "$staged_config" checkout --quiet "$lazyvim_version"; then
      show_progress error "Failed to checkout LazyVim starter $lazyvim_version"
      return 1
    fi
  fi
  safe_rm_rf "$staged_config" "$staged_config/.git" || return 1

  # devbase-theme owns the colorscheme spec; render the same file it writes
  # later so a theme switch never changes the file's shape.
  local theme_functions="${DEVBASE_DOT}/.config/fish/functions/devbase-theme.fish"
  local colorscheme_target="$staged_config/lua/plugins/colorscheme.lua"

  mkdir -p -- "$staged_config/lua/plugins" || return 1
  # Even with --no-config fish creates its own config and data directories;
  # keep them inside the staging directory so nothing else is touched.
  # shellcheck disable=SC2016 # Fish expands argv, not the calling Bash shell.
  if ! XDG_CONFIG_HOME="$staging_dir" XDG_DATA_HOME="$staging_dir" \
    fish --no-config -c 'source $argv[1]; and __devbase_theme_nvim_colorscheme_lua $argv[2]' \
    "$theme_functions" "$DEVBASE_THEME" >"$colorscheme_target" || [[ ! -s "$colorscheme_target" ]]; then
    show_progress error "Failed to configure LazyVim colorscheme"
    return 1
  fi

  # Copy treesitter config to prevent compilation issues in VSCode
  local treesitter_source="${DEVBASE_DOT}/.config/nvim/lua/plugins/treesitter.lua"
  local treesitter_target="$staged_config/lua/plugins/treesitter.lua"

  if ! cp -- "$treesitter_source" "$treesitter_target"; then
    show_progress error "Failed to configure LazyVim treesitter"
    return 1
  fi

  # GNU mv -T treats the target as a path, and -n never replaces a race-created
  # target. Skip exit codes vary by coreutils version; inspect the paths too.
  local publish_status=0
  mv -T -n -- "$staged_config" "$nvim_config" || publish_status=$?
  if [[ -d "$staged_config" && (-e "$nvim_config" || -L "$nvim_config") ]]; then
    show_progress info "Existing nvim configuration preserved; skipping LazyVim initialization"
    return 0
  fi
  if [[ "$publish_status" -ne 0 || -d "$staged_config" ]]; then
    show_progress error "Failed to publish LazyVim starter"
    return 1
  fi

  show_progress success "LazyVim starter installed ($lazyvim_version) with colorscheme (${DEVBASE_THEME}) and VSCode-compatible treesitter"
  return 0
)

# Brief: Install Oracle JDK Mission Control (JMC) for Java profiling
# Params: None
# Uses: _DEVBASE_TEMP, XDG_DATA_HOME, XDG_BIN_HOME, TOOL_VERSIONS, validate_var_set, command_exists, show_progress, retry_command, download_file, backup_if_exists (globals/functions)
# Returns: 0 always (prints warnings on failure)
# Side-effects: Downloads and extracts JMC, creates symlink in XDG_BIN_HOME
install_jmc() {
  validate_var_set "_DEVBASE_TEMP" || return 1
  validate_var_set "XDG_DATA_HOME" || return 1
  validate_var_set "XDG_BIN_HOME" || return 1

  if [[ -n "${TOOL_VERSIONS[jdk_mission_control]:-}" ]] && [[ "$DEVBASE_INSTALL_JMC" == "true" ]]; then
    if command_exists jmc; then
      show_progress success "JMC already installed"
      return 0
    else
      show_progress info "Installing JDK Mission Control..."
      local jmc_version="${TOOL_VERSIONS[jdk_mission_control]}"
      # JMC is available from Adoptium (Eclipse Temurin project)
      local jmc_url="${DEVBASE_URL_JMC_RELEASES}/${jmc_version}/org.openjdk.jmc-${jmc_version}-linux.gtk.x86_64.tar.gz"
      local jmc_tar="${_DEVBASE_TEMP}/jmc.tar.gz"

      if ! download_with_cache "$jmc_url" "$jmc_tar" "jmc-${jmc_version}.tar.gz" "JMC package"; then
        add_install_warning "JMC download failed - skipping"
        return 0
      fi

      if [[ -f "$jmc_tar" ]]; then
        tui_run_cmd "Extracting JMC" tar -C "${_DEVBASE_TEMP}" -xzf "$jmc_tar"
        backup_if_exists "${XDG_DATA_HOME}/JDK Mission Control" "jmc-old"

        # Adoptium archive extracts directly to "JDK Mission Control" directory
        local extracted_dir="${_DEVBASE_TEMP}/JDK Mission Control"
        if [[ -d "$extracted_dir" ]]; then
          mv -f "$extracted_dir" "${XDG_DATA_HOME}/"
        else
          add_install_warning "Unexpected JMC archive structure - skipping"
          return 0
        fi
        ln -sf "${XDG_DATA_HOME}/JDK Mission Control/jmc" "${XDG_BIN_HOME}/jmc"

        # Create desktop file for application menu
        local jmc_install_dir="${XDG_DATA_HOME}/JDK Mission Control"
        local jmc_icon="${jmc_install_dir}/icon.xpm"

        # Fallback to generic Java icon if JMC icon not found
        if [[ ! -f "$jmc_icon" ]]; then
          jmc_icon="java"
        fi

        mkdir -p "${XDG_DATA_HOME}/applications"
        cat >"${XDG_DATA_HOME}/applications/jmc.desktop" <<DESKTOP_EOF
[Desktop Entry]
Version=1.0
Type=Application
Name=JDK Mission Control
GenericName=Java Profiler
Comment=Advanced Java profiling and diagnostics tool
Exec="${jmc_install_dir}/jmc"
Icon=${jmc_icon}
Categories=Development;Java;Profiler;Debugger;
Terminal=false
StartupNotify=true
StartupWMClass=jmc
DESKTOP_EOF

        show_progress success "JDK Mission Control installed"
      else
        add_install_warning "JMC download failed - skipping"
      fi
    fi
  fi
}

# Brief: Install OpenShift CLI (oc) and kubectl from official mirror
# Params: None
# Uses: _DEVBASE_TEMP, XDG_BIN_HOME, TOOL_VERSIONS, validate_var_set, command_exists, show_progress, retry_command, download_file (globals/functions)
# Returns: Non-zero on extraction, version validation or installation failure
# Side-effects: Downloads and extracts oc/kubectl to XDG_BIN_HOME
install_oc_kubectl() {
  validate_var_set "_DEVBASE_TEMP" || return 1
  validate_var_set "XDG_BIN_HOME" || return 1

  if [[ -z "${TOOL_VERSIONS[oc]:-}" ]]; then
    return 0
  fi

  show_progress info "Checking OpenShift CLI (oc) and kubectl bundle..."
  local oc_version="${TOOL_VERSIONS[oc]}"
  local oc_url="${DEVBASE_URL_OCP_MIRROR}/${oc_version}/openshift-client-linux.tar.gz"
  local oc_tar="${_DEVBASE_TEMP}/openshift-client.tar.gz"

  # Get expected checksum using helper function
  local expected_checksum=""
  if ! expected_checksum=$(get_oc_checksum "$oc_version"); then
    add_install_warning "Could not fetch OpenShift CLI checksum"
    expected_checksum=""
  fi

  # OpenShift mirror can be slow, use 60s timeout (default is 30s)
  if download_file "$oc_url" "$oc_tar" "" "$expected_checksum" "" "60"; then
    local bundle_dir
    bundle_dir=$(mktemp -d "${_DEVBASE_TEMP}/oc-bundle.XXXXXX") || return 1
    if ! tui_run_cmd "Extracting OpenShift CLI" tar -C "$bundle_dir" -xzf "$oc_tar"; then
      rm -rf "$bundle_dir"
      return 1
    fi
    local tool
    for tool in oc kubectl; do
      _install_oc_bundle_tool "$tool" "$bundle_dir/$tool" || {
        rm -rf "$bundle_dir"
        return 1
      }
    done
    rm -rf "$bundle_dir"
  else
    # Check if failure was due to checksum mismatch (security issue) vs download failure
    if [[ -n "$expected_checksum" ]] && [[ ! -f "$oc_tar" ]]; then
      show_progress error "OpenShift CLI download/verification FAILED - SECURITY RISK"
      add_install_warning "Possible causes: MITM attack, corrupted mirror, or network issue"
      add_install_warning "Skipping OpenShift CLI installation for safety"
    else
      add_install_warning "OpenShift CLI download failed - skipping"
    fi
  fi
}

# Compare the bundled clients independently: their version numbers differ.
# Client-only probes never connect to a configured cluster.
_install_oc_bundle_tool() {
  local tool="$1" candidate="$2" installed_version candidate_version
  if [[ ! -x "$candidate" ]]; then
    add_install_warning "$tool missing or not executable in OpenShift bundle"
    return 1
  fi
  candidate_version=$(_oc_client_version "$candidate") || {
    add_install_warning "Could not determine bundled $tool version"
    return 1
  }
  if command_exists "$tool"; then
    installed_version=$(_oc_client_version "$tool") || {
      add_install_warning "Could not determine installed $tool version; preserving it"
      return 0
    }
    if ! _oc_version_is_newer "$candidate_version" "$installed_version"; then
      show_progress success "$tool $installed_version already installed (bundle: $candidate_version)"
      return 0
    fi
  fi
  mv -f "$candidate" "${XDG_BIN_HOME}/$tool" || return 1
  chmod +x "${XDG_BIN_HOME}/$tool" || return 1
  show_progress success "$tool $candidate_version installed"
}

_oc_client_version() {
  local output version identifier core prerelease
  output=$("$1" version --client 2>/dev/null) || return 1
  # kubectl <=1.27 printed version.Info rather than the short version by default.
  output=$(sed -E 's/^Client Version: version\.Info\{.*GitVersion:"([^"]+)".*\}$/Client Version: \1/' <<<"$output")
  version=$(sed -nE 's/^Client Version:[[:space:]]+v?([0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?)[[:space:]]*$/\1/p' <<<"$output")
  [[ -n "$version" && "$version" != *$'\n'* ]] || return 1
  core="${version%%+*}"
  prerelease=""
  if [[ "$core" == *-* ]]; then
    prerelease="${core#*-}"
    core="${core%%-*}"
  fi
  local -a identifiers
  IFS=. read -r -a identifiers <<<"${core}${prerelease:+.$prerelease}"
  for identifier in "${identifiers[@]}"; do
    # SemVer forbids leading zeroes in numeric core/prerelease identifiers.
    [[ "$identifier" =~ ^0[0-9]+$ ]] && return 1
  done
  printf '%s\n' "$version"
}

# Compare SemVer precedence without treating prerelease identifiers as filenames.
# Build metadata is ignored; numeric identifiers precede nonnumeric identifiers.
_oc_version_is_newer() {
  local candidate="${1%%+*}" installed="${2%%+*}" LC_ALL=C
  local candidate_core="${candidate%%-*}" installed_core="${installed%%-*}"
  local -a left right
  local i a b
  IFS=. read -r -a left <<<"$candidate_core"
  IFS=. read -r -a right <<<"$installed_core"
  for i in 0 1 2; do
    a="${left[i]}" b="${right[i]}"
    # Compare decimal strings without shell integer overflow.
    if [[ ${#a} != "${#b}" ]]; then
      ((${#a} > ${#b}))
      return
    fi
    if [[ "$a" != "$b" ]]; then
      [[ "$a" > "$b" ]]
      return
    fi
  done
  if [[ "$candidate" == "$candidate_core" ]]; then
    [[ "$installed" != "$installed_core" ]]
    return
  fi
  [[ "$installed" != "$installed_core" ]] || return 1
  IFS=. read -r -a left <<<"${candidate#*-}"
  IFS=. read -r -a right <<<"${installed#*-}"
  for ((i = 0; i < ${#left[@]} && i < ${#right[@]}; i++)); do
    a="${left[i]}" b="${right[i]}"
    [[ "$a" != "$b" ]] || continue
    if [[ "$a" =~ ^[0-9]+$ && "$b" =~ ^[0-9]+$ ]]; then
      if [[ ${#a} != "${#b}" ]]; then
        ((${#a} > ${#b}))
        return
      fi
    elif [[ "$a" =~ ^[0-9]+$ ]]; then
      return 1
    elif [[ "$b" =~ ^[0-9]+$ ]]; then
      return 0
    fi
    [[ "$a" > "$b" ]]
    return
  done
  ((${#left[@]} > ${#right[@]}))
}

# Brief: Install DBeaver Community Edition database tool
# Params: None
# Uses: _DEVBASE_TEMP, TOOL_VERSIONS, validate_var_set, command_exists, show_progress, retry_command, download_file (globals/functions)
# Returns: 0 always (prints warnings on failure)
# Side-effects: Downloads and installs DBeaver package (deb or rpm based on distro)
install_dbeaver() {
  validate_var_set "_DEVBASE_TEMP" || return 1

  if [[ -z "${TOOL_VERSIONS[dbeaver]:-}" ]]; then
    return 0
  fi

  if command_exists dbeaver; then
    show_progress success "DBeaver already installed"
    return 0
  fi

  show_progress info "Installing DBeaver..."
  local dbeaver_version="${TOOL_VERSIONS[dbeaver]}"
  local pkg_format
  pkg_format=$(_get_custom_pkg_format)

  # Upstream publishes Linux packages as dbeaver-ce-<version>-linux-<arch>;
  # x86_64 is the only architecture devbase installs on.
  local dbeaver_url dbeaver_pkg cache_name
  if [[ "$pkg_format" == "deb" ]]; then
    dbeaver_url="${DEVBASE_URL_DBEAVER_RELEASES}/${dbeaver_version}/dbeaver-ce-${dbeaver_version}-linux-x86_64.deb"
    cache_name="dbeaver-${dbeaver_version}.deb"
  else
    dbeaver_url="${DEVBASE_URL_DBEAVER_RELEASES}/${dbeaver_version}/dbeaver-ce-${dbeaver_version}-linux-x86_64.rpm"
    cache_name="dbeaver-${dbeaver_version}.rpm"
  fi
  dbeaver_pkg="${_DEVBASE_TEMP}/${cache_name}"

  if ! download_with_cache "$dbeaver_url" "$dbeaver_pkg" "$cache_name" "DBeaver package"; then
    add_install_warning "DBeaver download failed - skipping"
    return 0
  fi

  if _install_pkg_file "$dbeaver_pkg"; then
    show_progress success "DBeaver installed"
  else
    add_install_warning "DBeaver installation failed"
  fi
}

# Brief: Install KeyStore Explorer for Java keystore management
# Params: None
# Uses: _DEVBASE_TEMP, TOOL_VERSIONS, validate_var_set, command_exists, show_progress, retry_command, download_file (globals/functions)
# Returns: 0 always (prints warnings on failure)
# Side-effects: Downloads and installs KeyStore Explorer package (deb or rpm)
install_keystore_explorer() {
  validate_var_set "_DEVBASE_TEMP" || return 1

  if [[ -z "${TOOL_VERSIONS[keystore_explorer]:-}" ]]; then
    return 0
  fi

  local kse_version="${TOOL_VERSIONS[keystore_explorer]}"
  local pkg_format
  pkg_format=$(_get_custom_pkg_format)

  if command_exists kse; then
    local installed_version="" package_info
    if [[ "$pkg_format" == "deb" ]]; then
      if package_info=$(dpkg-query -W -f='${db:Status-Status} ${Version}' kse 2>/dev/null) &&
        [[ "$package_info" == installed\ * ]]; then
        installed_version="${package_info#installed }"
      fi
    fi
    if [[ -z "$installed_version" ]]; then
      show_progress info "Keeping existing KeyStore Explorer (package version unavailable)"
      return 0
    fi
    if dpkg --compare-versions "$installed_version" ge "${kse_version#v}"; then
      show_progress success "KeyStore Explorer already installed (${installed_version})"
      return 0
    fi
    show_progress info "Updating KeyStore Explorer from ${installed_version} to ${kse_version#v}..."
  fi

  show_progress info "Installing KeyStore Explorer..."

  # Upstream names the deb kse_<version>-1_all.deb (package revision suffix
  # since v5.7.0) and the zip kse-<version without dots>.zip.
  local kse_url kse_pkg cache_name
  if [[ "$pkg_format" == "deb" ]]; then
    local kse_deb_version="${kse_version#v}"
    if dpkg --compare-versions "$kse_deb_version" ge "5.7.0"; then
      kse_deb_version+="-1"
    fi
    kse_url="${DEVBASE_URL_KSE_RELEASES}/${kse_version}/kse_${kse_deb_version}_all.deb"
    cache_name="kse-${kse_version}.deb"
    kse_pkg="${_DEVBASE_TEMP}/${cache_name}"

    if ! download_with_cache "$kse_url" "$kse_pkg" "$cache_name" "KeyStore Explorer package"; then
      add_install_warning "KeyStore Explorer download failed - skipping"
      return 0
    fi

    if _install_pkg_file "$kse_pkg"; then
      show_progress success "KeyStore Explorer installed"
    else
      add_install_warning "KeyStore Explorer installation failed"
    fi
  else
    # For RPM systems, download the zip/tarball and install manually
    local kse_zip_name="kse-${kse_version//[v.]/}"
    kse_url="${DEVBASE_URL_KSE_RELEASES}/${kse_version}/${kse_zip_name}.zip"
    cache_name="kse-${kse_version}.zip"
    kse_pkg="${_DEVBASE_TEMP}/${cache_name}"

    if ! download_with_cache "$kse_url" "$kse_pkg" "$cache_name" "KeyStore Explorer package"; then
      add_install_warning "KeyStore Explorer download failed - skipping"
      return 0
    fi

    if [[ -f "$kse_pkg" ]]; then
      local kse_dir="${XDG_DATA_HOME:-$HOME/.local/share}/keystore-explorer"
      mkdir -p "$kse_dir"
      unzip -q -o "$kse_pkg" -d "$kse_dir"
      ln -sf "$kse_dir/${kse_zip_name}/kse.sh" "${XDG_BIN_HOME:-$HOME/.local/bin}/kse"
      chmod +x "${XDG_BIN_HOME:-$HOME/.local/bin}/kse"
      show_progress success "KeyStore Explorer installed"
    else
      add_install_warning "KeyStore Explorer installation failed"
    fi
  fi
}

# Brief: Install k3s lightweight Kubernetes distribution
# Params: None
# Uses: _DEVBASE_TEMP, TOOL_VERSIONS, validate_var_set, show_progress, retry_command, download_file (globals/functions)
# Returns: 0 on success, 1 on failure
# Side-effects: Downloads and runs k3s installer script
install_k3s() {
  validate_var_set "_DEVBASE_TEMP" || return 1

  if [[ -z "${TOOL_VERSIONS[k3s]:-}" ]]; then
    show_progress info "k3s not configured - skipping"
    return 0
  fi

  if command -v k3s &>/dev/null; then
    show_progress info "k3s already installed - skipping"
    return 0
  fi

  show_progress info "Installing k3s..."
  local k3s_version="${TOOL_VERSIONS[k3s]}"
  local install_url="${DEVBASE_URL_K3S_RAW}/${k3s_version}/install.sh"
  local install_script="${_DEVBASE_TEMP}/k3s-install.sh"
  local expected_checksum="${DEVBASE_K3S_INSTALL_SHA256:-}"
  local installer_env=("INSTALL_K3S_VERSION=$k3s_version")
  if [[ -n "${DEVBASE_GITHUB_REGISTRY:-}" ]]; then
    _validate_download_registries || return 1
    if [[ -n "${INSTALL_K3S_PR:-}${INSTALL_K3S_COMMIT:-}" ]]; then
      show_progress error "Mirrored k3s installation supports pinned releases, not PR or commit builds"
      return 1
    fi
    installer_env+=("INSTALL_K3S_ARTIFACT_URL=${DEVBASE_GITHUB_REGISTRY%/}/k3s-io/k3s/releases/download")
  fi

  if [[ -n "$expected_checksum" ]]; then
    show_progress info "Verifying k3s installer checksum"
  fi

  if download_file "$install_url" "$install_script" "" "$expected_checksum"; then
    if [[ -n "${DEVBASE_GITHUB_REGISTRY:-}" ]] && ! grep -q '^INSTALL_K3S_ARTIFACT_URL=' "$install_script"; then
      show_progress error "Pinned k3s installer does not support INSTALL_K3S_ARTIFACT_URL; refusing upstream downloads"
      return 1
    fi
    chmod +x "$install_script"
    if tui_run_cmd "Installing k3s" env "${installer_env[@]}" sh "$install_script"; then
      show_progress success "k3s installed and started ($k3s_version)"
    else
      add_install_warning "k3s installation failed - skipping"
      return 1
    fi
  else
    add_install_warning "k3s installer download failed - skipping"
    return 1
  fi
}

# Keep the download adapter scoped to Fisher, including the child Fish processes
# it spawns. Native Fisher and the user's PATH are left unchanged after setup.
_run_fisher() {
  if [[ -z "${DEVBASE_GITHUB_CODELOAD_REGISTRY:-}" ]]; then
    fish "$@"
    return
  fi
  _validate_download_registries || return 1
  local client_dir="${_DEVBASE_TEMP}/fisher-client" curl_bin
  curl_bin=$(type -P curl) || return 1
  mkdir -p "$client_dir" || return 1
  printf '#!/usr/bin/env bash\nexec bash %q "$@"\n' "${DEVBASE_ROOT}/scripts/fisher-curl.sh" >"$client_dir/curl" || return 1
  chmod 700 "$client_dir/curl" || return 1
  PATH="$client_dir:$PATH" DEVBASE_FISHER_CURL_BIN="$curl_bin" \
    DEVBASE_ROOT="$DEVBASE_ROOT" \
    DEVBASE_STRICT_CHECKSUMS="${DEVBASE_STRICT_CHECKSUMS:-fail}" \
    DEVBASE_STRICT_CHECKSUMS_ALLOWLIST="${DEVBASE_STRICT_CHECKSUMS_ALLOWLIST:-}" \
    DEVBASE_GITHUB_CODELOAD_REGISTRY="$DEVBASE_GITHUB_CODELOAD_REGISTRY" \
    DEVBASE_FISHER_VERSION="${TOOL_VERSIONS[fisher]:-}" \
    DEVBASE_FZF_FISH_VERSION="${TOOL_VERSIONS[fzf_fish]:-}" fish "$@"
}

# Brief: Install Fisher plugin manager for Fish shell with fzf.fish
# Params: None
# Uses: _DEVBASE_TEMP, TOOL_VERSIONS, validate_var_set, command_exists, show_progress (globals/functions)
# Returns: 0 on success, 1 on failure
# Side-effects: Fetches Fisher source, installs Fisher and fzf.fish plugin
install_fisher() {
  validate_var_set "_DEVBASE_TEMP" || return 1

  if [[ -z "${TOOL_VERSIONS[fisher]:-}" ]]; then
    show_progress info "Fisher not configured - skipping"
    return 0
  fi

  show_progress info "Installing Fisher (Fish plugin manager)..."

  if ! command_exists fish; then
    show_progress error "Fish shell not found - cannot install Fisher"
    return 1
  fi

  # Fisher keeps its plugin list in a universal variable, which `fish
  # --no-config` does not load, so these calls use a normal non-interactive
  # fish: config.fish runs, but its hooks are all guarded by `status
  # is-interactive`. The installed function is still sourced explicitly in
  # case the user's config does not autoload it.
  local fisher_function="${XDG_CONFIG_HOME:-$HOME/.config}/fish/functions/fisher.fish"
  # shellcheck disable=SC2016 # Fish expands argv, not the calling Bash shell.
  local load_fisher='test -f $argv[1]; and source $argv[1]; functions -q fisher'

  # Preserve an existing plugin manager, but still reconcile required plugins.
  if _run_fisher -c "$load_fisher" "$fisher_function" 2>/dev/null; then
    show_progress success "Fisher already installed"
  else
    local fisher_version="${TOOL_VERSIONS[fisher]}"
    local fisher_dir="${_DEVBASE_TEMP}/fisher"
    if [[ -n "${DEVBASE_GITHUB_CODELOAD_REGISTRY:-}" ]]; then
      # Version-pinned source over HTTPS, like the previous tagged Git clone.
      local archive="${_DEVBASE_TEMP}/fisher.tar.gz"
      if [[ ! "$fisher_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        show_progress error "Pin an exact Fisher release version for codeload installation"
        return 1
      fi
      if ! download_file "https://codeload.github.com/jorgebucaran/fisher/tar.gz/refs/tags/${fisher_version}" "$archive" ||
        ! mkdir -p "$fisher_dir" ||
        ! tar -xzf "$archive" -C "$fisher_dir" --strip-components=1; then
        show_progress error "Failed to fetch Fisher source archive"
        return 1
      fi
    else
      if ! git clone --quiet --depth 1 --branch "$fisher_version" "$DEVBASE_URL_FISHER_REPO" "$fisher_dir"; then
        show_progress error "Failed to clone Fisher repository"
        return 1
      fi
    fi
    # shellcheck disable=SC2016 # Fish expands argv, not the calling Bash shell.
    if ! _run_fisher -c 'source $argv[1]; and fisher install $argv[2]; and contains -- (string lower $argv[2]) (fisher list)' \
      "$fisher_dir/functions/fisher.fish" "jorgebucaran/fisher@${fisher_version}" >/dev/null; then
      show_progress error "Fisher installation failed"
      return 1
    fi
    show_progress success "Fisher installed ($fisher_version)"
  fi

  # Existing plugin versions are personal choices; seed a pinned plugin if absent.
  if _run_fisher -c "$load_fisher"'; or exit 1; fisher list | string match -rqi "^patrickf1/fzf[.]fish(@.*)?\$"' \
    "$fisher_function" 2>/dev/null; then
    show_progress success "fzf.fish already installed"
    return 0
  fi
  local fzf_fish_version="${TOOL_VERSIONS[fzf_fish]:-}"
  [[ -n "$fzf_fish_version" ]] || return 1
  show_progress info "Installing fzf.fish plugin ($fzf_fish_version)..."
  # shellcheck disable=SC2016 # Fish expands argv, not the calling Bash shell.
  if ! _run_fisher -c "$load_fisher"'; or exit 1; fisher install $argv[2]; and contains -- (string lower $argv[2]) (fisher list)' \
    "$fisher_function" "PatrickF1/fzf.fish@${fzf_fish_version}" >/dev/null; then
    add_install_warning "fzf.fish plugin installation failed"
    return 1
  fi
  show_progress success "fzf.fish plugin installed (Ctrl+R for history, Ctrl+Alt+F for files)"
  return 0
}

# Note: install_reuse() function removed - reuse is now managed by mise
# See .mise.toml: "pipx:reuse" = "6.2.0"

# Brief: Determine font details (name, zip, directory, display name, timeout) from font choice
# Params: $1 - font choice name
# Returns: Echoes "font_name|font_zip_name|font_dir_name|font_display_name|timeout|font_family_name" to stdout
_determine_font_details() {
  local font_choice="$1"
  local timeout=120

  local font_details
  font_details=$(get_font_install_details "$font_choice")
  if [[ -z "$font_details" ]]; then
    add_install_warning "Unknown font choice: $font_choice, defaulting to JetBrains Mono"
    font_choice="jetbrains-mono"
    font_details=$(get_font_install_details "$font_choice")
  fi

  local font_name font_zip_name font_dir_name font_family_name
  IFS='|' read -r font_name font_zip_name font_dir_name font_family_name <<<"$font_details"

  local font_display_name
  font_display_name=$(get_font_display_name "$font_choice")

  echo "$font_name|$font_zip_name|$font_dir_name|$font_display_name|$timeout|$font_family_name"
}

# Brief: Check if font is already installed
# Params: $1 - font directory path
# Returns: 0 if installed, 1 otherwise
_check_font_installed() {
  local font_dir="$1"

  if [[ -d "$font_dir" ]] && [[ $(find "$font_dir" \( -name "*.ttf" -o -name "*.otf" \) | wc -l) -gt 0 ]]; then
    return 0
  fi
  return 1
}

# Brief: Fetch Nerd Font checksum from release manifest
# Params: $1 - nf_version, $2 - font_zip_name
# Returns: 0 with checksum on stdout, 1 on failure
get_nerd_font_checksum() {
  local nf_version="$1"
  local font_zip_name="$2"

  validate_not_empty "$nf_version" "Nerd Fonts version" || return 1
  validate_not_empty "$font_zip_name" "Nerd Fonts package" || return 1

  # Nerd Fonts checksum manifest
  local checksum_url="${DEVBASE_URL_NERD_FONTS_RELEASES}/${nf_version}/SHA-256.txt"
  local checksum

  if checksum=$(get_checksum_from_manifest "$checksum_url" "$font_zip_name" "60"); then
    if [[ -n "$checksum" ]]; then
      echo "$checksum"
      return 0
    fi
  fi

  return 1
}

# Brief: Download Nerd Font to cache with version tracking
# Params: $1 - font_zip_name, $2 - cache_dir, $3 - nf_version, $4 - timeout
# Returns: 0 on success (downloaded or cached), 1 on failure
_download_font_to_cache() {
  local font_zip_name="$1"
  local cache_dir="$2"
  local nf_version="$3"
  local timeout="$4"

  local font_url="${DEVBASE_URL_NERD_FONTS_RELEASES}/${nf_version}/${font_zip_name}"
  local versioned_cache_dir="${cache_dir}/${nf_version}"
  local font_zip="${versioned_cache_dir}/${font_zip_name}"
  local version_file="${versioned_cache_dir}/.version"

  # Check if already cached with correct version
  if [[ -f "$font_zip" ]] && [[ -f "$version_file" ]]; then
    local cached_version
    cached_version=$(cat "$version_file" 2>/dev/null || echo "")
    if [[ "$cached_version" == "$nf_version" ]]; then
      return 0
    fi
  fi

  # Download new version
  mkdir -p "$versioned_cache_dir"
  local expected_checksum=""

  if expected_checksum=$(get_nerd_font_checksum "$nf_version" "$font_zip_name"); then
    if download_file "$font_url" "$font_zip" "" "$expected_checksum" "" "$timeout"; then
      echo "$nf_version" >"$version_file"
      return 0
    fi
  else
    add_install_warning "No checksum found for ${font_zip_name} - continuing without verification"
    if download_file "$font_url" "$font_zip" "" "" "" "$timeout"; then
      echo "$nf_version" >"$version_file"
      return 0
    fi
  fi

  return 1
}

# Brief: Extract font from cache to installation directory
# Params: $1 - font_zip_path, $2 - font_dir
# Returns: 0 on success, 1 on failure
_extract_font_from_cache() {
  local font_zip="$1"
  local font_dir="$2"

  if [[ ! -f "$font_zip" ]]; then
    return 1
  fi

  mkdir -p "$font_dir"
  unzip -q -o "$font_zip" "*.ttf" "*.otf" -d "$font_dir" 2>/dev/null || true

  _check_font_installed "$font_dir"
}

# Brief: Download all Nerd Fonts to cache for offline use
# Params: $1 - cache_dir, $2 - nf_version
# Returns: 0 on success, 1 on failure
# Side-effects: Downloads all 4 supported Nerd Fonts to versioned cache directory
_download_all_fonts_to_cache() {
  local cache_dir="$1"
  local nf_version="$2"
  local failed_count=0
  local -a all_fonts

  mapfile -t all_fonts < <(get_font_ids)

  show_progress info "Downloading all Nerd Fonts ($nf_version) to cache..."

  for font in "${all_fonts[@]}"; do
    local font_details
    font_details=$(_determine_font_details "$font")
    local font_name font_zip_name font_dir_name font_display_name timeout font_family_name
    IFS='|' read -r font_name font_zip_name font_dir_name font_display_name timeout font_family_name <<<"$font_details"

    if _download_font_to_cache "$font_zip_name" "$cache_dir" "$nf_version" "$timeout"; then
      show_progress success "$font_display_name cached"
    else
      add_install_warning "Failed to cache $font_display_name"
      ((failed_count++))
    fi
  done

  if [[ $failed_count -gt 0 ]]; then
    add_install_warning "$failed_count font(s) failed to download"
  fi

  return 0
}

# Brief: Install selected Nerd Font for terminal use (native Ubuntu only, skips WSL)
# Params: None
# Uses: _DEVBASE_TEMP, HOME, DEVBASE_FONT, DEVBASE_CACHE_DIR, TOOL_VERSIONS, validate_var_set, is_wsl, show_progress (globals/functions)
# Returns: 0 on success/skip, 1 on failure
# Side-effects: Downloads all fonts to versioned cache, installs selected font to ~/.local/share/fonts, updates font cache
install_nerd_fonts() {
  validate_var_set "_DEVBASE_TEMP" || return 1
  validate_var_set "HOME" || return 1
  validate_var_set "DEVBASE_CACHE_DIR" || return 1

  if is_wsl; then
    show_progress info "Skipping Nerd Font installation on WSL (manage fonts on Windows)"
    return 0
  fi

  # Get version from config
  local nf_version="${TOOL_VERSIONS[nerd_fonts]:-v3.4.0}"
  local font_cache_dir="${DEVBASE_CACHE_DIR}/fonts"

  # Try to download all fonts to cache (best effort)
  _download_all_fonts_to_cache "$font_cache_dir" "$nf_version"

  # Install selected font
  local font_choice="${DEVBASE_FONT:-$(get_default_font)}"
  local font_details
  font_details=$(_determine_font_details "$font_choice")

  local font_name font_zip_name font_dir_name font_display_name timeout font_family_name
  IFS='|' read -r font_name font_zip_name font_dir_name font_display_name timeout font_family_name <<<"$font_details"

  show_progress info "Installing $font_display_name..."

  local fonts_dir="${HOME}/.local/share/fonts"
  local font_dir="${fonts_dir}/${font_dir_name}"

  # Check if already installed
  if _check_font_installed "$font_dir"; then
    show_progress success "$font_display_name already installed"
    export DEVBASE_FONTS_INSTALLED="true"
    return 0
  fi

  # Check if font is in cache
  local font_zip="${font_cache_dir}/${nf_version}/${font_zip_name}"
  if [[ ! -f "$font_zip" ]]; then
    show_progress error "Font not in cache: $font_zip"
    show_progress error "Failed to download $font_display_name"
    return 1
  fi

  # Extract and install from cache
  if _extract_font_from_cache "$font_zip" "$font_dir"; then
    if command -v fc-cache &>/dev/null; then
      fc-cache -f "$fonts_dir"
    fi

    show_progress success "$font_display_name installed ($nf_version)"
    export DEVBASE_FONTS_INSTALLED="true"
    return 0
  else
    show_progress error "Failed to extract $font_display_name from cache"
    return 1
  fi
}

# Brief: Load GNOME Terminal color data for a given theme into caller's named variables
# Params: $1 - theme name, $2 - bg var name, $3 - fg var name,
#         $4 - cursor var name, $5 - palette array var name
# Returns: 0 if theme found, 1 if unknown theme (caller should skip gracefully)
# Side-effects: Populates caller's variables via namerefs (data separated from logic)
_gnome_terminal_theme_data() {
  local theme_name="$1"
  local -n _gtd_bg="$2" _gtd_fg="$3" _gtd_cursor="$4" _gtd_palette="$5"

  case "$theme_name" in
  everforest-dark)
    _gtd_bg='#272E33'
    _gtd_fg='#D3C6AA'
    _gtd_cursor='#D3C6AA'
    _gtd_palette=('#2E383C' '#E67E80' '#A7C080' '#DBBC7F' '#7FBBB3' '#D699B6' '#83C092' '#D3C6AA' '#5C6A72' '#F85552' '#8DA101' '#DFA000' '#3A94C5' '#DF69BA' '#35A77C' '#DFDDC8')
    ;;
  everforest-light)
    _gtd_bg='#FDF6E3'
    _gtd_fg='#5C6A72'
    _gtd_cursor='#5C6A72'
    _gtd_palette=('#5C6A72' '#F85552' '#8DA101' '#DFA000' '#3A94C5' '#DF69BA' '#35A77C' '#DFDDC8' '#343F44' '#E67E80' '#A7C080' '#DBBC7F' '#7FBBB3' '#D699B6' '#83C092' '#D3C6AA')
    ;;
  catppuccin-mocha)
    _gtd_bg='#1E1E2E'
    _gtd_fg='#CDD6F4'
    _gtd_cursor='#CDD6F4'
    _gtd_palette=('#45475A' '#F38BA8' '#A6E3A1' '#F9E2AF' '#89B4FA' '#F5C2E7' '#94E2D5' '#BAC2DE' '#585B70' '#F38BA8' '#A6E3A1' '#F9E2AF' '#89B4FA' '#F5C2E7' '#94E2D5' '#A6ADC8')
    ;;
  catppuccin-latte)
    _gtd_bg='#EFF1F5'
    _gtd_fg='#4C4F69'
    _gtd_cursor='#4C4F69'
    _gtd_palette=('#5C5F77' '#D20F39' '#40A02B' '#DF8E1D' '#1E66F5' '#EA76CB' '#179299' '#ACB0BE' '#6C6F85' '#D20F39' '#40A02B' '#DF8E1D' '#1E66F5' '#EA76CB' '#179299' '#BCC0CC')
    ;;
  tokyonight-night)
    _gtd_bg='#1A1B26'
    _gtd_fg='#C0CAF5'
    _gtd_cursor='#C0CAF5'
    _gtd_palette=('#414868' '#F7768E' '#9ECE6A' '#E0AF68' '#7AA2F7' '#BB9AF7' '#7DCFFF' '#A9B1D6' '#414868' '#F7768E' '#9ECE6A' '#E0AF68' '#7AA2F7' '#BB9AF7' '#7DCFFF' '#C0CAF5')
    ;;
  tokyonight-day)
    _gtd_bg='#D5D6DB'
    _gtd_fg='#565A6E'
    _gtd_cursor='#565A6E'
    _gtd_palette=('#0F0F14' '#8C4351' '#485E30' '#8F5E15' '#34548A' '#5A4A78' '#0F4B6E' '#343B58' '#9699A3' '#8C4351' '#485E30' '#8F5E15' '#34548A' '#5A4A78' '#0F4B6E' '#343B58')
    ;;
  gruvbox-dark)
    _gtd_bg='#282828'
    _gtd_fg='#EBDBB2'
    _gtd_cursor='#EBDBB2'
    _gtd_palette=('#282828' '#CC241D' '#98971A' '#D79921' '#458588' '#B16286' '#689D6A' '#A89984' '#928374' '#FB4934' '#B8BB26' '#FABD2F' '#83A598' '#D3869B' '#8EC07C' '#EBDBB2')
    ;;
  gruvbox-light)
    _gtd_bg='#FBF1C7'
    _gtd_fg='#654735'
    _gtd_cursor='#654735'
    _gtd_palette=('#FBF1C7' '#CC241D' '#98971A' '#D79921' '#458588' '#B16286' '#689D6A' '#7C6F64' '#928374' '#9D0006' '#79740E' '#B57614' '#076678' '#8F3F71' '#427B58' '#3C3836')
    ;;
  nord)
    _gtd_bg='#2E3440'
    _gtd_fg='#D8DEE9'
    _gtd_cursor='#D8DEE9'
    _gtd_palette=('#3B4252' '#BF616A' '#A3BE8C' '#EBCB8B' '#81A1C1' '#B48EAD' '#88C0D0' '#E5E9F0' '#4C566A' '#BF616A' '#A3BE8C' '#EBCB8B' '#81A1C1' '#B48EAD' '#8FBCBB' '#ECEFF4')
    ;;
  dracula)
    _gtd_bg='#282A36'
    _gtd_fg='#F8F8F2'
    _gtd_cursor='#F8F8F2'
    _gtd_palette=('#21222C' '#FF5555' '#50FA7B' '#F1FA8C' '#BD93F9' '#FF79C6' '#8BE9FD' '#F8F8F2' '#6272A4' '#FF6E6E' '#69FF94' '#FFFFA5' '#D6ACFF' '#FF92DF' '#A4FFFF' '#FFFFFF')
    ;;
  solarized-dark)
    _gtd_bg='#002B36'
    _gtd_fg='#839496'
    _gtd_cursor='#839496'
    _gtd_palette=('#073642' '#DC322F' '#859900' '#B58900' '#268BD2' '#D33682' '#2AA198' '#EEE8D5' '#002B36' '#CB4B16' '#586E75' '#657B83' '#839496' '#6C71C4' '#93A1A1' '#FDF6E3')
    ;;
  solarized-light)
    _gtd_bg='#FDF6E3'
    _gtd_fg='#657B83'
    _gtd_cursor='#657B83'
    _gtd_palette=('#073642' '#DC322F' '#859900' '#B58900' '#268BD2' '#D33682' '#2AA198' '#EEE8D5' '#002B36' '#CB4B16' '#586E75' '#657B83' '#839496' '#6C71C4' '#93A1A1' '#FDF6E3')
    ;;
  *)
    return 1 # Unknown theme
    ;;
  esac
}

# Brief: Apply GNOME Terminal theme colors
# Params: $1 - theme name, $2 - profile ID
# Returns: 0 on success, 1 on failure
# Side-effects: Updates GNOME Terminal color scheme via gsettings
apply_gnome_terminal_theme() {
  local theme_name="$1"
  local profile_id="$2"

  if [[ -z "$profile_id" ]]; then
    return 1
  fi

  local profile_path="org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:${profile_id}/"

  local bg fg cursor
  local -a palette
  # Load color data; unknown theme is silently skipped (not an error)
  _gnome_terminal_theme_data "$theme_name" bg fg cursor palette || return 0

  # Build palette string
  local palette_str="["
  for i in "${!palette[@]}"; do
    palette_str+="'${palette[$i]}'"
    if [[ $i -lt $((${#palette[@]} - 1)) ]]; then
      palette_str+=", "
    fi
  done
  palette_str+="]"

  # Apply settings
  gsettings set "$profile_path" use-theme-colors false 2>/dev/null || true
  gsettings set "$profile_path" background-color "$bg" 2>/dev/null || true
  gsettings set "$profile_path" foreground-color "$fg" 2>/dev/null || true
  gsettings set "$profile_path" cursor-background-color "$cursor" 2>/dev/null || true
  gsettings set "$profile_path" cursor-foreground-color "$bg" 2>/dev/null || true
  gsettings set "$profile_path" palette "$palette_str" 2>/dev/null || true
  gsettings set "$profile_path" bold-color-same-as-fg true 2>/dev/null || true

  return 0
}

# Brief: Configure terminal fonts to use selected Nerd Font (GNOME Terminal and Ghostty)
# Params: None
# Uses: HOME, DEVBASE_FONT, command_exists, show_progress (globals/functions)
# Returns: 0 on success, 1 if fonts not installed
# Side-effects: Updates GNOME Terminal gsettings and Ghostty config file to use selected font
configure_terminal_fonts() {
  validate_var_set "HOME" || return 1

  local font_choice="${DEVBASE_FONT:-$(get_default_font)}"
  local font_details
  font_details=$(_determine_font_details "$font_choice")
  local font_dir_name font_display_name font_family_name
  IFS='|' read -r _ _ font_dir_name font_display_name _ font_family_name <<<"$font_details"

  # Check if fonts are installed
  local fonts_dir="${HOME}/.local/share/fonts"
  local font_dir="${fonts_dir}/${font_dir_name}"

  if ! _check_font_installed "$font_dir"; then
    add_install_warning "$font_display_name not installed - skipping terminal configuration"
    return 1
  fi

  local configured=false

  # Configure GNOME Terminal to use selected font (if installed)
  if command -v gsettings &>/dev/null && [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
    local profile_id
    profile_id=$(gsettings get org.gnome.Terminal.ProfilesList default 2>/dev/null | tr -d "'")
    if [[ -n "$profile_id" ]]; then
      gsettings set "org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:${profile_id}/" font "${font_family_name} 11" 2>/dev/null || true
      gsettings set "org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:${profile_id}/" use-system-font false 2>/dev/null || true
      show_progress success "GNOME Terminal: Font configured ($font_display_name)"
      configured=true

      # Note: Theme colors are applied separately in configure_fonts_post_install()
      # before this function is called, so we don't apply them here
    fi
  fi

  # Configure Ghostty (if config exists)
  local ghostty_config="${HOME}/.config/ghostty/config"
  if [[ -f "$ghostty_config" ]]; then
    # Check if font-family is already set
    if ! grep -q "^font-family" "$ghostty_config"; then
      echo "" >>"$ghostty_config"
      echo "# Nerd Font for icons and symbols" >>"$ghostty_config"
      echo "font-family = \"${font_family_name}\"" >>"$ghostty_config"
      show_progress success "Ghostty: Font configured ($font_display_name)"
      configured=true
    else
      show_progress info "Ghostty font already configured - skipping"
    fi
  fi

  if [[ "$configured" == "false" ]]; then
    show_progress info "No compatible terminals found (GNOME Terminal or Ghostty)"
  fi

  return 0
}

# Brief: Install Visual Studio Code (native Linux only, skips WSL)
# Params: None
# Uses: _DEVBASE_TEMP, TOOL_VERSIONS, validate_var_set, is_wsl, command_exists, show_progress, get_vscode_checksum, retry_command, download_file (globals/functions)
# Returns: 0 on success/skip, 1 on failure
# Side-effects: Downloads and installs VS Code package (deb or rpm) with checksum verification
install_vscode() {
  if [[ "${DEVBASE_VSCODE_INSTALL:-true}" != "true" ]]; then
    show_progress info "VS Code installation skipped by user preference"
    return 0
  fi
  validate_var_set "_DEVBASE_TEMP" || return 1

  # Skip VS Code installation on WSL - it should be installed on Windows
  if is_wsl; then
    show_progress info "[WSL-specific] Skipping VS Code installation on WSL (install from Windows)"
    return 0
  fi

  if command_exists code; then
    show_progress success "VS Code already installed"
    return 0
  fi

  if [[ -z "${TOOL_VERSIONS[vscode]:-}" ]]; then
    show_progress info "VS Code version not specified - skipping"
    return 0
  fi

  show_progress info "Installing VS Code..."
  local version="${TOOL_VERSIONS[vscode]}"
  local pkg_format
  pkg_format=$(_get_custom_pkg_format)

  local vscode_url vscode_pkg cache_name platform_name
  if [[ "$pkg_format" == "deb" ]]; then
    platform_name="linux-deb-x64"
    cache_name="vscode-${version}.deb"
  else
    platform_name="linux-rpm-x64"
    cache_name="vscode-${version}.rpm"
  fi
  vscode_url="${DEVBASE_URL_VSCODE_DOWNLOAD}/${version}/${platform_name}/stable"
  vscode_pkg="${_DEVBASE_TEMP}/${cache_name}"

  local vscode_checksum
  if ! vscode_checksum=$(get_vscode_checksum "$version" "$platform_name"); then
    add_install_warning "Could not fetch VS Code checksum (jq not available or API failed)"
    vscode_checksum=""
  fi

  if ! download_with_cache "$vscode_url" "$vscode_pkg" "$cache_name" "VS Code" "" "$vscode_checksum"; then
    add_install_warning "VS Code download failed - skipping"
    return 1
  fi

  if _install_pkg_file "$vscode_pkg"; then
    show_progress success "VS Code installed ($version)"
  else
    add_install_warning "VS Code installation failed"
    return 1
  fi
}

# Brief: Download IntelliJ IDEA archive with cache support
# Params: $1 - version, $2 - temp dir
# Returns: 0 on success, 1 on failure; echoes tar path to stdout
_download_intellij_archive() {
  local version="$1"
  local temp_dir="$2"
  local idea_url="${DEVBASE_URL_JETBRAINS_DOWNLOAD}/ideaIU-${version}.tar.gz"
  local idea_checksum_url="${idea_url}.sha256"
  local idea_tar="${temp_dir}/intellij-idea.tar.gz"

  show_progress_stderr info "Downloading IntelliJ IDEA ${version} (~900MB, this may take a few minutes)..."
  # Use 600 second (10 minute) timeout for large file download
  if ! download_with_cache "$idea_url" "$idea_tar" "intellij-${version}.tar.gz" "IntelliJ IDEA" \
    "$idea_checksum_url" "" 600 1>&2; then
    add_install_warning "IntelliJ IDEA download failed - skipping"
    return 1
  fi

  echo "$idea_tar"
  return 0
}

# Brief: Extract and move IntelliJ IDEA to installation directory
# Params: $1 - tar file path, $2 - extract directory
# Returns: 0 on success and echoes install path, 1 on failure
_extract_and_install_intellij() {
  local idea_tar="$1"
  local extract_dir="$2"

  mkdir -p "$extract_dir"
  show_progress_stderr info "Extracting IntelliJ IDEA (this may take a few minutes)..."

  if ! tar -xzf "$idea_tar" -C "$extract_dir"; then
    add_install_warning "Failed to extract IntelliJ IDEA"
    return 1
  fi

  local idea_dir
  idea_dir=$(find "$extract_dir" -maxdepth 1 -type d \( -name "idea-IU-*" -o -name "ideaIU-*" \) | head -1)

  if [[ -z "$idea_dir" ]]; then
    add_install_warning "IntelliJ IDEA directory not found in archive"
    return 1
  fi

  mv "$idea_dir" "$extract_dir/IntelliJIdea"
  echo "$extract_dir/IntelliJIdea"
  return 0
}

# Brief: Read installed IntelliJ IDEA version
# Params: $1 - install directory
# Returns: 0 with version on stdout, 1 if unavailable
_get_intellij_installed_version() {
  local install_dir="$1"
  local product_info="${install_dir}/product-info.json"

  if [[ ! -f "$product_info" ]]; then
    return 1
  fi

  local version
  version=$(grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' "$product_info" | head -1 | cut -d'"' -f4)

  if [[ -n "$version" ]]; then
    echo "$version"
    return 0
  fi

  return 1
}

# Brief: Check if running on Wayland session
# Returns: 0 if Wayland, 1 otherwise
_is_wayland_session() {
  [[ "${XDG_SESSION_TYPE:-}" == "wayland" ]] || [[ -n "${WAYLAND_DISPLAY:-}" ]]
}

# Brief: Configure IntelliJ VM options from template
# Params: $1 - version, $2 - vmoptions template path
# Returns: 0 if initialized or already present, 1 on failure
_configure_intellij_vmoptions() (
  local version="$1"
  local vmoptions_template="$2"

  local idea_version_short
  idea_version_short=$(echo "$version" | grep -oP '^\d+\.\d+')
  local idea_config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/JetBrains/IntelliJIdea${idea_version_short}"
  local vmoptions_file="${idea_config_dir}/idea64.vmoptions"

  [[ -e "$vmoptions_file" || -L "$vmoptions_file" ]] && return 0
  mkdir -p "$idea_config_dir" || return 1
  local candidate
  candidate=$(mktemp "${idea_config_dir}/.vmoptions.XXXXXX") || return 1
  trap 'rm -f -- "$candidate"' EXIT

  if [[ -f "$vmoptions_template" ]]; then
    show_progress info "Configuring IntelliJ VM options for optimal performance..."

    if _is_wayland_session; then
      sed 's|# WAYLAND_PLACEHOLDER|-Dawt.toolkit.name=WLToolkit|' "$vmoptions_template" >"$candidate" || return 1
      # Disable Wayland shadow rendering to avoid shadow artifacts (IJPL-203429)
      echo "-Dsun.awt.wl.Shadow=false" >>"$candidate" || return 1
      show_progress info "Wayland support enabled"
    else
      sed '/# WAYLAND_PLACEHOLDER/d' "$vmoptions_template" >"$candidate" || return 1
    fi

    show_progress success "IntelliJ VM options configured (Xmx=4GB, optimized for medium projects)"
  else
    if _is_wayland_session; then
      show_progress info "Detected Wayland session - enabling Wayland support for IntelliJ"
      printf '%s\n' "-Dawt.toolkit.name=WLToolkit" "-Dsun.awt.wl.Shadow=false" >"$candidate" || return 1
    else
      return 0
    fi
  fi

  install_file_if_missing "$candidate" "$vmoptions_file"
)

# Brief: Create IntelliJ IDEA desktop file
# Params: $1 - install directory path
# Returns: 0 always
_create_intellij_desktop_file() {
  local install_dir="$1"

  mkdir -p "${XDG_DATA_HOME}/applications"
  cat >"${XDG_DATA_HOME}/applications/jetbrains-idea.desktop" <<EOF
[Desktop Entry]
Version=1.0
Type=Application
Name=IntelliJ IDEA Ultimate
Icon=$install_dir/bin/idea.svg
Exec="$install_dir/bin/idea" %f
Comment=Capable and Ergonomic IDE for JVM
Categories=Development;IDE;
Terminal=false
StartupWMClass=jetbrains-idea
StartupNotify=true
EOF
  return 0
}

# Brief: Install IntelliJ IDEA Ultimate with Wayland support
# Params: None
# Uses: _DEVBASE_TEMP, HOME, TOOL_VERSIONS, XDG_SESSION_TYPE, WAYLAND_DISPLAY, validate_var_set, show_progress, retry_command, download_file (globals/functions)
# Returns: 0 on success/skip, 1 on failure
# Side-effects: Downloads and extracts IntelliJ, creates .desktop file, configures Wayland if applicable
install_intellij_idea() {
  validate_var_set "_DEVBASE_TEMP" || return 1
  validate_var_set "HOME" || return 1

  if [[ "$DEVBASE_INSTALL_INTELLIJ" != "true" ]]; then
    show_progress info "IntelliJ IDEA installation skipped by user preference"
    return 0
  fi

  # Ensure tool versions are loaded for direct-call contexts (tests/hooks)
  # while remaining idempotent in normal setup flow.
  if [[ -z "${TOOL_VERSIONS[intellij_idea]:-}" ]]; then
    _setup_custom_parser || return 1
  fi

  if [[ -z "${TOOL_VERSIONS[intellij_idea]:-}" ]]; then
    show_progress info "IntelliJ IDEA not configured - skipping"
    return 0
  fi

  local version="${TOOL_VERSIONS[intellij_idea]}"
  local extract_dir="${XDG_DATA_HOME}/JetBrains"
  local install_root="$extract_dir/IntelliJIdea"

  if [[ -d "$install_root" ]]; then
    local installed_version
    installed_version=$(_get_intellij_installed_version "$install_root" || true)

    if [[ -n "$installed_version" ]]; then
      if [[ "$installed_version" == "$version" ]]; then
        show_progress success "IntelliJ IDEA already installed ($installed_version)"
        _create_intellij_desktop_file "$install_root"
        return 0
      fi

      local newest
      newest=$(printf '%s\n%s\n' "$installed_version" "$version" | sort -V | tail -1)
      if [[ "$newest" == "$installed_version" ]]; then
        add_install_warning "Installed IntelliJ IDEA ($installed_version) is newer than pinned ($version) - skipping downgrade"
        _create_intellij_desktop_file "$install_root"
        return 0
      fi

      show_progress info "Updating IntelliJ IDEA from $installed_version to $version..."
    else
      show_progress info "Existing IntelliJ IDEA detected - reinstalling to $version..."
    fi

    backup_if_exists "$install_root" "old"
  fi

  show_progress info "Installing IntelliJ IDEA..."

  local idea_tar
  if ! idea_tar=$(_download_intellij_archive "$version" "$_DEVBASE_TEMP"); then
    return 1
  fi

  local install_dir
  if ! install_dir=$(_extract_and_install_intellij "$idea_tar" "$extract_dir"); then
    return 1
  fi

  local vmoptions_template="${DEVBASE_ROOT}/dot/.config/devbase/intellij-vmoptions.template"
  _configure_intellij_vmoptions "$version" "$vmoptions_template"

  _create_intellij_desktop_file "$install_dir"

  show_progress success "IntelliJ IDEA installed ($version)"
  return 0
}

# Brief: Get SHA256 checksum for gum package from checksums.txt
# Params: $1 - version (e.g. "2.0.0"), $2 - package name (e.g. "gum_2.0.0_amd64.deb")
# Returns: 0 with checksum on stdout if found, 1 if not found
# Side-effects: Makes curl request to GitHub releases
get_gum_checksum() {
  local version="$1"
  local package_name="$2"

  validate_not_empty "$version" "gum version" || return 1
  validate_not_empty "$package_name" "package name" || return 1

  local checksums_url="${DEVBASE_URL_GUM_RELEASES}/v${version}/checksums.txt"
  local checksum

  if checksum=$(retry_command get_checksum_from_manifest "$checksums_url" "$package_name" "30"); then
    if [[ -n "$checksum" ]] && [[ ${#checksum} -eq 64 ]]; then
      echo "$checksum"
      return 0
    fi
  fi

  return 1
}

# Brief: Install gum TUI tool from Charm
# Params: None
# Uses: _DEVBASE_TEMP, TOOL_VERSIONS, validate_var_set, command_exists, show_progress, get_gum_checksum, download_file (globals/functions)
# Returns: 0 on success/skip, 1 on failure
# Side-effects: Downloads and installs gum package (deb or rpm) with checksum verification
install_gum() {
  validate_var_set "_DEVBASE_TEMP" || return 1

  if command_exists gum; then
    local current_version
    current_version=$(gum --version 2>/dev/null | head -1 | awk '{print $NF}')
    show_progress success "gum already installed (${current_version})"
    return 0
  fi

  # Get version from packages.yaml or use default
  local version="${TOOL_VERSIONS[gum]:-2.0.1}"

  show_progress info "Installing gum ${version}..."

  # Determine architecture and package format
  local arch pkg_format
  pkg_format=$(_get_custom_pkg_format)
  arch=$(get_deb_arch) || {
    add_install_warning "Unsupported architecture for gum: $(uname -m)"
    return 1
  }

  # For rpm, architecture naming differs
  local rpm_arch="$arch"
  if [[ "$pkg_format" == "rpm" ]]; then
    rpm_arch=$(get_rpm_arch)
  fi

  local package_name gum_url gum_pkg
  if [[ "$pkg_format" == "deb" ]]; then
    package_name="gum_${version}_${arch}.deb"
  else
    package_name="gum-${version}-1.${rpm_arch}.rpm"
  fi
  gum_url="${DEVBASE_URL_GUM_RELEASES}/v${version}/${package_name}"
  gum_pkg="${_DEVBASE_TEMP}/${package_name}"

  # Get checksum for verification
  local gum_checksum
  if ! gum_checksum=$(get_gum_checksum "$version" "$package_name"); then
    add_install_warning "Could not fetch gum checksum - continuing without verification"
    gum_checksum=""
  fi

  if ! download_with_cache "$gum_url" "$gum_pkg" "$package_name" "gum" "" "$gum_checksum"; then
    add_install_warning "gum download failed - skipping"
    return 1
  fi

  # Install the package
  if _install_pkg_file "$gum_pkg"; then
    show_progress success "gum installed (${version})"
  else
    show_progress error "gum installation failed"
    return 1
  fi

  return 0
}
