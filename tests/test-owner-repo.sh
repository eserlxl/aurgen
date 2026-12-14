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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-owner-repo.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() {
    echo "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        echo "--- $2 ---"
        cat "$2"
    fi
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub" || exit 1
printf '#!/bin/bash\nexit 0\n' > "$stub/gh" || exit 1
chmod +x "$stub/gh" || exit 1
# The url check needs no real makepkg; keep the host's out of it.
printf '#!/bin/bash\nexit 0\n' > "$stub/makepkg" || exit 1
chmod +x "$stub/makepkg" || exit 1

export PATH="$stub:$PATH"
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" GNUPGHOME="$tmp/gnupg"
export XDG_CACHE_HOME="$tmp/cache"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" || exit 1
mkdir -m 700 "$GNUPGHOME" || exit 1
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CHROOT_DIR AURGEN_CONFIG_FILE GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    AURGEN_LOG AURGEN_ERROR_LOG DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO

init_repo() {
    local repo="$1"
    local origin="$2"
    mkdir -p "$repo" || exit 1
    cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$repo/" || exit 1
    git -C "$repo" init -q -b master || exit 1
    git -C "$repo" config user.email "t@example.com" || exit 1
    git -C "$repo" config user.name "t" || exit 1
    git -C "$repo" config commit.gpgsign false || exit 1
    git -C "$repo" remote add origin "$origin" || exit 1
    git -C "$repo" add -A || exit 1
    git -C "$repo" commit -q -m init || exit 1
}

repo="$tmp/src"
init_repo "$repo" "https://github.com/tmux/tmux.git"

if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n --dry-run git
) >"$tmp/git.out" 2>"$tmp/git.err"; then
    fail "aurgen git failed for owner==repo" "$tmp/git.err"
fi
grep -qx "url='https://github.com/tmux/tmux'" "$repo/aur/dry-run/PKGBUILD.0" || fail "url should be the tmux repository" "$repo/aur/dry-run/PKGBUILD.0"
[[ ! -e "$repo/aur/PKGBUILD.0" ]] || fail "dry-run wrote aur/PKGBUILD.0"

homepage_repo="$tmp/homepage"
init_repo "$homepage_repo" "https://github.com/team/tool.git"
cat > "$homepage_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  url: https://github.com/docs-team/manual
EOF
pkgbuild="$homepage_repo/aur/dry-run/PKGBUILD"
# An explicit owner can have the same name as the repository.
for override in '' release-team tool; do
    if ! (
        cd "$homepage_repo" || exit 1
        GH_USER="$override" "$ROOT/bin/aurgen" -n --dry-run git
    ) >"$tmp/homepage.out" 2>"$tmp/homepage.err"; then
        fail "aurgen git failed with a GitHub homepage" "$tmp/homepage.err"
    fi
    grep -Fxq "url='https://github.com/docs-team/manual'" "$pkgbuild" || fail "git PKGBUILD dropped the configured homepage" "$pkgbuild"
    grep -Fxq "source=(\"git+https://github.com/${override:-team}/tool.git#branch=master\")" "$pkgbuild" || fail "expected git source from ${override:-team}/tool" "$pkgbuild"
done

fork="$tmp/fork"
init_repo "$fork" "git@github.com:someone/tmux.git"
cat > "$fork/aur/PKGBUILD.0" <<'EOF'
pkgname=tmux
pkgver=1.0.0
pkgrel=1
pkgdesc='terminal multiplexer'
arch=('x86_64')
url='https://github.com/tmux/tmux'
license=('GPL-3.0-or-later')
source=('https://github.com/tmux/tmux/archive/refs/tags/1.0.0.tar.gz')
EOF

check_init_repo() {
    local expected="$1"
    shift
    if ! (
        cd "$fork" || exit 1
        export LIB_INSTALL_DIR="$ROOT/lib" AURGEN_MODE=git dry_run=1
        export AURGEN_LOG=/dev/null AURGEN_ERROR_LOG=/dev/null
        export REPO_URL="https://github.com/unrelated/other.git"
        # shellcheck source=../lib/init.sh
        source "$ROOT/lib/init.sh"
        aurgen_init "$@"
        printf '%s/%s\n' "$GH_USER" "$REPO_NAME"
    ) >"$tmp/init.out" 2>"$tmp/init.err"; then
        fail "direct initialization of a fork failed" "$tmp/init.err"
    fi
    grep -Fxq "$expected" "$tmp/init.out" || fail "expected initialization to select $expected" "$tmp/init.out"
}

check_init_repo someone/tmux
check_init_repo checked/Tool '' 'https://github.com/checked/Tool.git'

# Validate the selected owner for both the origin and an override.
git -C "$fork" remote set-url origin "https://github.com/bad_owner/tmux.git" || exit 1
for override in '' 'bad/override'; do
    if (cd "$fork" && GH_USER="$override" "$ROOT/bin/aurgen" -n --dry-run git) >"$tmp/bad.out" 2>"$tmp/bad.err"; then
        fail "an invalid GitHub owner was accepted" "$tmp/bad.out"
    fi
    grep -Fq "Invalid GitHub owner '${override:-bad_owner}'" "$tmp/bad.err" || fail "missing invalid owner error" "$tmp/bad.err"
done

# GH_USER only overrides the owner; it does not lift the GitHub origin requirement.
gitlab="$tmp/gitlab"
init_repo "$gitlab" "https://gitlab.com/someone/tool.git"
if (cd "$gitlab" && GH_USER=someone "$ROOT/bin/aurgen" -n --dry-run git) >"$tmp/gitlab.out" 2>"$tmp/gitlab.err"; then
    fail "GH_USER let a non-GitHub origin through" "$tmp/gitlab.out"
fi
grep -Fq "only supports GitHub projects" "$tmp/gitlab.err" || fail "missing GitHub-only error with GH_USER set" "$tmp/gitlab.err"
[[ ! -e "$gitlab/aur/dry-run/PKGBUILD.0" ]] || fail "a non-GitHub origin with GH_USER generated aur/dry-run/PKGBUILD.0"

# Release archives before package.keep listed doc/ export-ignored the guides, so an exported source tree may lack them.
for guide in doc/AUR.md doc/USAGE.md; do
    if [[ ! -f "$ROOT/$guide" ]]; then
        printf 'SKIP: %s absent (exported source tree), GH_USER guide row not run\n' "$guide"
        continue
    fi
    if grep -Fn 'Without `GH_USER`, the modes that generate a PKGBUILD stop' "$ROOT/$guide"; then
        fail "$guide still says only generating modes stop without GH_USER"
    fi
    grep -Fq '`GH_USER` only overrides the owner' "$ROOT/$guide" || fail "$guide does not say GH_USER only overrides the owner"
done

