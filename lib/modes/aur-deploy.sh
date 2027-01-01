#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen aur-deploy, aur-push and aur-pull mode-specific logic

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

init_error_trap

# Under --json, run a mode with stdout on stderr: git output, the dry-run preview and the
# AUR web line stay off the result. The mode prints its document to _aur_json_fd on success.
# Usage: _aur_with_json_stdout <function>
_aur_with_json_stdout() {
    local _aur_json_fd status=0
    exec {_aur_json_fd}>&1 1>&2 || return 1
    "$1" || status=$?
    exec 1>&"$_aur_json_fd" {_aur_json_fd}>&-
    return "$status"
}

# HEAD of an AUR clone, or nothing when it has no clone or no commit.
# Usage: _aur_json_clone_head <pkgname>
_aur_json_clone_head() {
    local repo="$AUR_REPO_DIR/$1"
    # Without its own .git, git -C would report a repository above the clone directory.
    [[ ! -L "$repo" && -e "$repo/.git" ]] || return 0
    _aur_clone_git "$repo" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null || true
}

_aur_json_bool() {
    if [[ "$1" == true || "$1" == 1 ]]; then printf 'true'; else printf 'false'; fi
}

mode_aur_deploy() {
    # Source AUR integration library
    # shellcheck disable=SC1091
    . "$LIB_INSTALL_DIR/aur-integration.sh"

    if (( ${AURGEN_JSON:-0} && ! ${AURGEN_ROLLBACK:-0} )); then
        _aur_with_json_stdout _aur_deploy_locked
        return $?
    fi
    _aur_deploy_locked
}

_aur_deploy_locked() {
    if [[ -n "${_AURGEN_LOCK_FD:-}" ]] || (( ${dry_run:-0} && ! ${AURGEN_ROLLBACK:-0} )); then
        _aur_deploy_package
        return $?
    fi

    # Direct callers also need the output lock before selecting and locking the clone.
    local output_file="${PKGBUILD:-${SRCINFO:-.SRCINFO}}"
    local out="${OUT_DIR:-${AUR_DIR:-$(dirname -- "$output_file")}}" lock_fd status=0
    local lock_path="$out/.aurgen.lock"
    if (( ${dry_run:-0} && ${AURGEN_ROLLBACK:-0} )); then
        # Honor an existing output lock without creating one for a rollback preview.
        if [[ ! -e "$lock_path" ]]; then
            _aur_deploy_package || return $?
            return 0
        fi
        exec {lock_fd}<"$lock_path" || return 1
    else
        mkdir -p -- "$out" || return 1
        exec {lock_fd}>>"$lock_path" || return 1
    fi
    if aurgen_lock_output "$lock_fd" "$lock_path"; then
        _aur_deploy_package || status=$?
        flock -u "$lock_fd"
    else
        err "[aur-deploy] Another process is already updating PKGBUILD. Aborting."
        status=1
    fi
    exec {lock_fd}>&-
    return "$status"
}

# The clone aur-push, aur-pull and aur-deploy --rollback act on. --package (AURGEN_AUR_PACKAGE) names
# either sibling of the configured package, so none needs a regeneration to switch clones.
# Without it the clone comes from aur/.SRCINFO, as for a deploy.
# Usage: _aur_selected_package_name <mode>
_aur_selected_package_name() {
    local requested="${AURGEN_AUR_PACKAGE:-}" base="${PKGNAME:-}"
    if [[ -z "$requested" ]]; then
        aur_package_name
        return
    fi
    base="${base%-git}"
    if [[ -z "$base" ]]; then
        err "[$1] --package needs the configured package name to check $requested against"
        return 1
    fi
    if [[ "$requested" != "$base" && "$requested" != "$base-git" ]]; then
        err "[$1] --package must name $base or $base-git, not $requested"
        return 1
    fi
    _aur_validate_package_name "$requested" || return 1
    printf '%s\n' "$requested"
}

_aur_write_deploy_srcinfo() (
    local target="$1"
    if (( dry_run )); then
        exec 2>>"$AURGEN_ERROR_LOG" || return 1
    elif [[ ${SRCINFO@a} != *r* ]]; then
        # Direct callers can redirect their generator to a working copy.
        cp -- "$SRCINFO" "$target" || return 1
        SRCINFO="$target" generate_srcinfo
        return $?
    fi

    # The CLI fixes SRCINFO to the published path. Capture makepkg's output separately.
    cd -- "$(dirname -- "$PKGBUILD")" || return 1
    if (( ! dry_run )); then
        copy_install_for_makepkg || return 1
    fi
    _in_makepkg_env makepkg --printsrcinfo >| "$target"
)

# Replace the saved .SRCINFO with the metadata the deploy accepted. Reads and sets the
# deploy_srcinfo, cmp_status and srcinfo_saved locals of _aur_deploy_package.
_aur_deploy_save_srcinfo() {
    (( ! srcinfo_saved )) || return 0
    if ! mv -fT -- "$deploy_srcinfo" "$SRCINFO"; then
        rm -f -- "$deploy_srcinfo"
        err "[aur-deploy] Could not replace $SRCINFO with the deployed metadata"
        return 1
    fi
    srcinfo_saved=1
    if (( cmp_status == 1 )); then
        log "[aur-deploy] Regenerated .SRCINFO from $PKGBUILD"
    fi
}

_aur_deploy_package() {
    if (( ${AURGEN_ROLLBACK:-0} )); then
        log "${SILVER}[aur-deploy] Rolling back unpushed local AUR clone state.${RESET}"
        load_aur_integration_config || return 1
        local rollback_name
        rollback_name=$(_aur_selected_package_name aur-deploy) || return 1
        rollback_aur_repo "$rollback_name"
        return $?
    fi

    log "${SILVER}[aur-deploy] Deploy package to AUR repository.${RESET}"

    # Load AUR integration configuration
    load_aur_integration_config || return 1
    
    # Ensure PKGBUILD and .SRCINFO exist
    if [[ ! -f "$PKGBUILD" ]]; then
        err "[aur-deploy] PKGBUILD not found. Run '$(aurgen_next_cmd) aur' first to generate it."
        return 1
    fi
    
    if [[ ! -f "$SRCINFO" ]]; then
        err "[aur-deploy] .SRCINFO not found. Run '$(aurgen_next_cmd) aur' first to generate it."
        return 1
    fi

    local deploy_srcinfo deploy_name deploy_status=0 cmp_status=0
    local srcinfo_template="${SRCINFO}.XXXXXX" dry_run_label=""
    # shellcheck disable=SC2154 # dry_run is set by the caller; default to 0 if unset
    : "${dry_run:=0}"
    aur_package_name "$SRCINFO" if-present >/dev/null || return 1
    if (( dry_run )); then
        srcinfo_template="${TMPDIR:-/tmp}/aurgen-srcinfo.XXXXXX"
        dry_run_label=" (dry run)"
    fi
    [[ "$srcinfo_template" == /* ]] || srcinfo_template="$PWD/$srcinfo_template"
    deploy_srcinfo=$(mktemp -- "$srcinfo_template") || return 1
    if ! _aur_write_deploy_srcinfo "$deploy_srcinfo" || ! deploy_name=$(aur_package_name "$deploy_srcinfo"); then
        rm -f -- "$deploy_srcinfo"
        err "[aur-deploy]${dry_run_label} Could not regenerate .SRCINFO from $PKGBUILD"
        return 1
    fi
    cmp -s -- "$deploy_srcinfo" "$SRCINFO" || cmp_status=$?
    if (( cmp_status > 1 )); then
        rm -f -- "$deploy_srcinfo"
        err "[aur-deploy] Could not compare regenerated .SRCINFO from $PKGBUILD"
        return 1
    fi
    if (( ! dry_run )); then
        # A new clone file takes the mode of its source, so the temporary copy needs the saved mode.
        if ! chmod --reference="$SRCINFO" -- "$deploy_srcinfo"; then
            rm -f -- "$deploy_srcinfo"
            return 1
        fi
    elif (( cmp_status == 1 )); then
        log "[aur-deploy] (dry run) .SRCINFO would be regenerated from $PKGBUILD"
    fi

    log "[aur-deploy] Deploying package $deploy_name to AUR"

    AUR_COMMIT_CREATED="false"
    local srcinfo_saved=0 push_impl="" signal_traps=""
    if (( ! dry_run )); then
        # A cancelled deploy must not leave its temporary .SRCINFO beside the saved one.
        # The path is fixed now: once saved, the name is gone and rm -f does nothing.
        signal_traps=$(trap -p HUP INT TERM)
        local quoted_srcinfo
        quoted_srcinfo=$(printf '%q' "$deploy_srcinfo")
        # shellcheck disable=SC2064 # Expand the path now; the local is gone when a signal arrives later.
        trap "rm -f -- $quoted_srcinfo; exit 129" HUP
        # shellcheck disable=SC2064
        trap "rm -f -- $quoted_srcinfo; exit 130" INT
        # shellcheck disable=SC2064
        trap "rm -f -- $quoted_srcinfo; exit 143" TERM
        # deploy_to_aur pushes through push_to_aur only after the clone accepted the metadata.
        # Save it there, before SSH starts, so a stalled or cancelled push still leaves
        # aur/.SRCINFO in step with the committed clone.
        if push_impl=$(declare -f push_to_aur); then
            eval "_aur_deploy_push_impl${push_impl#push_to_aur}"
            # shellcheck disable=SC2329 # Invoked by deploy_to_aur.
            push_to_aur() {
                _aur_deploy_save_srcinfo || return 1
                _aur_deploy_push_impl "$@"
            }
        fi
    fi
    deploy_to_aur "$deploy_name" "$deploy_srcinfo" || deploy_status=$?
    if [[ -n "$push_impl" ]]; then
        eval "$push_impl"
        unset -f _aur_deploy_push_impl
    fi
    # The saved .SRCINFO is replaced only once the deploy accepted the metadata: a refused
    # deploy keeps it, and a commit whose push failed still syncs it with the clone.
    if (( ! dry_run && ! srcinfo_saved )) && { (( deploy_status == 0 )) || [[ "$AUR_COMMIT_CREATED" == "true" ]]; }; then
        _aur_deploy_save_srcinfo || deploy_status=1
    fi
    rm -f -- "$deploy_srcinfo"
    if (( ! dry_run )); then
        trap - HUP INT TERM
        eval "$signal_traps"
    fi
    if (( deploy_status != 0 )); then
        err "[aur-deploy] Failed to deploy $deploy_name to AUR"
        return 1
    fi
    if (( dry_run )); then
        log "[aur-deploy] Dry run: nothing was copied, committed or pushed"
        # The library is only asked when keywords are set, so a stubbed library still works.
        if [[ "$AUR_AUTO_PUSH" == "true" && -n "${AUR_KEYWORDS:-}" ]]; then
            aur_set_keywords "$deploy_name"
        fi
    elif [[ "$AUR_AUTO_PUSH" == "true" ]]; then
        if [[ "$AUR_PUSH_SUCCEEDED" == "true" ]]; then
            log "[aur-deploy] Successfully deployed $deploy_name to AUR"
            log "[aur-deploy] Package has been pushed to AUR and should be available shortly"
            aur_web_version "$deploy_name" just-pushed
            if [[ -n "${AUR_KEYWORDS:-}" ]]; then
                aur_set_keywords "$deploy_name"
            fi
        fi
    elif [[ "$AUR_COMMIT_CREATED" == "true" ]]; then
        log "[aur-deploy] Successfully deployed $deploy_name to AUR"
        log "[aur-deploy] Package has been committed to local AUR repository"
        # A stubbed deploy library may lack the sibling helper; the hint then names no package.
        local select=""
        if declare -F _aur_sibling_package_option >/dev/null; then
            select=$(_aur_sibling_package_option "$deploy_name")
        fi
        log "[aur-deploy] Run '$(aurgen_next_cmd) aur-push$select' to push to AUR"
    fi
    if [[ -n "${_aur_json_fd:-}" ]]; then
        local commit
        commit=$(_aur_json_clone_head "$deploy_name")
        printf '{"package":"%s","version":%s,"committed":%s,"commit":%s,"pushed":%s,"dry_run":%s}\n' \
            "$(_aurgen_json_escape "$deploy_name")" "$(_aurgen_json_nullable_string "$AUR_DEPLOY_VERSION")" \
            "$(_aur_json_bool "$AUR_COMMIT_CREATED")" "$(_aurgen_json_nullable_string "$commit")" \
            "$(_aur_json_bool "$AUR_PUSH_SUCCEEDED")" "$(_aur_json_bool "$dry_run")" >&"$_aur_json_fd" || return 1
    fi
    return 0
}

mode_aur_push() {
    if (( ${AURGEN_JSON:-0} )); then
        _aur_with_json_stdout _aur_push_mode
        return $?
    fi
    _aur_push_mode
}

_aur_push_mode() {
    log "${SILVER}[aur-push] Push the deployed AUR clone.${RESET}"

    # shellcheck disable=SC1091
    . "$LIB_INSTALL_DIR/aur-integration.sh"

    load_aur_integration_config || return 1

    local push_name
    push_name=$(_aur_selected_package_name aur-push) || return 1

    local skip_reason=""
    push_to_aur "$push_name" skip_reason || return $?
    if [[ -n "$skip_reason" ]]; then
        log "$skip_reason"
        # Nothing to push still applies a keywords-only config change to a published package.
        if [[ -n "${AUR_KEYWORDS:-}" ]] && { (( ${dry_run:-0} )) || aur_keywords_differ "$push_name"; }; then
            aur_set_keywords "$push_name"
        fi
    else
        aur_web_version "$push_name" just-pushed
        if [[ -n "${AUR_KEYWORDS:-}" ]]; then
            aur_set_keywords "$push_name"
        fi
    fi
    if [[ -n "${_aur_json_fd:-}" ]]; then
        # A dry run always sets skip_reason; without one this run pushed HEAD.
        local commit pushed=false
        [[ -n "$skip_reason" ]] || pushed=true
        commit=$(_aur_json_clone_head "$push_name")
        printf '{"package":"%s","commit":%s,"pushed":%s,"dry_run":%s}\n' \
            "$(_aurgen_json_escape "$push_name")" "$(_aurgen_json_nullable_string "$commit")" \
            "$pushed" "$(_aur_json_bool "${dry_run:-0}")" >&"$_aur_json_fd" || return 1
    fi
    return 0
}

mode_aur_pull() {
    if (( ${AURGEN_JSON:-0} )); then
        _aur_with_json_stdout _aur_pull_mode
        return $?
    fi
    _aur_pull_mode
}

_aur_pull_mode() {
    log "${SILVER}[aur-pull] Fast-forward the AUR clone to origin's master.${RESET}"

    # shellcheck disable=SC1091
    . "$LIB_INSTALL_DIR/aur-integration.sh"

    load_aur_integration_config || return 1

    local pull_name
    pull_name=$(_aur_selected_package_name aur-pull) || return 1
    pull_from_aur "$pull_name" || return 1
    if [[ -n "${_aur_json_fd:-}" ]]; then
        # pulled_commits is null when a preview cannot count commits origin has but the clone lacks.
        # commit is the clone's HEAD, as in the aur-deploy and aur-push documents.
        # before, after and commits are kept as aliases for scripts written against the first release.
        local commits=null before after
        [[ -z "$AUR_PULL_COMMITS" ]] || commits="$AUR_PULL_COMMITS"
        before=$(_aurgen_json_nullable_string "$AUR_PULL_BEFORE")
        after=$(_aurgen_json_nullable_string "$AUR_PULL_AFTER")
        printf '{"package":"%s","previous_commit":%s,"commit":%s,"updated":%s,"pulled_commits":%s,"dry_run":%s,"before":%s,"after":%s,"commits":%s}\n' \
            "$(_aurgen_json_escape "$pull_name")" "$before" "$after" "$(_aur_json_bool "$AUR_PULL_UPDATED")" \
            "$commits" "$(_aur_json_bool "${dry_run:-0}")" "$before" "$after" "$commits" >&"$_aur_json_fd" || return 1
    fi
    return 0
}
