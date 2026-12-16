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
# True only after push_to_aur succeeds; aur-deploy must not claim a push otherwise.
AUR_PUSH_SUCCEEDED="false"
# True only after this deploy created a commit; --json reports it as committed.
AUR_COMMIT_CREATED="false"
# The [epoch:]pkgver-pkgrel the last deploy committed or previewed.
AUR_DEPLOY_VERSION=""
# Verdict of the last aur_probe_ssh call: ok, denied, hostkey, or unreachable.
AUR_SSH_PROBE=""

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

load_aur_integration_config() {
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

# Parse AUR integration configuration from YAML
# Usage: parse_aur_integration_config <config_file>
parse_aur_integration_config() {
    local config_file="$1"
    local in_aur_section=0
    local key=""
    local value=""
    local LC_ALL=C
    local known_keys="aur_repo_dir, auto_push, commit_message, git_user_name, git_user_email, ssh_key, validate_before_push, keywords, extra_files"
    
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
                aur_repo_dir|auto_push|commit_message|git_user_name|git_user_email|ssh_key|validate_before_push|keywords|extra_files|backup_existing) ;;
                *)
                    err "[aur-integration] Unknown aur_integration key '$key'; known keys: $known_keys"
                    return 1
                    ;;
            esac
            # An empty value keeps the default: an empty aur_repo_dir would put clones under /.
            [[ -n "$value" ]] || continue
            case "$key" in
                auto_push|validate_before_push)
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
                backup_existing) ;;
            esac
        fi
    done < "$config_file"
    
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
        err "[aur-integration] Destination already exists at $aur_repo_path; move/remove it or run 'aurgen aur-init' to reinitialize"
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
    # set by the clone itself, so no clone is left without it.
    # Let Git create the checkout beneath the private parent so it inherits ordinary permissions.
    if ! _aur_in_clone_env git clone -c "remote.origin.pushurl=ssh://aur@aur.archlinux.org/$pkgname.git" \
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

# First "key = value" in a makepkg .SRCINFO. Leading tabs are normal.
# Usage: aur_srcinfo_field <key> <file> [keep-empty]
aur_srcinfo_field() {
    local key="$1"
    local file="$2"
    local line value
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*${key}[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
        value="${BASH_REMATCH[1]}"
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        if [[ -n "$value" || "${3:-}" == keep-empty ]]; then
            printf '%s\n' "$value"
            return 0
        fi
    done < "$file"
    return 1
}

# Collect distinct scriptlets from the pkgbase and all split-package sections.
# Usage: _aur_srcinfo_install_files <srcinfo> <array> [pkgbuild for incomplete metadata]
_aur_srcinfo_install_files() {
    local -n _files="$2"
    local LC_ALL=C line name fallback_pkgbuild="${3:-}"
    local -A seen=()
    _files=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*(install|pkgname)[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
        fallback_pkgbuild=""
        [[ "${BASH_REMATCH[1]}" == install ]] || continue
        name="${BASH_REMATCH[2]}"
        [[ -n "$name" ]] || continue
        [[ -z "${seen[$name]:-}" ]] || continue
        seen["$name"]=1
        _files+=("$name")
    done < "${1:-/dev/null}" || return 1

    # makepkg emits a pkgname section. A fragment without install or pkgname
    # leaves the recipe as the source of the active hook.
    if [[ -n "$fallback_pkgbuild" ]]; then
        name=$(pkgbuild_install_file "$fallback_pkgbuild") || return 1
        [[ -z "$name" ]] || _files+=("$name")
    fi
    for name in "${_files[@]}"; do
        if [[ "$name" == */* || "$name" == .* ]]; then
            err "[aur-integration] Invalid install= path in ${fallback_pkgbuild:-.SRCINFO}: $name"
            return 1
        fi
    done
}

_aur_resolve_install_source() {
    local path="$1" project="$2" preview_file="${4:-}" label="${5:-install file}" target
    local -n _resolved_source="$3"
    if IFS= read -r -d '' target < <(realpath -eqz -- "$path") && [[ -f "$target" ]] \
        && [[ "$target" == "${project%/}/"* || ( "$target" == "$preview_file" && ! -L "$path" ) ]]; then
        _resolved_source="$target"
        return 0
    fi
    err "[aur-integration] $label must resolve to a regular file within the project: $path"
    return 1
}

# Generated scriptlets live beside PKGBUILD. Hand-written ones can remain in AUR_DIR.
_aur_install_sources() {
    local srcinfo="$1" pkgbuild_src="$2" dir project name path resolved
    local preview_dir="" recipe_dir preview_file
    local -n _names="$3" _sources="$4"
    _aur_srcinfo_install_files "$srcinfo" "$3" "$pkgbuild_src" || return 1
    (( ${#_names[@]} )) || return 0
    dir=$(dirname -- "$pkgbuild_src") || return 1
    # Direct library callers can omit PROJECT_ROOT when the recipe directory is the project.
    IFS= read -r -d '' project < <(realpath -ez -- "${PROJECT_ROOT:-$dir}") || return 1
    if [[ "${5:-}" == preview && -n "${OUT_DIR:-}" ]]; then
        # A caller may preview a hook generated in a separate OUT_DIR. Keep links
        # unresolved here so only the exact output file can match outside the project.
        IFS= read -r -d '' preview_dir < <(realpath -msz -- "$OUT_DIR") || return 1
        IFS= read -r -d '' recipe_dir < <(realpath -msz -- "$dir") || return 1
        [[ "$recipe_dir" == "$preview_dir" ]] || preview_dir=""
    fi
    for name in "${_names[@]}"; do
        path="$dir/$name"
        preview_file="${preview_dir:+${preview_dir%/}/$name}"
        if [[ ! -e "$path" && ! -L "$path" && -n "${AUR_DIR:-}" ]]; then
            path="$AUR_DIR/$name"
            preview_file=""
        elif [[ -n "${AUR_DIR:-}" && "$dir" != "$AUR_DIR" && "$dir" -ef "${OUT_DIR:-}" && -f "$AUR_DIR/$name" ]]; then
            # copy_install_for_makepkg may already have copied the hand-written hook into OUT_DIR.
            _aur_resolve_install_source "$AUR_DIR/$name" "$project" resolved || return 1
        fi
        if [[ ! -e "$path" && ! -L "$path" ]]; then
            if [[ "${5:-}" == allow-missing ]]; then
                _sources["$name"]=""
                continue
            fi
            err "[aur-integration] install file not found: $path"
            return 1
        fi
        _aur_resolve_install_source "$path" "$project" resolved "$preview_file" || return 1
        _sources["$name"]="$resolved"
    done
}

# aur_integration.extra_files live in AUR_DIR and must resolve to regular files within the
# project. A name already in the sources map (an install scriptlet) is staged once, as the
# scriptlet. A missing file stops the caller unless allow-missing maps it to an empty source.
# Usage: _aur_extra_sources <names-var> <sources-var> [allow-missing]
_aur_extra_sources() {
    local name path project resolved
    local -a configured=("${AUR_EXTRA_FILES[@]+"${AUR_EXTRA_FILES[@]}"}")
    local -n _extra_names="$1" _extra_sources="$2"
    _extra_names=()
    (( ${#configured[@]} )) || return 0
    if [[ -z "${AUR_DIR:-}" ]]; then
        err "[aur-integration] aur_integration.extra_files needs the aur/ directory, but AUR_DIR is not set"
        return 1
    fi
    IFS= read -r -d '' project < <(realpath -ez -- "${PROJECT_ROOT:-$AUR_DIR}") || return 1
    for name in "${configured[@]}"; do
        [[ -z "${_extra_sources[$name]+set}" ]] || continue
        path="$AUR_DIR/$name"
        if [[ ! -e "$path" && ! -L "$path" ]]; then
            if [[ "${3:-}" != allow-missing ]]; then
                err "[aur-integration] extra file not found: $path (listed in aur_integration.extra_files)"
                return 1
            fi
            _extra_sources["$name"]=""
        else
            _aur_resolve_install_source "$path" "$project" resolved "" "extra file" || return 1
            _extra_sources["$name"]="$resolved"
        fi
        _extra_names+=("$name")
    done
}

# Deploy stages the extra files, so a tracked *.install among them is not stale.
# Usage: _aur_keep_staged_files <stale-array-var> [staged-name ...]
_aur_keep_staged_files() {
    local -n _stale_list="$1"
    shift
    (( $# && ${#_stale_list[@]} )) || return 0
    local name
    local -a kept=()
    local -A staged=()
    for name in "$@"; do
        staged["$name"]=1
    done
    for name in "${_stale_list[@]}"; do
        [[ -n "${staged[$name]:-}" ]] || kept+=("$name")
    done
    _stale_list=("${kept[@]+"${kept[@]}"}")
}

# A missing clone artifact is a new file on deploy. Existing entries must be regular files.
_aur_safe_clone_artifact() {
    [[ ! -L "$1" && ( ! -e "$1" || -f "$1" ) ]]
}

# AUR clone name. pkgbase wins (git mode stores the -git name there); else pkgname.
# An absent .SRCINFO uses PKGNAME. Preparation can also allow an empty file.
# Before regeneration, if-present accepts missing name fields without choosing a clone.
# Usage: aur_package_name [srcinfo [allow-empty-file|if-present]]
aur_package_name() {
    local LC_ALL=C
    local srcinfo="${1:-${SRCINFO:-}}" name
    if [[ ! -e "$srcinfo" && ! -L "$srcinfo" ]]; then
        name="${PKGNAME:-}"
    elif [[ ! -f "$srcinfo" || ! -r "$srcinfo" ]]; then
        err "[aur-integration] Cannot read .SRCINFO: $srcinfo"
        return 1
    elif ! name=$(aur_srcinfo_field pkgbase "$srcinfo" keep-empty) \
        && ! name=$(aur_srcinfo_field pkgname "$srcinfo" keep-empty); then
        [[ "${2:-}" == if-present ]] && return 0
        if [[ "${2:-}" != allow-empty-file || -s "$srcinfo" ]]; then
            err "[aur-integration] .SRCINFO has no pkgbase or pkgname"
            return 1
        fi
        name="${PKGNAME:-}"
    fi
    _aur_validate_package_name "$name" || return 1
    printf '%s\n' "$name"
}

# Store the file name makepkg looks up for a local .SRCINFO source in the build directory:
# the download name before "::", else the last path component (makepkg's get_filename).
_aur_srcinfo_local_source() {
    local -n _source="$2"
    [[ "$1" =~ ^[[:space:]]*source(_[A-Za-z0-9_]+)?[[:space:]]*=[[:space:]]*(.*)$ ]] || return 1
    [[ "${BASH_REMATCH[2]}" != *://* ]] || return 1
    if [[ "${BASH_REMATCH[2]}" == *::* ]]; then
        _source="${BASH_REMATCH[2]%%::*}"
    else
        _source="${BASH_REMATCH[2]##*/}"
    fi
}

# Follow a repo-relative path through <tree> (a commit, or :0 for the index) as makepkg's
# -f test follows it in a checkout: the entry must be a regular file, or a symlink whose
# chain of in-tree targets ends at one. Entries in the caller's _aur_planned map (path ->
# missing|blob) override the tree. Stores the blob id, empty for a planned file.
# Returns 1 when the path is not a file there, 2 when the clone cannot be read.
# Usage: _aur_tree_file <repo> <tree> <path> <blob-var>
_aur_tree_file() {
    local LC_ALL=C repo="$1" tree="$2" path="$3" hops=0 line mode type oid target dir
    local -n _blob="$4"
    _blob=""
    while (( hops++ < 40 )); do
        case "${_aur_planned[$path]-}" in
            blob) return 0 ;;
            missing) return 1 ;;
        esac
        aur_is_clone_root "$repo" || return 2
        line=$(_aur_clone_git "$repo" cat-file --batch-check='%(objectmode) %(objecttype) %(objectname)' <<< "$tree:$path") || return 2
        read -r mode type oid <<< "$line"
        [[ "$type" == blob ]] || return 1
        case "$mode" in
            100644|100755)
                _blob="$oid"
                return 0
                ;;
            120000) ;;
            *) return 1 ;;
        esac
        # The sentinel keeps trailing newlines, which command substitution would strip.
        target=$(_aur_clone_git "$repo" cat-file blob "$oid" && printf x) || return 2
        target="${target%x}"
        # A newline would split the next batch-check spec, so only its first line would be checked.
        [[ -n "$target" && "$target" != /* && "$target" != *$'\n'* ]] || return 1
        dir=.
        [[ "$path" != */* ]] || dir="${path%/*}"
        # Lexical: the target is looked up in the tree, never in the maintainer's checkout.
        path=$(realpath -ms --relative-to="$repo" -- "$repo/$dir/$target") || return 2
        [[ "$path" != . && "$path" != .. && "$path" != ../* ]] || return 1
    done
    return 1
}

# Read .SRCINFO on stdin. Every local source, install= hook and changelog= file must be a
# file of the tree the AUR receives. Deploy overlays its planned changes on the index (:0);
# push checks the commit it will publish.
# Usage: aur_validate_local_sources <repo> <tree> <removed-count> [removed-file ...] [added-file ...]
aur_validate_local_sources() {
    local LC_ALL=C
    local repo="$1" tree="$2" removed_count="$3" name line value path blob status in_base=1
    shift 3
    local -A _aur_planned=()
    for name in "${@:1:removed_count}"; do
        _aur_planned["$name"]=missing
    done
    shift "$removed_count"
    for name in "$@"; do
        _aur_planned["$name"]=blob
    done

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*pkgname[[:space:]]*= ]] && in_base=0
        if [[ "$line" =~ ^[[:space:]]*(install|changelog)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            # Split packages declare their own hooks; makepkg tests each path from the build directory.
            value="${BASH_REMATCH[2]}"
            [[ -n "$value" ]] || continue
            path=..
            if [[ "$value" != /* ]]; then
                path=$(realpath -ms --relative-to="$repo" -- "$repo/$value") || return 1
            fi
        elif (( in_base )) && _aur_srcinfo_local_source "$line" value; then
            # makepkg looks the name up as $startdir/<name>, even when it starts with a slash.
            path=$(realpath -ms --relative-to="$repo" -- "$repo/$value") || return 1
        else
            continue
        fi
        status=1
        if [[ -n "$value" && "$path" != . && "$path" != .. && "$path" != ../* ]]; then
            _aur_tree_file "$repo" "$tree" "$path" blob && continue
            status=$?
        fi
        if (( status == 2 )); then
            err "[aur-integration] Cannot check local source $value against the AUR clone at $repo"
        else
            err "[aur-integration] .SRCINFO names $value, a local file the AUR build cannot fetch. Include it in the AUR commit or regenerate with aurgen aur or aurgen git."
        fi
        return 1
    done
    return 0
}

# A downloaded file must be pinned before it reaches the AUR: SKIP is only valid for a
# VCS source (git+...), a local file, or a signature file. Reads .SRCINFO, where sources and each
# checksum array are listed in the same order.
aur_srcinfo_checksums_pinned() {
    local LC_ALL=C
    local srcinfo="$1" line key value i src fname arch_suffix
    local -A sources_by_arch=()
    local -A sums=()
    local -a arch_sources=()
    [[ -f "$srcinfo" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*([a-zA-Z0-9_]+)[[:space:]]=[[:space:]](.*)$ ]] || continue
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        case "$key" in
            pkgname) break ;;
            source)
                sources_by_arch["_"]+="$value"$'\n' ;;
            source_*)
                sources_by_arch["${key#source}"]+="$value"$'\n' ;;
            md5sums|sha1sums|sha224sums|sha256sums|sha384sums|sha512sums|b2sums|cksums|\
            md5sums_*|sha1sums_*|sha224sums_*|sha256sums_*|sha384sums_*|sha512sums_*|b2sums_*|cksums_*)
                sums["$key"]+="$value"$'\n' ;;
        esac
    done < "$srcinfo"
    for key in "${!sums[@]}"; do
        if [[ "$key" == *_* ]]; then
            arch_suffix="_${key#*_}"
        else
            arch_suffix="_"
        fi
        arch_sources=()
        if [[ -n "${sources_by_arch[$arch_suffix]:-}" ]]; then
            mapfile -t arch_sources <<< "${sources_by_arch[$arch_suffix]%$'\n'}"
        fi
        i=0
        while IFS= read -r value; do
            # makepkg itself writes SKIP for signature files (*.sig, *.sign, *.asc), judged by
            # the name before "::"; gpg verifies those, so they are not unpinned downloads.
            src="${arch_sources[i]:-}"
            fname="${src%%::*}"
            if [[ "$value" == SKIP && "$src" =~ ^([^:/]+::)?(https?|ftp):// \
                  && "$fname" != *.sig && "$fname" != *.sign && "$fname" != *.asc ]]; then
                err "[aur-integration] $key is SKIP for downloaded source $src; run aurgen aur so the checksum is pinned before deploying"
                return 1
            fi
            i=$((i + 1))
        done <<< "${sums[$key]%$'\n'}"
    done
    return 0
}

# Tracked root *.install files unused by the incoming PKGBUILD and .SRCINFO. Hooks,
# changelogs and local sources in any section keep the file.
# Usage: aur_stale_install_files <repo> <install-file> [srcinfo [-z]]
aur_stale_install_files() {
    local LC_ALL=C
    local aur_repo_path="$1" install_file="$2" srcinfo="${3:-}"
    local line value name metadata_hook=""
    local -a pathspecs=(':(top,glob)*.install')
    # No clone yet is a first deploy, which has no tracked hooks. Anything else at the path
    # must be a clone we can list, or the stale set would be guessed as empty.
    if [[ ! -e "$aur_repo_path" && ! -L "$aur_repo_path" ]]; then
        return 0
    fi
    if ! aur_is_clone_root "$aur_repo_path"; then
        err "[aur-integration] Cannot list tracked install files: $aur_repo_path exists but is not a readable AUR clone root. Move it aside or run aurgen aur-init."
        return 1
    fi
    if [[ -n "$srcinfo" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ "$line" =~ ^[[:space:]]*(install|changelog)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
                value="${BASH_REMATCH[2]}"
            elif ! _aur_srcinfo_local_source "$line" value; then
                continue
            fi
            [[ "$value" == *.install && "$value" != /* ]] || continue
            name=$(realpath -ms --relative-to="$aur_repo_path" -- "$aur_repo_path/$value") || return 1
            [[ "$name" == */* || "$name" == "$install_file" ]] && continue
            metadata_hook="$name"
            pathspecs+=(":(exclude,literal)$name")
        done < "$srcinfo" || return 1
        # A pkgbase fragment can accompany the explicitly staged hook. Additional
        # references need the package sections to give us the complete keep set.
        if [[ -n "$metadata_hook" ]] && ! aur_srcinfo_field pkgname "$srcinfo" >/dev/null; then
            err "[aur-integration] .SRCINFO names $metadata_hook, but declares no pkgname. Regenerate .SRCINFO before deploying."
            return 1
        fi
    fi
    [[ -z "$install_file" ]] || pathspecs+=(":(exclude,literal)$install_file")
    if ! _aur_clone_git "$aur_repo_path" -c core.quotePath=off ls-files "${@:4}" -- "${pathspecs[@]}"; then
        err "[aur-integration] Failed to list install files in $aur_repo_path"
        return 1
    fi
}

# Print the 1-based index of each candidate root hook the recipe may name, without running
# it. Reads what makepkg --printsrcinfo reads: top-level install= and source*= values, and
# install= overrides in package functions, where $pkgname is the package being written.
# Other function bodies are skipped unless the top level calls them. An expansion that
# cannot be resolved statically matches any text; a construct that can set these values
# out of static sight (eval, sourcing, a top-level function call) marks every candidate.
# Usage: _aur_recipe_hook_references <pkgbuild> <name>...
_aur_recipe_hook_references() {
    local pkgbuild="$1"
    shift
    (( $# )) || return 0
    LC_ALL=C awk -v sq="'" '
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    # Index of the character closing the ( or { group that opens at i.
    function skip_group(s, i,    opn, cls, d, c, q, n) {
        opn = substr(s, i, 1); cls = (opn == "(") ? ")" : "}"
        d = 0; q = ""; n = length(s)
        for (; i <= n; i++) {
            c = substr(s, i, 1)
            if (q == sq) { if (c == sq) q = ""; continue }
            if (q == "\"") { if (c == "\\") i++; else if (c == "\"") q = ""; continue }
            if (c == "\\") { i++; continue }
            if (c == sq || c == "\"") { q = c; continue }
            if (c == opn) d++
            else if (c == cls && --d == 0) return i
        }
        return n
    }
    # Physical-line lexer: append the comment-free text to buf and track open quotes,
    # parentheses, the brace balance, a trailing backslash and a heredoc starting here.
    function scan(s,    i, n, c, prev, out, j, d, strip) {
        n = length(s); out = ""; prev = " "; cont = 0
        for (i = 1; i <= n; i++) {
            c = substr(s, i, 1)
            if (insq) { out = out c; if (c == sq) insq = 0; prev = c; continue }
            if (indq) {
                out = out c
                if (c == "\\" && i < n) { i++; out = out substr(s, i, 1); c = "_" }
                else if (c == "\"") indq = 0
                prev = c; continue
            }
            if (c == "\\") {
                if (i == n) { cont = 1; break }
                i++; out = out c substr(s, i, 1); prev = "_"; continue
            }
            if (c == "#" && prev ~ /[[:space:];&|()]/) break
            if (c == sq) insq = 1
            else if (c == "\"") indq = 1
            else if (c == "(") {
                par++
                # (( and $(( open arithmetic, where << is a shift until the pair closes.
                if (prev == "(" && !arith) arith = par
            }
            else if (c == ")") { if (par > 0) par--; if (arith && par < arith) arith = 0 }
            else if (c == "{") br++
            else if (c == "}") br--
            else if (c == "<" && !arith && prev != "<" && substr(s, i + 1, 1) == "<" && substr(s, i + 2, 1) != "<") {
                j = i + 2; strip = 0; d = ""
                if (substr(s, j, 1) == "-") { strip = 1; j++ }
                while (j <= n && substr(s, j, 1) ~ /[[:space:]]/) j++
                for (; j <= n; j++) {
                    c = substr(s, j, 1)
                    if (c == sq || c == "\"" || c == "\\") continue
                    if (c ~ /[[:space:];&|()<>]/) break
                    d = d c
                }
                # A number is an arithmetic shift, not a delimiter.
                if (d != "" && d !~ /^[0-9]+$/) { newhd = d; newstrip = strip }
                out = out "<<"; i++; prev = "<"; continue
            }
            out = out c; prev = c
        }
        buf = buf out (cont ? "" : "\n")
    }
    # Split at ; and newlines outside quotes and parentheses.
    function split_cmds(s, arr,    n, i, c, q, d, cur) {
        split("", arr); n = 0; q = ""; d = 0; cur = ""
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            if (q == sq) { cur = cur c; if (c == sq) q = ""; continue }
            if (q == "\"") {
                cur = cur c
                if (c == "\\") { i++; cur = cur substr(s, i, 1) } else if (c == "\"") q = ""
                continue
            }
            if (c == "\\") { cur = cur c substr(s, i + 1, 1); i++; continue }
            if (c == sq || c == "\"") q = c
            else if (c == "(") d++
            else if (c == ")") { if (d > 0) d-- }
            else if ((c == ";" || c == "\n") && d == 0) { arr[++n] = cur; cur = ""; continue }
            cur = cur c
        }
        arr[++n] = cur
        return n
    }
    function strip_keywords(s) {
        while (match(s, /^[[:space:]]*(then|do|else|\{)([[:space:]]|$)/)) s = substr(s, RLENGTH + 1)
        return trim(s)
    }
    # The first shell word of s, quotes kept. The text after it goes to word_rest.
    function first_word(s,    i, j, c, q, w) {
        sub(/^[[:space:]]+/, "", s)
        q = ""; w = ""
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            if (q == sq) { w = w c; if (c == sq) q = ""; continue }
            if (q == "\"") {
                w = w c
                if (c == "\\") { i++; w = w substr(s, i, 1) } else if (c == "\"") q = ""
                continue
            }
            if (c == "\\") { w = w c substr(s, i + 1, 1); i++; continue }
            if (c == sq || c == "\"") { q = c; w = w c; continue }
            if (c == "$" && substr(s, i + 1, 1) ~ /[({]/) {
                j = skip_group(s, i + 1); w = w substr(s, i, j - i + 1); i = j; continue
            }
            if (c ~ /[[:space:];&|<>()]/) break
            w = w c
        }
        word_rest = substr(s, i)
        return w
    }
    # Words of an array body; -1 when it holds an operator.
    function parse_words(s, arr,    n, w) {
        split("", arr); n = 0
        while (1) {
            sub(/^[[:space:]]+/, "", s)
            if (s == "") return n
            w = first_word(s)
            if (w == "") return -1
            arr[++n] = w
            s = word_rest
        }
    }
    function lookup(name, bind) {
        if (name == "pkgname" && bind != "") return bind
        if (name in val) return val[name]
        # makepkg defaults pkgbase to the first pkgname.
        if (name == "pkgbase" && npkg > 0) return pkgs[1]
        return SOH
    }
    function count_of(name, bind) {
        if (name == "pkgname" && bind != "") return 1
        return (name in cnt) ? cnt[name] : 1
    }
    function literal(s) { return s !~ /[][*?\\$`"(){}&]/ && !index(s, sq) }
    # ${...} with literal strip, replace, case and slice operations on one variable.
    function param(inner, bind,    name, op, idx, v, a, rest, m, pat, rep, out, k, p) {
        if (inner ~ /^#[A-Za-z_][A-Za-z0-9_]*$/) {
            v = lookup(substr(inner, 2), bind)
            return index(v, SOH) ? SOH : length(v)
        }
        if (!match(inner, /^[A-Za-z_][A-Za-z0-9_]*/)) return SOH
        name = substr(inner, 1, RLENGTH); op = substr(inner, RLENGTH + 1)
        if (match(op, /^\[[^]]*\]/)) {
            idx = substr(op, 2, RLENGTH - 2); op = substr(op, RLENGTH + 1)
            if (idx == "@" || idx == "*") { if (count_of(name, bind) != 1) return SOH }
            else if (idx != "0") return SOH
        }
        v = lookup(name, bind)
        if (op == "") return v
        if (index(v, SOH)) return SOH
        if (match(op, /^(%%|%|##|#)/)) {
            a = substr(op, 1, RLENGTH); pat = substr(op, RLENGTH + 1)
            if (pat == "" || !literal(pat)) return SOH
            if (index(a, "%")) {
                if (length(v) >= length(pat) && substr(v, length(v) - length(pat) + 1) == pat)
                    v = substr(v, 1, length(v) - length(pat))
            } else if (substr(v, 1, length(pat)) == pat) v = substr(v, length(pat) + 1)
            return v
        }
        if (match(op, /^\/\/?/)) {
            a = RLENGTH; rest = substr(op, a + 1); m = index(rest, "/")
            if (m) { pat = substr(rest, 1, m - 1); rep = substr(rest, m + 1) } else { pat = rest; rep = "" }
            if (pat == "" || pat ~ /^[#%]/ || !literal(pat) || !literal(rep)) return SOH
            out = ""
            while ((k = index(v, pat))) {
                out = out substr(v, 1, k - 1) rep; v = substr(v, k + length(pat))
                if (a == 1) break
            }
            return out v
        }
        if (op == "^^") return toupper(v)
        if (op == ",,") return tolower(v)
        if (op == "^") return toupper(substr(v, 1, 1)) substr(v, 2)
        if (op == ",") return tolower(substr(v, 1, 1)) substr(v, 2)
        if (op ~ /^:[0-9]+(:[0-9]+)?$/) {
            split(substr(op, 2), p, ":")
            return (p[2] == "") ? substr(v, p[1] + 1) : substr(v, p[1] + 1, p[2])
        }
        return SOH
    }
    function app_all(alts, n, s,    k) { for (k = 1; k <= n; k++) alts[k] = alts[k] s; return n }
    function cross(alts, n, parts, np,    k, j, m, tmp) {
        if (n * np > 64) return app_all(alts, n, SOH)
        m = 0
        for (k = 1; k <= n; k++) for (j = 1; j <= np; j++) tmp[++m] = alts[k] parts[j]
        for (k = 1; k <= m; k++) alts[k] = tmp[k]
        return m
    }
    # Expand one word into its brace alternatives. Unresolved expansions become SOH.
    function expand(w, bind, alts, braces,    n, i, j, c, t, q, v, inner, parts, np) {
        split("", alts); alts[1] = ""; n = 1; q = ""
        for (i = 1; i <= length(w); i++) {
            c = substr(w, i, 1)
            if (q == sq) { if (c == sq) q = ""; else n = app_all(alts, n, c); continue }
            if (c == "\\") {
                t = substr(w, ++i, 1)
                if (q == "\"" && t !~ /[$`"\\]/) t = "\\" t
                n = app_all(alts, n, t); continue
            }
            if (c == "\"" && q == "\"") { q = ""; continue }
            if (q == "" && (c == sq || c == "\"")) { q = c; continue }
            if (q == "" && c == "$" && substr(w, i + 1, 1) == sq) {
                for (i += 2; i <= length(w) && substr(w, i, 1) != sq; i++) if (substr(w, i, 1) == "\\") i++
                n = app_all(alts, n, SOH); continue
            }
            if (c == "`") {
                j = index(substr(w, i + 1), "`"); i = j ? i + j : length(w)
                n = app_all(alts, n, SOH); continue
            }
            if (c == "$") {
                t = substr(w, i + 1, 1)
                if (t == "{") { j = skip_group(w, i + 1); v = param(substr(w, i + 2, j - i - 2), bind); i = j }
                else if (t == "(") { i = skip_group(w, i + 1); v = SOH }
                else if (t ~ /[A-Za-z_]/) {
                    match(substr(w, i + 1), /^[A-Za-z_][A-Za-z0-9_]*/)
                    v = lookup(substr(w, i + 1, RLENGTH), bind); i += RLENGTH
                } else if (t ~ /[0-9@*#?$!-]/) { v = SOH; i++ }
                else v = "$"
                n = app_all(alts, n, v); continue
            }
            if (q == "" && c == "{" && braces) {
                j = skip_group(w, i); inner = substr(w, i + 1, j - i - 1)
                if (substr(w, j, 1) == "}" && index(inner, ",") && literal(inner)) {
                    np = split(inner, parts, ",")
                    n = cross(alts, n, parts, np); i = j; continue
                }
            }
            n = app_all(alts, n, c)
        }
        return n
    }
    function add_install(word, bind,    n, k, alts) {
        n = expand(word, bind, alts, 0)
        for (k = 1; k <= n; k++) refs[++nref] = alts[k]
    }
    function assign(name, app, words, m, isarr,    i, k, n, v, alts, vals, nv, old) {
        if (name == "install") { for (i = 1; i <= m; i++) add_install(words[i], ""); return }
        nv = 0
        for (i = 1; i <= m; i++) {
            n = expand(words[i], "", alts, isarr)
            for (k = 1; k <= n; k++) vals[++nv] = alts[k]
        }
        if (name ~ /^source(_[A-Za-z0-9_]+)?$/) {
            for (k = 1; k <= nv; k++) {
                v = vals[k]
                # A URL is downloaded, never a file of the clone.
                if (index(v, "://")) continue
                if (index(v, "::")) v = substr(v, index(v, "::") + 2)
                refs[++nref] = v
            }
            return
        }
        if (name == "pkgname") {
            if (!app) {
                old = ""
                for (k = 1; k <= npkg; k++) old = old SUBSEP pkgs[k]
                if (npkg && old != "" ) { npkg = 1; pkgs[1] = SOH; val[name] = SOH; cnt[name] = 1; return }
                npkg = 0
            }
            for (k = 1; k <= nv; k++) pkgs[++npkg] = vals[k]
            val[name] = (npkg ? pkgs[1] : ""); cnt[name] = npkg
            return
        }
        v = (nv ? vals[1] : "")
        if (app) {
            if (!isarr) val[name] = lookup(name, "") v
            else if (!(name in val)) val[name] = v
            cnt[name] = (name in cnt ? cnt[name] : 1) + (isarr ? nv : 0)
            return
        }
        # A second, different value may be conditional: keep neither.
        if ((name in val) && val[name] != v) v = SOH
        val[name] = v; cnt[name] = isarr ? nv : 1
    }
    # A top-level command that is not a plain assignment.
    function other(piece,    sk, i, c, q, n, segs, toks, t, first) {
        sk = ""; q = ""
        for (i = 1; i <= length(piece); i++) {
            c = substr(piece, i, 1)
            if (q == sq) { if (c == sq) q = ""; continue }
            if (q == "\"") { if (c == "\\") i++; else if (c == "\"") q = ""; continue }
            if (c == "\\") { i++; sk = sk " "; continue }
            if (c == sq || c == "\"") { q = c; sk = sk " "; continue }
            sk = sk c
        }
        gsub(/\$\{[^}]*\}/, " ", sk); gsub(/\$[A-Za-z_][A-Za-z0-9_]*/, " ", sk); gsub(/\$[^(]/, " ", sk)
        n = split(sk, segs, /[;&|!(){}]+/)
        for (i = 1; i <= n; i++) {
            first = trim(segs[i]); sub(/[[:space:]].*$/, "", first)
            if (first == "eval" || first == "source" || first == ".") { unsafe = 1; return }
        }
        gsub(/[^A-Za-z0-9_.:@+-]/, " ", sk)
        n = split(sk, toks, " ")
        for (i = 1; i <= n; i++) {
            t = toks[i]
            if ((t in defined) || t == "eval" || t == "install" || t == "pkgname" || t == "pkgbase" \
                || t ~ /^source(_[A-Za-z0-9_]+)?$/) { unsafe = 1; return }
            if (t in val) { val[t] = SOH; cnt[t] = 1 }
        }
    }
    function top_level(stmt,    n, i, piece, name, app, rest, k, m, words) {
        n = split_cmds(stmt, tpieces)
        for (i = 1; i <= n; i++) {
            piece = strip_keywords(tpieces[i])
            if (piece == "" || piece == "}") continue
            if (!match(piece, /^[A-Za-z_][A-Za-z0-9_]*\+?=/)) { other(piece); continue }
            name = substr(piece, 1, RLENGTH - 1); app = sub(/\+$/, "", name)
            rest = substr(piece, RLENGTH + 1)
            if (rest ~ /^\(/) {
                k = skip_group(rest, 1)
                m = (trim(substr(rest, k + 1)) == "") ? parse_words(substr(rest, 2, k - 2), words) : -1
                if (m < 0) { other(piece); continue }
                assign(name, app, words, m, 1)
            } else {
                split("", words); words[1] = first_word(rest)
                if (trim(word_rest) != "") { other(piece); continue }
                assign(name, app, words, 1, 0)
            }
        }
    }
    # makepkg reads install= lines of package functions, with pkgname set to the package.
    function package_body(stmt,    n, i, k, piece, w) {
        n = split_cmds(stmt, ppieces)
        for (i = 1; i <= n; i++) {
            piece = strip_keywords(ppieces[i])
            if (!match(piece, /^install\+?=/) || substr(piece, RLENGTH + 1, 1) == "(") continue
            w = first_word(substr(piece, RLENGTH + 1))
            if (fn != "package") add_install(w, substr(fn, 9))
            else if (!npkg) add_install(w, SOH)
            else for (k = 1; k <= npkg; k++) add_install(w, pkgs[k])
        }
    }
    function open_fn(name, body, nb) {
        fn = name; pkgfn = (name == "package" || name ~ /^package_./); fdepth = nb
        sub(/^[[:space:]]*\{/, "", body)
        if (pkgfn) package_body(body)
        if (fdepth <= 0) fn = ""
    }
    function handle(stmt, nb,    name, rest) {
        if (fn != "") {
            if (pkgfn) package_body(stmt)
            fdepth += nb
            if (fdepth <= 0) fn = ""
            return
        }
        if (pending != "") {
            if (stmt ~ /^[[:space:]]*$/) return
            name = pending; pending = ""
            if (stmt ~ /^[[:space:]]*\{/) open_fn(name, stmt, nb)
            else unsafe = 1
            return
        }
        if (match(stmt, /^[[:space:]]*(function[[:space:]]+)?[A-Za-z_][A-Za-z0-9_.:@+-]*[[:space:]]*\([[:space:]]*\)/) \
            || match(stmt, /^[[:space:]]*function[[:space:]]+[A-Za-z_][A-Za-z0-9_.:@+-]*/)) {
            name = substr(stmt, 1, RLENGTH); rest = substr(stmt, RLENGTH + 1)
            sub(/^[[:space:]]*(function[[:space:]]+)?/, "", name)
            sub(/[[:space:]]*\([[:space:]]*\)$/, "", name)
            defined[name] = 1
            if (rest ~ /^[[:space:]]*$/) pending = name
            else if (rest ~ /^[[:space:]]*\{/) open_fn(name, rest, nb)
            else unsafe = 1
            return
        }
        top_level(stmt)
    }
    function normpath(p,    n, i, d, segs, st, out) {
        if (substr(p, 1, 1) == "/") return SOH
        n = split(p, segs, "/"); d = 0
        for (i = 1; i <= n; i++) {
            if (segs[i] == "" || segs[i] == ".") continue
            if (segs[i] == "..") { if (!d) return SOH; d--; continue }
            st[++d] = segs[i]
        }
        out = ""
        for (i = 1; i <= d; i++) out = out (i > 1 ? "/" : "") st[i]
        return out
    }
    function globmatch(s, p,    n, parts, i, k, pos, limit) {
        n = split(p, parts, SOH)
        if (length(s) < length(parts[1]) + length(parts[n])) return 0
        if (substr(s, 1, length(parts[1])) != parts[1]) return 0
        if (substr(s, length(s) - length(parts[n]) + 1) != parts[n]) return 0
        pos = length(parts[1]) + 1; limit = length(s) - length(parts[n])
        for (i = 2; i < n; i++) {
            if (parts[i] == "") continue
            k = index(substr(s, pos, limit - pos + 1), parts[i])
            if (!k) return 0
            pos += k - 1 + length(parts[i])
        }
        return 1
    }
    function hook_match(name, p,    k) {
        if (!index(p, SOH)) return normpath(p) == name
        # An unresolved part can hide ./ or ../ steps: compare the last path component.
        while ((k = index(p, "/"))) p = substr(p, k + 1)
        return globmatch(name, p)
    }
    BEGIN {
        SOH = sprintf("%c", 1)
        for (i = 2; i < ARGC; i++) { cand[++ncand] = ARGV[i]; delete ARGV[i] }
    }
    {
        if (hd != "") {
            t = $0
            if (hdstrip) sub(/^\t+/, "", t)
            if (t == hd) hd = ""
            next
        }
        scan($0)
        if (newhd != "") { hd = newhd; hdstrip = newstrip; newhd = "" }
        if (insq || indq || par > 0 || cont) next
        stmt = buf; nb = br; buf = ""; br = 0
        handle(stmt, nb)
    }
    END {
        # An unclosed heredoc swallowed the rest of the recipe, which may name any candidate.
        if (buf !~ /^[[:space:]]*$/ || fn != "" || pending != "" || hd != "") unsafe = 1
        for (i = 1; i <= ncand; i++) {
            if (unsafe) { print i; continue }
            for (r = 1; r <= nref; r++) if (hook_match(cand[i], refs[r])) { print i; break }
        }
    }
    ' "$pkgbuild" "$@"
}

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
# cherry-pick or revert); 1 when there is none. --git-path resolves per linked worktree.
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

# Print the clone's push URL when it is the anonymous https URL, which the AUR never
# accepts a push on; 1 otherwise.
# Usage: aur_https_push_url <aur_repo_path>
aur_https_push_url() {
    local push_url=""
    push_url="$(_aur_clone_git "$1" remote get-url --push origin 2>/dev/null || true)"
    [[ "$push_url" =~ ^https?://aur\.archlinux\.org/ ]] || return 1
    printf '%s\n' "$push_url"
}

# True when <url> names the repository of <pkgname> on aur.archlinux.org, directly or through an
# ssh_config host alias. With https-ok, the anonymous https URL of the package also counts.
# An empty <pkgname> matches any repository on the AUR host.
# Usage: _aur_push_url_reaches_aur <url> <pkgname> [https-ok]
_aur_push_url_reaches_aur() {
    local LC_ALL=C url="$1" pkgname="$2" user="" host="" path="" resolved=""
    if [[ "${3:-}" == https-ok && "${url,,}" =~ ^https?://aur\.archlinux\.org/ ]]; then
        host=aur.archlinux.org path="${url#*://*/}"
    elif [[ "$url" =~ ^ssh://([^@/]+@)?([^@/:]+)(:[0-9]+)?/+(.*)$ ]]; then
        user="${BASH_REMATCH[1]}" host="${BASH_REMATCH[2]}" path="${BASH_REMATCH[4]}"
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
    if [[ -n "$shown" && "$url" =~ ^(ssh://)?[^@/:]+@(.*)$ ]]; then
        scheme="${BASH_REMATCH[1]}" rest="${BASH_REMATCH[2]}"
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
aur_verify_push_destination() {
    local repo="$1" pkgname="$2" https="" urls url shown status=0
    local fix="point every push URL of origin at ssh://aur@aur.archlinux.org/${pkgname}.git"
    if ! urls=$(_aur_clone_git "$repo" remote get-url --push --all origin 2>/dev/null) || [[ -z "$urls" ]]; then
        err "[aur-integration] Cannot read the push URL of origin in AUR clone $repo; $fix"
        return 1
    fi
    if [[ "${3:-}" == commit ]]; then
        https="https-ok"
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
aur_check_push_destination() {
    local aur_repo_path="$1" pkgname="$2" push_url=""
    # The anonymous https URL clones but cannot push; the AUR takes pushes over SSH only.
    if push_url="$(aur_https_push_url "$aur_repo_path")"; then
        push_url=$(_aur_display_push_url "$push_url")
        err "[aur-integration] AUR clone $aur_repo_path pushes to $push_url, which the AUR does not accept; run: git -C $(printf '%q' "$aur_repo_path") remote set-url --push origin ssh://aur@aur.archlinux.org/${pkgname}.git"
        return 1
    fi
    aur_verify_push_destination "$aur_repo_path" "$pkgname"
}

# Compare with origin's fetched master, or the cached ref when offline.
_aur_upstream_status() {
    local repo="$1" push_enabled="$2" fetch_mode="${3:-fetch}" upstream="$AUR_PUBLISH_REF" tracking branch remotes refs
    local -a git_cmd=(_aur_clone_git "$repo")
    aur_apply_ssh_key git_cmd
    if [[ "$fetch_mode" == read-only ]]; then
        # Look the tip up without writing FETCH_HEAD, refs or objects to the clone.
        local tip=""
        if refs=$("${git_cmd[@]}" ls-remote --refs -- origin refs/heads/master 2>>"${AURGEN_ERROR_LOG:-/dev/null}"); then
            tip=$(awk -F '\t' '$2 == "refs/heads/master" { print $1; exit }' <<< "$refs") || return 2
        else
            warn "[aur-integration] Cannot reach origin from $repo; checking against the last fetched state"
        fi
        if [[ -n "$tip" ]]; then
            if _aur_clone_git "$repo" cat-file -e "${tip}^{commit}" 2>/dev/null; then
                _aur_clone_git "$repo" merge-base --is-ancestor "$tip" HEAD 2>>"${AURGEN_ERROR_LOG:-/dev/null}"
                return $?
            fi
            # A complete clone holds every ancestor of HEAD, so an unknown tip is a commit it lacks.
            # A shallow clone can miss old commits, so ancestry stays unverified there.
            [[ "$(_aur_clone_git "$repo" rev-parse --is-shallow-repository 2>/dev/null)" == false ]] || return 2
            return 1
        fi
    elif ! "${git_cmd[@]}" fetch -q origin 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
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
    refs=$("${git_cmd[@]}" ls-remote --refs -- origin refs/heads/master 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || return 2
    refs=$(awk -F '\t' '$2 == "refs/heads/master"' <<< "$refs") || return 2
    [[ -z "$refs" ]] || return 2
}

# Return 0 to proceed, 1 for a non-ancestor, and 2 when ancestry cannot be verified.
# read-only compares with origin's current master without fetching into the clone.
# Usage: aur_upstream_contained <repo> [push-enabled [fetch|read-only]]
aur_upstream_contained() {
    local status=0
    _aur_upstream_status "$1" "${2:-true}" "${3:-fetch}" || status=$?
    if (( status > 1 )); then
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

# Refuse a clone that is behind origin or has diverged from it, naming the command that fixes it.
# Usage: _aur_check_deploy_upstream <aur_repo_path> <pkgname> [fetch|read-only]
_aur_check_deploy_upstream() {
    local aur_repo_path="$1" pkgname="$2" status=0 rerun_mode=aur own_commits=0
    aur_upstream_contained "$aur_repo_path" "$AUR_AUTO_PUSH" "${3:-fetch}" || status=$?
    (( status == 0 )) && return 0
    (( status == 1 )) || return 1
    # Rerun the generating mode, not aur-deploy alone: pkgrel is read from the updated clone.
    [[ "$pkgname" == *-git ]] && rerun_mode=git
    # With commits of its own the clone has diverged: a pull --ff-only would abort.
    own_commits="$(aur_publish_ahead_count "$aur_repo_path")" || own_commits=0
    if [[ "$own_commits" =~ ^[1-9][0-9]*$ ]]; then
        err "[aur-integration] AUR clone $aur_repo_path has diverged from origin (it has unpushed commits and origin has commits it lacks); run aurgen aur-deploy --rollback, then git -C $(printf '%q' "$aur_repo_path") pull --ff-only and re-run aurgen $rerun_mode --deploy"
    else
        err "[aur-integration] AUR clone $aur_repo_path is behind origin; run git -C $(printf '%q' "$aur_repo_path") pull --ff-only, then re-run aurgen $rerun_mode --deploy"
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

# The override, when set, is the identity; otherwise the clone's config (local, then global)
# supplies it, and git also takes it from its environment.
# Usage: _aur_check_commit_identity <aur_repo_path>
_aur_check_commit_identity() {
    local aur_repo_path="$1" git_name="$AUR_GIT_USER_NAME" git_email="$AUR_GIT_USER_EMAIL"
    if [[ -z "$git_name" ]]; then
        git_name=$(_aur_clone_git "$aur_repo_path" config user.name 2>/dev/null || true)
    fi
    if [[ -z "$git_email" ]]; then
        git_email=$(_aur_clone_git "$aur_repo_path" config user.email 2>/dev/null || true)
    fi
    git_name="${git_name:-${GIT_AUTHOR_NAME:-${GIT_COMMITTER_NAME:-}}}"
    git_email="${git_email:-${GIT_AUTHOR_EMAIL:-${GIT_COMMITTER_EMAIL:-${EMAIL:-}}}}"
    if [[ -z "$git_name" || -z "$git_email" ]]; then
        err "[aur-integration] No git identity for the AUR clone; set aur_integration.git_user_name/git_user_email or run: git -C $(printf '%q' "$aur_repo_path") config user.name ... && git -C $(printf '%q' "$aur_repo_path") config user.email ..."
        return 1
    fi
}

# Read-only readiness checks for aur --strict --deploy: refuse, before the release is built,
# signed or uploaded, a clone that the deploy after the upload would refuse. A missing clone
# passes, since the deploy clones it. Outside a dry run origin's master is looked up with
# ls-remote to check ancestry; nothing is fetched into the clone (FETCH_HEAD and refs stay).
# An operation that holds the clone lock fails the check; no lock file is created.
# Usage: aur_deploy_preflight <pkgname>
aur_deploy_preflight() {
    local -a extra_names=()
    # shellcheck disable=SC2034 # Filled through a nameref; only the resolution check matters here.
    local -A extra_sources=()
    _aur_extra_sources extra_names extra_sources || return 1
    _aur_with_clone_lock --read-only _aur_deploy_preflight "$1"
}

_aur_deploy_preflight() {
    local pkgname="$1" aur_repo_path="$AUR_REPO_DIR/$1" op=""
    if ! aur_is_clone_root "$aur_repo_path"; then
        if [[ -e "$aur_repo_path" || -L "$aur_repo_path" ]]; then
            err "[aur-integration] $aur_repo_path exists but is not the root of a git clone; move/remove it or run 'aurgen aur-init' to reinitialize"
            return 1
        fi
        return 0
    fi
    aur_clone_unlocked "$aur_repo_path" || return 1
    if op=$(aur_clone_operation "$aur_repo_path"); then
        err "[aur-integration] AUR clone $aur_repo_path has a $op in progress; $(aur_clone_operation_hint "$aur_repo_path" "$op")"
        return 1
    fi
    _aur_check_deploy_clean "$aur_repo_path" || return 1
    _aur_check_deploy_destination "$aur_repo_path" "$pkgname" || return 1
    _aur_check_commit_identity "$aur_repo_path" || return 1
    if (( ! ${dry_run:-0} )); then
        _aur_check_deploy_upstream "$aur_repo_path" "$pkgname" read-only || return 1
    fi
}

# Publish the completed inode without writing through a clone file or its hard links.
_aur_copy_clone_artifact() (
    local src="$1" dest="$2" tracked="$3" staged
    staged=$(mktemp -- "${dest%/*}/.aurgen-deploy.XXXXXX") || return 1
    trap 'rm -f -- "$staged"' EXIT
    if (( tracked )); then
        cp -T -- "$src" "$staged" || return 1
        chmod --reference="$dest" -- "$staged" || return 1
    else
        # Let cp create the file with the source permissions and the caller's umask.
        cp -T --remove-destination -- "$src" "$staged" || return 1
    fi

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

# Roll back copied or staged files after the initial PKGBUILD copy succeeds.
# Usage: _aur_rollback_clone_staging <repo> <stage_count> <stage_file>... <new_file>...
_aur_rollback_clone_staging() {
    local aur_repo_path="$1"
    local stage_count="$2"
    shift 2
    local -a staged_targets=("${@:1:stage_count}")
    shift "$stage_count"
    local -a newly_created=("$@")
    local f="" head_entry=""

    if _aur_clone_git "$aur_repo_path" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
        _aur_clone_git "$aur_repo_path" reset -q --hard HEAD >/dev/null 2>&1 || true
        for f in "${newly_created[@]}"; do
            [[ -n "$f" && -e "$aur_repo_path/$f" ]] || continue
            if head_entry=$(GIT_LITERAL_PATHSPECS=1 _aur_clone_git "$aur_repo_path" ls-tree --name-only HEAD -- "$f" 2>/dev/null) \
                && [[ -z "$head_entry" ]]; then
                rm -f -- "$aur_repo_path/$f"
            fi
        done
    else
        if (( ${#staged_targets[@]} > 0 )); then
            GIT_LITERAL_PATHSPECS=1 _aur_clone_git "$aur_repo_path" rm -r -q --cached --ignore-unmatch -- "${staged_targets[@]}" >/dev/null 2>&1 || true
        fi
        for f in "${newly_created[@]}"; do
            [[ -n "$f" ]] && rm -f -- "$aur_repo_path/$f"
        done
    fi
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

# A deploy whose push failed leaves its commit in the clone: name the retry, and the
# rollback with what it discards and when it refuses. --package pins the failed clone
# when it is a sibling of the configured package; any other clone comes from aur/.SRCINFO.
# Usage: _aur_push_failed <pkgname> <clone-path>
_aur_push_failed() {
    local pkgname="$1" repo="$2" next select="" base="${PKGNAME:-}" upstream=""
    next=$(aurgen_next_cmd)
    base="${base%-git}"
    if [[ -n "$base" && ( "$pkgname" == "$base" || "$pkgname" == "$base-git" ) ]]; then
        select=" --package $(printf '%q' "$pkgname")"
    fi
    err "[aur-integration] Failed to push to AUR"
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
    if (( ! dry_run )) && ! aur_srcinfo_checksums_pinned "$srcinfo_src"; then
        return 1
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
        _aur_check_deploy_destination "$aur_repo_path" "$pkgname" || return 1
        _aur_check_deploy_upstream "$aur_repo_path" "$pkgname" || return 1
        aur_clone_unlocked "$aur_repo_path" || return 1
        _aur_check_deploy_clean "$aur_repo_path" || return 1
    fi

    local stale
    local -a stale_files=()
    mapfile -d '' -t stale_files < <(aur_stale_install_files "$aur_repo_path" "${install_files[0]:-}" "$srcinfo_src" -z)
    wait "$!" || return 1  # mapfile only reports whether it read the list.
    _aur_keep_staged_files stale_files "${extra_files[@]}"
    aur_validate_local_sources "$aur_repo_path" :0 "${#stale_files[@]}" "${stale_files[@]}" "${stage_files[@]}" < "$srcinfo_src" || return 1

    # Check the whole set before diffing or copying. An ignored file can hold local work too.
    local name dest entry i
    local -A existing=()
    if (( ! dry_run )); then
        local -a index_entries
        mapfile -d '' -t index_entries < <(
            GIT_LITERAL_PATHSPECS=1 _aur_clone_git "$aur_repo_path" ls-files -v -z -- "${stage_files[@]}" "${stale_files[@]}"
        )
        wait "$!" || return 1
        for entry in "${index_entries[@]}"; do
            name="${entry:2}"
            # H is an ordinary tracked entry. h, S and s can hide local edits from status.
            if [[ "$entry" != 'H '* ]]; then
                err "[aur-integration] Refusing to change $aur_repo_path/$name: check its assume-unchanged or skip-worktree flag"
                return 1
            fi
            existing["$name"]=1
        done
    fi
    for name in "${stage_files[@]}"; do
        dest="$aur_repo_path/$name"
        if ! _aur_safe_clone_artifact "$dest"; then
            err "[aur-integration] Refusing to use symlink or non-regular file $dest"
            return 1
        fi
        if (( ! dry_run )) && [[ -e "$dest" && -z "${existing[$name]:-}" ]]; then
            err "[aur-integration] Refusing to overwrite untracked file $dest"
            return 1
        fi
    done

    # Preview only. The copy, commit, and push below must not run.
    if (( dry_run )); then
        local preview_name preview_src preview_dest preview_status
        for i in "${!stage_files[@]}"; do
            preview_name="${stage_files[i]}"
            preview_src="${stage_sources[i]}"
            preview_dest="$aur_repo_path/$preview_name"
            if [[ ! -f "$preview_dest" ]]; then
                printf 'new file: %s\n' "$preview_name"
                preview_dest=/dev/null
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

    local -a newly_created=()
    for i in "${!stage_files[@]}"; do
        name="${stage_files[i]}"
        if ! _aur_copy_clone_artifact "${stage_sources[i]}" "$aur_repo_path/$name" "${existing[$name]:-0}"; then
            if (( i > 0 )); then
                _aur_rollback_clone_staging "$aur_repo_path" 0 "${newly_created[@]}"
            fi
            err "[aur-integration] Failed to copy $name to $aur_repo_path"
            return 1
        fi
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

    # A renamed or dropped install= file stays in the clone until it is removed.
    for stale in "${stale_files[@]}"; do
        if ! GIT_LITERAL_PATHSPECS=1 _aur_clone_git "$aur_repo_path" rm -q -- "$stale"; then
            _aur_rollback_clone_staging "$aur_repo_path" 0 "${newly_created[@]}"
            err "[aur-integration] Failed to remove $stale from $aur_repo_path"
            return 1
        fi
    done
    
    if ! GIT_LITERAL_PATHSPECS=1 _aur_clone_git "$aur_repo_path" add -- "${stage_files[@]}"; then
        _aur_rollback_clone_staging "$aur_repo_path" "${#stage_files[@]}" "${stage_files[@]}" "${newly_created[@]}"
        err "[aur-integration] Failed to stage files for commit"
        return 1
    fi
    
    if ! _aur_commit "$aur_repo_path" "$commit_msg"; then
        # Exit 0 means the index is empty. Any other status is a real commit failure.
        if _aur_clone_git "$aur_repo_path" diff --cached --quiet; then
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
        _aur_rollback_clone_staging "$aur_repo_path" "${#stage_files[@]}" "${stage_files[@]}" "${newly_created[@]}"
        err "[aur-integration] Failed to commit changes"
        return 1
    fi
    
    # shellcheck disable=SC2034 # read by aur-deploy.sh
    AUR_COMMIT_CREATED="true"
    log "[aur-integration] Committed changes to AUR repository"
    
    # Push to AUR if auto-push is enabled
    if [[ "$AUR_AUTO_PUSH" == "true" ]]; then
        if ! push_to_aur "$pkgname"; then
            _aur_push_failed "$pkgname" "$aur_repo_path"
            return 1
        fi
        # shellcheck disable=SC2034 # read by aur-deploy.sh
        AUR_PUSH_SUCCEEDED="true"
    else
        log "[aur-integration] Auto-push disabled. Run 'aurgen aur-push' to push changes"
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
    aur_clone_unlocked "$aur_repo_path" || return 1

    local repo_status
    if ! repo_status=$(GIT_OPTIONAL_LOCKS=0 _aur_clone_git "$aur_repo_path" status --porcelain --untracked-files=no) || [[ -n "$repo_status" ]]; then
        err "[aur-integration] AUR clone $aur_repo_path has uncommitted changes, or git status failed there; commit or discard the changes in $aur_repo_path, then re-run aurgen aur-push"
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
    _aur_check_srcinfo_base <(printf '%s\n' "$srcinfo") "$pkgname" ".SRCINFO in HEAD of $aur_repo_path" allow-missing || return 1
    aur_validate_local_sources "$aur_repo_path" "$commit" 0 <<< "$srcinfo" || return 1
    _commit="$commit"
}

_aur_report_push_divergence() {
    local repo="$1" remote="$2"
    err "[aur-push] AUR clone $repo has diverged from $remote (it has unpushed commits and $remote has commits it lacks); run aurgen aur-deploy --rollback to drop the local commits, then git -C $(printf '%q' "$repo") pull --ff-only and re-run aurgen aur --deploy"
}

# Count commits ahead of origin's advertised master using only local history.
_aur_preview_push_count() {
    local repo="$1" remote=origin ref=refs/heads/master refs tip counts behind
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
            _aur_report_push_divergence "$repo" "$remote"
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
            _aur_preview_push_count "$aur_repo_path" ahead || return 1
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
                _aur_report_push_divergence "$aur_repo_path" origin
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

# Fast-forward an AUR clone to origin's master, the branch every push publishes. A clone that is
# current or only ahead is left alone and a diverged one is refused. A dry run reads origin's
# master with ls-remote and writes nothing to the clone. The results are left in AUR_PULL_BEFORE
# and AUR_PULL_AFTER (HEAD before and after; empty on an unborn branch), AUR_PULL_COMMITS (the
# commits the fast-forward takes; empty when a preview cannot count them) and AUR_PULL_UPDATED.
# Usage: pull_from_aur <pkgname>
pull_from_aur() {
    AUR_PULL_BEFORE="" AUR_PULL_AFTER="" AUR_PULL_COMMITS=0 AUR_PULL_UPDATED=false
    if (( ${dry_run:-0} )); then
        GIT_NO_LAZY_FETCH=1 _aur_with_clone_lock --read-only _aur_pull_repo "$1"
    else
        _aur_with_pull_lock _aur_pull_repo "$1"
    fi
}

# A pull also runs in a writable clone whose parent is read-only, as git pull --ff-only did.
# It takes the shared per-package lock whenever it can create or open it. Otherwise no other
# aurgen mode can lock, and so change, the clone either, and concurrent pulls exclude each
# other through a lock in the clone's own Git directory.
# Usage: _aur_with_pull_lock <command> <pkgname> [args...]
_aur_with_pull_lock() {
    local pkgname="$2"
    _aur_validate_clone_target "$pkgname" || return 1
    local lock_dir="$AUR_REPO_DIR/.aurgen-locks"
    local lock_path="$lock_dir/$pkgname" git_dir=""
    if [[ -w "$lock_path" ]] || { [[ ! -e "$lock_path" ]] && mkdir -p -- "$lock_dir" 2>/dev/null && [[ -w "$lock_dir" ]]; }; then
        _aur_with_clone_lock "$@"
        return $?
    fi
    if [[ ! -e "$lock_path" ]]; then
        # The command reports a missing clone without changing anything.
        if ! check_aur_repo_exists "$pkgname"; then
            "$@"
            return $?
        fi
        if ! git_dir=$(_aur_clone_git "$AUR_REPO_DIR/$pkgname" rev-parse --absolute-git-dir 2>/dev/null) || [[ -z "$git_dir" ]]; then
            err "[aur-integration] Cannot find the Git directory of $AUR_REPO_DIR/$pkgname"
            return 1
        fi
        lock_path="$git_dir/aurgen-pull.lock"
        debug "[aur-integration] $lock_dir is not writable; locking the pull with $lock_path"
    fi
    local lock_fd rc=0
    # flock takes an exclusive lock through a read-only descriptor too.
    if [[ -e "$lock_path" && ! -w "$lock_path" ]]; then
        exec {lock_fd}<"$lock_path" || { err "[aur-integration] Cannot open AUR clone lock $lock_path"; return 1; }
    elif ! exec {lock_fd}>>"$lock_path"; then
        err "[aur-integration] Cannot open AUR clone lock $lock_path"
        return 1
    fi
    if aurgen_lock_output "$lock_fd" "$lock_path"; then
        "$@" || rc=$?
        # Git may have passed the descriptor to a background helper.
        flock -u "$lock_fd"
    else
        err "[aur-integration] AUR clone $AUR_REPO_DIR/$pkgname is locked by another operation. Retry when it finishes."
        rc=1
    fi
    exec {lock_fd}>&-
    return "$rc"
}

# The commands a pull message names keep the sibling clone --package selected.
# Usage: _aur_pull_command <pkgname> <mode words...>
_aur_pull_command() {
    local pkgname="$1"
    shift
    if [[ -n "${AURGEN_AUR_PACKAGE:-}" ]]; then
        printf 'aurgen %s --package %s\n' "$*" "$pkgname"
    else
        printf 'aurgen %s\n' "$*"
    fi
}

# A preview cannot fetch the tip origin advertises. A HEAD that the last fetched origin/master
# already contains is only behind, since the AUR refuses non-fast-forward pushes.
# Usage: _aur_preview_unfetched_pull <aur_repo_path> <pkgname> <head-or-empty> <tip>
_aur_preview_unfetched_pull() {
    local repo="$1" pkgname="$2" before="$3" tip="$4" own=""
    AUR_PULL_COMMITS=""
    if [[ -n "$before" ]] && { ! own=$(aur_publish_ahead_count "$repo") || [[ "$own" != 0 ]]; }; then
        err "[aur-pull] (dry run) origin has commits not yet fetched into $repo, and the clone has commits the last fetched origin/master lacks, so the preview cannot tell a fast-forward from a divergence; run $(_aur_pull_command "$pkgname" aur-pull) without --dry-run, which fetches them and refuses a diverged clone without changing it"
        return 1
    fi
    log "[aur-pull] (dry run) Would fetch origin's master ${tip:0:12} and fast-forward $repo to it (its commits are not fetched yet)"
}

_aur_pull_repo() {
    local pkgname="$1"
    local aur_repo_path="$AUR_REPO_DIR/$pkgname" label="[aur-pull]"
    local op="" repo_status="" head_status=0 before="" refs="" tip="" counts="" behind="" ahead=0
    (( ${dry_run:-0} )) && label="[aur-pull] (dry run)"
    if ! check_aur_repo_exists "$pkgname"; then
        err "[aur-pull] AUR clone does not exist: $aur_repo_path; run aurgen aur-init first"
        return 1
    fi
    aur_clone_unlocked "$aur_repo_path" || return 1
    if op=$(aur_clone_operation "$aur_repo_path"); then
        err "[aur-pull] AUR clone $aur_repo_path has a $op in progress; $(aur_clone_operation_hint "$aur_repo_path" "$op")"
        return 1
    fi
    if ! repo_status=$(GIT_OPTIONAL_LOCKS=0 _aur_clone_git "$aur_repo_path" status --porcelain --untracked-files=no) || [[ -n "$repo_status" ]]; then
        err "[aur-pull] AUR clone $aur_repo_path has uncommitted changes, or git status failed there; commit or discard the changes there before pulling"
        return 1
    fi
    _aur_clone_git "$aur_repo_path" symbolic-ref -q HEAD >/dev/null 2>&1 || head_status=$?
    if (( head_status == 1 )); then
        err "[aur-pull] AUR clone $aur_repo_path has a detached HEAD; check out its branch first: git -C $(printf '%q' "$aur_repo_path") switch master"
        return 1
    elif (( head_status != 0 )); then
        err "[aur-pull] Cannot read HEAD in $aur_repo_path"
        return 1
    fi
    before=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null) || before=""
    # shellcheck disable=SC2034 # result variable read by mode_aur_pull
    AUR_PULL_BEFORE="$before" AUR_PULL_AFTER="$before"

    local -a git_cmd=(_aur_clone_git "$aur_repo_path")
    aur_apply_ssh_key git_cmd
    if ! refs=$("${git_cmd[@]}" ls-remote --refs -- origin refs/heads/master 2>>"${AURGEN_ERROR_LOG:-/dev/null}"); then
        err "$label Cannot query origin from $aur_repo_path; check its origin URL and the AUR SSH access, then retry"
        return 1
    fi
    # ls-remote patterns can match a suffix of another ref. Use only the exact name.
    tip=$(awk -F '\t' '$2 == "refs/heads/master" { print $1; exit }' <<< "$refs") || return 1
    if [[ -z "$tip" ]]; then
        log "$label origin has no master branch yet; nothing to pull into $aur_repo_path"
        return 0
    fi
    if (( ! ${dry_run:-0} )); then
        if ! "${git_cmd[@]}" fetch -q origin "+refs/heads/master:$AUR_PUBLISH_REF" 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
            err "[aur-pull] Cannot fetch master from origin into $aur_repo_path"
            return 1
        fi
        # origin may have moved since ls-remote: fast-forward to what was fetched.
        tip=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet "${AUR_PUBLISH_REF}^{commit}" 2>/dev/null) || tip=""
        if [[ -z "$tip" ]]; then
            err "[aur-pull] Cannot read the fetched origin/master in $aur_repo_path"
            return 1
        fi
    elif ! _aur_clone_git "$aur_repo_path" cat-file -e "${tip}^{commit}" 2>/dev/null; then
        _aur_preview_unfetched_pull "$aur_repo_path" "$pkgname" "$before" "$tip"
        return $?
    fi

    if [[ -z "$before" ]]; then
        behind=$(_aur_clone_git "$aur_repo_path" rev-list --count "$tip" -- 2>/dev/null) || behind=""
    elif counts=$(_aur_clone_git "$aur_repo_path" rev-list --left-right --count "$tip...HEAD" -- 2>/dev/null); then
        IFS=$'\t' read -r behind ahead <<< "$counts"
    fi
    if [[ ! "$behind" =~ ^[0-9]+$ || ! "$ahead" =~ ^[0-9]+$ ]]; then
        err "$label Cannot compare HEAD with origin's master in $aur_repo_path"
        return 1
    fi
    if (( behind == 0 )); then
        if (( ahead > 0 )); then
            log "$label AUR clone $aur_repo_path is up to date with origin's master and has $ahead unpushed commit(s); run $(_aur_pull_command "$pkgname" aur-push) to publish them"
        else
            log "$label AUR clone $aur_repo_path is up to date with origin's master"
        fi
        return 0
    fi
    if (( ahead > 0 )); then
        # Missing parents in a shallow clone can look like divergence.
        if [[ "$(_aur_clone_git "$aur_repo_path" rev-parse --is-shallow-repository 2>/dev/null)" != false ]]; then
            err "$label Cannot verify ancestry of origin's master with the history in $aur_repo_path. Fetch the missing history from origin and retry."
            return 1
        fi
        err "$label AUR clone $aur_repo_path has diverged from origin (it has $ahead unpushed commit(s) and origin has $behind commit(s) it lacks); run $(_aur_pull_command "$pkgname" aur-deploy --rollback) to drop the local commits, then re-run $(_aur_pull_command "$pkgname" aur-pull)"
        return 1
    fi
    # shellcheck disable=SC2034 # result variable read by mode_aur_pull
    AUR_PULL_COMMITS="$behind"
    if (( ${dry_run:-0} )); then
        log "$label Would fast-forward $aur_repo_path by $behind commit(s) to origin's master ${tip:0:12}"
        return 0
    fi
    # An unborn branch takes origin's master as its first commit. Like a deploy, never replace
    # an ignored local file (a patch being prepared) with an incoming one.
    if ! _aur_clone_git "$aur_repo_path" merge --ff-only --no-overwrite-ignore -q "$tip"; then
        err "[aur-pull] Failed to fast-forward $aur_repo_path to origin's master; if Git named local files the incoming commits would overwrite, move them aside and retry"
        return 1
    fi
    AUR_PULL_AFTER=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null) || AUR_PULL_AFTER=""
    if [[ "$AUR_PULL_AFTER" != "$tip" ]]; then
        err "[aur-pull] HEAD of $aur_repo_path is not origin's master after the fast-forward"
        return 1
    fi
    # shellcheck disable=SC2034 # result variable read by mode_aur_pull
    AUR_PULL_UPDATED=true
    log "[aur-pull] Fast-forwarded $aur_repo_path by $behind commit(s) to origin's master ${tip:0:12}"
}

# Validate AUR repository. With a commit, install= hooks are read from that commit.
# Usage: validate_aur_repo <pkgname> [commit]
# Returns: 0 if valid, 1 if invalid
validate_aur_repo() {
    local pkgname="$1" commit="${2:-}"
    local aur_repo_path="$AUR_REPO_DIR/$pkgname"
    _aur_validate_clone_target "$pkgname" || return 1

    log "[aur-integration] Validating AUR repository: $pkgname"
    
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

# Empty output means unpublished; failure means the RPC could not be used.
aur_rpc_version() {
    local pkgname="$1"
    local body count version
    command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
    body=$(curl -fsS --max-time 10 "https://aur.archlinux.org/rpc/v5/info/${pkgname}" 2>/dev/null) || return 1
    count=$(jq -r '.resultcount' <<< "$body" 2>/dev/null) || return 1
    [[ "$count" =~ ^[0-9]+$ ]] || return 1
    [[ "$count" != 0 ]] || return 0
    version=$(jq -er '.results[0].Version | select(type == "string")' <<< "$body" 2>/dev/null) || return 1
    [[ "$version" =~ ^.+-[0-9]+(\.[0-9]+)?$ ]] || return 1
    printf '%s\n' "$version"
}

# Print the RPC Maintainer of a package: empty for JSON null (orphaned).
# Returns 2 when the package is not published, 1 when curl, jq or the RPC is
# unavailable or the reply carries no Maintainer field.
# Usage: aur_rpc_maintainer <pkgname>
aur_rpc_maintainer() {
    local pkgname="$1"
    local body count maintainer
    command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
    body=$(curl -fsS --max-time 10 "https://aur.archlinux.org/rpc/v5/info/${pkgname}" 2>/dev/null) || return 1
    count=$(jq -r '.resultcount' <<< "$body" 2>/dev/null) || return 1
    [[ "$count" =~ ^[0-9]+$ ]] || return 1
    [[ "$count" != 0 ]] || return 2
    # has(): a missing Maintainer is unknown; only JSON null is an orphan.
    maintainer=$(jq -er '.results[0] | if has("Maintainer") then (.Maintainer // "" | strings) else error("no maintainer") end' <<< "$body" 2>/dev/null) || return 1
    printf '%s\n' "$maintainer"
}

# Print the RPC Keywords of a package, one per line.
# Returns 2 when the package is not published, 1 when curl, jq or the RPC is
# unavailable or the reply carries no Keywords array.
# Usage: aur_rpc_keywords <pkgname>
aur_rpc_keywords() {
    local pkgname="$1"
    local body count keywords
    command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
    body=$(curl -fsS --max-time 10 "https://aur.archlinux.org/rpc/v5/info/${pkgname}" 2>/dev/null) || return 1
    count=$(jq -r '.resultcount' <<< "$body" 2>/dev/null) || return 1
    [[ "$count" =~ ^[0-9]+$ ]] || return 1
    [[ "$count" != 0 ]] || return 2
    keywords=$(jq -r '.results[0].Keywords | if type == "array" then .[] | strings else error("no keywords") end' <<< "$body" 2>/dev/null) || return 1
    [[ -z "$keywords" ]] || printf '%s\n' "$keywords"
}

# True when the RPC lists the package and its Keywords set differs from
# AUR_KEYWORDS. An unpublished package or an unavailable RPC is false.
# Usage: aur_keywords_differ <pkgname>
aur_keywords_differ() {
    local remote want have
    local -a words=()
    remote=$(aur_rpc_keywords "$1") || return 1
    read -ra words <<< "${AUR_KEYWORDS:-}"
    want=$(printf '%s\n' "${words[@]}" | LC_ALL=C sort -u)
    have=$(LC_ALL=C sort -u <<< "$remote")
    [[ "$want" != "$have" ]]
}

# Print the AUR RPC version line. A failed fetch must not fail the caller.
# A numeric OutOfDate and a JSON null Maintainer are noted on that line, and
# set AUR_ST_OUT_OF_DATE (the flag date, else empty) and AUR_ST_ORPHANED
# (yes, no, or empty when unknown) for --json.
# Usage: aur_web_version <pkgname> [just-pushed]
aur_web_version() {
    local pkgname="$1"
    local just_pushed="${2:-}"
    AUR_ST_OUT_OF_DATE=""
    AUR_ST_ORPHANED=""
    if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        return 0
    fi
    local web_body web_count web_ver web_note out_of_date flagged_on orphaned
    web_body=$(mktemp) || { echo "AUR web: unavailable"; return 0; }
    if curl -fsS --max-time 10 "https://aur.archlinux.org/rpc/v5/info/${pkgname}" >| "$web_body" 2>/dev/null; then
        web_count=$(jq -r '.resultcount' "$web_body" 2>/dev/null) || web_count=""
        if [[ "$web_count" == "0" ]]; then
            if [[ "$just_pushed" == "just-pushed" ]]; then
                echo "AUR web: not listed yet (the AUR index can lag a few minutes)"
            else
                echo "AUR web: not published"
            fi
        elif [[ "$web_count" =~ ^[0-9]+$ ]]; then
            web_ver=$(jq -r '.results[0].Version' "$web_body" 2>/dev/null) || web_ver=""
            if [[ -n "$web_ver" && "$web_ver" != "null" ]]; then
                web_note=""
                # || true: errtrace would otherwise turn a bad jq or date into a fatal exit.
                out_of_date=$(jq -r '.results[0].OutOfDate | select(type == "number")' "$web_body" 2>/dev/null || true)
                if [[ "$out_of_date" =~ ^[0-9]+$ ]]; then
                    # LC_ALL=C: a Turkish locale must not change the calendar date.
                    flagged_on=$(LC_ALL=C date -u -d "@$out_of_date" +%F 2>/dev/null || true)
                    if [[ -n "$flagged_on" ]]; then
                        web_note+=" (flagged out of date since ${flagged_on})"
                        AUR_ST_OUT_OF_DATE="$flagged_on"
                    fi
                fi
                # has(): a missing Maintainer is not an orphan; only JSON null is.
                orphaned=$(jq -r '.results[0] | if has("Maintainer") and (.Maintainer == null) then "yes" else "no" end' "$web_body" 2>/dev/null || true)
                if [[ "$orphaned" == "yes" ]]; then
                    web_note+=" (orphaned)"
                fi
                [[ "$orphaned" == yes || "$orphaned" == no ]] && AUR_ST_ORPHANED="$orphaned"
                echo "AUR web: ${web_ver}${web_note}"
            else
                echo "AUR web: unavailable"
            fi
        else
            echo "AUR web: unavailable"
        fi
    else
        echo "AUR web: unavailable"
    fi
    rm -f "$web_body"
}

# Fill AUR_ST_AUR_WEB in this shell: a $(...) capture would drop the
# AUR_ST_OUT_OF_DATE and AUR_ST_ORPHANED that aur_web_version sets.
_aur_st_fetch_web() {
    local web_out
    AUR_ST_AUR_WEB=""
    web_out=$(mktemp) || return 0
    aur_web_version "$1" >| "$web_out"
    AUR_ST_AUR_WEB="$(sed 's/^AUR web: //' "$web_out")"
    rm -f "$web_out"
}

# Probe GitHub release tarball and detached signature (.sig/.asc) via asset_exists.
# Never fails aur-status or alters exit codes: offline or failing probes yield "unknown".
_aur_st_fetch_github() {
    local pkgname="$1"
    AUR_ST_GH_RELEASE=""
    AUR_ST_GH_TAG=""
    AUR_ST_GH_TARBALL=""
    AUR_ST_GH_SIGNATURE=""

    local source_kind="${PKG_SOURCE:-release}"
    : "${source_kind:=release}"
    [[ "$source_kind" == "release" ]] || return 0

    [[ -n "${SRCINFO:-}" && -f "$SRCINFO" ]] || return 0
    # A -git package builds from the repository; it never has release assets.
    local pkgbase=""
    pkgbase=$(aur_srcinfo_field pkgbase "$SRCINFO" 2>/dev/null) || pkgbase=""
    if [[ "$pkgbase" == *-git ]] || grep -Eq '^[[:space:]]*source(_[A-Za-z0-9_]+)?[[:space:]]*=.*git\+' "$SRCINFO" 2>/dev/null; then
        return 0
    fi
    local pkgver=""
    pkgver=$(aur_srcinfo_field pkgver "$SRCINFO" 2>/dev/null) || pkgver=""
    [[ -n "$pkgver" ]] || return 0

    local proj_root="${PROJECT_ROOT:-}"
    if [[ -z "$proj_root" && -n "${SRCINFO:-}" ]]; then
        proj_root=$(git -C "$(dirname "$SRCINFO")" rev-parse --show-toplevel 2>/dev/null || true)
    fi
    if [[ -z "$proj_root" ]]; then
        proj_root=$(git rev-parse --show-toplevel 2>/dev/null || true)
    fi
    [[ -n "$proj_root" ]] || return 0

    local origin_url="" gh_owner="" gh_repo=""
    # The raw origin can carry a token; read it untraced and without userinfo.
    origin_url=$(_import_origin_url git -C "$proj_root" || true)
    origin_url="${origin_url%/}"
    if [[ "$origin_url" =~ github\.com[:/]([^/]+)/([^/]+)$ ]]; then
        gh_owner="${GH_USER:-${BASH_REMATCH[1]}}"
        gh_repo="${BASH_REMATCH[2]%.git}"
    fi
    [[ -n "$gh_owner" && -n "$gh_repo" ]] || return 0

    # aur mode writes the release tag into the source URL; probe that one.
    local tag="" src_tag=""
    src_tag=$(sed -n 's|.*/releases/download/\([^/]*\)/.*|\1|p' "$SRCINFO" 2>/dev/null | head -n 1)
    if [[ -n "$src_tag" ]]; then
        tag="$src_tag"
    elif git -C "$proj_root" show-ref --verify --quiet "refs/tags/${pkgver}" 2>/dev/null && \
        ! git -C "$proj_root" show-ref --verify --quiet "refs/tags/v${pkgver}" 2>/dev/null; then
        tag="${pkgver}"
    else
        tag="v${pkgver}"
    fi

    set_signature_ext
    local sig_ext="${SIGNATURE_EXT:-.sig}"
    if (( ${ascii_armor:-0} == 0 )); then
        if grep -Eq '^[[:space:]]*source(_[a-zA-Z0-9_]+)?[[:space:]]*=.*\.asc$' "$SRCINFO" 2>/dev/null; then
            sig_ext=".asc"
        elif grep -Eq '^[[:space:]]*source(_[a-zA-Z0-9_]+)?[[:space:]]*=.*\.sig$' "$SRCINFO" 2>/dev/null; then
            sig_ext=".sig"
        fi
    fi

    local tarball="${pkgname}-${pkgver}.tar.gz"
    local tarball_url="https://github.com/${gh_owner}/${gh_repo}/releases/download/${tag}/${tarball}"
    local sig_name="${tarball}${sig_ext}"
    local sig_url="${tarball_url}${sig_ext}"

    local AURGEN_LOG="${AURGEN_LOG:-/dev/null}"
    local AURGEN_ERROR_LOG="${AURGEN_ERROR_LOG:-/dev/null}"
    local tarball_rc=0 sig_rc=0
    asset_exists "$tarball_url" "$tag" "$tarball" || tarball_rc=$?
    case "$tarball_rc" in
        0) AUR_ST_GH_TARBALL="present" ;;
        1) AUR_ST_GH_TARBALL="missing" ;;
        *) AUR_ST_GH_TARBALL="unknown" ;;
    esac
    asset_exists "$sig_url" "$tag" "$sig_name" || sig_rc=$?
    case "$sig_rc" in
        0) AUR_ST_GH_SIGNATURE="present" ;;
        1) AUR_ST_GH_SIGNATURE="missing" ;;
        *) AUR_ST_GH_SIGNATURE="unknown" ;;
    esac

    AUR_ST_GH_TAG="$tag"
    AUR_ST_GH_RELEASE="${tag} (tarball: ${AUR_ST_GH_TARBALL}, signature: ${AUR_ST_GH_SIGNATURE})"
}

_aur_print_file_diff() {
    local label="$1" left="$2" right="$3"
    if ! _aur_safe_clone_artifact "$left"; then
        echo "Diff ($label): refusing to read symlink or non-regular file in AUR clone ($left)"
        return 0
    elif [[ ! -f "$left" && ! -f "$right" ]]; then
        echo "Diff ($label): missing in both AUR clone and generated artifacts"
        return 0
    elif [[ ! -f "$left" ]]; then
        echo "Diff ($label): missing in AUR clone ($left)"
        return 0
    elif [[ ! -f "$right" ]]; then
        echo "Diff ($label): missing generated artifact${right:+ ($right)}"
        return 0
    elif cmp -s -- "$left" "$right"; then
        echo "Diff ($label): identical"
        return 0
    fi
    diff -u -- "$left" "$right" || true
}

_aur_st_version() {
    local srcinfo="$1" epoch pkgver pkgrel
    [[ -f "$srcinfo" ]] || return 1
    pkgver=$(aur_srcinfo_field pkgver "$srcinfo") || return 1
    pkgrel=$(aur_srcinfo_field pkgrel "$srcinfo") || return 1
    epoch=$(aur_srcinfo_field epoch "$srcinfo") || epoch=""
    printf '%s\n' "${epoch:+${epoch}:}${pkgver}-${pkgrel}"
}

_aur_st_inspect_deployment() {
    local repo="$1" name src dest details="" changed=""
    local missing_hook=0 hook_difference="install scriptlet differs or is missing"
    local -a install_files=() extra_files=()
    local -A extra_names=()
    [[ -n "${PKGBUILD:-}" || -n "${SRCINFO:-}" ]] || return 0
    local pkgbuild_src="${PKGBUILD:-$(dirname -- "$SRCINFO")/PKGBUILD}"
    local srcinfo="${SRCINFO:-$(dirname -- "$pkgbuild_src")/.SRCINFO}"
    [[ -f "$pkgbuild_src" || -f "$srcinfo" || -L "$repo/PKGBUILD" || -e "$repo/PKGBUILD" \
        || -L "$repo/.SRCINFO" || -e "$repo/.SRCINFO" ]] || return 0

    AUR_ST_FILES=(PKGBUILD .SRCINFO)
    AUR_ST_SOURCES=([PKGBUILD]="$pkgbuild_src" [.SRCINFO]="$srcinfo")
    [[ -f "$srcinfo" ]] || srcinfo=""
    if _aur_install_sources "$srcinfo" "$pkgbuild_src" install_files AUR_ST_SOURCES allow-missing; then
        AUR_ST_FILES+=("${install_files[@]}")
        # Only the incoming metadata lists every scriptlet or source the clone must keep.
        if [[ -n "$srcinfo" ]]; then
            mapfile -d '' -t AUR_ST_STALE_FILES < <(aur_stale_install_files "$repo" "${install_files[0]:-}" "$srcinfo" -z)
            wait "$!" || details="cannot determine stale install scriptlets"
        fi
    else
        details="cannot determine expected install scriptlets"
    fi
    # Deploy commits the configured extra files too; a missing one is reported per name below.
    if _aur_extra_sources extra_files AUR_ST_SOURCES allow-missing; then
        AUR_ST_FILES+=("${extra_files[@]}")
        for name in "${extra_files[@]}"; do
            extra_names["$name"]=1
        done
        _aur_keep_staged_files AUR_ST_STALE_FILES "${extra_files[@]}"
    else
        details+="${details:+, }cannot resolve aur_integration.extra_files"
    fi

    for name in "${AUR_ST_FILES[@]}"; do
        src="${AUR_ST_SOURCES[$name]}"
        dest="$repo/$name"
        if ! _aur_safe_clone_artifact "$dest"; then
            details+="${details:+, }symlink or non-regular file in AUR clone: $name"
            continue
        fi
        if [[ "$name" == .SRCINFO ]]; then
            AUR_ST_AUR_VER=$(_aur_st_version "$dest") || AUR_ST_AUR_VER=""
        fi
        if [[ -n "${extra_names[$name]:-}" ]]; then
            # A version bump does not imply an extra file change, so name it even then.
            [[ -f "$src" && -f "$dest" ]] && cmp -s -- "$src" "$dest" && continue
            details+="${details:+, }extra file $(printf '%q' "$name") differs or is missing"
            continue
        fi
        if [[ -f "$src" && -f "$dest" ]]; then
            cmp -s -- "$src" "$dest" && continue
            case "$name" in
                PKGBUILD) changed="PKGBUILD differs" ;;
                .SRCINFO) changed="${changed:-only metadata differs}" ;;
                *) changed="$hook_difference" ;;
            esac
        elif [[ "$name" != PKGBUILD && "$name" != .SRCINFO ]]; then
            missing_hook=1
        elif [[ ! -f "$src" ]]; then
            details+="${details:+, }missing generated $name"
        else
            details+="${details:+, }$name missing in AUR clone"
        fi
    done
    if (( missing_hook )); then
        details+="${details:+, }$hook_difference"
    fi
    # Deploy deletes what .SRCINFO omits. Promise that only when the current PKGBUILD cannot
    # name the hook either; otherwise .SRCINFO may predate an edit that uses it.
    local i
    local -a recipe_uses=()
    local -A unconfirmed=()
    if (( ${#AUR_ST_STALE_FILES[@]} )) && [[ -f "$pkgbuild_src" ]]; then
        mapfile -t recipe_uses < <(_aur_recipe_hook_references "$pkgbuild_src" "${AUR_ST_STALE_FILES[@]}")
        if ! wait "$!"; then
            recipe_uses=()
            for i in "${!AUR_ST_STALE_FILES[@]}"; do
                recipe_uses+=("$((i + 1))")
            done
        fi
        for i in "${recipe_uses[@]}"; do
            unconfirmed["$i"]=1
        done
    fi
    for i in "${!AUR_ST_STALE_FILES[@]}"; do
        name="$(printf '%q' "${AUR_ST_STALE_FILES[i]}")"
        if [[ -n "${unconfirmed[$((i + 1))]:-}" ]]; then
            details+="${details:+, }install scriptlet $name is not in .SRCINFO, but PKGBUILD may use it; regenerate .SRCINFO to see whether deploy deletes it"
        else
            details+="${details:+, }stale install scriptlet $name will be deleted"
        fi
    done

    AUR_ST_GEN_VER=$(_aur_st_version "$srcinfo") || AUR_ST_GEN_VER=""
    if [[ -n "$details" ]]; then
        AUR_ST_VERDICT="deploy pending; $details"
    elif [[ -n "$AUR_ST_GEN_VER" && -n "$AUR_ST_AUR_VER" && "$AUR_ST_GEN_VER" != "$AUR_ST_AUR_VER" ]]; then
        AUR_ST_VERDICT="deploy pending"
    elif [[ -n "$changed" ]]; then
        AUR_ST_VERDICT="deploy pending; $changed"
    else
        if [[ -n "$AUR_ST_GEN_VER" && -n "$AUR_ST_AUR_VER" ]]; then
            AUR_ST_VERDICT="up to date"
        fi
        return 0
    fi
    AUR_ST_RC=3
}

_aur_inspect_status() {
    local pkgname="$1"
    local aur_repo_path="$AUR_REPO_DIR/$pkgname"
    AUR_ST_REPO_EXISTS=0
    AUR_ST_REPO_PATH="$aur_repo_path"
    AUR_ST_GIT_STATUS=""
    AUR_ST_REMOTE_STATUS=""
    AUR_ST_AHEAD_COUNT=""
    AUR_ST_UPSTREAM_AHEAD_COUNT=""
    AUR_ST_BEHIND_COUNT=""
    AUR_ST_AUR_VER=""
    AUR_ST_GEN_VER=""
    AUR_ST_VERDICT=""
    AUR_ST_RELEASE_PENDING=""
    AUR_ST_FILES=()
    declare -gA AUR_ST_SOURCES=()
    AUR_ST_STALE_FILES=()
    AUR_ST_AUR_WEB=""
    AUR_ST_OUT_OF_DATE=""
    AUR_ST_ORPHANED=""
    AUR_ST_GH_RELEASE=""
    AUR_ST_GH_TAG=""
    AUR_ST_GH_TARBALL=""
    AUR_ST_GH_SIGNATURE=""
    AUR_ST_INDEX_LOCK=""
    AUR_ST_GIT_OPERATION=""
    AUR_ST_HTTPS_PUSH_URL=""
    AUR_ST_RC=0

    if ! check_aur_repo_exists "$pkgname"; then
        AUR_ST_RC=1
        _aur_st_fetch_web "$pkgname"
        _aur_st_fetch_github "$pkgname"
        return 1
    fi

    AUR_ST_REPO_EXISTS=1
    # aur-deploy and aur-push refuse both; they do not change the exit code here.
    AUR_ST_INDEX_LOCK="$(aur_index_lock "$aur_repo_path")" || AUR_ST_INDEX_LOCK=""
    AUR_ST_GIT_OPERATION="$(aur_clone_operation "$aur_repo_path")" || AUR_ST_GIT_OPERATION=""
    AUR_ST_HTTPS_PUSH_URL="$(aur_https_push_url "$aur_repo_path")" || AUR_ST_HTTPS_PUSH_URL=""
    AUR_ST_GIT_STATUS=$(_aur_clone_git "$aur_repo_path" status --porcelain 2>/dev/null || echo "error")
    AUR_ST_REMOTE_STATUS=$(_aur_clone_git "$aur_repo_path" status --porcelain --branch 2>/dev/null | grep '^##' || echo "error")

    _aur_st_inspect_deployment "$aur_repo_path"
    if [[ -f "${SRCINFO:-}" ]]; then
        local gen_pkgver
        gen_pkgver=$(aur_srcinfo_field pkgver "$SRCINFO") || gen_pkgver=""
        if [[ -n "$gen_pkgver" ]]; then
            local pkgbase=""
            pkgbase=$(aur_srcinfo_field pkgbase "$SRCINFO" 2>/dev/null) || pkgbase=""
            # A signed-tag source is git+ too, but it packages a version tag; only -git is skipped.
            if [[ "$pkgbase" != *-git ]]; then
                local proj_root="${PROJECT_ROOT:-}"
                if [[ -z "$proj_root" ]]; then
                    proj_root=$(git -C "$(dirname "$SRCINFO")" rev-parse --show-toplevel 2>/dev/null || true)
                fi
                if [[ -n "$proj_root" ]] && command -v vercmp >/dev/null 2>&1; then
                    if ! declare -F detect_project_version >/dev/null 2>&1; then
                        # shellcheck source=project-metadata.sh
                        # shellcheck disable=SC1091
                        . "$LIB_INSTALL_DIR/project-metadata.sh"
                    fi
                    local ver_src="" tag_ver=""
                    IFS=$'\t' read -r ver_src tag_ver < <(detect_project_version "$proj_root")
                    # A tagless project takes pkgver from VERSION, so a bumped VERSION is unpackaged too.
                    if [[ ( "$ver_src" == "tag" || "$ver_src" == "version-file" ) && -n "$tag_ver" ]] && (( $(vercmp "$tag_ver" "$gen_pkgver") > 0 )); then
                        AUR_ST_RELEASE_PENDING="$tag_ver"
                        AUR_ST_RC=3
                    fi
                fi
            fi
        fi
    fi

    # Commits that are not on origin's master still need a push. Same rule as aur-push, which
    # publishes origin/master..HEAD whatever the branch tracks. Without a fetched origin/master,
    # count against @{u}; a first commit to an empty AUR repo has neither.
    local ahead_count=""
    if ahead_count=$(aur_publish_ahead_count "$aur_repo_path") \
        || ahead_count=$(aur_ahead_count "$aur_repo_path"); then
        AUR_ST_AHEAD_COUNT="$ahead_count"
        if [[ "$ahead_count" =~ ^[0-9]+$ ]] && (( ahead_count > 0 )); then
            AUR_ST_RC=3
        fi
    elif _aur_clone_git "$aur_repo_path" remote get-url origin >/dev/null 2>&1 \
        && _aur_clone_git "$aur_repo_path" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
        AUR_ST_RC=3
    fi

    local behind_count=""
    if behind_count=$(aur_behind_count "$aur_repo_path"); then
        AUR_ST_BEHIND_COUNT="$behind_count"
    fi
    # Divergence compares both directions against the same ref the behind count used.
    AUR_ST_UPSTREAM_AHEAD_COUNT="$(aur_ahead_count "$aur_repo_path")" || AUR_ST_UPSTREAM_AHEAD_COUNT=""

    _aur_st_fetch_web "$pkgname"
    _aur_st_fetch_github "$pkgname"
    return "$AUR_ST_RC"
}

_aur_print_status_json() {
    local pkgname="$1"
    local include_config="${2:-0}"
    local pending="false" repo_exists="false" git_clean="null"
    (( AUR_ST_RC == 3 )) && pending="true"
    (( AUR_ST_REPO_EXISTS == 1 )) && repo_exists="true"

    local modified_json="[]"
    if (( AUR_ST_REPO_EXISTS == 1 )); then
        if [[ "$AUR_ST_GIT_STATUS" == "error" ]]; then
            git_clean="null"
        elif [[ -z "$AUR_ST_GIT_STATUS" ]]; then
            git_clean="true"
        else
            git_clean="false"
            local line items=""
            while IFS= read -r line; do
                [[ -n "$line" ]] || continue
                items+="${items:+, }\"$(_aurgen_json_escape "$line")\""
            done <<< "$AUR_ST_GIT_STATUS"
            modified_json="[$items]"
        fi
    fi

    local remote_json="null" ahead_json="null" behind_json="null" aur_ver_json="null" gen_ver_json="null" verdict_json="null" release_pending_json="null" aur_web_json="null"
    if [[ -n "$AUR_ST_REMOTE_STATUS" && "$AUR_ST_REMOTE_STATUS" != "error" ]]; then
        remote_json="\"$(_aurgen_json_escape "$AUR_ST_REMOTE_STATUS")\""
    fi
    if [[ "$AUR_ST_AHEAD_COUNT" =~ ^[0-9]+$ ]]; then
        ahead_json="$AUR_ST_AHEAD_COUNT"
    fi
    if [[ "$AUR_ST_BEHIND_COUNT" =~ ^[0-9]+$ ]]; then
        behind_json="$AUR_ST_BEHIND_COUNT"
    fi
    [[ -n "$AUR_ST_AUR_VER" ]] && aur_ver_json="\"$(_aurgen_json_escape "$AUR_ST_AUR_VER")\""
    [[ -n "$AUR_ST_GEN_VER" ]] && gen_ver_json="\"$(_aurgen_json_escape "$AUR_ST_GEN_VER")\""
    [[ -n "$AUR_ST_VERDICT" ]] && verdict_json="\"$(_aurgen_json_escape "$AUR_ST_VERDICT")\""
    [[ -n "${AUR_ST_RELEASE_PENDING:-}" ]] && release_pending_json="\"$(_aurgen_json_escape "$AUR_ST_RELEASE_PENDING")\""
    [[ -n "$AUR_ST_AUR_WEB" ]] && aur_web_json="\"$(_aurgen_json_escape "$AUR_ST_AUR_WEB")\""
    local out_of_date_json="null" orphaned_json="null" github_release_json="null"
    [[ "${AUR_ST_OUT_OF_DATE:-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && out_of_date_json="\"$AUR_ST_OUT_OF_DATE\""
    [[ "${AUR_ST_ORPHANED:-}" == yes ]] && orphaned_json="true"
    [[ "${AUR_ST_ORPHANED:-}" == no ]] && orphaned_json="false"
    if [[ -n "${AUR_ST_GH_TAG:-}" ]]; then
        github_release_json=$(printf '{"tag": "%s", "tarball": "%s", "signature": "%s"}' \
            "$(_aurgen_json_escape "$AUR_ST_GH_TAG")" \
            "$(_aurgen_json_escape "$AUR_ST_GH_TARBALL")" \
            "$(_aurgen_json_escape "$AUR_ST_GH_SIGNATURE")")
    fi

    printf '{'
    printf '"package": "%s", ' "$(_aurgen_json_escape "$pkgname")"
    printf '"repo_exists": %s, ' "$repo_exists"
    printf '"repo_path": "%s", ' "$(_aurgen_json_escape "$AUR_ST_REPO_PATH")"
    printf '"git_clean": %s, ' "$git_clean"
    printf '"modified_files": %s, ' "$modified_json"
    printf '"remote_status": %s, ' "$remote_json"
    printf '"ahead_count": %s, ' "$ahead_json"
    printf '"behind_count": %s, ' "$behind_json"
    printf '"aur_version": %s, ' "$aur_ver_json"
    printf '"generated_version": %s, ' "$gen_ver_json"
    printf '"verdict": %s, ' "$verdict_json"
    printf '"release_pending": %s, ' "$release_pending_json"
    printf '"index_lock": %s, ' "$(_aurgen_json_nullable_string "${AUR_ST_INDEX_LOCK:-}")"
    printf '"git_operation": %s, ' "$(_aurgen_json_nullable_string "${AUR_ST_GIT_OPERATION:-}")"
    printf '"https_push_url": %s, ' "$(_aurgen_json_nullable_string "${AUR_ST_HTTPS_PUSH_URL:-}")"
    printf '"pending": %s, ' "$pending"
    printf '"aur_web": %s, ' "$aur_web_json"
    printf '"aur_out_of_date": %s, ' "$out_of_date_json"
    printf '"aur_orphaned": %s, ' "$orphaned_json"
    printf '"github_release": %s' "$github_release_json"
    if (( include_config )); then
        local auto_push="false" validate_push="false"
        [[ "${AUR_AUTO_PUSH:-}" == "true" ]] && auto_push="true"
        [[ "${AUR_VALIDATE_BEFORE_PUSH:-}" == "true" ]] && validate_push="true"
        printf ', "aur_integration": {'
        printf '"aur_repo_dir": "%s", ' "$(_aurgen_json_escape "${AUR_REPO_DIR:-}")"
        printf '"auto_push": %s, ' "$auto_push"
        printf '"validate_before_push": %s, ' "$validate_push"
        printf '"git_user_name": "%s", ' "$(_aurgen_json_escape "${AUR_GIT_USER_NAME:-}")"
        printf '"git_user_email": "%s", ' "$(_aurgen_json_escape "${AUR_GIT_USER_EMAIL:-}")"
        printf '"ssh_key": "%s"' "$(_aurgen_json_escape "${AUR_SSH_KEY:-}")"
        printf '}'
    fi
    printf '}\n'
}

# Get AUR repository status.
# Returns 1 when the clone is missing, 3 when a deploy or push is pending, and 0 otherwise.
# Usage: get_aur_status <pkgname>
get_aur_status() {
    local pkgname="$1"
    local status=0
    _aur_inspect_status "$pkgname" || status=$?

    if (( ${AURGEN_JSON:-0} )); then
        _aur_print_status_json "$pkgname" 0
        return "$status"
    fi

    echo "=== AUR Repository Status: $pkgname ==="
    if (( AUR_ST_REPO_EXISTS == 0 )); then
        echo "Status: Repository does not exist"
        echo "Path: $AUR_ST_REPO_PATH"
        if [[ -n "$AUR_ST_AUR_WEB" ]]; then
            echo "AUR web: $AUR_ST_AUR_WEB"
        fi
        if [[ -n "$AUR_ST_GH_RELEASE" ]]; then
            echo "GitHub release: $AUR_ST_GH_RELEASE"
        fi
        return 1
    fi

    echo "Status: Repository exists"
    echo "Path: $AUR_ST_REPO_PATH"

    if [[ "$AUR_ST_GIT_STATUS" == "error" ]]; then
        echo "Git Status: Error accessing repository"
    elif [[ -z "$AUR_ST_GIT_STATUS" ]]; then
        echo "Git Status: Clean working directory"
    else
        echo "Git Status: Modified files:"
        printf '%s\n' "$AUR_ST_GIT_STATUS" | sed 's/^/  /'
    fi

    if [[ "$AUR_ST_REMOTE_STATUS" != "error" ]]; then
        echo "Remote Status: $AUR_ST_REMOTE_STATUS"
    fi
    if [[ "$AUR_ST_BEHIND_COUNT" =~ ^[0-9]+$ ]] && (( AUR_ST_BEHIND_COUNT > 0 )); then
        if [[ "$AUR_ST_UPSTREAM_AHEAD_COUNT" =~ ^[1-9][0-9]*$ ]]; then
            echo "Behind: ${AUR_ST_BEHIND_COUNT} commit(s) behind upstream and ${AUR_ST_UPSTREAM_AHEAD_COUNT} unpushed: the clone has diverged; run aurgen aur-deploy --rollback, then git -C $(printf '%q' "$AUR_ST_REPO_PATH") pull --ff-only"
        else
            echo "Behind: ${AUR_ST_BEHIND_COUNT} commit(s) behind upstream; run git -C $(printf '%q' "$AUR_ST_REPO_PATH") pull --ff-only"
        fi
    fi

    if [[ -n "$AUR_ST_VERDICT" ]]; then
        if [[ -n "$AUR_ST_AUR_VER" || -n "$AUR_ST_GEN_VER" ]]; then
            echo "Version: AUR ${AUR_ST_AUR_VER:-unknown}, generated ${AUR_ST_GEN_VER:-unknown} (${AUR_ST_VERDICT})"
        else
            echo "Deployment: $AUR_ST_VERDICT"
        fi
    fi

    if [[ -n "${AUR_ST_INDEX_LOCK:-}" ]]; then
        echo "Index lock: $AUR_ST_INDEX_LOCK is left over from an interrupted git command; if no git process is running there, remove it (aur-deploy and aur-push refuse until then)"
    fi
    if [[ -n "${AUR_ST_GIT_OPERATION:-}" ]]; then
        echo "Operation: $AUR_ST_GIT_OPERATION in progress; $(aur_clone_operation_hint "$AUR_ST_REPO_PATH" "$AUR_ST_GIT_OPERATION")"
    fi
    if [[ -n "${AUR_ST_HTTPS_PUSH_URL:-}" ]]; then
        echo "Push URL: $AUR_ST_HTTPS_PUSH_URL does not accept pushes; run: git -C $(printf '%q' "$AUR_ST_REPO_PATH") remote set-url --push origin ssh://aur@aur.archlinux.org/$(basename "$AUR_ST_REPO_PATH").git"
    fi

    if [[ -n "${AUR_ST_RELEASE_PENDING:-}" ]]; then
        echo "Release: ${AUR_ST_RELEASE_PENDING} is not packaged yet; run aurgen aur"
    fi

    if [[ -n "$AUR_ST_AUR_WEB" ]]; then
        echo "AUR web: $AUR_ST_AUR_WEB"
    fi

    if [[ -n "$AUR_ST_GH_RELEASE" ]]; then
        echo "GitHub release: $AUR_ST_GH_RELEASE"
    fi

    if (( ${AURGEN_STATUS_DIFF:-0} )); then
        echo ""
        echo "=== AUR Clone Diff ==="
        local name
        for name in "${AUR_ST_FILES[@]}"; do
            _aur_print_file_diff "$name" "$AUR_ST_REPO_PATH/$name" "${AUR_ST_SOURCES[$name]}"
        done
        for name in "${AUR_ST_STALE_FILES[@]}"; do
            printf 'Diff (%q): pending deletion from AUR clone\n' "$name"
        done
        if [[ -n "$AUR_ST_GIT_STATUS" && "$AUR_ST_GIT_STATUS" != "error" ]]; then
            _aur_clone_git "$AUR_ST_REPO_PATH" diff || true
        fi
    fi

    return "$status"
}

# Safely roll back unpushed local commits and dirty working tree state in the AUR clone.
# Usage: rollback_aur_repo <pkgname>
rollback_aur_repo() {
    if (( ${dry_run:-0} )); then
        GIT_NO_LAZY_FETCH=1 _aur_with_clone_lock --read-only _aur_rollback_repo "$1"
    else
        _aur_with_clone_lock _aur_rollback_repo "$1"
    fi
}

_aur_rollback_repo() (
    local pkgname="$1"
    local aur_repo_path="$AUR_REPO_DIR/$pkgname"
    if ! aur_is_clone_root "$aur_repo_path"; then
        err "[aur-integration] AUR repository does not exist: $aur_repo_path"
        return 1
    fi
    aur_clone_unlocked "$aur_repo_path" || return 1

    local upstream="" upstream_short=""
    if ! upstream=$(_aur_clone_git "$aur_repo_path" rev-parse --symbolic-full-name '@{u}' 2>/dev/null) \
        || [[ -z "$upstream" ]] \
        || ! _aur_clone_git "$aur_repo_path" rev-parse --verify --quiet "${upstream}^{commit}" >/dev/null 2>&1; then
        err "[aur-integration] No valid upstream tracking branch (@{u}) in $aur_repo_path; refusing history rollback to protect pushed commits. If master was already pushed, set the upstream with: git -C $(printf '%q' "$aur_repo_path") branch --set-upstream-to=origin/master"
        return 1
    fi
    upstream_short=$(_aur_clone_git "$aur_repo_path" rev-parse --abbrev-ref '@{u}' 2>/dev/null) || upstream_short="$upstream"

    # Pushes go to origin's master: reset only to its current tip, which the tracking branch must match.
    local tip="" upstream_commit="" remotes="" refs="" range=""
    if ! remotes=$(_aur_clone_git "$aur_repo_path" remote 2>/dev/null); then
        err "[aur-integration] Cannot list the remotes of $aur_repo_path; refusing history rollback to protect pushed commits"
        return 1
    fi
    if [[ -z "$remotes" ]]; then
        # Nothing can have been pushed from a clone without remotes: its tracking branch is the reference.
        tip=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet "${upstream}^{commit}" 2>/dev/null) || tip=""
        upstream_commit="$tip"
    else
        local -a git_cmd=(_aur_clone_git "$aur_repo_path")
        aur_apply_ssh_key git_cmd
        if (( ${dry_run:-0} )); then
            # A preview writes no refs; the real rollback refreshes the destination ref first.
            if refs=$("${git_cmd[@]}" ls-remote --refs -- origin refs/heads/master 2>>"${AURGEN_ERROR_LOG:-/dev/null}"); then
                tip=$(awk -F '\t' '$2 == "refs/heads/master" { print $1 }' <<< "$refs")
            fi
            if [[ "$upstream" == "$AUR_PUBLISH_REF" ]]; then
                if [[ -n "$tip" ]] && ! _aur_clone_git "$aur_repo_path" cat-file -e "${tip}^{commit}" 2>/dev/null; then
                    # The preview cannot fetch the new tip: count against the cached ref as before.
                    warn "[aur-integration] origin has commits not yet fetched into $aur_repo_path; previewing against the cached $upstream_short"
                    tip=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet "${upstream}^{commit}" 2>/dev/null) || tip=""
                fi
                upstream_commit="$tip"
            fi
        elif "${git_cmd[@]}" fetch -q origin "+refs/heads/master:$AUR_PUBLISH_REF" 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
            tip=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet "${AUR_PUBLISH_REF}^{commit}" 2>/dev/null) || tip=""
        fi
        if [[ -n "$tip" && -z "$upstream_commit" ]]; then
            upstream_commit=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet "${upstream}^{commit}" 2>/dev/null) || upstream_commit=""
        fi
    fi

    local ahead_count="" git_status=""
    if [[ -z "$tip" ]]; then
        # Without the destination, only a cleanup that keeps every commit is safe.
        if [[ "$(_aur_clone_git "$aur_repo_path" rev-list --count "${upstream}..HEAD" -- 2>/dev/null)" != 0 ]]; then
            err "[aur-integration] Cannot read master from origin in $aur_repo_path; refusing history rollback to protect pushed commits"
            return 1
        fi
        warn "[aur-integration] Cannot read master from origin in $aur_repo_path; only uncommitted changes can be rolled back"
        range="HEAD..HEAD"
    elif [[ "$upstream_commit" != "$tip" ]]; then
        err "[aur-integration] Upstream tracking branch $upstream_short in $aur_repo_path does not match origin's master; refusing history rollback to protect pushed commits"
        return 1
    else
        range="${tip}..HEAD"
    fi
    if ! ahead_count=$(_aur_clone_git "$aur_repo_path" rev-list --count "$range" -- 2>/dev/null) || [[ ! "$ahead_count" =~ ^[0-9]+$ ]]; then
        err "[aur-integration] Failed to determine unpushed commit count against $upstream_short in $aur_repo_path"
        return 1
    fi
    if ! git_status=$(GIT_OPTIONAL_LOCKS=0 _aur_clone_git "$aur_repo_path" status --porcelain 2>/dev/null); then
        err "[aur-integration] Failed to inspect working tree status in $aur_repo_path"
        return 1
    fi

    if (( ahead_count == 0 )) && [[ -z "$git_status" ]]; then
        log "[aur-integration] AUR repository $aur_repo_path is clean and up to date with $upstream_short; nothing to roll back"
        return 0
    fi

    : "${dry_run:=0}"
    if (( dry_run )); then
        if (( ahead_count > 0 )); then
            log "[aur-integration] (dry run) Would reset $ahead_count unpushed commit(s) to $upstream_short in $aur_repo_path"
        fi
        if [[ -n "$git_status" ]]; then
            log "[aur-integration] (dry run) Would discard uncommitted changes and untracked files in $aur_repo_path:"
            printf '%s\n' "$git_status" | sed 's/^/  /'
        fi
        return 0
    fi

    if (( ahead_count > 0 )); then
        log "[aur-integration] Resetting $ahead_count unpushed commit(s) to $upstream_short in $aur_repo_path"
        if ! _aur_clone_git "$aur_repo_path" reset --hard "$tip" >>"$AURGEN_ERROR_LOG" 2>&1; then
            err "[aur-integration] Failed to reset $aur_repo_path to $upstream_short"
            return 1
        fi
    elif [[ -n "$git_status" ]]; then
        log "[aur-integration] Discarding uncommitted working tree changes in $aur_repo_path"
        if ! _aur_clone_git "$aur_repo_path" reset --hard HEAD >>"$AURGEN_ERROR_LOG" 2>&1; then
            err "[aur-integration] Failed to reset working tree in $aur_repo_path"
            return 1
        fi
    fi

    if [[ -n "$git_status" ]]; then
        if ! _aur_clone_git "$aur_repo_path" clean -fd >>"$AURGEN_ERROR_LOG" 2>&1; then
            err "[aur-integration] Failed to remove untracked files in $aur_repo_path"
            return 1
        fi
    fi

    log "[aur-integration] Rolled back local AUR clone state: $aur_repo_path"
    return 0
)
