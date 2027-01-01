#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d)" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
unset GIT_CONFIG GIT_CONFIG_SYSTEM GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CHROOT_DIR AURGEN_CONFIG_FILE AURGEN_MAKEPKG_FLAGS AURGEN_NOCHECK AURGEN_JSON AURGEN_STATUS_DIFF \
    GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT ALLOW_DIRTY SOURCE_DATE_EPOCH nocheck build_only COLOR NO_COLOR CI DEBUG_LEVEL \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO \
    PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

fail() {
    printf '%s\n' "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat "$2"
    fi
    exit 1
}

# 1. Direct execution of lib/modes/lint.sh must exit 1 with the library message and no command-not-found error.
if bash "$ROOT/lib/modes/lint.sh" >"$tmp/direct.out" 2>"$tmp/direct.err"; then
    fail "direct execution of lib/modes/lint.sh should exit non-zero"
fi
grep -Fq 'This script is a library and must be sourced, not executed.' "$tmp/direct.err" \
    || fail "direct execution did not print the library guard message" "$tmp/direct.err"
if grep -Fq 'command not found' "$tmp/direct.err"; then
    fail "direct execution hit command not found" "$tmp/direct.err"
fi

run_mode_lint() {
    local root="$1"
    local run_path="${2:-$PATH}"
    (
        export PATH="$run_path"
        export PROJECT_ROOT="$root"
        export AURGEN_LOG="$tmp/aurgen.log"
        export AURGEN_ERROR_LOG="$tmp/aurgen-err.log"
        export color_enabled=0
        export DEBUG_LEVEL=0
        : >| "$AURGEN_LOG"
        : >| "$AURGEN_ERROR_LOG"
        # shellcheck source=../lib/colors.sh
        source "$ROOT/lib/colors.sh"
        init_colors
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/modes/lint.sh
        source "$ROOT/lib/modes/lint.sh"
        mode_lint
    )
}

# 2. Git worktree: passing scripts succeed, leading-dash filename is safe, and non-zero tool exit or -n output is captured verbatim.
repo="$tmp/gitrepo"
mkdir -p "$repo" "$tmp/stub"
git -C "$repo" init -q
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" config commit.gpgsign false
printf '#!/bin/bash\nprintf ok\n' >| "$repo/good.sh"
printf '#!/bin/bash\nprintf dash\n' >| "$repo/-n.sh"
git -C "$repo" add -- good.sh -n.sh
git -C "$repo" commit -q -m init

cat >| "$tmp/stub/shellcheck" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$tmp/stub/shellcheck"

if ! run_mode_lint "$repo" "$tmp/stub:$PATH" >"$tmp/pass.out" 2>"$tmp/pass.err"; then
    fail "mode_lint failed on clean scripts (including -n.sh)" "$tmp/pass.err"
fi
grep -Fq '2 passed, 0 failed' "$tmp/pass.out" || fail "unexpected pass summary" "$tmp/pass.out"
# A leading-dash name must reach dirname/basename as an operand, not an option.
if grep -Eq 'dirname:|basename:|mkdir:' "$tmp/pass.err"; then
    fail "mode_lint passed a leading-dash path to a coreutil as an option" "$tmp/pass.err"
fi

# Silent non-zero shellcheck exit must still mark the file failed, and leading -n diagnostic text must not be eaten by echo.
cat >| "$tmp/stub/shellcheck" <<'EOF'
#!/bin/bash
target="${!#}"
case "$target" in
    *good.sh)
        printf '%s\n' '-n warning on good.sh'
        exit 1
        ;;
    *-n.sh)
        exit 2
        ;;
esac
exit 0
EOF
chmod +x "$tmp/stub/shellcheck"

if run_mode_lint "$repo" "$tmp/stub:$PATH" >"$tmp/fail.out" 2>"$tmp/fail.err"; then
    fail "mode_lint should fail when shellcheck exits non-zero" "$tmp/fail.out"
fi
grep -Fq '0 passed, 2 failed' "$tmp/fail.out" || fail "both failing shellcheck targets should be counted" "$tmp/fail.out"
[[ "$(cat "$repo/aur/lint/./good.sh.shellcheck.txt" 2>/dev/null || cat "$repo/aur/lint/good.sh.shellcheck.txt")" == "-n warning on good.sh" ]] \
    || fail "leading -n shellcheck output was mangled in report file"

# 3. Non-git directory fallback + missing shellcheck fallback still catches bash -n syntax errors.
plain="$tmp/plain"
mkdir -p "$plain/aur" "$plain/Backups" "$tmp/nosc"
printf '#!/bin/bash\nif\n' >| "$plain/aur/ignored.sh"
printf '#!/bin/bash\nif\n' >| "$plain/Backups/ignored.sh"
printf '#!/bin/bash\nprintf ok\n' >| "$plain/tool"
chmod +x "$plain/tool"
# Only the filesystem walk lints broken.sh below: Git enumeration would skip an ignored file.
printf 'broken.sh\n' >| "$plain/.gitignore"

IFS=: read -r -a path_dirs <<< "$PATH"
for dir in "${path_dirs[@]}"; do
    [[ -d "$dir" ]] || continue
    for bin in "$dir"/*; do
        [[ -x "$bin" ]] || continue
        name="${bin##*/}"
        [[ "$name" == "shellcheck" || -e "$tmp/nosc/$name" ]] && continue
        ln -s "$bin" "$tmp/nosc/$name"
    done
done

if ! run_mode_lint "$plain" "$tmp/nosc" >"$tmp/plain-ok.out" 2>"$tmp/plain-ok.err"; then
    fail "non-git mode_lint without shellcheck failed on valid script" "$tmp/plain-ok.err"
fi
grep -Fq 'shellcheck not found' "$tmp/plain-ok.out" "$tmp/plain-ok.err" || fail "missing shellcheck warning was not emitted" "$tmp/plain-ok.out"

printf '#!/bin/bash\nif\n' >| "$plain/broken.sh"
if run_mode_lint "$plain" "$tmp/nosc" >"$tmp/plain-bad.out" 2>"$tmp/plain-bad.err"; then
    fail "non-git mode_lint accepted broken.sh" "$tmp/plain-bad.out"
fi
[[ -s "$plain/aur/lint/broken.sh.bashn.txt" ]] || fail "bash -n report was not written for broken.sh"

# 3b. aur/lint may hold user files or a relative AUR clone (a package named lint):
# a run removes only earlier reports and refuses a tree it must not clear or write through.
keep="$tmp/keep-lint"
mkdir -p "$keep/aur/lint/old"
printf '#!/bin/bash\nprintf ok\n' >| "$keep/good.sh"
printf 'maintainer notes\n' >| "$keep/aur/lint/notes"
printf 'stale\n' >| "$keep/aur/lint/old.sh.shellcheck.txt"
printf 'stale\n' >| "$keep/aur/lint/old/gone.sh.bashn.txt"
if ! run_mode_lint "$keep" "$tmp/nosc" >"$tmp/keep.out" 2>"$tmp/keep.err"; then
    fail "mode_lint failed beside a user file in aur/lint" "$tmp/keep.err"
fi
cmp -s "$keep/aur/lint/notes" <(printf 'maintainer notes\n') || fail "mode_lint changed or removed aur/lint/notes"
[[ ! -e "$keep/aur/lint/old.sh.shellcheck.txt" && ! -e "$keep/aur/lint/old" ]] \
    || fail "mode_lint left a stale report or its emptied directory in aur/lint"

clone="$tmp/clone-lint"
mkdir -p "$clone/aur/lint"
printf '#!/bin/bash\nprintf ok\n' >| "$clone/good.sh"
git -C "$clone/aur/lint" init -q
printf 'pkgname=lint\n' >| "$clone/aur/lint/PKGBUILD"
git -C "$clone/aur/lint" add PKGBUILD
git -C "$clone/aur/lint" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m unpushed
clone_head=$(git -C "$clone/aur/lint" rev-parse HEAD)
if run_mode_lint "$clone" "$tmp/nosc" >"$tmp/clone.out" 2>"$tmp/clone.err"; then
    fail "mode_lint cleared an AUR clone at aur/lint" "$tmp/clone.out"
fi
grep -Fq "$clone/aur/lint" "$tmp/clone.err" || fail "mode_lint did not name the refused aur/lint" "$tmp/clone.err"
[[ "$(git -C "$clone/aur/lint" rev-parse HEAD 2>/dev/null)" == "$clone_head" && -f "$clone/aur/lint/PKGBUILD" ]] \
    || fail "mode_lint damaged the AUR clone at aur/lint"

for link_case in top nested; do
    linked="$tmp/link-lint-$link_case"
    outside="$tmp/outside-$link_case"
    mkdir -p "$linked/aur" "$outside"
    printf '#!/bin/bash\nif\n' >| "$linked/broken.sh"
    if [[ "$link_case" == top ]]; then
        ln -s "$outside" "$linked/aur/lint"
    else
        mkdir -p "$linked/aur/lint"
        ln -s "$outside" "$linked/aur/lint/sub"
        mkdir -p "$linked/sub"
        printf '#!/bin/bash\nif\n' >| "$linked/sub/broken.sh"
    fi
    if run_mode_lint "$linked" "$tmp/nosc" >"$tmp/link-$link_case.out" 2>"$tmp/link-$link_case.err"; then
        fail "mode_lint accepted a symlink in aur/lint ($link_case)" "$tmp/link-$link_case.out"
    fi
    grep -Fq "$linked/aur/lint" "$tmp/link-$link_case.err" || fail "mode_lint did not name the linked aur/lint ($link_case)" "$tmp/link-$link_case.err"
    [[ -z "$(find "$outside" -mindepth 1 -print -quit)" ]] || fail "mode_lint wrote through the aur/lint symlink ($link_case)"
    [[ -L "${linked}/aur/lint" || -L "$linked/aur/lint/sub" ]] || fail "mode_lint removed the aur/lint symlink ($link_case)"
done

# 4. aurgen clean (mode_clean) removes generated aur/lint reports while leaving unrelated files in aur/.
[[ -d "$repo/aur/lint" ]] || fail "expected $repo/aur/lint before clean"
printf 'keep-me\n' >| "$repo/aur/PKGBUILD.0"
git -C "$repo" remote add origin "https://github.com/example/demo.git"
if ! (
    cd "$repo" || exit 1
    export HOME="$tmp/home" XDG_STATE_HOME="$tmp/state" AURGEN_LOG="$tmp/clean.log" AURGEN_ERROR_LOG="$tmp/clean-err.log"
    mkdir -p "$HOME" "$XDG_STATE_HOME"
    "$ROOT/bin/aurgen" -n clean
) >"$tmp/clean.out" 2>"$tmp/clean.err"; then
    fail "aurgen clean failed on repo with aur/lint" "$tmp/clean.err"
fi
[[ ! -e "$repo/aur/lint" ]] || fail "aurgen clean did not remove $repo/aur/lint"
[[ -f "$repo/aur/PKGBUILD.0" ]] || fail "aurgen clean removed aur/PKGBUILD.0"

# 4b. The guides must describe what sections 3b and 4 pin: clean removes only the lint reports under
# aur/lint/, and lint writes its reports there. A trimmed source tree may lack a guide.
# Print the lines of a guide's entry for a mode: its #### section, or its - **`mode`** bullet.
_doc_mode_entry() {
    awk -v mode="$2" '
        /^#### / { in_section = ($0 == "#### `" mode "`"); if (in_section) print; next }
        in_section { print; next }
        index($0, "- **`" mode "`**") == 1 { print }
    ' "$1"
}
for guide in doc/USAGE.md doc/AUR.md; do
    if [[ ! -f "$ROOT/$guide" ]]; then
        printf 'SKIP: %s absent (trimmed source tree), lint report doc row not run\n' "$guide"
        continue
    fi
    entry="$(_doc_mode_entry "$ROOT/$guide" clean)"
    [[ -n "$entry" ]] || fail "$guide has no clean entry"
    reports_phrase='lint reports under `aur/lint/`'
    grep -F -q -- "$reports_phrase" <<<"$entry" \
        || fail "$guide clean entry does not limit aur/lint/ to the lint reports"
    # Every other mention of aur/lint would list it as a path clean removes whole.
    grep -F -q -- 'aur/lint' <<<"${entry//"$reports_phrase"/}" \
        && fail "$guide clean entry lists aur/lint/ as a path clean removes, not only its reports"
    grep -F -q -- 'repository or backup' <<<"$entry" \
        || fail "$guide clean entry does not say a tree holding a repository or backup is kept"
done
if [[ -f "$ROOT/doc/USAGE.md" ]]; then
    entry="$(_doc_mode_entry "$ROOT/doc/USAGE.md" lint)"
    grep -F -q -- 'reports under `aur/lint/`' <<<"$entry" \
        || fail "doc/USAGE.md lint section does not name aur/lint/ as the report directory"
    grep -F -q -- 'holds a repository or backup' <<<"$entry" \
        || fail "doc/USAGE.md lint section does not explain the exit 1 refusal for aur/lint"
fi

# 5. aurgen --json lint emits clean structured JSON on stdout for passing, failing, empty, and missing-shellcheck runs.
json_repo="$tmp/json-repo"
mkdir -p "$json_repo/sub"
printf '#!/bin/bash\nprintf "hi\\n"\n' >| "$json_repo/good.sh"
printf '#!/bin/bash\nunused=1\n' >| "$json_repo/sub/warn.sh"
git -C "$json_repo" init -q
git -C "$json_repo" remote add origin "https://github.com/example/demo.git"
git -C "$json_repo" add good.sh sub/warn.sh

# Mock shellcheck for deterministic CLI --json tests
json_sc="$tmp/json-sc-bin"
mkdir -p "$json_sc"
cat >| "$json_sc/shellcheck" <<'EOF'
#!/bin/bash
for arg in "$@"; do
    [[ "$arg" == "--" || ! -f "$arg" ]] && continue
    if grep -q 'unused=' "$arg"; then
        printf 'SC2034: unused appears unused.\n'
        exit 1
    fi
done
exit 0
EOF
chmod +x "$json_sc/shellcheck"

if (
    cd "$json_repo" || exit 1
    export RELEASE=0 HOME="$tmp/home" XDG_STATE_HOME="$tmp/state" AURGEN_LOG="$tmp/jlint.log" AURGEN_ERROR_LOG="$tmp/jlint-err.log" PATH="$json_sc:$PATH"
    mkdir -p "$HOME" "$XDG_STATE_HOME"
    "$ROOT/bin/aurgen" --json lint
) >|"$tmp/jlint-fail.out" 2>|"$tmp/jlint-fail.err"; then
    fail "--json lint unexpectedly passed with failing shellcheck script" "$tmp/jlint-fail.out"
fi
if grep -q '^\[INFO\]' "$tmp/jlint-fail.out" || ! grep -q '^\[INFO\] AURGen is running in DEVELOPMENT mode' "$tmp/jlint-fail.err"; then
    fail "--json lint leaked development banners to stdout instead of stderr" "$tmp/jlint-fail.out"
fi
python3 - "$tmp/jlint-fail.out" <<'PY' || fail "--json lint failing JSON schema mismatch" "$tmp/jlint-fail.out"
import json, sys
data = json.loads(open(sys.argv[1]).read())
assert data["ok"] is False
assert data["shellcheck_available"] is True
assert data["report_dir"] == "aur/lint"
assert data["summary"] == {"total": 2, "passed": 1, "failed": 1}
by_path = {f["path"]: f for f in data["files"]}
assert by_path["good.sh"]["passed"] is True
assert by_path["good.sh"]["bashn_ok"] is True and by_path["good.sh"]["shellcheck_ok"] is True
assert by_path["good.sh"]["bashn_report"] is None and by_path["good.sh"]["shellcheck_report"] is None
assert by_path["sub/warn.sh"]["passed"] is False
assert by_path["sub/warn.sh"]["bashn_ok"] is True and by_path["sub/warn.sh"]["shellcheck_ok"] is False
assert by_path["sub/warn.sh"]["shellcheck_report"] == "aur/lint/sub/warn.sh.shellcheck.txt"
PY
[[ -s "$json_repo/aur/lint/sub/warn.sh.shellcheck.txt" ]] || fail "missing shellcheck report referenced by --json lint"

# Fix sub/warn.sh so passing run exits 0 and emits ok=true
printf '#!/bin/bash\nprintf "ok\\n"\n' >| "$json_repo/sub/warn.sh"
if ! (
    cd "$json_repo" || exit 1
    export RELEASE=0 HOME="$tmp/home" XDG_STATE_HOME="$tmp/state" AURGEN_LOG="$tmp/jlint-ok.log" AURGEN_ERROR_LOG="$tmp/jlint-ok-err.log" PATH="$json_sc:$PATH"
    "$ROOT/bin/aurgen" --json lint
) >|"$tmp/jlint-ok.out" 2>|"$tmp/jlint-ok.err"; then
    fail "--json lint failed on clean scripts" "$tmp/jlint-ok.err"
fi
python3 - "$tmp/jlint-ok.out" <<'PY' || fail "--json lint passing JSON schema mismatch" "$tmp/jlint-ok.out"
import json, sys
data = json.loads(open(sys.argv[1]).read())
assert data["ok"] is True
assert data["summary"] == {"total": 2, "passed": 2, "failed": 0}
assert all(f["passed"] is True for f in data["files"])
PY

# Leading-dash root file and directory under the real CLI (set -euo pipefail plus the ERR trap):
# clean scripts pass, failing ones get mirrored reports whose JSON paths match.
dash_repo="$tmp/dash-repo"
mkdir -p "$dash_repo/-dir"
printf '#!/bin/bash\nprintf "dash\\n"\n' >| "$dash_repo/-n.sh"
printf '#!/bin/bash\nprintf "check\\n"\n' >| "$dash_repo/-dir/check.sh"
git -C "$dash_repo" init -q
git -C "$dash_repo" remote add origin "https://github.com/example/dash.git"
git -C "$dash_repo" add -- -n.sh -dir/check.sh
run_dash_cli() {
    local tag="$1"
    shift
    (
        cd "$dash_repo" || exit 1
        export RELEASE=0 HOME="$tmp/home" XDG_STATE_HOME="$tmp/state" AURGEN_LOG="$tmp/dash-$tag.log" AURGEN_ERROR_LOG="$tmp/dash-$tag-err.log" PATH="$json_sc:$PATH"
        "$ROOT/bin/aurgen" "$@"
    ) >|"$tmp/dash-$tag.out" 2>|"$tmp/dash-$tag.err"
}
run_dash_cli plain lint || fail "aurgen lint failed on clean leading-dash scripts" "$tmp/dash-plain.err"
run_dash_cli json --json lint || fail "aurgen --json lint failed on clean leading-dash scripts" "$tmp/dash-json.err"
for tag in plain json; do
    if grep -Eq 'dirname:|basename:|mkdir:|\[FATAL\]' "$tmp/dash-$tag.err"; then
        fail "aurgen $tag lint mishandled a leading-dash path" "$tmp/dash-$tag.err"
    fi
done
python3 - "$tmp/dash-json.out" <<'PY' || fail "--json lint leading-dash passing JSON mismatch" "$tmp/dash-json.out"
import json, sys
data = json.loads(open(sys.argv[1]).read())
assert data["ok"] is True
assert data["summary"] == {"total": 2, "passed": 2, "failed": 0}
assert sorted(f["path"] for f in data["files"]) == ["-dir/check.sh", "-n.sh"]
PY

printf '#!/bin/bash\nunused=1\nif\n' >| "$dash_repo/-n.sh"
printf '#!/bin/bash\nunused=1\nif\n' >| "$dash_repo/-dir/check.sh"
if run_dash_cli jsonfail --json lint; then
    fail "aurgen --json lint passed on failing leading-dash scripts" "$tmp/dash-jsonfail.out"
fi
if grep -Eq 'dirname:|basename:|mkdir:|\[FATAL\]' "$tmp/dash-jsonfail.err"; then
    fail "aurgen --json lint mishandled a failing leading-dash path" "$tmp/dash-jsonfail.err"
fi
python3 - "$tmp/dash-jsonfail.out" <<'PY' || fail "--json lint leading-dash failing JSON mismatch" "$tmp/dash-jsonfail.out"
import json, sys
data = json.loads(open(sys.argv[1]).read())
assert data["ok"] is False
assert data["summary"] == {"total": 2, "passed": 0, "failed": 2}
by_path = {f["path"]: f for f in data["files"]}
for path in ("-n.sh", "-dir/check.sh"):
    entry = by_path[path]
    assert entry["shellcheck_ok"] is False and entry["bashn_ok"] is False, entry
    assert entry["shellcheck_report"] == f"aur/lint/{path}.shellcheck.txt", entry
    assert entry["bashn_report"] == f"aur/lint/{path}.bashn.txt", entry
PY
for report in -n.sh.shellcheck.txt -n.sh.bashn.txt -dir/check.sh.shellcheck.txt -dir/check.sh.bashn.txt; do
    [[ -s "$dash_repo/aur/lint/$report" ]] || fail "missing leading-dash report aur/lint/$report"
done

# Empty git repo: report_dir is null, files is [], ok is true
empty_repo="$tmp/json-empty-repo"
mkdir -p "$empty_repo"
git -C "$empty_repo" init -q
git -C "$empty_repo" remote add origin "https://github.com/example/demo.git"
if ! (
    cd "$empty_repo" || exit 1
    export RELEASE=0 HOME="$tmp/home" XDG_STATE_HOME="$tmp/state" AURGEN_LOG="$tmp/jlint-empty.log" AURGEN_ERROR_LOG="$tmp/jlint-empty-err.log" PATH="$json_sc:$PATH"
    "$ROOT/bin/aurgen" --json lint
) >|"$tmp/jlint-empty.out" 2>|"$tmp/jlint-empty.err"; then
    fail "--json lint failed on empty dir" "$tmp/jlint-empty.err"
fi
python3 - "$tmp/jlint-empty.out" <<'PY' || fail "--json lint empty JSON schema mismatch" "$tmp/jlint-empty.out"
import json, sys
data = json.loads(open(sys.argv[1]).read())
assert data["ok"] is True
assert data["report_dir"] is None
assert data["summary"] == {"total": 0, "passed": 0, "failed": 0}
assert data["files"] == []
PY

# Missing shellcheck in PATH: shellcheck_available is false and shellcheck_ok is null, bash -n failure still sets ok=false
no_sc_repo="$tmp/json-nosc-repo"
mkdir -p "$no_sc_repo"
printf '#!/bin/bash\nprintf "ok\\n"\n' >| "$no_sc_repo/pass.sh"
printf '#!/bin/bash\nif\n' >| "$no_sc_repo/bad.sh"
git -C "$no_sc_repo" init -q
git -C "$no_sc_repo" remote add origin "https://github.com/example/demo.git"
git -C "$no_sc_repo" add pass.sh bad.sh
if (
    cd "$no_sc_repo" || exit 1
    export RELEASE=0 HOME="$tmp/home" XDG_STATE_HOME="$tmp/state" AURGEN_LOG="$tmp/jlint-nosc.log" AURGEN_ERROR_LOG="$tmp/jlint-nosc-err.log" PATH="$tmp/nosc"
    "$ROOT/bin/aurgen" --json lint
) >|"$tmp/jlint-nosc.out" 2>|"$tmp/jlint-nosc.err"; then
    fail "--json lint passed with bash -n syntax error" "$tmp/jlint-nosc.out"
fi
python3 - "$tmp/jlint-nosc.out" <<'PY' || fail "--json lint missing-shellcheck schema mismatch" "$tmp/jlint-nosc.out"
import json, sys
data = json.loads(open(sys.argv[1]).read())
assert data["ok"] is False
assert data["shellcheck_available"] is False
by_path = {f["path"]: f for f in data["files"]}
assert by_path["pass.sh"]["passed"] is True and by_path["pass.sh"]["shellcheck_ok"] is None
assert by_path["bad.sh"]["passed"] is False and by_path["bad.sh"]["bashn_ok"] is False
assert by_path["bad.sh"]["shellcheck_ok"] is None
assert by_path["bad.sh"]["bashn_report"] == "aur/lint/bad.sh.bashn.txt"
PY

# The install scriptlet the PKGBUILD.0 names is linted although aur/ is otherwise skipped.
sl_repo="$tmp/scriptlet-repo"
mkdir -p "$sl_repo/aur"
printf '#!/bin/bash\nprintf ok\n' >| "$sl_repo/good.sh"
printf "pkgname=demo\ninstall='demo.install'\n" >| "$sl_repo/aur/PKGBUILD.0"
printf 'post_upgrade() {\n    if true; then\n}\n' >| "$sl_repo/aur/demo.install"
if run_mode_lint "$sl_repo" "$tmp/nosc" >"$tmp/sl-bad.out" 2>"$tmp/sl-bad.err"; then
    fail "mode_lint accepted a scriptlet with a syntax error" "$tmp/sl-bad.out"
fi
grep -Fq 'demo.install' "$tmp/sl-bad.out" "$tmp/sl-bad.err" || fail "mode_lint did not name the broken scriptlet" "$tmp/sl-bad.out"
printf 'post_upgrade() {\n    printf "%%s\\n" upgraded\n}\n' >| "$sl_repo/aur/demo.install"
if ! run_mode_lint "$sl_repo" "$tmp/nosc" >"$tmp/sl-ok.out" 2>"$tmp/sl-ok.err"; then
    fail "mode_lint rejected a valid scriptlet" "$tmp/sl-ok.err"
fi

# package.install wins over a PKGBUILD.0 generated before it changed.
printf 'post_install() {\n    if true; then\n}\n' >| "$sl_repo/aur/real.install"
if (export PKG_INSTALL=real.install; run_mode_lint "$sl_repo" "$tmp/nosc") >"$tmp/sl-cfg.out" 2>"$tmp/sl-cfg.err"; then
    fail "mode_lint linted the PKGBUILD.0 scriptlet instead of package.install" "$tmp/sl-cfg.out"
fi
grep -Fq 'real.install' "$tmp/sl-cfg.out" "$tmp/sl-cfg.err" || fail "mode_lint did not name the package.install scriptlet" "$tmp/sl-cfg.out"
rm -f "$sl_repo/aur/real.install"

# After a dry run only aur/dry-run/PKGBUILD.0 names the scriptlet; lint still finds it.
dr_repo="$tmp/dryrun-scriptlet-repo"
mkdir -p "$dr_repo/aur/dry-run"
printf '#!/bin/bash\nprintf ok\n' >| "$dr_repo/good.sh"
printf "pkgname=demo\ninstall='demo.install'\n" >| "$dr_repo/aur/dry-run/PKGBUILD.0"
printf 'post_install() {\n    if true; then\n}\n' >| "$dr_repo/aur/dry-run/demo.install"
if run_mode_lint "$dr_repo" "$tmp/nosc" >"$tmp/dr-bad.out" 2>"$tmp/dr-bad.err"; then
    fail "mode_lint missed a broken scriptlet named only by aur/dry-run/PKGBUILD.0" "$tmp/dr-bad.out"
fi

# When the file package.install names is missing, mode_lint lints the generated one.
gen_sl_repo="$tmp/gen-scriptlet-repo"
mkdir -p "$gen_sl_repo/aur"
git -C "$gen_sl_repo" init -q
git -C "$gen_sl_repo" config user.email "t@example.com"
git -C "$gen_sl_repo" config user.name "t"
git -C "$gen_sl_repo" remote add origin "https://github.com/example/demo.git"
printf '#!/bin/bash\nprintf ok\n' >| "$gen_sl_repo/good.sh"
cat >| "$gen_sl_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  install: custom.install
  install_messages:
    post_install:
      - "Generated custom scriptlet"
EOF
git -C "$gen_sl_repo" add good.sh
git -C "$gen_sl_repo" commit -q -m init
(
    cd "$gen_sl_repo" || exit 1
    export LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$gen_sl_repo" AUR_DIR="$gen_sl_repo/aur" PKGNAME=demo
    export AURGEN_ERROR_LOG="$tmp/gen-sl.errlog" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >"$tmp/gen-sl.out" 2>"$tmp/gen-sl.err" || fail "gen_pkgbuild0 failed for configured custom.install fallback" "$tmp/gen-sl.err"
[[ -f "$gen_sl_repo/aur/demo.install" ]] || fail "gen_pkgbuild0 did not write aur/demo.install"
if ! (export PKG_INSTALL=custom.install; run_mode_lint "$gen_sl_repo" "$tmp/nosc") >"$tmp/gen-sl-ok.out" 2>"$tmp/gen-sl-ok.err"; then
    fail "mode_lint rejected the generated scriptlet" "$tmp/gen-sl-ok.err"
fi
grep -Fq '2 passed, 0 failed' "$tmp/gen-sl-ok.out" || fail "mode_lint skipped the generated scriptlet" "$tmp/gen-sl-ok.out"

# The CI ShellCheck step fails when tracked-file enumeration fails, skips an empty index,
# and passes a spaced filename as one argument under the workflow's declared shell settings.
# An exported source tree has no .github/workflows/shellcheck.yml (.gitattributes
# export-ignores it), so these rows run only in a repository checkout.
if [[ ! -f "$ROOT/.github/workflows/shellcheck.yml" ]]; then
    printf 'SKIP: .github/workflows/shellcheck.yml absent (exported source tree), CI ShellCheck step rows not run\n'
else
    (
        export PATH="$tmp/stub:$PATH"
        workflow_script="$tmp/workflow-step.sh"
        python3 - "$ROOT/.github/workflows/shellcheck.yml" "$workflow_script" >|"$tmp/workflow-shell.nul" 2>|"$tmp/workflow-parse.err" <<'PY' \
            || fail "could not parse ShellCheck workflow step" "$tmp/workflow-parse.err"
import re, shlex, sys

workflow_path, script_path = sys.argv[1], sys.argv[2]
with open(workflow_path, encoding="utf-8") as fh:
    lines = fh.read().splitlines()

def strip_unquoted_comment(value):
    in_single = False
    in_double = False
    escaped = False
    for idx, ch in enumerate(value):
        if escaped:
            escaped = False
            continue
        if in_double:
            if ch == "\\":
                escaped = True
            elif ch == '"':
                in_double = False
        elif in_single:
            if ch == "'":
                in_single = False
        else:
            if ch == "'":
                in_single = True
            elif ch == '"':
                in_double = True
            elif ch == "#" and (idx == 0 or value[idx - 1].isspace()):
                return value[:idx].rstrip()
    return value.rstrip()

def unquote_yaml_scalar(value):
    value = strip_unquoted_comment(value).strip()
    if re.fullmatch(r"'(?:[^']|'')*'", value):
        return value[1:-1].replace("''", "'")
    if re.fullmatch(r'"(?:[^"\\]|\\.)*"', value):
        return bytes(value[1:-1], "utf-8").decode("unicode_escape")
    return value

def read_block_scalar(src_lines, start_idx, parent_indent, header):
    chomp = "strip" if "-" in header else ("keep" if "+" in header else "clip")
    m = re.search(r"([1-9])", header)
    block_indent = (parent_indent + int(m.group(1))) if m else None

    block = []
    idx = start_idx
    while idx < len(src_lines):
        line = src_lines[idx]
        if line.strip() == "":
            block.append("")
            idx += 1
            continue
        indent = len(line) - len(line.lstrip(" "))
        if indent <= parent_indent:
            break
        if block_indent is None:
            block_indent = indent
        block.append(line[block_indent:] if len(line) >= block_indent else "")
        idx += 1

    if chomp == "strip":
        while block and block[-1] == "":
            block.pop()
        text = "\n".join(block)
    elif chomp == "keep":
        text = "\n".join(block) + ("\n" if block else "")
    else:
        while block and block[-1] == "":
            block.pop()
        text = ("\n".join(block) + "\n") if block else ""
    return text, idx

workflow_default_shell = ""
job_default_shell = ""
steps = []
current_step = None
stack = []
steps_indent = None
step_item_indent = None

i = 0
while i < len(lines):
    raw = lines[i]
    stripped = raw.lstrip(" ")
    if not stripped or stripped.startswith("#"):
        i += 1
        continue
    indent = len(raw) - len(stripped)

    while stack and stack[-1][0] >= indent:
        stack.pop()

    if steps_indent is not None and indent <= steps_indent:
        steps_indent = None
        step_item_indent = None
        current_step = None

    is_step_start = False
    if steps_indent is not None and (stripped == "-" or stripped.startswith("- ")):
        if step_item_indent is None or indent == step_item_indent:
            step_item_indent = indent
            current_step = {}
            steps.append(current_step)
            is_step_start = True
            if stripped == "-":
                i += 1
                continue
            rest = stripped[2:].lstrip(" ")
            indent = indent + (len(stripped) - len(rest))
            stripped = rest
            while stack and stack[-1][0] >= indent:
                stack.pop()

    m = re.match(r"^([A-Za-z0-9_-]+)\s*:(?:\s+(.*))?$", stripped)
    if not m:
        i += 1
        continue
    key, val = m.group(1), m.group(2)

    if val is None or strip_unquoted_comment(val).strip() == "":
        stack.append((indent, key))
        path = [k for _, k in stack]
        if path == ["jobs", "shellcheck", "steps"]:
            steps_indent = indent
            step_item_indent = None
            current_step = None
        i += 1
        continue

    val_clean = strip_unquoted_comment(val).strip()
    block_header = ""
    if re.match(r"^[|>](?:[+-][1-9]?|[1-9][+-]?)?$", val_clean):
        block_header = val_clean
        parent_for_block = step_item_indent if is_step_start else indent
        scalar, i = read_block_scalar(lines, i + 1, parent_for_block, val_clean)
    else:
        scalar = unquote_yaml_scalar(val)
        i += 1

    path = [k for _, k in stack] + [key]
    if current_step is not None and stack and stack[-1] == (steps_indent, "steps"):
        if key in ("name", "shell", "run", "uses"):
            if key in ("shell", "run") and block_header and not block_header.startswith("|"):
                raise SystemExit(f"unsupported YAML block scalar style for {key}: {block_header}")
            current_step[key] = scalar
    elif path == ["defaults", "run", "shell"]:
        if block_header and not block_header.startswith("|"):
            raise SystemExit(f"unsupported YAML block scalar style for shell: {block_header}")
        workflow_default_shell = scalar
    elif path == ["jobs", "shellcheck", "defaults", "run", "shell"]:
        if block_header and not block_header.startswith("|"):
            raise SystemExit(f"unsupported YAML block scalar style for shell: {block_header}")
        job_default_shell = scalar

matches = [s for s in steps if "git ls-files" in s.get("run", "")]
if len(matches) != 1:
    raise SystemExit(f"expected 1 ShellCheck git ls-files step, found {len(matches)}")
step = matches[0]
run_script = step["run"]
if not run_script.endswith("\n"):
    run_script += "\n"
with open(script_path, "w", encoding="utf-8") as fh:
    fh.write(run_script)

declared_shell = step.get("shell") or job_default_shell or workflow_default_shell
if not declared_shell:
    # GitHub Actions Linux default when shell is omitted: bash -e {0} (without pipefail).
    argv = ["bash", "-e", script_path]
elif declared_shell == "bash":
    # GitHub Actions built-in shell: bash runs bash --noprofile --norc -eo pipefail {0}.
    argv = ["bash", "--noprofile", "--norc", "-eo", "pipefail", script_path]
elif declared_shell == "sh":
    argv = ["sh", "-e", script_path]
elif "{0}" in declared_shell:
    argv = [script_path if tok == "{0}" else tok.replace("{0}", script_path) for tok in shlex.split(declared_shell)]
else:
    raise SystemExit(f"unsupported workflow shell declaration: {declared_shell!r}")

sys.stdout.write("\0".join(argv) + "\0")
PY
        mapfile -d '' -t workflow_shell < "$tmp/workflow-shell.nul"
        (( ${#workflow_shell[@]} > 0 )) || fail "ShellCheck workflow step command was empty"
        [[ -s "$workflow_script" ]] || fail "ShellCheck workflow step script was empty"

        cat >| "$tmp/stub/shellcheck" <<'EOF'
#!/bin/bash
printf '%s\n' "$#" "$@"
EOF
        chmod +x "$tmp/stub/shellcheck"

        cd "$empty_repo" || exit 1
        export GIT_INDEX_FILE="$tmp/workflow-index"
        args="$(env -u SHELLOPTS -u BASHOPTS -u BASH_ENV -u ENV "${workflow_shell[@]}")" \
            || fail "ShellCheck workflow failed on an empty index"
        [[ -z "$args" ]] || fail "ShellCheck workflow invoked shellcheck on an empty index"

        printf '#!/bin/bash\n' >| 'two words.sh'
        git add -- 'two words.sh' || fail "could not stage the spaced filename"
        args="$(env -u SHELLOPTS -u BASHOPTS -u BASH_ENV -u ENV "${workflow_shell[@]}")" \
            || fail "ShellCheck workflow failed on the spaced filename"
        [[ "$args" == $'2\n--\ntwo words.sh' ]] || fail "unexpected ShellCheck arguments [$args]"

        no_git="$tmp/not-a-git-repo"
        mkdir -p "$no_git"
        if (
            cd "$no_git" || exit 1
            unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE
            export GIT_CEILING_DIRECTORIES="$tmp"
            env -u SHELLOPTS -u BASHOPTS -u BASH_ENV -u ENV "${workflow_shell[@]}"
        ) >|"$tmp/workflow-fail.out" 2>|"$tmp/workflow-fail.err"; then
            fail "ShellCheck workflow passed when git ls-files failed" "$tmp/workflow-fail.err"
        fi
        [[ ! -s "$tmp/workflow-fail.out" ]] || fail "ShellCheck workflow invoked shellcheck after git ls-files failed" "$tmp/workflow-fail.out"
    ) || exit 1
fi
