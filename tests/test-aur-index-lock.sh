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
tmp="$(mktemp -d)"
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

echo "PASS test-aur-index-lock.sh"
