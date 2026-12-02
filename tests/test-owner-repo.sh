#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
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
for override in '' release-team; do
    if ! (
        cd "$homepage_repo" || exit 1
        GH_USER="$override" "$ROOT/bin/aurgen" -n --dry-run git
    ) >"$tmp/homepage.out" 2>"$tmp/homepage.err"; then
        fail "aurgen git failed with a GitHub homepage" "$tmp/homepage.err"
    fi
    grep -Fxq "url='https://github.com/docs-team/manual'" "$pkgbuild" || fail "git PKGBUILD dropped the configured homepage" "$pkgbuild"
    grep -Fxq "source=(\"git+https://github.com/${override:-team}/tool.git#branch=master\")" "$pkgbuild" || fail "expected git source from ${override:-team}/tool" "$pkgbuild"
done

bad="$tmp/bad"
init_repo "$bad" "https://github.com/someone/tmux.git"
cat > "$bad/aur/PKGBUILD.0" <<'EOF'
pkgname=tmux
pkgver=1.0.0
pkgrel=1
pkgdesc='terminal multiplexer'
arch=('x86_64')
url='https://github.com/tmux/tmux'
license=('GPL-3.0-or-later')
source=('https://github.com/tmux/tmux/archive/refs/tags/1.0.0.tar.gz')
EOF
rm -f "$bad/aur/.PKGBUILD.0.stamp"

if (
    cd "$bad" || exit 1
    "$ROOT/bin/aurgen" -n --dry-run git
) >"$tmp/bad.out" 2>"$tmp/bad.err"; then
    fail "PKGBUILD.0 owner that disagrees with origin should be refused" "$tmp/bad.err"
fi
grep -F -q 'Aborting due to invalid GH_USER configuration' "$tmp/bad.err" || fail "missing GH_USER abort" "$tmp/bad.err"

# An owner with shell syntax must stop before PKGBUILD lines carry it into makepkg.
evil="$tmp/evil"
init_repo "$evil" "https://github.com/someone/tmux.git"
cat > "$evil/aur/PKGBUILD.0" <<'EOF'
pkgname=tmux
pkgver=1.0.0
pkgrel=1
pkgdesc='terminal multiplexer'
arch=('x86_64')
url='https://github.com/`touch${IFS}pwned`/tmux'
license=('GPL-3.0-or-later')
source=('https://github.com/tmux/tmux/archive/refs/tags/1.0.0.tar.gz')
EOF
rm -f "$evil/aur/.PKGBUILD.0.stamp"
if (cd "$evil" && "$ROOT/bin/aurgen" -n --dry-run git) >"$tmp/evil.out" 2>"$tmp/evil.err"; then
    fail "an owner with a backtick was accepted" "$tmp/evil.err"
fi
grep -F -q 'Invalid GitHub owner' "$tmp/evil.err" || fail "missing invalid owner error" "$tmp/evil.err"
[[ ! -e "$evil/pwned" && ! -e "$evil/aur/pwned" && ! -e "$evil/aur/dry-run/pwned" ]] || fail "the owner's command substitution ran"

