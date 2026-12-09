# SPDX-FileCopyrightText: 2025 Digg - Agency for Digital Government
#
# SPDX-License-Identifier: CC0-1.0

# Quality checks and automation for devbase-core
# Run 'just' to see available commands

# Color variables
CYAN_BOLD := "\\033[1;36m"
GREEN := "\\033[1;32m"
BLUE := "\\033[1;34m"
MAGENTA := "\\033[1;35m"
NC := "\\033[0m"

# ==================================================================================== #
# DEFAULT - Show available recipes
# ==================================================================================== #

# Display available recipes
default:
    @printf "{{ CYAN_BOLD }} DevBase Core{{ NC }}\n"
    @printf "\n"
    @printf "Quick start: {{ GREEN }}just setup-devtools{{ NC }} | {{ BLUE }}just verify{{ NC }} | {{ MAGENTA }}just lint{{ NC }}\n"
    @printf "\n"
    @just --list --unsorted

# ==================================================================================== #
# SETUP - Development environment setup
# ==================================================================================== #

# ▪ Install devtools and tools (for CI)
[group('setup')]
install: setup-devtools
    @mise install

# ▪ Setup devtools (clone or update from XDG_DATA_HOME)
[group('setup')]
setup-devtools:
    @mise install

# Check required tools are installed
[group('setup')]
check-tools:
    @mise exec -- nanolinter check-tools --required-for-plan

# Install tools via mise
[group('setup')]
tools-install:
    #!/usr/bin/env bash
    set -euo pipefail
    printf '%s\n' "Install development tools" "mise install"
    mise install

# Update tools via mise
[group('setup')]
tools-update:
    #!/usr/bin/env bash
    set -euo pipefail
    printf '%s\n' "Update development tools" "mise upgrade && mise install"
    mise upgrade
    mise install

# ==================================================================================== #
# VERIFY - Quality assurance
# ==================================================================================== #

# ▪ Run all linters with summary
[group('verify')]
verify:
    @mise exec -- nanolinter verify

# Verify devbase installation
[group('verify')]
devbase-install-verify:
    #!/usr/bin/env bash
    set -euo pipefail
    printf '%s\n' "Verify devbase installation" "verify/verify-install-check.sh"
    ./verify/verify-install-check.sh

# ==================================================================================== #
# LINT - Code quality checks
# ==================================================================================== #

# ▪ Run all linters
[group('lint')]
lint:
    @mise exec -- nanolinter verify

# Lint version control hygiene (working tree, branch state, etc.)
[group('lint')]
lint-version-control:
    @mise exec -- nanolinter lint version-control

# Validate commit messages (gommitlint)
[group('lint')]
lint-commits:
    @mise exec -- nanolinter lint commits

# Scan for secrets (gitleaks)
[group('lint')]
lint-secrets:
    @mise exec -- nanolinter lint secrets

# Lint YAML files (yamlfmt)
[group('lint')]
lint-yaml:
    @mise exec -- nanolinter lint yaml

# Lint markdown files (rumdl)
[group('lint')]
lint-markdown:
    @mise exec -- nanolinter lint markdown

# Lint shell scripts (shellcheck)
[group('lint')]
lint-shell:
    @mise exec -- nanolinter lint shell

# Check shell formatting (shfmt)
[group('lint')]
lint-shell-fmt:
    @mise exec -- nanolinter lint shell-format

# Lint GitHub Actions (actionlint)
[group('lint')]
lint-actions:
    @mise exec -- nanolinter lint actions

# Check license compliance (reuse)
[group('lint')]
lint-license:
    @mise exec -- nanolinter lint license

# Lint containers
[group('lint')]
lint-container:
    @mise exec -- nanolinter lint container

# Lint XML files
[group('lint')]
lint-xml:
    @mise exec -- nanolinter lint xml

# ==================================================================================== #
# LINT-FIX - Auto-fix linting violations
# ==================================================================================== #

# ▪ Fix all auto-fixable issues
[group('lint-fix')]
lint-fix: lint-yaml-fix lint-markdown-fix lint-shell-fmt-fix
    #!/usr/bin/env bash
    set -euo pipefail
    printf '%s\n' "All auto-fixes completed"

# Fix YAML formatting
[group('lint-fix')]
lint-yaml-fix:
    @mise exec -- nanolinter lint yaml --fix

# Fix markdown formatting
[group('lint-fix')]
lint-markdown-fix:
    @mise exec -- nanolinter lint markdown --fix

# Fix shell formatting
[group('lint-fix')]
lint-shell-fmt-fix:
    @mise exec -- nanolinter lint shell-format --fix

# ==================================================================================== #
# TEST - Unit and integration testing
# ==================================================================================== #

# Regenerate docs/tools-matrix.adoc from dot/.config/devbase/packages.yaml
[group('docs')]
docs-tools-matrix:
    @./scripts/generate-tools-matrix.sh

# ▪ Run all tests
[group('test')]
test: _ensure-bats
    bats tests/

# Setup test dependencies (bats libraries)
[group('test')]
test-setup:
    @./tests/setup-bats-libs.sh

# Run tests with verbose output
[group('test')]
test-verbose: _ensure-bats
    bats --verbose-run tests/

# Run specific test file
[group('test')]
test-file file: _ensure-bats
    bats "tests/{{ file }}"

# Run tests matching a filter
[group('test')]
test-filter filter: _ensure-bats
    bats -f "{{ filter }}" tests/

# ==================================================================================== #
# INTERNAL
# ==================================================================================== #

[private]
_ensure-bats:
    #!/usr/bin/env bash
    set -uo pipefail
    if ! command -v bats &>/dev/null; then
        printf "Error: bats not installed. Run 'just test-setup' first.\n" >&2
        exit 1
    fi
    if [[ ! -f tests/libs/bats-support/load.bash ]]; then
        printf "Error: bats test libs missing. Run 'just test-setup' first.\n" >&2
        exit 1
    fi
