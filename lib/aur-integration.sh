#!/bin/bash
# AUR Integration system for AURGen
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later

# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# AUR Integration functionality for AURGen

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

set -euo pipefail

# AUR Integration configuration variables
AUR_REPO_DIR=""
AUR_AUTO_PUSH=""
AUR_COMMIT_MESSAGE=""
AUR_GIT_USER_NAME=""
AUR_GIT_USER_EMAIL=""
AUR_SSH_KEY=""
AUR_VALIDATE_BEFORE_PUSH=""
# AUR search keywords, space-separated; empty leaves the AUR keywords alone.
AUR_KEYWORDS=""
# Flat file names in AUR_DIR that each deploy commits beside PKGBUILD and .SRCINFO.
AUR_EXTRA_FILES=()
# true lets deploy git rm tracked files that no longer back .SRCINFO or the configured lists.
AUR_PRUNE_EXTRA_FILES="false"
# True only after push_to_aur succeeds; aur-deploy must not claim a push otherwise.
AUR_PUSH_SUCCEEDED="false"
# True only after this deploy created a commit; --json reports it as committed.
AUR_COMMIT_CREATED="false"
# The [epoch:]pkgver-pkgrel the last deploy committed or previewed.
AUR_DEPLOY_VERSION=""
# Verdict of the last aur_probe_ssh call: ok, denied, hostkey, or unreachable.
AUR_SSH_PROBE=""

# The hints this library and its leaves print name the next command through
# aurgen_next_cmd from lib/helpers.sh, which keeps a -c config. Loaded without it,
# they still print a runnable command; sourcing helpers.sh later replaces this.
if ! declare -F aurgen_next_cmd >/dev/null; then
    aurgen_next_cmd() {
        printf 'aurgen'
    }
fi

# Static recipe checks, read-only status inspection and clone pull and rollback live
# in leaf libraries, each looked up on its own in LIB_INSTALL_DIR, then beside this
# file. A copy of this file sourced from a directory without a leaf (a test stub
# layered over the real library) keeps that leaf's functions an earlier source defined.
# Prints the directory holding leaf library $1, or nothing when neither directory has it
# but its functions $2... are already defined; fails naming the leaf otherwise.
# Usage: _aur_integration_leaf_dir <leaf> <function>...
_aur_integration_leaf_dir() {
    local leaf="$1" self_dir dir fn
    shift
    self_dir="$(dirname -- "${BASH_SOURCE[0]}")"
    for dir in "${LIB_INSTALL_DIR:-}" "$self_dir"; do
        if [[ -n "$dir" && -f "$dir/$leaf" ]]; then
            printf '%s' "$dir"
            return 0
        fi
    done
    for fn in "$@"; do
        if ! declare -F "$fn" >/dev/null; then
            printf 'aur-integration.sh: %s not found in %s\n' \
                "$leaf" "${LIB_INSTALL_DIR:+$LIB_INSTALL_DIR or }$self_dir" >&2
            return 1
        fi
    done
}
# Resolve every leaf before sourcing any, so the error names each missing one.
_aur_integration_missing=0
_aur_integration_recipe_dir="$(_aur_integration_leaf_dir aur-recipe-check.sh aur_srcinfo_field)" ||
    _aur_integration_missing=1
_aur_integration_status_dir="$(_aur_integration_leaf_dir aur-status-inspect.sh get_aur_status)" ||
    _aur_integration_missing=1
_aur_integration_sync_dir="$(_aur_integration_leaf_dir aur-clone-sync.sh pull_from_aur rollback_aur_repo)" ||
    _aur_integration_missing=1
unset -f _aur_integration_leaf_dir
if [[ "$_aur_integration_missing" == 1 ]]; then
    unset _aur_integration_missing _aur_integration_recipe_dir _aur_integration_status_dir \
        _aur_integration_sync_dir
    return 1
fi
if [[ -n "$_aur_integration_recipe_dir" ]]; then
    # shellcheck source=lib/aur-recipe-check.sh
    # shellcheck disable=SC1091
    . "$_aur_integration_recipe_dir/aur-recipe-check.sh" || return 1
fi
if [[ -n "$_aur_integration_status_dir" ]]; then
    # shellcheck source=lib/aur-status-inspect.sh
    # shellcheck disable=SC1091
    . "$_aur_integration_status_dir/aur-status-inspect.sh" || return 1
fi
if [[ -n "$_aur_integration_sync_dir" ]]; then
    # shellcheck source=lib/aur-clone-sync.sh
    # shellcheck disable=SC1091
    . "$_aur_integration_sync_dir/aur-clone-sync.sh" || return 1
fi
unset _aur_integration_missing _aur_integration_recipe_dir _aur_integration_status_dir \
    _aur_integration_sync_dir

# Load AUR integration configuration from aurgen.install.yaml
# Usage: load_aur_integration_config
# Only ~ and ~/ expand; ~user would become "$HOME"user, so refuse it.
# Usage: _aur_check_tilde <key> <value>
_aur_check_tilde() {
    # shellcheck disable=SC2088 # literal tilde comparison
    if [[ "$2" == '~'* && "$2" != '~' && "$2" != '~/'* ]]; then
        err "[aur-integration] Invalid configuration value for $1: $2 (use an absolute path, ~ or ~/...)"
        return 1
    fi
}

# Print the config file the aur_integration settings are read from.
# Usage: _aur_integration_config_path
_aur_integration_config_path() {
    local aur_config_file
    if declare -F aurgen_config_file >/dev/null 2>&1; then
        aur_config_file="$(aurgen_config_file)"
        # A dry run that staged the first-run import reads it, as the real run
        # reads the config its import writes. An explicit or saved config wins.
        if [[ -z "${AURGEN_CONFIG_FILE:-}" && ! -f "$aur_config_file" &&
              -n "${AURGEN_IMPORT_PREVIEW_CONFIG:-}" && -f "$AURGEN_IMPORT_PREVIEW_CONFIG" ]]; then
            aur_config_file="$AURGEN_IMPORT_PREVIEW_CONFIG"
        fi
    elif [[ -n "${AURGEN_CONFIG_FILE:-}" ]]; then
        aur_config_file="$AURGEN_CONFIG_FILE"
    else
        aur_config_file="$AUR_DIR/aurgen.install.yaml"
    fi
    printf '%s\n' "$aur_config_file"
}

# Set AUR_EXTRA_FILES from aur_integration.extra_files alone, leaving every other AUR_*
# setting as it is. Cleanup and the release collision check need only that list, so a
# bad deploy-only value (auto_push, ssh_key, keywords) must not block local or git runs;
# the section's structure, its key names and extra_files itself are still checked.
# Usage: load_aur_extra_files_config
load_aur_extra_files_config() {
    local aur_config_file
    aur_config_file="$(_aur_integration_config_path)" || return 1
    AUR_EXTRA_FILES=()
    [[ -f "$aur_config_file" ]] || return 0
    if [[ ! -r "$aur_config_file" ]]; then
        err "[aur-integration] AUR configuration file is not readable: $aur_config_file"
        return 1
    fi
    parse_aur_integration_config "$aur_config_file" extra_files
}

# Set AUR_REPO_DIR from aur_integration.aur_repo_dir alone (else its default), leaving every
# other AUR_* setting as it is. git mode reads the published pkgrel from a clone there, and a bad
# deploy-only value must not block a git run that does not deploy.
# Usage: load_aur_repo_dir_config
load_aur_repo_dir_config() {
    local aur_config_file
    aur_config_file="$(_aur_integration_config_path)" || return 1
    AUR_REPO_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/aurgen/aur"
    [[ -f "$aur_config_file" ]] || return 0
    if [[ ! -r "$aur_config_file" ]]; then
        err "[aur-integration] AUR configuration file is not readable: $aur_config_file"
        return 1
    fi
    parse_aur_integration_config "$aur_config_file" aur_repo_dir
}

load_aur_integration_config() {
    local aur_config_file
    aur_config_file="$(_aur_integration_config_path)" || return 1

    # Initialize with defaults
    # XDG data, not cache: the clones hold commits waiting to be pushed, and every user can write it.
    AUR_REPO_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/aurgen/aur"
    AUR_AUTO_PUSH="true"
    AUR_COMMIT_MESSAGE="Update to version {version}"
    AUR_GIT_USER_NAME=""
    AUR_GIT_USER_EMAIL=""
    AUR_SSH_KEY=""
    AUR_VALIDATE_BEFORE_PUSH="true"
    AUR_KEYWORDS=""
    AUR_EXTRA_FILES=()
    AUR_PRUNE_EXTRA_FILES="false"

    # Try to load from aur directory
    if [[ -f "$aur_config_file" ]]; then
        if [[ ! -r "$aur_config_file" ]]; then
            err "[aur-integration] AUR configuration file is not readable: $aur_config_file"
            return 1
        fi
        debug "[aur-integration] Loading AUR configuration from $aur_config_file"
        parse_aur_integration_config "$aur_config_file" || return 1
    else
        warn "[aur-integration] AUR configuration file not found, using defaults"
    fi
}

# Parse AUR integration configuration from YAML. With <only key>, every line is still
# checked for structure and a known key name, but only that key's value is read.
# Usage: parse_aur_integration_config <config_file> [only key]
parse_aur_integration_config() {
    local config_file="$1" only="${2:-}"
    local in_aur_section=0
    local key=""
    local value=""
    local LC_ALL=C
    local known_keys="aur_repo_dir, auto_push, commit_message, git_user_name, git_user_email, ssh_key, validate_before_push, keywords, extra_files, prune_extra_files"
    
    while IFS= read -r line || [[ -n "$line" ]]; do
        # Skip comments and empty lines
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        line="$(_yaml_strip_comment "$line")"
        [[ -z "${line// }" ]] && continue
        
        # Check for aur_integration section
        if [[ "$line" =~ ^aur_integration:[[:space:]]*$ ]]; then
            in_aur_section=1
            continue
        fi
        
        # Exit aur_integration section when we hit another top-level line
        if (( in_aur_section )) && [[ "$line" != [[:space:]]* ]]; then
            in_aur_section=0
            continue
        fi
        
        # Parse aur_integration settings
        if (( in_aur_section )); then
            if [[ ! "$line" =~ ^[[:space:]]+([^:]+):[[:space:]]*(.*)$ ]]; then
                err "[aur-integration] Invalid aur_integration entry: $(_yaml_trim "$line")"
                return 1
            fi
            key="$(_yaml_trim "${BASH_REMATCH[1]}")"
            value="$(_yaml_trim "$(_yaml_unquote "$(_yaml_trim "${BASH_REMATCH[2]}")")")"
            case "$key" in
                aur_repo_dir|auto_push|commit_message|git_user_name|git_user_email|ssh_key|validate_before_push|keywords|extra_files|prune_extra_files|backup_existing) ;;
                *)
                    err "[aur-integration] Unknown aur_integration key '$key'; known keys: $known_keys"
                    return 1
                    ;;
            esac
            # An empty value keeps the default: an empty aur_repo_dir would put clones under /.
            [[ -n "$value" ]] || continue
            [[ -z "$only" || "$key" == "$only" ]] || continue
            case "$key" in
                auto_push|validate_before_push|prune_extra_files)
                    value="${value,,}"
                    case "$value" in
                        true|false) ;;
                        *) err "[aur-integration] Invalid configuration value for $key: expected true or false"; return 1 ;;
                    esac
                    ;;
            esac
            case "$key" in
                # update_checksums and generate_srcinfo cd into aur/, so a relative
                # clone dir would be reread there. ~ is expanded first; an absolute
                # path (including one that ~ produced) is kept as written.
                aur_repo_dir)
                    _aur_check_tilde aur_repo_dir "$value" || return 1
                    AUR_REPO_DIR="${value/#\~/$HOME}"
                    if [[ "$AUR_REPO_DIR" != /* ]]; then
                        AUR_REPO_DIR="$(realpath -m -- "${PROJECT_ROOT:-$PWD}/${AUR_REPO_DIR}")"
                    fi
                    ;;
                auto_push) AUR_AUTO_PUSH="$value" ;;
                commit_message) AUR_COMMIT_MESSAGE="$value" ;;
                git_user_name) AUR_GIT_USER_NAME="$value" ;;
                git_user_email) AUR_GIT_USER_EMAIL="$value" ;;
                ssh_key)
                    _aur_check_tilde ssh_key "$value" || return 1
                    AUR_SSH_KEY="$value"
                    ;;
                validate_before_push) AUR_VALIDATE_BEFORE_PUSH="$value" ;;
                keywords) _aur_parse_keywords "$value" || return 1 ;;
                extra_files) _aur_parse_extra_files "$value" || return 1 ;;
                prune_extra_files)
                    # shellcheck disable=SC2034 # Read by lib/aur-recipe-check.sh, lib/aur-status-inspect.sh and lib/modes/config.sh.
                    AUR_PRUNE_EXTRA_FILES="$value"
                    ;;
                backup_existing) ;;
            esac
        fi
    done < "$config_file"
    [[ -z "$only" ]] || return 0

    debug "[aur-integration] Loaded configuration:"
    debug "[aur-integration]   AUR_REPO_DIR: $AUR_REPO_DIR"
    debug "[aur-integration]   AUR_AUTO_PUSH: $AUR_AUTO_PUSH"
    debug "[aur-integration]   AUR_COMMIT_MESSAGE: $AUR_COMMIT_MESSAGE"
}

# Split a flow list [a, b] or a space- or comma-separated scalar into words.
# Usage: _aur_split_config_words <array-var> <value>
_aur_split_config_words() {
    local -n _config_words="$1"
    local value="$2" item
    local -a flow_items=() parts=()
    _config_words=()
    if [[ "$value" == '['*']' ]]; then
        _yaml_split_commas flow_items "${value:1:${#value}-2}"
        for item in "${flow_items[@]}"; do
            parts+=("$(_yaml_unquote "$(_yaml_trim "$item")")")
        done
    else
        parts=("$value")
    fi
    for item in "${parts[@]}"; do
        read -ra flow_items <<< "${item//,/ }"
        _config_words+=("${flow_items[@]}")
    done
}

# Set AUR_KEYWORDS from a flow list [a, b] or a space- or comma-separated scalar.
# Words are lowercased and de-duplicated. Each word must start with a letter or
# digit and carry no shell characters, since ssh hands them to a remote command.
# Usage: _aur_parse_keywords <value>
_aur_parse_keywords() {
    local LC_ALL=C
    local word
    local -a config_words=() words=()
    local -A seen=()
    _aur_split_config_words config_words "$1"
    for word in "${config_words[@]}"; do
        word="${word,,}"
        if [[ ! "$word" =~ ^[a-z0-9][a-z0-9._+-]*$ ]]; then
            err "[aur-integration] Invalid configuration value for keywords: $word (use letters, digits, '.', '_', '+' and '-', starting with a letter or digit)"
            return 1
        fi
        [[ -z "${seen[$word]:-}" ]] || continue
        seen[$word]=1
        words+=("$word")
    done
    AUR_KEYWORDS="${words[*]}"
}

# Set AUR_EXTRA_FILES from a flow list [a, b] or a space- or comma-separated scalar.
# Each entry is a flat file name in AUR_DIR: no directory, no leading dot, and not
# PKGBUILD, which deploy always stages from the generated recipe.
# Usage: _aur_parse_extra_files <value>
_aur_parse_extra_files() {
    local LC_ALL=C
    local name
    local -a config_words=() names=()
    local -A seen=()
    _aur_split_config_words config_words "$1"
    for name in "${config_words[@]}"; do
        if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ || "$name" == PKGBUILD ]]; then
            err "[aur-integration] Invalid configuration value for extra_files: $name (use a file name in aur/ made of letters, digits, '.', '_', '+' and '-', starting with a letter or digit, other than PKGBUILD)"
            return 1
        fi
        [[ -z "${seen[$name]:-}" ]] || continue
        seen[$name]=1
        names+=("$name")
    done
    # shellcheck disable=SC2034 # Read by lib/aur-recipe-check.sh, lib/modes/config.sh and lib/modes/doctor.sh.
    AUR_EXTRA_FILES=("${names[@]}")
}

# A hook's repository variables override git -C. Clear them only for commands on the AUR clone.
_aur_in_clone_env() (
    local git_local_vars git_var localvar_unset_flag=-u
    git_local_vars=$(command git rev-parse --local-env-vars) || return 1
    # Remove shadowed bindings too when a shell function calls the library.
    shopt -q localvar_unset && localvar_unset_flag=-s
    shopt -u localvar_unset
    while IFS= read -r git_var; do
        while declare -p "$git_var" >/dev/null 2>&1; do
            if [[ -R "$git_var" ]]; then
                unset -n "$git_var" || return 1
            else
                unset -v "$git_var" || return 1
            fi
        done
    done <<< "$git_local_vars"
    shopt "$localvar_unset_flag" localvar_unset
    # A deploy stages in its own index (_aur_open_deploy_index) and leaves the clone's untouched.
    [[ -z "${_AUR_CLONE_INDEX:-}" ]] || export GIT_INDEX_FILE="$_AUR_CLONE_INDEX"
    "$@"
)

_aur_clone_git() {
    _aur_in_clone_env git -C "$@"
}

# --show-cdup prints an empty line at the root. --show-toplevel requires a worktree.
aur_is_clone_root() {
    local paths
    [[ ! -L "$1" && -e "$1/.git" ]] || return 1
    paths=$(_aur_clone_git "$1" rev-parse --show-cdup --show-toplevel 2>/dev/null) || return 1
    [[ -z "${paths%%$'\n'*}" ]]
}

# Git lists the main worktree and every linked worktree, including prunable ones.
_aur_is_only_worktree() {
    local count
    count=$(_aur_clone_git "$1" worktree list --porcelain -z | LC_ALL=C grep -zc '^worktree ') || return 1
    [[ "$count" == 1 ]]
}

# Check if AUR repository exists for the package
# Usage: check_aur_repo_exists <pkgname>
# Returns: 0 if exists, 1 if not
check_aur_repo_exists() {
    local pkgname="$1"
    local aur_repo_path="$AUR_REPO_DIR/$pkgname"
    _aur_validate_clone_target "$pkgname" || return 1

    if aur_is_clone_root "$aur_repo_path"; then
        debug "[aur-integration] AUR repository exists: $aur_repo_path"
        return 0
    else
        debug "[aur-integration] AUR repository does not exist: $aur_repo_path"
        return 1
    fi
}

# Resolve aur_integration.ssh_key relative to PROJECT_ROOT (or PWD).
# Usage: aur_ssh_key_path <var-name>
aur_ssh_key_path() {
    local -n _aur_ssh_path_out="$1"
    _aur_ssh_path_out=""
    [[ -n "${AUR_SSH_KEY:-}" ]] || return 0
    local _aur_ssh_raw="$AUR_SSH_KEY"
    # shellcheck disable=SC2088 # literal tilde comparison
    if [[ "$_aur_ssh_raw" == '~' ]]; then
        _aur_ssh_raw="$HOME"
    elif [[ "$_aur_ssh_raw" == '~/'* ]]; then
        _aur_ssh_raw="$HOME/${_aur_ssh_raw:2}"
    fi
    if [[ "$_aur_ssh_raw" != /* ]]; then
        _aur_ssh_raw="${PROJECT_ROOT:-$PWD}/$_aur_ssh_raw"
    fi
    _aur_ssh_path_out="$_aur_ssh_raw"
}

# Same key file git uses. Empty means ssh's own configuration.
# A value that is not a path is still one argument: evaluating it would run
# whatever the config file contained.
# With --quiet, suppress the missing-key warning, return 1 when the configured
# key is absent, and optionally store the resolved path in <path-var>.
# Usage: aur_resolve_ssh_key [--quiet] <var-name> [path-var]
aur_resolve_ssh_key() {
    local _aur_res_quiet=0
    if [[ "${1:-}" == --quiet ]]; then
        _aur_res_quiet=1
        shift
    fi
    local -n _aur_ssh_key_out="$1"
    local _aur_res_path_var="${2:-}"
    local _aur_res_expanded=""
    _aur_ssh_key_out=""
    aur_ssh_key_path _aur_res_expanded
    if [[ -n "$_aur_res_path_var" ]]; then
        local -n _aur_ssh_candidate_out="$_aur_res_path_var"
        _aur_ssh_candidate_out="$_aur_res_expanded"
    fi
    [[ -n "$_aur_res_expanded" ]] || return 0
    if [[ -f "$_aur_res_expanded" ]]; then
        _aur_ssh_key_out="$_aur_res_expanded"
        return 0
    fi
    if (( _aur_res_quiet )); then
        return 1
    fi
    warn "[aur-integration] ssh_key ${AUR_SSH_KEY} does not exist; using the ssh configuration"
}

# Append core.sshCommand only when the configured key is a real file.
# Usage: aur_apply_ssh_key <array-name>
aur_apply_ssh_key() {
    local -n _git_cmd="$1"
    local key=""
    aur_resolve_ssh_key key
    [[ -n "$key" ]] || return 0
    _git_cmd+=(-c "core.sshCommand=ssh -o IdentitiesOnly=yes -i $(printf %q "$key")")
    debug "[aur-integration] Using SSH key: $AUR_SSH_KEY"
}

# Build a non-interactive ssh argv for an AUR SSH interface command.
# Usage: _aur_ssh_argv <array-name> <command> [args...]
_aur_ssh_argv() {
    local -n _ssh_argv="$1"
    shift
    local key=""
    aur_resolve_ssh_key key
    # StrictHostKeyChecking=yes: an ssh_config accept-new must not record the key here.
    _ssh_argv=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes)
    if [[ -n "$key" ]]; then
        _ssh_argv+=(-o IdentitiesOnly=yes -i "$key")
    fi
    _ssh_argv+=(aur@aur.archlinux.org "$@")
}

# Set the AUR search keywords of a package base to AUR_KEYWORDS. Keywords live on
# the AUR only, outside PKGBUILD and .SRCINFO. A failure is a warning: the push
# before it has already succeeded. A dry run names the keywords and calls nothing.
# Usage: aur_set_keywords <pkgname>
aur_set_keywords() {
    local pkgname="$1" output="" first_line=""
    local -a words=() ssh_cmd=()
    read -ra words <<< "${AUR_KEYWORDS:-}"
    (( ${#words[@]} )) || return 0
    if (( ${dry_run:-0} )); then
        log "[aur-integration] (dry run) would set AUR keywords: ${words[*]}"
        return 0
    fi
    _aur_ssh_argv ssh_cmd set-keywords "$pkgname" "${words[@]}"
    if output=$("${ssh_cmd[@]}" 2>&1 </dev/null); then
        log "[aur-integration] Set AUR keywords for $pkgname: ${words[*]}"
        return 0
    fi
    first_line="${output%%$'\n'*}"
    warn "[aur-integration] Could not set AUR keywords for $pkgname${first_line:+ ($first_line)}; run: ssh aur@aur.archlinux.org set-keywords $pkgname ${words[*]}"
    return 0
}

# Print the package bases the AUR account maintains, one per line. The AUR's
# list-repos prefixes each name with a blank, or with '*' while its
# repository is still empty. Fails when ssh fails.
# Usage: aur_list_repos
aur_list_repos() {
    local -a ssh_cmd=()
    _aur_ssh_argv ssh_cmd list-repos
    local output="" line=""
    output=$("${ssh_cmd[@]}" 2>/dev/null) || return 1
    while IFS= read -r line; do
        line="${line#"${line%%[![:blank:]]*}"}"
        line="${line#\*}"
        line="${line%$'\r'}"
        [[ -n "$line" ]] && printf '%s\n' "$line"
    done <<< "$output"
    return 0
}

# Print the remediation for an AUR SSH permission denial. When ssh_key resolves
# and <key>.pub sits beside it, name both files (shell-quoted) so the right public
# key gets added; otherwise print the generic text.
# Usage: aur_ssh_denied_hint
aur_ssh_denied_hint() {
    local key="" quoted=""
    if aur_resolve_ssh_key --quiet key && [[ -n "$key" && -f "$key.pub" ]]; then
        printf -v quoted '%q' "$key"
        printf '%s\n' "add the public key in $quoted.pub at https://aur.archlinux.org/account, or load $quoted into ssh-agent (ssh-add $quoted)"
        return 0
    fi
    printf '%s\n' "add your public key at https://aur.archlinux.org/account, or load the key into ssh-agent (ssh-add)"
}

# Non-interactive check of the AUR account. Returns 0 either way: a failed
# check must not abort aur-init. An unknown host key is reported, not accepted.
# Also sets AUR_SSH_PROBE to ok, denied, hostkey, or unreachable.
# Usage: aur_probe_ssh
aur_probe_ssh() {
    AUR_SSH_PROBE=""
    local -a ssh_cmd=()
    _aur_ssh_argv ssh_cmd help

    local output=""
    local status=0
    output=$("${ssh_cmd[@]}" 2>&1) || status=$?
    if (( status == 0 )); then
        AUR_SSH_PROBE="ok"
        log "AUR SSH: ok"
        return 0
    fi
    if [[ "$output" == *"Permission denied"* ]]; then
        AUR_SSH_PROBE="denied"
        local denied_hint=""
        denied_hint="$(aur_ssh_denied_hint)"
        warn "AUR SSH: permission denied: $denied_hint"
    elif [[ "$output" == *"Host key verification failed"* ]]; then
        AUR_SSH_PROBE="hostkey"
        warn "AUR SSH: host key verification failed: connect once with ssh aur@aur.archlinux.org to verify the key"
    else
        # shellcheck disable=SC2034 # read by doctor.sh and callers of aur_probe_ssh
        AUR_SSH_PROBE="unreachable"
        local first="${output%%$'\n'*}"
        warn "AUR SSH: unreachable: ${first}"
    fi
    return 0
}

_aur_validate_package_name() {
    local LC_ALL=C
    if [[ ! "$1" =~ ^[a-z0-9@_+][a-z0-9@._+-]*$ ]]; then
        err "[aur-integration] Invalid AUR package name: $1"
        return 1
    fi
}

_aur_mountinfo_unescape() {
    local -n _mountinfo_field="$1"
    _mountinfo_field="${_mountinfo_field//\\040/ }"
    _mountinfo_field="${_mountinfo_field//\\011/$'\t'}"
    _mountinfo_field="${_mountinfo_field//\\012/$'\n'}"
    _mountinfo_field="${_mountinfo_field//\\134/\\}"
}

# Locate a canonical path inside its filesystem through the innermost visible mount, so
# paths reached through different bind mounts compare by device and filesystem-relative path.
# Usage: _aur_fs_location <canonical-path> <device-var> <location-var>
_aur_fs_location() {
    local path="$1" _fs_id _fs_parent _fs_dev _fs_root _fs_point _fs_rest
    local best_dev="" best_root="" best_point="" found=0 suffix
    local -n _fs_location_dev="$2" _fs_location_path="$3"
    [[ -r /proc/self/mountinfo ]] || return 1
    while IFS=' ' read -r _fs_id _fs_parent _fs_dev _fs_root _fs_point _fs_rest; do
        _aur_mountinfo_unescape _fs_point
        if [[ "$_fs_point" == / || "$path" == "$_fs_point" || "$path" == "$_fs_point"/* ]] &&
            ((${#_fs_point} >= ${#best_point})); then
            # A later entry at the same mount point is stacked on top of the earlier one.
            _aur_mountinfo_unescape _fs_root
            best_dev="$_fs_dev" best_root="$_fs_root" best_point="$_fs_point" found=1
        fi
    done < /proc/self/mountinfo
    ((found)) || return 1
    if [[ "$best_point" == / ]]; then
        suffix="$path"
    else
        suffix="${path#"$best_point"}"
    fi
    _fs_location_dev="$best_dev"
    _fs_location_path="${best_root%/}$suffix"
    _fs_location_path="${_fs_location_path:-/}"
}

# Locks are per package name. Only initialization can replace a symlink itself.
_aur_validate_clone_target() {
    _aur_validate_package_name "$1" || return 1
    if [[ -z "$AUR_REPO_DIR" ]]; then
        err "[aur-integration] AUR repository directory is not configured"
        return 1
    fi
    if [[ "${2:-}" != --init && -L "$AUR_REPO_DIR/$1" ]]; then
        err "[aur-integration] Refusing to use the symlinked AUR clone at $AUR_REPO_DIR/$1"
        return 1
    fi
    # Replacement, rollback and deployment would move, reset or clean the project itself.
    # The entry is resolved through its parent: a symlink entry is replaced, never followed.
    local clone_dir project_dir
    clone_dir=$(realpath -m -- "$AUR_REPO_DIR") || return 1
    clone_dir="${clone_dir%/}/$1"
    project_dir=$(realpath -m -- "${PROJECT_ROOT:-$PWD}") || return 1
    local contains_project=0 ancestor clone_dev clone_loc project_dev project_loc
    if [[ "$project_dir" == "$clone_dir" || "$project_dir" == "$clone_dir"/* ]]; then
        contains_project=1
    elif [[ -e "$clone_dir" && ! ( "${2:-}" == --init && -L "$clone_dir" ) ]]; then
        # A bind mount shows the same directory under another path: compare filesystem identity.
        ancestor="$project_dir"
        while :; do
            if [[ "$clone_dir" -ef "$ancestor" ]]; then
                contains_project=1
                break
            fi
            [[ "$ancestor" == / ]] && break
            ancestor="${ancestor%/*}"
            ancestor="${ancestor:-/}"
        done
        # A bind mount of the project alone hides its backing parents from that walk.
        if ((!contains_project)) && _aur_fs_location "$clone_dir" clone_dev clone_loc &&
            _aur_fs_location "$project_dir" project_dev project_loc &&
            [[ "$clone_dev" == "$project_dev" && ( "$clone_loc" == / || "$project_loc" == "$clone_loc" ||
                "$project_loc" == "$clone_loc"/* ) ]]; then
            contains_project=1
        fi
    fi
    if ((contains_project)); then
        err "[aur-integration] Refusing to use $AUR_REPO_DIR/$1 as the AUR clone: it is or contains the project at $project_dir. Set aur_integration.aur_repo_dir in aurgen.install.yaml to another directory."
        return 1
    fi
}

# Run a clone operation in the calling shell so its results reach the caller.
# Keep the per-package lock file even when the clone is moved or replaced.
_aur_with_clone_lock() {
    local lock_mode=""
    case "$1" in
        --read-only|--init) lock_mode="$1"; shift ;;
    esac
    _aur_validate_clone_target "$2" "$lock_mode" || return 1
    local lock_dir="$AUR_REPO_DIR/.aurgen-locks"
    local lock_path="$lock_dir/$2"
    # A background subshell inherits the descriptor but starts a separate operation.
    if [[ "${_aur_clone_lock_owner:-}" == "$BASHPID" && "$lock_path" -ef "/proc/self/fd/${_aur_clone_lock_fd:-}" ]]; then
        "$@"
        return $?
    fi
    local _aur_clone_lock_fd _aur_clone_lock_owner="$BASHPID" rc=0
    if [[ "$lock_mode" == --read-only ]]; then
        # Honor an existing lock without creating one for a preview.
        if [[ ! -e "$lock_path" ]]; then
            "$@"
            return $?
        fi
        exec {_aur_clone_lock_fd}<"$lock_path" || return 1
    elif ! mkdir -p -- "$lock_dir" 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
        err "[aur-integration] Cannot create $lock_dir. Set aur_integration.aur_repo_dir in aurgen.install.yaml to a writable directory."
        return 1
    elif ! exec {_aur_clone_lock_fd}>>"$lock_path"; then
        err "[aur-integration] Cannot open AUR clone lock $lock_path"
        return 1
    fi
    if aurgen_lock_output "$_aur_clone_lock_fd" "$lock_path"; then
        "$@" || rc=$?
        # Git may have passed the descriptor to a background helper.
        flock -u "$_aur_clone_lock_fd"
    else
        err "[aur-integration] AUR clone $AUR_REPO_DIR/$2 is locked by another operation. Retry when it finishes."
        rc=1
    fi
    exec {_aur_clone_lock_fd}>&-
    return "$rc"
}

# mv -n can return success when it skips an existing destination.
_aur_move_if_absent() {
    mv -nT -- "$1" "$2" 2>>"${AURGEN_ERROR_LOG:-/dev/null}" && [[ ! -e "$1" && ! -L "$1" ]]
}

# stat without -L identifies the directory entry, including a dangling symlink.
_aur_entry_identity() {
    local identity
    identity=$(stat -c '%d:%i' -- "$1") || return 1
    if [[ -n "${2:-}" && "$identity" != "$2" ]]; then
        err "[aur-init] The entry at $1 changed during reinitialization"
        return 1
    fi
    printf '%s\n' "$identity"
}

_aur_check_replacement_worktrees() {
    if aur_is_clone_root "$1" && ! _aur_is_only_worktree "$1"; then
        err "[aur-init] Refusing to replace $1 unless it is the only registered Git worktree"
        return 1
    fi
}

# A clone of an empty AUR repo starts on init.defaultBranch, but every push goes
# to master: make the unborn branch master so @{u} resolves after the first push.
# A clone with commits keeps the branch its remote HEAD names.
_aur_track_master_if_unborn() {
    local clone="$1" head_ref
    head_ref=$(_aur_clone_git "$clone" symbolic-ref -q HEAD 2>/dev/null) || return 0
    [[ "$head_ref" != refs/heads/master ]] || return 0
    ! _aur_clone_git "$clone" rev-parse -q --verify HEAD >/dev/null 2>&1 || return 0
    if ! _aur_clone_git "$clone" symbolic-ref HEAD refs/heads/master 2>>"${AURGEN_ERROR_LOG:-/dev/null}" ||
        ! _aur_clone_git "$clone" config branch.master.remote origin 2>>"${AURGEN_ERROR_LOG:-/dev/null}" ||
        ! _aur_clone_git "$clone" config branch.master.merge refs/heads/master 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
        err "[aur-integration] Failed to point the empty clone at master: $clone"
        return 1
    fi
    if [[ "$head_ref" == refs/heads/?* ]]; then
        _aur_clone_git "$clone" config --remove-section "branch.${head_ref#refs/heads/}" >/dev/null 2>&1 || true
    fi
    return 0
}

# Initialize new AUR repository
# Usage: init_aur_repo <pkgname> [replace [device:inode]]
init_aur_repo() {
    _aur_with_clone_lock --init _aur_init_repo "$@"
}

_aur_init_repo() (
    local pkgname="$1"
    local aur_repo_path="$AUR_REPO_DIR/$pkgname"
    
    log "[aur-integration] Initializing AUR repository: $aur_repo_path"

    local entry_id=""
    if [[ "${2:-}" == replace ]]; then
        entry_id=$(_aur_entry_identity "$aur_repo_path" "${3:-}") || return 1
        _aur_check_replacement_worktrees "$aur_repo_path" || return 1
    elif [[ -L "$aur_repo_path" || -e "$aur_repo_path" ]]; then
        err "[aur-integration] Destination already exists at $aur_repo_path; move/remove it or run '$(aurgen_next_cmd) aur-init' to reinitialize"
        return 1
    fi
    
    local staging_parent staging
    if ! staging_parent=$(mktemp -d -- "$AUR_REPO_DIR/.aur-clone.XXXXXX"); then
        err "[aur-integration] Cannot create a staging directory in $AUR_REPO_DIR"
        return 1
    fi
    trap 'rm -rf -- "$staging_parent"' EXIT
    staging="$staging_parent/$pkgname"
    
    # Anonymous https clone; only the push needs the ssh key. The push URL is
    # set by the clone itself, so no clone is left without it. --origin overrides
    # clone.defaultRemoteName from the user's Git config; every later step names origin.
    # Let Git create the checkout beneath the private parent so it inherits ordinary permissions.
    if ! _aur_in_clone_env git clone --origin origin -c "remote.origin.pushurl=ssh://aur@aur.archlinux.org/$pkgname.git" \
        "https://aur.archlinux.org/$pkgname.git" "$staging" 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
        err "[aur-integration] Failed to clone AUR repository for $pkgname"
        return 1
    fi
    # A real clone creates the checkout itself; stubs that only record arguments may not.
    if [[ ! -e "$staging" && ! -L "$staging" ]]; then
        if ! mkdir -- "$staging" 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
            err "[aur-integration] Failed to prepare staged AUR repository for $pkgname"
            return 1
        fi
    fi
    _aur_track_master_if_unborn "$staging" || return 1
    # Keep the confirmed original in place until its replacement is ready.
    local backup_parent="" backup_path=""
    if [[ "${2:-}" == replace ]]; then
        # A sibling may have been registered while the replacement was cloning.
        _aur_entry_identity "$aur_repo_path" "$entry_id" >/dev/null || return 1
        _aur_check_replacement_worktrees "$aur_repo_path" || return 1
        if ! backup_parent=$(mktemp -d -- "$AUR_REPO_DIR/.aur-init-backup.XXXXXX"); then
            err "[aur-init] Failed to create backup staging directory in $AUR_REPO_DIR"
            return 1
        fi
        backup_path="$backup_parent/$pkgname"
        log "[aur-init] Backing up existing path before reinitialization: $aur_repo_path"
        if ! mv -T -- "$aur_repo_path" "$backup_path" 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
            rmdir -- "$backup_parent"
            err "[aur-init] Failed to back up existing path: $aur_repo_path"
            return 1
        fi
    fi
    # Check the entry the rename actually moved before publishing the new clone.
    if { [[ -n "$backup_path" ]] && ! _aur_entry_identity "$backup_path" "$entry_id" >/dev/null; } ||
        ! _aur_move_if_absent "$staging" "$aur_repo_path"; then
        err "[aur-integration] Failed to publish AUR repository at $aur_repo_path"
        if [[ -n "$backup_parent" ]]; then
            if _aur_move_if_absent "$backup_path" "$aur_repo_path"; then
                rmdir -- "$backup_parent"
            else
                err "[aur-init] Failed to restore backup from $backup_path"
            fi
        fi
        return 1
    fi
    if rmdir -- "$staging_parent" 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
        trap - EXIT
    fi
    if [[ -n "$backup_parent" ]]; then
        _aur_entry_identity "$backup_path" "$entry_id" >/dev/null || return 1
        rm -rf -- "$backup_path" || return 1
        rmdir -- "$backup_parent" || return 1
    fi
    
    log "[aur-integration] Successfully initialized AUR repository: $aur_repo_path"
    return 0
)

# Read the current branch's upstream configuration even if its tracking ref is broken.
_aur_branch_tracking() {
    local repo="$1" format="$2" branch
    branch=$(_aur_clone_git "$repo" branch --show-current) || return 1
    if [[ -n "$branch" ]]; then
        _aur_clone_git "$repo" for-each-ref --format="$format" "refs/heads/$branch"
    fi
}

# Usage: _aur_rev_range_count <repo> <ahead|behind>
_aur_rev_range_count() {
    local repo="$1" direction="$2" upstream range
    upstream=$(_aur_branch_tracking "$repo" '%(upstream)') || return 1
    upstream="${upstream:-origin/master}"
    if [[ "$direction" == behind ]]; then
        range="HEAD..${upstream}"
    else
        range="${upstream}..HEAD"
    fi
    _aur_clone_git "$repo" rev-list --count "$range" 2>/dev/null
}

# Usage: aur_ahead_count <repo>
aur_ahead_count() {
    _aur_rev_range_count "$1" ahead
}

# Usage: aur_behind_count <repo>
aur_behind_count() {
    _aur_rev_range_count "$1" behind
}

# Pushes always go to origin's master (the pushed commit becomes refs/heads/master), whatever the branch tracks.
AUR_PUBLISH_REF=refs/remotes/origin/master

# Count local commits a push would publish; fails when origin's master is not fetched.
# Usage: aur_publish_ahead_count <repo>
aur_publish_ahead_count() {
    _aur_clone_git "$1" rev-list --count "${AUR_PUBLISH_REF}..HEAD" 2>/dev/null
}

# Return 1, naming the file, when an interrupted git command left index.lock in the clone.
# Usage: aur_clone_unlocked <aur_repo_path>
# Print the clone's index.lock path when that file exists; 1 when there is none.
# Usage: aur_index_lock <aur_repo_path>
aur_index_lock() {
    local aur_repo_path="$1" lock=""
    lock="$(_aur_clone_git "$aur_repo_path" rev-parse --git-path index.lock 2>/dev/null)" || return 1
    [[ -n "$lock" ]] || return 1
    [[ "$lock" == /* ]] || lock="$aur_repo_path/$lock"
    [[ -f "$lock" ]] || return 1
    printf '%s\n' "$lock"
}

# Print the git operation a conflict or stop left in progress in the clone (rebase, am, merge,
# cherry-pick or revert, including a sequence with instructions left after a hand-committed
# resolution); 1 when there is none. --git-path resolves per linked worktree.
# Usage: aur_clone_operation <aur_repo_path>
aur_clone_operation() {
    local aur_repo_path="$1" name="" op="" path=""
    for name in rebase-merge:rebase rebase-apply:rebase MERGE_HEAD:merge CHERRY_PICK_HEAD:cherry-pick REVERT_HEAD:revert; do
        path="$(_aur_clone_git "$aur_repo_path" rev-parse --git-path "${name%%:*}" 2>/dev/null)" || return 1
        [[ -n "$path" ]] || continue
        [[ "$path" == /* ]] || path="$aur_repo_path/$path"
        [[ -e "$path" ]] || continue
        op="${name#*:}"
        # git am keeps its state in rebase-apply too, marked by an applying file.
        [[ "${name%%:*}" == rebase-apply && -e "$path/applying" ]] && op=am
        printf '%s\n' "$op"
        return 0
    done
    # A multi-commit cherry-pick or revert keeps its remaining instructions in sequencer/todo.
    # Committing a conflict resolution by hand removes CHERRY_PICK_HEAD or REVERT_HEAD while the
    # todo still lists further commits; git removes the todo once the last one is committed.
    path="$(_aur_clone_git "$aur_repo_path" rev-parse --git-path sequencer/todo 2>/dev/null)" || return 1
    [[ -n "$path" ]] || return 1
    [[ "$path" == /* ]] || path="$aur_repo_path/$path"
    [[ -f "$path" ]] || return 1
    while read -r name _ || [[ -n "$name" ]]; do
        case "$name" in
            pick|p) op=cherry-pick ;;
            revert|r) op=revert ;;
            *) continue ;;
        esac
        printf '%s\n' "$op"
        return 0
    done < "$path"
    return 1
}

# Print how to finish or abandon an in-progress git operation; aur-deploy --rollback cannot,
# since a rebase leaves HEAD detached without an upstream.
# Usage: aur_clone_operation_hint <aur_repo_path> <operation>
aur_clone_operation_hint() {
    local git_cmd
    git_cmd="git -C $(printf '%q' "$1") $2"
    printf 'run %s --abort to cancel it, or resolve the conflicts and run %s --continue\n' "$git_cmd" "$git_cmd"
}

aur_clone_unlocked() {
    local aur_repo_path="$1" lock=""
    if lock="$(aur_index_lock "$aur_repo_path")"; then
        err "[aur-integration] AUR clone $aur_repo_path has a leftover $lock from an interrupted git command; if no git process is running there, remove it and retry"
        return 1
    fi
}

# Refuse a clone with a leftover index.lock, an unfinished git operation, or a detached HEAD.
# A rebase stopped at an edit can leave a clean status while HEAD names an intermediate commit,
# and a detached HEAD would receive orphaned commits that aur-pull and --rollback refuse.
# Usage: aur_clone_idle <aur_repo_path>
aur_clone_idle() {
    local aur_repo_path="$1" op="" head_status=0
    aur_clone_unlocked "$aur_repo_path" || return 1
    if op=$(aur_clone_operation "$aur_repo_path"); then
        err "[aur-integration] AUR clone $aur_repo_path has a $op in progress; $(aur_clone_operation_hint "$aur_repo_path" "$op")"
        return 1
    fi
    _aur_clone_git "$aur_repo_path" symbolic-ref -q HEAD >/dev/null 2>&1 || head_status=$?
    if (( head_status == 1 )); then
        err "[aur-integration] AUR clone $aur_repo_path has a detached HEAD; check out its branch first: git -C $(printf '%q' "$aur_repo_path") switch master"
        return 1
    elif (( head_status != 0 )); then
        err "[aur-integration] Cannot read HEAD in $aur_repo_path"
        return 1
    fi
}

# Run a command with xtrace suspended and restore it on every return path. Origin URLs can
# embed credentials, directly or through insteadOf rewrites, and a DEBUG_LEVEL=2 trace would
# print them to stderr before _aur_display_push_url redacts them.
# Usage: _aur_untraced <command> [args...]
_aur_untraced() {
    { local restore=""; [[ "$-" != *x* ]] || restore=1; set +x; } 2>/dev/null
    local status=0
    "$@" || status=$?
    [[ -z "$restore" ]] || set -x
    return "$status"
}

# Print the clone's push URL when it is the anonymous https URL, which the AUR never
# accepts a push on; 1 otherwise.
# Usage: aur_https_push_url <aur_repo_path>
aur_https_push_url() { _aur_untraced _aur_https_push_url "$@"; }
_aur_https_push_url() {
    local push_url=""
    push_url="$(_aur_clone_git "$1" remote get-url --push origin 2>/dev/null || true)"
    [[ "$push_url" =~ ^https?://aur\.archlinux\.org/ ]] || return 1
    _aur_display_push_url "$push_url"
}

# Print the repository path of an http or https URL on aur.archlinux.org, without the slash that
# ends the authority; 1 for any other URL. Userinfo before the host and a port after it leave the
# host unchanged, so neither may hide another repository on the AUR host.
# Usage: _aur_web_url_path <url>
_aur_web_url_path() {
    local LC_ALL=C url="$1" rest="" authority="" host=""
    [[ "${url,,}" =~ ^https?:// ]] || return 1
    rest="${url#*://}"
    authority="${rest%%[/?#]*}"
    host="${authority##*@}"
    [[ "${host,,}" =~ ^aur\.archlinux\.org(:[0-9]*)?$ ]] || return 1
    rest="${rest#"$authority"}"
    printf '%s\n' "${rest#/}"
}

# True when <url> names the repository of <pkgname> on aur.archlinux.org, directly or through an
# ssh_config host alias. With https-ok, the anonymous https URL of the package also counts; a
# fetch over cleartext http does not. With web-ok, which only places a URL on the AUR host for a
# check that sends nothing over it, both http and https URLs count. A web URL may carry userinfo
# and a port; only its host decides whether it is on the AUR host.
# Git treats git+ssh:// and ssh+git:// as ssh://, so all three schemes count as SSH.
# An empty <pkgname> matches any repository on the AUR host.
# Usage: _aur_push_url_reaches_aur <url> <pkgname> [https-ok|web-ok]
_aur_push_url_reaches_aur() {
    local LC_ALL=C url="$1" pkgname="$2" user="" host="" path="" resolved=""
    if [[ ( "${3:-}" == https-ok && "${url,,}" == https://* ) || "${3:-}" == web-ok ]] &&
        path=$(_aur_web_url_path "$url"); then
        host=aur.archlinux.org
    elif [[ "$url" =~ ^(ssh|git\+ssh|ssh\+git)://([^@/]+@)?([^@/:]+)(:[0-9]+)?/+(.*)$ ]]; then
        user="${BASH_REMATCH[2]}" host="${BASH_REMATCH[3]}" path="${BASH_REMATCH[5]}"
    elif [[ "$url" != *://* && "$url" =~ ^([^@/:]+@)?([^@/:]+):/*(.*)$ ]]; then
        user="${BASH_REMATCH[1]}" host="${BASH_REMATCH[2]}" path="${BASH_REMATCH[3]}"
    else
        return 1
    fi
    # The AUR strips trailing slashes and appends a missing .git, so pkg, pkg.git
    # and pkg.git/ all name the repository of package base pkg.
    while [[ "$path" == */ ]]; do path="${path%/}"; done
    path="${path%.git}"
    [[ -z "$pkgname" || "$path" == "$pkgname" ]] || return 1
    [[ "${host,,}" == aur.archlinux.org ]] && return 0
    # An alias reaches the AUR when ssh resolves it there. A leading dash would be an option.
    [[ "$host" != -* ]] || return 1
    resolved=$(ssh -G -- "$user$host" 2>/dev/null </dev/null | awk '$1 == "hostname" { print $2; exit }') || return 1
    [[ "${resolved,,}" == aur.archlinux.org ]]
}

# Format a push URL for an error message. Credentials are dropped the way doctor drops them,
# but an SSH login name is not a secret and is kept so the message names the URL git uses.
# Usage: _aur_display_push_url <url>
_aur_display_push_url() {
    local LC_ALL=C url="$1" shown="" scheme="" rest=""
    shown=$(aurgen_display_remote_url "$url")
    if [[ -n "$shown" && "$url" =~ ^((ssh|git\+ssh|ssh\+git)://)?[^@/:]+@(.*)$ ]]; then
        scheme="${BASH_REMATCH[1]}" rest="${BASH_REMATCH[3]}"
        if [[ ( -n "$scheme" || "$url" != *://* ) && "$shown" == "$scheme$rest" ]]; then
            shown="$url"
        fi
    fi
    printf '%s\n' "${shown:-<redacted>}"
}

# Check every effective push URL of origin, after insteadOf and pushInsteadOf rewrites.
# The commit mode serves commit-only deploys: the anonymous https URL passes, and so does
# an origin with no URL on the AUR host, which aur-push refuses before anything is sent.
# Once any URL reaches the AUR host, every URL must be the AUR repository of <pkgname>.
# Usage: aur_verify_push_destination <aur_repo_path> <pkgname> [commit]
aur_verify_push_destination() { _aur_untraced _aur_verify_push_destination "$@"; }
_aur_verify_push_destination() {
    local repo="$1" pkgname="$2" https="" urls url shown status=0
    local fix="point every push URL of origin at ssh://aur@aur.archlinux.org/${pkgname}.git"
    if ! urls=$(_aur_clone_git "$repo" remote get-url --push --all origin 2>/dev/null) || [[ -z "$urls" ]]; then
        err "[aur-integration] Cannot read the push URL of origin in AUR clone $repo; $fix"
        return 1
    fi
    if [[ "${3:-}" == commit ]]; then
        https="web-ok"
        status=1
        while IFS= read -r url; do
            _aur_push_url_reaches_aur "$url" "" "$https" && { status=0; break; }
        done <<< "$urls"
        (( status == 0 )) || return 0
    fi
    while IFS= read -r url; do
        _aur_push_url_reaches_aur "$url" "$pkgname" "$https" && continue
        shown=$(_aur_display_push_url "$url")
        err "[aur-integration] AUR clone $repo pushes to $shown, which is not the AUR repository of $pkgname; $fix"
        status=1
    done <<< "$urls"
    return "$status"
}

# The package base a .SRCINFO publishes must be the requested AUR package.
# With allow-missing, a metadata fragment that names no package passes.
# Usage: _aur_check_srcinfo_base <srcinfo> <pkgname> <label> [allow-missing]
_aur_check_srcinfo_base() {
    local base="" content=""
    # Read the input once: a process substitution is empty on a second read.
    content=$(cat -- "$1" 2>/dev/null) || content=""
    if ! base=$(aur_srcinfo_field pkgbase /dev/stdin 2>/dev/null <<< "$content") \
        && ! base=$(aur_srcinfo_field pkgname /dev/stdin 2>/dev/null <<< "$content"); then
        [[ "${4:-}" == allow-missing ]] && return 0
        err "[aur-integration] $3 is missing pkgbase/pkgname"
        return 1
    fi
    if [[ "$base" != "$2" ]]; then
        err "[aur-integration] $3 publishes package base $base, not the AUR package $2"
        return 1
    fi
}

# Read-only destination checks a push must pass.
# Usage: aur_check_push_destination <aur_repo_path> <pkgname>
aur_check_push_destination() { _aur_untraced _aur_check_push_destination "$@"; }
_aur_check_push_destination() {
    local aur_repo_path="$1" pkgname="$2" push_url=""
    # The anonymous https URL clones but cannot push; the AUR takes pushes over SSH only.
    if push_url="$(aur_https_push_url "$aur_repo_path")"; then
        push_url=$(_aur_display_push_url "$push_url")
        err "[aur-integration] AUR clone $aur_repo_path pushes to $push_url, which the AUR does not accept; run: git -C $(printf '%q' "$aur_repo_path") remote set-url --push origin ssh://aur@aur.archlinux.org/${pkgname}.git"
        return 1
    fi
    aur_verify_push_destination "$aur_repo_path" "$pkgname"
}

# True when HEAD names a branch ref that does not exist yet (an empty clone with no commits).
_aur_head_is_unborn() {
    local branch status=0
    branch=$(_aur_clone_git "$1" symbolic-ref -q HEAD 2>/dev/null) || return 1
    _aur_clone_git "$1" show-ref --exists "$branch" 2>/dev/null || status=$?
    (( status == 2 ))
}

# Compare with origin's fetched master, or the cached ref when a fetch fails. read-only compares
# with the tip origin serves now and sets AUR_UPSTREAM_TIP to it; an origin it cannot query fails.
# Returns 4 when origin could not be reached and there is no cached ref to compare with.
_aur_upstream_status() {
    local repo="$1" push_enabled="$2" fetch_mode="${3:-fetch}" upstream="$AUR_PUBLISH_REF" tracking branch remotes refs
    local fetched=""
    local -a git_cmd=(_aur_clone_git "$repo")
    AUR_UPSTREAM_TIP=""
    aur_apply_ssh_key git_cmd
    if [[ "$fetch_mode" == read-only ]]; then
        # Look the tip up without writing FETCH_HEAD, refs or objects to the clone.
        local tip=""
        if refs=$("${git_cmd[@]}" ls-remote --refs -- origin refs/heads/master 2>>"${AURGEN_ERROR_LOG:-/dev/null}"); then
            tip=$(awk -F '\t' '$2 == "refs/heads/master" { print $1; exit }' <<< "$refs") || return 2
        else
            remotes=$(_aur_clone_git "$repo" remote) || return 2
            # The cached origin/master can lag origin, so it cannot stand in for an unreachable one.
            # A clone without origin falls through: a commit-only deploy needs no remote.
            if [[ $'\n'"$remotes"$'\n' == *$'\n'origin$'\n'* ]]; then
                err "[aur-integration] Cannot query origin from $repo; check its origin URL and the AUR SSH access, then retry"
                return 2
            fi
        fi
        if [[ -n "$tip" ]]; then
            if _aur_head_is_unborn "$repo"; then
                return 1
            fi
            if _aur_clone_git "$repo" cat-file -e "${tip}^{commit}" 2>/dev/null; then
                AUR_UPSTREAM_TIP="$tip"
                _aur_clone_git "$repo" merge-base --is-ancestor "$tip" HEAD 2>>"${AURGEN_ERROR_LOG:-/dev/null}"
                return $?
            fi
            # A complete clone holds every ancestor of HEAD, so an unknown tip is a commit it lacks;
            # without its objects, behind cannot be told from diverged. A shallow clone can miss
            # old commits, so ancestry stays unverified there.
            [[ "$(_aur_clone_git "$repo" rev-parse --is-shallow-repository 2>/dev/null)" == false ]] || return 2
            return 3
        fi
    else
        # Refresh only origin/master: a plain fetch follows the clone's fetch mappings, tagOpt and
        # prune settings, which can move or delete unrelated refs and local tags. An origin without
        # master has nothing to fetch, and the cached state stays the reference.
        fetched=false
        if refs=$("${git_cmd[@]}" ls-remote --refs -- origin refs/heads/master 2>>"${AURGEN_ERROR_LOG:-/dev/null}"); then
            refs=$(awk -F '\t' '$2 == "refs/heads/master"' <<< "$refs") || return 2
            if [[ -z "$refs" ]] || _aur_fetch_publish_ref "${git_cmd[@]}"; then
                fetched=true
            fi
        fi
        [[ "$fetched" == true ]] ||
            warn "[aur-integration] Cannot fetch origin in $repo; checking against the last fetched state"
    fi
    # The tracking branch does not decide publication, but one Git cannot read means a damaged clone.
    tracking=$(_aur_branch_tracking "$repo" '%(upstream)') || return 2
    if [[ -n "$tracking" ]]; then
        local tracking_status=0
        _aur_clone_git "$repo" show-ref --exists "$tracking" 2>/dev/null || tracking_status=$?
        if (( tracking_status == 0 )); then
            _aur_clone_git "$repo" rev-parse --verify --quiet "${tracking}^{commit}" >/dev/null 2>&1 || return 2
        elif (( tracking_status != 2 )); then
            return 2
        fi
    fi
    # Only show-ref --exists status 2 proves that a ref is absent.
    if _aur_clone_git "$repo" show-ref --exists "$upstream" 2>/dev/null; then
        if _aur_head_is_unborn "$repo"; then
            return 1
        fi
        _aur_clone_git "$repo" merge-base --is-ancestor "$upstream" HEAD 2>>"${AURGEN_ERROR_LOG:-/dev/null}"
        return $?
    elif (( $? != 2 )); then
        return 2
    fi

    # A first publication can have local commits or an unborn branch.
    if ! _aur_clone_git "$repo" rev-list --count 'HEAD^{commit}' -- >/dev/null 2>&1; then
        branch=$(_aur_clone_git "$repo" symbolic-ref -q HEAD) || return 2
        local branch_status=0
        _aur_clone_git "$repo" show-ref --exists "$branch" 2>/dev/null || branch_status=$?
        (( branch_status == 2 )) || return 2
    fi

    # A commit-only deployment can also target a local repository with no remotes.
    if [[ "$push_enabled" == false ]] && remotes=$(_aur_clone_git "$repo" remote) && [[ -z "$remotes" ]]; then
        return 0
    fi
    # Pushing to master drops nothing when origin has no master branch yet.
    refs=$("${git_cmd[@]}" ls-remote --refs -- origin refs/heads/master 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || return 4
    refs=$(awk -F '\t' '$2 == "refs/heads/master"' <<< "$refs") || return 2
    [[ -n "$refs" ]] || return 0
    [[ "$fetched" != false ]] || return 4
    return 2
}

# Return 0 to proceed, 1 for a non-ancestor, and 2 when ancestry cannot be verified.
# read-only compares with origin's current master without fetching into the clone, and
# returns 3 when that tip is a commit the clone has not fetched.
# Usage: aur_upstream_contained <repo> [push-enabled [fetch|read-only]]
aur_upstream_contained() {
    local status=0
    _aur_upstream_status "$1" "${2:-true}" "${3:-fetch}" || status=$?
    if (( status == 4 )); then
        err "[aur-integration] Cannot verify ancestry in $1: origin could not be reached to fetch its master, and the clone has no earlier fetch of it to check against. Check the connection and the AUR SSH access, then retry."
        return 2
    elif (( status == 2 || status > 3 )); then
        err "[aur-integration] Cannot verify ancestry in $1. Check the upstream ref and Git objects before retrying."
        return 2
    fi
    return "$status"
}

# Push URLs a deploy may commit for. With auto_push every push URL must be the AUR repository of
# <pkgname>. A commit-only deploy may keep the anonymous https URL or an origin outside the AUR;
# aur-push refuses those later. AUR URLs must all name this package now.
# Usage: _aur_check_deploy_destination <aur_repo_path> <pkgname>
_aur_check_deploy_destination() {
    local aur_repo_path="$1" pkgname="$2" remotes
    if [[ "$AUR_AUTO_PUSH" == true ]]; then
        aur_check_push_destination "$aur_repo_path" "$pkgname"
    elif ! remotes=$(_aur_clone_git "$aur_repo_path" remote); then
        err "[aur-integration] Cannot list the remotes of AUR clone $aur_repo_path"
        return 1
    elif [[ $'\n'"$remotes"$'\n' == *$'\n'origin$'\n'* ]]; then
        aur_verify_push_destination "$aur_repo_path" "$pkgname" commit
    fi
}

# Print the step that deploys <pkgname> once its clone is up to date. aur and git mode both read
# pkgrel from the updated clone, so the mode that generates the package re-runs with --deploy:
# git for a -git package, aur for a release package. git mode reconciles only pkgrel and writes
# the pkgver of the local checkout, which can be below one a co-maintainer's build published, and
# the deploy compares pkgrel only at the same pkgver: a -git hint names the review for that case.
# Usage: _aur_redeploy_hint <pkgname>
_aur_redeploy_hint() {
    local next
    next=$(aurgen_next_cmd)
    if [[ "$1" == *-git ]]; then
        printf 're-run %s git --deploy (if the pulled release has another epoch or pkgver, run %s git first and check the versions %s aur-status prints)' \
            "$next" "$next" "$next"
    else
        printf 're-run %s aur --deploy' "$next"
    fi
}

# Refuse a clone that is behind origin or has diverged from it, naming the command that fixes it.
# Usage: _aur_check_deploy_upstream <aur_repo_path> <pkgname> [fetch|read-only]
_aur_check_deploy_upstream() {
    local aur_repo_path="$1" pkgname="$2" status=0 rerun_mode=aur own_commits=0 next redeploy
    aur_upstream_contained "$aur_repo_path" "$AUR_AUTO_PUSH" "${3:-fetch}" || status=$?
    (( status == 0 )) && return 0
    (( status == 1 || status == 3 )) || return 1
    next=$(aurgen_next_cmd)
    redeploy=$(_aur_redeploy_hint "$pkgname")
    # The mode that regenerates aur/.SRCINFO for this package.
    [[ "$pkgname" == *-git ]] && rerun_mode=git
    if (( status == 3 )); then
        # origin's tip is not in the clone. A HEAD the last fetched origin/master contains is
        # only behind, since the AUR refuses non-fast-forward pushes; otherwise the clone may
        # have been pushed without refreshing origin/master, so divergence stays unproven.
        if own_commits="$(aur_publish_ahead_count "$aur_repo_path")" && [[ "$own_commits" == 0 ]]; then
            err "[aur-integration] AUR clone $aur_repo_path is behind origin; run git -C $(printf '%q' "$aur_repo_path") pull --ff-only, then $redeploy"
        else
            err "[aur-integration] origin has commits not yet fetched into AUR clone $aur_repo_path, and the clone has commits the last fetched origin/master lacks, so the check cannot tell a fast-forward from a divergence; run $next aur-pull$(_aur_sibling_package_option "$pkgname"), which fetches them and refuses a diverged clone without changing it, then $redeploy"
        fi
        return 1
    fi
    # With commits of its own the clone has diverged: a pull --ff-only would abort. Both commits
    # are in the clone here; a read-only check counts against the tip origin serves now.
    if [[ -n "${AUR_UPSTREAM_TIP:-}" ]]; then
        own_commits="$(_aur_clone_git "$aur_repo_path" rev-list --count "${AUR_UPSTREAM_TIP}..HEAD" 2>/dev/null)" || own_commits=0
    else
        own_commits="$(aur_publish_ahead_count "$aur_repo_path")" || own_commits=0
    fi
    if [[ "$own_commits" =~ ^[1-9][0-9]*$ ]]; then
        # aur/.SRCINFO can still name the sibling or another package here: the rollback pins this
        # clone, and is not printed as a command when no selector reaches it.
        local select saved
        if select=$(_aur_clone_selector "$pkgname"); then
            err "[aur-integration] AUR clone $aur_repo_path has diverged from origin (it has unpushed commits and origin has commits it lacks); run $next aur-deploy --rollback$select, then git -C $(printf '%q' "$aur_repo_path") pull --ff-only and $redeploy"
        else
            saved=$(aur_package_name 2>/dev/null) && [[ -n "$saved" ]] || saved="another package"
            err "[aur-integration] AUR clone $aur_repo_path has diverged from origin (it has unpushed commits and origin has commits it lacks)"
            err "[aur-integration] aur-deploy --rollback cannot select it now: --package names only a sibling of the configured package, and aur/.SRCINFO names $saved, not $pkgname, so a rollback run now would reset the clone of $saved instead"
            err "[aur-integration] Regenerate aur/.SRCINFO for $pkgname without --deploy ($next $rerun_mode), check that it names $pkgname, then roll back, git -C $(printf '%q' "$aur_repo_path") pull --ff-only and $redeploy"
        fi
    else
        err "[aur-integration] AUR clone $aur_repo_path is behind origin; run git -C $(printf '%q' "$aur_repo_path") pull --ff-only, then $redeploy"
    fi
    return 1
}

# Usage: _aur_check_deploy_clean <aur_repo_path>
_aur_check_deploy_clean() {
    local repo_status
    if ! repo_status=$(GIT_OPTIONAL_LOCKS=0 _aur_clone_git "$1" status --porcelain --untracked-files=no) || [[ -n "$repo_status" ]]; then
        err "[aur-integration] AUR clone $1 has uncommitted changes, or git status failed there; commit or discard the changes there before deploying"
        return 1
    fi
}

# Succeed when pkgrel <a> is lower than <b>. Both are N or N.M; as in vercmp, N is lower than N.0.
# Usage: _aur_pkgrel_lower <a> <b>
_aur_pkgrel_lower() {
    local re='^([0-9]+)(\.([0-9]+))?$' a_major a_minor=-1 b_major b_minor=-1
    # 10# keeps a leading zero from being read as octal.
    [[ "$1" =~ $re ]] || return 1
    a_major=$((10#${BASH_REMATCH[1]}))
    [[ -z "${BASH_REMATCH[3]}" ]] || a_minor=$((10#${BASH_REMATCH[3]}))
    [[ "$2" =~ $re ]] || return 1
    b_major=$((10#${BASH_REMATCH[1]}))
    [[ -z "${BASH_REMATCH[3]}" ]] || b_minor=$((10#${BASH_REMATCH[3]}))
    (( a_major < b_major || (a_major == b_major && a_minor < b_minor) ))
}

# Refuse a pkgrel below the one origin's master publishes for the same epoch and pkgver: pacman
# takes it as older, so users never get the update. HEAD is not the reference, since an unpushed
# commit is not published. Without a clone, a fetched master or its .SRCINFO, nothing is compared.
# Usage: _aur_check_deploy_pkgrel <aur_repo_path> <pkgname> <epoch> <pkgver> <pkgrel>
_aur_check_deploy_pkgrel() {
    local aur_repo_path="$1" pkgname="$2" epoch="$3" pkgver="$4" pkgrel="$5" published pub_epoch pub_pkgver pub_pkgrel
    # git -C in a stray directory would read the repository above it.
    aur_is_clone_root "$aur_repo_path" || return 0
    # A dry run must not fetch a partial clone's missing objects.
    published=$(GIT_NO_LAZY_FETCH="${dry_run:-0}" _aur_clone_git "$aur_repo_path" \
        cat-file blob "$AUR_PUBLISH_REF:.SRCINFO" 2>/dev/null) || return 0
    pub_epoch=$(aur_srcinfo_field epoch /dev/stdin <<< "$published") || pub_epoch=""
    pub_pkgver=$(aur_srcinfo_field pkgver /dev/stdin <<< "$published") || return 0
    pub_pkgrel=$(aur_srcinfo_field pkgrel /dev/stdin <<< "$published") || return 0
    [[ "${epoch:-0}" == "${pub_epoch:-0}" && "$pkgver" == "$pub_pkgver" ]] || return 0
    _aur_pkgrel_lower "$pkgrel" "$pub_pkgrel" || return 0
    err "[aur-integration] Refusing to deploy ${epoch:+${epoch}:}${pkgver}-${pkgrel}: origin's master in $aur_repo_path already publishes ${pub_epoch:+${pub_epoch}:}${pub_pkgver}-${pub_pkgrel}, and pacman treats the lower pkgrel as older"
    # A dry run skips the upstream check, so the clone can still lack the fetched master: the real
    # run sends it to a pull and a regeneration, which drops a hand-raised pkgrel.
    if ! GIT_NO_LAZY_FETCH="${dry_run:-0}" _aur_clone_git "$aur_repo_path" \
        merge-base --is-ancestor "$AUR_PUBLISH_REF" HEAD 2>/dev/null; then
        err "[aur-integration] AUR clone $aur_repo_path lacks commits of the last fetched origin/master; run $(aurgen_next_cmd) aur-pull$(_aur_sibling_package_option "$pkgname"), then $(_aur_redeploy_hint "$pkgname")"
        return 1
    fi
    err "[aur-integration] Raise pkgrel above ${pub_pkgrel} in aur/PKGBUILD, then run '$(aurgen_next_cmd) aur-deploy'; generating again can drop that edit"
    return 1
}

# The override, when set, is the identity; otherwise the clone's config (local, then global)
# supplies it, and git also takes it from its environment. git commit needs a committer as well
# as an author, and GIT_AUTHOR_* alone leaves the committer to git's guess from the host, so git
# itself must resolve both, with the override applied as _aur_commit applies it.
# Usage: _aur_check_commit_identity <aur_repo_path>
_aur_check_commit_identity() {
    local aur_repo_path="$1" git_name="$AUR_GIT_USER_NAME" git_email="$AUR_GIT_USER_EMAIL" ident
    local -a git_cmd=() overrides=()
    if aur_is_clone_root "$aur_repo_path"; then
        git_cmd=(_aur_clone_git "$aur_repo_path")
    else
        # Before the clone exists, check global/system config and env without reading $PWD's repo.
        git_cmd=(_aur_in_clone_env env GIT_DIR=/dev/null git)
    fi
    if [[ -z "$git_name" ]]; then
        git_name=$("${git_cmd[@]}" config user.name 2>/dev/null || true)
    fi
    if [[ -z "$git_email" ]]; then
        git_email=$("${git_cmd[@]}" config user.email 2>/dev/null || true)
    fi
    git_name="${git_name:-${GIT_AUTHOR_NAME:-${GIT_COMMITTER_NAME:-}}}"
    git_email="${git_email:-${GIT_AUTHOR_EMAIL:-${GIT_COMMITTER_EMAIL:-${EMAIL:-}}}}"
    [[ -z "$AUR_GIT_USER_NAME" ]] || overrides+=(-c "user.name=$AUR_GIT_USER_NAME")
    [[ -z "$AUR_GIT_USER_EMAIL" ]] || overrides+=(-c "user.email=$AUR_GIT_USER_EMAIL")
    if [[ -n "$git_name" && -n "$git_email" ]]; then
        for ident in GIT_AUTHOR_IDENT GIT_COMMITTER_IDENT; do
            "${git_cmd[@]}" "${overrides[@]}" var "$ident" >/dev/null 2>&1 || {
                git_name=""
                break
            }
        done
    fi
    if [[ -z "$git_name" || -z "$git_email" ]]; then
        err "[aur-integration] No git identity for the AUR clone; set aur_integration.git_user_name/git_user_email or run: git -C $(printf '%q' "$aur_repo_path") config user.name ... && git -C $(printf '%q' "$aur_repo_path") config user.email ..."
        return 1
    fi
}

# A missing clone is cloned into AUR_REPO_DIR, so its nearest existing path must be a writable
# directory: a regular file there makes the clone path look absent (ENOTDIR) to -e.
# Usage: _aur_check_clone_parent
_aur_check_clone_parent() {
    local dir="$AUR_REPO_DIR"
    while [[ ! -e "$dir" && ! -L "$dir" ]]; do
        if [[ "$dir" != */* ]]; then
            dir=.
            break
        fi
        dir="${dir%/*}"
        [[ -n "$dir" ]] || dir=/
    done
    if [[ ! -d "$dir" || ! -w "$dir" ]]; then
        err "[aur-integration] Cannot create the AUR clone under $AUR_REPO_DIR: $dir is not a writable directory; fix aur_integration.aur_repo_dir or that path"
        return 1
    fi
}

# Refuse clone files the deploy would copy over: a symlink or non-regular file and, outside a dry
# run, an untracked file (an ignored one can hold local work too) or an index entry whose
# assume-unchanged or skip-worktree flag hides local edits. The names after the first
# <stage-count> (files the deploy removes) get the index check only. Marks every tracked name in
# <existing-var>. Reads dry_run.
# Usage: _aur_check_deploy_targets <aur_repo_path> <existing-var> <stage-count> <name>...
_aur_check_deploy_targets() {
    local _aur_dt_repo="$1" _aur_dt_count="$3" _aur_dt_entry _aur_dt_name _aur_dt_dest
    local -n _aur_dt_existing="$2"
    shift 3
    if (( ! ${dry_run:-0} )); then
        local -a _aur_dt_entries=()
        GIT_LITERAL_PATHSPECS=1 aurgen_read_records _aur_dt_entries \
            _aur_clone_git "$_aur_dt_repo" ls-files -v -z -- "$@" || return 1
        for _aur_dt_entry in "${_aur_dt_entries[@]}"; do
            _aur_dt_name="${_aur_dt_entry:2}"
            # H is an ordinary tracked entry. h, S and s can hide local edits from status.
            if [[ "$_aur_dt_entry" != 'H '* ]]; then
                err "[aur-integration] Refusing to change $_aur_dt_repo/$_aur_dt_name: check its assume-unchanged or skip-worktree flag"
                return 1
            fi
            _aur_dt_existing["$_aur_dt_name"]=1
        done
    fi
    for _aur_dt_name in "${@:1:_aur_dt_count}"; do
        _aur_dt_dest="$_aur_dt_repo/$_aur_dt_name"
        if ! _aur_safe_clone_artifact "$_aur_dt_dest"; then
            err "[aur-integration] Refusing to use symlink or non-regular file $_aur_dt_dest"
            return 1
        fi
        if (( ! ${dry_run:-0} )) && [[ -e "$_aur_dt_dest" && -z "${_aur_dt_existing[$_aur_dt_name]:-}" ]]; then
            err "[aur-integration] Refusing to overwrite untracked file $_aur_dt_dest"
            return 1
        fi
    done
}

# Read-only readiness checks for aur --strict --deploy: refuse, before the release is built,
# signed or uploaded, a clone that the deploy after the upload would refuse. A missing clone
# passes when AUR_REPO_DIR can hold it, since the deploy clones it. Outside a dry run origin's
# master is looked up with ls-remote to check ancestry; nothing is fetched into the clone
# (FETCH_HEAD and refs stay). An operation that holds the clone lock fails the check; no lock
# file is created. <pkgbuild> names the install= hooks the deploy stages (default PKGBUILD0).
# Usage: aur_deploy_preflight <pkgname> [pkgbuild] [srcinfo]
aur_deploy_preflight() {
    local source_mode=deploy
    local -a install_files=() extra_names=()
    # shellcheck disable=SC2034 # Filled through a nameref; only the names matter here.
    local -A sources=()
    (( ${dry_run:-0} )) && source_mode=preview
    # As _aur_deploy_to_repo does: hooks first, so a hook also listed in extra_files resolves as
    # the hook (a dry run generates it beside the recipe, not in aur/).
    _aur_install_sources "${3:-}" "${2:-${PKGBUILD0:-}}" install_files sources "$source_mode" || return 1
    _aur_extra_sources extra_names sources || return 1
    # Ancestry checks in a partial clone must not fetch missing objects into it.
    GIT_NO_LAZY_FETCH=1 _aur_with_clone_lock --read-only _aur_deploy_preflight "$1" \
        PKGBUILD .SRCINFO "${install_files[@]}" "${extra_names[@]}"
}

# Usage: _aur_deploy_preflight <pkgname> <staged-name>...
_aur_deploy_preflight() {
    local pkgname="$1" aur_repo_path="$AUR_REPO_DIR/$1"
    # shellcheck disable=SC2034 # Filled through a nameref; only the checks matter here.
    local -A existing=()
    shift
    if ! aur_is_clone_root "$aur_repo_path"; then
        if [[ -e "$aur_repo_path" || -L "$aur_repo_path" ]]; then
            err "[aur-integration] $aur_repo_path exists but is not the root of a git clone; move/remove it or run '$(aurgen_next_cmd) aur-init' to reinitialize"
            return 1
        fi
        _aur_check_clone_parent || return 1
        _aur_check_commit_identity "$aur_repo_path" || return 1
        return 0
    fi
    aur_clone_idle "$aur_repo_path" || return 1
    _aur_check_deploy_clean "$aur_repo_path" || return 1
    _aur_check_deploy_targets "$aur_repo_path" existing "$#" "$@" || return 1
    _aur_check_deploy_destination "$aur_repo_path" "$pkgname" || return 1
    _aur_check_commit_identity "$aur_repo_path" || return 1
    if (( ! ${dry_run:-0} )); then
        _aur_check_deploy_upstream "$aur_repo_path" "$pkgname" read-only || return 1
    fi
}

# Usage: _aur_preview_is_binary <file>
# True when the file holds bytes grep -I does not read as text (a NUL). An empty file is text, and
# an unreadable one is not binary, so the caller's diff reports the read error.
_aur_preview_is_binary() {
    local status=0
    [[ -s "$1" ]] || return 1
    LC_ALL=C grep -Iq -e '' -- "$1" 2>/dev/null || status=$?
    (( status == 1 ))
}

# Publish the completed inode without writing through a clone file or its hard links.
_aur_copy_clone_artifact() (
    local src="$1" dest="$2" tracked="$3" staged
    staged=$(mktemp -- "${dest%/*}/.aurgen-deploy.XXXXXX") || return 1
    trap 'rm -f -- "$staged"' EXIT
    # Let cp create the file with the source permissions and the caller's umask,
    # so executable-bit changes propagate to tracked files as well as new ones.
    cp -T --remove-destination -- "$src" "$staged" || return 1

    # Claim a vacant name atomically. cp -n can also succeed when it skips a collision.
    if cp --link -nT -- "$staged" "$dest" 2>>"${AURGEN_ERROR_LOG:-/dev/null}" && [[ ! -L "$dest" && "$dest" -ef "$staged" ]]; then
        return 0
    fi
    if (( tracked )); then
        mv -fT -- "$staged" "$dest" || return 1
    else
        # Filesystems without hard links can still publish a new file by rename.
        _aur_move_if_absent "$staged" "$dest" || return 1
    fi
    trap - EXIT
)

# Stage a deploy in a private index seeded from HEAD (empty on an unborn branch), which every
# _aur_clone_git call uses while _AUR_CLONE_INDEX names it. The commit then holds only the
# deploy's paths, and edits made in the clone after its clean check, staged or not, stay out of
# it. The caller declares _AUR_CLONE_INDEX local and ends with _aur_close_deploy_index.
# Usage: _aur_open_deploy_index <aur_repo_path>
_aur_open_deploy_index() {
    local aur_repo_path="$1" index_dir
    if ! index_dir=$(mktemp -d "${TMPDIR:-/tmp}/aurgen-deploy-index.XXXXXX"); then
        err "[aur-integration] Could not create a scratch index for the deploy; the AUR clone was not changed"
        return 1
    fi
    [[ "$index_dir" == /* ]] || index_dir="$PWD/$index_dir"
    _AUR_CLONE_INDEX="$index_dir/index"
    if _aur_clone_git "$aur_repo_path" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
        if ! _aur_clone_git "$aur_repo_path" read-tree HEAD; then
            _aur_close_deploy_index
            err "[aur-integration] Could not read HEAD of $aur_repo_path into the deploy's index; the AUR clone was not changed"
            return 1
        fi
        # read-tree records no file stats, and without them git rm takes every file as modified.
        _aur_clone_git "$aur_repo_path" update-index -q --refresh >/dev/null 2>&1 || true
    fi
}

# Usage: _aur_close_deploy_index
_aur_close_deploy_index() {
    [[ -n "${_AUR_CLONE_INDEX:-}" ]] || return 0
    rm -rf -- "${_AUR_CLONE_INDEX%/*}"
    _AUR_CLONE_INDEX=""
}

# Undo a failed deploy and close its index. Copied files HEAD tracks and stale files the deploy
# removed come back from HEAD; files the deploy created are removed. The clone's own index and
# every other path keep the edits made there meanwhile, staged or not.
# Usage: _aur_rollback_clone_staging <repo> <copied-var> <created-var> <stale-var>
_aur_rollback_clone_staging() {
    local _aur_rb_repo="$1" _aur_rb_name
    local -n _aur_rb_copied="$2" _aur_rb_created="$3" _aur_rb_stale="$4"
    local -A _aur_rb_new=()
    local -a _aur_rb_restore=()
    for _aur_rb_name in "${_aur_rb_created[@]}"; do
        _aur_rb_new["$_aur_rb_name"]=1
        rm -f -- "$_aur_rb_repo/$_aur_rb_name"
    done
    for _aur_rb_name in "${_aur_rb_copied[@]}"; do
        [[ -n "${_aur_rb_new[$_aur_rb_name]:-}" ]] || _aur_rb_restore+=("$_aur_rb_name")
    done
    # A stale file git rm refused to remove keeps its edits.
    for _aur_rb_name in "${_aur_rb_stale[@]}"; do
        [[ -e "$_aur_rb_repo/$_aur_rb_name" || -L "$_aur_rb_repo/$_aur_rb_name" ]] || _aur_rb_restore+=("$_aur_rb_name")
    done
    # The deploy's index is discarded: rebuilt from HEAD, it supplies the files to check out.
    if (( ${#_aur_rb_restore[@]} > 0 )) && [[ -n "${_AUR_CLONE_INDEX:-}" ]] \
        && _aur_clone_git "$_aur_rb_repo" rev-parse --verify --quiet HEAD >/dev/null 2>&1 \
        && _aur_clone_git "$_aur_rb_repo" read-tree HEAD >/dev/null 2>&1; then
        _aur_clone_git "$_aur_rb_repo" checkout-index -f -q -- "${_aur_rb_restore[@]}" >/dev/null 2>&1 || true
    fi
    _aur_close_deploy_index
}

_aur_commit() {
    local repo="$1" message="$2"
    if [[ -n "$AUR_GIT_USER_NAME" || -n "$AUR_GIT_USER_EMAIL" ]] && ! _aur_is_only_worktree "$repo"; then
        # The repository config belongs to every worktree. Scope overrides to this commit.
        if [[ -n "$AUR_GIT_USER_NAME" ]]; then
            local -x GIT_AUTHOR_NAME="$AUR_GIT_USER_NAME" GIT_COMMITTER_NAME="$AUR_GIT_USER_NAME"
        fi
        if [[ -n "$AUR_GIT_USER_EMAIL" ]]; then
            local -x GIT_AUTHOR_EMAIL="$AUR_GIT_USER_EMAIL" GIT_COMMITTER_EMAIL="$AUR_GIT_USER_EMAIL"
        fi
    else
        if [[ -n "$AUR_GIT_USER_NAME" ]]; then
            _aur_clone_git "$repo" config user.name "$AUR_GIT_USER_NAME" || return 1
        fi
        if [[ -n "$AUR_GIT_USER_EMAIL" ]]; then
            _aur_clone_git "$repo" config user.email "$AUR_GIT_USER_EMAIL" || return 1
        fi
    fi
    _aur_clone_git "$repo" commit -m "$message"
}

# Print ' --package <pkgname>' when <pkgname> is a sibling of the configured package, so a
# command a deploy names acts on that clone even while aur/.SRCINFO names the other one.
# Usage: _aur_sibling_package_option <pkgname>
_aur_sibling_package_option() {
    local base="${PKGNAME:-}"
    base="${base%-git}"
    if [[ -n "$base" && ( "$1" == "$base" || "$1" == "$base-git" ) ]]; then
        printf ' --package %q' "$1"
    fi
}

# Print the selector a printed command needs to act on <pkgname>'s clone (empty when none), or
# fail when none reaches it: --package takes only a sibling of the configured package, and
# without it the clone comes from aur/.SRCINFO, which a refused deploy leaves naming another one.
# Usage: _aur_clone_selector <pkgname>
_aur_clone_selector() {
    local select saved
    select=$(_aur_sibling_package_option "$1")
    if [[ -z "$select" ]]; then
        saved=$(aur_package_name 2>/dev/null) && [[ "$saved" == "$1" ]] || return 1
    fi
    printf '%s' "$select"
}

# A deploy whose push failed leaves its commit in the clone: name the retry, and the
# rollback with what it discards and when it refuses. --package pins the failed clone
# when it is a sibling of the configured package; any other clone comes from aur/.SRCINFO,
# and when that names another package (its replacement failed) no command is printed.
# Usage: _aur_push_failed <pkgname> <clone-path>
_aur_push_failed() {
    local pkgname="$1" repo="$2" next select="" upstream="" saved srcinfo="${SRCINFO:-}"
    next=$(aurgen_next_cmd)
    err "[aur-integration] Failed to push to AUR"
    if ! select=$(_aur_clone_selector "$pkgname"); then
        saved=$(aur_package_name 2>/dev/null) && [[ -n "$saved" ]] || saved="another package"
        [[ -z "$srcinfo" || "$srcinfo" == /* ]] || srcinfo="$PWD/$srcinfo"
        err "[aur-integration] The commit stays in $repo, but aur-push and aur-deploy --rollback cannot select it now: --package names only a sibling of the configured package, and aur/.SRCINFO names $saved, not $pkgname, so a retry or rollback run now would push or reset the clone of $saved instead"
        if [[ -n "$srcinfo" ]]; then
            # Copy into a sibling and rename it over the name, as the normal save does: a plain cp
            # would write through a symlink or hard link into the file it shares.
            err "[aur-integration] Restore the committed metadata with '(t=\$(mktemp -- $(printf '%q' "${srcinfo%/*}/.aurgen-restore.XXXXXX")) && { cp -T --remove-destination -- $(printf '%q' "$repo/.SRCINFO") \"\$t\" && mv -fT -- \"\$t\" $(printf '%q' "$srcinfo") || { rm -f -- \"\$t\"; exit 1; }; })', check that aur/.SRCINFO names $pkgname, then retry the push or roll the clone back"
        else
            err "[aur-integration] Replace aur/.SRCINFO with a copy of .SRCINFO from $repo by renaming the copy over it (a plain cp writes through a symlink or hard link), check that it names $pkgname, then retry the push or roll the clone back"
        fi
        return 0
    fi
    err "[aur-integration] The commit stays in $repo; run '$next aur-push$select' to retry"
    if [[ -z "$select" ]]; then
        err "[aur-integration] aur-push and aur-deploy --rollback pick the clone from aur/.SRCINFO, which must still name $pkgname"
    fi
    if ! upstream=$(_aur_clone_git "$repo" rev-parse --symbolic-full-name '@{u}' 2>/dev/null) \
        || [[ -z "$upstream" ]] \
        || ! _aur_clone_git "$repo" rev-parse --verify --quiet "${upstream}^{commit}" >/dev/null 2>&1; then
        err "[aur-integration] '$next aur-deploy --rollback$select' cannot drop it: $repo has no valid upstream tracking branch (@{u})"
        return 0
    fi
    err "[aur-integration] To drop it, preview with '$next aur-deploy --rollback --dry-run$select', then run '$next aur-deploy --rollback$select'. It resets every unpushed commit and discards uncommitted changes and untracked files in $repo, and refuses unless @{u} matches origin's master"
}

# Succeed when the deploy's index stages a blob with the sha256 <sum> (and, when given,
# git mode <mode>) at <name>.
# Usage: _aur_staged_sum_is <repo> <name> <sum> [mode]
_aur_staged_sum_is() {
    local actual entry staged_mode
    [[ -n "$3" ]] || return 1
    # :0: names stage 0 explicitly, so a name such as 1:x is not read as a stage number.
    actual=$(set -o pipefail; _aur_clone_git "$1" cat-file blob ":0:$2" | sha256sum) || return 1
    [[ "${actual%% *}" == "$3" ]] || return 1
    if [[ -n "${4:-}" ]]; then
        IFS= read -r -d '' entry < <(GIT_LITERAL_PATHSPECS=1 _aur_clone_git "$1" ls-files --stage -z -- "$2") || return 1
        staged_mode="${entry%% *}"
        [[ "$staged_mode" == "$4" ]] || return 1
    fi
}

# --verify-build: materialize the exact tree the commit will have (HEAD minus stale files,
# overlaid with the staged files) into a scratch directory, build it there without installing,
# and namcap-check the packages, so a recipe that does not build never reaches the clone.
# Sources are fetched into and reused from SRCDEST (aur/ unless the caller set one); the packages
# go to the scratch directory, which is removed afterwards. <sums-var> and <modes-var> get the
# sha256 and git file mode of each staged scratch copy, taken before the build, in the order of
# <names-var>: project files can change during the build, and the deploy must commit the exact
# bytes and mode that built.
# Usage: _aur_verify_staged_build <repo> <names-var> <sources-var> <stale-var> <sums-var> <modes-var>
_aur_verify_staged_build() {
    local _aur_vb_repo="$1"
    local -n _aur_vb_names="$2" _aur_vb_sources="$3" _aur_vb_stale="$4" _aur_vb_sums="$5" _aur_vb_modes="$6"
    local verify_dir srcdest="${SRCDEST:-${OUT_DIR:-$AUR_DIR}}" status=0 sum_lines="" line
    _aur_vb_sums=()
    _aur_vb_modes=()
    [[ "$srcdest" == /* ]] || srcdest="$PWD/$srcdest"
    if ! verify_dir=$(mktemp -d "${TMPDIR:-/tmp}/aurgen-verify-build.XXXXXX"); then
        err "[aur-integration] --verify-build: could not create a scratch directory"
        return 1
    fi
    # PKGDEST must stay valid after the build changes into the directory.
    [[ "$verify_dir" == /* ]] || verify_dir="$PWD/$verify_dir"
    # The subshell reports "<mode> <sum>" lines on fd 3, captured here; its stdout and the build's
    # go to fd 4, the caller's stdout. The group opens fd 4 before the substitution runs.
    { sum_lines=$( (
        local index_dir=""
        # A signal exits through the EXIT trap, so an interrupted build leaves no scratch directory.
        trap 'rm -rf -- "$verify_dir" "${index_dir:-}"' EXIT
        trap 'exit 129' HUP
        trap 'exit 130' INT
        trap 'exit 143' TERM
        local i name sum mode tree link quoted
        # shellcheck disable=SC2034 # Filled and read through namerefs
        local -a verify_flags=()
        # Seed from HEAD via a private index so tracked files not in stage_files (e.g. patches)
        # are present in the exact tree the commit will produce.
        if _aur_clone_git "$_aur_vb_repo" rev-parse --verify --quiet 'HEAD^{commit}' >/dev/null 2>&1; then
            index_dir=$(mktemp -d "${TMPDIR:-/tmp}/aurgen-verify-index.XXXXXX") || exit 1
            [[ "$index_dir" == /* ]] || index_dir="$PWD/$index_dir"
            # shellcheck disable=SC2034 # Read by _aur_in_clone_env for GIT_INDEX_FILE
            local _AUR_CLONE_INDEX="$index_dir/index"
            _aur_clone_git "$_aur_vb_repo" read-tree HEAD || exit 1
            _aur_clone_git "$_aur_vb_repo" checkout-index -a -f --prefix="$verify_dir/" || exit 1
            # A published link that leaves the scratch directory (build -> ~/x) would let the copies
            # below or makepkg write and delete outside it.
            tree=$(realpath -- "$verify_dir") || exit 1
            while IFS= read -r -d '' link; do
                [[ "$(realpath -m -- "$link")" == "$tree/"* ]] && continue
                printf -v quoted '%q' "${link#"$verify_dir/"}"
                err "[aur-integration] --verify-build: $quoted in the AUR clone is a link that points outside it; remove it there first"
                exit 1
            done < <(find "$verify_dir" -type l -print0)
            rm -rf -- "$index_dir"
            index_dir=""
            _AUR_CLONE_INDEX=""
        fi
        for name in "${_aur_vb_stale[@]}"; do
            rm -f -- "$verify_dir/$name" || exit 1
        done
        for i in "${!_aur_vb_names[@]}"; do
            name="${_aur_vb_names[i]}"
            if [[ "$name" == */* ]]; then
                mkdir -p -- "$verify_dir/${name%/*}" || exit 1
            fi
            # --remove-destination replaces any HEAD file with the source's mode and inode.
            cp -T --remove-destination -- "${_aur_vb_sources[i]}" "$verify_dir/$name" || exit 1
            sum=$(sha256sum < "$verify_dir/$name") || exit 1
            mode=100644
            [[ -x "$verify_dir/$name" ]] && mode=100755
            printf '%s %s\n' "$mode" "${sum%% *}" >&3 || exit 1
        done
        exec 3>&-
        cd -- "$verify_dir" || exit 1
        # BUILDDIR from makepkg.conf or the environment would let makepkg delete the
        # $BUILDDIR/$pkgbase/{src,pkg} trees an earlier build left there; build in the scratch
        # directory instead.
        export SRCDEST="$srcdest" PKGDEST="$verify_dir" BUILDDIR="$verify_dir/build"
        _validate_and_collect_makepkg_flags verify_flags || exit 1
        _aurgen_build_and_check_pkgs "[aur-integration]" verify_flags 1 \
            "[aur-integration] --verify-build: running makepkg -sf on the staged files in $verify_dir"
    ) 3>&1 1>&4 4>&- ) || status=$?; } 4>&1
    rm -rf -- "$verify_dir"
    if (( status == 0 )); then
        while IFS= read -r line; do
            [[ -n "$line" ]] || continue
            _aur_vb_modes+=("${line%% *}")
            _aur_vb_sums+=("${line#* }")
        done <<< "${sum_lines%$'\n'}"
        if (( ${#_aur_vb_sums[@]} != ${#_aur_vb_names[@]} || ${#_aur_vb_modes[@]} != ${#_aur_vb_names[@]} )); then
            err "[aur-integration] --verify-build: could not record the bytes of the staged files"
            return 1
        fi
    fi
    if (( status != 0 )); then
        err "[aur-integration] --verify-build: the staged files did not build or did not pass namcap; the AUR clone was not changed"
        return 1
    fi
    log "[aur-integration] --verify-build: the staged files built and passed namcap"
}

# Usage: deploy_to_aur <pkgname> [srcinfo]
deploy_to_aur() {
    # shellcheck disable=SC2034 # read by aur-deploy.sh
    AUR_PUSH_SUCCEEDED="false" AUR_COMMIT_CREATED="false" AUR_DEPLOY_VERSION=""
    if (( ${dry_run:-0} )); then
        _aur_validate_clone_target "$1" || return 1
        _aur_deploy_to_repo "$1" "${2:-${AUR_PREVIEW_SRCINFO:-$SRCINFO}}"
    else
        _aur_with_clone_lock _aur_deploy_to_repo "$1" "${2:-$SRCINFO}"
    fi
}

_aur_deploy_to_repo() {
    local pkgname="$1" srcinfo_src="$2"
    local aur_repo_path="$AUR_REPO_DIR/$pkgname"
    
    log "[aur-integration] Deploying to AUR repository: $aur_repo_path"

    : "${dry_run:=0}"
    # Every check below reads this .SRCINFO, so the commit must stage exactly these bytes: a
    # clean filter that drops source or checksum lines would drop their checks too.
    local srcinfo_sum=""
    if (( ! dry_run )) || [[ "${AURGEN_MODE:-}" != "aur" ]]; then
        aur_srcinfo_checksums_pinned "$srcinfo_src" || return 1
    fi
    if (( ! dry_run )); then
        srcinfo_sum=$(sha256sum < "$srcinfo_src" 2>/dev/null) || srcinfo_sum=""
        if [[ -z "$srcinfo_sum" ]]; then
            err "[aur-integration] Could not read $srcinfo_src"
            return 1
        fi
        srcinfo_sum="${srcinfo_sum%% *}"
    fi

    local install_file source_mode=deploy
    local -a install_files=() extra_files=()
    local -A install_sources=()
    (( dry_run )) && source_mode=preview
    _aur_install_sources "$srcinfo_src" "$PKGBUILD" install_files install_sources "$source_mode" || return 1
    # Resolved before anything is copied: a missing extra file stops a dry run too.
    _aur_extra_sources extra_files install_sources || return 1

    # aur-deploy does not set PKGVER; the commit message version is
    # pkgver-pkgrel from .SRCINFO. A caller that already exported PKGVER (the
    # commit unit test) keeps that string when .SRCINFO has no pkgver line.
    local src_epoch src_pkgver src_pkgrel version
    src_epoch=$(aur_srcinfo_field epoch "$srcinfo_src") || src_epoch=""
    src_pkgver=$(aur_srcinfo_field pkgver "$srcinfo_src") || src_pkgver=""
    src_pkgrel=$(aur_srcinfo_field pkgrel "$srcinfo_src") || src_pkgrel=""
    if [[ -z "$src_pkgver" ]]; then
        if [[ -n "${PKGVER:-}" ]]; then
            version="$PKGVER"
        else
            err "[aur-integration] .SRCINFO has no pkgver"
            return 1
        fi
    elif [[ -z "$src_pkgrel" ]]; then
        err "[aur-integration] .SRCINFO has no pkgrel"
        return 1
    else
        version="${src_epoch:+${src_epoch}:}${src_pkgver}-${src_pkgrel}"
    fi
    # shellcheck disable=SC2034 # read by aur-deploy.sh
    AUR_DEPLOY_VERSION="$version"
    # --message (AURGEN_COMMIT_MESSAGE) replaces the configured template for this deploy only.
    local commit_msg="${AURGEN_COMMIT_MESSAGE:-$AUR_COMMIT_MESSAGE}"
    commit_msg="${commit_msg//\{version\}/$version}"
    # Quoted replacements: bash 5.2 patsub_replacement would expand a bare &.
    commit_msg="${commit_msg//\{pkgname\}/"$pkgname"}"
    commit_msg="${commit_msg//\{pkgver\}/"${src_pkgver:-$version}"}"
    commit_msg="${commit_msg//\{pkgrel\}/"$src_pkgrel"}"
    commit_msg="${commit_msg//\{epoch\}/"$src_epoch"}"

    local -a stage_files=(PKGBUILD .SRCINFO)
    local -a stage_sources=("$PKGBUILD" "$srcinfo_src")
    for install_file in "${install_files[@]}" "${extra_files[@]}"; do
        stage_files+=("$install_file")
        stage_sources+=("${install_sources[$install_file]}")
    done

    if (( ! dry_run )); then
        # A commit is a publication in waiting: it must name this package and go to its AUR repository.
        _aur_check_srcinfo_base "$srcinfo_src" "$pkgname" "$srcinfo_src" allow-missing || return 1
        if ! check_aur_repo_exists "$pkgname"; then
            warn "[aur-integration] AUR repository does not exist for $pkgname"
            if ! init_aur_repo "$pkgname"; then
                err "[aur-integration] Failed to initialize AUR repository"
                return 1
            fi
        fi
        # Before the upstream check: its pull or rollback advice is wrong during a rebase or merge.
        aur_clone_idle "$aur_repo_path" || return 1
        _aur_check_deploy_destination "$aur_repo_path" "$pkgname" || return 1
        _aur_check_deploy_upstream "$aur_repo_path" "$pkgname" || return 1
        _aur_check_deploy_clean "$aur_repo_path" || return 1
    fi
    # A dry run compares with the last fetched state.
    _aur_check_deploy_pkgrel "$aur_repo_path" "$pkgname" "$src_epoch" "$src_pkgver" "$src_pkgrel" || return 1

    local stale
    local -a stale_files=()
    aurgen_read_records stale_files aur_stale_install_files "$aur_repo_path" "${install_files[0]:-}" "$srcinfo_src" -z || return 1
    # prune_extra_files: dropped extra files too. Names already listed are passed as kept.
    local -a pruned_files=()
    aurgen_read_records pruned_files aur_pruned_extra_files "$aur_repo_path" "$srcinfo_src" "${install_files[@]}" "${extra_files[@]}" "${stale_files[@]}" || return 1
    stale_files+=("${pruned_files[@]}")
    _aur_keep_staged_files stale_files "${extra_files[@]}"
    # Each staged name goes with the file it copies, so pinned checksums are checked against those bytes.
    local -a planned_pairs=()
    local pair_index
    for pair_index in "${!stage_files[@]}"; do
        planned_pairs+=("${stage_files[pair_index]}" "${stage_sources[pair_index]}")
    done
    aur_validate_local_sources "$aur_repo_path" :0 "${#stale_files[@]}" "${stale_files[@]}" "${planned_pairs[@]}" < "$srcinfo_src" || return 1

    # Check the whole set before diffing or copying.
    local name i
    local -A existing=()
    _aur_check_deploy_targets "$aur_repo_path" existing "${#stage_files[@]}" "${stage_files[@]}" "${stale_files[@]}" || return 1

    # Preview only. The copy, commit, and push below must not run.
    if (( dry_run )); then
        if (( ${AURGEN_VERIFY_BUILD:-0} == 1 )); then
            log "[aur-integration] --verify-build: a real run would build and namcap-check the staged files in a scratch directory before copying them"
        fi
        local preview_name preview_src preview_dest preview_status
        for i in "${!stage_files[@]}"; do
            preview_name="${stage_files[i]}"
            preview_src="${stage_sources[i]}"
            preview_dest="$aur_repo_path/$preview_name"
            if [[ ! -f "$preview_dest" ]]; then
                printf 'new file: %s\n' "$preview_name"
                preview_dest=/dev/null
            elif cmp -s -- "$preview_dest" "$preview_src"; then
                if [[ -x "$preview_dest" && ! -x "$preview_src" ]]; then
                    printf 'mode change: %s (100755 -> 100644)\n' "$preview_name"
                elif [[ ! -x "$preview_dest" && -x "$preview_src" ]]; then
                    printf 'mode change: %s (100644 -> 100755)\n' "$preview_name"
                fi
                continue
            fi
            # diff exits 2 for binary files that differ, the same status as a real error.
            # A read error is left to diff below, which reports it.
            if _aur_preview_is_binary "$preview_src" || _aur_preview_is_binary "$preview_dest"; then
                printf 'binary file %s differs\n' "$preview_name"
                continue
            fi
            preview_status=0
            diff -u --label "a/$preview_name" --label "b/$preview_name" -- "$preview_dest" "$preview_src" || preview_status=$?
            if (( preview_status > 1 )); then
                err "[aur-integration] diff failed for $preview_name"
                return 1
            fi
        done
        for stale in "${stale_files[@]}"; do
            printf 'deleted file: %s\n' "$stale"
        done
        printf '%s\n' "$commit_msg"
        return 0
    fi
    
    # A commit with no identity fails after the copy and git add. Refuse first.
    _aur_check_commit_identity "$aur_repo_path" || return 1

    # The last check before the clone changes: the staged files must build and pass namcap.
    # verified_sums and verified_modes hold the sha256 and git mode of each file the build used.
    local -a verified_sums=() verified_modes=()
    if (( ${AURGEN_VERIFY_BUILD:-0} == 1 )); then
        _aur_verify_staged_build "$aur_repo_path" stage_files stage_sources stale_files verified_sums verified_modes || return 1
        # The build can take long; the clone may have changed since the first check.
        _aur_check_deploy_clean "$aur_repo_path" || return 1
    fi

    local _AUR_CLONE_INDEX=""
    _aur_open_deploy_index "$aur_repo_path" || return 1
    local -a newly_created=() copied=()
    for i in "${!stage_files[@]}"; do
        name="${stage_files[i]}"
        if ! _aur_copy_clone_artifact "${stage_sources[i]}" "$aur_repo_path/$name" "${existing[$name]:-0}"; then
            _aur_rollback_clone_staging "$aur_repo_path" copied newly_created stale_files
            err "[aur-integration] Failed to copy $name to $aur_repo_path"
            return 1
        fi
        copied+=("$name")
        if [[ -z "${existing[$name]:-}" ]]; then
            newly_created+=("$name")
            existing["$name"]=1
        fi
    done
    
    if (( ${#stage_files[@]} > 2 )); then
        log "[aur-integration] Copied PKGBUILD, .SRCINFO and ${stage_files[*]:2} to AUR repository"
    else
        log "[aur-integration] Copied PKGBUILD and .SRCINFO to AUR repository"
    fi

    # A renamed or dropped install= file (or, with prune_extra_files, a dropped extra
    # file) stays in the clone until it is removed.
    for stale in "${stale_files[@]}"; do
        if ! GIT_LITERAL_PATHSPECS=1 _aur_clone_git "$aur_repo_path" rm -q -- "$stale"; then
            _aur_rollback_clone_staging "$aur_repo_path" copied newly_created stale_files
            err "[aur-integration] Failed to remove $stale from $aur_repo_path"
            return 1
        fi
    done
    
    # -f: the list holds only files aurgen selected, and a clone's .gitignore can ignore all but
    # the files it already tracks.
    if ! GIT_LITERAL_PATHSPECS=1 _aur_clone_git "$aur_repo_path" add -f -- "${stage_files[@]}"; then
        _aur_rollback_clone_staging "$aur_repo_path" copied newly_created stale_files
        err "[aur-integration] Failed to stage files for commit"
        return 1
    fi

    # Git attributes (eol, text, clean filters) can rewrite the copies on their way into the
    # index, a project file can change while the deploy runs, and the commit records the index.
    # The staged .SRCINFO must be the metadata the checks above read.
    if ! _aur_staged_sum_is "$aur_repo_path" .SRCINFO "$srcinfo_sum"; then
        _aur_rollback_clone_staging "$aur_repo_path" copied newly_created stale_files
        err "[aur-integration] The .SRCINFO git staged in $aur_repo_path differs from $srcinfo_src, which the deploy checked (git attributes or a clean filter may have rewritten it, or it changed during the deploy); the AUR clone was not changed"
        return 1
    fi
    # With --verify-build, every staged file must have the bytes and mode that built.
    for i in "${!verified_sums[@]}"; do
        if ! _aur_staged_sum_is "$aur_repo_path" "${stage_files[i]}" "${verified_sums[i]}" "${verified_modes[i]}"; then
            _aur_rollback_clone_staging "$aur_repo_path" copied newly_created stale_files
            err "[aur-integration] The ${stage_files[i]} git staged in $aur_repo_path differs from the file --verify-build built (it changed during the build, or git attributes rewrote it); the AUR clone was not changed"
            return 1
        fi
    done
    # Then the staged blobs against the staged .SRCINFO.
    local staged_srcinfo
    if ! staged_srcinfo=$(_aur_clone_git "$aur_repo_path" cat-file blob :.SRCINFO && printf x) \
        || ! aur_validate_local_sources "$aur_repo_path" :0 0 <<< "${staged_srcinfo%x}"; then
        _aur_rollback_clone_staging "$aur_repo_path" copied newly_created stale_files
        err "[aur-integration] The files git staged in $aur_repo_path do not match the staged .SRCINFO (git attributes may have rewritten them); the AUR clone was not changed"
        return 1
    fi

    if ! _aur_commit "$aur_repo_path" "$commit_msg"; then
        # Exit 0 means the index is empty. Any other status is a real commit failure.
        if _aur_clone_git "$aur_repo_path" diff --cached --quiet; then
            _aur_close_deploy_index
            warn "[aur-integration] No changes to commit (files may be identical)"
            # A previous deploy may have committed and then failed to push.
            if [[ "$AUR_AUTO_PUSH" == "true" ]]; then
                local ahead="0"
                if ! ahead=$(aur_publish_ahead_count "$aur_repo_path"); then
                    ahead=0
                    if _aur_clone_git "$aur_repo_path" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
                        ahead=1
                    fi
                fi
                if [[ "$ahead" =~ ^[1-9][0-9]*$ ]]; then
                    log "[aur-integration] Pushing a previous unpushed commit"
                    if ! push_to_aur "$pkgname"; then
                        _aur_push_failed "$pkgname" "$aur_repo_path"
                        return 1
                    fi
                    # shellcheck disable=SC2034 # read by aur-deploy.sh
                    AUR_PUSH_SUCCEEDED="true"
                fi
            fi
            return 0
        fi
        _aur_rollback_clone_staging "$aur_repo_path" copied newly_created stale_files
        err "[aur-integration] Failed to commit changes"
        return 1
    fi
    
    _aur_close_deploy_index
    # shellcheck disable=SC2034 # read by aur-deploy.sh
    AUR_COMMIT_CREATED="true"
    log "[aur-integration] Committed changes to AUR repository"
    # The commit came from the deploy's index. Bring the clone's own index to it for the deployed
    # paths only, so changes staged there to other paths stay staged and out of the commit.
    if ! GIT_LITERAL_PATHSPECS=1 _aur_clone_git "$aur_repo_path" reset -q -- "${stage_files[@]}" "${stale_files[@]}"; then
        warn "[aur-integration] Could not update the index of $aur_repo_path for the deployed files; git status there may list them as changed until you run 'git -C $(printf '%q' "$aur_repo_path") reset -q -- ${stage_files[*]@Q} ${stale_files[*]@Q}'"
    fi
    
    # Push to AUR if auto-push is enabled
    if [[ "$AUR_AUTO_PUSH" == "true" ]]; then
        if ! push_to_aur "$pkgname"; then
            _aur_push_failed "$pkgname" "$aur_repo_path"
            return 1
        fi
        # shellcheck disable=SC2034 # read by aur-deploy.sh
        AUR_PUSH_SUCCEEDED="true"
    else
        # Without --package, aur-push takes the clone from aur/.SRCINFO, which aur-deploy replaces
        # only after this commit and may fail to: name no command until it selects this clone.
        local push_select saved_name
        if push_select=$(_aur_clone_selector "$pkgname"); then
            log "[aur-integration] Auto-push disabled. Run '$(aurgen_next_cmd) aur-push$push_select' to push changes"
        else
            saved_name=$(aur_package_name 2>/dev/null) && [[ -n "$saved_name" ]] || saved_name="another package"
            log "[aur-integration] Auto-push disabled. The commit stays in $aur_repo_path; aur-push selects it only once aur/.SRCINFO names $pkgname (it names $saved_name now)"
        fi
    fi
    
    return 0
}

# Read-only checks a push must pass; aur-push --dry-run runs them too. They read the commit
# HEAD names now, stored in <commit-var> so the push publishes that object and no later one.
# Usage: aur_push_preconditions <pkgname> [commit-var]
aur_push_preconditions() {
    local pkgname="$1"
    local aur_repo_path="$AUR_REPO_DIR/$pkgname"
    [[ -n "${2:-}" ]] || local _aur_pinned_commit
    local -n _commit="${2:-_aur_pinned_commit}"
    _commit=""

    _aur_validate_clone_target "$pkgname" || return 1
    aur_clone_idle "$aur_repo_path" || return 1

    local repo_status
    if ! repo_status=$(GIT_OPTIONAL_LOCKS=0 _aur_clone_git "$aur_repo_path" status --porcelain --untracked-files=no) || [[ -n "$repo_status" ]]; then
        err "[aur-integration] AUR clone $aur_repo_path has uncommitted changes, or git status failed there; commit or discard the changes in $aur_repo_path, then re-run $(_aur_pull_command "$pkgname" aur-push)"
        return 1
    fi

    aur_check_push_destination "$aur_repo_path" "$pkgname" || return 1

    local commit srcinfo="" entry mode type oid
    commit=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null) || commit=""
    if [[ ! "$commit" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
        err "[aur-integration] Cannot resolve HEAD to a commit in $aur_repo_path"
        return 1
    fi
    if ! entry=$(_aur_clone_git "$aur_repo_path" cat-file --batch-check='%(objectmode) %(objecttype) %(objectname)' <<< "$commit:.SRCINFO"); then
        err "[aur-integration] Cannot read .SRCINFO from HEAD in $aur_repo_path"
        return 1
    fi
    if [[ "$entry" == "$commit:.SRCINFO missing" ]]; then
        # Optional package validation allows absent metadata. A checkout-only copy cannot supply it.
        if [[ "$AUR_VALIDATE_BEFORE_PUSH" != true && ! -e "$aur_repo_path/.SRCINFO" && ! -L "$aur_repo_path/.SRCINFO" ]]; then
            _commit="$commit"
            return 0
        fi
        err "[aur-integration] Cannot read .SRCINFO from HEAD in $aur_repo_path"
        return 1
    fi
    read -r mode type oid <<< "$entry"
    # The AUR reads the .SRCINFO blob itself: a link would publish its target path as metadata.
    if [[ "$type" != blob || ( "$mode" != 100644 && "$mode" != 100755 ) ]]; then
        err "[aur-integration] .SRCINFO in HEAD of $aur_repo_path is not a regular file"
        return 1
    fi
    if ! srcinfo=$(_aur_clone_git "$aur_repo_path" cat-file blob "$oid" 2>/dev/null); then
        err "[aur-integration] Cannot read .SRCINFO from HEAD in $aur_repo_path"
        return 1
    fi
    local srcinfo_tmp=""
    srcinfo_tmp=$(mktemp "${TMPDIR:-/tmp}/aurgen-push-srcinfo.XXXXXX") || return 1
    if ! printf '%s\n' "$srcinfo" >| "$srcinfo_tmp" \
        || ! _aur_check_srcinfo_base "$srcinfo_tmp" "$pkgname" ".SRCINFO in HEAD of $aur_repo_path" allow-missing \
        || ! aur_srcinfo_checksums_pinned "$srcinfo_tmp"; then
        rm -f -- "$srcinfo_tmp"
        return 1
    fi
    rm -f -- "$srcinfo_tmp"
    aur_validate_local_sources "$aur_repo_path" "$commit" 0 <<< "$srcinfo" || return 1
    _commit="$commit"
}

# The rollback keeps the --package the push selected, so it resets the clone this run
# inspected and not the one aur/.SRCINFO names; the re-run regenerates <pkgname>'s flavour.
# Usage: _aur_report_push_divergence <repo> <remote> <pkgname>
_aur_report_push_divergence() {
    local repo="$1" remote="$2" pkgname="$3"
    err "[aur-push] AUR clone $repo has diverged from $remote (it has unpushed commits and $remote has commits it lacks); run $(_aur_pull_command "$pkgname" aur-deploy --rollback) to drop the local commits, then git -C $(printf '%q' "$repo") pull --ff-only and $(_aur_redeploy_hint "$pkgname")"
}

# Count commits ahead of origin's advertised master using only local history.
# Usage: _aur_preview_push_count <repo> <ahead-var> <pkgname>
_aur_preview_push_count() {
    local repo="$1" remote=origin ref=refs/heads/master refs tip counts behind pkgname="$3"
    local -n _ahead="$2"

    local -a git_cmd=(_aur_clone_git "$repo")
    aur_apply_ssh_key git_cmd
    if ! refs=$("${git_cmd[@]}" ls-remote --refs -- "$remote" "$ref" 2>>"${AURGEN_ERROR_LOG:-/dev/null}"); then
        err "[aur-push] (dry run) Cannot verify ancestry of $ref in $repo because Git could not query $remote"
        return 1
    fi
    # ls-remote patterns can match a suffix of another ref. Use only the exact name.
    tip=$(awk -F '\t' -v ref="$ref" '$2 == ref { print $1 }' <<< "$refs") || return 1
    if [[ -z "$tip" ]]; then
        # The first push of this branch publishes all of HEAD.
        _ahead=$(_aur_clone_git "$repo" rev-list --count HEAD --)
        return $?
    fi
    if counts=$(_aur_clone_git "$repo" rev-list --left-right --count "$tip...HEAD" -- 2>/dev/null); then
        IFS=$'\t' read -r behind _ahead <<< "$counts"
        (( behind == 0 || _ahead == 0 )) && return 0
        # Missing parents in a shallow clone can look like divergence.
        if [[ "$(_aur_clone_git "$repo" rev-parse --is-shallow-repository)" == false ]]; then
            _aur_report_push_divergence "$repo" "$remote" "$pkgname"
            return 1
        fi
    fi
    err "[aur-push] (dry run) Cannot verify ancestry of $ref at $tip with the history in $repo. Fetch the missing history from $remote and retry."
    return 1
}

# With a result variable, push only pending commits and return the reason for a no-op.
# Usage: push_to_aur <pkgname> [skip-message-var]
push_to_aur() {
    if (( ${dry_run:-0} )); then
        [[ -n "${2:-}" ]] || local preview_message
        GIT_NO_LAZY_FETCH=1 _aur_with_clone_lock --read-only _aur_push_to_repo "$1" "${2:-preview_message}" || return 1
        if [[ -z "${2:-}" ]]; then
            log "$preview_message"
        fi
    else
        _aur_with_clone_lock _aur_push_to_repo "$@"
    fi
}

_aur_push_to_repo() {
    local pkgname="$1"
    local aur_repo_path="$AUR_REPO_DIR/$pkgname"
    local ahead=0
    if [[ -n "${2:-}" ]]; then
        local -n skip_message="$2"
        skip_message=""
        if ! check_aur_repo_exists "$pkgname"; then
            err "[aur-push] AUR clone does not exist: $aur_repo_path"
            return 1
        fi
        if ! ahead=$(aur_publish_ahead_count "$aur_repo_path"); then
            # A fresh clone has no origin/master. A local HEAD still needs a push to master.
            ahead=0
            if _aur_clone_git "$aur_repo_path" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
                ahead=1
            fi
        fi
        if [[ ! "$ahead" =~ ^[1-9][0-9]*$ ]]; then
            skip_message="[aur-push] Nothing to push"
            return 0
        fi
    fi

    local pinned_commit=""
    aur_push_preconditions "$pkgname" pinned_commit || return 1
    if [[ -n "${2:-}" ]]; then
        if (( ${dry_run:-0} )); then
            _aur_preview_push_count "$aur_repo_path" ahead "$pkgname" || return 1
            if (( ahead )); then
                skip_message="[aur-push] (dry run) Would push $ahead commit(s) from $aur_repo_path to AUR"
            else
                # shellcheck disable=SC2034 # result variable read by mode_aur_push
                skip_message="[aur-push] Nothing to push"
            fi
            return 0
        fi
        aur_upstream_contained "$aur_repo_path" || {
            if (( $? == 1 )); then
                _aur_report_push_divergence "$aur_repo_path" origin "$pkgname"
            fi
            return 1
        }
    fi

    log "[aur-integration] Pushing to AUR: $pkgname"
    
    # Validate before push if configured
    if [[ "$AUR_VALIDATE_BEFORE_PUSH" == "true" ]]; then
        if ! validate_aur_repo "$pkgname" "$pinned_commit"; then
            err "[aur-integration] AUR repository validation failed"
            return 1
        fi
    fi

    local -a git_cmd=(_aur_clone_git "$aur_repo_path")
    aur_apply_ssh_key git_cmd
    # A fresh clone of an empty AUR repo is on init.defaultBranch; the AUR only takes master.
    # Push the validated commit: git would re-read HEAD for HEAD:master at push time.
    git_cmd+=(push origin "$pinned_commit:refs/heads/master")

    # Push to AUR
    if ! "${git_cmd[@]}"; then
        err "[aur-integration] Failed to push to AUR"
        return 1
    fi
    
    log "[aur-integration] Successfully pushed to AUR: $pkgname"
    return 0
}

# True when <path> in <commit> is a regular-file blob and the checkout file has its exact bytes.
# Filters are skipped: the AUR receives the blob, not a smudged or cleaned copy.
# Usage: _aur_checkout_matches_commit <repo> <commit> <path>
_aur_checkout_matches_commit() {
    local repo="$1" commit="$2" path="$3" entry mode type oid hash
    entry=$(_aur_clone_git "$repo" cat-file --batch-check='%(objectmode) %(objecttype) %(objectname)' <<< "$commit:$path") || return 1
    read -r mode type oid <<< "$entry"
    [[ "$type" == blob && ( "$mode" == 100644 || "$mode" == 100755 ) ]] || return 1
    [[ -f "$repo/$path" && ! -L "$repo/$path" ]] || return 1
    hash=$(_aur_clone_git "$repo" hash-object --no-filters -- "$repo/$path") || return 1
    [[ -n "$hash" && "$hash" == "$oid" ]]
}

# Validate AUR repository. With a commit, the checkout's PKGBUILD and .SRCINFO must match that
# commit, and install= hooks are read from it.
# Usage: validate_aur_repo <pkgname> [commit]
# Returns: 0 if valid, 1 if invalid
validate_aur_repo() {
    local pkgname="$1" commit="${2:-}"
    local aur_repo_path="$AUR_REPO_DIR/$pkgname"
    _aur_validate_clone_target "$pkgname" || return 1

    log "[aur-integration] Validating AUR repository: $pkgname"

    # The checks below read the checkout. A push publishes the commit, so its recipe files must
    # be the very blobs the checkout holds: an assume-unchanged or skip-worktree flag hides an
    # edit from git status, and an untracked copy is not in the commit at all.
    local recipe_file
    if [[ -n "$commit" ]]; then
        for recipe_file in PKGBUILD .SRCINFO; do
            if ! _aur_checkout_matches_commit "$aur_repo_path" "$commit" "$recipe_file"; then
                err "[aur-integration] $recipe_file in $aur_repo_path does not match a regular file in commit $commit, which the push publishes; commit or discard the checkout change (git -C $(printf '%q' "$aur_repo_path") ls-files -v lists assume-unchanged files in lowercase)"
                return 1
            fi
        done
    fi

    # Check if required files exist
    if [[ ! -f "$aur_repo_path/PKGBUILD" ]]; then
        err "[aur-integration] PKGBUILD not found in AUR repository"
        return 1
    fi
    
    if [[ ! -f "$aur_repo_path/.SRCINFO" ]]; then
        err "[aur-integration] .SRCINFO not found in AUR repository"
        return 1
    fi
    
    # Validate PKGBUILD syntax
    if ! (cd "$aur_repo_path" && bash -n PKGBUILD); then
        err "[aur-integration] PKGBUILD syntax validation failed"
        return 1
    fi
    
    # printsrcinfo reads the PKGBUILD, so a hand-edited .SRCINFO can still parse.
    local printed
    printed=$(mktemp)
    if ! (cd "$aur_repo_path" && _aur_in_clone_env makepkg --printsrcinfo >| "$printed"); then
        rm -f "$printed"
        err "[aur-integration] .SRCINFO validation failed"
        return 1
    fi
    if ! cmp -s "$printed" "$aur_repo_path/.SRCINFO"; then
        rm -f "$printed"
        err "[aur-integration] .SRCINFO is out of date; run (cd $(printf '%q' "$aur_repo_path") && makepkg --printsrcinfo >| .SRCINFO)"
        return 1
    fi
    rm -f "$printed"

    _aur_check_srcinfo_base "$aur_repo_path/.SRCINFO" "$pkgname" .SRCINFO || return 1

    if ! aur_srcinfo_checksums_pinned "$aur_repo_path/.SRCINFO"; then
        return 1
    fi

    local install_file blob script
    local -a install_files=()
    local -A _aur_planned=()
    _aur_srcinfo_install_files "$aur_repo_path/.SRCINFO" install_files || return 1
    for install_file in "${install_files[@]}"; do
        if [[ -n "$commit" ]]; then
            # A push publishes the commit: an untracked hook in the checkout does not reach the AUR.
            if ! _aur_tree_file "$aur_repo_path" "$commit" "$install_file" blob \
                || ! script=$(_aur_clone_git "$aur_repo_path" cat-file blob "$blob"); then
                err "[aur-integration] install= file not found in AUR repository: $install_file"
                return 1
            fi
        elif [[ ! -f "$aur_repo_path/$install_file" ]] || ! script=$(<"$aur_repo_path/$install_file"); then
            err "[aur-integration] install= file not found in AUR repository: $install_file"
            return 1
        fi
        if ! bash -n <<< "$script"; then
            err "[aur-integration] install= script syntax validation failed: $install_file"
            return 1
        fi
    done

    # namcap's errors (W: lines stay warnings) stop the push, as in local and test mode.
    if command -v namcap >/dev/null 2>&1 && ! _aur_in_clone_env namcap_report "$aur_repo_path/PKGBUILD"; then
        err "[aur-integration] namcap reported errors in $aur_repo_path/PKGBUILD"
        return 1
    fi

    log "[aur-integration] AUR repository validation passed"
    return 0
}
