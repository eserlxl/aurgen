#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aur-pull fast-forwards a behind AUR clone to origin's master, leaves a current or ahead clone
# alone, refuses diverged, dirty, locked, mid-operation, detached and missing clones without
# changing them, previews without writing to the clone, and emits one JSON document on --json.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
# An empty tmp would point every fixture path, such as $tmp/bin/ssh, at the root.
tmp="$(mktemp -d)" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT

fail() {
    echo "$1"
    [[ -n "${2:-}" && -f "$2" ]] && cat "$2"
    exit 1
}

command -v jq >/dev/null 2>&1 || fail "jq is required to check the aur-pull JSON document"

unset RELEASE AURGEN_LIB_DIR AURGEN_AUR_PACKAGE AURGEN_JSON AURGEN_CONFIG_FILE
export color_enabled=0 AURGEN_ERROR_LOG="$tmp/err.log" AURGEN_LOG="$tmp/out.log" LIB_INSTALL_DIR="$ROOT/lib"
export HOME="$tmp/home" dry_run=0 PKGNAME=demo
export XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
export SILVER="" RESET="" YELLOW="" GREEN="" RED="" CYAN=""
mkdir -p "$HOME" "$tmp/proj/aur"
export AUR_DIR="$tmp/proj/aur" SRCINFO="$tmp/proj/aur/.SRCINFO"
printf 'pkgbase = demo\n\tpkgver = 1.0.0\n\tpkgrel = 1\npkgname = demo\n' > "$SRCINFO"
write_config() {
    printf 'aur_integration:\n  aur_repo_dir: %s\n' "$tmp/aur" > "$AUR_DIR/aurgen.install.yaml"
    if [[ -n "${1:-}" ]]; then
        printf '  ssh_key: %s\n' "$1" >> "$AUR_DIR/aurgen.install.yaml"
    fi
}
write_config
# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/config.sh
source "$ROOT/lib/config.sh"
# shellcheck source=../lib/modes/aur-deploy.sh
source "$ROOT/lib/modes/aur-deploy.sh"

# The AUR SSH URLs are served from local bare repositories by an ssh on PATH, which also
# receives the core.sshCommand an ssh_key adds. Every call is logged. ssh -G resolves the
# host alias aur-alias to the AUR host and every other host to itself, as an empty ssh_config does.
upstream="$tmp/upstream.git"
upstream_git="$tmp/upstream-git.git"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/ssh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$SSH_LOG"
if [[ "${1:-}" == -G ]]; then
    host="${*: -1}"
    host="${host#*@}"
    [[ "$host" == aur-alias ]] && host=aur.archlinux.org
    printf 'hostname %s\n' "$host"
    exit 0
fi
cmd="${*: -1}"
case "$cmd" in
    "git-upload-pack '/demo.git'"|"git-receive-pack '/demo.git'"|"git-upload-pack 'demo.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
    "git-upload-pack '/demo-git.git'"|"git-receive-pack '/demo-git.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE_GIT" ;;
esac
exit 1
EOF
chmod +x "$tmp/bin/ssh"
unset GIT_SSH GIT_SSH_COMMAND GIT_SSH_VARIANT
export PATH="$tmp/bin:$PATH" SSH_LOG="$tmp/ssh.log" GIT_ALLOW_PROTOCOL=file:ssh GIT_TERMINAL_PROMPT=0
export AUR_FAKE_REMOTE="$upstream" AUR_FAKE_REMOTE_GIT="$upstream_git"

commit_in() {
    git -C "$1" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m "$2"
}

# A co-maintainer's checkout publishes straight to the bare repository.
other_commit() {
    printf '%s\n' "$2" >> "$1/PKGBUILD"
    git -C "$1" add PKGBUILD && commit_in "$1" "$2" && git -C "$1" push -q origin HEAD:master
}

clone_state() {
    git -C "$clone" show-ref
    git -C "$clone" symbolic-ref -q HEAD || git -C "$clone" rev-parse HEAD
    sha256sum "$clone/.git/index"
    if [[ -e "$clone/.git/FETCH_HEAD" ]]; then
        sha256sum "$clone/.git/FETCH_HEAD"
    fi
}

# Freeze the clean file's cached timestamp so a refreshing git status would show in the index.
freeze_index() {
    touch -d '2001-01-01 UTC' "$clone/PKGBUILD"
}

env_dry_run_pull() {
    dry_run=1 mode_aur_pull
}

expect_refused() {
    local name="$1" message="$2" before_state
    shift 2
    before_state=$(clone_state)
    if ( "$@" ) >"$tmp/$name.out" 2>"$tmp/$name.err"; then
        fail "aur-pull accepted $name" "$tmp/$name.out"
    fi
    grep -Fq -- "$message" "$tmp/$name.err" || fail "aur-pull did not explain $name" "$tmp/$name.err"
    [[ "$(clone_state)" == "$before_state" ]] || fail "aur-pull changed the clone while refusing $name"
}

git init -q --bare -b master "$upstream"
git init -q --bare -b master "$upstream_git"
other="$tmp/other"
git clone -q "$upstream" "$other" 2>/dev/null
other_commit "$other" "pkgname=demo"
clone="$tmp/aur/demo"
mkdir -p "$tmp/aur"
git clone -q "$upstream" "$clone" 2>/dev/null
git -C "$clone" remote set-url origin "ssh://aur@aur.archlinux.org/demo.git"

# 1. A clone that matches origin is already up to date.
( mode_aur_pull ) >"$tmp/current.out" 2>"$tmp/current.err" || fail "aur-pull failed on a current clone" "$tmp/current.err"
grep -Fq "is up to date with origin's master" "$tmp/current.out" || fail "a current clone was not reported up to date" "$tmp/current.out"
[[ -s "$SSH_LOG" ]] || fail "aur-pull did not query origin over the AUR SSH URL"
if grep -Fq -- '-i ' "$SSH_LOG"; then
    fail "aur-pull passed an identity without ssh_key" "$SSH_LOG"
fi

# 2. Commits a co-maintainer pushed: the preview cannot fetch them, the real run does.
other_commit "$other" "# co-maintainer 1"
other_commit "$other" "# co-maintainer 2"
remote_tip=$(git -C "$upstream" rev-parse master)
local_before=$(git -C "$clone" rev-parse HEAD)
freeze_index
state=$(clone_state)
( dry_run=1 mode_aur_pull ) >"$tmp/unfetched.out" 2>"$tmp/unfetched.err" || fail "preview refused a behind clone" "$tmp/unfetched.err"
grep -Fq "(dry run) Would fetch origin's master ${remote_tip:0:12}" "$tmp/unfetched.out" || fail "preview did not name the unfetched tip" "$tmp/unfetched.out"
[[ "$(clone_state)" == "$state" ]] || fail "preview changed refs, FETCH_HEAD or the index"
( AURGEN_JSON=1 dry_run=1 mode_aur_pull ) >"$tmp/unfetched.json" 2>"$tmp/unfetched-json.err" || fail "JSON preview failed" "$tmp/unfetched-json.err"
[[ "$(wc -l < "$tmp/unfetched.json")" == 1 ]] || fail "JSON preview did not print one line" "$tmp/unfetched.json"
jq -e --arg h "$local_before" '.package == "demo" and .previous_commit == $h and .commit == $h and .updated == false and (has("pulled_commits") and .pulled_commits == null) and .dry_run == true and .before == $h and .after == $h and (has("commits") and .commits == null)' \
    "$tmp/unfetched.json" >/dev/null || fail "JSON preview document is wrong" "$tmp/unfetched.json"
grep -Fq 'Would fetch' "$tmp/unfetched-json.err" || fail "JSON preview diagnostics did not go to stderr" "$tmp/unfetched-json.err"
[[ "$(clone_state)" == "$state" ]] || fail "JSON preview changed the clone"

( AURGEN_JSON=1 mode_aur_pull ) >"$tmp/pull.json" 2>"$tmp/pull.err" || fail "aur-pull failed on a behind clone" "$tmp/pull.err"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$remote_tip" ]] || fail "aur-pull did not fast-forward HEAD" "$tmp/pull.err"
[[ "$(git -C "$clone" rev-parse refs/remotes/origin/master)" == "$remote_tip" ]] || fail "aur-pull did not refresh origin/master"
grep -Fq '# co-maintainer 2' "$clone/PKGBUILD" || fail "aur-pull did not update the worktree"
[[ -z "$(git -C "$clone" status --porcelain)" ]] || fail "aur-pull left the clone dirty"
[[ "$(wc -l < "$tmp/pull.json")" == 1 ]] || fail "aur-pull --json did not print one line" "$tmp/pull.json"
jq -e --arg b "$local_before" --arg a "$remote_tip" '.package == "demo" and .previous_commit == $b and .commit == $a and .updated == true and .pulled_commits == 2 and .dry_run == false and .before == $b and .after == $a and .commits == 2' \
    "$tmp/pull.json" >/dev/null || fail "aur-pull JSON document is wrong" "$tmp/pull.json"
grep -Fq 'Fast-forwarded' "$tmp/pull.err" || fail "aur-pull --json did not report the fast-forward on stderr" "$tmp/pull.err"
[[ -e "$tmp/aur/.aurgen-locks/demo" ]] || fail "aur-pull did not take the per-package clone lock"

# A held clone lock stops a real pull.
other_commit "$other" "# co-maintainer 3"
(
    exec {held_fd}>>"$tmp/aur/.aurgen-locks/demo" || exit 1
    flock -n "$held_fd" || exit 1
    expect_refused locked "is locked by another operation" mode_aur_pull
) || exit 1

# 3. A tip the clone already holds is previewed with its commit count.
git -C "$clone" fetch -q origin
remote_tip=$(git -C "$upstream" rev-parse master)
freeze_index
state=$(clone_state)
( dry_run=1 mode_aur_pull ) >"$tmp/known.out" 2>"$tmp/known.err" || fail "preview refused a fetched behind clone" "$tmp/known.err"
grep -Fq "(dry run) Would fast-forward $clone by 1 commit(s)" "$tmp/known.out" || fail "preview did not count the fetched commits" "$tmp/known.out"
[[ "$(clone_state)" == "$state" ]] || fail "counted preview changed the clone"

# 4. Clones aur-pull refuses before it fetches, all still behind origin.
printf '# dirty\n' >> "$clone/PKGBUILD"
expect_refused dirty "has uncommitted changes" mode_aur_pull
git -C "$clone" show HEAD:PKGBUILD > "$clone/PKGBUILD"

: > "$clone/.git/index.lock"
expect_refused index-lock "leftover $clone/.git/index.lock" mode_aur_pull
expect_refused index-lock-preview "leftover $clone/.git/index.lock" env_dry_run_pull
rm -f "$clone/.git/index.lock"

git -C "$clone" rev-parse HEAD > "$clone/.git/MERGE_HEAD"
expect_refused merge "has a merge in progress" mode_aur_pull
grep -Fq "git -C $clone merge --abort" "$tmp/merge.err" || fail "the merge refusal did not name the abort" "$tmp/merge.err"
rm -f "$clone/.git/MERGE_HEAD"
mkdir "$clone/.git/rebase-merge"
expect_refused rebase "has a rebase in progress" mode_aur_pull
rmdir "$clone/.git/rebase-merge"

git -C "$clone" update-ref --no-deref HEAD "$(git -C "$clone" rev-parse HEAD)"
expect_refused detached "has a detached HEAD" mode_aur_pull
git -C "$clone" symbolic-ref HEAD refs/heads/master

mv "$clone" "$tmp/aside"
if ( mode_aur_pull ) >"$tmp/missing.out" 2>"$tmp/missing.err"; then
    fail "aur-pull accepted a missing clone"
fi
grep -Fq "AUR clone does not exist: $clone; run aurgen aur-init first" "$tmp/missing.err" || fail "a missing clone was not reported" "$tmp/missing.err"
missing_config="$tmp/missing config.yaml"
cp "$AUR_DIR/aurgen.install.yaml" "$missing_config"
if ( AURGEN_CONFIG_FILE="$missing_config" mode_aur_pull ) >"$tmp/missing-c.out" 2>"$tmp/missing-c.err"; then
    fail "aur-pull -c accepted a missing clone"
fi
grep -Fq "run aurgen -c $(printf '%q' "$missing_config") aur-init first" "$tmp/missing-c.err" || fail "the missing-clone error dropped -c" "$tmp/missing-c.err"
# aur-init takes its package from aur/.SRCINFO (demo), so a missing demo-git clone needs
# demo-git generated first; a bare aur-init would target the demo clone instead.
[[ ! -e "$tmp/aur/demo-git" ]] || fail "the demo-git clone exists before the missing-sibling check"
# A preview takes no lock, so no demo-git lock is left for section 8 to find.
if ( AURGEN_AUR_PACKAGE=demo-git dry_run=1 mode_aur_pull ) >"$tmp/missing-git.out" 2>"$tmp/missing-git.err"; then
    fail "aur-pull --package demo-git accepted a missing clone"
fi
grep -Fq "AUR clone does not exist: $tmp/aur/demo-git;" "$tmp/missing-git.err" || fail "a missing demo-git clone was not reported" "$tmp/missing-git.err"
! grep -Fq "aur-init first" "$tmp/missing-git.err" || fail "a missing demo-git clone suggested an aur-init that targets demo" "$tmp/missing-git.err"
grep -Fq "run aurgen git to generate demo-git first, then aurgen aur-init" "$tmp/missing-git.err" || fail "a missing demo-git clone did not name generating demo-git first" "$tmp/missing-git.err"
if ( AURGEN_CONFIG_FILE="$missing_config" AURGEN_AUR_PACKAGE=demo-git dry_run=1 mode_aur_pull ) >"$tmp/missing-git-c.out" 2>"$tmp/missing-git-c.err"; then
    fail "aur-pull -c --package demo-git accepted a missing clone"
fi
grep -Fq "run aurgen -c $(printf '%q' "$missing_config") git to generate demo-git first, then aurgen -c $(printf '%q' "$missing_config") aur-init" "$tmp/missing-git-c.err" || fail "the missing demo-git error dropped -c" "$tmp/missing-git-c.err"
[[ ! -e "$clone" ]] || fail "aur-pull created the missing clone"
ln -s "$tmp/aside" "$clone"
if ( mode_aur_pull ) >"$tmp/symlink.out" 2>"$tmp/symlink.err"; then
    fail "aur-pull accepted a symlinked clone"
fi
grep -Fq "Refusing to use the symlinked AUR clone" "$tmp/symlink.err" || fail "a symlinked clone was not refused" "$tmp/symlink.err"
[[ "$(git -C "$tmp/aside" rev-parse HEAD)" != "$remote_tip" ]] || fail "aur-pull pulled through a symlink"
rm -f "$clone"
mv "$tmp/aside" "$clone"

# 5. ssh_key reaches the fetch, and the behind clone is fast-forwarded.
: > "$tmp/aur key"
write_config "$tmp/aur key"
: > "$SSH_LOG"
( mode_aur_pull ) >"$tmp/key.out" 2>"$tmp/key.err" || fail "aur-pull failed with ssh_key" "$tmp/key.err"
# Both the ls-remote and the fetch connect over SSH, and each must carry the key.
grep -Fq -- "-o IdentitiesOnly=yes -i $tmp/aur key " "$SSH_LOG" || fail "aur-pull did not use the configured ssh_key" "$SSH_LOG"
connections=0
mapfile -t ssh_lines < "$SSH_LOG"
for line in "${ssh_lines[@]}"; do
    [[ "$line" == *"git-upload-pack '/demo.git'" ]] || continue
    connections=$((connections + 1))
    [[ "$line" == *"-o IdentitiesOnly=yes -i $tmp/aur key "* ]] || fail "an aur-pull SSH connection dropped the configured ssh_key" "$SSH_LOG"
done
(( connections >= 2 )) || fail "aur-pull did not connect for both ls-remote and fetch" "$SSH_LOG"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$remote_tip" ]] || fail "aur-pull with ssh_key did not fast-forward" "$tmp/key.err"
write_config

# 6. A clone that is only ahead is left alone.
printf '# local\n' >> "$clone/PKGBUILD"
git -C "$clone" add PKGBUILD && commit_in "$clone" local
local_head=$(git -C "$clone" rev-parse HEAD)
( mode_aur_pull ) >"$tmp/ahead.out" 2>"$tmp/ahead.err" || fail "aur-pull refused a clone that is only ahead" "$tmp/ahead.err"
grep -Fq "has 1 unpushed commit(s); run aurgen aur-push" "$tmp/ahead.out" || fail "an ahead clone was not reported" "$tmp/ahead.out"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$local_head" ]] || fail "aur-pull moved an ahead clone"

# 7. Diverged: the preview cannot tell before the fetch, the real run refuses after it.
git -C "$other" pull -q --ff-only
other_commit "$other" "# co-maintainer 4"
freeze_index
expect_refused diverged-unfetched "cannot tell a fast-forward from a divergence" env_dry_run_pull
if ( AURGEN_JSON=1 dry_run=1 mode_aur_pull ) >"$tmp/div-json.out" 2>"$tmp/div-json.err"; then
    fail "JSON preview accepted a possibly diverged clone"
fi
[[ ! -s "$tmp/div-json.out" ]] || fail "a failed JSON preview printed a document" "$tmp/div-json.out"
upstream_before=$(git -C "$upstream" rev-parse master)
if ( mode_aur_pull ) >"$tmp/diverged.out" 2>"$tmp/diverged.err"; then
    fail "aur-pull accepted a diverged clone"
fi
grep -Fq "has diverged from origin (it has 1 unpushed commit(s) and origin has 1 commit(s) it lacks)" "$tmp/diverged.err" || fail "a diverged clone was not reported" "$tmp/diverged.err"
grep -Fq "preview the reset with aurgen aur-deploy --rollback --dry-run, then run aurgen aur-deploy --rollback to drop the local commits, then re-run aurgen aur-pull" "$tmp/diverged.err" \
    || fail "the diverged refusal does not name the rollback preview, the rollback and the pull in order" "$tmp/diverged.err"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$local_head" ]] || fail "aur-pull moved a diverged clone"
[[ "$(git -C "$upstream" rev-parse master)" == "$upstream_before" ]] || fail "aur-pull changed origin"
# A -c config and --package reach every command the refusal names, so the rollback resets
# the clone this run inspected, not the default configuration's.
alt_config="$tmp/alt config/aurgen.install.yaml"
mkdir -p "${alt_config%/*}"
cp "$AUR_DIR/aurgen.install.yaml" "$alt_config"
alt_cmd="aurgen -c $(printf '%q' "$alt_config")"
if ( AURGEN_CONFIG_FILE="$alt_config" AURGEN_AUR_PACKAGE=demo mode_aur_pull ) >"$tmp/diverged-c.out" 2>"$tmp/diverged-c.err"; then
    fail "aur-pull -c accepted a diverged clone"
fi
grep -Fq "preview the reset with $alt_cmd aur-deploy --rollback --dry-run --package demo, then run $alt_cmd aur-deploy --rollback --package demo to drop the local commits, then re-run $alt_cmd aur-pull --package demo" "$tmp/diverged-c.err" \
    || fail "the diverged refusal dropped -c or --package" "$tmp/diverged-c.err"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$local_head" ]] || fail "aur-pull -c moved a diverged clone"
# A dry run before aur/aurgen.install.yaml exists reads the first-run import it staged. The
# rollback preview stages none, so it names the staged file with -c to inspect this clone; the
# real rollback and pull import the recipe themselves and stay plain.
mv "$AUR_DIR/aurgen.install.yaml" "$tmp/config.aside"
staged_config="$AUR_DIR/dry-run/aurgen.install.yaml"
mkdir -p "${staged_config%/*}"
cp "$tmp/config.aside" "$staged_config"
staged_cmd="aurgen -c $(printf '%q' "$staged_config")"
if ( AURGEN_IMPORT_PREVIEW_CONFIG="$staged_config" dry_run=1 mode_aur_pull ) >"$tmp/diverged-staged.out" 2>"$tmp/diverged-staged.err"; then
    fail "aur-pull accepted a diverged clone through a staged import"
fi
grep -Fq "preview the reset with $staged_cmd aur-deploy --rollback --dry-run, then run aurgen aur-deploy --rollback to drop the local commits, then re-run aurgen aur-pull" "$tmp/diverged-staged.err" \
    || fail "the rollback preview did not name the staged import with -c" "$tmp/diverged-staged.err"
mv "$tmp/config.aside" "$AUR_DIR/aurgen.install.yaml"
rm -rf "${staged_config%/*}"
# A saved config wins over a leftover staged import, so the preview stays plain.
mkdir -p "${staged_config%/*}"
cp "$AUR_DIR/aurgen.install.yaml" "$staged_config"
if ( AURGEN_IMPORT_PREVIEW_CONFIG="$staged_config" dry_run=1 mode_aur_pull ) >"$tmp/diverged-saved.out" 2>"$tmp/diverged-saved.err"; then
    fail "aur-pull accepted a diverged clone with a saved config"
fi
grep -Fq "preview the reset with aurgen aur-deploy --rollback --dry-run, then" "$tmp/diverged-saved.err" \
    || fail "the rollback preview named a staged import over the saved config" "$tmp/diverged-saved.err"
rm -rf "${staged_config%/*}"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$local_head" ]] || fail "a dry run moved a diverged clone"
freeze_index
expect_refused diverged-known "has diverged from origin" env_dry_run_pull
if ( AURGEN_JSON=1 mode_aur_pull ) >"$tmp/div-real-json.out" 2>"$tmp/div-real-json.err"; then
    fail "aur-pull --json accepted a diverged clone"
fi
[[ ! -s "$tmp/div-real-json.out" ]] || fail "a failed aur-pull --json printed a document" "$tmp/div-real-json.out"

# 8. --package selects the -git sibling. Its clone of an empty repository is unborn.
clone_git="$tmp/aur/demo-git"
git clone -q "$upstream_git" "$clone_git" 2>/dev/null
git -C "$clone_git" remote set-url origin "ssh://aur@aur.archlinux.org/demo-git.git"
( AURGEN_AUR_PACKAGE=demo-git dry_run=1 mode_aur_pull ) >"$tmp/empty-preview.out" 2>"$tmp/empty-preview.err" || fail "preview failed on an empty origin" "$tmp/empty-preview.err"
grep -Fq "origin has no master branch yet" "$tmp/empty-preview.out" || fail "the preview did not report an empty origin" "$tmp/empty-preview.out"
[[ ! -e "$tmp/aur/.aurgen-locks/demo-git" ]] || fail "preview created a clone lock"
( AURGEN_AUR_PACKAGE=demo-git mode_aur_pull ) >"$tmp/empty.out" 2>"$tmp/empty.err" || fail "aur-pull failed on an empty origin" "$tmp/empty.err"
grep -Fq "origin has no master branch yet" "$tmp/empty.out" || fail "an empty origin was not reported" "$tmp/empty.out"
other_git="$tmp/other-git"
git clone -q "$upstream_git" "$other_git" 2>/dev/null
other_commit "$other_git" "pkgname=demo-git"
git_tip=$(git -C "$upstream_git" rev-parse master)
# Git ignores --no-overwrite-ignore on an unborn branch, so aur-pull itself refuses to replace an
# ignored draft: in a preview that has not fetched the tip, in the real run, and in a preview that
# holds the tip. Ignored build output origin does not track blocks nothing.
cp -a "$clone_git" "$tmp/unborn.aside"
printf 'PKGBUILD\n*.pkg.tar.*\n' >> "$clone_git/.git/info/exclude"
printf 'local draft\n' > "$clone_git/PKGBUILD"
printf 'built\n' > "$clone_git/demo-git-1-1-any.pkg.tar.zst"
mkdir "$tmp/preview-tmp"
git_dir_state() {
    find "$clone_git/.git" -printf '%p %s %T@\n' | LC_ALL=C sort
}
for unborn_case in unfetched:1 real:0 fetched:1; do
    unborn_dry="${unborn_case#*:}"
    unborn_out="$tmp/unborn-ignored-${unborn_case%:*}"
    state=$(git_dir_state)
    if ( TMPDIR="$tmp/preview-tmp" AURGEN_AUR_PACKAGE=demo-git dry_run=$unborn_dry mode_aur_pull ) >"$unborn_out.out" 2>"$unborn_out.err"; then
        fail "aur-pull ($unborn_case) accepted an unborn clone with an ignored draft PKGBUILD" "$unborn_out.out"
    fi
    grep -Fq "it would overwrite these ignored local files; move them aside and retry" "$unborn_out.err" \
        || fail "aur-pull ($unborn_case) did not explain the unborn ignored-file refusal" "$unborn_out.err"
    grep -Fxq "  PKGBUILD" "$unborn_out.err" || fail "aur-pull ($unborn_case) did not name the ignored draft PKGBUILD" "$unborn_out.err"
    if grep -Fq 'pkg.tar' "$unborn_out.err"; then
        fail "aur-pull ($unborn_case) named an ignored file origin does not track" "$unborn_out.err"
    fi
    [[ "$(<"$clone_git/PKGBUILD")" == "local draft" ]] || fail "aur-pull ($unborn_case) replaced the ignored draft PKGBUILD"
    if git -C "$clone_git" rev-parse -q --verify HEAD >/dev/null; then
        fail "aur-pull ($unborn_case) created a commit while refusing an ignored file"
    fi
    if (( unborn_dry )); then
        [[ "$(git_dir_state)" == "$state" ]] || fail "aur-pull ($unborn_case) wrote to the clone's Git directory"
    fi
    [[ -z "$(ls -A "$tmp/preview-tmp")" ]] || fail "aur-pull ($unborn_case) left its scratch directory behind"
done
mv "$clone_git/PKGBUILD" "$tmp/draft.aside"
for unborn_dry in 1 0; do
    ( AURGEN_AUR_PACKAGE=demo-git dry_run=$unborn_dry mode_aur_pull ) >"$tmp/unborn-moved-$unborn_dry.out" 2>"$tmp/unborn-moved-$unborn_dry.err" \
        || fail "aur-pull (dry_run=$unborn_dry) refused the unborn clone once the draft moved aside" "$tmp/unborn-moved-$unborn_dry.err"
done
[[ "$(git -C "$clone_git" rev-parse HEAD)" == "$git_tip" ]] || fail "aur-pull did not take origin's master once the draft moved aside"
[[ "$(<"$clone_git/demo-git-1-1-any.pkg.tar.zst")" == built ]] || fail "aur-pull removed ignored build output from the unborn clone"
rm -rf "$clone_git"
mv "$tmp/unborn.aside" "$clone_git"
( AURGEN_AUR_PACKAGE=demo-git dry_run=1 mode_aur_pull ) >"$tmp/unborn-preview.out" 2>"$tmp/unborn-preview.err" || fail "preview refused an unborn clone" "$tmp/unborn-preview.err"
grep -Fq "Would fetch origin's master ${git_tip:0:12}" "$tmp/unborn-preview.out" || fail "unborn preview did not name the tip" "$tmp/unborn-preview.out"
if git -C "$clone_git" rev-parse -q --verify HEAD >/dev/null; then
    fail "the unborn preview created a commit"
fi
( AURGEN_AUR_PACKAGE=demo-git AURGEN_JSON=1 mode_aur_pull ) >"$tmp/unborn.json" 2>"$tmp/unborn.err" || fail "aur-pull failed on an unborn clone" "$tmp/unborn.err"
[[ "$(git -C "$clone_git" rev-parse HEAD)" == "$git_tip" ]] || fail "aur-pull did not fast-forward the unborn branch" "$tmp/unborn.err"
grep -Fq 'pkgname=demo-git' "$clone_git/PKGBUILD" || fail "the unborn branch's worktree was not checked out"
jq -e --arg a "$git_tip" '.package == "demo-git" and (has("previous_commit") and .previous_commit == null) and .commit == $a and .updated == true and .pulled_commits == 1 and (has("before") and .before == null) and .after == $a and .commits == 1' \
    "$tmp/unborn.json" >/dev/null || fail "the unborn JSON document is wrong" "$tmp/unborn.json"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$local_head" ]] || fail "--package demo-git changed the demo clone"
if ( AURGEN_AUR_PACKAGE=other mode_aur_pull ) >"$tmp/badpkg.out" 2>"$tmp/badpkg.err"; then
    fail "aur-pull accepted an unrelated --package"
fi
grep -Fq -- "--package must name demo or demo-git, not other" "$tmp/badpkg.err" || fail "an unrelated --package was not refused" "$tmp/badpkg.err"

# 9. The CLI: --package and --json reach the mode, and nothing is generated in aur/.
cli_repo="$tmp/demo"
mkdir -p "$cli_repo/aur"
git init -q -b main "$cli_repo"
git -C "$cli_repo" remote add origin "https://github.com/example/demo.git"
printf 'aur_integration:\n  aur_repo_dir: %s\n' "$tmp/aur" > "$cli_repo/aur/aurgen.install.yaml"
printf 'pkgbase = demo-git\n' > "$cli_repo/aur/.SRCINFO"
other_commit "$other_git" "# co-maintainer git"
git_tip=$(git -C "$upstream_git" rev-parse master)
if ! (cd "$cli_repo" && env -u PKGNAME -u AUR_DIR -u SRCINFO -u LIB_INSTALL_DIR -u dry_run "$ROOT/bin/aurgen" -n --json --package demo-git aur-pull </dev/null) \
    >"$tmp/cli.json" 2>"$tmp/cli.err"; then
    fail "aurgen --json --package demo-git aur-pull failed" "$tmp/cli.err"
fi
jq -e --arg a "$git_tip" '.package == "demo-git" and .commit == $a and .updated == true and .pulled_commits == 1 and .dry_run == false and .after == $a and .commits == 1' \
    "$tmp/cli.json" >/dev/null || fail "the CLI JSON document is wrong" "$tmp/cli.json"
[[ "$(git -C "$clone_git" rev-parse HEAD)" == "$git_tip" ]] || fail "the CLI did not fast-forward the -git clone"
if ! (cd "$cli_repo" && env -u PKGNAME -u AUR_DIR -u SRCINFO -u LIB_INSTALL_DIR -u dry_run "$ROOT/bin/aurgen" -n --dry-run aur-pull </dev/null) \
    >"$tmp/cli-dry.out" 2>"$tmp/cli-dry.err"; then
    fail "aurgen --dry-run aur-pull failed" "$tmp/cli-dry.err"
fi
grep -Fq "AUR clone $clone_git is up to date" "$tmp/cli-dry.out" || fail "the CLI did not select the clone aur/.SRCINFO names" "$tmp/cli-dry.out"
[[ ! -e "$cli_repo/aur/PKGBUILD.0" && ! -e "$cli_repo/.gitattributes" ]] || fail "aur-pull generated PKGBUILD.0 or .gitattributes"

# 10. A writable clone under a read-only parent still pulls, as git pull --ff-only did.
ro_parent="$tmp/ro-aur"
clone="$ro_parent/demo"
mkdir -p "$ro_parent"
git clone -q "$upstream" "$clone" 2>/dev/null
git -C "$clone" remote set-url origin "ssh://aur@aur.archlinux.org/demo.git"
printf 'aur_integration:\n  aur_repo_dir: %s\n' "$ro_parent" > "$AUR_DIR/aurgen.install.yaml"
chmod 0555 "$ro_parent"
if [[ -w "$ro_parent" ]]; then
    echo "SKIP read-only clone parent checks: the parent stays writable for this user"
else
    other_commit "$other" "# co-maintainer 5"
    remote_tip=$(git -C "$upstream" rev-parse master)
    # A preview with no lock to honor creates none.
    ( env_dry_run_pull ) >"$tmp/ro-preview.out" 2>"$tmp/ro-preview.err" || fail "aur-pull --dry-run failed under a read-only clone parent" "$tmp/ro-preview.err"
    [[ ! -e "$clone/.git/aurgen-pull.lock" ]] || fail "aur-pull --dry-run created a lock file in the clone"
    ( mode_aur_pull ) >"$tmp/ro.out" 2>"$tmp/ro.err" || fail "aur-pull failed under a read-only clone parent" "$tmp/ro.err"
    [[ "$(git -C "$clone" rev-parse HEAD)" == "$remote_tip" ]] || fail "aur-pull did not fast-forward under a read-only parent" "$tmp/ro.err"
    [[ ! -e "$ro_parent/.aurgen-locks" ]] || fail "aur-pull created a lock directory in a read-only parent"
    [[ -e "$clone/.git/aurgen-pull.lock" ]] || fail "aur-pull did not lock the clone under a read-only parent"

    # Concurrent pulls still exclude each other through that lock.
    other_commit "$other" "# co-maintainer 6"
    (
        exec {held_fd}>>"$clone/.git/aurgen-pull.lock" || exit 1
        flock -n "$held_fd" || exit 1
        expect_refused ro-locked "is locked by another operation" mode_aur_pull
        # A preview does not inspect a clone that a pull is updating.
        expect_refused ro-locked-preview "is locked by another operation" env_dry_run_pull
    ) || exit 1
    ( env_dry_run_pull ) >"$tmp/ro-released.out" 2>"$tmp/ro-released.err" || fail "aur-pull --dry-run failed once the pull lock was released" "$tmp/ro-released.err"

    # An existing shared lock the parent cannot replace is still honored.
    chmod 0755 "$ro_parent"
    mkdir "$ro_parent/.aurgen-locks"
    : > "$ro_parent/.aurgen-locks/demo"
    chmod 0444 "$ro_parent/.aurgen-locks/demo"
    chmod 0555 "$ro_parent/.aurgen-locks" "$ro_parent"
    (
        exec {held_fd}<"$ro_parent/.aurgen-locks/demo" || exit 1
        flock -n "$held_fd" || exit 1
        expect_refused ro-shared-locked "is locked by another operation" mode_aur_pull
        expect_refused ro-shared-locked-preview "is locked by another operation" env_dry_run_pull
    ) || exit 1
    remote_tip=$(git -C "$upstream" rev-parse master)
    ( mode_aur_pull ) >"$tmp/ro-shared.out" 2>"$tmp/ro-shared.err" || fail "aur-pull failed with a read-only shared lock" "$tmp/ro-shared.err"
    [[ "$(git -C "$clone" rev-parse HEAD)" == "$remote_tip" ]] || fail "aur-pull did not fast-forward with a read-only shared lock"
fi
chmod 0755 "$ro_parent"
[[ ! -d "$ro_parent/.aurgen-locks" ]] || chmod 0755 "$ro_parent/.aurgen-locks"

# 11. Like a deploy, a pull never replaces an ignored local file with an incoming one.
printf 'fix.patch\n' >> "$clone/.git/info/exclude"
printf 'local work\n' > "$clone/fix.patch"
printf 'published\n' > "$other/fix.patch"
git -C "$other" add fix.patch && commit_in "$other" "add fix.patch" && git -C "$other" push -q origin HEAD:master
local_head=$(git -C "$clone" rev-parse HEAD)
if ( mode_aur_pull ) >"$tmp/ignored.out" 2>"$tmp/ignored.err"; then
    fail "aur-pull overwrote an ignored local file"
fi
grep -Fq "move them aside and retry" "$tmp/ignored.err" || fail "the ignored-file refusal did not explain itself" "$tmp/ignored.err"
grep -Fq "fix.patch" "$tmp/ignored.err" || fail "the ignored-file refusal did not name the file" "$tmp/ignored.err"
[[ "$(<"$clone/fix.patch")" == "local work" ]] || fail "aur-pull replaced the ignored local fix.patch"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$local_head" ]] || fail "aur-pull moved HEAD while refusing an ignored file"
[[ -z "$(git -C "$clone" status --porcelain)" ]] || fail "aur-pull left the clone dirty after refusing an ignored file"
# The rollback a diverged pull points to resets to origin's tip, so its preview and the real run
# refuse the same ignored file. Ignored build artifacts the tip does not track stay in place.
behind_head="$local_head"
# A real rollback takes the shared clone lock for writing, unlike the pull above.
[[ ! -e "$ro_parent/.aurgen-locks/demo" ]] || chmod 0644 "$ro_parent/.aurgen-locks/demo"
printf '*.pkg.tar.*\n/src/\n' >> "$clone/.git/info/exclude"
printf 'built\n' > "$clone/demo-1.0.0-1-any.pkg.tar.zst"
mkdir -p "$clone/src" && printf 'extracted\n' > "$clone/src/demo.c"
# origin also starts tracking a file inside the ignored src/ directory. Only an ignored file at a
# tracked path collides; the build output beside it does not block the reset.
mkdir -p "$other/src" && printf 'upstream\n' > "$other/src/upstream.patch"
git -C "$other" add src/upstream.patch && commit_in "$other" "add src/upstream.patch" && git -C "$other" push -q origin HEAD:master
printf '# local diverging\n' >> "$clone/PKGBUILD"
git -C "$clone" add PKGBUILD && commit_in "$clone" "local diverging"
local_head=$(git -C "$clone" rev-parse HEAD)
for rb_dry in 1 0; do
    if ( AURGEN_ROLLBACK=1 dry_run=$rb_dry mode_aur_deploy ) >"$tmp/ignored-rb-$rb_dry.out" 2>"$tmp/ignored-rb-$rb_dry.err"; then
        fail "aur-deploy --rollback (dry_run=$rb_dry) accepted a reset over an ignored local file" "$tmp/ignored-rb-$rb_dry.out"
    fi
    grep -Fq "it would overwrite these ignored local files; move them aside and retry" "$tmp/ignored-rb-$rb_dry.err" \
        || fail "the rollback (dry_run=$rb_dry) did not explain the ignored-file refusal" "$tmp/ignored-rb-$rb_dry.err"
    grep -Fxq "  fix.patch" "$tmp/ignored-rb-$rb_dry.err" || fail "the rollback (dry_run=$rb_dry) did not name fix.patch" "$tmp/ignored-rb-$rb_dry.err"
    if grep -Eq 'pkg\.tar|src' "$tmp/ignored-rb-$rb_dry.err"; then
        fail "the rollback (dry_run=$rb_dry) named an ignored file origin does not track" "$tmp/ignored-rb-$rb_dry.err"
    fi
    [[ "$(<"$clone/fix.patch")" == "local work" ]] || fail "the rollback (dry_run=$rb_dry) replaced the ignored local fix.patch"
    [[ "$(git -C "$clone" rev-parse HEAD)" == "$local_head" ]] || fail "the rollback (dry_run=$rb_dry) moved HEAD while refusing an ignored file"
done
mv "$clone/fix.patch" "$tmp/fix.patch.aside"
( AURGEN_ROLLBACK=1 mode_aur_deploy ) >"$tmp/ignored-rb-ok.out" 2>"$tmp/ignored-rb-ok.err" \
    || fail "the rollback failed once the ignored file moved aside" "$tmp/ignored-rb-ok.err"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$(git -C "$upstream" rev-parse master)" ]] || fail "the rollback did not reset to origin's master"
[[ "$(<"$clone/fix.patch")" == "published" ]] || fail "the rollback did not check out the published fix.patch"
[[ "$(<"$clone/demo-1.0.0-1-any.pkg.tar.zst")" == "built" && "$(<"$clone/src/demo.c")" == "extracted" ]] \
    || fail "the rollback removed ignored build artifacts origin does not track"
[[ "$(<"$clone/src/upstream.patch")" == "upstream" ]] || fail "the rollback did not check out origin's file inside the ignored src/"
# Back to the behind clone, the ignored file still aside, so the pull fast-forwards over it. This
# is the recovery the guide recommends for a behind clone (**AUR clone is behind origin** in
# doc/AUR-INTEGRATION.md): a previewed aur-pull pinned with --package. The deploy's upstream check
# refuses the clone before it and lets the regeneration proceed after it.
git -C "$clone" reset -q --hard "$behind_head"
deploy_upstream_check() (
    # shellcheck source=../lib/aur-integration.sh
    . "$LIB_INSTALL_DIR/aur-integration.sh" && load_aur_integration_config && _aur_check_deploy_upstream "$clone" demo
)
if deploy_upstream_check >"$tmp/behind-check.out" 2>"$tmp/behind-check.err"; then
    fail "the deploy accepted a clone behind origin" "$tmp/behind-check.out"
fi
grep -Fq "is behind origin" "$tmp/behind-check.err" || fail "the deploy did not refuse the behind clone" "$tmp/behind-check.err"
( AURGEN_AUR_PACKAGE=demo dry_run=1 mode_aur_pull ) >"$tmp/ignored-preview.out" 2>"$tmp/ignored-preview.err" \
    || fail "the aur-pull --package preview failed once the ignored file moved aside" "$tmp/ignored-preview.err"
grep -Fq "fast-forward $clone" "$tmp/ignored-preview.out" || fail "the aur-pull preview did not name the clone" "$tmp/ignored-preview.out"
( AURGEN_AUR_PACKAGE=demo mode_aur_pull ) >"$tmp/ignored-ok.out" 2>"$tmp/ignored-ok.err" || fail "aur-pull failed once the ignored file moved aside" "$tmp/ignored-ok.err"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$(git -C "$upstream" rev-parse master)" ]] \
    || fail "aur-pull did not fast-forward to origin's master once the ignored file moved aside" "$tmp/ignored-ok.err"
[[ "$(<"$clone/fix.patch")" == "published" ]] || fail "aur-pull did not check out the published fix.patch"
[[ -z "$(git -C "$clone" status --porcelain)" ]] || fail "aur-pull left the clone dirty: $(git -C "$clone" status --porcelain)"
deploy_upstream_check >"$tmp/pulled-check.out" 2>"$tmp/pulled-check.err" \
    || fail "the deploy still refused the clone after the guarded pull" "$tmp/pulled-check.err"
# The guide recommends that guarded pull, never the plain git pull --ff-only that aurgen's behind
# and diverged messages quote: a plain pull follows @{u} rather than origin's master and replaces
# an ignored file such as fix.patch above. Quotations of those messages stay literal.
integ="$ROOT/doc/AUR-INTEGRATION.md"
if [[ -f "$integ" ]]; then
    if grep -Eiq 'run `git -C [^`]*pull' "$integ"; then
        fail "$integ still tells the reader to run a plain git pull on the AUR clone: $(grep -Ein 'run `git -C [^`]*pull' "$integ")"
    fi
    behind_entry=$(awk '$0 == "**AUR clone is behind origin**" { on = 1; next } on && /^$/ { exit } on { print }' "$integ")
    [[ -n "$behind_entry" ]] || fail "$integ has no **AUR clone is behind origin** entry"
    for want in 'run git -C <path> pull --ff-only' 'Do not run that plain pull' \
        'aurgen [-c <file>] --dry-run --package <package> aur-pull' 'aurgen [-c <file>] --package <package> aur-pull' \
        'move the file aside' 'aurgen [-c <file>] aur-deploy --rollback --package <package>' \
        "grep -x 'pkgbase = <package>' aur/.SRCINFO" 'aurgen [-c <file>] --dry-run aur-pull'; do
        grep -Fq -- "$want" <<< "$behind_entry" || fail "$integ **AUR clone is behind origin** does not say: $want"
    done
    deploy_section=$(awk '$0 == "### `aurgen aur-deploy`" { on = 1; next } on && /^#/ { exit } on { print }' "$integ")
    grep -Fq 'aurgen [-c <file>] --package <package> aur-pull' <<< "$deploy_section" \
        || fail "$integ ### \`aurgen aur-deploy\` does not recommend the guarded aur-pull for a behind clone"
fi
# A rollback that restores an earlier .gitignore keeps a file the current rules ignore: the
# preview does not list it, and the real run removes only the untracked files the preview listed.
# The ignore rule comes from an uncommitted edit, then from an unpushed commit.
printf '*.log\n' > "$other/.gitignore"
git -C "$other" add .gitignore && commit_in "$other" "add .gitignore" && git -C "$other" push -q origin HEAD:master
( mode_aur_pull ) >"$tmp/gitignore-pull.out" 2>"$tmp/gitignore-pull.err" || fail "aur-pull failed to fetch the tracked .gitignore" "$tmp/gitignore-pull.err"
printf 'local\001draft\nwork\n' > "$tmp/draft.patch.expected"
for rb_case in dirty committed; do
    # "stray*" is ignored literally; kept as a glob, its name would also keep stray.txt.
    printf 'draft.patch\nstray[*]\n' >> "$clone/.gitignore"
    if [[ "$rb_case" == committed ]]; then
        git -C "$clone" add .gitignore && commit_in "$clone" "ignore draft.patch"
    fi
    cp "$tmp/draft.patch.expected" "$clone/draft.patch"
    printf 'kept\n' > "$clone/stray*"
    printf 'stray\n' > "$clone/stray.txt"
    ( AURGEN_ROLLBACK=1 dry_run=1 mode_aur_deploy ) >"$tmp/gi-rb-$rb_case-dry.out" 2>"$tmp/gi-rb-$rb_case-dry.err" \
        || fail "the rollback preview ($rb_case ignore rule) failed" "$tmp/gi-rb-$rb_case-dry.err"
    grep -Fq "stray.txt" "$tmp/gi-rb-$rb_case-dry.out" \
        || fail "the rollback preview ($rb_case ignore rule) did not list the untracked stray.txt" "$tmp/gi-rb-$rb_case-dry.out"
    if grep -Fq "draft.patch" "$tmp/gi-rb-$rb_case-dry.out" "$tmp/gi-rb-$rb_case-dry.err"; then
        fail "the rollback preview ($rb_case ignore rule) promised to remove the ignored draft.patch" "$tmp/gi-rb-$rb_case-dry.out"
    fi
    ( AURGEN_ROLLBACK=1 mode_aur_deploy ) >"$tmp/gi-rb-$rb_case.out" 2>"$tmp/gi-rb-$rb_case.err" \
        || fail "the rollback ($rb_case ignore rule) failed" "$tmp/gi-rb-$rb_case.err"
    [[ "$(git -C "$clone" rev-parse HEAD)" == "$(git -C "$upstream" rev-parse master)" ]] \
        || fail "the rollback ($rb_case ignore rule) did not leave the clone at origin's master"
    [[ "$(<"$clone/.gitignore")" == '*.log' ]] || fail "the rollback ($rb_case ignore rule) did not restore the published .gitignore"
    [[ ! -e "$clone/stray.txt" ]] || fail "the rollback ($rb_case ignore rule) left the untracked stray.txt"
    cmp -s "$tmp/draft.patch.expected" "$clone/draft.patch" \
        || fail "the rollback ($rb_case ignore rule) removed or altered the ignored draft.patch"
    [[ "$(<"$clone/stray*")" == kept ]] || fail "the rollback ($rb_case ignore rule) removed the ignored stray*"
    [[ "$(git -C "$clone" status --porcelain)" == $'?? draft.patch\n?? stray*' ]] \
        || fail "the rollback ($rb_case ignore rule) left other changes: $(git -C "$clone" status --porcelain)"
    rm -f "$clone/draft.patch" "$clone/stray*"
done
# A local change that drops a published ignore rule exposes nothing either: the reset restores the
# rule before the clean, so the files it ignores stay. The rule goes in an uncommitted edit, then in
# an unpushed commit.
for rb_case in dirty committed; do
    printf 'built\n' > "$clone/build.log"
    printf '# no rules\n' > "$clone/.gitignore"
    if [[ "$rb_case" == committed ]]; then
        git -C "$clone" add .gitignore && commit_in "$clone" "drop the *.log rule"
    fi
    printf 'stray\n' > "$clone/stray.txt"
    ( AURGEN_ROLLBACK=1 mode_aur_deploy ) >"$tmp/gi-drop-$rb_case.out" 2>"$tmp/gi-drop-$rb_case.err" \
        || fail "the rollback ($rb_case dropped rule) failed" "$tmp/gi-drop-$rb_case.err"
    [[ "$(<"$clone/.gitignore")" == '*.log' ]] || fail "the rollback ($rb_case dropped rule) did not restore the published .gitignore"
    [[ "$(<"$clone/build.log")" == built ]] || fail "the rollback ($rb_case dropped rule) removed build.log, ignored by the restored rule"
    [[ ! -e "$clone/stray.txt" ]] || fail "the rollback ($rb_case dropped rule) left the untracked stray.txt"
    rm -f "$clone/build.log"
done
# A reset that fails removes no untracked file: the clean runs only after a successful reset.
printf 'local edit\n' >> "$clone/src/upstream.patch"
printf 'stray\n' > "$clone/stray.txt"
chmod 0555 "$clone/src"
if [[ -w "$clone/src" ]]; then
    echo "SKIP failed-reset rollback check: the read-only directory stays writable for this user"
elif ( AURGEN_ROLLBACK=1 mode_aur_deploy ) >"$tmp/rb-reset-fail.out" 2>"$tmp/rb-reset-fail.err"; then
    fail "the rollback succeeded although its reset could not restore src/upstream.patch" "$tmp/rb-reset-fail.err"
else
    grep -Fq "Failed to reset working tree" "$tmp/rb-reset-fail.err" \
        || fail "the rollback did not fail at the reset" "$tmp/rb-reset-fail.err"
    [[ "$(<"$clone/stray.txt")" == stray ]] || fail "the rollback removed untracked files before its reset failed"
fi
chmod 0755 "$clone/src"
git -C "$clone" checkout -q -- src/upstream.patch
rm -f "$clone/stray.txt"
[[ -z "$(git -C "$clone" status --porcelain)" ]] \
    || fail "the failed-reset check left the clone dirty: $(git -C "$clone" status --porcelain)"
# A rollback with no unpushed commit resets to HEAD, which overwrites an ignored file HEAD tracks:
# here the maintainer stops tracking fix.patch with a staged deletion and keeps an edited copy the
# exclude rule from section 11 ignores. Both modes refuse, online and offline, and name only that
# file; the copy and the staged deletion survive. Moving the copy aside lets the rollback run.
[[ "$(git -C "$clone" rev-parse HEAD)" == "$(git -C "$upstream" rev-parse master)" ]] \
    || fail "the dirty-only rollback check did not start at origin's master"
git -C "$clone" rm -q --cached fix.patch
printf 'kept local copy\n' > "$clone/fix.patch"
for rb_remote in "$upstream" "$tmp/missing-remote.git"; do
    for rb_dry in 1 0; do
        rb_out="$tmp/dirty-ignored-rb-${rb_remote##*/}-$rb_dry"
        if ( AUR_FAKE_REMOTE="$rb_remote" AURGEN_ROLLBACK=1 dry_run=$rb_dry mode_aur_deploy ) >"$rb_out.out" 2>"$rb_out.err"; then
            fail "the dirty-only rollback (dry_run=$rb_dry, remote ${rb_remote##*/}) accepted a reset over an ignored local file" "$rb_out.out"
        fi
        if [[ "$rb_remote" != "$upstream" ]]; then
            grep -Fq "only uncommitted changes can be rolled back" "$rb_out.out" \
                || fail "the dirty-only rollback (dry_run=$rb_dry) did not take the offline cleanup path" "$rb_out.out"
        fi
        grep -Fq "it would overwrite these ignored local files; move them aside and retry" "$rb_out.err" \
            || fail "the dirty-only rollback (dry_run=$rb_dry, remote ${rb_remote##*/}) did not explain the refusal" "$rb_out.err"
        grep -Fxq "  fix.patch" "$rb_out.err" \
            || fail "the dirty-only rollback (dry_run=$rb_dry, remote ${rb_remote##*/}) did not name fix.patch" "$rb_out.err"
        if grep -Eq 'pkg\.tar|src' "$rb_out.err"; then
            fail "the dirty-only rollback (dry_run=$rb_dry, remote ${rb_remote##*/}) named ignored build output HEAD does not track" "$rb_out.err"
        fi
        [[ "$(<"$clone/fix.patch")" == "kept local copy" ]] \
            || fail "the dirty-only rollback (dry_run=$rb_dry, remote ${rb_remote##*/}) replaced the ignored local fix.patch"
        [[ "$(git -C "$clone" diff --cached --name-status)" == $'D\tfix.patch' ]] \
            || fail "the dirty-only rollback (dry_run=$rb_dry, remote ${rb_remote##*/}) lost the staged deletion: $(git -C "$clone" diff --cached --name-status)"
    done
done
mv "$clone/fix.patch" "$tmp/fix.patch.kept"
( AURGEN_ROLLBACK=1 mode_aur_deploy ) >"$tmp/dirty-ignored-rb-ok.out" 2>"$tmp/dirty-ignored-rb-ok.err" \
    || fail "the dirty-only rollback failed once the ignored file moved aside" "$tmp/dirty-ignored-rb-ok.err"
[[ "$(<"$clone/fix.patch")" == "published" ]] || fail "the dirty-only rollback did not restore the committed fix.patch"
[[ "$(<"$clone/demo-1.0.0-1-any.pkg.tar.zst")" == "built" && "$(<"$clone/src/demo.c")" == "extracted" ]] \
    || fail "the dirty-only rollback removed ignored build artifacts HEAD does not track"
[[ -z "$(git -C "$clone" status --porcelain)" ]] \
    || fail "the dirty-only rollback left the clone dirty: $(git -C "$clone" status --porcelain)"

# 12. origin must name this package's AUR repository after insteadOf rewrites. Anything else is
# refused before ssh queries it with the AUR key, and embedded credentials stay out of the message.
aur_url="ssh://aur@aur.archlinux.org/demo.git"
other_commit "$other" "# co-maintainer 7"
remote_tip=$(git -C "$upstream" rev-parse master)
expect_bad_origin() {
    local name="$1" url="$2" mode
    [[ -z "$url" ]] || git -C "$clone" remote set-url origin "$url"
    for mode in mode_aur_pull env_dry_run_pull; do
        : > "$SSH_LOG"
        freeze_index
        expect_refused "$name-$mode" "which is not the AUR repository of demo" "$mode"
        if grep -qv -- '^-G ' "$SSH_LOG"; then
            fail "aur-pull ($mode) ran ssh against origin $name" "$SSH_LOG"
        fi
        if grep -Fq 's3cret' "$tmp/$name-$mode.err"; then
            fail "aur-pull ($mode) printed the credentials of origin $name" "$tmp/$name-$mode.err"
        fi
    done
}
expect_bad_origin other-package "ssh://aur@aur.archlinux.org/demo-git.git"
expect_bad_origin other-host "ssh://aur@aur.example.org/demo.git"
expect_bad_origin local-path "$upstream"
expect_bad_origin https-credentials "https://user:s3cret@aur.example.org/demo.git"
# Cleartext http would fetch the packaging files unauthenticated and unencrypted.
expect_bad_origin cleartext-http "http://aur.archlinux.org/demo.git"
grep -Fq "fetches from http://aur.archlinux.org/demo.git," "$tmp/cleartext-http-mode_aur_pull.err" \
    || fail "the refusal did not name the cleartext origin URL" "$tmp/cleartext-http-mode_aur_pull.err"
grep -Fq "fetches from https://aur.example.org/demo.git," "$tmp/https-credentials-mode_aur_pull.err" \
    || fail "the refusal did not name the redacted origin URL" "$tmp/https-credentials-mode_aur_pull.err"
# DEBUG_LEVEL=2 runs aur-pull under set -x: the trace goes on, but the raw origin URL stays out
# of it, whether it is set directly or comes from an insteadOf rewrite.
expect_traced_refusal() {
    local name="$1" mode
    for mode in mode_aur_pull env_dry_run_pull; do
        freeze_index
        expect_refused "$name-$mode" "which is not the AUR repository of demo" eval "set -x; $mode"
        grep -q '^+' "$tmp/$name-$mode.err" || fail "set -x did not trace aur-pull ($mode)" "$tmp/$name-$mode.err"
        if grep -Fq 's3cret' "$tmp/$name-$mode.out" "$tmp/$name-$mode.err"; then
            fail "the set -x trace of aur-pull ($mode) printed the credentials of origin $name" "$tmp/$name-$mode.err"
        fi
    done
}
expect_traced_refusal traced-credentials
git -C "$clone" remote set-url origin "$aur_url"
git -C "$clone" config "url.https://user:s3cret@aur.example.org/.insteadOf" "ssh://aur@aur.archlinux.org/"
expect_traced_refusal traced-insteadof
git -C "$clone" config --remove-section "url.https://user:s3cret@aur.example.org/"
git -C "$clone" remote set-url origin "$aur_url"
git -C "$clone" config "url.ssh://aur@aur.example.org/.insteadOf" "ssh://aur@aur.archlinux.org/"
expect_bad_origin insteadof ""
grep -Fq "fetches from ssh://aur@aur.example.org/demo.git," "$tmp/insteadof-mode_aur_pull.err" \
    || fail "the refusal did not name the rewritten origin URL" "$tmp/insteadof-mode_aur_pull.err"
git -C "$clone" config --remove-section "url.ssh://aur@aur.example.org/"
[[ "$(git -C "$clone" rev-parse HEAD)" != "$remote_tip" ]] || fail "a refused origin moved the clone"

# The anonymous https URL passes the check; https itself is not allowed in this test.
git -C "$clone" remote set-url origin "https://aur.archlinux.org/demo.git"
for mode in mode_aur_pull env_dry_run_pull; do
    if ( "$mode" ) >"$tmp/https-$mode.out" 2>"$tmp/https-$mode.err"; then
        fail "aur-pull ($mode) reached origin over https in a test" "$tmp/https-$mode.out"
    fi
    if grep -Fq "not the AUR repository" "$tmp/https-$mode.err"; then
        fail "aur-pull ($mode) refused the anonymous https URL of the package" "$tmp/https-$mode.err"
    fi
    grep -Fq "Cannot query origin" "$tmp/https-$mode.err" || fail "aur-pull ($mode) did not query the https origin" "$tmp/https-$mode.err"
done

# An scp-style AUR URL and an ssh_config host alias for the AUR host both pull.
for url in "aur-alias:demo.git" "aur@aur.archlinux.org:demo.git"; do
    git -C "$clone" remote set-url origin "$url"
    ( dry_run=1 mode_aur_pull ) >"$tmp/accepted-dry.out" 2>"$tmp/accepted-dry.err" || fail "preview refused origin $url" "$tmp/accepted-dry.err"
    grep -Fq "Would fetch origin's master ${remote_tip:0:12}" "$tmp/accepted-dry.out" || fail "preview did not query origin $url" "$tmp/accepted-dry.out"
    ( mode_aur_pull ) >"$tmp/accepted.out" 2>"$tmp/accepted.err" || fail "aur-pull refused origin $url" "$tmp/accepted.err"
    [[ "$(git -C "$clone" rev-parse HEAD)" == "$remote_tip" ]] || fail "aur-pull did not fast-forward through origin $url" "$tmp/accepted.err"
    other_commit "$other" "# co-maintainer via $url"
    remote_tip=$(git -C "$upstream" rev-parse master)
done
git -C "$clone" remote set-url origin "$aur_url"
# Git fetches from the first remote.origin.url only; a second one is a push mirror and is not
# what the pull fetches, so it does not make the AUR fetch origin fail the check.
git -C "$clone" config --add remote.origin.url "https://mirror.example.org/demo.git"
( dry_run=1 mode_aur_pull ) >"$tmp/mirror-dry.out" 2>"$tmp/mirror-dry.err" \
    || fail "preview refused an AUR fetch origin with a second push-only URL" "$tmp/mirror-dry.err"
grep -Fq "Would fetch origin's master ${remote_tip:0:12}" "$tmp/mirror-dry.out" \
    || fail "preview did not query the AUR fetch origin" "$tmp/mirror-dry.out"
( mode_aur_pull ) >"$tmp/mirror.out" 2>"$tmp/mirror.err" \
    || fail "aur-pull refused an AUR fetch origin with a second push-only URL" "$tmp/mirror.err"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$remote_tip" ]] || fail "aur-pull did not fast-forward with a second origin URL" "$tmp/mirror.err"
git -C "$clone" config --replace-all remote.origin.url "$aur_url"
other_commit "$other" "# co-maintainer after the mirror pull"
remote_tip=$(git -C "$upstream" rev-parse master)

# A rollback refuses an origin on the AUR host that names another package before it queries or
# fetches it: a branch tracking origin/master would match that package's master once the fetch
# refreshed it, and the reset and clean would drop the local work. A direct URL, an insteadOf
# rewrite and an ssh_config alias are all refused, in the preview and the real rollback alike.
printf '# unpushed rollback work\n' >> "$clone/PKGBUILD"
git -C "$clone" add PKGBUILD && commit_in "$clone" "unpushed rollback work"
printf '# tracked rollback edit\n' >> "$clone/PKGBUILD"
printf 'untracked\n' > "$clone/rollback-untracked.txt"
[[ "$(git -C "$clone" rev-parse --abbrev-ref '@{u}')" == origin/master ]] \
    || fail "the rollback origin fixture does not track origin/master"
rollback_state() {
    clone_state
    sha256sum "$clone/PKGBUILD" "$clone/rollback-untracked.txt"
    GIT_OPTIONAL_LOCKS=0 git -C "$clone" status --porcelain
}
expect_rollback_origin_refused() {
    local name="$1" rb_dry before_state
    for rb_dry in 1 0; do
        : > "$SSH_LOG"
        before_state=$(rollback_state)
        if ( AURGEN_ROLLBACK=1 dry_run=$rb_dry mode_aur_deploy ) >"$tmp/rb-origin-$name-$rb_dry.out" 2>"$tmp/rb-origin-$name-$rb_dry.err"; then
            fail "the rollback (dry_run=$rb_dry) accepted origin $name" "$tmp/rb-origin-$name-$rb_dry.out"
        fi
        grep -Fq "which is not the AUR repository of demo; refusing history rollback" "$tmp/rb-origin-$name-$rb_dry.err" \
            || fail "the rollback (dry_run=$rb_dry) did not explain the refusal of origin $name" "$tmp/rb-origin-$name-$rb_dry.err"
        if grep -qv -- '^-G ' "$SSH_LOG"; then
            fail "the rollback (dry_run=$rb_dry) queried or fetched origin $name" "$SSH_LOG"
        fi
        [[ "$(rollback_state)" == "$before_state" ]] \
            || fail "the rollback (dry_run=$rb_dry) changed refs, the index or files while refusing origin $name"
    done
}
git -C "$clone" remote set-url origin "ssh://aur@aur.archlinux.org/demo-git.git"
expect_rollback_origin_refused other-package
git -C "$clone" remote set-url origin "aur-alias:demo-git.git"
expect_rollback_origin_refused alias
git -C "$clone" remote set-url origin "https://aur.archlinux.org/demo-git.git"
expect_rollback_origin_refused https
# An explicit port or userinfo in the authority leaves the URL on the AUR host.
git -C "$clone" remote set-url origin "https://aur.archlinux.org:443/demo-git.git"
expect_rollback_origin_refused https-port
git -C "$clone" remote set-url origin "https://user:s3cret@aur.archlinux.org/demo-git.git"
expect_rollback_origin_refused https-userinfo
git -C "$clone" remote set-url origin "http://user:s3cret@AUR.archlinux.org:80/demo-git.git"
expect_rollback_origin_refused http-userinfo-port
for rb_dry in 0 1; do
    if grep -Fq 's3cret' "$tmp/rb-origin-https-userinfo-$rb_dry.err" "$tmp/rb-origin-http-userinfo-port-$rb_dry.err"; then
        fail "the rollback refusal (dry_run=$rb_dry) printed the credentials of origin" "$tmp/rb-origin-https-userinfo-$rb_dry.err"
    fi
done
git -C "$clone" remote set-url origin "$aur_url"
git -C "$clone" config "url.ssh://aur@aur.archlinux.org/demo-git.git.insteadOf" "$aur_url"
expect_rollback_origin_refused insteadof
grep -Fq "fetches from ssh://aur@aur.archlinux.org/demo-git.git," "$tmp/rb-origin-insteadof-0.err" \
    || fail "the rollback refusal did not name the rewritten origin URL" "$tmp/rb-origin-insteadof-0.err"
git -C "$clone" config --remove-section "url.ssh://aur@aur.archlinux.org/demo-git.git"
# This package's own origin still rolls back to its master.
( AURGEN_ROLLBACK=1 dry_run=1 mode_aur_deploy ) >"$tmp/rb-origin-ok-dry.out" 2>"$tmp/rb-origin-ok-dry.err" \
    || fail "the rollback preview refused this package's origin" "$tmp/rb-origin-ok-dry.err"
( AURGEN_ROLLBACK=1 mode_aur_deploy ) >"$tmp/rb-origin-ok.out" 2>"$tmp/rb-origin-ok.err" \
    || fail "the rollback refused this package's origin" "$tmp/rb-origin-ok.err"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$remote_tip" ]] || fail "the rollback did not reset to this package's master" "$tmp/rb-origin-ok.err"
[[ ! -e "$clone/rollback-untracked.txt" && -z "$(git -C "$clone" status --porcelain)" ]] \
    || fail "the rollback left local changes: $(git -C "$clone" status --porcelain)"
other_commit "$other" "# co-maintainer after the rollback"
remote_tip=$(git -C "$upstream" rev-parse master)

# 13. The master fetch ignores the clone's refmaps, tag fetching and pruning settings: it writes
# origin/master and HEAD only, fetches no remote tag, and prunes no ref or tag it already had.
git -C "$other" tag remote-tag && git -C "$other" push -q origin remote-tag
git -C "$clone" tag local-tag
git -C "$clone" update-ref refs/remotes/origin/gone "$(git -C "$clone" rev-parse HEAD)"
git -C "$clone" config fetch.prune true
git -C "$clone" config fetch.pruneTags true
git -C "$clone" config remote.origin.tagOpt --tags
git -C "$clone" config --add remote.origin.fetch "+refs/heads/master:refs/extra/master"
# Symbolic refs such as origin/HEAD are compared by target, not by the commit they resolve to.
other_refs() {
    git -C "$clone" for-each-ref --format='%(refname) %(if)%(symref)%(then)-> %(symref)%(else)%(objectname)%(end)' \
        | grep -Ev '^refs/(heads/master|remotes/origin/master) '
}
refs_before=$(other_refs)
[[ "$refs_before" == *"refs/tags/local-tag "* && "$refs_before" == *"refs/remotes/origin/gone "* ]] \
    || fail "the local tag or the stale remote-tracking ref is missing before the pull"
( mode_aur_pull ) >"$tmp/isolated.out" 2>"$tmp/isolated.err" || fail "aur-pull failed with fetch refmaps, tagOpt and pruning configured" "$tmp/isolated.err"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$remote_tip" ]] || fail "aur-pull did not fast-forward with fetch settings configured" "$tmp/isolated.err"
[[ "$(git -C "$clone" rev-parse refs/remotes/origin/master)" == "$remote_tip" ]] || fail "aur-pull did not refresh origin/master with fetch settings configured"
refs_after=$(other_refs)
[[ "$refs_after" == "$refs_before" ]] \
    || fail "aur-pull fetched, wrote or pruned refs besides origin/master; before:
$refs_before
after:
$refs_after"

# A failing mktemp stops this file before it builds a fixture path from an empty tmp:
# the mkdir probe logs any call, which would otherwise create $tmp/home as /home. The
# probes are functions, so they also run when the temp mount is noexec.
if ! fixture_mktemp_probe_child; then
    if fixture_probe_failing_mktemp "$ROOT/tests/test-aur-pull.sh" "$tmp/probe.log" >"$tmp/probe.out" 2>&1; then
        fail "test-aur-pull.sh succeeded although mktemp failed" "$tmp/probe.out"
    fi
    grep -q '^mktemp ' "$tmp/probe.log" || fail "the failing mktemp probe never ran" "$tmp/probe.out"
    ! grep -q '^mkdir ' "$tmp/probe.log" || fail "test-aur-pull.sh created directories after mktemp failed" "$tmp/probe.log"
fi

# fixture-env.sh clears an inherited GIT_TEMPLATE_DIR, so scratch repositories get no hooks from it.
mkdir -p "$tmp/git-template/hooks"
printf '#!/bin/sh\nexit 0\n' > "$tmp/git-template/hooks/post-commit"
chmod +x "$tmp/git-template/hooks/post-commit"
GIT_TEMPLATE_DIR="$tmp/git-template" git init -q "$tmp/template-control" || fail "git init with a template failed"
[[ -e "$tmp/template-control/.git/hooks/post-commit" ]] || fail "the hook template was not copied without fixture-env.sh"
(
    export GIT_TEMPLATE_DIR="$tmp/git-template"
    # shellcheck source=fixture-env.sh
    source "$ROOT/tests/fixture-env.sh" || exit 1
    git init -q "$tmp/template-fixture"
) || fail "git init after sourcing fixture-env.sh failed"
[[ ! -e "$tmp/template-fixture/.git/hooks/post-commit" ]] \
    || fail "a fixture repository copied a hook from the inherited GIT_TEMPLATE_DIR"

# Pull and rollback live in the aur-clone-sync.sh leaf, which refuses direct execution and
# which aur-integration.sh sources from LIB_INSTALL_DIR, else from beside itself. A copy of
# aur-integration.sh alone keeps the functions an earlier source defined, and fails without them.
bash "$ROOT/lib/aur-clone-sync.sh" >/dev/null 2>&1 && fail "executing aur-clone-sync.sh directly succeeded"
clone_sync_fns="pull_from_aur aur_pull_if_present _aur_with_pull_lock _aur_pull_command
    _aur_pull_preview_command _aur_preview_unfetched_pull _aur_fetch_publish_ref _aur_check_unborn_pull
    _aur_verify_fetch_origin _aur_verify_fetch_origin_untraced _aur_verify_rollback_origin
    _aur_verify_rollback_origin_untraced _aur_pull_repo rollback_aur_repo
    _aur_rollback_ignored_collisions _aur_rollback_repo"
# Prints <function> <defining file> for each pull and rollback function, or for each
# function named in ORIGIN_FNS when it is set.
# Usage: [ORIGIN_FNS=...] clone_sync_origins <lib-install-dir> <aur-integration.sh to source> [file sourced first]
clone_sync_origins() {
    LIB_INSTALL_DIR="$1" FNS="${ORIGIN_FNS:-$clone_sync_fns}" bash -c '
        shopt -s extdebug
        if [[ -n "${3:-}" ]]; then source "$3" || exit 1; fi
        LIB_INSTALL_DIR="$1"
        source "$2" || exit 1
        for fn in $FNS; do
            def=$(declare -F "$fn") || { echo "$fn missing"; exit 1; }
            # declare -F prints <name> <line> <file>; the file may contain spaces.
            def=${def#* }
            echo "$fn ${def#* }"
        done' _ "$1" "$2" "${3:-}"
}
expect_clone_sync_from() {
    local origins="$1" want="$2" fn
    for fn in $clone_sync_fns; do
        grep -qxF "$fn $want" <<<"$origins" || fail "$fn was not defined by $want: $origins"
    done
}
origins=$(clone_sync_origins "$ROOT/lib" "$ROOT/lib/aur-integration.sh") \
    || fail "sourcing aur-integration.sh under LIB_INSTALL_DIR failed: $origins"
expect_clone_sync_from "$origins" "$ROOT/lib/aur-clone-sync.sh"
# A LIB_INSTALL_DIR that lacks only aur-clone-sync.sh falls back to the leaves beside the library.
mkdir -p "$tmp/partial-lib"
cp "$ROOT/lib/aur-recipe-check.sh" "$ROOT/lib/aur-status-inspect.sh" "$tmp/partial-lib/"
origins=$(clone_sync_origins "$tmp/partial-lib" "$ROOT/lib/aur-integration.sh") \
    || fail "sourcing aur-integration.sh with a partial LIB_INSTALL_DIR failed: $origins"
expect_clone_sync_from "$origins" "$ROOT/lib/aur-clone-sync.sh"
# Each leaf resolves on its own: the two leaves the partial directory has still load from it.
origins=$(ORIGIN_FNS="aur_srcinfo_field get_aur_status" \
    clone_sync_origins "$tmp/partial-lib" "$ROOT/lib/aur-integration.sh") \
    || fail "sourcing aur-integration.sh with a partial LIB_INSTALL_DIR failed: $origins"
grep -qxF "aur_srcinfo_field $tmp/partial-lib/aur-recipe-check.sh" <<<"$origins" \
    || fail "a partial LIB_INSTALL_DIR lost its aur-recipe-check.sh override: $origins"
grep -qxF "get_aur_status $tmp/partial-lib/aur-status-inspect.sh" <<<"$origins" \
    || fail "a partial LIB_INSTALL_DIR lost its aur-status-inspect.sh override: $origins"
# A library directory whose path contains spaces is reported in full.
mkdir -p "$tmp/spaced lib dir"
cp "$ROOT/lib/aur-integration.sh" "$ROOT/lib/aur-recipe-check.sh" "$ROOT/lib/aur-status-inspect.sh" \
    "$ROOT/lib/aur-clone-sync.sh" "$tmp/spaced lib dir/"
origins=$(clone_sync_origins "" "$tmp/spaced lib dir/aur-integration.sh") \
    || fail "sourcing aur-integration.sh from a directory with spaces failed: $origins"
expect_clone_sync_from "$origins" "$tmp/spaced lib dir/aur-clone-sync.sh"
mkdir -p "$tmp/layered-lib"
cp "$ROOT/lib/aur-integration.sh" "$tmp/layered-lib/"
origins=$(clone_sync_origins "" "$tmp/layered-lib/aur-integration.sh" "$ROOT/lib/aur-integration.sh") \
    || fail "a layered aur-integration.sh copy lost the pull and rollback functions: $origins"
expect_clone_sync_from "$origins" "$ROOT/lib/aur-clone-sync.sh"
if origins=$(clone_sync_origins "" "$tmp/layered-lib/aur-integration.sh" 2>&1); then
    fail "an aur-integration.sh copy without its leaves loaded: $origins"
fi
grep -qF 'aur-clone-sync.sh' <<<"$origins" || fail "the missing-leaf error did not name aur-clone-sync.sh: $origins"
# The other two leaves defined earlier do not stand in for a missing aur-clone-sync.sh.
printf 'source %q\nsource %q\n' "$ROOT/lib/aur-recipe-check.sh" "$ROOT/lib/aur-status-inspect.sh" \
    > "$tmp/two-leaves.sh"
if origins=$(clone_sync_origins "" "$tmp/layered-lib/aur-integration.sh" "$tmp/two-leaves.sh" 2>&1); then
    fail "an aur-integration.sh copy loaded without the pull and rollback functions: $origins"
fi
grep -qF 'aur-clone-sync.sh not found' <<<"$origins" \
    || fail "sourcing a copy without the pull and rollback functions did not refuse: $origins"

echo "PASS test-aur-pull.sh"
