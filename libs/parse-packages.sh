#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2025 Digg - Agency for Digital Government
#
# SPDX-License-Identifier: MIT

# Parse packages.yaml and provide package lists for installers
# Requires: yq
#
# Package structure in packages.yaml:
#   common:  - packages with same name on all distros
#   apt:     - Ubuntu/Debian specific packages
#   dnf:     - Fedora/RHEL specific packages (experimental)

# Re-source guard: skip top-level init if already loaded
if [[ -n "${_DEVBASE_PARSE_PACKAGES_SOURCED:-}" ]]; then
  return 0
fi
_DEVBASE_PARSE_PACKAGES_SOURCED=1

# CRITICAL: yq is required for YAML parsing - fail fast if not available
if ! command -v yq &>/dev/null; then
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" >&2
  echo "ERROR: yq is required but not installed!" >&2
  echo "" >&2
  echo "yq is needed to parse packages.yaml configuration." >&2
  echo "This usually means mise failed to bootstrap yq." >&2
  echo "" >&2
  echo "To fix: Install yq manually or check mise installation:" >&2
  echo "  mise install aqua:mikefarah/yq" >&2
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" >&2
  _DEVBASE_PARSE_PACKAGES_SOURCED=""
  return 1
fi

# setup.sh loads these first in a normal run, so the sources below are usually
# no-ops. They matter when parse-packages.sh is sourced on its own, which both
# the installers and the tests do.
_parse_packages_libs="${DEVBASE_LIBS:-${DEVBASE_ROOT:-}/libs}"
declare -f require_env &>/dev/null || source "${_parse_packages_libs}/validation.sh"
declare -f show_progress &>/dev/null || source "${_parse_packages_libs}/ui/ui-helpers.sh"
declare -f get_default_packs &>/dev/null || source "${_parse_packages_libs}/defaults.sh"
declare -f is_wsl &>/dev/null || source "${_parse_packages_libs}/distro.sh"
unset _parse_packages_libs

# Global: Path to packages.yaml (set by caller or default)
PACKAGES_YAML="${PACKAGES_YAML:-${DEVBASE_DOT}/.config/devbase/packages.yaml}"
PACKAGES_CUSTOM_YAML="${PACKAGES_CUSTOM_YAML:-}"

# Selected packs (set by caller, space-separated)
SELECTED_PACKS="${SELECTED_PACKS:-}"

# Brief: Set up package YAML environment (shared by all package loaders)
# Params: None
# Uses: DEVBASE_DOT, DEVBASE_DEFAULT_PACKS, DEVBASE_SELECTED_PACKS, _DEVBASE_CUSTOM_PACKAGES (globals)
# Returns: 0 on success, 1 if packages.yaml not found
# Side-effects: Exports PACKAGES_YAML, SELECTED_PACKS, PACKAGES_CUSTOM_YAML; resets merge cache
_setup_package_yaml_env() {
  require_env DEVBASE_DOT || return 1
  export PACKAGES_YAML="${DEVBASE_DOT}/.config/devbase/packages.yaml"
  if [[ -z "${DEVBASE_SELECTED_PACKS:-}" ]]; then
    export DEVBASE_SELECTED_PACKS="$(get_default_packs)"
  fi
  export SELECTED_PACKS="${DEVBASE_SELECTED_PACKS}"

  if [[ -n "${_DEVBASE_CUSTOM_PACKAGES:-}" ]]; then
    require_env _DEVBASE_CUSTOM_PACKAGES || return 1
    if [[ -f "${_DEVBASE_CUSTOM_PACKAGES}/packages-custom.yaml" ]]; then
      export PACKAGES_CUSTOM_YAML="${_DEVBASE_CUSTOM_PACKAGES}/packages-custom.yaml"
    fi
  fi

  if [[ ! -f "$PACKAGES_YAML" ]]; then
    show_progress error "Package configuration not found: $PACKAGES_YAML"
    return 1
  fi

  # Reset merge cache so new env is picked up
  _MERGED_YAML=""
  return 0
}

# Cache for merged packages (avoids re-reading yaml repeatedly)
_MERGED_YAML=""

# Detected package manager (cached, can be pre-set by tests)
_PARSE_PKG_MANAGER="${_PARSE_PKG_MANAGER:-}"

# Brief: Get merged packages.yaml content (base + custom if exists)
# Returns: Merged YAML to stdout (cached after first call)
_get_merged_packages() {
  if [[ -n "$_MERGED_YAML" ]]; then
    echo "$_MERGED_YAML"
    return
  fi

  if [[ -n "$PACKAGES_CUSTOM_YAML" && -f "$PACKAGES_CUSTOM_YAML" ]]; then
    _MERGED_YAML=$(yq eval-all 'select(fileIndex == 0) * select(fileIndex == 1)' \
      "$PACKAGES_YAML" "$PACKAGES_CUSTOM_YAML") || return 1
  else
    _MERGED_YAML=$(cat "$PACKAGES_YAML") || return 1
  fi
  echo "$_MERGED_YAML"
}

# Brief: Get the package manager for current distro
# Returns: apt, dnf
_get_pkg_manager() {
  if [[ -n "$_PARSE_PKG_MANAGER" ]]; then
    printf '%s' "$_PARSE_PKG_MANAGER"
    return
  fi

  declare -f get_pkg_manager &>/dev/null || source "${DEVBASE_ROOT:?}/libs/distro.sh"
  _PARSE_PKG_MANAGER=$(get_pkg_manager)
  printf '%s' "$_PARSE_PKG_MANAGER"
}

# Brief: Check if package should be skipped based on tags
# Params: $1 = tags string (e.g., '["@skip-wsl"]' or '')
# Returns: 0 if should skip, 1 if should install
_should_skip() {
  local tags="$1"
  [[ -z "$tags" || "$tags" == "null" ]] && return 1
  [[ "$tags" == *"@skip-wsl"* ]] && is_wsl 2>/dev/null && return 0
  return 1
}

# Brief: Process packages from a yq path for system packages (apt/dnf)
# Params: $1=yaml content, $2=yq path (e.g., ".core.apt" or ".packs.java.common")
_process_system_packages() {
  local yaml="$1" path="$2"
  echo "$yaml" | yq -r "$path // {} | keys | .[]" 2>/dev/null | while read -r pkg; do
    [[ -z "$pkg" ]] && continue
    local tags
    tags=$(echo "$yaml" | yq -r "${path}[\"$pkg\"].tags // \"\"")
    _should_skip "$tags" || echo "$pkg"
  done
}

# Brief: Process packages from a yq path for apt type (backward compat alias)
# Params: $1=yaml content, $2=yq path (e.g., ".core.apt" or ".packs.java.apt")
_process_apt() {
  _process_system_packages "$@"
}

# Brief: Process packages from a yq path for snap type
# Params: $1=yaml content, $2=yq path
_process_snap() {
  local yaml="$1" path="$2"
  echo "$yaml" | yq -r "$path // {} | keys | .[]" 2>/dev/null | while read -r pkg; do
    [[ -z "$pkg" ]] && continue
    local tags options
    tags=$(echo "$yaml" | yq -r "${path}[\"$pkg\"].tags // \"\"")
    options=$(echo "$yaml" | yq -r "${path}[\"$pkg\"].options // \"\"")
    _should_skip "$tags" || echo "${pkg}|${options}"
  done
}

# Brief: Process packages from a yq path for mise type
# Params: $1=yaml content, $2=yq path
# Output: logical_name|tool_key|version, preserving identity across backends
# Returns: 0 on success, 1 on a YAML query failure
_process_mise() {
  local yaml="$1" path="$2"
  local tools tool
  tools=$(printf '%s\n' "$yaml" | yq -r "$path // {} | keys | .[]") || return 1
  while IFS= read -r tool; do
    [[ -z "$tool" ]] && continue
    local backend version tags tool_key
    # Scalar entries otherwise look like missing fields and silently drop tools.
    backend=$(printf '%s\n' "$yaml" | yq -er "${path}[\"$tool\"] | select(tag == \"!!map\") | .backend // \"\"") || return 1
    version=$(printf '%s\n' "$yaml" | yq -r "${path}[\"$tool\"].version // \"\"") || return 1
    tags=$(printf '%s\n' "$yaml" | yq -r "${path}[\"$tool\"].tags // \"\"") || return 1

    _should_skip "$tags" && continue

    # Build tool key for mise config
    if [[ -n "$backend" && "$backend" != "null" ]]; then
      tool_key="$backend"
    else
      tool_key="$tool"
    fi
    printf '%s|%s|%s\n' "$tool" "$tool_key" "$version"
  done <<<"$tools"
}

# Brief: Process packages from a yq path for custom type
# Params: $1=yaml content, $2=yq path
_process_custom() {
  local yaml="$1" path="$2"
  echo "$yaml" | yq -r "$path // {} | keys | .[]" 2>/dev/null | while read -r tool; do
    [[ -z "$tool" ]] && continue
    local version installer tags
    version=$(echo "$yaml" | yq -r "${path}[\"$tool\"].version // \"\"")
    installer=$(echo "$yaml" | yq -r "${path}[\"$tool\"].installer // \"\"")
    tags=$(echo "$yaml" | yq -r "${path}[\"$tool\"].tags // \"\"")
    _should_skip "$tags" && continue
    echo "${tool}|${version}|${installer}|${tags}"
  done
}

# Brief: Process packages from a yq path for vscode type
# Params: $1=yaml content, $2=yq path
_process_vscode() {
  local yaml="$1" path="$2"
  echo "$yaml" | yq -r "$path // {} | keys | .[]" 2>/dev/null | while read -r ext; do
    [[ -z "$ext" ]] && continue
    local version tags
    version=$(echo "$yaml" | yq -r "${path}[\"$ext\"].version // \"\"")
    tags=$(echo "$yaml" | yq -r "${path}[\"$ext\"].tags // \"\"")
    _should_skip "$tags" && continue
    echo "${ext}|${version}|${tags}"
  done
}

# Brief: Get system packages from core + selected packs for current distro
# Output: Package names, one per line
# Note: Reads both 'common' section and distro-specific section (apt/dnf)
get_system_packages() {
  local yaml pkg_mgr
  yaml=$(_get_merged_packages)
  pkg_mgr=$(_get_pkg_manager)

  # Core packages: common + distro-specific
  _process_system_packages "$yaml" ".core.common"
  _process_system_packages "$yaml" ".core.${pkg_mgr}"

  # Pack packages: common + distro-specific
  for pack in $SELECTED_PACKS; do
    _process_system_packages "$yaml" ".packs.${pack}.common"
    _process_system_packages "$yaml" ".packs.${pack}.${pkg_mgr}"
  done
}

# Brief: Get apt packages from core + selected packs (backward compatibility)
# Output: Package names, one per line
# Deprecated: Use get_system_packages() instead
get_apt_packages() {
  local yaml
  yaml=$(_get_merged_packages)

  # Old structure: .core.apt directly (no common section)
  # New structure: .core.common + .core.apt
  # Support both for backward compatibility
  _process_system_packages "$yaml" ".core.common"
  _process_system_packages "$yaml" ".core.apt"
  for pack in $SELECTED_PACKS; do
    _process_system_packages "$yaml" ".packs.${pack}.common"
    _process_system_packages "$yaml" ".packs.${pack}.apt"
  done
}

# Brief: Process packages from a yq path for flatpak type
# Params: $1=yaml content, $2=yq path
_process_flatpak() {
  local yaml="$1" path="$2"
  echo "$yaml" | yq -r "$path // {} | keys | .[]" 2>/dev/null | while read -r pkg; do
    [[ -z "$pkg" ]] && continue
    local tags remote
    tags=$(echo "$yaml" | yq -r "${path}[\"$pkg\"].tags // \"\"")
    remote=$(echo "$yaml" | yq -r "${path}[\"$pkg\"].remote // \"flathub\"")
    _should_skip "$tags" || echo "${pkg}|${remote}"
  done
}

# Brief: Get snap packages from core + selected packs
# Output: Lines of "package_name|options"
get_snap_packages() {
  local yaml
  yaml=$(_get_merged_packages)
  _process_snap "$yaml" ".core.snap"
  for pack in $SELECTED_PACKS; do
    _process_snap "$yaml" ".packs.${pack}.snap"
  done
}

# Brief: Get flatpak packages from core + selected packs
# Output: Lines of "app_id|remote"
get_flatpak_packages() {
  local yaml
  yaml=$(_get_merged_packages)
  _process_flatpak "$yaml" ".core.flatpak"
  for pack in $SELECTED_PACKS; do
    _process_flatpak "$yaml" ".packs.${pack}.flatpak"
  done
}

# Brief: Get app store packages for current distro (snap or flatpak)
# Output: Lines of "package|options" for snap or "app_id|remote" for flatpak
get_app_store_packages() {
  local app_store
  if declare -f get_app_store &>/dev/null; then
    app_store=$(get_app_store)
  elif [[ -f "${DEVBASE_ROOT:-}/libs/distro.sh" ]]; then
    # shellcheck source=distro.sh
    source "${DEVBASE_ROOT}/libs/distro.sh"
    app_store=$(get_app_store)
  else
    # Default to snap for Ubuntu
    app_store="snap"
  fi

  case "$app_store" in
  snap)
    get_snap_packages
    ;;
  flatpak)
    get_flatpak_packages
    ;;
  *)
    # No app store available (e.g., WSL)
    return 0
    ;;
  esac
}

# Brief: Get selected mise entries without losing logical tool identity
# Output: Lines of "logical_name|tool_key|version"
_get_mise_entries() {
  local yaml pack raw name tool_key version
  yaml=$(_get_merged_packages) || return 1
  # A later successful pack must not hide a failed core or pack query.
  raw=$(_process_mise "$yaml" ".core.mise") || return 1
  for pack in $SELECTED_PACKS; do
    local pack_entries
    pack_entries=$(_process_mise "$yaml" ".packs.${pack}.mise") || return 1
    if [[ -n "$pack_entries" ]]; then
      raw="${raw:+${raw}$'\n'}${pack_entries}"
    fi
  done
  # Deduplicate shared tools across packs (e.g., ai and codex both declare nono)
  # so generated [tools] sections remain valid TOML.
  local -A seen_keys=()
  while IFS='|' read -r name tool_key version; do
    [[ -z "$tool_key" ]] && continue
    [[ -n "${seen_keys[$tool_key]:-}" ]] && continue
    seen_keys["$tool_key"]=1
    printf '%s|%s|%s\n' "$name" "$tool_key" "$version"
  done <<<"$raw"
}

# Brief: Get mise installation specs from core + selected packs
# Output: Lines of "tool_key|version"
get_mise_packages() {
  local entries name tool_key version
  entries=$(_get_mise_entries) || return 1
  while IFS='|' read -r name tool_key version; do
    [[ -n "$name" ]] && printf '%s|%s\n' "$tool_key" "$version"
  done <<<"$entries"
  return 0
}

# Brief: Get custom tools from core + selected packs
# Output: Lines of "tool|version|installer|tags"
get_custom_packages() {
  local yaml
  yaml=$(_get_merged_packages)
  _process_custom "$yaml" ".core.custom"
  for pack in $SELECTED_PACKS; do
    _process_custom "$yaml" ".packs.${pack}.custom"
  done
}

# Brief: Get vscode extensions from core + selected packs
# Output: Lines of "extension_id|version|tags"
get_vscode_packages() {
  local yaml
  yaml=$(_get_merged_packages)
  _process_vscode "$yaml" ".core.vscode"
  for pack in $SELECTED_PACKS; do
    _process_vscode "$yaml" ".packs.${pack}.vscode"
  done
}

# Brief: Get available packs with descriptions
# Output: Lines of "pack_name|description"
get_available_packs() {
  local yaml
  yaml=$(_get_merged_packages)
  echo "$yaml" | yq -r '.packs | keys | .[]' | while read -r pack; do
    local desc
    desc=$(echo "$yaml" | yq -r ".packs.${pack}.description // \"\"")
    echo "${pack}|${desc}"
  done
}

# Brief: Get pack contents for display (primary tools only, with counts for secondary items)
# Params: $1 = pack name, $2 = show_vscode ("true" to show VS Code extensions, default "true")
# Output: Human-friendly list of main tools with summary of extras
get_pack_contents() {
  local pack="$1"
  local show_vscode="${2:-true}"
  local yaml pkg_mgr
  yaml=$(_get_merged_packages)
  pkg_mgr=$(_get_pkg_manager)

  # Get mise tool names (primary tools users care about)
  echo "$yaml" | yq -r ".packs.${pack}.mise // {} | keys | .[]" 2>/dev/null

  # Get custom installer names (GUI tools like IntelliJ, DBeaver)
  echo "$yaml" | yq -r ".packs.${pack}.custom // {} | keys | .[]" 2>/dev/null

  # Get vscode extension names with label (only if user chose to install extensions)
  if [[ "$show_vscode" == "true" ]]; then
    local ext
    while IFS= read -r ext; do
      [[ -n "$ext" ]] && echo "$ext (VS Code)"
    done < <(echo "$yaml" | yq -r ".packs.${pack}.vscode // {} | keys | .[]" 2>/dev/null)
  fi

  # Count system packages (common + distro-specific - build dependencies, less interesting to users)
  local common_count distro_count total_count
  common_count=$(echo "$yaml" | yq -r ".packs.${pack}.common // {} | keys | length" 2>/dev/null)
  distro_count=$(echo "$yaml" | yq -r ".packs.${pack}.${pkg_mgr} // {} | keys | length" 2>/dev/null)
  total_count=$((common_count + distro_count))
  [[ "$total_count" -gt 0 ]] && echo "+ ${total_count} system packages"

  return 0
}

# Brief: Get version of a specific tool from packages.yaml
# Params: $1 = tool name (e.g., "mise", "node", "vscode")
# Output: Version string
get_tool_version() {
  local tool="$1"
  local yaml version
  yaml=$(_get_merged_packages)

  # Check core.custom, core.mise, then packs
  for path in ".core.custom" ".core.mise"; do
    version=$(echo "$yaml" | yq -r "${path}[\"$tool\"].version // \"\"")
    [[ -n "$version" && "$version" != "null" ]] && echo "$version" && return
  done

  for pack in $SELECTED_PACKS; do
    for type in "custom" "mise"; do
      version=$(echo "$yaml" | yq -r ".packs.${pack}.${type}[\"$tool\"].version // \"\"")
      [[ -n "$version" && "$version" != "null" ]] && echo "$version" && return
    done
  done
}

# Brief: Get core language runtimes from selected packs
# Output: One runtime name per line
get_core_runtimes() {
  local -a runtimes=()
  for pack in $SELECTED_PACKS; do
    case "$pack" in
    java) runtimes+=(java maven gradle) ;;
    node) runtimes+=(node) ;;
    python) runtimes+=(python) ;;
    go) runtimes+=(go) ;;
    ruby) runtimes+=(ruby) ;;
    rust) runtimes+=(rust) ;;
    esac
  done
  printf '%s\n' "${runtimes[@]}"
}

# Brief: Generate the global mise configuration from packages.yaml
# Params: $1 = output file path
generate_mise_config() {
  local output_file="$1"

  if [[ -L "$output_file" ]]; then
    show_progress error "Refusing to generate mise config through symlink: $output_file"
    return 1
  fi

  # Resolve packages before writing so a failed parser cannot truncate output.
  local packages name tool_key version
  packages=$(_get_mise_entries) || return 1
  local template_config="${DEVBASE_DOT}/.config/mise/config.toml"
  local managed_header="# Managed by DevBase - generated from packages.yaml; do not edit."
  if ! grep -Fxq "$managed_header" "$template_config" 2>/dev/null; then
    printf '%s\n\n' "$managed_header" >"$output_file" || return 1
  else
    : >"$output_file" || return 1
  fi
  if [[ -f "$template_config" ]]; then
    awk '
      /^\[tools\]$/ { exit }
      { print }
    ' "$template_config" >>"$output_file" || return 1
  else
    cat >>"$output_file" <<'EOF' || return 1
[settings]
idiomatic_version_file_enable_tools = []
disable_update_warning = true
jobs = 6
yes = true
http_timeout = "90s"
minimum_release_age = "7d"
minimum_release_age_excludes = ["github:diggsweden/nono-wrapper"]
paranoid = true

[env]
HTTP_PROXY = "{{ get_env(name='HTTP_PROXY', default='') }}"
HTTPS_PROXY = "{{ get_env(name='HTTPS_PROXY', default='') }}"
NO_PROXY = "{{ get_env(name='NO_PROXY', default='') }}"
http_proxy = "{{ get_env(name='http_proxy', default='') }}"
https_proxy = "{{ get_env(name='https_proxy', default='') }}"
no_proxy = "{{ get_env(name='no_proxy', default='') }}"
PIP_INDEX_URL = "{{ get_env(name='PIP_INDEX_URL', default='') }}"
NPM_CONFIG_REGISTRY = "{{ get_env(name='NPM_CONFIG_REGISTRY', default='') }}"
RUBY_CONFIGURE_OPTS = "--with-openssl-dir=/usr"
EOF
  fi

  printf "\n[tools]\n" >>"$output_file" || return 1
  while IFS='|' read -r name tool_key version; do
    [[ -z "$tool_key" || -z "$version" ]] && continue
    if [[ "$tool_key" == *:* || "$tool_key" == *[* ]]; then
      echo "\"$tool_key\" = \"$version\""
    else
      echo "$tool_key = \"$version\""
    fi
  done <<<"$packages" >>"$output_file" || return 1

  # Mise removes its wrapper from command lookup before invoking the delegate.
  # nono-wrapper then selects the real agent, applying one sandbox and policy.
  # A missing delegate is an error, never a fallback to the raw agent.
  local agent
  for agent in opencode codex; do
    if grep -q "^${agent}|" <<<"$packages"; then
      if ! grep -q '^nono|' <<<"$packages"; then
        show_progress error "$agent requires the nono package"
        return 1
      fi
      printf '\n[wrappers.%s]\ncommand = "nono-wrapper"\nargs = ["%s"]\n' "$agent" "$agent" >>"$output_file" || return 1
    fi
  done

  _apply_mise_registry_settings "$output_file"
}

# Persist opt-in org settings in the managed global config. Bootstrap uses the
# same values through native environment variables, including --no-config calls.
_apply_mise_registry_settings() (
  local output_file="$1" expression='.'
  if [[ -n "${DEVBASE_MISE_URL_REPLACEMENTS:-}" ]]; then
    export DEVBASE_MISE_URL_REPLACEMENTS
    printf '%s\n' "$DEVBASE_MISE_URL_REPLACEMENTS" | yq -p=json -e \
      'tag == "!!map" and ([.[] | select(tag != "!!str")] | length == 0)' >/dev/null || return 1
    expression+=' | .settings.url_replacements = (strenv(DEVBASE_MISE_URL_REPLACEMENTS) | from_json) | .settings.use_versions_host_track = false'
  fi
  if [[ -n "${DEVBASE_MISE_PYTHON_COMPILE:-}" ]]; then
    [[ "$DEVBASE_MISE_PYTHON_COMPILE" == true || "$DEVBASE_MISE_PYTHON_COMPILE" == false ]] || return 1
    export DEVBASE_MISE_PYTHON_COMPILE
    expression+=' | .settings.python.compile = env(DEVBASE_MISE_PYTHON_COMPILE)'
  fi
  if [[ -n "${DEVBASE_RUSTUP_DIST_SERVER:-}" && -n "${DEVBASE_RUSTUP_UPDATE_ROOT:-}" ]]; then
    export DEVBASE_RUSTUP_DIST_SERVER DEVBASE_RUSTUP_UPDATE_ROOT
    # rustup is a subprocess: project/global [env] alone does not configure it.
    local tool
    for tool in rust core:rust; do
      expression+=" | (.tools.\"$tool\" | select(. != null))"
      expression+=' |= {"version": ., "install_env": {"RUSTUP_DIST_SERVER": strenv(DEVBASE_RUSTUP_DIST_SERVER), "RUSTUP_UPDATE_ROOT": strenv(DEVBASE_RUSTUP_UPDATE_ROOT)}}'
    done
  fi
  [[ "$expression" != '.' ]] || return 0

  local candidate
  candidate=$(mktemp "${output_file}.XXXXXX") || return 1
  trap 'rm -f -- "$candidate"' EXIT
  printf '%s\n\n' '# Managed by DevBase - generated from packages.yaml; do not edit.' >"$candidate" || return 1
  yq -p=toml -o=toml "$expression" "$output_file" >>"$candidate" || return 1
  mv -T -- "$candidate" "$output_file"
)
