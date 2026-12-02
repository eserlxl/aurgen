#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# A dry run writes under aur/dry-run/ and leaves published files byte-identical.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-dry-run.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" GNUPGHOME="$tmp/gnupg"
export XDG_CACHE_HOME="$tmp/cache" AURGEN_LOG="$tmp/aurgen.log" AURGEN_ERROR_LOG="$tmp/aurgen-error.log"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
mkdir -m 700 "$GNUPGHOME"
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

fail() {
    printf '%s\n' "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat "$2"
    fi
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub"
printf '#!/bin/bash\nif [[ "${1:-}" == --printsrcinfo ]]; then\n    printf "pkgbase = tmpcleaner\\n"\nfi\nexit 0\n' > "$stub/makepkg"
printf '#!/bin/bash\nexit 0\n' > "$stub/updpkgsums"
printf '#!/bin/bash\nexit 0\n' > "$stub/curl"
printf '#!/bin/bash\nexit 0\n' > "$stub/gh"
chmod +x "$stub/makepkg" "$stub/updpkgsums" "$stub/curl" "$stub/gh"

repo="$tmp/repo"
mkdir -p "$repo"
cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$repo/"
git -C "$repo" init -q -b main
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" config commit.gpgsign false
printf '*.txt text\n' > "$repo/.gitattributes"
cp "$repo/.gitattributes" "$tmp/gitattributes.orig"
git -C "$repo" add -A
git -C "$repo" commit -q -m init
git -C "$repo" remote add origin "https://github.com/eserlxl/tmpCleaner.git"

printf 'published pkgbuild\n' > "$repo/aur/PKGBUILD"
printf 'published srcinfo\n' > "$repo/aur/.SRCINFO"
printf 'published scriptlet\n' > "$repo/aur/published.install"
cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.orig"
cp "$repo/aur/.SRCINFO" "$tmp/SRCINFO.orig"

export PATH="$stub:$PATH"
export XDG_STATE_HOME="$tmp/state"
mkdir -p "$XDG_STATE_HOME"

run_dry() {
    local name="$1"
    shift
    if ! (cd "$repo" && "$ROOT/bin/aurgen" -n "$@") >"$tmp/$name.out" 2>"$tmp/$name.err"; then
        fail "dry-run $name failed" "$tmp/$name.err"
    fi
}

assert_no_aur_templates() {
    cmp -s "$tmp/gitattributes.orig" "$repo/.gitattributes" || fail ".gitattributes changed during dry-run/test initialization" "$repo/.gitattributes"
    local f
    for f in PKGBUILD.0 PKGBUILD.0.bak .PKGBUILD.0.stamp PKGBUILD.HEADER aurgen.install.yaml.example linux-tmpcleaner.install; do
        [[ ! -e "$repo/aur/$f" ]] || fail "initialization created aur/$f" "$repo/aur/$f"
    done
}

assert_published_files() {
    cmp -s "$tmp/PKGBUILD.orig" "$repo/aur/PKGBUILD" || fail "published PKGBUILD changed" "$repo/aur/PKGBUILD"
    cmp -s "$tmp/SRCINFO.orig" "$repo/aur/.SRCINFO" || fail "published .SRCINFO changed" "$repo/aur/.SRCINFO"
    cmp -s <(printf 'published scriptlet\n') "$repo/aur/published.install" || fail "published scriptlet changed"
}

assert_published() {
    assert_published_files
    assert_no_aur_templates
    [[ -f "$repo/aur/dry-run/PKGBUILD" ]] || fail "aur/dry-run/PKGBUILD was not written"
    [[ -f "$repo/aur/dry-run/PKGBUILD.0" ]] || fail "aur/dry-run/PKGBUILD.0 was not written"
    [[ -f "$repo/aur/dry-run/.PKGBUILD.0.stamp" ]] || fail "aur/dry-run/.PKGBUILD.0.stamp was not written"
    [[ -s "$repo/aur/dry-run/.SRCINFO" ]] || fail "aur/dry-run/.SRCINFO was not written or is empty"
    # The scriptlet the dry-run PKGBUILD names must sit next to it; stale copies go.
    local named
    named=$(sed -n "s/^install=['\"]\{0,1\}\([^'\"]*\)['\"]\{0,1\}$/\1/p" "$repo/aur/dry-run/PKGBUILD" | head -n 1)
    if [[ -n "$named" ]]; then
        [[ -f "$repo/aur/dry-run/$named" ]] || fail "aur/dry-run/PKGBUILD names $named but the file is missing" "$repo/aur/dry-run/PKGBUILD"
    fi
    [[ ! -e "$repo/aur/dry-run/stale.install" ]] || fail "a stale aur/dry-run/stale.install survived the dry-run cleanup"
    grep -qF 'pkgbase = ' "$repo/aur/dry-run/.SRCINFO" || fail "aur/dry-run/.SRCINFO is missing pkgbase"
    local stray
    stray=$(find "$repo" -path "$repo/aur/dry-run" -prune -o -type f \( -name '*.tar.gz' -o -name '*.tar.gz.sig' -o -name '*.tar.gz.asc' -o -name '*.pkg.tar.*' \) -print)
    [[ -z "$stray" ]] || fail "generated archive outside aur/dry-run/: $stray"
}

expect_unsafe_dir() {
    local dir="$1"
    shift
    if (cd "$repo" && "$ROOT/bin/aurgen" -n "$@") >"$tmp/unsafe.out" 2>&1; then
        fail "aurgen $* accepted the linked output directory $dir"
    fi
    grep -Fq "output directory '$dir'" "$tmp/unsafe.out" || fail "aurgen $* did not identify $dir" "$tmp/unsafe.out"
    [[ ! -e "$repo/aur/.gitignore" && ! -e "$repo/aur/.aurgen.lock" && ! -e "$dir/.aurgen.lock" ]] ||
        fail "aurgen $* wrote an ignore file or lock before rejecting $dir"
}

outside="$tmp/repo-sibling"
mkdir "$outside"
printf 'external scriptlet\n' > "$outside/sentinel.install"
for target in . "$outside"; do
    ln -s -- "$target" "$repo/aur/dry-run"
    expect_unsafe_dir "$repo/aur/dry-run" --dry-run local
    expect_unsafe_dir "$repo/aur/dry-run" clean
    assert_published_files
    rm -- "$repo/aur/dry-run"
done
mv -- "$repo/aur" "$tmp/published"
ln -s -- "$outside" "$repo/aur"
expect_unsafe_dir "$repo/aur" --dry-run local
[[ ! -e "$outside/dry-run" ]] || fail "initialization created a scratch directory outside the project"
cmp -s <(printf 'external scriptlet\n') "$outside/sentinel.install" || fail "external scriptlet changed"
rm -- "$repo/aur"
mv -- "$tmp/published" "$repo/aur"

mkdir -p "$repo/aur/dry-run"
printf 'post_install() { :; }\n' > "$repo/aur/dry-run/stale.install"
run_dry local --dry-run local
assert_published
run_dry git --dry-run git
assert_published

# Test mode initialization must not create or mutate templates or .gitattributes.
if ! (
    cd "$repo" || exit 1
    export LIB_INSTALL_DIR="$ROOT/lib"
    export AURGEN_ERROR_LOG="$tmp/test-init.errlog"
    export AURGEN_LOG="$tmp/test-init.log"
    export AURGEN_MODE=test
    export dry_run=0
    source "$ROOT/lib/init.sh"
    aurgen_init
) >"$tmp/test-init.out" 2>"$tmp/test-init.err"; then
    fail "AURGEN_MODE=test aurgen_init failed" "$tmp/test-init.err"
fi
assert_no_aur_templates

# Stale aur/PKGBUILD.0 + stamp must be read-only under dry-run: no PKGBUILD.0.bak or overwrite in aur/.
cat > "$repo/aur/PKGBUILD.0" <<'EOF'
pkgname=linux-tmpcleaner
pkgver=1.0.0
pkgrel=1
pkgdesc='stale template'
arch=('any')
url='https://github.com/eserlxl/tmpCleaner'
license=('MIT')
source=('tmpcleaner')
EOF
printf 'stale-stamp\n' > "$repo/aur/.PKGBUILD.0.stamp"
cp "$repo/aur/PKGBUILD.0" "$tmp/PKGBUILD0.stale"
rm -rf "$repo/aur/dry-run"

run_dry stale --dry-run local
cmp -s "$tmp/PKGBUILD0.stale" "$repo/aur/PKGBUILD.0" || fail "dry-run modified stale aur/PKGBUILD.0"
[[ ! -e "$repo/aur/PKGBUILD.0.bak" ]] || fail "dry-run wrote aur/PKGBUILD.0.bak"
[[ "$(<"$repo/aur/.PKGBUILD.0.stamp")" == "stale-stamp" ]] || fail "dry-run overwrote aur/.PKGBUILD.0.stamp"
[[ ! -e "$repo/aur/linux-tmpcleaner.install" ]] || fail "stale dry-run wrote aur/linux-tmpcleaner.install"
cmp -s "$tmp/gitattributes.orig" "$repo/.gitattributes" || fail "stale dry-run modified .gitattributes"
[[ -f "$repo/aur/dry-run/PKGBUILD.0" ]] || fail "stale dry-run did not write preview PKGBUILD.0"
grep -qF 'pkgname=linux-tmpcleaner' "$repo/aur/dry-run/PKGBUILD.0" || fail "stale dry-run preview PKGBUILD.0 missing pkgname" "$repo/aur/dry-run/PKGBUILD.0"
! grep -qF "pkgdesc='stale template'" "$repo/aur/dry-run/PKGBUILD.0" || fail "stale dry-run reused stale pkgdesc" "$repo/aur/dry-run/PKGBUILD.0"

# Cleanup keeps the scriptlet PKGBUILD.0 names even with an inline comment on install=.
cl_dir="$tmp/cleanup-comment"
mkdir -p "$cl_dir/aur/dry-run" "$cl_dir/aur/test"
printf "pkgname=demo\npkgver=1\npkgrel=1\ninstall='keep.install' # scriptlet\n" >| "$cl_dir/aur/dry-run/PKGBUILD.0"
printf 'keep\n' >| "$cl_dir/aur/dry-run/keep.install"
printf 'stale\n' >| "$cl_dir/aur/dry-run/stale.install"
if ! (
    export AUR_DIR="$cl_dir/aur" OUT_DIR="$cl_dir/aur/dry-run" PKGBUILD0="$cl_dir/aur/dry-run/PKGBUILD.0"
    export PKGBUILD="$cl_dir/aur/dry-run/PKGBUILD" SRCINFO="$cl_dir/aur/dry-run/.SRCINFO" TEST_DIR="$cl_dir/aur/test"
    export PKGNAME=demo PROJECT_ROOT="$cl_dir" AURGEN_ERROR_LOG="$tmp/cl.err" color_enabled=0 dry_run=1
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/modes/clean.sh
    source "$ROOT/lib/modes/clean.sh"
    cleanup
) >"$tmp/cl.out" 2>&1; then
    fail "cleanup failed in the comment case" "$tmp/cl.out"
fi
[[ -f "$cl_dir/aur/dry-run/keep.install" ]] || fail "cleanup removed the scriptlet named by install= with a comment"
[[ ! -e "$cl_dir/aur/dry-run/stale.install" ]] || fail "cleanup kept a stale scriptlet in the comment case"

