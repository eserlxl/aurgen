#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.
#
# bubblewrap is optional: suites that run a real PKGBUILD import must skip
# those rows, not fail, when no working bwrap sandbox exists.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-sandbox-skip.XXXXXX")"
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

suites=(test-config-import.sh test-first-run-import.sh test-config-mode.sh test-manifest-locks.sh)
skip_line='^SKIP: .*bubblewrap \(bwrap\)'

# The functional CI job installs bubblewrap, so it runs the import rows.
# Exported source trees omit .github/workflows/test.yml (.gitattributes).
workflow="$ROOT/.github/workflows/test.yml"
if [[ -f "$workflow" ]]; then
    grep -Eq '^ +run: pacman -Syu .*[[:space:]]bubblewrap([[:space:]]|$)' "$workflow" ||
        fail "the functional CI install line does not name bubblewrap" "$workflow"
fi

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

# Without bwrap each suite passes its other rows and names the skipped ones.
for suite in "${suites[@]}"; do
    log="$tmp/${suite%.sh}.no-bwrap.log"
    PATH="$no_bwrap_bin" bash "$ROOT/tests/$suite" >"$log" 2>&1 ||
        fail "$suite failed without bwrap" "$log"
    grep -Eq "$skip_line" "$log" || fail "$suite printed no bubblewrap SKIP line without bwrap" "$log"
done

# With a working sandbox every row runs and no suite skips for bubblewrap.
if fixture_bwrap_works; then
    for suite in "${suites[@]}"; do
        log="$tmp/${suite%.sh}.bwrap.log"
        bash "$ROOT/tests/$suite" >"$log" 2>&1 || fail "$suite failed with a working bwrap" "$log"
        ! grep -Eq "$skip_line" "$log" || fail "$suite skipped rows although bwrap works" "$log"
    done
else
    echo "SKIP: working-sandbox rows need bubblewrap (bwrap)"
fi

echo "PASS test-sandbox-skip.sh"
