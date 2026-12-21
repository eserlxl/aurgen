#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
# An inherited template directory would copy its hooks into every scratch repository.
unset GIT_TEMPLATE_DIR
# Git appends to the trace files a caller exports, so drop them before the first Git command.
# A test that wants a trace sets its own after sourcing this file.
unset -v "${!GIT_TRACE@}"
# Repository settings inherited from a Git hook take precedence over git -C.
fixture_git_vars=$(command git rev-parse --local-env-vars) || return 1
while IFS= read -r fixture_git_var; do
    unset -v "$fixture_git_var" || return 1
done <<< "$fixture_git_vars"
unset fixture_git_vars fixture_git_var

# A scratch directory may sit inside a checkout, such as a project-local TMPDIR. Stop the
# search for a repository there, so a fixture outside Git does not find that checkout.
# Repositories the test creates below it are still found. A bound from run.sh stays.
export GIT_CEILING_DIRECTORIES="${TMPDIR:-/tmp}${GIT_CEILING_DIRECTORIES:+:$GIT_CEILING_DIRECTORIES}"

# Keep scratch-repo commits and tags unsigned after clearing GIT_CONFIG_COUNT.
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=tag.gpgsign GIT_CONFIG_VALUE_1=false

# The runtime-dependency fixture's sandbox stub runs the host's make.
unset MAKEFILES MAKEFLAGS GNUMAKEFLAGS

# An inherited optimization level strips the assert statements the JSON checks rely on.
unset PYTHONOPTIMIZE

# aurgen settings a caller's shell may export; RELEASE=1 would test the installed lib and
# DRY_RUN=1 or AURGEN_CONFIG_FILE would redirect a real CLI run. tests/run.sh clears the
# same names, read from this list. tests/test-runner.sh checks that it names every variable
# doc/USAGE.md documents, except the log paths tests/run.sh sets itself. TEST_LOG_FILE and
# TEST_ERRORS are what namcap_report writes findings to and counts them in.
fixture_aurgen_vars=(
    RELEASE AURGEN_LIB_DIR AURGEN_MODE AURGEN_PUSH_TAG AURGEN_PUSH_TAG_CLI AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_CHROOT_DIR
    AURGEN_RELEASE_NOTES_FILE AURGEN_COMMIT_MESSAGE AURGEN_AUR_PACKAGE AURGEN_DOCTOR_ONLINE _AURGEN_OFFLINE_DRY_RUN
    AURGEN_CONFIG_FILE AURGEN_MAKEPKG_FLAGS AURGEN_NOCHECK AURGEN_NON_INTERACTIVE AURGEN_OVERWRITE_ASSETS AURGEN_JSON AURGEN_STATUS_DIFF AURGEN_ROLLBACK AURGEN_STRICT AURGEN_VERIFY_BUILD AURGEN_CONFIG_ACTION
    GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT ALLOW_DIRTY SOURCE_DATE_EPOCH nocheck build_only
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO
    AURGEN_TEST_DESC AURGEN_TEST_GH_DESC TEST_LOG_FILE TEST_ERRORS
    PKG_NAME PKG_DESCRIPTION PKG_GPG_KEY PKG_INSTALL PKG_CHECK PKG_SOURCE PKG_GIT_BRANCH
    PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS
    PKG_DEPENDS PKG_OPTDEPENDS PKG_MAKEDEPENDS PKG_CONFLICTS PKG_PROVIDES
    PKG_BACKUP PKG_ARCH PKG_LICENSE PKG_INSTALL_VARS PKG_POST_PACKAGE PKG_KEEP PKG_LOCAL_SOURCES
    PROJECT_ROOT
    DEBUG_LEVEL COLOR NO_COLOR CI
)
# Clear them on the first source in this process only: a subshell that sources this file
# again keeps what its test set since then. Only an unexported guard counts: a child or
# exec'd process never inherits one, so an exported copy does not skip the child's clear.
if [[ -z "${fixture_env_cleared+x}" || "${fixture_env_cleared@a}" == *x* ]]; then
    unset -v "${fixture_aurgen_vars[@]}"
    fixture_env_cleared=1
    export -n fixture_env_cleared
fi

# Run test file $1 in a child Bash whose mktemp and mkdir log each call to $2 and fail.
# They are exported functions, not scratch executables, so a noexec temp mount cannot
# make the child find the real tools. The exported log path marks the child, whose own
# probe must skip (fixture_mktemp_probe_child), so a probe that misfires cannot recurse.
# mkdir exits rather than returns: a child that ignored the failed mktemp runs without -e,
# and would otherwise go on to write files under an empty tmp, such as /bin/ssh.
# Returns the child's exit status.
fixture_probe_failing_mktemp() {
    local file=$1 log=$2
    : > "$log" || return 125
    (
        mktemp() { printf 'mktemp %s\n' "$*" >> "$AURGEN_TEST_MKTEMP_PROBE_LOG"; return 1; }
        mkdir() { printf 'mkdir %s\n' "$*" >> "$AURGEN_TEST_MKTEMP_PROBE_LOG"; exit 1; }
        export -f mktemp mkdir
        export AURGEN_TEST_MKTEMP_PROBE_LOG="$log"
        timeout 60 bash "$file"
    )
}

# Succeed inside a child that fixture_probe_failing_mktemp started.
fixture_mktemp_probe_child() {
    [[ -n "${AURGEN_TEST_MKTEMP_PROBE_LOG:-}" ]]
}

# Succeed when bwrap is on PATH and can create the namespaces a real sandbox
# needs; rows that import a PKGBUILD or scan make install skip otherwise.
fixture_bwrap_works() {
    command -v bwrap >/dev/null 2>&1 \
        && bwrap --unshare-all --new-session --die-with-parent \
            --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp --tmpfs /run \
            true >/dev/null 2>&1
}
