#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.
#
# bubblewrap is optional: suites that run a real PKGBUILD import or install scan
# must skip those rows, not fail, when no working bwrap sandbox exists.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-sandbox-skip.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache" AURGEN_LOG="$tmp/aurgen.log" AURGEN_ERROR_LOG="$tmp/aurgen-error.log"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" || exit 1

fail() {
    printf '%s\n' "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat "$2"
    fi
    exit 1
}

suites=(test-aur-gitignore.sh test-config-import.sh test-config-init.sh test-config-mode.sh
    test-first-run-import.sh test-manifest-locks.sh test-pyproject.sh test-runtime-deps.sh)
skip_line='^SKIP: .*bubblewrap \(bwrap\)'

# Sandbox rows run wherever an unprivileged bubblewrap sandbox works and skip
# elsewhere (for example, in a default container that denies namespace creation).

# A PATH that offers every host tool except bwrap.
no_bwrap_bin="$tmp/no-bwrap-bin"
mkdir -p "$no_bwrap_bin" || exit 1
IFS=: read -ra path_dirs <<< "$PATH"
for dir in "${path_dirs[@]}"; do
    for tool in "$dir"/*; do
        name="${tool##*/}"
        [[ "$name" != bwrap && -f "$tool" && -x "$tool" && ! -e "$no_bwrap_bin/$name" ]] || continue
        ln -s "$tool" "$no_bwrap_bin/$name" || exit 1
    done
done
[[ ! -e "$no_bwrap_bin/bwrap" ]] || exit 1

# The probe fails without bwrap and when bwrap cannot create namespaces.
if PATH="$no_bwrap_bin" fixture_bwrap_works; then
    fail "the sandbox probe succeeded without bwrap"
fi
mkdir -p "$tmp/no-userns" || exit 1
printf '#!/bin/bash\necho "bwrap: No permissions to create new namespace" >&2\nexit 1\n' > "$tmp/no-userns/bwrap" || exit 1
chmod +x "$tmp/no-userns/bwrap" || exit 1
if PATH="$tmp/no-userns:$PATH" fixture_bwrap_works; then
    fail "the sandbox probe succeeded when bwrap could not create namespaces"
fi

# The probe succeeds when bwrap does. The stub makes this hold on every host, so a probe
# that always fails cannot pass here and silently skip the sandbox rows everywhere.
sandbox_args=(--unshare-all --new-session --die-with-parent
    --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp --tmpfs /run true)
mkdir -p "$tmp/working" || exit 1
printf '#!/bin/bash\nprintf "%%s\\n" "$@" >> %q\n' "$tmp/probe-args" > "$tmp/working/bwrap" || exit 1
chmod +x "$tmp/working/bwrap" || exit 1
PATH="$tmp/working:$PATH" fixture_bwrap_works || fail "the sandbox probe failed although bwrap succeeded"
[[ -f "$tmp/probe-args" ]] || fail "the sandbox probe succeeded without running bwrap"
printf '%s\n' "${sandbox_args[@]}" > "$tmp/expected-args" || exit 1
cmp -s "$tmp/expected-args" "$tmp/probe-args" ||
    fail "the sandbox probe did not request the expected namespaces and mounts" "$tmp/probe-args"

# Without a usable bwrap each suite passes its other rows and names the skipped ones.
for state in absent denied; do
    case "$state" in
        absent) suite_path="$no_bwrap_bin" ;;
        denied) suite_path="$tmp/no-userns:$PATH" ;;
    esac
    for suite in "${suites[@]}"; do
        log="$tmp/${suite%.sh}.$state.log"
        PATH="$suite_path" bash "$ROOT/tests/$suite" >"$log" 2>&1 ||
            fail "$suite failed with bwrap $state" "$log"
        grep -Eq "$skip_line" "$log" || fail "$suite printed no bubblewrap SKIP line with bwrap $state" "$log"
    done
done

# With a working sandbox every row runs and no suite skips for bubblewrap. Ask bwrap
# itself, not the probe under test, whether this host has one.
if bwrap "${sandbox_args[@]}" >/dev/null 2>&1; then
    for suite in "${suites[@]}"; do
        log="$tmp/${suite%.sh}.bwrap.log"
        bash "$ROOT/tests/$suite" >"$log" 2>&1 || fail "$suite failed with a working bwrap" "$log"
        ! grep -Eq "$skip_line" "$log" || fail "$suite skipped rows although bwrap works" "$log"
    done
else
    echo "SKIP: working-sandbox rows need bubblewrap (bwrap)"
fi

echo "PASS test-sandbox-skip.sh"
