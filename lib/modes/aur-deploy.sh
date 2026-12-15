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

# The clone aur-push and aur-deploy --rollback act on. --package (AURGEN_AUR_PACKAGE) names
# either sibling of the configured package, so neither needs a regeneration to switch clones.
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
    makepkg --printsrcinfo >| "$target"
)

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
        err "[aur-deploy] PKGBUILD not found. Run 'aurgen aur' first to generate it."
        return 1
    fi
    
    if [[ ! -f "$SRCINFO" ]]; then
        err "[aur-deploy] .SRCINFO not found. Run 'aurgen aur' first to generate it."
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
        if ! chmod --reference="$SRCINFO" -- "$deploy_srcinfo" || ! mv -fT -- "$deploy_srcinfo" "$SRCINFO"; then
            rm -f -- "$deploy_srcinfo"
            return 1
        fi
        deploy_srcinfo="$SRCINFO"
        if (( cmp_status == 1 )); then
            log "[aur-deploy] Regenerated .SRCINFO from $PKGBUILD"
        fi
    elif (( cmp_status == 1 )); then
        log "[aur-deploy] (dry run) .SRCINFO would be regenerated from $PKGBUILD"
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
    push_name=$(_aur_selected_package_name aur-push) || return 1

    local skip_reason=""
    push_to_aur "$push_name" skip_reason || return $?
    if [[ -n "$skip_reason" ]]; then
        log "$skip_reason"
    else
        aur_web_version "$push_name" just-pushed
    fi
    return 0
}
