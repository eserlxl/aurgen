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
tmp="$(mktemp -d)"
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
unset AURGEN_CONFIG_FILE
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
    "git-receive-pack '/demo.git'"|"git-upload-pack '/demo.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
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
grep -Fq "aurgen aur-deploy --rollback" "$tmp/div.err" || fail "the diverged clone hint does not name the rollback" "$tmp/div.err"
[[ "$(git -C "$clone" rev-parse HEAD)" == "$before" ]] || fail "the diverged clone's HEAD changed"
[[ "$(git -C "$upstream" rev-parse master)" == "$upstream_before" ]] || fail "the diverged push reached origin"

# The real fetch made the remote tip available for a conclusive preview.
state=$(clone_state)
if ( dry_run=1 mode_aur_push ) >"$tmp/known.out" 2>"$tmp/known.err"; then
    fail "preview accepted known divergent history"
fi
grep -Fq 'has diverged from origin' "$tmp/known.err" || fail "preview did not report known divergence" "$tmp/known.err"
[[ "$(clone_state)" == "$state" ]] || fail "diverged preview changed the clone"

# deploy_to_aur names the rollback for the same diverged clone, not a pull that would abort.
export PKGBUILD="$tmp/proj/aur/PKGBUILD"
# shellcheck source=../lib/aur-integration.sh
source "$ROOT/lib/aur-integration.sh"
load_aur_integration_config >/dev/null 2>&1 || fail "load_aur_integration_config failed"
printf 'pkgname=demo\npkgver=1.0.0\npkgrel=1\n' > "$PKGBUILD"
if ( deploy_to_aur demo ) >"$tmp/dep-div.out" 2>"$tmp/dep-div.err"; then
    fail "deploy_to_aur ran on a diverged clone"
fi
grep -Fq "has diverged from origin" "$tmp/dep-div.err" || fail "deploy_to_aur did not report the diverged clone" "$tmp/dep-div.err"
grep -Fq "aurgen aur-deploy --rollback" "$tmp/dep-div.err" || fail "deploy_to_aur did not name the rollback" "$tmp/dep-div.err"

# A known remote tip can still have missing parents in a shallow clone.
git -C "$clone" fetch -q --depth=1 origin
state=$(clone_state)
if ( dry_run=1 mode_aur_push ) >"$tmp/shallow.out" 2>"$tmp/shallow.err"; then
    fail "preview accepted incomplete ancestry in a shallow clone"
fi
grep -Fqi 'cannot verify ancestry' "$tmp/shallow.err" || fail "shallow preview did not report incomplete history" "$tmp/shallow.err"
[[ "$(clone_state)" == "$state" ]] || fail "shallow preview changed the clone"

echo "PASS test-aur-push-diverged.sh"
