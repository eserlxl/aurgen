#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -euo pipefail

tests_dir="$(dirname "$(realpath "$0")")"
root="$(dirname "$tests_dir")"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

mkdir "$tmp"/{bin,empty,passing,failing}
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/gpgconf"
chmod +x "$tmp/bin/gpgconf"
caller_path="$PATH"
export PATH="$tmp/bin:$PATH" TMPDIR="$tmp"

printf 'exit 0\n' > "$tmp/passing/test-pass.sh"
cp -- "$tmp/passing/test-pass.sh" "$tmp/failing/"
printf 'exit 1\n' > "$tmp/failing/test-fail.sh"

check_suite() {
    local suite="$1" expected_result="$2" summary="$3"
    local output result=success
    cp -- "$tests_dir/run.sh" "$tmp/$suite/run.sh"
    output="$(bash "$tmp/$suite/run.sh")" || result=failure
    if [[ "$result" != "$expected_result" ]] || ! grep -Fxq -- "$summary" <<< "$output"; then
        printf 'Expected %s suite to return %s and report "%s". Got %s.\n%s\n' \
            "$suite" "$expected_result" "$summary" "$result" "$output" >&2
        exit 1
    fi
}

check_suite empty failure '0 test file(s), 0 failed'
check_suite passing success '1 test file(s), 0 failed'
check_suite failing failure '2 test file(s), 1 failed'

# Each test file must run alone from a Git hook, whose exported GIT_DIR, GIT_WORK_TREE and
# GIT_INDEX_FILE take precedence over git -C. Print each file whose first git command comes
# before it clears them: by sourcing fixture-env.sh, by the --local-env-vars loop, or by an
# unset of at least those three. Comments and here-document bodies are not commands.
git_before_clearing() {
    awk -f /dev/stdin "$@" <<'AWK'
function report() {
    if (git_line && (!clear_line || clear_line > git_line))
        printf "%s:%d: git runs before the inherited Git variables are cleared\n", file, git_line
}
FNR == 1 {
    if (NR > 1) report()
    file = FILENAME; git_line = 0; clear_line = 0; doc = ""; buf = ""
}
doc != "" {
    body = $0
    if (dash) sub(/^\t+/, "", body)
    if (body == doc) doc = ""
    next
}
/^[[:space:]]*#/ { next }
{
    if (buf == "") start = FNR
    if (sub(/\\$/, "")) { buf = buf $0 " "; next }
    line = buf $0; buf = ""
}
!clear_line && (line ~ /(^|[[:space:]])(source|\.)[[:space:]].*fixture-env\.sh/ || line ~ /--local-env-vars/ ||
    (line ~ /(^|[[:space:]])unset[[:space:]]/ && line ~ /GIT_DIR/ && line ~ /GIT_WORK_TREE/ && line ~ /GIT_INDEX_FILE/)) {
    clear_line = start
}
!git_line && line ~ /(^|[;&|(!{]|(^|[[:space:]])(then|do|else|if|while|until|command|exec|time))[[:space:]]*(git|"?\$\{?(real_git|REAL_GIT)\}?"?)[[:space:]]+[-[:alnum:]]/ {
    git_line = start
}
match(line, /<<-?[[:space:]]*["']?[A-Za-z_][A-Za-z0-9_]*["']?/) && substr(line, RSTART - 1, 1) != "<" {
    doc = substr(line, RSTART, RLENGTH)
    dash = doc ~ /^<<-/
    gsub(/^<<-?[[:space:]]*|["']/, "", doc)
}
END { if (NR > 0) report() }
AWK
}

mkdir "$tmp/git-env"
cat > "$tmp/git-env/test-early.sh" <<'EOF'
ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
repo="$(mktemp -d)"
git -C "$repo" init -q
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
EOF
cat > "$tmp/git-env/test-partial.sh" <<'EOF'
unset GIT_DIR GIT_WORK_TREE ALLOW_DIRTY
repo="$(mktemp -d)"
if ! "$real_git" -C "$repo" init -q; then exit 1; fi
EOF
cat > "$tmp/git-env/test-cleared.sh" <<'EOF'
cat > stub <<'STUB'
git -C "$repo" init -q
STUB
# git -C "$repo" init -q
echo "--- git stderr ---"
ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
source "$ROOT/tests/fixture-env.sh" || exit 1
git -C "$repo" init -q
EOF
expected="$tmp/git-env/test-early.sh:3: git runs before the inherited Git variables are cleared
$tmp/git-env/test-partial.sh:3: git runs before the inherited Git variables are cleared"
actual="$(git_before_clearing "$tmp/git-env/test-early.sh" "$tmp/git-env/test-partial.sh" "$tmp/git-env/test-cleared.sh")"
if [[ "$actual" != "$expected" ]]; then
    printf 'The Git-variable check reported the wrong files.\nExpected:\n%s\nGot:\n%s\n' "$expected" "$actual" >&2
    exit 1
fi

offenders="$(git_before_clearing "$tests_dir"/test-*.sh)"
if [[ -n "$offenders" ]]; then
    printf '%s\n' "$offenders" >&2
    exit 1
fi

# An exported source tree ships bin, lib and tests but not the paths .gitattributes
# export-ignores. Each test file that reads one of them passes there, naming the absent
# path on a SKIP line; run where the path exists, it prints no exported-tree SKIP line.
exported="$tmp/exported"
mkdir "$exported"
cp -a -- "$root/bin" "$root/lib" "$root/tests" "$exported/"
rm -f -- "$exported/tests/.shellcheckrc"
# Each file runs under a copy of run.sh, so it gets the same isolated HOME, XDG and TMPDIR
# as in the suite and passes the runner-isolation checks of test-cli.sh. The symlink keeps
# the file's own ROOT on the tree under test.
isolated_run() {
    local tree="$1" test_file="$2" runner
    runner="$(mktemp -d)"
    cp -- "$tests_dir/run.sh" "$runner/run.sh"
    ln -s -- "$tree/tests/$test_file" "$runner/$test_file"
    PATH="$caller_path" bash "$runner/run.sh" </dev/null 2>&1
}
while read -r test_file absent; do
    for tree in "$exported" "$root"; do
        [[ "$tree" == "$exported" || -f "$root/$absent" ]] || continue
        if ! output="$(isolated_run "$tree" "$test_file")"; then
            printf '%s failed in %s.\n%s\n' "$test_file" "$tree" "$output" >&2
            exit 1
        fi
        if [[ "$tree" == "$exported" ]]; then
            if ! grep -Fq -- "SKIP: $absent absent (exported source tree)" <<< "$output"; then
                printf '%s did not report the absent %s in an exported tree.\n%s\n' "$test_file" "$absent" "$output" >&2
                exit 1
            fi
        elif grep -Fq -- '(exported source tree)' <<< "$output"; then
            printf '%s skipped rows in a tree that has %s.\n%s\n' "$test_file" "$absent" "$output" >&2
            exit 1
        fi
    done
done <<'EOF'
test-lint.sh .github/workflows/shellcheck.yml
test-update-mapping.sh scripts/update-mapping
test-bump-version.sh scripts/bump-version.sh
test-aur-gitignore.sh aur/.gitignore
test-cli.sh aur/aurgen.install.yaml
EOF
