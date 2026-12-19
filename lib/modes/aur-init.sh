#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen aur-init mode-specific logic

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

init_error_trap

mode_aur_init() {
    log "${SILVER}[aur-init] Initialize AUR repository for package deployment.${RESET}"
    
    # Source AUR integration library
    # shellcheck disable=SC1091
    . "$LIB_INSTALL_DIR/aur-integration.sh"
    
    # Load AUR integration configuration
    load_aur_integration_config || return 1

    local aur_name
    aur_name=$(aur_package_name) || return 1

    log "[aur-init] Initializing AUR repository for package: $aur_name"

    # shellcheck disable=SC2154 # dry_run is set by the caller; default to 0 if unset
    : "${dry_run:=0}"
    if (( dry_run )); then
        _aur_validate_clone_target "$aur_name" --init || return 1
        _aur_init_package "$aur_name"
    else
        _aur_with_clone_lock --init _aur_init_package "$aur_name"
    fi
}

_aur_init_package() {
    local aur_name="$1"
    local aur_repo_path="$AUR_REPO_DIR/$aur_name"
    local git_entry="$aur_repo_path/.git"
    local -a init_args=("$aur_name")

    if [[ -L "$aur_repo_path" || -e "$aur_repo_path" ]]; then
        local entry_id collision=0 prompt_msg reinit_choice
        entry_id=$(_aur_entry_identity "$aur_repo_path") || return 1
        # Skip the Git probe for symlinks and obvious collisions, including an empty .git.
        if [[ ! -L "$aur_repo_path" && ( -f "$git_entry" || -e "$git_entry/HEAD" || -L "$git_entry/HEAD" ) ]] \
            && check_aur_repo_exists "$aur_name"; then
            warn "[aur-init] AUR repository already exists for $aur_name"
            prompt_msg="Do you want to reinitialize it? This will replace the existing repository. [y/N] "
        else
            collision=1
            warn "[aur-init] Existing non-git path collides with AUR repository location: $aur_repo_path"
            prompt_msg="Do you want to replace it? This will remove the existing path. [y/N] "
        fi

        # A preview takes the same decision as the real run; without a TTY it is the default "no".
        prompt "$prompt_msg" reinit_choice n
        if [[ ! "$reinit_choice" =~ ^[Yy]$ ]]; then
            if (( collision )); then
                err "[aur-init] Not initialized: $aur_repo_path is not an AUR git repository; move it away or rerun and replace it"
                return 1
            fi
            log "[aur-init] Skipping initialization - repository already exists"
            _aur_init_print_next
            return 0
        fi
        if (( dry_run )); then
            log "[aur-init] Dry run: would remove $aur_repo_path after confirmation"
        else
            init_args+=(replace "$entry_id")
        fi
    fi

    if (( dry_run )); then
        log "[aur-init] Dry run: would clone https://aur.archlinux.org/${aur_name}.git into $aur_repo_path and set the push URL to ssh://aur@aur.archlinux.org/${aur_name}.git"
        _aur_init_print_next
        return 0
    fi

    # Initialize AUR repository
    if init_aur_repo "${init_args[@]}"; then
        log "[aur-init] Successfully initialized AUR repository for $aur_name"
        log "[aur-init] Repository location: $AUR_REPO_DIR/$aur_name"
        aur_probe_ssh
        _aur_init_print_next
    else
        err "[aur-init] Failed to initialize AUR repository for $aur_name"
        return 1
    fi
}

# Name the next step once aur-init ends without error, in the format of the
# Next: line other modes print: the real run after a dry run, aur-deploy when
# the files it deploys exist, else aur to generate them first.
_aur_init_print_next() {
    local next_mode=aur
    if (( ${dry_run:-0} )); then
        next_mode=aur-init
    elif [[ -f "${PKGBUILD:-}" && -f "${SRCINFO:-}" ]]; then
        next_mode=aur-deploy
    fi
    printf 'Next: %s %s\n' "$(aurgen_next_cmd)" "$next_mode"
}
