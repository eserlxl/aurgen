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
# Git appends to the trace files the caller's shell or Git config names, so drop both before
# the first Git command. The prefix covers every trace variable, including later additions.
unset -v "${!GIT_TRACE@}"
export GIT_CONFIG_GLOBAL="$state_root/gitconfig" GIT_CONFIG_NOSYSTEM=1
: > "$GIT_CONFIG_GLOBAL" || exit 1
# Child Git commands must discover their fixture's repository and index, and fixture
# repositories must not copy hooks from the caller's Git template directory.
git_local_vars=$(git rev-parse --local-env-vars) || exit 1
while IFS= read -r git_var; do
    unset -v "$git_var" || exit 1
done <<< "$git_local_vars"$'\nGIT_TEMPLATE_DIR'
# Nor may they find a checkout that encloses the scratch root.
export GIT_CEILING_DIRECTORIES="$state_root"
unset SSH_AUTH_SOCK SSH_AGENT_PID GPG_TTY GPG_AGENT_INFO
# aurgen settings from the caller's shell, as listed in fixture-env.sh. A subshell reads the
# list, so its Git exports (GIT_ALLOW_PROTOCOL=file) do not reach files that never source it.
# Every test file sources it too, so a copy of this runner without it beside it stops.
if [[ -f "$TESTS_DIR/fixture-env.sh" ]]; then
    aurgen_vars=$(
        # fixture-env.sh assigns fixture_aurgen_vars.
        # shellcheck source=fixture-env.sh disable=SC2154
        source "$TESTS_DIR/fixture-env.sh" >/dev/null && printf '%s\n' "${fixture_aurgen_vars[@]}"
    ) && [[ -n "$aurgen_vars" ]] || { echo "could not read the aurgen settings from fixture-env.sh" >&2; exit 1; }
    mapfile -t aurgen_var_list <<< "$aurgen_vars"
    unset -v "${aurgen_var_list[@]}"
else
    echo "no fixture-env.sh beside ${0##*/}; it lists the aurgen settings to clear" >&2
    exit 1
fi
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
