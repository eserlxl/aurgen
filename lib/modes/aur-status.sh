#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen aur-status mode-specific logic

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

init_error_trap

mode_aur_status() {
    log "${SILVER}[aur-status] Check AUR repository status.${RESET}"
    
    # Source AUR integration library
    # shellcheck disable=SC1091
    . "$LIB_INSTALL_DIR/aur-integration.sh"
    
    # Load AUR integration configuration
    if (( ${AURGEN_JSON:-0} )); then
        load_aur_integration_config >&2 || return 1
    else
        load_aur_integration_config || return 1
    fi

    local aur_name
    aur_name=$(aur_package_name) || return 1

    log "[aur-status] Checking AUR repository status for package: $aur_name"
    
    local rc=0
    if (( ${AURGEN_JSON:-0} )); then
        _aur_inspect_status "$aur_name" || rc=$?
        if [[ "$rc" -eq 2 ]]; then
            # Refused clone location: the error is already on stderr.
            return 1
        fi
        if [[ "$rc" -eq 1 ]]; then
            rc=0
        fi
        _aur_print_status_json "$aur_name" 1
        return "$rc"
    fi

    # Get AUR repository status. A missing clone is not an error; a pending
    # deploy or push is returned after the configuration block.
    get_aur_status "$aur_name" || rc=$?
    if [[ "$rc" -eq 2 ]]; then
        # Refused clone location (symlink or non-clone entry): the error is already on stderr.
        return 1
    fi
    if [[ "$rc" -eq 1 ]]; then
        # Repository doesn't exist, which is not an error for status check
        echo ""
        rc=0
    fi
    
    # Show configuration
    echo ""
    echo "=== AUR Integration Configuration ==="
    echo "AUR Repository Directory: $AUR_REPO_DIR"
    echo "Auto Push: $AUR_AUTO_PUSH"
    echo "Validate Before Push: $AUR_VALIDATE_BEFORE_PUSH"
    echo "Prune Extra Files: ${AUR_PRUNE_EXTRA_FILES:-false}"
    
    if [[ -n "$AUR_GIT_USER_NAME" ]]; then
        echo "Git User Name: $AUR_GIT_USER_NAME"
    fi
    
    if [[ -n "$AUR_GIT_USER_EMAIL" ]]; then
        echo "Git User Email: $AUR_GIT_USER_EMAIL"
    fi
    
    if [[ -n "$AUR_SSH_KEY" ]]; then
        echo "SSH Key: $AUR_SSH_KEY"
    fi

    if [[ -n "${AUR_KEYWORDS:-}" ]]; then
        echo "Keywords: $AUR_KEYWORDS"
    fi

    return "$rc"
} 