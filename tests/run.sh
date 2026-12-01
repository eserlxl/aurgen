#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.
#
# Run each tests/test-*.sh file and fail if none run or any fail.

set -uo pipefail

TESTS_DIR="$(dirname "$(realpath "$0")")"

# Children must not use the caller's user state or logs.
state_root="$(mktemp -d)" || exit 1
gnupg_home="$state_root/gnupg"
trap 'gpgconf --homedir "$gnupg_home" --kill gpg-agent >/dev/null 2>&1; rm -rf -- "$state_root"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
export AURGEN_TEST_STATE_ROOT="$state_root"
export HOME="$state_root/home"
export XDG_CONFIG_HOME="$state_root/config"
export XDG_DATA_HOME="$state_root/data"
export XDG_STATE_HOME="$state_root/state"
export XDG_CACHE_HOME="$state_root/cache"
# Child tests honor TMPDIR for scratch directories.
export TMPDIR="$state_root/tmp" TMP="$state_root/tmp" TEMP="$state_root/tmp"
export AURGEN_LOG="$state_root/aurgen.log"
export AURGEN_ERROR_LOG="$state_root/aurgen-error.log"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "$TMPDIR" "$gnupg_home" || exit 1
# Child Git commands must discover their fixture's repository and index.
git_local_vars=$(git rev-parse --local-env-vars) || exit 1
while IFS= read -r git_var; do
    unset -v "$git_var" || exit 1
done <<< "$git_local_vars"
export GIT_CONFIG_GLOBAL="$state_root/gitconfig" GIT_CONFIG_NOSYSTEM=1
: > "$GIT_CONFIG_GLOBAL" || exit 1
unset SSH_AUTH_SOCK SSH_AGENT_PID GPG_TTY GPG_AGENT_INFO
# aurgen settings from the caller's shell; RELEASE=1 would test the installed lib.
unset RELEASE AURGEN_LIB_DIR AURGEN_MODE AURGEN_PUSH_TAG AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_CHROOT_DIR \
    AURGEN_RELEASE_NOTES_FILE AURGEN_DOCTOR_ONLINE _AURGEN_OFFLINE_DRY_RUN \
    AURGEN_CONFIG_FILE AURGEN_MAKEPKG_FLAGS AURGEN_NOCHECK AURGEN_NON_INTERACTIVE AURGEN_OVERWRITE_ASSETS AURGEN_JSON AURGEN_STATUS_DIFF AURGEN_ROLLBACK AURGEN_CONFIG_ACTION \
    GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT ALLOW_DIRTY SOURCE_DATE_EPOCH nocheck build_only \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO \
    AURGEN_TEST_DESC AURGEN_TEST_GH_DESC \
    PKG_NAME PKG_DESCRIPTION PKG_GPG_KEY PKG_INSTALL PKG_CHECK PKG_SOURCE \
    PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS \
    PKG_DEPENDS PKG_OPTDEPENDS PKG_MAKEDEPENDS PKG_CONFLICTS PKG_PROVIDES \
    PKG_BACKUP PKG_ARCH PKG_LICENSE PKG_INSTALL_VARS PKG_POST_PACKAGE PKG_KEEP \
    PROJECT_ROOT \
    DEBUG_LEVEL COLOR NO_COLOR CI
# gen_pkgbuild0 lists secret keys; tests that need keys set their own GNUPGHOME.
chmod 700 "$gnupg_home"
export GNUPGHOME="$gnupg_home"
# Keep scratch-repo signing off even if test-local config enables it.
# A test that exports its own GIT_CONFIG_COUNT replaces this.
export GIT_CONFIG_COUNT=2
export GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=tag.gpgsign GIT_CONFIG_VALUE_1=false

failed=0
ran=0

for t in "$TESTS_DIR"/test-*.sh; do
    [[ -e "$t" ]] || continue
    ran=$((ran + 1))
    if bash "$t" </dev/null; then
        echo "PASS ${t##*/}"
    else
        echo "FAIL ${t##*/}"
        failed=$((failed + 1))
    fi
done

echo "$ran test file(s), $failed failed"
(( ran > 0 && failed == 0 ))
