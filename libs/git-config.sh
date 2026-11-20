#!/usr/bin/env bash

# SPDX-FileCopyrightText: 2026 Digg - Agency for Digital Government
# SPDX-License-Identifier: MIT

devbase_git_config() {
  local directory="${XDG_CONFIG_HOME:-$HOME/.config}/git"
  mkdir -p -- "$directory" || return 1
  [[ ! -L "$directory/devbase.conf" ]] || return 1
  (
    umask 077
    git config --file "$directory/devbase.conf" "$@"
  )
}

# Only remove an exact value from the named file, never from its includes.
remove_git_config_value() {
  local file="$1" key="$2" value="$3" status
  [[ -f "$file" && ! -L "$file" ]] || return 0
  if git config --file "$file" --no-includes --fixed-value --get-all "$key" "$value" >/dev/null; then
    git config --file "$file" --no-includes --fixed-value --unset-all "$key" "$value"
  else
    status=$?
    [[ $status == 1 ]]
  fi
}

# Relative includes can change meaning when moved. Even absolute includes can
# point back to the XDG entry point, directly or through another file. Leave
# legacy files with includes for manual review rather than guessing the graph.
can_move_legacy_git_config() {
  local file="$1"
  git config --file "$file" --no-includes --list >/dev/null || return 1
  if git config --file "$file" --no-includes --get-regexp '^(include|includeif\..*)\.path$' >/dev/null; then
    return 1
  else
    # Git returns 1 for no matching key; do not migrate on other errors.
    [[ $? == 1 ]]
  fi
}

# Keep existing XDG settings between managed defaults and user overrides.
configure_git_includes() (
  local directory="${XDG_CONFIG_HOME:-$HOME/.config}/git"
  local config="$directory/config" lock="$directory/config.lock"
  mkdir -p -- "$directory" || return 1
  install_file_if_missing /dev/null "$directory/user.conf" || return 1
  # Inspect the XDG entry point only after acquiring Git's lock, so a
  # concurrent Git writer cannot change the includes before we publish.
  (
    umask 077
    set -o noclobber
    : >"$lock"
  ) || return 1
  local existing="$config" candidate='' legacy_lock='' temporary
  trap 'for temporary in "$lock" "$candidate" "$legacy_lock"; do [[ -z "$temporary" ]] || rm -f -- "$temporary"; done' EXIT
  if [[ -L "$config" || (-e "$config" && ! -f "$config") ]]; then
    show_progress error "Cannot add Git includes to $config; configure them manually"
    return 1
  fi

  local legacy="$HOME/.gitconfig" migrated="$directory/.gitconfig"
  local migrate=false legacy_include=false managed=false personal=false includes=''
  if [[ -f "$config" ]]; then
    git config --file "$config" --no-includes --list >/dev/null || return 1
    includes=$(git config --file "$config" --no-includes --get-all include.path) || [[ $? == 1 ]] || return 1
    [[ $'\n'"$includes"$'\n' == *$'\ndevbase.conf\n'* ]] && managed=true
    [[ $'\n'"$includes"$'\n' == *$'\nuser.conf\n'* ]] && personal=true
    [[ $'\n'"$includes"$'\n' == *$'\n.gitconfig\n'* ]] && legacy_include=true
  fi
  if [[ -e "$legacy" || -L "$legacy" ]]; then
    if [[ -v GIT_CONFIG_GLOBAL ]]; then
      show_progress warning 'Leaving ~/.gitconfig in place because GIT_CONFIG_GLOBAL is set'
    elif [[ -f "$legacy" && ! -L "$legacy" && ! -e "$migrated" && ! -L "$migrated" ]] && can_move_legacy_git_config "$legacy"; then
      migrate=true
    else
      show_progress warning "Leaving ~/.gitconfig in place; review existing Git configuration before migrating it to $migrated"
    fi
  fi
  if [[ $managed == true && $personal == true && $migrate == false ]]; then return 0; fi

  if [[ $migrate == true ]]; then
    (
      umask 077
      set -o noclobber
      : >"$legacy.lock"
    ) || return 1
    legacy_lock="$legacy.lock"
    [[ -f "$legacy" && ! -L "$legacy" ]] && can_move_legacy_git_config "$legacy" || return 1
    local backup_root="${DEVBASE_BACKUP_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/devbase/backup}"
    local backup_dir
    mkdir -p -- "$backup_root" || return 1
    backup_dir=$(mktemp -d "$backup_root/git-config.XXXXXX") || return 1
    install -m 0600 -- "$legacy" "$backup_dir/.gitconfig" || return 1
    show_progress info "Backed up ~/.gitconfig to $backup_dir/.gitconfig"
  fi
  if [[ -f "$config" && ($managed == true || $personal == true || $legacy_include == true) ]]; then
    candidate=$(mktemp "$directory/.config.XXXXXX") || return 1
    cat -- "$config" >"$candidate" || return 1
    local include
    for include in devbase.conf .gitconfig user.conf; do
      if [[ $'\n'"$includes"$'\n' == *$'\n'"$include"$'\n'* ]]; then
        git config --file "$candidate" --fixed-value --unset-all include.path "$include" || return 1
      fi
    done
    existing="$candidate"
  fi
  {
    printf '[include]\n\tpath = devbase.conf\n'
    if [[ -f "$existing" ]]; then cat -- "$existing" || return 1; fi
    printf '\n[include]\n'
    if [[ $migrate == true || $legacy_include == true ]]; then printf '\tpath = .gitconfig\n'; fi
    printf '\tpath = user.conf\n'
  } >"$lock" || return 1
  mv -T -- "$lock" "$config" || return 1
  lock=''
  if [[ $migrate == true ]]; then
    # Publish the original without overwriting a destination created meanwhile.
    mv -nT -- "$legacy" "$migrated" || return 1
    if [[ -e "$legacy" || -L "$legacy" ]]; then
      show_progress warning "Leaving ~/.gitconfig in place; $migrated already exists"
    else
      show_progress success "Moved ~/.gitconfig to $migrated"
    fi
  fi
  show_progress info "DevBase writes Git defaults to $directory/devbase.conf; put your own settings in $directory/user.conf"
)
