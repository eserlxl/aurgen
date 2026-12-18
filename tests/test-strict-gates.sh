#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# --strict makes aurgen test and aurgen lint fail closed when they would skip a check:
# missing golden files or namcap (test), missing shellcheck (lint). Without it both keep
# their exit-0 skip behavior.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-strict.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache" GNUPGHOME="$tmp/gnupg"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
mkdir -m 700 "$GNUPGHOME"
# Run the checkout's lib, not one named by the caller's RELEASE or AURGEN_LIB_DIR.
unset RELEASE AURGEN_LIB_DIR
export AURGEN_LOG="$tmp/aurgen.log" AURGEN_ERROR_LOG="$tmp/aurgen-error.log"
: > "$AURGEN_LOG"
: > "$AURGEN_ERROR_LOG"

fail() {
    printf 'FAIL: %s\n' "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat "$2"
    fi
    exit 1
}

# A PATH copy without namcap and shellcheck, so each row decides which of them exists.
bare="$tmp/bare-bin"
mkdir -p "$bare"
IFS=: read -r -a path_dirs <<< "$PATH"
for dir in "${path_dirs[@]}"; do
    [[ -d "$dir" ]] || continue
    for bin in "$dir"/*; do
        [[ -x "$bin" && ! -d "$bin" ]] || continue
        name="${bin##*/}"
        [[ "$name" == namcap || "$name" == shellcheck || -e "$bare/$name" ]] && continue
        ln -s "$bin" "$bare/$name"
    done
done

# Build and network tools the dry-run children call; gh and curl record any call and fail.
stub="$tmp/stub-bin"
mkdir -p "$stub"
for tool in makepkg updpkgsums gpg jq; do
    printf '#!/bin/bash\nexit 0\n' >| "$stub/$tool"
done
network_probe="$tmp/network-probe.called"
for tool in gh curl; do
    printf '#!/bin/bash\nprintf "%%s %%s\\n" %s "$*" >> %q\nexit 99\n' "$tool" "$network_probe" >| "$stub/$tool"
done
namcap_bin="$tmp/namcap-bin"
mkdir -p "$namcap_bin"
printf '#!/bin/bash\nprintf "namcap ok\\n"\nexit 0\n' >| "$namcap_bin/namcap"
sc_bin="$tmp/shellcheck-bin"
mkdir -p "$sc_bin"
printf '#!/bin/bash\nexit 0\n' >| "$sc_bin/shellcheck"
chmod +x "$stub"/* "$namcap_bin/namcap" "$sc_bin/shellcheck"

with_namcap="$namcap_bin:$stub:$bare"
without_namcap="$stub:$bare"

# Run bin/aurgen in a project directory with an explicit PATH; extra NAME=VALUE pairs go to env.
run_cli() {
    local dir="$1" run_path="$2" out="$3"
    shift 3
    (
        cd "$dir" || exit 1
        exec env PATH="$run_path" RELEASE=0 "$@"
    ) >| "$out.out" 2>| "$out.err"
}

check_json() {
    python3 - "$@" <<'PY'
import json, sys
path, checks = sys.argv[1], sys.argv[2:]
raw = open(path).read()
assert len(raw.splitlines()) == 1, raw
data = json.loads(raw)
for check in checks:
    key, _, want = check.partition("=")
    got = data
    for part in key.split("."):
        got = got[int(part)] if isinstance(got, list) else got[part]
    assert json.dumps(got) == want, (key, got, want)
PY
}

new_repo() {
    local repo="$1"
    mkdir -p "$repo"
    printf '#!/bin/bash\nprintf "ok\\n"\n' >| "$repo/ok.sh"
    git -C "$repo" init -q
    git -C "$repo" remote add origin "https://github.com/example/demo.git"
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" config commit.gpgsign false
    git -C "$repo" add ok.sh
    git -C "$repo" commit -q -m init
}

# 1. --strict is refused before anything runs on every mode other than test, lint and aur.
scratch="$tmp/scratch"
new_repo "$scratch"
for args in "local" "git" "golden" "doctor" "clean" "aur-status" "aur-deploy" "--dry-run local" "--deploy git"; do
    read -r -a argv <<< "$args"
    label="refuse-${args// /_}"
    if run_cli "$scratch" "$without_namcap" "$tmp/$label" "$ROOT/bin/aurgen" --strict "${argv[@]}"; then
        fail "--strict $args was not refused" "$tmp/$label.out"
    fi
    grep -Fq -- '--strict is only valid with test, lint or aur' "$tmp/$label.err" \
        || fail "--strict $args did not name the valid modes" "$tmp/$label.err"
    [[ ! -e "$scratch/aur" ]] || fail "--strict $args created aur/ before refusing"
done
# aur accepts --strict (tests/test-aur-strict.sh covers what it checks): the mode refusal is gone.
printf 'edit\n' >> "$scratch/ok.sh"
for args in "aur" "--json aur" "--dry-run aur"; do
    read -r -a argv <<< "$args"
    label="accept-${args// /_}"
    if run_cli "$scratch" "$without_namcap" "$tmp/$label" "$ROOT/bin/aurgen" --strict "${argv[@]}"; then
        fail "--strict $args passed on a dirty worktree" "$tmp/$label.out"
    fi
    if grep -Fq -- '--strict is only valid' "$tmp/$label.err"; then
        fail "--strict $args was refused as an invalid mode" "$tmp/$label.err"
    fi
    grep -Fq -- '--strict: tracked files have uncommitted changes' "$tmp/$label.err" \
        || fail "--strict $args did not stop at the dirty worktree" "$tmp/$label.err"
    [[ ! -e "$scratch/aur" ]] || fail "--strict $args created aur/ on a dirty worktree"
done
git -C "$scratch" checkout -q -- ok.sh

# 2. lint: a missing shellcheck fails a strict run, which still runs bash -n on every file.
lint_repo="$tmp/lint-repo"
new_repo "$lint_repo"
printf '#!/bin/bash\nif\n' >| "$lint_repo/bad.sh"
git -C "$lint_repo" add bad.sh
if run_cli "$lint_repo" "$bare" "$tmp/lint-strict-json" "$ROOT/bin/aurgen" --strict --json lint; then
    fail "--strict --json lint passed without shellcheck" "$tmp/lint-strict-json.out"
fi
grep -Fq '[ERROR] [lint] shellcheck not found; --strict requires it. Install it with: sudo pacman -S shellcheck' "$tmp/lint-strict-json.err" \
    || fail "--strict lint did not report the missing shellcheck as an error" "$tmp/lint-strict-json.err"
check_json "$tmp/lint-strict-json.out" ok=false shellcheck_available=false \
    files.0.path='"bad.sh"' files.0.bashn_ok=false files.0.bashn_report='"aur/lint/bad.sh.bashn.txt"' \
    files.1.path='"ok.sh"' files.1.passed=true \
    || fail "--strict --json lint without shellcheck printed the wrong JSON" "$tmp/lint-strict-json.out"
[[ -s "$lint_repo/aur/lint/bad.sh.bashn.txt" ]] || fail "--strict lint without shellcheck skipped bash -n"

# Every file passes bash -n: the missing shellcheck alone fails the strict run, text and JSON.
git -C "$lint_repo" rm -q --cached bad.sh
rm -f "$lint_repo/bad.sh"
run_cli "$lint_repo" "$bare" "$tmp/lint-strict-text" "$ROOT/bin/aurgen" --strict lint
status=$?
[[ "$status" -eq 1 ]] || fail "--strict lint without shellcheck exited $status, expected 1" "$tmp/lint-strict-text.err"
grep -Fq 'sudo pacman -S shellcheck' "$tmp/lint-strict-text.err" \
    || fail "--strict lint did not name the shellcheck install command" "$tmp/lint-strict-text.err"
grep -Fq -- '--strict requires shellcheck' "$tmp/lint-strict-text.out" \
    || fail "--strict lint did not say why it failed" "$tmp/lint-strict-text.out"
if run_cli "$lint_repo" "$bare" "$tmp/lint-strict-clean-json" "$ROOT/bin/aurgen" --strict --json lint; then
    fail "--strict --json lint passed without shellcheck on clean files" "$tmp/lint-strict-clean-json.out"
fi
check_json "$tmp/lint-strict-clean-json.out" ok=false shellcheck_available=false summary.failed=0 \
    || fail "--strict --json lint on clean files printed the wrong JSON" "$tmp/lint-strict-clean-json.out"

# With shellcheck present and bash -n clean, a strict lint passes.
if ! run_cli "$lint_repo" "$sc_bin:$bare" "$tmp/lint-strict-ok" "$ROOT/bin/aurgen" --strict --json lint; then
    fail "--strict --json lint failed with shellcheck present" "$tmp/lint-strict-ok.err"
fi
check_json "$tmp/lint-strict-ok.out" ok=true shellcheck_available=true \
    || fail "--strict --json lint with shellcheck printed the wrong JSON" "$tmp/lint-strict-ok.out"

# Without --strict nothing changes: a missing shellcheck is a warning and lint exits 0,
# also when the caller's environment already carries AURGEN_STRICT=1.
for label in lint-default lint-inherited; do
    extra=()
    [[ "$label" == lint-inherited ]] && extra=(AURGEN_STRICT=1)
    if ! run_cli "$lint_repo" "$bare" "$tmp/$label" ${extra[@]+"${extra[@]}"} "$ROOT/bin/aurgen" --json lint; then
        fail "$label: lint without --strict failed without shellcheck" "$tmp/$label.err"
    fi
    check_json "$tmp/$label.out" ok=true shellcheck_available=false \
        || fail "$label: lint without --strict printed the wrong JSON" "$tmp/$label.out"
    if grep -Fq '[ERROR]' "$tmp/$label.err"; then
        fail "$label: lint without --strict reported an error" "$tmp/$label.err"
    fi
done

# No bash files at all: a strict run still needs shellcheck, a default run does not.
empty_repo="$tmp/empty-repo"
mkdir -p "$empty_repo"
git -C "$empty_repo" init -q
git -C "$empty_repo" remote add origin "https://github.com/example/demo.git"
run_cli "$empty_repo" "$bare" "$tmp/lint-empty-strict" "$ROOT/bin/aurgen" --strict --json lint
status=$?
[[ "$status" -eq 1 ]] || fail "--strict --json lint with no files exited $status, expected 1" "$tmp/lint-empty-strict.out"
check_json "$tmp/lint-empty-strict.out" ok=false shellcheck_available=false report_dir=null summary.total=0 \
    || fail "--strict --json lint with no files printed the wrong JSON" "$tmp/lint-empty-strict.out"
if run_cli "$empty_repo" "$bare" "$tmp/lint-empty-strict-text" "$ROOT/bin/aurgen" --strict lint; then
    fail "--strict lint with no files passed without shellcheck" "$tmp/lint-empty-strict-text.err"
fi
if ! run_cli "$empty_repo" "$bare" "$tmp/lint-empty-default" "$ROOT/bin/aurgen" --json lint; then
    fail "lint with no files and no --strict failed" "$tmp/lint-empty-default.err"
fi
check_json "$tmp/lint-empty-default.out" ok=true shellcheck_available=false \
    || fail "lint with no files and no --strict printed the wrong JSON" "$tmp/lint-empty-default.out"
if ! run_cli "$empty_repo" "$sc_bin:$bare" "$tmp/lint-empty-strict-sc" "$ROOT/bin/aurgen" --strict --json lint; then
    fail "--strict lint with no files failed with shellcheck present" "$tmp/lint-empty-strict-sc.err"
fi
check_json "$tmp/lint-empty-strict-sc.out" ok=true shellcheck_available=true \
    || fail "--strict lint with no files and shellcheck printed the wrong JSON" "$tmp/lint-empty-strict-sc.out"

# 3. test: missing golden files and a missing namcap are errors under --strict.
test_repo="$tmp/test-repo"
new_repo "$test_repo"

# No goldens yet, namcap installed: each skipped comparison fails its mode.
run_cli "$test_repo" "$with_namcap" "$tmp/test-strict-nogolden" "$ROOT/bin/aurgen" --strict --json test
status=$?
[[ "$status" -eq 1 ]] || fail "--strict --json test without goldens exited $status, expected 1" "$tmp/test-strict-nogolden.err"
check_json "$tmp/test-strict-nogolden.out" ok=false errors=3 namcap_available=true \
    modes.0.mode='"local"' modes.0.ok=false modes.0.golden_status='"skipped_missing"' \
    modes.1.mode='"aur"' modes.1.ok=false modes.1.golden_status='"skipped_missing"' \
    modes.2.mode='"git"' modes.2.ok=false modes.2.golden_status='"skipped_missing"' \
    || fail "--strict --json test without goldens printed the wrong JSON" "$tmp/test-strict-nogolden.out"
grep -Fq "[ERROR] [test] ✗ Golden file \"$test_repo/aur/golden/PKGBUILD.aur.golden\" not found; --strict requires it for \"aur\". Run aurgen golden to create it." \
    "$tmp/test-strict-nogolden.err" || fail "--strict test did not name the missing aur golden" "$tmp/test-strict-nogolden.err"

# The same run without --strict keeps the exit-0 skip, also with AURGEN_STRICT=1 inherited.
for label in test-default test-inherited; do
    extra=()
    [[ "$label" == test-inherited ]] && extra=(AURGEN_STRICT=1)
    if ! run_cli "$test_repo" "$without_namcap" "$tmp/$label" ${extra[@]+"${extra[@]}"} "$ROOT/bin/aurgen" --json test; then
        fail "$label: test without --strict failed on skipped checks" "$tmp/$label.err"
    fi
    check_json "$tmp/$label.out" ok=true errors=0 namcap_available=false \
        modes.0.ok=true modes.0.golden_status='"skipped_missing"' modes.2.ok=true \
        || fail "$label: test without --strict printed the wrong JSON" "$tmp/$label.out"
    if grep -Fq '[ERROR]' "$tmp/$label.err"; then
        fail "$label: test without --strict reported an error" "$tmp/$label.err"
    fi
done
[[ ! -e "$network_probe" ]] || fail "a test run called gh or curl" "$network_probe"

# Create the goldens, then a strict run with namcap passes. The golden parent itself may ask
# gh for the description (the stub fails it), so only the test runs are held offline.
if ! run_cli "$test_repo" "$with_namcap" "$tmp/golden" "$ROOT/bin/aurgen" golden; then
    fail "aurgen golden failed in the fixture" "$tmp/golden.err"
fi
rm -f "$network_probe"
for mode in local aur git; do
    [[ -s "$test_repo/aur/golden/PKGBUILD.$mode.golden" ]] || fail "aurgen golden did not write the $mode golden" "$tmp/golden.err"
done
if ! run_cli "$test_repo" "$with_namcap" "$tmp/test-strict-ok" "$ROOT/bin/aurgen" --strict --json test; then
    fail "--strict --json test failed with all goldens and namcap present" "$tmp/test-strict-ok.err"
fi
check_json "$tmp/test-strict-ok.out" ok=true errors=0 namcap_available=true \
    modes.0.golden_status='"matched"' modes.1.golden_status='"matched"' modes.2.golden_status='"matched"' \
    || fail "--strict --json test with goldens printed the wrong JSON" "$tmp/test-strict-ok.out"
if ! run_cli "$test_repo" "$with_namcap" "$tmp/test-strict-ok-text" "$ROOT/bin/aurgen" --strict test; then
    fail "--strict test failed with all goldens and namcap present" "$tmp/test-strict-ok-text.err"
fi

# Goldens match but namcap is missing: one error, every mode still ok.
run_cli "$test_repo" "$without_namcap" "$tmp/test-strict-nonamcap" "$ROOT/bin/aurgen" --strict --json test
status=$?
[[ "$status" -eq 1 ]] || fail "--strict --json test without namcap exited $status, expected 1" "$tmp/test-strict-nonamcap.err"
check_json "$tmp/test-strict-nonamcap.out" ok=false errors=1 namcap_available=false \
    modes.0.ok=true modes.0.golden_status='"matched"' modes.1.ok=true modes.2.ok=true \
    || fail "--strict --json test without namcap printed the wrong JSON" "$tmp/test-strict-nonamcap.out"
grep -Fq '[ERROR] [test] namcap not found; --strict requires it. Install it with: sudo pacman -S namcap' \
    "$tmp/test-strict-nonamcap.err" || fail "--strict test did not name the namcap install command" "$tmp/test-strict-nonamcap.err"
if run_cli "$test_repo" "$without_namcap" "$tmp/test-strict-nonamcap-text" "$ROOT/bin/aurgen" --strict test; then
    fail "--strict test passed without namcap" "$tmp/test-strict-nonamcap-text.err"
fi

# One golden removed again: only that mode fails.
rm -f "$test_repo/aur/golden/PKGBUILD.git.golden"
run_cli "$test_repo" "$with_namcap" "$tmp/test-strict-onegolden" "$ROOT/bin/aurgen" --strict --json test
status=$?
[[ "$status" -eq 1 ]] || fail "--strict --json test with one golden missing exited $status, expected 1" "$tmp/test-strict-onegolden.err"
check_json "$tmp/test-strict-onegolden.out" ok=false errors=1 \
    modes.0.ok=true modes.1.ok=true modes.2.ok=false modes.2.golden_status='"skipped_missing"' \
    || fail "--strict --json test with one golden missing printed the wrong JSON" "$tmp/test-strict-onegolden.out"

[[ ! -e "$network_probe" ]] || fail "a test run called gh or curl" "$network_probe"

printf 'PASS: --strict gates for test and lint\n'
