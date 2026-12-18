#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Deploy, rollback and pending pushes report the same leftover index.lock.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d)" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

fail() {
    echo "$1"
    [[ -n "${2:-}" && -f "$2" ]] && cat "$2"
    exit 1
}

export color_enabled=0 AURGEN_ERROR_LOG="$tmp/err.log" AURGEN_LOG="$tmp/out.log"
export HOME="$tmp/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null dry_run=0
export XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
export GIT_ALLOW_PROTOCOL=file GIT_TERMINAL_PROMPT=0
export SILVER="" RESET="" YELLOW="" GREEN="" RED="" CYAN=""
mkdir -p "$HOME" "$tmp/proj"
export PKGBUILD="$tmp/proj/PKGBUILD" SRCINFO="$tmp/proj/.SRCINFO" AUR_DIR="$tmp/proj"
printf 'pkgname=demo\npkgver=1.0.0\npkgrel=1\n' > "$PKGBUILD"
printf 'pkgbase = demo\n\tpkgver = 1.0.0\n\tpkgrel = 1\npkgname = demo\n' > "$SRCINFO"
# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/aur-integration.sh
source "$ROOT/lib/aur-integration.sh"
export AUR_REPO_DIR="$tmp/aur" AUR_AUTO_PUSH=false AUR_VALIDATE_BEFORE_PUSH=false

upstream="$tmp/upstream.git"
clone="$AUR_REPO_DIR/demo"
git init -q --bare -b master "$upstream"
git clone -q "$upstream" "$clone" 2>/dev/null
printf 'pkgname=demo\n' > "$clone/PKGBUILD"
git -C "$clone" add PKGBUILD
git -C "$clone" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
git -C "$clone" push -q -u origin master
# Pushes go only to the AUR: its SSH URL is served from the local bare repository.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/aur-ssh" <<'EOF'
#!/bin/bash
cmd="${*: -1}"
case "$cmd" in
    "git-receive-pack '/demo.git'"|"git-upload-pack '/demo.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
esac
exit 1
EOF
chmod +x "$tmp/bin/aur-ssh"
unset GIT_SSH_COMMAND
export GIT_SSH="$tmp/bin/aur-ssh" GIT_SSH_VARIANT=simple GIT_ALLOW_PROTOCOL=file:ssh AUR_FAKE_REMOTE="$upstream"
git -C "$clone" remote set-url origin "ssh://aur@aur.archlinux.org/demo.git"
published="$(git -C "$upstream" rev-parse master)"
git -C "$clone" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m pending
before="$(git -C "$clone" rev-parse HEAD)"

: > "$clone/.git/index.lock"
if ( rollback_aur_repo demo ) >"$tmp/rb.out" 2>"$tmp/rb.err"; then
    fail "rollback ran with a leftover index.lock"
fi
grep -Fq "leftover $clone/.git/index.lock" "$tmp/rb.err" || fail "rollback did not name the leftover index.lock" "$tmp/rb.err"
if ( deploy_to_aur demo ) >"$tmp/dep.out" 2>"$tmp/dep.err"; then
    fail "deploy ran with a leftover index.lock"
fi
grep -Fq "leftover $clone/.git/index.lock" "$tmp/dep.err" || fail "deploy did not name the leftover index.lock" "$tmp/dep.err"
for dry_run in 1 0; do
    if ( push_to_aur demo skip_reason ) >"$tmp/push.out" 2>"$tmp/push.err"; then
        fail "pending push accepted a leftover index.lock (dry_run=$dry_run)"
    fi
    cmp -s "$tmp/rb.err" "$tmp/push.err" || fail "push gave a different lock diagnostic (dry_run=$dry_run)" "$tmp/push.err"
done
[[ -f "$clone/.git/index.lock" ]] || fail "push removed the index.lock"
[[ "$(git -C "$upstream" rev-parse master)" == "$published" ]] || fail "a locked push reached origin"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$before" ]] || fail "a locked clone was changed"
[[ "$(cat "$clone/PKGBUILD")" == "pkgname=demo" ]] || fail "a locked clone's PKGBUILD was overwritten"

# Once unlocked, a direct push preview reports the pending commit and rollback removes it.
rm -f "$clone/.git/index.lock"
( dry_run=1 push_to_aur demo ) >"$tmp/direct.out" 2>"$tmp/direct.err" || fail "unlocked push preview failed" "$tmp/direct.err"
grep -Fq 'Would push 1 commit(s)' "$tmp/direct.out" || fail "direct push preview did not report the commit" "$tmp/direct.out"
[[ "$(git -C "$upstream" rev-parse master)" == "$published" ]] || fail "direct preview pushed to origin"
( rollback_aur_repo demo ) >"$tmp/rb2.out" 2>"$tmp/rb2.err" || fail "rollback failed on an unlocked clone" "$tmp/rb2.err"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$published" ]] || fail "rollback left the pending commit"

# A conflicted merge or rebase is reported with git's own --abort, without changing the exit code.
_aur_st_fetch_web() { :; }
_aur_st_fetch_github() { :; }
gitc() { git -C "$clone" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false "$@"; }
# Sets status_rc; text and --json must agree on it.
status_of() {
    local json_rc=0
    status_rc=0
    ( get_aur_status demo ) >"$tmp/$1.out" 2>"$tmp/$1.err" || status_rc=$?
    ( AURGEN_JSON=1 get_aur_status demo ) >"$tmp/$1.json" 2>>"$tmp/$1.err" || json_rc=$?
    (( status_rc == json_rc )) || fail "$1: text and --json exit codes differ: $status_rc vs $json_rc" "$tmp/$1.err"
}
# jq is an aurgen dependency; a minimal packaging install may lack python3.
json_op() {
    jq -r 'if has("git_operation") then .git_operation // "null" else "missing" end' "$tmp/$1.json"
}
if op="$(aur_clone_operation "$clone")"; then
    fail "a clean clone reported operation $op"
fi
status_of clean
if grep -Fq 'Operation:' "$tmp/clean.out"; then fail "a clean clone printed an Operation line" "$tmp/clean.out"; fi
[[ "$(json_op clean)" == null ]] || fail "a clean clone's git_operation is not null" "$tmp/clean.json"

gitc checkout -q -b side
printf 'pkgname=demo\n# side\n' > "$clone/PKGBUILD"
gitc commit -q -am side
gitc checkout -q master
printf 'pkgname=demo\n# master\n' > "$clone/PKGBUILD"
gitc commit -q -am master
if gitc merge -q side >/dev/null 2>&1; then fail "test setup: the merge should conflict"; fi
[[ "$(aur_clone_operation "$clone")" == merge ]] || fail "aur_clone_operation did not report the merge"
status_of merge
merge_rc="$status_rc"
grep -Fq "Operation: merge in progress; run git -C $clone merge --abort" "$tmp/merge.out" || fail "aur-status did not report the merge" "$tmp/merge.out"
[[ "$(json_op merge)" == merge ]] || fail "--json git_operation is not merge" "$tmp/merge.json"
# The same clone without the merge state gives the same exit code and output.
merge_head="$clone/$(git -C "$clone" rev-parse --git-path MERGE_HEAD)"
mv "$merge_head" "$tmp/MERGE_HEAD"
status_of hidden
hidden_rc="$status_rc"
mv "$tmp/MERGE_HEAD" "$merge_head"
(( merge_rc == hidden_rc )) || fail "the merge changed the aur-status exit code: $merge_rc vs $hidden_rc"
diff <(grep -v '^Operation:' "$tmp/merge.out") "$tmp/hidden.out" >/dev/null || fail "the merge changed other aur-status lines" "$tmp/merge.out"
# git-path resolves per worktree: a linked worktree of the clone has no merge in progress.
git -C "$clone" worktree add -q --detach "$tmp/linked" side
if op="$(aur_clone_operation "$tmp/linked")"; then fail "a linked worktree reported the main worktree's $op"; fi
gitc merge --abort

if gitc rebase -q side >/dev/null 2>&1; then fail "test setup: the rebase should stop"; fi
[[ "$(aur_clone_operation "$clone")" == rebase ]] || fail "aur_clone_operation did not report the rebase"
status_of rebase
grep -Fq "Operation: rebase in progress; run git -C $clone rebase --abort" "$tmp/rebase.out" || fail "aur-status did not report the rebase" "$tmp/rebase.out"
[[ "$(json_op rebase)" == rebase ]] || fail "--json git_operation is not rebase" "$tmp/rebase.json"
gitc rebase --abort
if op="$(aur_clone_operation "$clone")"; then fail "an aborted rebase still reported $op"; fi

echo "PASS test-aur-index-lock.sh"
