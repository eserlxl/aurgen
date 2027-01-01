#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen valid modes library

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

declare -gar VALID_MODES=(local aur git aur-init aur-deploy aur-push aur-pull aur-status doctor clean recover test lint golden config)

# Usage string for aurgen
AURGEN_USAGE="Usage: aurgen <mode> [options]\n\nModes:\n  local     Build and test locally\n  aur       GitHub release tarball and signature, PKGBUILD\n  git       VCS (-git) PKGBUILD\n  aur-init  Initialize AUR repository\n  aur-deploy Deploy package to AUR\n  aur-push  Push a deployed clone to AUR\n  aur-pull  Fast-forward a behind AUR clone from the AUR\n  aur-status Check AUR repository status\n  doctor    Check tools, repository, config, and AUR readiness\n  clean     Clean build artifacts\n  recover   Restore the backups an interrupted run left in aur/\n  test      Run tests\n  lint      shellcheck and bash -n on the project's bash files\n  golden    Generate golden PKGBUILD\n  config    Manage install configuration files\n\nOptions:\n  -n, --no-color      Disable colored output\n  -a, --ascii-armor   Use ASCII-armored GPG signatures (.asc)\n  -c, --config FILE   Use an alternate YAML configuration file\n  -d, --dry-run       Preview without building or publishing (writes scratch files under aur/dry-run/)\n  --build-only        Build and check without installing or deploying (local, aur, git)\n  --nocheck           Skip check() in makepkg/makechrootpkg builds (local, aur/git with --build-only, or --verify-build)\n  --verify-build      Build and namcap-check the staged files in a scratch directory before the AUR commit (aur-deploy, aur/git --deploy)\n  --no-wait           Skip post-upload wait for asset availability\n  --overwrite-assets  Overwrite existing GitHub release assets without prompting (aur; AURGEN_OVERWRITE_ASSETS=1)\n  --push-tag          Push the local v<pkgver> or <pkgver> tag to GitHub without --force before publishing (aur)\n  --deploy            After aur or git, deploy to the AUR (aur-deploy)\n  --rollback          Inspect and revert unpushed local AUR clone state (aur-deploy)\n  --strict            Fail when checks are skipped: missing golden files or namcap (test), missing shellcheck (lint),\n                      uncommitted changes, a missing tag or an unready AUR clone (aur)\n  --pull              Fast-forward a behind AUR clone from the AUR before generating (aur, git; dry run previews)\n  --diff              Show unified diffs against the local AUR clone (aur-status)\n  --online            Also check GitHub and AUR SSH authentication (doctor; AURGEN_DOCTOR_ONLINE=1)\n  --notes-file FILE   Release notes for a GitHub release aur creates (aur; AURGEN_RELEASE_NOTES_FILE)\n  --message TEXT      Commit message for this AUR deploy instead of commit_message (aur-deploy, aur/git --deploy; AURGEN_COMMIT_MESSAGE)\n  --package NAME      AUR clone to push, pull or roll back: <name> or <name>-git (aur-push, aur-pull, aur-deploy --rollback)\n  --json              Emit structured JSON output on stdout (aur, aur-status, doctor, config detect, config show effective, lint, test, git, aur-deploy, aur-push, aur-pull)\n  --non-interactive   Fail fast instead of launching editors or prompts (AURGEN_NON_INTERACTIVE=1)\n  --maxdepth N        Set maximum search depth for lint and clean modes\n  -h, --help          Show detailed help and exit\n  -v, --version       Show version and exit\n  --usage             Show minimal usage and exit\n\nFor complete documentation, see doc/USAGE.md and doc/AUR-INTEGRATION.md\n(installed under /usr/share/doc/aurgen/)."

# Print usage helper
usage() {
    echo -e "$AURGEN_USAGE"
}

# Check if a mode is valid
is_valid_mode() {
    local mode="$1"
    # The CLI opens its logs before mode_doctor runs. Skip the default run directory.
    if [[ "$mode" == doctor && "${MODE:-}" == doctor ]]; then
        : "${AURGEN_LOG:=/dev/null}" "${AURGEN_ERROR_LOG:=/dev/null}"
    fi
    for m in "${VALID_MODES[@]}"; do
        [[ "$m" == "$mode" ]] && return 0
    done
    return 1
}
