#!/usr/bin/env bats

# SPDX-FileCopyrightText: 2026 Digg - Agency for Digital Government
# SPDX-License-Identifier: MIT

load 'libs/bats-support/load'
load 'libs/bats-assert/load'
load 'libs/bats-file/load'
load 'test_helper'

setup() {
  common_setup_isolated
  unset GIT_CONFIG_GLOBAL
  export DEVBASE_BACKUP_DIR="$TEST_DIR/backup"
  source_core_libs
  source "${DEVBASE_ROOT}/libs/utils.sh"
  source "${DEVBASE_ROOT}/libs/git-config.sh"
  git_dir="$XDG_CONFIG_HOME/git"
  mkdir -p "$git_dir"
}

teardown() {
  common_teardown
}

@test "legacy Git config is backed up and loaded between managed and personal settings" {
  devbase_git_config demo.value managed
  git config --file "$git_dir/config" demo.value existing-xdg
  git config --file "$HOME/.gitconfig" demo.value legacy
  git config --file "$git_dir/user.conf" demo.value personal
  cp "$HOME/.gitconfig" "$TEST_DIR/legacy-original"
  cp "$git_dir/user.conf" "$TEST_DIR/user-original"
  local user_inode
  user_inode=$(stat -c %i "$git_dir/user.conf")

  run configure_git_includes
  assert_success
  test ! -e "$HOME/.gitconfig"
  cmp "$TEST_DIR/legacy-original" "$git_dir/.gitconfig"
  local -a backups=("$DEVBASE_BACKUP_DIR"/git-config.*/.gitconfig)
  cmp "$TEST_DIR/legacy-original" "${backups[0]}"
  test "$(stat -c %a "${backups[0]}")" = 600

  run git config --file "$git_dir/config" --get-all include.path
  assert_output $'devbase.conf\n.gitconfig\nuser.conf'
  run git -C "$HOME" config --get-all demo.value
  assert_output $'managed\nexisting-xdg\nlegacy\npersonal'

  local config_inode
  config_inode=$(stat -c %i "$git_dir/config")
  run configure_git_includes
  assert_success
  test "$(stat -c %i "$git_dir/config")" = "$config_inode"
  test "$(stat -c %i "$git_dir/user.conf")" = "$user_inode"
  cmp "$TEST_DIR/user-original" "$git_dir/user.conf"
}

@test "fresh Git setup writes --global settings to XDG without creating a home gitconfig" {
  run configure_git_includes
  assert_success
  git config --global demo.destination xdg
  run git config --file "$git_dir/config" --get demo.destination
  assert_output xdg
  test ! -e "$HOME/.gitconfig"
  test ! -e "$git_dir/.gitconfig"
}

@test "legacy Git config with a relative include is left untouched" {
  git config --file "$HOME/.gitconfig" include.path relative.conf
  run configure_git_includes
  assert_success
  assert_output --partial 'Leaving ~/.gitconfig in place'
  test -f "$HOME/.gitconfig"
  test ! -e "$git_dir/.gitconfig"
}

@test "an explicit global Git config is not moved" {
  export GIT_CONFIG_GLOBAL="$HOME/.gitconfig"
  git config --global user.name 'Personal User'
  run configure_git_includes
  assert_success
  assert_output --partial 'because GIT_CONFIG_GLOBAL is set'
  test ! -e "$git_dir/.gitconfig"
  run git config --global --get user.name
  assert_success
  assert_output 'Personal User'
}

@test "Git installation defaults and summary read personal includes" {
  source "${DEVBASE_ROOT}/libs/defaults.sh"
  source "${DEVBASE_ROOT}/libs/summary.sh"
  unset DEVBASE_DEFAULT_GIT_AUTHOR DEVBASE_DEFAULT_GIT_EMAIL
  configure_git_includes
  devbase_git_config user.name 'Managed User'
  git config --file "$git_dir/user.conf" user.name 'Personal User'
  git config --file "$git_dir/user.conf" user.email 'personal@example.test'
  git config --file "$git_dir/user.conf" init.defaultBranch trunk
  git config --file "$git_dir/user.conf" gpg.format ssh

  run get_default_git_author
  assert_success
  assert_output 'Personal User'
  run get_default_git_email
  assert_success
  assert_output 'personal@example.test'
  run _summary_git_config
  assert_success
  assert_output --partial 'Name: Personal User'
  assert_output --partial 'Email: personal@example.test'
  assert_output --partial 'Default Branch: trunk'
  assert_output --partial 'SSH Sign: ssh'
}

@test "legacy Git config that includes the XDG entry point does not create a cycle" {
  git config --file "$git_dir/config" demo.value xdg
  git config --file "$HOME/.gitconfig" include.path "$git_dir/config"
  cp "$HOME/.gitconfig" "$TEST_DIR/legacy-original"

  run configure_git_includes
  assert_success
  assert_output --partial 'Leaving ~/.gitconfig in place'
  cmp "$TEST_DIR/legacy-original" "$HOME/.gitconfig"
  test ! -e "$git_dir/.gitconfig"
  run git -C "$HOME" config --get demo.value
  assert_success
  assert_output xdg
}

@test "legacy Git config with an absolute conditional include is left untouched" {
  git config --file "$HOME/.gitconfig" "includeIf.gitdir:$HOME/.path" "$git_dir/config"
  run configure_git_includes
  assert_success
  assert_output --partial 'Leaving ~/.gitconfig in place'
  test -f "$HOME/.gitconfig"
  test ! -e "$git_dir/.gitconfig"
}

@test "a concurrent XDG Git writer blocks migration without moving the old config" {
  git config --file "$HOME/.gitconfig" demo.value legacy
  printf 'existing lock\n' >"$git_dir/config.lock"
  run configure_git_includes
  assert_failure
  test -f "$HOME/.gitconfig"
  test ! -e "$git_dir/.gitconfig"
  test "$(cat "$git_dir/config.lock")" = 'existing lock'
}

@test "a conflicting migrated Git config is not overwritten" {
  git config --file "$HOME/.gitconfig" demo.value legacy
  git config --file "$git_dir/.gitconfig" demo.value existing
  run configure_git_includes
  assert_success
  assert_output --partial 'Leaving ~/.gitconfig in place'
  run git config --file "$git_dir/.gitconfig" --get demo.value
  assert_output existing
  test -f "$HOME/.gitconfig"
}
