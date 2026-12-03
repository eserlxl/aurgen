#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen aur-deploy and aur-push mode-specific logic

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

init_error_trap

mode_aur_deploy() {
    # Source AUR integration library
    # shellcheck disable=SC1091
    . "$LIB_INSTALL_DIR/aur-integration.sh"

    if [[ -n "${_AURGEN_LOCK_FD:-}" ]] || (( ${dry_run:-0} && ! ${AURGEN_ROLLBACK:-0} )); then
        _aur_deploy_package
        return $?
    fi

    # Direct callers also need the output lock before selecting and locking the clone.
    local output_file="${PKGBUILD:-${SRCINFO:-.SRCINFO}}"
    local out="${OUT_DIR:-${AUR_DIR:-$(dirname -- "$output_file")}}" lock_fd status=0
    mkdir -p -- "$out" || return 1
    exec {lock_fd}>>"$out/.aurgen.lock" || return 1
    if aurgen_lock_output "$lock_fd" "$out/.aurgen.lock"; then
        _aur_deploy_package || status=$?
        flock -u "$lock_fd"
    else
        err "[aur-deploy] Another process is already updating PKGBUILD. Aborting."
        status=1
    fi
    exec {lock_fd}>&-
    return "$status"
}

_aur_deploy_package() {
    if (( ${AURGEN_ROLLBACK:-0} )); then
        log "${SILVER}[aur-deploy] Rolling back unpushed local AUR clone state.${RESET}"
        load_aur_integration_config || return 1
        local rollback_name
        rollback_name=$(aur_package_name) || return 1
        rollback_aur_repo "$rollback_name"
        return $?
    fi

    log "${SILVER}[aur-deploy] Deploy package to AUR repository.${RESET}"

    # Load AUR integration configuration
    load_aur_integration_config || return 1
    
    # Ensure PKGBUILD and .SRCINFO exist
    if [[ ! -f "$PKGBUILD" ]]; then
        err "[aur-deploy] PKGBUILD not found. Run 'aurgen aur' first to generate it."
        return 1
    fi
    
    if [[ ! -f "$SRCINFO" ]]; then
        err "[aur-deploy] .SRCINFO not found. Run 'aurgen aur' first to generate it."
        return 1
    fi

    local deploy_srcinfo="$SRCINFO" deploy_name deploy_status=0
    # shellcheck disable=SC2154 # dry_run is set by the caller; default to 0 if unset
    : "${dry_run:=0}"
    if (( ! dry_run )); then
        # Validate the current name before replacing the on-disk metadata.
        aur_package_name "$SRCINFO" >/dev/null || return 1
        local srcinfo_prev cmp_status
        srcinfo_prev=$(mktemp "${TMPDIR:-/tmp}/aurgen-srcinfo.XXXXXX") || return 1
        if ! cp -f "$SRCINFO" "$srcinfo_prev"; then
            rm -f "$srcinfo_prev"
            return 1
        fi
        # generate_srcinfo changes to the PKGBUILD directory.
        if ! ( generate_srcinfo ) || ! deploy_name=$(aur_package_name "$deploy_srcinfo"); then
            # Restore the previous metadata if makepkg fails or produces an invalid name.
            err "[aur-deploy] Could not regenerate .SRCINFO from $PKGBUILD"
            if cp -f "$srcinfo_prev" "$SRCINFO"; then
                rm -f "$srcinfo_prev"
            else
                err "[aur-deploy] Could not restore .SRCINFO; the previous file is at $srcinfo_prev"
            fi
            return 1
        fi
        cmp_status=0
        cmp -s "$srcinfo_prev" "$SRCINFO" || cmp_status=$?
        rm -f "$srcinfo_prev"
        if (( cmp_status == 1 )); then
            log "[aur-deploy] Regenerated .SRCINFO from $PKGBUILD"
        elif (( cmp_status != 0 )); then
            err "[aur-deploy] Could not compare regenerated .SRCINFO from $PKGBUILD"
            return 1
        fi
    else
        deploy_srcinfo=$(mktemp "${TMPDIR:-/tmp}/aurgen-srcinfo.XXXXXX") || return 1
        if ! (cd "$(dirname "$PKGBUILD")" && makepkg --printsrcinfo) >| "$deploy_srcinfo" 2>>"$AURGEN_ERROR_LOG" \
            || ! deploy_name=$(aur_package_name "$deploy_srcinfo"); then
            rm -f -- "$deploy_srcinfo"
            err "[aur-deploy] (dry run) Could not regenerate .SRCINFO from $PKGBUILD"
            return 1
        fi
        if ! cmp -s "$deploy_srcinfo" "$SRCINFO"; then
            log "[aur-deploy] (dry run) .SRCINFO would be regenerated from $PKGBUILD"
        fi
    fi
    
    log "[aur-deploy] Deploying package $deploy_name to AUR"
    
    deploy_to_aur "$deploy_name" "$deploy_srcinfo" || deploy_status=$?
    if (( dry_run )); then
        rm -f -- "$deploy_srcinfo"
    fi
    if (( deploy_status == 0 )); then
        if (( dry_run )); then
            log "[aur-deploy] Dry run: nothing was copied, committed or pushed"
            return 0
        fi
        if [[ "$AUR_AUTO_PUSH" == "true" ]]; then
            if [[ "$AUR_PUSH_SUCCEEDED" == "true" ]]; then
                log "[aur-deploy] Successfully deployed $deploy_name to AUR"
                log "[aur-deploy] Package has been pushed to AUR and should be available shortly"
                aur_web_version "$deploy_name" just-pushed
            fi
        else
            log "[aur-deploy] Successfully deployed $deploy_name to AUR"
            log "[aur-deploy] Package has been committed to local AUR repository"
            log "[aur-deploy] Run 'aurgen aur-push' to push to AUR"
        fi
    else
        err "[aur-deploy] Failed to deploy $deploy_name to AUR"
        return 1
    fi
}

mode_aur_push() {
    log "${SILVER}[aur-push] Push the deployed AUR clone.${RESET}"

    # shellcheck disable=SC1091
    . "$LIB_INSTALL_DIR/aur-integration.sh"

    load_aur_integration_config || return 1

    local push_name
    push_name=$(aur_package_name) || return 1

    local skip_reason=""
    push_to_aur "$push_name" skip_reason || return $?
    if [[ -n "$skip_reason" ]]; then
        log "$skip_reason"
    else
        aur_web_version "$push_name" just-pushed
    fi
    return 0
}
