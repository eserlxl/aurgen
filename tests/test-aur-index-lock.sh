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

# Deploy and push refuse an unfinished operation and leave HEAD, the index, the operation state
# and origin's master as they were. Expects <op> in progress in the clone.
# Print the checksums of the clone's operation state files.
operation_state() {
    local name
    for name in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD sequencer; do
        if [[ -e "$clone/.git/$name" ]]; then find "$clone/.git/$name" -type f -exec cksum {} +; fi
    done | sort
}
# Usage: expect_operation_refused <op> <label>
expect_operation_refused() {
    local op="$1" label="$2" head index state
    head="$(git -C "$clone" rev-parse HEAD)"
    index="$(cksum < "$clone/.git/index")"
    state="$(operation_state)"
    [[ -n "$state" ]] || fail "$label: test setup left no operation state"
    if ( AUR_GIT_USER_NAME=t AUR_GIT_USER_EMAIL=t@example.com deploy_to_aur demo ) >"$tmp/$label.dep.out" 2>"$tmp/$label.dep.err"; then
        fail "$label: deploy ran with a $op in progress"
    fi
    grep -Fq "has a $op in progress; run git -C $clone $op --abort" "$tmp/$label.dep.err" || fail "$label: deploy did not report the $op" "$tmp/$label.dep.err"
    for dry_run in 1 0; do
        if ( push_to_aur demo ) >"$tmp/$label.push.out" 2>"$tmp/$label.push.err"; then
            fail "$label: push ran with a $op in progress (dry_run=$dry_run)"
        fi
        grep -Fq "has a $op in progress; run git -C $clone $op --abort" "$tmp/$label.push.err" || fail "$label: push did not report the $op (dry_run=$dry_run)" "$tmp/$label.push.err"
        if ( pull_from_aur demo ) >"$tmp/$label.pull.out" 2>"$tmp/$label.pull.err"; then
            fail "$label: pull ran with a $op in progress (dry_run=$dry_run)"
        fi
        grep -Fq "has a $op in progress; run git -C $clone $op --abort" "$tmp/$label.pull.err" || fail "$label: pull did not report the $op (dry_run=$dry_run)" "$tmp/$label.pull.err"
    done
    [[ "$(git -C "$clone" rev-parse HEAD)" == "$head" ]] || fail "$label: HEAD moved"
    [[ "$(cksum < "$clone/.git/index")" == "$index" ]] || fail "$label: the index changed"
    [[ "$(operation_state)" == "$state" ]] || fail "$label: the $op state changed"
    [[ "$(aur_clone_operation "$clone")" == "$op" ]] || fail "$label: the $op is no longer in progress"
    [[ "$(git -C "$upstream" rev-parse master)" == "$published" ]] || fail "$label: origin's master moved"
}

# A rebase stopped at an edit leaves a clean status while HEAD names an unpublished intermediate
# commit, which the porcelain check alone does not see.
gitc commit -q --allow-empty -m tail
tip="$(git -C "$clone" rev-parse HEAD)"
GIT_SEQUENCE_EDITOR="sed -i 1s/^pick/edit/" gitc rebase -q -i "$published" >/dev/null 2>&1 || fail "test setup: the interactive rebase failed"
[[ -z "$(git -C "$clone" status --porcelain --untracked-files=no)" ]] || fail "test setup: the stopped rebase is not clean"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$(git -C "$clone" rev-parse "$tip~1")" ]] || fail "test setup: the rebase did not stop at the intermediate commit"
expect_operation_refused rebase rebase-edit
# An independent linked worktree with its own paused rebase does not block the main clone.
gitc rebase --abort
[[ "$(git -C "$clone" rev-parse HEAD)" == "$tip" ]] || fail "test setup: the rebase abort did not restore master"
GIT_SEQUENCE_EDITOR="sed -i 1s/^pick/edit/" git -C "$tmp/linked" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false \
    rebase -q -i "$published" >/dev/null 2>&1 || fail "test setup: the linked worktree's rebase failed"
[[ "$(aur_clone_operation "$tmp/linked")" == rebase ]] || fail "test setup: the linked worktree has no rebase in progress"
# Aborting restores normal behavior: the push preview reports the pending commits.
( dry_run=1 push_to_aur demo ) >"$tmp/resumed.out" 2>"$tmp/resumed.err" || fail "push preview failed after the abort" "$tmp/resumed.err"
grep -Fq 'Would push 2 commit(s)' "$tmp/resumed.out" || fail "push preview after the abort did not report the commits" "$tmp/resumed.out"
git -C "$tmp/linked" rebase --abort

# Merges, cherry-picks, reverts and am sessions are refused the same way.
if gitc merge -q side >/dev/null 2>&1; then fail "test setup: the merge should conflict"; fi
expect_operation_refused merge merge
gitc merge --abort
if gitc cherry-pick side >/dev/null 2>&1; then fail "test setup: the cherry-pick should conflict"; fi
expect_operation_refused cherry-pick cherry-pick
gitc cherry-pick --abort
gitc format-patch -q -1 -o "$tmp/patches" side >/dev/null
if gitc am -q "$tmp/patches"/*.patch >/dev/null 2>&1; then fail "test setup: the am should conflict"; fi
expect_operation_refused am am
gitc am --abort
printf 'pkgname=demo\n# later\n' > "$clone/PKGBUILD"
gitc commit -q -am later
if gitc revert --no-edit HEAD~2 >/dev/null 2>&1; then fail "test setup: the revert should conflict"; fi
expect_operation_refused revert revert
gitc revert --abort

# A multi-commit cherry-pick or revert whose conflict resolution was committed by hand has no
# CHERRY_PICK_HEAD or REVERT_HEAD and a clean status, yet the sequencer still holds commits.
# Usage: expect_sequence_refused <op> <label>
expect_sequence_refused() {
    local op="$1" label="$2" name
    [[ -z "$(git -C "$clone" status --porcelain --untracked-files=no)" ]] || fail "$label: test setup left a dirty clone"
    for name in CHERRY_PICK_HEAD REVERT_HEAD; do
        [[ ! -e "$clone/.git/$name" ]] || fail "$label: test setup left $name"
    done
    [[ -s "$clone/.git/sequencer/todo" ]] || fail "$label: test setup left no sequencer todo"
    [[ "$(aur_clone_operation "$clone")" == "$op" ]] || fail "$label: aur_clone_operation did not report the $op"
    if name="$(aur_clone_operation "$tmp/linked")"; then fail "$label: a linked worktree reported the main worktree's $name"; fi
    status_of "$label"
    grep -Fq "Operation: $op in progress; run git -C $clone $op --abort" "$tmp/$label.out" || fail "$label: aur-status did not report the $op" "$tmp/$label.out"
    [[ "$(json_op "$label")" == "$op" ]] || fail "$label: --json git_operation is not $op" "$tmp/$label.json"
    expect_operation_refused "$op" "$label"
}
gitc checkout -q -b seq side
printf 'extra\n' > "$clone/extra"
gitc add extra
gitc commit -q -m extra
gitc checkout -q master
if gitc cherry-pick side seq >/dev/null 2>&1; then fail "test setup: the cherry-pick sequence should conflict"; fi
printf 'pkgname=demo\n# picked\n' > "$clone/PKGBUILD"
gitc add PKGBUILD
gitc commit -q --no-edit
expect_sequence_refused cherry-pick cherry-pick-sequence
gitc cherry-pick --continue >/dev/null 2>&1 || fail "test setup: the cherry-pick sequence did not complete"
[[ -f "$clone/extra" ]] || fail "test setup: the cherry-pick sequence did not pick the last commit"
if op="$(aur_clone_operation "$clone")"; then fail "a completed cherry-pick sequence still reported $op"; fi
master_commit="$(git -C "$clone" log --format=%H --grep='^master$' -1)"
if gitc revert --no-edit "$master_commit" HEAD >/dev/null 2>&1; then fail "test setup: the revert sequence should conflict"; fi
printf 'pkgname=demo\n# reverted\n' > "$clone/PKGBUILD"
gitc add PKGBUILD
gitc commit -q --no-edit
expect_sequence_refused revert revert-sequence
gitc revert --continue >/dev/null 2>&1 || fail "test setup: the revert sequence did not complete"
[[ ! -e "$clone/extra" ]] || fail "test setup: the revert sequence did not revert the last commit"

# Completing the operations leaves a clone that deploys and pushes again.
if op="$(aur_clone_operation "$clone")"; then fail "an aborted operation still reported $op"; fi

# Finding 5: deploy, preflight and push refuse a detached HEAD without moving it.
detached_head="$(git -C "$clone" rev-parse HEAD)"
gitc checkout -q --detach HEAD
if ( AUR_GIT_USER_NAME=t AUR_GIT_USER_EMAIL=t@example.com deploy_to_aur demo ) >"$tmp/detached.dep.out" 2>"$tmp/detached.dep.err"; then
    fail "deploy ran on a detached HEAD"
fi
grep -Fq "has a detached HEAD; check out its branch first: git -C $clone switch master" "$tmp/detached.dep.err" \
    || fail "deploy did not report detached HEAD" "$tmp/detached.dep.err"
if ( aur_deploy_preflight demo "$PKGBUILD" ) >"$tmp/detached.pre.out" 2>"$tmp/detached.pre.err"; then
    fail "aur_deploy_preflight passed on a detached HEAD"
fi
grep -Fq "has a detached HEAD" "$tmp/detached.pre.err" || fail "preflight did not report detached HEAD" "$tmp/detached.pre.err"
for dry_run in 1 0; do
    if ( push_to_aur demo ) >"$tmp/detached.push.out" 2>"$tmp/detached.push.err"; then
        fail "push ran on a detached HEAD (dry_run=$dry_run)"
    fi
    grep -Fq "has a detached HEAD" "$tmp/detached.push.err" || fail "push did not report detached HEAD (dry_run=$dry_run)" "$tmp/detached.push.err"
done
[[ "$(git -C "$clone" rev-parse HEAD)" == "$detached_head" ]] || fail "detached HEAD check moved HEAD"
gitc checkout -q master

( AUR_GIT_USER_NAME=t AUR_GIT_USER_EMAIL=t@example.com AUR_COMMIT_MESSAGE='Update to {version}' deploy_to_aur demo ) >"$tmp/deploy-ok.out" 2>"$tmp/deploy-ok.err" \
    || fail "deploy failed on an idle clone" "$tmp/deploy-ok.err"
( push_to_aur demo ) >"$tmp/push-ok.out" 2>"$tmp/push-ok.err" || fail "push failed on an idle clone" "$tmp/push-ok.err"
[[ "$(git -C "$upstream" rev-parse master)" == "$(git -C "$clone" rev-parse HEAD)" ]] || fail "push did not publish the clone's HEAD"

echo "PASS test-aur-index-lock.sh"
