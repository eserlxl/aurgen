#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aur-push refuses a clone that has diverged from origin, and still pushes one that is only ahead.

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

export color_enabled=0 AURGEN_ERROR_LOG="$tmp/err.log" AURGEN_LOG="$tmp/out.log" LIB_INSTALL_DIR="$ROOT/lib"
export HOME="$tmp/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null dry_run=0
export XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
export GIT_ALLOW_PROTOCOL=file GIT_TERMINAL_PROMPT=0
export SILVER="" RESET="" YELLOW="" GREEN="" RED="" CYAN=""
mkdir -p "$HOME" "$tmp/proj/aur"
export AUR_DIR="$tmp/proj/aur" SRCINFO="$tmp/proj/aur/.SRCINFO"
unset AURGEN_CONFIG_FILE RELEASE AURGEN_LIB_DIR
printf 'pkgbase = demo\n\tpkgver = 1.0.0\n\tpkgrel = 1\npkgname = demo\n' > "$SRCINFO"
printf 'aur_integration:\n  aur_repo_dir: %s\n  validate_before_push: false\n' "$tmp/aur" > "$AUR_DIR/aurgen.install.yaml"
# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/config.sh
source "$ROOT/lib/config.sh"
# shellcheck source=../lib/modes/aur-deploy.sh
source "$ROOT/lib/modes/aur-deploy.sh"

# A real push in this test must not query the AUR website.
curl() { return 1; }

commit_in() {
    git -C "$1" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m "$2"
}

clone_state() {
    git -C "$clone" show-ref
    sha256sum "$clone/.git/index"
    if [[ -e "$clone/.git/FETCH_HEAD" ]]; then
        sha256sum "$clone/.git/FETCH_HEAD"
    fi
}

upstream="$tmp/upstream.git"
clone="$tmp/aur/demo"
other="$tmp/other"
git init -q --bare -b master "$upstream"
git clone -q "$upstream" "$clone" 2>/dev/null
# Pushes go only to the AUR: its SSH URL is served from the local bare repository.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/aur-ssh" <<'EOF'
#!/bin/bash
cmd="${*: -1}"
case "$cmd" in
    "git-receive-pack '/demo.git'"|"git-upload-pack '/demo.git'"|"git-receive-pack '/demo-alt.git'"|"git-upload-pack '/demo-alt.git'")
        exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
esac
exit 1
EOF
chmod +x "$tmp/bin/aur-ssh"
unset GIT_SSH_COMMAND
export GIT_SSH="$tmp/bin/aur-ssh" GIT_SSH_VARIANT=simple GIT_ALLOW_PROTOCOL=file:ssh AUR_FAKE_REMOTE="$upstream"
git -C "$clone" remote set-url origin "ssh://aur@aur.archlinux.org/demo.git"
printf 'pkgname=demo\n' > "$clone/PKGBUILD"
git -C "$clone" add PKGBUILD && commit_in "$clone" init
state=$(clone_state)
( dry_run=1 mode_aur_push ) >"$tmp/first.out" 2>"$tmp/first.err" || fail "preview refused a first push" "$tmp/first.err"
grep -Fq 'Would push 1 commit(s)' "$tmp/first.out" || fail "first push count was wrong" "$tmp/first.out"
[[ "$(clone_state)" == "$state" ]] || fail "first push preview changed the clone"
[[ ! -e "$tmp/aur/.aurgen-locks" ]] || fail "preview created a clone lock directory"
( mode_aur_push ) >"$tmp/first-push.out" 2>"$tmp/first-push.err" || fail "aur-push refused an empty origin" "$tmp/first-push.err"
[[ "$(git -C "$upstream" rev-parse master)" == "$(git -C "$clone" rev-parse HEAD)" ]] || fail "first push did not publish HEAD"

# Publish one commit without refreshing origin/master in the clone.
printf '# shared\n' >> "$clone/PKGBUILD"
git -C "$clone" add PKGBUILD && commit_in "$clone" shared
git -C "$clone" push -q "$upstream" HEAD:master
printf '# local 1\n' >> "$clone/PKGBUILD"
git -C "$clone" add PKGBUILD && commit_in "$clone" "local 1"
# A normal git status would refresh the clean file's cached timestamp.
touch -d '2001-01-01 UTC' "$clone/PKGBUILD"
printf 'previous fetch\n' > "$clone/.git/FETCH_HEAD"
state=$(clone_state)
( dry_run=1 mode_aur_push ) >"$tmp/preview.out" 2>"$tmp/preview.err" || fail "preview refused an ahead clone" "$tmp/preview.err"
grep -Fq 'Would push 1 commit(s)' "$tmp/preview.out" || fail "preview used the stale tracking ref" "$tmp/preview.out"
[[ "$(clone_state)" == "$state" ]] || fail "push preview changed refs, FETCH_HEAD or the index"
if ( GIT_ALLOW_PROTOCOL=none dry_run=1 mode_aur_push ) >"$tmp/offline.out" 2>"$tmp/offline.err"; then
    fail "preview accepted an unreachable upstream"
fi
grep -Fqi 'cannot verify ancestry' "$tmp/offline.err" || fail "preview did not report the failed query" "$tmp/offline.err"
[[ "$(clone_state)" == "$state" ]] || fail "offline preview changed the clone"

# Origin would accept this fast-forward if an ancestry error reached the push.
upstream_before=$(git -C "$upstream" rev-parse master)
if (
    git() {
        if [[ "${3:-}" == merge-base ]]; then return 128; fi
        command git "$@"
    }
    mode_aur_push
) >"$tmp/unverified.out" 2>"$tmp/unverified.err"; then
    fail "aur-push pushed after merge-base failed"
fi
grep -Fqi 'cannot verify ancestry' "$tmp/unverified.err" || fail "aur-push did not report the ancestry failure" "$tmp/unverified.err"
if grep -Fq -- '--rollback' "$tmp/unverified.err"; then
    fail "aur-push suggested a rollback after an ancestry error" "$tmp/unverified.err"
fi
[[ "$(git -C "$upstream" rev-parse master)" == "$upstream_before" ]] || fail "unverified push changed origin"
( mode_aur_push ) >"$tmp/ahead.out" 2>"$tmp/ahead.err" || fail "aur-push refused a clone that is only ahead" "$tmp/ahead.err"
[[ "$(git -C "$upstream" rev-parse master)" == "$(git -C "$clone" rev-parse HEAD)" ]] || fail "the ahead clone was not pushed"

# A tracking branch already at HEAD must not hide a commit that origin's master lacks.
printf '# tracked elsewhere\n' >> "$clone/PKGBUILD"
git -C "$clone" add PKGBUILD && commit_in "$clone" "tracked elsewhere"
git -C "$clone" branch -q side HEAD
git -C "$clone" branch -q --set-upstream-to=side
( dry_run=1 mode_aur_push ) >"$tmp/side-preview.out" 2>"$tmp/side-preview.err" || fail "preview refused a clone tracking another branch" "$tmp/side-preview.err"
grep -Fq 'Would push 1 commit(s)' "$tmp/side-preview.out" || fail "preview counted against the tracking branch, not origin's master" "$tmp/side-preview.out"
( mode_aur_push ) >"$tmp/side.out" 2>"$tmp/side.err" || fail "aur-push failed for a clone tracking another branch" "$tmp/side.err"
[[ "$(git -C "$upstream" rev-parse master)" == "$(git -C "$clone" rev-parse HEAD)" ]] || fail "the tracking branch suppressed a needed push" "$tmp/side.out"
git -C "$clone" branch -q --set-upstream-to=origin/master
git -C "$clone" branch -q -D side

# A co-maintainer pushes; the clone then gets its own commit: diverged.
git clone -q "$upstream" "$other" 2>/dev/null
printf 'note\n' > "$other/NOTES"
git -C "$other" add NOTES && commit_in "$other" "co-maintainer"
git -C "$other" push -q origin master
printf '# local 2\n' >> "$clone/PKGBUILD"
git -C "$clone" add PKGBUILD && commit_in "$clone" "local 2"
before="$(git -C "$clone" rev-parse HEAD)"
upstream_before="$(git -C "$upstream" rev-parse master)"
# The ancestry fetch refreshes origin/master only: the clone's pruning, tag fetching and extra
# fetch mapping must not fetch a remote tag, write another mapped ref or prune a local tag or a
# stale remote-tracking ref, even though the push is then refused.
git -C "$other" tag remote-tag
git -C "$other" push -q origin remote-tag
git -C "$clone" tag local-tag "$before"
git -C "$clone" update-ref refs/remotes/origin/gone "$before"
git -C "$clone" config fetch.prune true
git -C "$clone" config fetch.pruneTags true
git -C "$clone" config remote.origin.tagOpt --tags
git -C "$clone" config --add remote.origin.fetch "+refs/heads/master:refs/extra/master"
other_refs() {
    git -C "$clone" for-each-ref --format='%(refname) %(objectname)' | grep -v '^refs/remotes/origin/master '
}
refs_before=$(other_refs)
state=$(clone_state)
if ( dry_run=1 mode_aur_push ) >"$tmp/unknown.out" 2>"$tmp/unknown.err"; then
    fail "preview accepted a remote commit missing from the clone"
fi
grep -Fqi 'cannot verify ancestry' "$tmp/unknown.err" || fail "preview did not explain the missing history" "$tmp/unknown.err"
[[ "$(clone_state)" == "$state" ]] || fail "preview fetched the missing history or changed the index"
if ( mode_aur_push ) >"$tmp/div.out" 2>"$tmp/div.err"; then
    fail "aur-push pushed from a diverged clone"
fi
grep -Fq "has diverged from origin" "$tmp/div.err" || fail "a diverged clone was not reported" "$tmp/div.err"
grep -Fq "run aurgen aur-deploy --rollback to drop the local commits" "$tmp/div.err" || fail "the diverged clone hint does not name the rollback" "$tmp/div.err"
grep -Fq "re-run aurgen aur --deploy" "$tmp/div.err" || fail "the diverged clone hint does not name the re-run" "$tmp/div.err"
if grep -Fq -- '--package' "$tmp/div.err"; then
    fail "the diverged clone hint named --package without one given" "$tmp/div.err"
fi
[[ "$(git -C "$clone" rev-parse HEAD)" == "$before" ]] || fail "the diverged clone's HEAD changed"
[[ "$(git -C "$upstream" rev-parse master)" == "$upstream_before" ]] || fail "the diverged push reached origin"
[[ "$(git -C "$clone" rev-parse refs/remotes/origin/master)" == "$upstream_before" ]] || fail "the diverged push did not refresh origin/master"
refs_after=$(other_refs)
[[ "$refs_after" == "$refs_before" ]] ||
    fail "the diverged push fetched, wrote or pruned refs besides origin/master: before: $refs_before after: $refs_after"

# aur-push --package demo while aur/.SRCINFO names demo-git: the hints keep --package, or the
# printed rollback would reset the demo-git clone instead.
cp -- "$SRCINFO" "$tmp/srcinfo.saved"
printf 'pkgbase = demo-git\n\tpkgver = 1.0.0\n\tpkgrel = 1\npkgname = demo-git\n' > "$SRCINFO"
if ( PKGNAME=demo-git AURGEN_AUR_PACKAGE=demo mode_aur_push ) >"$tmp/div-pkg.out" 2>"$tmp/div-pkg.err"; then
    fail "aur-push --package pushed from a diverged clone"
fi
grep -Fq "run aurgen aur-deploy --rollback --package demo to drop the local commits" "$tmp/div-pkg.err" \
    || fail "the diverged sibling hint dropped --package from the rollback" "$tmp/div-pkg.err"
grep -Fq "re-run aurgen aur --deploy" "$tmp/div-pkg.err" || fail "the diverged sibling hint named the wrong re-run" "$tmp/div-pkg.err"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$before" ]] || fail "the diverged sibling push changed HEAD"
[[ "$(git -C "$upstream" rev-parse master)" == "$upstream_before" ]] || fail "the diverged sibling push reached origin"
printf '# dirty\n' >> "$clone/PKGBUILD"
if ( PKGNAME=demo-git AURGEN_AUR_PACKAGE=demo mode_aur_push ) >"$tmp/dirty-pkg.out" 2>"$tmp/dirty-pkg.err"; then
    fail "aur-push --package pushed from a dirty clone"
fi
grep -Fq "then re-run aurgen aur-push --package demo" "$tmp/dirty-pkg.err" \
    || fail "the dirty sibling hint dropped --package from the retry" "$tmp/dirty-pkg.err"
cp -- "$tmp/srcinfo.saved" "$SRCINFO"
if ( mode_aur_push ) >/dev/null 2>"$tmp/dirty.err"; then
    fail "aur-push pushed from a dirty clone"
fi
grep -Fq "then re-run aurgen aur-push" "$tmp/dirty.err" || fail "the dirty clone hint does not name the retry" "$tmp/dirty.err"
if grep -Fq -- '--package' "$tmp/dirty.err"; then
    fail "the dirty clone hint named --package without one given" "$tmp/dirty.err"
fi
git -C "$clone" checkout -q -- PKGBUILD

# A -git sibling is regenerated and deployed by git mode, which reads pkgrel from the pulled clone,
# and -c keeps the config in every command.
# shellcheck source=../lib/aur-integration.sh
source "$ROOT/lib/aur-integration.sh"
( AURGEN_AUR_PACKAGE=demo-git AURGEN_CONFIG_FILE="$tmp/my conf.yaml" _aur_report_push_divergence "$tmp/aur/demo-git" origin demo-git ) 2>"$tmp/div-git.err"
cfg_cmd="aurgen -c $(printf '%q' "$tmp/my conf.yaml")"
grep -Fq "run $cfg_cmd aur-deploy --rollback --package demo-git to drop the local commits" "$tmp/div-git.err" \
    || fail "the -git divergence hint lost -c or --package" "$tmp/div-git.err"
grep -Fq "pull --ff-only and re-run $cfg_cmd git --deploy" "$tmp/div-git.err" \
    || fail "the -git divergence hint did not name git --deploy" "$tmp/div-git.err"
if grep -Fq 'aur --deploy' "$tmp/div-git.err"; then
    fail "the -git divergence hint names aur --deploy" "$tmp/div-git.err"
fi

# The real fetch made the remote tip available for a conclusive preview.
state=$(clone_state)
if ( dry_run=1 mode_aur_push ) >"$tmp/known.out" 2>"$tmp/known.err"; then
    fail "preview accepted known divergent history"
fi
grep -Fq 'has diverged from origin' "$tmp/known.err" || fail "preview did not report known divergence" "$tmp/known.err"
[[ "$(clone_state)" == "$state" ]] || fail "diverged preview changed the clone"

# deploy_to_aur names the rollback for the same diverged clone, not a pull that would abort.
export PKGBUILD="$tmp/proj/aur/PKGBUILD"
load_aur_integration_config >/dev/null 2>&1 || fail "load_aur_integration_config failed"
printf 'pkgname=demo\npkgver=1.0.0\npkgrel=1\n' > "$PKGBUILD"
if ( deploy_to_aur demo ) >"$tmp/dep-div.out" 2>"$tmp/dep-div.err"; then
    fail "deploy_to_aur ran on a diverged clone"
fi
grep -Fq "has diverged from origin" "$tmp/dep-div.err" || fail "deploy_to_aur did not report the diverged clone" "$tmp/dep-div.err"
grep -Fq "run aurgen aur-deploy --rollback, then" "$tmp/dep-div.err" || fail "deploy_to_aur did not name the rollback" "$tmp/dep-div.err"
# With a configured package the deploy pins its clone: aur/.SRCINFO may still name the sibling.
if ( PKGNAME=demo-git deploy_to_aur demo ) >"$tmp/dep-div-pkg.out" 2>"$tmp/dep-div-pkg.err"; then
    fail "deploy_to_aur ran on a diverged sibling clone"
fi
grep -Fq "run aurgen aur-deploy --rollback --package demo, then" "$tmp/dep-div-pkg.err" \
    || fail "deploy_to_aur did not pin the sibling clone in the rollback" "$tmp/dep-div-pkg.err"
grep -Fq "re-run aurgen aur --deploy" "$tmp/dep-div-pkg.err" || fail "deploy_to_aur named the wrong re-run" "$tmp/dep-div-pkg.err"

# A -git clone, diverged or only behind, is regenerated and deployed by git mode in one step: it
# reads pkgrel from the updated clone, so a co-maintainer's release is not outranked.
git_steps="re-run $cfg_cmd git --deploy"
if ( PKGNAME=demo AURGEN_CONFIG_FILE="$tmp/my conf.yaml" _aur_check_deploy_upstream "$clone" demo-git ) \
    >"$tmp/dep-div-git.out" 2>"$tmp/dep-div-git.err"; then
    fail "the deploy check accepted a diverged -git clone"
fi
grep -Fq "run $cfg_cmd aur-deploy --rollback --package demo-git, then" "$tmp/dep-div-git.err" \
    || fail "the diverged -git deploy hint lost -c or --package from the rollback" "$tmp/dep-div-git.err"
grep -Fq "pull --ff-only and $git_steps" "$tmp/dep-div-git.err" \
    || fail "the diverged -git deploy hint did not name git --deploy" "$tmp/dep-div-git.err"
behind="$tmp/aur-behind/demo-git"
git clone -q "$upstream" "$behind" || fail "cloning the behind -git fixture failed"
git -C "$behind" reset -q --hard HEAD~1 || fail "rewinding the behind -git fixture failed"
if ( PKGNAME=demo AURGEN_CONFIG_FILE="$tmp/my conf.yaml" _aur_check_deploy_upstream "$behind" demo-git read-only ) \
    >"$tmp/dep-behind-git.out" 2>"$tmp/dep-behind-git.err"; then
    fail "the deploy check accepted a -git clone behind origin"
fi
grep -Fq "is behind origin; run git -C $(printf '%q' "$behind") pull --ff-only, then $git_steps" "$tmp/dep-behind-git.err" \
    || fail "the behind -git deploy hint did not name git --deploy" "$tmp/dep-behind-git.err"
if grep -Fq 'aur --deploy' "$tmp/dep-div-git.err" "$tmp/dep-behind-git.err"; then
    fail "a -git deploy hint names aur --deploy" "$tmp/dep-div-git.err"
fi
# git mode reconciles only pkgrel, and the deploy compares pkgrel only at the same pkgver: a pulled
# release with another pkgver still needs the version review before the one-step deploy.
git_review="$git_steps (if the pulled release has another epoch or pkgver, run $cfg_cmd git first and check the versions $cfg_cmd aur-status prints)"
for err_file in "$tmp/div-git.err" "$tmp/dep-div-git.err" "$tmp/dep-behind-git.err"; do
    grep -Fq "$git_review" "$err_file" || fail "a -git hint lost the review for another pkgver" "$err_file"
done
if grep -Fq 'another epoch or pkgver' "$tmp/dep-div-pkg.err"; then
    fail "a release-package hint names the -git version review" "$tmp/dep-div-pkg.err"
fi

# aur-status names the rollback for the same diverged clone. Under -c it keeps the config,
# %q-quoted: run as printed without it, the rollback reads the default configuration and
# resets the clone its aur_repo_dir names. PKG_SOURCE=git skips the GitHub release probe.
hint_cfg="$tmp/hint cfg\\dir/aurgen.install.yaml"
hint_next="aurgen -c $(printf '%q' "$hint_cfg")"
st_rc=0
( PKG_SOURCE=git get_aur_status demo ) >"$tmp/st-div.out" 2>"$tmp/st-div.err" || st_rc=$?
(( st_rc == 3 )) || fail "aur-status exited $st_rc on a diverged clone instead of 3" "$tmp/st-div.out"
grep -Fq "the clone has diverged; run aurgen aur-deploy --rollback, then git -C $(printf '%q' "$clone") pull --ff-only" "$tmp/st-div.out" \
    || fail "aur-status changed the diverged clone hint without -c" "$tmp/st-div.out"
st_rc=0
( PKG_SOURCE=git AURGEN_CONFIG_FILE="$hint_cfg" get_aur_status demo ) >"$tmp/st-div-cfg.out" 2>"$tmp/st-div-cfg.err" || st_rc=$?
(( st_rc == 3 )) || fail "aur-status -c exited $st_rc on a diverged clone instead of 3" "$tmp/st-div-cfg.out"
grep -Fq "the clone has diverged; run $hint_next aur-deploy --rollback, then git -C $(printf '%q' "$clone") pull --ff-only" "$tmp/st-div-cfg.out" \
    || fail "aur-status -c dropped the config from the diverged clone rollback" "$tmp/st-div-cfg.out"

# A commit-only deploy (auto_push: false) of the -git sibling names the push for that clone:
# a bare aur-push acts on the clone aur/.SRCINFO names by then, and -c keeps the config.
git_up="$tmp/upstream-git.git"
git_clone="$tmp/aur/demo-git"
git init -q --bare -b master "$git_up"
git clone -q "$git_up" "$git_clone" 2>/dev/null
git -C "$git_clone" config user.email t@example.com
git -C "$git_clone" config user.name t
git -C "$git_clone" config commit.gpgsign false
git_srcinfo="$tmp/git-srcinfo"
printf 'pkgbase = demo-git\n\tpkgver = 1.0.0\n\tpkgrel = 1\npkgname = demo-git\n' > "$git_srcinfo"
# Usage: commit_only_deploy <name> <configured pkgname> <config file or "">
# Logs go to $tmp/<name>.out and .err.
commit_only_deploy() {
    local name="$1" configured="$2" config="$3"
    printf '# %s\n' "$name" >> "$PKGBUILD"
    ( AUR_AUTO_PUSH=false PKGNAME="$configured" AURGEN_CONFIG_FILE="$config" deploy_to_aur demo-git "$git_srcinfo" ) \
        >"$tmp/$name.out" 2>"$tmp/$name.err" || fail "the commit-only deploy $name failed" "$tmp/$name.err"
    grep -Fq "Committed changes to AUR repository" "$tmp/$name.out" || fail "the commit-only deploy $name committed nothing" "$tmp/$name.out"
}
commit_only_deploy dep-commit demo ""
grep -Fxq "[aur-integration] Auto-push disabled. Run 'aurgen aur-push --package demo-git' to push changes" "$tmp/dep-commit.out" \
    || fail "the commit-only deploy hint does not pin the -git clone" "$tmp/dep-commit.out"
commit_only_deploy dep-commit-cfg demo "$hint_cfg"
grep -Fxq "[aur-integration] Auto-push disabled. Run '$hint_next aur-push --package demo-git' to push changes" "$tmp/dep-commit-cfg.out" \
    || fail "the commit-only deploy hint lost -c or --package" "$tmp/dep-commit-cfg.out"
# A package that is no sibling of the configured one gets no --package, so the bare push acts on
# the clone aur/.SRCINFO names: while that is another package, no command is printed.
commit_only_deploy dep-commit-other other "$hint_cfg"
grep -Fxq "[aur-integration] Auto-push disabled. The commit stays in $git_clone; aur-push selects it only once aur/.SRCINFO names demo-git (it names demo now)" "$tmp/dep-commit-other.out" \
    || fail "the commit-only deploy hint did not wait for aur/.SRCINFO to select the clone" "$tmp/dep-commit-other.out"
if grep -Fq "aur-push'" "$tmp/dep-commit-other.out" "$tmp/dep-commit-other.err"; then
    fail "the commit-only deploy printed a push that aur/.SRCINFO points at another clone" "$tmp/dep-commit-other.out"
fi
saved_srcinfo=$(<"$SRCINFO")
cp -- "$git_srcinfo" "$SRCINFO"
commit_only_deploy dep-commit-other-saved other "$hint_cfg"
printf '%s\n' "$saved_srcinfo" > "$SRCINFO"
grep -Fxq "[aur-integration] Auto-push disabled. Run '$hint_next aur-push' to push changes" "$tmp/dep-commit-other-saved.out" \
    || fail "the commit-only deploy hint named --package for a package that is no sibling" "$tmp/dep-commit-other-saved.out"

# A refused deploy keeps the saved aur/.SRCINFO. When the regenerated recipe names a diverged clone
# that is no sibling of the configured package while the saved one names the -git sibling, a bare
# rollback would reset the -git clone: the refusal prints no runnable rollback, and both clones stay.
alt_clone="$tmp/aur/demo-alt"
cp -a -- "$clone" "$alt_clone"
git -C "$alt_clone" remote set-url origin "ssh://aur@aur.archlinux.org/demo-alt.git"
printf 'local work\n' > "$git_clone/notes.local"
alt_before=$(git -C "$alt_clone" rev-parse HEAD)
git_before=$(git -C "$git_clone" rev-parse HEAD)
git_status_before=$(git -C "$git_clone" status --porcelain)
printf 'pkgbase = demo-git\n\tpkgver = 1.0.0\n\tpkgrel = 1\npkgname = demo-git\n' > "$tmp/saved-git.srcinfo"
printf 'pkgbase = demo-alt\n\tpkgver = 1.0.0\n\tpkgrel = 1\npkgname = demo-alt\n' > "$tmp/alt.srcinfo"
if ( PKGNAME=demo SRCINFO="$tmp/saved-git.srcinfo" deploy_to_aur demo-alt "$tmp/alt.srcinfo" ) >"$tmp/dep-alt.out" 2>"$tmp/dep-alt.err"; then
    fail "deploy_to_aur ran on a diverged clone that is no sibling" "$tmp/dep-alt.out"
fi
grep -Fq "AUR clone $alt_clone has diverged from origin" "$tmp/dep-alt.err" \
    || fail "deploy_to_aur did not report the diverged demo-alt clone" "$tmp/dep-alt.err"
if grep -Fq "aurgen aur-deploy --rollback" "$tmp/dep-alt.err"; then
    fail "deploy_to_aur printed a rollback that aur/.SRCINFO points at the demo-git clone" "$tmp/dep-alt.err"
fi
grep -Fq "aur/.SRCINFO names demo-git, not demo-alt" "$tmp/dep-alt.err" \
    || fail "deploy_to_aur did not name the clone aur/.SRCINFO selects" "$tmp/dep-alt.err"
grep -Fq "Regenerate aur/.SRCINFO for demo-alt without --deploy (aurgen aur)" "$tmp/dep-alt.err" \
    || fail "deploy_to_aur did not explain the metadata selection" "$tmp/dep-alt.err"
[[ "$(git -C "$alt_clone" rev-parse HEAD)" == "$alt_before" ]] || fail "the refused deploy changed the demo-alt clone"
[[ "$(git -C "$git_clone" rev-parse HEAD)" == "$git_before" ]] || fail "the refused deploy changed the demo-git clone"
[[ "$(git -C "$git_clone" status --porcelain)" == "$git_status_before" && -f "$git_clone/notes.local" ]] \
    || fail "the refused deploy changed the demo-git clone's files"
# Once aur/.SRCINFO names demo-alt, the bare rollback acts on that clone and is printed again.
if ( PKGNAME=demo SRCINFO="$tmp/alt.srcinfo" deploy_to_aur demo-alt "$tmp/alt.srcinfo" ) >"$tmp/dep-alt2.out" 2>"$tmp/dep-alt2.err"; then
    fail "deploy_to_aur ran on a diverged clone that aur/.SRCINFO names" "$tmp/dep-alt2.out"
fi
grep -Fq "run aurgen aur-deploy --rollback, then git -C $(printf '%q' "$alt_clone") pull --ff-only" "$tmp/dep-alt2.err" \
    || fail "deploy_to_aur dropped the rollback for the clone aur/.SRCINFO names" "$tmp/dep-alt2.err"
rm -f -- "$git_clone/notes.local"

# aur-deploy's own commit-only line: the deploy library is stubbed, so only the mode's text is read.
# Usage: mode_hint <config file or "">
mode_hint() {
    local config="$1"
    (
        # shellcheck disable=SC2034 # Read by _aur_deploy_package.
        load_aur_integration_config() { AUR_AUTO_PUSH=false; }
        generate_srcinfo() { :; }
        # shellcheck disable=SC2034 # Read by _aur_deploy_package.
        deploy_to_aur() { AUR_PUSH_SUCCEEDED=false AUR_COMMIT_CREATED=true; }
        SRCINFO="$tmp/mode-srcinfo/.SRCINFO"
        mkdir -p -- "${SRCINFO%/*}" && cp -- "$git_srcinfo" "$SRCINFO" || exit 1
        PKGNAME=demo AURGEN_JSON=0 AURGEN_CONFIG_FILE="$config" _aur_deploy_package
    )
}
mode_hint "" >"$tmp/mode-commit.out" 2>"$tmp/mode-commit.err" || fail "the stubbed aur-deploy failed" "$tmp/mode-commit.err"
grep -Fxq "[aur-deploy] Run 'aurgen aur-push --package demo-git' to push to AUR" "$tmp/mode-commit.out" \
    || fail "aur-deploy's commit-only hint does not pin the -git clone" "$tmp/mode-commit.out"
mode_hint "$hint_cfg" >"$tmp/mode-commit-cfg.out" 2>"$tmp/mode-commit-cfg.err" || fail "the stubbed aur-deploy -c failed" "$tmp/mode-commit-cfg.err"
grep -Fxq "[aur-deploy] Run '$hint_next aur-push --package demo-git' to push to AUR" "$tmp/mode-commit-cfg.out" \
    || fail "aur-deploy's commit-only hint lost -c or --package" "$tmp/mode-commit-cfg.out"

# A known remote tip can still have missing parents in a shallow clone.
git -C "$clone" fetch -q --depth=1 origin
state=$(clone_state)
if ( dry_run=1 mode_aur_push ) >"$tmp/shallow.out" 2>"$tmp/shallow.err"; then
    fail "preview accepted incomplete ancestry in a shallow clone"
fi
grep -Fqi 'cannot verify ancestry' "$tmp/shallow.err" || fail "shallow preview did not report incomplete history" "$tmp/shallow.err"
[[ "$(clone_state)" == "$state" ]] || fail "shallow preview changed the clone"

# The docs must name origin/master, not @{u}, as what aur-deploy, aur-push and aur-status
# compare HEAD against; only --rollback requires @{u}.
# Usage: doc_section <file> <heading line>
doc_section() {
    awk -v h="$2" '
        $0 == h { level = index($0, " "); on = 1; print; next }
        on && /^#+ / && index($0, " ") <= level { exit }
        on { print }
    ' "$1"
}
if [[ -d "$ROOT/doc" ]]; then
    integ="$ROOT/doc/AUR-INTEGRATION.md" usage="$ROOT/doc/USAGE.md"
    for doc in "$integ" "$usage"; do
        for stale in '`origin/master` when no upstream is set' 'ahead of its upstream' 'ahead of the upstream' \
            'ahead of its tracked upstream' 'behind the branch it tracks'; do
            if grep -Fq -- "$stale" "$doc"; then
                fail "$doc still says HEAD is compared against @{u} first: $stale"
            fi
        done
    done
    for spec in "$integ|### \`aurgen aur-deploy\`|behind \`origin/master\`" \
        "$integ|### \`aurgen aur-push\`|ahead of \`origin/master\`" \
        "$integ|### \`aurgen aur-status\`|ahead of \`origin/master\`" \
        "$integ|### Dry Run Support|Nothing ahead of \`origin/master\`" \
        "$usage|#### \`aur-push\`|ahead of \`origin/master\`" \
        "$usage|#### \`aur-status\`|ahead of \`origin/master\`" \
        "$integ|### \`aurgen aur-status\`|\`@{u}\` is used only when \`origin/master\` has not been fetched" \
        "$usage|#### \`aur-status\`|\`@{u}\` is used only when \`origin/master\` has not been fetched" \
        "$integ|### \`aurgen aur-deploy\`|no valid \`@{u}\` tracking branch" \
        "$usage|#### \`--rollback\`|no valid \`@{u}\` tracking ref"; do
        IFS='|' read -r doc heading want <<< "$spec"
        section=$(doc_section "$doc" "$heading")
        [[ -n "$section" ]] || fail "$doc has no section $heading"
        grep -Fq -- "$want" <<< "$section" || fail "$doc section $heading does not say: $want"
    done
fi

# aur-deploy refuses a clone with uncommitted tracked changes (_aur_check_deploy_clean), so the
# dirty-clone advice must commit-and-push or discard first, never just rerun aur-deploy.
integ="$ROOT/doc/AUR-INTEGRATION.md"
if [[ -f "$integ" ]]; then
    section=$(doc_section "$integ" "### Dry Run Support")
    [[ -n "$section" ]] || fail "$integ has no section ### Dry Run Support"
    if grep -Eq -- 'commit the change or rerun `aurgen aur-deploy`|or (re)?run `aurgen aur-deploy`[.]' <<< "$section"; then
        fail "$integ ### Dry Run Support still offers a bare aur-deploy rerun for a dirty clone"
    fi
    for want in 'commit the change in the clone and rerun `aurgen aur-push`' \
        'discard it there' 'before rerunning `aurgen aur-deploy`'; do
        grep -Fq -- "$want" <<< "$section" || fail "$integ ### Dry Run Support does not say: $want"
    done
fi

# Discarding one edit must not drop unpushed commits or untracked files, nor reset another
# clone: the rollback (reset --hard, clean -fd, clone from aur/.SRCINFO) is not that, and
# checkout -- <file> keeps a staged edit, so the next push or deploy is refused again.
quick="$ROOT/doc/AUR-QUICK-REFERENCE.md"
if [[ -f "$integ" && -f "$quick" ]]; then
    dry=$(doc_section "$integ" "### Dry Run Support")
    dirty_advice=${dry#*A tracked file changed in the clone}
    [[ "$dirty_advice" != "$dry" ]] || fail "$integ ### Dry Run Support has no dirty-clone advice"
    srcinfo_entry=$(awk '$0 == "**.SRCINFO is out of date**" { on = 1 } on && /^$/ { exit } on { print }' "$integ")
    [[ -n "$srcinfo_entry" ]] || fail "$integ has no .SRCINFO is out of date entry"
    for advice in "$dirty_advice" "$srcinfo_entry"; do
        if grep -Fq -e 'aur-deploy --rollback' -e 'checkout -- ' <<< "$advice"; then
            fail "$integ still offers the rollback or checkout -- to discard a single edit: $advice"
        fi
        grep -Fq 'restore --source=HEAD --staged --worktree' <<< "$advice" \
            || fail "$integ does not discard a single edit with restore --source=HEAD --staged --worktree: $advice"
    done

    # A file written at the path of a staged `git rm` shows as untracked, yet the restore
    # replaces it with HEAD's copy, so both restore promises must carry that caveat.
    caveat='a file written at the path of a staged deletion'
    restore_line=$(grep -E '^- Either commit the changes manually' "$integ")
    grep -Fq -- "$caveat" <<< "$dirty_advice" \
        || fail "$integ ### Dry Run Support does not warn: $caveat"
    grep -Fq -- "$caveat" <<< "$restore_line" \
        || fail "$integ AUR clone has uncommitted changes does not warn: $caveat"

    # Run the documented command on a clone with a staged and an unstaged PKGBUILD edit,
    # an unstaged edit of another tracked file, one unpushed commit and one untracked file.
    documented=$(grep -o '`git -C <path> restore [^`]*`' <<< "$dirty_advice" | head -n 1)
    documented=${documented//\`/}
    [[ -n "$documented" ]] || fail "$integ ### Dry Run Support has no git -C <path> restore command"
    read -ra restore_cmd <<< "$documented"
    fixture="$tmp/restore-clone"
    git init -q --bare -b master "$tmp/restore-up.git"
    git clone -q "$tmp/restore-up.git" "$fixture" 2>/dev/null
    printf 'pkgname=demo\n' > "$fixture/PKGBUILD"
    printf 'notes\n' > "$fixture/NOTES"
    git -C "$fixture" add PKGBUILD NOTES && commit_in "$fixture" init
    git -C "$fixture" push -q origin HEAD:master
    printf '# unpushed\n' >> "$fixture/PKGBUILD"
    git -C "$fixture" add PKGBUILD && commit_in "$fixture" unpushed
    unpushed=$(git -C "$fixture" rev-parse HEAD)
    printf '# staged\n' >> "$fixture/PKGBUILD"
    git -C "$fixture" add PKGBUILD
    printf '# unstaged\n' >> "$fixture/PKGBUILD"
    printf '# other edit\n' >> "$fixture/NOTES"
    printf 'patch\n' > "$fixture/fix.patch"
    for i in "${!restore_cmd[@]}"; do
        case "${restore_cmd[i]}" in
            '<path>') restore_cmd[i]=$fixture ;;
            '<file>') restore_cmd[i]=PKGBUILD ;;
        esac
    done
    "${restore_cmd[@]}" 2>"$tmp/restore.err" || fail "the documented discard command failed: ${restore_cmd[*]}" "$tmp/restore.err"
    [[ -z "$(git -C "$fixture" status --porcelain --untracked-files=no -- PKGBUILD)" ]] \
        || fail "the documented discard command left PKGBUILD changes: ${restore_cmd[*]}"
    [[ "$(git -C "$fixture" status --porcelain --untracked-files=no)" == ' M NOTES' ]] \
        || fail "the documented discard command did not keep the edit of another tracked file: ${restore_cmd[*]}"
    grep -Fqx '# other edit' "$fixture/NOTES" || fail "the documented discard command dropped the NOTES edit"
    [[ "$(git -C "$fixture" rev-parse HEAD)" == "$unpushed" ]] || fail "the documented discard command dropped the unpushed commit"
    [[ -f "$fixture/fix.patch" ]] || fail "the documented discard command deleted an untracked file"

    entry=$(awk '$0 == "**AUR clone has uncommitted changes**" { on = 1 } on && /^$/ { exit } on { print }' "$integ")
    row=$(grep -F '| `aurgen aur-deploy --rollback` |' "$quick")
    [[ -n "$entry" ]] || fail "$integ has no AUR clone has uncommitted changes entry"
    [[ -n "$row" ]] || fail "$quick has no aur-deploy --rollback row"
    for want in 'resets every unpushed commit' 'deletes untracked files' '--package <name>' '--dry-run'; do
        grep -Fq -- "$want" <<< "$entry" || fail "$integ AUR clone has uncommitted changes does not say: $want"
        grep -Fq -- "$want" <<< "$row" || fail "$quick aur-deploy --rollback row does not say: $want"
    done
    grep -Fq -- '--untracked-files=no' <<< "$entry" \
        || fail "$integ AUR clone has uncommitted changes does not say only tracked changes trigger it"

    # A -c config can set its own aur_repo_dir, so a recovery command without the failed run's
    # -c resolves the default config's clone, and a rollback resets and cleans that one instead.
    common=$(doc_section "$integ" "### Common Issues")
    common_intro=$(awk '/^\*\*/ { exit } { print }' <<< "$common")
    grep -Fq -- 'needs the `-c <file>` of the run that failed' <<< "$common_intro" \
        || fail "$integ ### Common Issues does not say recovery commands need the failed run's -c <file>"
    for want in '`aurgen [-c <file>] --dry-run aur-deploy --rollback --package <name>`' \
        '`aurgen [-c <file>] aur-deploy --rollback --package <name>`'; do
        grep -Fq -- "$want" <<< "$entry" || fail "$integ AUR clone has uncommitted changes does not say: $want"
    done
    grep -Fq -- '-c <file>' <<< "$row" || fail "$quick aur-deploy --rollback row does not keep -c <file>"

    # After a deploy refusal the next step stays a redeploy (auto_push: false keeps its review);
    # committing must not be chained straight into an aur-push that publishes every pending commit.
    commit_line=$(grep -E '^- Either commit the changes manually' <<< "$entry")
    [[ -n "$commit_line" ]] || fail "$integ AUR clone has uncommitted changes no longer offers a manual commit"
    if grep -Fq 'aurgen aur-push' <<< "$commit_line"; then
        fail "$integ AUR clone has uncommitted changes chains the manual commit into aurgen aur-push"
    fi
    # Anywhere in the entry, an aur-push without --package acts on the clone aur/.SRCINFO
    # names, which can be the sibling of the refused clone.
    while IFS= read -r push_cmd; do
        [[ "$push_cmd" == *'--package <name>'* ]] \
            || fail "$integ AUR clone has uncommitted changes offers a bare aur-push: $push_cmd"
    done < <(grep -oE 'aurgen( \[-c <file>\])? aur-push[^`]*' <<< "$entry")
    deploy_line=$(grep -E '^- After a deploy refusal' <<< "$entry")
    [[ -n "$deploy_line" ]] || fail "$integ AUR clone has uncommitted changes has no advice after a deploy refusal"
    for want in '`aurgen [-c <file>] --deploy aur`' '`aurgen [-c <file>] --deploy git`' '`aurgen [-c <file>] aur-deploy`'; do
        grep -Fq -- "$want" <<< "$deploy_line" \
            || fail "$integ AUR clone has uncommitted changes does not rerun the refused deploy: $want"
    done
    if grep -Fq 'aur-push' <<< "$deploy_line"; then
        fail "$integ AUR clone has uncommitted changes follows a deploy refusal with aur-push: $deploy_line"
    fi
    push_line=$(grep -E '^- After an `aur-push` refusal' <<< "$entry")
    [[ -n "$push_line" ]] || fail "$integ AUR clone has uncommitted changes has no advice after an aur-push refusal"
    grep -Fq -- '`aurgen [-c <file>] aur-push --package <name>`' <<< "$push_line" \
        || fail "$integ AUR clone has uncommitted changes does not keep -c <file> and --package <name> in the push retry"

    # The .SRCINFO entry keeps a way to drop only an unstaged regeneration while a staged
    # .SRCINFO update survives, next to the HEAD restore that drops both.
    keep_staged="" drop_both=""
    while IFS= read -r documented; do
        documented=${documented//\`/}
        case "$documented" in
            *--staged*) drop_both=$documented ;;
            *'restore --worktree -- .SRCINFO') keep_staged=$documented ;;
        esac
    done < <(grep -o '`git -C <aur_repo_dir>/<package> restore [^`]*`' <<< "$srcinfo_entry")
    [[ -n "$keep_staged" ]] || fail "$integ .SRCINFO is out of date has no restore --worktree -- .SRCINFO for an unstaged regeneration"
    [[ -n "$drop_both" ]] || fail "$integ .SRCINFO is out of date has no HEAD restore that drops both versions"
    srcinfo_fixture="$tmp/srcinfo-clone"
    git init -q -b master "$srcinfo_fixture"
    printf 'pkgbase = demo\n' > "$srcinfo_fixture/.SRCINFO"
    git -C "$srcinfo_fixture" add .SRCINFO && commit_in "$srcinfo_fixture" init
    printf '# staged update\n' >> "$srcinfo_fixture/.SRCINFO"
    git -C "$srcinfo_fixture" add .SRCINFO
    staged_blob=$(git -C "$srcinfo_fixture" rev-parse :.SRCINFO)
    printf '# experimental regeneration\n' >> "$srcinfo_fixture/.SRCINFO"
    read -ra srcinfo_cmd <<< "${keep_staged//<aur_repo_dir>\/<package>/$srcinfo_fixture}"
    "${srcinfo_cmd[@]}" 2>"$tmp/srcinfo.err" || fail "the documented command failed: ${srcinfo_cmd[*]}" "$tmp/srcinfo.err"
    [[ -z "$(git -C "$srcinfo_fixture" diff --name-only)" ]] \
        || fail "the documented command kept the unstaged .SRCINFO regeneration: ${srcinfo_cmd[*]}"
    [[ "$(git -C "$srcinfo_fixture" rev-parse :.SRCINFO)" == "$staged_blob" ]] \
        || fail "the documented command dropped the staged .SRCINFO update: ${srcinfo_cmd[*]}"
    printf '# experimental regeneration\n' >> "$srcinfo_fixture/.SRCINFO"
    read -ra srcinfo_cmd <<< "${drop_both//<aur_repo_dir>\/<package>/$srcinfo_fixture}"
    "${srcinfo_cmd[@]}" 2>"$tmp/srcinfo.err" || fail "the documented command failed: ${srcinfo_cmd[*]}" "$tmp/srcinfo.err"
    [[ -z "$(git -C "$srcinfo_fixture" status --porcelain --untracked-files=no)" ]] \
        || fail "the documented command left a .SRCINFO change: ${srcinfo_cmd[*]}"

    # The error names no retry, so the entry's retry must keep the refused clone's selection: a bare
    # aur-push acts on the clone aur/.SRCINFO names, which after `--package <name>-git aur-push` is
    # the release clone (Nothing to push, exit 0) or a sibling commit published instead.
    retry_line=$(grep -E '^- To proceed: commit the regenerated file' <<< "$srcinfo_entry")
    [[ -n "$retry_line" ]] || fail "$integ .SRCINFO is out of date no longer says how to proceed after regenerating"
    if grep -Fq '`aurgen aur-push`' <<< "$retry_line"; then
        fail "$integ .SRCINFO is out of date retries with a bare aurgen aur-push: $retry_line"
    fi
    for want in 'the same command that failed' '`aurgen [-c <file>] aur-push [--package <name>]`' \
        'keeping `--package <name>`'; do
        grep -Fq -- "$want" <<< "$retry_line" \
            || fail "$integ .SRCINFO is out of date retry does not say: $want"
    done
fi

# Run a documented rollback preview and rollback through the CLI with an alternate config, a
# diverged demo-git clone and a release clone with an unpushed commit, an edit and an untracked
# patch that aur/.SRCINFO still names. Only the refused demo-git clone may change.
# Usage: exercise_documented_rollback <doc> <preview template> <rollback template>
exercise_documented_rollback() {
    local doc=$1 rb_preview=$2 rb_real=$3 label rec rec_proj rec_clones rec_cfg name
    local git_published release_before refused_before
    label=$(basename -- "$doc" .md)
    rec="$tmp/recovery-$label"
    rec_proj="$rec/proj" rec_clones="$rec/alt clones" rec_cfg="$rec/alt conf.yaml"
    mkdir -p "$rec_proj/aur" "$rec_clones" "$rec/default-clones"
    git init -q -b main "$rec_proj"
    git -C "$rec_proj" remote add origin "https://github.com/example/demo.git"
    # Without -c the rollback would read the default config and find no clone there.
    printf 'aur_integration:\n  aur_repo_dir: %s\n' "$rec/default-clones" > "$rec_proj/aur/aurgen.install.yaml"
    printf 'aur_integration:\n  aur_repo_dir: "%s"\n' "$rec_clones" > "$rec_cfg"
    printf 'pkgbase = demo\n\tpkgver = 1.0.0\n\tpkgrel = 1\npkgname = demo\n' > "$rec_proj/aur/.SRCINFO"
    for name in demo demo-git; do
        git init -q --bare -b master "$rec/$name.git"
        git clone -q "$rec/$name.git" "$rec_clones/$name" 2>/dev/null
        printf 'pkgname=%s\n' "$name" > "$rec_clones/$name/PKGBUILD"
        git -C "$rec_clones/$name" add PKGBUILD && commit_in "$rec_clones/$name" init
        git -C "$rec_clones/$name" push -q -u origin master 2>/dev/null || fail "could not publish the $name fixture"
    done
    # The refused -git clone: a co-maintainer pushed, the clone has its own commit and a stray file.
    git clone -q "$rec/demo-git.git" "$rec/co-maintainer" 2>/dev/null
    printf 'note\n' > "$rec/co-maintainer/NOTES"
    git -C "$rec/co-maintainer" add NOTES && commit_in "$rec/co-maintainer" "co-maintainer"
    git -C "$rec/co-maintainer" push -q origin master
    printf '# refused\n' >> "$rec_clones/demo-git/PKGBUILD"
    git -C "$rec_clones/demo-git" add PKGBUILD && commit_in "$rec_clones/demo-git" refused
    git -C "$rec_clones/demo-git" fetch -q origin
    printf 'stray\n' > "$rec_clones/demo-git/stray.txt"
    git_published=$(git -C "$rec/demo-git.git" rev-parse master)
    # The release clone: an unpushed commit, an uncommitted edit and an untracked file.
    printf '# release work\n' >> "$rec_clones/demo/PKGBUILD"
    git -C "$rec_clones/demo" add PKGBUILD && commit_in "$rec_clones/demo" "release work"
    printf '# uncommitted\n' >> "$rec_clones/demo/PKGBUILD"
    printf 'patch\n' > "$rec_clones/demo/release.patch"
    release_state() {
        git -C "$rec_clones/demo" rev-parse HEAD
        git -C "$rec_clones/demo" status --porcelain
        cat -- "$rec_clones/demo/PKGBUILD" "$rec_clones/demo/release.patch"
    }
    release_before=$(release_state)
    refused_before=$(git -C "$rec_clones/demo-git" rev-parse HEAD)

    # Usage: run_documented <template> <log name>
    run_documented() {
        local -a words cmd=()
        local word
        read -ra words <<< "$1"
        for word in "${words[@]}"; do
            case "$word" in
                aurgen) cmd+=("$ROOT/bin/aurgen") ;;
                '[-c') cmd+=(-c) ;;
                '<file>]') cmd+=("$rec_cfg") ;;
                '<package>') cmd+=(demo-git) ;;
                *) cmd+=("$word") ;;
            esac
        done
        (
            cd "$rec_proj" || exit 1
            unset AUR_DIR SRCINFO PKGBUILD OUT_DIR PKGNAME AURGEN_ROLLBACK AURGEN_AUR_PACKAGE AURGEN_CONFIG_FILE \
                dry_run color_enabled LIB_INSTALL_DIR AURGEN_ERROR_LOG AURGEN_LOG _AURGEN_LOCK_FD
            AURGEN_NON_INTERACTIVE=1 "${cmd[@]}" </dev/null
        ) >"$tmp/$2.out" 2>"$tmp/$2.err"
    }
    run_documented "$rb_preview" "rec-$label-preview" \
        || fail "$doc rollback preview failed: $rb_preview" "$tmp/rec-$label-preview.err"
    grep -Fq "Would reset 1 unpushed commit(s) to origin/master in $rec_clones/demo-git" "$tmp/rec-$label-preview.out" \
        || fail "$doc rollback preview did not name the refused clone: $rb_preview" "$tmp/rec-$label-preview.out"
    [[ "$(git -C "$rec_clones/demo-git" rev-parse HEAD)" == "$refused_before" && -f "$rec_clones/demo-git/stray.txt" ]] \
        || fail "$doc rollback preview changed the refused clone"
    [[ "$(release_state)" == "$release_before" ]] || fail "$doc rollback preview changed the release clone"
    run_documented "$rb_real" "rec-$label-real" || fail "$doc rollback failed: $rb_real" "$tmp/rec-$label-real.err"
    [[ "$(git -C "$rec_clones/demo-git" rev-parse HEAD)" == "$git_published" ]] \
        || fail "$doc rollback did not reset the refused demo-git clone: $rb_real" "$tmp/rec-$label-real.out"
    [[ -z "$(git -C "$rec_clones/demo-git" status --porcelain)" ]] \
        || fail "$doc rollback left files in the refused demo-git clone: $rb_real"
    [[ "$(release_state)" == "$release_before" ]] \
        || fail "$doc rollback reset the release clone aur/.SRCINFO names: $rb_real"
}

# A refused `aurgen -c <file> --pull --deploy git` leaves aur/.SRCINFO naming the release package,
# so a rollback without --package resets the release clone and deletes its untracked files while the
# diverged -git clone stays. Run the documented recovery through the CLI with an alternate config.
if [[ -f "$integ" ]]; then
    behind_entry=$(awk '$0 == "**AUR clone is behind origin**" { on = 1 } on && /^$/ { exit } on { print }' "$integ")
    [[ -n "$behind_entry" ]] || fail "$integ has no AUR clone is behind origin entry"
    # Every rollback the entry offers keeps the failed run's -c, and every real rollback recipe in
    # the guide pins the refused clone. Only a preview may leave the selection to aur/.SRCINFO, for
    # a package base --package cannot name.
    while IFS= read -r rb_cmd; do
        [[ "$rb_cmd" == *'[-c <file>]'* ]] || fail "$integ offers a rollback without the failed run's -c <file>: $rb_cmd"
    done < <(grep -oE '`aurgen [^`]*aur-deploy --rollback[^`]*`' <<< "$behind_entry")
    rb_count=0
    while IFS= read -r rb_cmd; do
        rb_count=$((rb_count + 1))
        [[ "$rb_cmd" == *--dry-run* || "$rb_cmd" == *'--package <'* ]] \
            || fail "$integ offers a destructive rollback without --package: $rb_cmd"
    done < <(grep -oE '`aurgen \[-c <file>\] [^`]*aur-deploy --rollback[^`]*`' "$integ")
    (( rb_count >= 6 )) || fail "$integ lost its -c <file> rollback recipes ($rb_count found)"
    rb_line=$(grep -E '^- A diverged clone needs a rollback first' <<< "$behind_entry")
    [[ -n "$rb_line" ]] || fail "$integ AUR clone is behind origin does not say how to roll back a diverged clone"
    rb_preview="" rb_real=""
    while IFS= read -r rb_cmd; do
        rb_cmd=${rb_cmd//\`/}
        case "$rb_cmd" in
            *--dry-run*) rb_preview=$rb_cmd ;;
            *) rb_real=$rb_cmd ;;
        esac
    done < <(grep -oE '`aurgen [^`]*aur-deploy --rollback[^`]*`' <<< "$rb_line")
    [[ -n "$rb_preview" && -n "$rb_real" ]] || fail "$integ does not name both the rollback preview and the rollback: $rb_line"
    grep -Fq 'check that it names `<aur_repo_dir>/<package>`' <<< "$rb_line" \
        || fail "$integ does not say to check the clone the rollback preview names: $rb_line"
    outside_line=$(grep -E '^- When the refused package is neither' <<< "$behind_entry")
    for want in "grep -Fx 'pkgbase = <package>' aur/.SRCINFO" 'only when the preview names `<aur_repo_dir>/<package>`'; do
        grep -Fq -- "$want" <<< "$outside_line" \
            || fail "$integ does not say how to check aur/.SRCINFO before a rollback outside the sibling pair: $want"
    done
    grep -Fq 'No valid upstream tracking branch (@{u})' <<< "$behind_entry" \
        || fail "$integ AUR clone is behind origin dropped the recovery for a clone without a valid upstream"

    exercise_documented_rollback "$integ" "$rb_preview" "$rb_real"
fi

# doc/USAGE.md shows the same pair as runnable lines: both keep the failed run's -c and pin the
# refused clone, the preview comes first, and other package bases keep the verified fallback.
usage="$ROOT/doc/USAGE.md"
if [[ -f "$usage" ]]; then
    rb_section=$(doc_section "$usage" '#### `--rollback`')
    [[ -n "$rb_section" ]] || fail "$usage has no --rollback section"
    rb_lines=()
    while IFS= read -r rb_cmd; do
        rb_lines+=("$rb_cmd")
    done < <(awk '/^```bash$/ { on = 1; next } on && /^```$/ { exit } on { print }' <<< "$rb_section")
    (( ${#rb_lines[@]} == 2 )) || fail "$usage --rollback example is not one preview and one rollback: ${rb_lines[*]}"
    rb_preview=${rb_lines[0]} rb_real=${rb_lines[1]}
    [[ "$rb_preview" == *--dry-run* && "$rb_real" != *--dry-run* ]] \
        || fail "$usage --rollback example does not preview before the rollback: ${rb_lines[*]}"
    for rb_cmd in "$rb_preview" "$rb_real"; do
        [[ "$rb_cmd" == 'aurgen [-c <file>] '* && "$rb_cmd" == *' --package <package>'* ]] \
            || fail "$usage --rollback example does not keep -c <file> and --package <package>: $rb_cmd"
    done
    for want in 'check that the preview names `<aur_repo_dir>/<package>`' \
        'the configured package `<name>` or its `<name>-git` sibling' \
        "grep -Fx 'pkgbase = <package>' aur/.SRCINFO" \
        'only when the preview names `<aur_repo_dir>/<package>`'; do
        grep -Fq -- "$want" <<< "$rb_section" || fail "$usage --rollback section does not say: $want"
    done
    exercise_documented_rollback "$usage" "$rb_preview" "$rb_real"
fi

# Finding 10: an unborn AUR clone whose remote now has commits reports "behind origin"
# rather than corrupt Git objects, in both fetch and read-only upstream checks.
(
    unborn_up="$tmp/unborn-up.git"
    unborn_clone="$tmp/unborn-aur/demo"
    unborn_other="$tmp/unborn-other"
    git init -q --bare -b master "$unborn_up"
    git clone -q "$unborn_up" "$unborn_clone" 2>/dev/null
    git clone -q "$unborn_up" "$unborn_other" 2>/dev/null
    printf 'pkgname=demo\n' > "$unborn_other/PKGBUILD"
    git -C "$unborn_other" add PKGBUILD && commit_in "$unborn_other" "first upstream"
    git -C "$unborn_other" push -q origin HEAD:master
    # shellcheck source=../lib/aur-integration.sh
    source "$ROOT/lib/aur-integration.sh"
    # shellcheck disable=SC2034 # Read by _aur_check_deploy_upstream
    AUR_REPO_DIR="$tmp/unborn-aur" AUR_AUTO_PUSH="false"
    for mode in read-only fetch; do
        if _aur_check_deploy_upstream "$unborn_clone" demo "$mode" >|"$tmp/unborn-$mode.out" 2>|"$tmp/unborn-$mode.err"; then
            fail "unborn clone behind origin passed ($mode)"
        fi
        grep -Fq "AUR clone $unborn_clone is behind origin" "$tmp/unborn-$mode.err" \
            || fail "unborn clone did not report behind origin ($mode)" "$tmp/unborn-$mode.err"
        if grep -Fq "Cannot verify ancestry" "$tmp/unborn-$mode.err"; then
            fail "unborn clone misreported corrupt Git objects ($mode)" "$tmp/unborn-$mode.err"
        fi
    done
) || exit 1

echo "PASS test-aur-push-diverged.sh"
