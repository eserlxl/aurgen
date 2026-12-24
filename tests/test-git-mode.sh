#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
tmp="$(mktemp -d)" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
unset RELEASE AURGEN_LIB_DIR AURGEN_CONFIG_FILE GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH BUILT_VERSION FAIL_SRCINFO_VERSION \
    FAIL_BUILD_STATUS FAIL_NAMCAP FAIL_SRCINFO_STATUS AURGEN_KEEP_PREV \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO

fail() {
    echo "$1"
    if [[ -n "${PKGBUILD:-}" && -f "$PKGBUILD" ]]; then
        echo "--- PKGBUILD ---"
        cat "$PKGBUILD"
    fi
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub" "$HOME"
for tool in gh curl gpg updpkgsums; do
    printf '#!/bin/bash\nexit 1\n' > "$stub/$tool"
    chmod +x "$stub/$tool"
done
cat > "$stub/makepkg" <<'EOF'
#!/bin/bash
case "$1" in
    -sf)
        sed -i "s/^pkgver=.*/pkgver=${BUILT_VERSION:?}/" PKGBUILD || exit 1
        (( ${FAIL_BUILD_STATUS:-0} == 0 )) || exit "$FAIL_BUILD_STATUS"
        : >| demo-git.pkg.tar.zst ;;
    --packagelist) printf '%s\n' "$PWD/demo-git.pkg.tar.zst" ;;
    --printsrcinfo)
        if flock -n .aurgen.lock true; then
            echo "makepkg --printsrcinfo ran without the output lock" >&2
            exit 1
        fi
        version=$(sed -n 's/^pkgver=//p' PKGBUILD) || exit 1
        if [[ "$version" == "${FAIL_SRCINFO_VERSION:-}" ]]; then
            exit "${FAIL_SRCINFO_STATUS:-1}"
        fi
        printf 'pkgbase = demo-git\n\tpkgver = %s\n' "$version" ;;
    *) exit 1 ;;
esac
EOF
cat > "$stub/namcap" <<'EOF'
#!/bin/bash
if (( ${FAIL_NAMCAP:-0} )); then
    printf 'demo-git E: stub namcap failure\n'
    exit 1
fi
exit 0
EOF
chmod +x "$stub/makepkg" "$stub/namcap"

export PATH="$stub:$PATH"
export AURGEN_ERROR_LOG="$tmp/err.log"
export AURGEN_LOG="$tmp/out.log"
export color_enabled=0
export dry_run=1
export no_wait=1
export PKGNAME=demo
export GH_USER=example
export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
export LIB_INSTALL_DIR="$tmp/nolib"
: > "$AURGEN_ERROR_LOG"
: > "$AURGEN_LOG"
mkdir -p "$LIB_INSTALL_DIR"

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/modes/git.sh
source "$ROOT/lib/modes/git.sh"

write_pkgbuild0() {
    local dest="$1"
    cat > "$dest" <<'EOF'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
makedepends=('cmake')
validpgpkeys=('ABCD1234ABCD1234')
source=(
  "https://example.com/demo-1.0.0.tar.gz"
)
b2sums=('SKIP')
EOF
}

prepare_repo() {
    local repo="$1"
    local branch="$2"
    local set_origin="$3"
    mkdir -p "$repo/aur"
    git -C "$repo" init -q -b "$branch"
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" config commit.gpgsign false
    printf 'x\n' > "$repo/README"
    git -C "$repo" add README
    git -C "$repo" commit -q -m init
    if [[ "$set_origin" == origin ]]; then
        git -C "$repo" symbolic-ref refs/remotes/origin/HEAD "refs/remotes/origin/${branch}"
    fi
    write_pkgbuild0 "$repo/aur/PKGBUILD.0"
    export PROJECT_ROOT="$repo"
    export AUR_DIR="$repo/aur"
    export PKGBUILD0="$repo/aur/PKGBUILD.0"
    export PKGBUILD="$repo/aur/PKGBUILD"
    export SRCINFO="$repo/aur/.SRCINFO"
}

run_git() {
    (
        mode_git
    ) >"$tmp/git.out" 2>"$tmp/git.err" || return $?
    # A command that fails without an effect on the result still leaves a line of the error trap.
    ! grep -F FATAL "$tmp/git.err" || fail "mode_git reports an unhandled error"
}

check_pkg() {
    local branch="$1"
    local file="$PKGBUILD"
    grep -qx 'pkgname=demo-git' "$file" || fail "pkgname should be demo-git (branch ${branch})"
    grep -qx 'provides=(demo)' "$file" || fail "missing provides=(demo) (branch ${branch})"
    grep -qx 'conflicts=(demo)' "$file" || fail "missing conflicts=(demo) (branch ${branch})"
    grep -qE '^makedepends=.*git' "$file" || fail "git missing from makedepends (branch ${branch})"
    grep -qF "git+https://github.com/example/demo.git#branch=${branch}\")" "$file" || fail "source branch should be ${branch}"
    grep -qF 's/^v//;s/\([^-]*-g\)/r\1/;s/-/./g' "$file" || fail "pkgver sed does not match the standard transform"
    if grep -q '^[[:space:]]*validpgpkeys[[:space:]]*=' "$AUR_DIR/PKGBUILD.git"; then
        fail "PKGBUILD.git should not contain validpgpkeys"
    fi
    if grep -q 'AURGEN_' "$file"; then
        fail "PKGBUILD references an aurgen variable"
    fi
}

plain_pkgver() {
    local srcdir="$1"
    env -i PATH="$PATH" HOME="$tmp" bash --noprofile --norc -c '
        set -u
        srcdir=$1
        source "$2"
        pkgver
    ' bash "$srcdir" "$PKGBUILD"
}

prepare_repo "$tmp/with-origin" "release/1" origin
if ! run_git; then
    echo "mode_git failed for origin/HEAD branch"
    cat "$tmp/git.err"
    exit 1
fi
check_pkg "release/1"

# package.git_branch replaces the origin/HEAD branch in both outputs; without it origin/HEAD stays.
prepare_repo "$tmp/git-branch" main origin
PKG_GIT_BRANCH=develop run_git || fail "mode_git failed with package.git_branch develop"
for out_file in "$PKGBUILD" "$AUR_DIR/PKGBUILD.git"; do
    grep -qxF 'source=("git+https://github.com/example/demo.git#branch=develop")' "$out_file" ||
        fail "package.git_branch develop missing from source in $out_file"
done
# warn writes to stdout outside --json.
[[ "$(cat "$tmp/git.out" "$tmp/git.err" | grep -c "package.git_branch 'develop' is not a known origin branch")" == 1 ]] ||
    fail "unknown origin branch should warn once: $(cat "$tmp/git.out" "$tmp/git.err")"
git -C "$tmp/git-branch" update-ref refs/remotes/origin/develop HEAD
PKG_GIT_BRANCH=develop run_git || fail "mode_git failed with a known package.git_branch"
grep -q 'is not a known origin branch' "$tmp/git.out" "$tmp/git.err" && fail "known origin branch should not warn"
check_pkg develop
run_git || fail "mode_git failed without package.git_branch"
check_pkg main
grep -qxF 'source=("git+https://github.com/example/demo.git#branch=main")' "$AUR_DIR/PKGBUILD.git" ||
    fail "without package.git_branch PKGBUILD.git should keep #branch=main"

srcdir="$tmp/src"
mkdir -p "$srcdir/demo"
git -C "$srcdir/demo" init -q -b master
git -C "$srcdir/demo" config user.email "t@example.com"
git -C "$srcdir/demo" config user.name "t"
git -C "$srcdir/demo" config commit.gpgsign false
git -C "$srcdir/demo" config tag.gpgsign false
printf 'a\n' > "$srcdir/demo/f"
git -C "$srcdir/demo" add f
git -C "$srcdir/demo" commit -q -m init

got=$(plain_pkgver "$srcdir") || fail "pkgver fallback failed under plain bash: ${got}"
count=$(git -C "$srcdir/demo" rev-list --count HEAD)
short=$(git -C "$srcdir/demo" rev-parse --short HEAD)
if [[ "$got" != "r${count}.${short}" ]]; then
    fail "pkgver fallback should be r${count}.${short}, got ${got}"
fi

git -C "$srcdir/demo" tag v1.2.3
printf 'b\n' >> "$srcdir/demo/f"
git -C "$srcdir/demo" add f
git -C "$srcdir/demo" commit -q -m more
got=$(plain_pkgver "$srcdir") || fail "pkgver describe failed under plain bash: ${got}"
expect=$(git -C "$srcdir/demo" describe --long --tags | sed 's/^v//;s/\([^-]*-g\)/r\1/;s/-/./g')
if [[ "$got" != "$expect" ]]; then
    fail "pkgver describe should be ${expect}, got ${got}"
fi

# makepkg writes the VCS version back to PKGBUILD during a build.
(
    cd "$srcdir/demo" || exit 1
    PKGBUILD="$PWD/aur/PKGBUILD"
    git remote add origin https://github.com/example/demo.git || exit 1
    printf '1.2.3\n' > VERSION
    git_cli() {
        env -i HOME="$HOME" PATH="$PATH" GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file \
            BUILT_VERSION="$expect" FAIL_SRCINFO_VERSION="${FAIL_SRCINFO_VERSION:-}" \
            FAIL_BUILD_STATUS="${FAIL_BUILD_STATUS:-}" FAIL_NAMCAP="${FAIL_NAMCAP:-}" \
            FAIL_SRCINFO_STATUS="${FAIL_SRCINFO_STATUS:-}" AURGEN_KEEP_PREV="${AURGEN_KEEP_PREV:-}" \
            "$ROOT/bin/aurgen" -n "$@" git >| "$tmp/git.out" 2>| "$tmp/git.err"
    }
    assert_paired_vcs_files() {
        local label="$1" pkg="$2" src="$3" expected_ver="${4:-}"
        local pkg_ver="" src_ver=""
        [[ -r "$pkg" && -s "$pkg" ]] || fail "$label left PKGBUILD missing or unreadable"
        [[ -r "$src" && -s "$src" ]] || fail "$label left .SRCINFO missing or unreadable"
        pkg_ver=$(sed -n 's/^pkgver=//p' "$pkg")
        src_ver=$(sed -n 's/^\tpkgver = //p' "$src")
        [[ -n "$pkg_ver" && "$pkg_ver" == "$src_ver" ]] \
            || fail "$label left PKGBUILD ($pkg_ver) and .SRCINFO ($src_ver) unpaired"
        if [[ -n "$expected_ver" && "$pkg_ver" != "$expected_ver" ]]; then
            fail "$label expected version $expected_ver, got $pkg_ver"
        fi
        if compgen -G "$(dirname -- "$pkg")/.aurgen-pkgbuild.*" >/dev/null ||
            compgen -G "$(dirname -- "$src")/.aurgen-srcinfo.*" >/dev/null; then
            fail "$label left temporary backup or metadata files behind"
        fi
    }
    git_cli || fail "git preparation failed"
    grep -Fxq $'\tpkgver = 1.2.3' aur/.SRCINFO || fail "prepared metadata has the wrong version"
    git_cli --build-only --dry-run || fail "git build-only dry run failed"
    grep -Fxq $'\tpkgver = 1.2.3' aur/dry-run/.SRCINFO || fail "dry-run metadata has the wrong version"
    git_cli --build-only || fail "git build-only failed"
    grep -Fxq "pkgver=$expect" "$PKGBUILD" || fail "makepkg did not update pkgver"
    grep -Fxq $'\t'"pkgver = $expect" aur/.SRCINFO || fail ".SRCINFO did not pick up the built version"
    grep -Fxq 'Next: aurgen aur-init' "$tmp/git.out" || fail "git build-only lost the next command"
    rc=0
    FAIL_SRCINFO_VERSION="$expect" FAIL_SRCINFO_STATUS=23 git_cli --build-only || rc=$?
    (( rc == 23 )) || fail "git build-only final metadata failure exited $rc (expected 23)"
    grep -Fq 'makepkg --printsrcinfo failed' "$tmp/git.err" || fail "missing metadata failure diagnostic"
    if grep -q '^Next:' "$tmp/git.out"; then
        fail "git build-only printed the next command after metadata generation failed"
    fi
    grep -Fxq $'\t'"pkgver = $expect" aur/.SRCINFO || fail "failed refresh lost the previous metadata"
    assert_paired_vcs_files "CLI failed refresh with prior files" "$PKGBUILD" "$PWD/aur/.SRCINFO" "$expect"

    # CLI failure after makepkg updates pkgver (build/check or namcap) must keep PKGBUILD and .SRCINFO paired.
    rc=0
    FAIL_BUILD_STATUS=17 git_cli --build-only || rc=$?
    (( rc == 17 )) || fail "CLI failed build exited $rc (expected 17)"
    if grep -q '^Next:' "$tmp/git.out"; then
        fail "CLI failed build printed the next command"
    fi
    assert_paired_vcs_files "CLI failed build" "$PKGBUILD" "$PWD/aur/.SRCINFO" "1.2.3"

    rc=0
    FAIL_NAMCAP=1 git_cli --build-only || rc=$?
    (( rc == 1 )) || fail "CLI failed namcap exited $rc (expected 1)"
    if grep -q '^Next:' "$tmp/git.out"; then
        fail "CLI failed namcap printed the next command"
    fi
    assert_paired_vcs_files "CLI failed namcap" "$PKGBUILD" "$PWD/aur/.SRCINFO" "1.2.3"

    # Fresh CLI run without prior files must still leave paired PKGBUILD and .SRCINFO on build or refresh failure.
    rm -f aur/PKGBUILD aur/.SRCINFO aur/PKGBUILD.prev aur/.SRCINFO.prev
    rc=0
    FAIL_SRCINFO_VERSION="$expect" FAIL_SRCINFO_STATUS=23 git_cli --build-only || rc=$?
    (( rc == 23 )) || fail "CLI fresh failed refresh exited $rc (expected 23)"
    assert_paired_vcs_files "CLI fresh failed refresh" "$PKGBUILD" "$PWD/aur/.SRCINFO" "1.2.3"

    # CLI run with only a prior PKGBUILD must not roll back to an unpaired single file on failed refresh.
    rm -f aur/.SRCINFO
    rc=0
    FAIL_SRCINFO_VERSION="$expect" FAIL_SRCINFO_STATUS=23 git_cli --build-only || rc=$?
    (( rc == 23 )) || fail "CLI partial-prior failed refresh exited $rc (expected 23)"
    assert_paired_vcs_files "CLI partial-prior failed refresh" "$PKGBUILD" "$PWD/aur/.SRCINFO" "1.2.3"

    rm -f aur/PKGBUILD aur/.SRCINFO aur/PKGBUILD.prev aur/.SRCINFO.prev
    rc=0
    FAIL_BUILD_STATUS=17 git_cli --build-only || rc=$?
    (( rc == 17 )) || fail "CLI fresh failed build exited $rc (expected 17)"
    assert_paired_vcs_files "CLI fresh failed build" "$PKGBUILD" "$PWD/aur/.SRCINFO" "1.2.3"

    # AURGEN_KEEP_PREV=1 runs have no CLI recovery backup; build, namcap, and refresh failures must keep paired files.
    git_cli --build-only || fail "git build-only setup for AURGEN_KEEP_PREV=1 failed"
    rc=0
    AURGEN_KEEP_PREV=1 FAIL_BUILD_STATUS=17 git_cli --build-only || rc=$?
    (( rc == 17 )) || fail "AURGEN_KEEP_PREV=1 failed build exited $rc (expected 17)"
    assert_paired_vcs_files "AURGEN_KEEP_PREV=1 failed build" "$PKGBUILD" "$PWD/aur/.SRCINFO" "1.2.3"

    rc=0
    AURGEN_KEEP_PREV=1 FAIL_NAMCAP=1 git_cli --build-only || rc=$?
    (( rc == 1 )) || fail "AURGEN_KEEP_PREV=1 failed namcap exited $rc (expected 1)"
    assert_paired_vcs_files "AURGEN_KEEP_PREV=1 failed namcap" "$PKGBUILD" "$PWD/aur/.SRCINFO" "1.2.3"

    rc=0
    AURGEN_KEEP_PREV=1 FAIL_SRCINFO_VERSION="$expect" FAIL_SRCINFO_STATUS=23 git_cli --build-only || rc=$?
    (( rc == 23 )) || fail "AURGEN_KEEP_PREV=1 failed refresh exited $rc (expected 23)"
    assert_paired_vcs_files "AURGEN_KEEP_PREV=1 failed refresh" "$PKGBUILD" "$PWD/aur/.SRCINFO" "1.2.3"

    # Direct mode_git callers also have no CLI recovery backup and must preserve status, permissions, and pairing.
    direct_git_build() {
        (
            umask 0022
            export PROJECT_ROOT="$PWD" AUR_DIR="$PWD/aur" OUT_DIR="$PWD/aur"
            export PKGBUILD0="$PWD/aur/PKGBUILD.0" PKGBUILD="$PWD/aur/PKGBUILD" SRCINFO="$PWD/aur/.SRCINFO"
            export BUILT_VERSION="$expect"
            export dry_run=0 build_only=1
            mode_git
        ) >| "$tmp/git.out" 2>| "$tmp/git.err"
    }
    rm -f aur/PKGBUILD aur/PKGBUILD.git aur/.SRCINFO
    rc=0
    FAIL_BUILD_STATUS=17 direct_git_build || rc=$?
    (( rc == 17 )) || fail "direct failed build exited $rc (expected 17)"
    flock -n aur/.aurgen.lock true || fail "direct failed build left .aurgen.lock held"
    assert_paired_vcs_files "direct failed build" "$PKGBUILD" "$PWD/aur/.SRCINFO" "1.2.3"
    [[ "$(stat -c %a "$PKGBUILD")" == 644 && "$(stat -c %a "$PWD/aur/.SRCINFO")" == 644 ]] \
        || fail "direct failed build changed file permissions ($(stat -c %a "$PKGBUILD") / $(stat -c %a "$PWD/aur/.SRCINFO"))"

    rc=0
    FAIL_NAMCAP=1 direct_git_build || rc=$?
    (( rc == 1 )) || fail "direct failed namcap exited $rc (expected 1)"
    flock -n aur/.aurgen.lock true || fail "direct failed namcap left .aurgen.lock held"
    assert_paired_vcs_files "direct failed namcap" "$PKGBUILD" "$PWD/aur/.SRCINFO" "1.2.3"

    rm -f aur/PKGBUILD aur/PKGBUILD.git aur/.SRCINFO
    rc=0
    FAIL_SRCINFO_VERSION="$expect" FAIL_SRCINFO_STATUS=23 direct_git_build || rc=$?
    (( rc == 23 )) || fail "direct failed refresh exited $rc (expected 23)"
    flock -n aur/.aurgen.lock true || fail "direct failed refresh left .aurgen.lock held"
    assert_paired_vcs_files "direct failed refresh" "$PKGBUILD" "$PWD/aur/.SRCINFO" "1.2.3"
    [[ "$(stat -c %a "$PKGBUILD")" == 644 && "$(stat -c %a "$PWD/aur/.SRCINFO")" == 644 ]] \
        || fail "direct failed refresh changed file permissions ($(stat -c %a "$PKGBUILD") / $(stat -c %a "$PWD/aur/.SRCINFO"))"
) || exit 1

# Each inline function must enter the checkout when invoked.
cat >> "$PKGBUILD0" <<'PKG'
prepare() { pwd; }
build() { cd "$srcdir/demo-$pkgver" && pwd; }
check() { pwd; }
package() { pwd; } # End of the package function.
sha256sums=('SKIP')
PKG
run_git || fail "mode_git failed for inline functions"
(
    cd "$srcdir" || exit 1
    # shellcheck disable=SC1090
    source "$PKGBUILD" || fail "sourcing the inline functions failed"
    [[ "$PWD" == "$srcdir" ]] || fail "sourcing the inline functions changed the working directory"
    for fn in prepare build check package; do
        [[ "$("$fn")" == "$srcdir/demo" ]] || fail "inline $fn() did not run in the checkout"
    done
    [[ ! -v sha256sums ]] || fail "the checksum after inline package() survived conversion"
) || exit 1

prepare_repo "$tmp/no-origin" devel no
if ! run_git; then
    echo "mode_git failed for current-branch fallback"
    cat "$tmp/git.err"
    exit 1
fi
check_pkg devel

# A detached checkout with no origin/HEAD must omit #branch= from source to use remote default branch.
prepare_repo "$tmp/detached" main no
git -C "$tmp/detached" checkout -q --detach
if ! run_git; then
    echo "mode_git failed for detached checkout fallback"
    cat "$tmp/git.err"
    exit 1
fi
grep -qx 'pkgname=demo-git' "$PKGBUILD" || fail "pkgname should be demo-git on detached checkout"
if grep -q '#branch=HEAD' "$PKGBUILD"; then
    fail "detached checkout produced #branch=HEAD"
fi
if grep -q '#branch=' "$PKGBUILD"; then
    fail "detached checkout produced #branch="
fi
grep -qF 'source=("git+https://github.com/example/demo.git")' "$PKGBUILD" || fail "source should clone repo without #branch= on detached checkout"
grep -qi 'detached checkout' "$tmp/git.out" "$tmp/git.err" || fail "detached checkout warning was not logged"

# A branch name holding $() must not reach the PKGBUILD git makepkg sources.
prepare_repo "$tmp/hostile" 'x$(touch${IFS}pwned)' origin
if run_git; then
    fail "mode_git accepted a branch name with \$()"
fi
if grep -qF 'touch' "$PKGBUILD" 2>/dev/null; then
    fail "hostile branch name was written into PKGBUILD"
fi

# A single-line source array must not swallow build/check/package.
write_single_line_pkgbuild0() {
    local dest="$1"
    cat > "$dest" <<'EOF'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
makedepends=('cmake')
source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")
b2sums=('SKIP')

build() {
    cd "$srcdir/demo-$pkgver"
    cmake -B build -S .
}

check() {
    ctest --test-dir build
}

package() {
    cd "$srcdir/demo-$pkgver"
    DESTDIR="$pkgdir" cmake --install build
}
EOF
}

# The line that lets a function of the -git recipe name the release package.
base_line='    local pkgname="${pkgname%-git}"'
assert_repo_cd() {
    local fn="$1"
    local line
    grep -q "^${fn}()" "$PKGBUILD" || fail "${fn}() was dropped"
    line="$(awk -v fn="$fn" -v base_line="$base_line" '
        $0 ~ "^" fn "\\(\\)" { capture = 1; next }
        capture && (/^\{/ || $0 == base_line) { next }
        capture && /^}/ { exit }
        capture && /[^[:space:]]/ { print; exit }
    ' "$PKGBUILD")"
    [[ "$line" == '    cd "$srcdir/demo"' ]] || fail "${fn}() should cd into the repo clone, got: ${line:-<none>}"
}

prepare_repo "$tmp/single-line" master origin
write_single_line_pkgbuild0 "$PKGBUILD0"
if ! run_git; then
    echo "mode_git failed for a single-line source"
    cat "$tmp/git.err"
    exit 1
fi
check_pkg master
assert_repo_cd build
assert_repo_cd check
assert_repo_cd package
grep -qF 'cmake -B build -S .' "$PKGBUILD" || fail "build() body was dropped"
grep -qF 'ctest --test-dir build' "$PKGBUILD" || fail "check() body was dropped"
grep -qF 'cmake --install build' "$PKGBUILD" || fail "package() body was dropped"
if grep -qF 'cd "$srcdir/demo-$pkgver"' "$PKGBUILD"; then
    fail "archive cd survived in the git PKGBUILD"
fi

# A configured conflicts array must keep its entries and also name the release package.
write_conflicts_pkgbuild0() {
    local dest="$1"
    cat > "$dest" <<'EOF'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
makedepends=('cmake')
conflicts=('other')
source=(
  "https://example.com/demo-1.0.0.tar.gz"
)
b2sums=('SKIP')
EOF
}

prepare_repo "$tmp/merge-conflicts" master origin
write_conflicts_pkgbuild0 "$PKGBUILD0"
if ! run_git; then
    echo "mode_git failed when conflicts is already set"
    cat "$tmp/git.err"
    exit 1
fi
[[ "$(grep -c '^provides=' "$PKGBUILD")" -eq 1 ]] || fail "provides assigned more than once"
[[ "$(grep -c '^conflicts=' "$PKGBUILD")" -eq 1 ]] || fail "conflicts assigned more than once"
sourced=$(bash --noprofile --norc -c '
    source "$1" || exit 1
    printf "conflicts=%s\n" "${conflicts[*]}"
    printf "provides=%s\n" "${provides[*]}"
' bash "$PKGBUILD") || fail "sourcing the git PKGBUILD failed: ${sourced}"
[[ "$sourced" == $'conflicts=other demo\nprovides=demo' ]] || fail "conflicts should be other demo and provides demo, got: ${sourced}"

# libgit2 contains the letters git but is not the VCS package makepkg needs.
write_libgit2_pkgbuild0() {
    local dest="$1"
    cat > "$dest" <<'EOF'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
makedepends=(libgit2)
source=(
  "https://example.com/demo-1.0.0.tar.gz"
)
b2sums=('SKIP')
EOF
}

prepare_repo "$tmp/libgit2" master origin
write_libgit2_pkgbuild0 "$PKGBUILD0"
if ! run_git; then
    echo "mode_git failed when makedepends names libgit2"
    cat "$tmp/git.err"
    exit 1
fi
grep -qx 'makedepends=(libgit2 git)' "$AUR_DIR/PKGBUILD.git" || fail "makedepends should be (libgit2 git)"

# An existing git token must stay a single entry.
write_git_pkgbuild0() {
    local dest="$1"
    cat > "$dest" <<'EOF'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
makedepends=(git)
source=(
  "https://example.com/demo-1.0.0.tar.gz"
)
b2sums=('SKIP')
EOF
}

prepare_repo "$tmp/already-git" master origin
write_git_pkgbuild0 "$PKGBUILD0"
if ! run_git; then
    echo "mode_git failed when makedepends already lists git"
    cat "$tmp/git.err"
    exit 1
fi
grep -qx 'makedepends=(git)' "$AUR_DIR/PKGBUILD.git" || fail "git should not be duplicated in makedepends"

# The -git recipe takes the page, hook and configuration files of the release package, so
# $pkgname outside the functions keeps naming that one.
write_fields_pkgbuild0() {
    cat > "$PKGBUILD0" <<PKG
pkgname=$1
PKG
    cat >> "$PKGBUILD0" <<'PKG'
pkgbase=$pkgname
pkgver=1.0.0
pkgrel=1
pkgname_x=other
pkgdesc="The $pkgname tool"
arch=('any')
url="https://github.com/example/${pkgname}"
license=('MIT')
_name=$pkgname
backup=("etc/$pkgname.conf"
        "etc/$pkgname_x.conf")
optdepends=("$pkgname-docs: manual")
install=$pkgname.install
source=("$pkgname-$pkgver.tar.gz")
b2sums=('SKIP')

package() {
    cd "$srcdir/$_name-$pkgver"
    install -Dm644 LICENSE "$pkgdir/usr/share/licenses/$pkgname/LICENSE"
}
PKG
}
prepare_repo "$tmp/fields" master origin
for row in 'demo|demo' 'demo-git|demo-git'; do
    IFS='|' read -r template_name field_name <<< "$row"
    write_fields_pkgbuild0 "$template_name"
    run_git || fail "mode_git failed for a hand-written $template_name template: $(cat "$tmp/git.err")"
    got="$(env -i PATH="$PATH" bash --noprofile --norc -c '
        source "$1"
        printf "%s\n" "$pkgname $pkgbase" "$pkgdesc" "$url" "$_name" "${backup[@]}" "${optdepends[@]}" "$install"' bash "$PKGBUILD")"
    want="$(printf '%s\n' 'demo-git demo-git' "The $field_name tool" "https://github.com/example/$field_name" "$field_name" \
        "etc/$field_name.conf" etc/other.conf "$field_name-docs: manual" "$field_name.install")"
    [[ "$got" == "$want" ]] || fail "wrong fields for a hand-written $template_name template: $got"
    [[ "$(pkgbuild_install_file "$PKGBUILD")" == "$field_name.install" ]] || fail "pkgbuild_install_file: $(pkgbuild_install_file "$PKGBUILD")"
    grep -Fq '"$pkgdir/usr/share/licenses/$pkgname/LICENSE"' "$PKGBUILD" || fail "a line of package() was rewritten"
done

# A source array closed by an indented ")" must not swallow the functions after it.
write_indented_source_pkgbuild0() {
    local dest="$1"
    cat > "$dest" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
makedepends=()
source=(
  "https://example.com/demo-1.0.0.tar.gz"
  )
b2sums=('SKIP')

package() {
    install -Dm644 README "$pkgdir/usr/share/doc/demo/README"
}
PKG
}

prepare_repo "$tmp/indented-source" master origin
write_indented_source_pkgbuild0 "$PKGBUILD0"
if ! run_git; then
    echo "mode_git failed for an indented source closing parenthesis"
    cat "$tmp/git.err"
    exit 1
fi
grep -q '^package() {' "$AUR_DIR/PKGBUILD.git" || fail "package() was dropped after an indented source closing parenthesis"

# A source array closed on its last element must not swallow the functions after it.
write_lastclose_pkgbuild0() {
    local dest="$1"
    cat > "$dest" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
makedepends=()
source=("https://example.com/demo-1.0.0.tar.gz"
        "fix.patch")
b2sums=('SKIP' 'SKIP')

package() {
    install -Dm644 README "$pkgdir/usr/share/doc/demo/README"
}
PKG
}

prepare_repo "$tmp/lastclose-source" master origin
write_lastclose_pkgbuild0 "$PKGBUILD0"
if ! run_git; then
    echo "mode_git failed for a source array closed on its last element"
    cat "$tmp/git.err"
    exit 1
fi
grep -q '^package() {' "$AUR_DIR/PKGBUILD.git" || fail "package() was dropped after a source array closed on its last element"

# Multi-line checksum arrays follow their sources, even when the source is declared later.
# Multi-line makedepends, provides, and conflicts arrays must merge git and pkgname_short once.
write_multiline_arrays_pkgbuild0() {
    local dest="$1"
    cat > "$dest" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64' 'i686')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
makedepends=(
  'cmake'
  'libgit2'
)
provides=(
  'demo-legacy'
)
conflicts=(
  'other'
  'demo'
)
source=(
  "https://example.com/demo-1.0.0.tar.gz"
  "fix.patch"
)
sha256sums=(
  '0123456789abcdef'
  'fedcba9876543210'
)
b2sums=('SKIP'
        'SKIP')
sha512sums_i686=(
  'deadbeef'
)
md5sums_x86_64=(
  'd41d8cd98f00b204e9800998ecf8427e'
  '0cc175b9c0f1b6a831c399e269772661'
)
source_x86_64=('z.patch' 'a.patch')

package() {
    source_i686=('function-only.patch')
    install -Dm644 README "$pkgdir/usr/share/doc/demo/README"
}
PKG
}

prepare_repo "$tmp/multiline-arrays" master origin
write_multiline_arrays_pkgbuild0 "$PKGBUILD0"
if ! run_git; then
    echo "mode_git failed for multi-line checksum and package arrays"
    cat "$tmp/git.err"
    exit 1
fi
bash -n "$PKGBUILD" || fail "multi-line PKGBUILD.git failed bash -n"
multiline_sourced=$(bash --noprofile --norc -c '
    original_pairs=$(source "$2" && declare -p source_x86_64 md5sums_x86_64) || exit 1
    source "$1" || exit 1
    [[ "${source[*]}" == "git+https://github.com/example/demo.git#branch=master" &&
       "$(declare -p source_x86_64 md5sums_x86_64)" == "$original_pairs" ]] || {
        echo "incorrect source and checksum pairing"
        exit 1
    }
    if declare -p sha512sums_i686 >/dev/null 2>&1; then
        echo "orphaned i686 checksums survived conversion"
        exit 1
    fi
    printf "makedepends=%s\n" "${makedepends[*]}"
    printf "provides=%s\n" "${provides[*]}"
    printf "conflicts=%s\n" "${conflicts[*]}"
    printf "b2sums=%s\n" "${b2sums[*]}"
    printf "sha256sums=%s\n" "${sha256sums[*]:-}"
' bash "$PKGBUILD" "$PKGBUILD0") || fail "sourcing multi-line git PKGBUILD failed: ${multiline_sourced}"
[[ "$multiline_sourced" == $'makedepends=cmake libgit2 git\nprovides=demo-legacy demo\nconflicts=other demo\nb2sums=SKIP\nsha256sums=' ]] \
    || fail "unexpected multi-line array merge: ${multiline_sourced}"
grep -q '^package() {' "$PKGBUILD" || fail "package() dropped after multi-line arrays"

# Multi-line makedepends that already contains git on a continuation line must not duplicate git,
# and missing makedepends must still inject makedepends=(git).
write_multiline_has_git_pkgbuild0() {
    local dest="$1"
    cat > "$dest" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
makedepends=('cmake'
             'git')
source=("https://example.com/demo-1.0.0.tar.gz")
b2sums=('SKIP')
PKG
}

prepare_repo "$tmp/multiline-has-git" master origin
write_multiline_has_git_pkgbuild0 "$PKGBUILD0"
if ! run_git; then
    echo "mode_git failed when multi-line makedepends already lists git"
    cat "$tmp/git.err"
    exit 1
fi
has_git_sourced=$(bash --noprofile --norc -c '
    source "$1" || exit 1
    printf "%s" "${makedepends[*]}"
' bash "$PKGBUILD") || fail "sourcing multi-line existing-git PKGBUILD failed"
[[ "$has_git_sourced" == "cmake git" ]] || fail "git duplicated in multi-line makedepends: ${has_git_sourced}"

write_no_makedepends_pkgbuild0() {
    local dest="$1"
    cat > "$dest" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
source=("https://example.com/demo-1.0.0.tar.gz")
b2sums=('SKIP')
PKG
}

prepare_repo "$tmp/no-makedepends" master origin
write_no_makedepends_pkgbuild0 "$PKGBUILD0"
if ! run_git; then
    echo "mode_git failed when makedepends is absent"
    cat "$tmp/git.err"
    exit 1
fi
grep -qx 'makedepends=(git)' "$PKGBUILD" || fail "missing makedepends did not inject makedepends=(git)"

# When depends already lists git (single-line, multi-line, or versioned), mode_git must not add redundant git to makedepends.
cat >| "$PKGBUILD0" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=('bash' 'git')
source=("https://example.com/demo-1.0.0.tar.gz")
b2sums=('SKIP')
PKG
run_git || fail "mode_git failed when single-line depends lists git"
if grep -q '^makedepends=' "$PKGBUILD"; then
    fail "mode_git should omit makedepends=(git) when depends already lists git"
fi

cat >| "$PKGBUILD0" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=( # runtime packages (required)
  'bash' # shell (4+)
  'git>=2.40' # VCS CLI (runtime)
)
makedepends=('cmake')
source=("https://example.com/demo-1.0.0.tar.gz") # archive (1)
b2sums=('SKIP')
package() {
    install -Dm644 README "$pkgdir/usr/share/doc/demo/README"
}
PKG
run_git || fail "mode_git failed when multi-line depends lists git>=2.40"
grep -qx "makedepends=('cmake')" "$PKGBUILD" || fail "mode_git altered makedepends despite git>=2.40 in depends"
grep -q '^package() {' "$PKGBUILD" || fail "commented single-line source in mode_git dropped package()"

# depends listing only libgit2 and git-lfs still requires git in makedepends.
cat >| "$PKGBUILD0" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=('libgit2' 'git-lfs')
source=("https://example.com/demo-1.0.0.tar.gz")
b2sums=('SKIP')
PKG
run_git || fail "mode_git failed when depends lists libgit2 and git-lfs"
grep -qx 'makedepends=(git)' "$PKGBUILD" || fail "libgit2 and git-lfs in depends should still require makedepends=(git)"

# Re-sourcing lib/modes/git.sh is idempotent and extracted helpers behave consistently.
# shellcheck source=../lib/modes/git.sh
source "$ROOT/lib/modes/git.sh" || fail "re-sourcing lib/modes/git.sh failed"
if _git_depends_has_git "$PKGBUILD0"; then
    fail "_git_depends_has_git matched libgit2/git-lfs"
fi

# Turkish LC_ALL must accept default branch main and strip arch-qualified b2sums_i686 arrays.
tr_loc="$(LC_ALL=C grep -im1 '^tr_TR\.utf-\?8$' < <(locale -a 2>/dev/null) || true)"
if [[ -n "$tr_loc" ]]; then
    prepare_repo "$tmp/tr-git" main origin
    cat >| "$PKGBUILD0" <<'PKG'
pkgname=linux-demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('i686' 'x86_64')
url='https://github.com/example/linux-demo'
license=('GPL-3.0-or-later')
depends=()
source=("https://example.com/linux-demo-1.0.0.tar.gz")
b2sums_i686=('deadbeef')
b2sums_x86_64=('cafebabe')
PKG
    PKGNAME=linux-demo REPO_NAME=linux-demo LC_ALL=tr_TR.UTF-8 run_git || fail "mode_git rejected branch main or linux-demo under LC_ALL=tr_TR.UTF-8"
    if LC_ALL=C grep -q '^b2sums_i686=' "$PKGBUILD"; then
        fail "mode_git left b2sums_i686 in VCS PKGBUILD under LC_ALL=tr_TR.UTF-8"
    fi
    LC_ALL=C grep -q '#branch=main' "$PKGBUILD" || fail "mode_git lost #branch=main under LC_ALL=tr_TR.UTF-8"
else
    printf 'SKIP: tr_TR.UTF-8 unavailable, Turkish-locale branch main and b2sums_i686 rows not run\n'
fi

# prepare() cd rewriting, nested $srcdir/<dir>/sub preservation, and consistent top-level array matching.
prepare_repo "$tmp/prepare-subdir" master origin
cat >| "$PKGBUILD0" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
provides= ('alias-demo')
source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")
b2sums=('SKIP')

helper() {
    local provides=('helper-only')
    conflicts=('helper-conflict')
    makedepends=('helper-make')
}

prepare() {
    cd "$srcdir/$pkgname-$pkgver/sub/dir"
    patch -p1 < ../fix.patch
}

build() {
    cd "$srcdir/$pkgname-$pkgver/sub/dir"
    provides=('in-build')
    make
}

package() {
    cd "$srcdir/$pkgname-$pkgver"
    make DESTDIR="$pkgdir" install
}
PKG
if ! run_git; then
    echo "mode_git failed on prepare()/subdir/function-local array case"
    cat "$tmp/git.err"
    exit 1
fi
grep -qx 'pkgname=demo-git' "$PKGBUILD" || fail "missing pkgname=demo-git"
[[ "$(grep -c '^provides' "$PKGBUILD")" -eq 1 ]] || fail "expected single top-level provides array"
grep -qx "provides= ('alias-demo' 'demo')" "$PKGBUILD" || fail "spaced top-level provides= (...) was not merged consistently"
grep -qx 'conflicts=(demo)' "$PKGBUILD" || fail "function-local conflicts suppressed top-level conflicts=(demo)"
grep -qx 'makedepends=(git)' "$PKGBUILD" || fail "function-local makedepends suppressed top-level makedepends=(git)"
grep -qx "    local provides=('helper-only')" "$PKGBUILD" || fail "helper() local provides was altered"
grep -qx "    provides=('in-build')" "$PKGBUILD" || fail "build() local provides was altered"
[[ "$(grep -cF '    cd "$srcdir/demo/sub/dir"' "$PKGBUILD")" -eq 2 ]] || fail "prepare() and build() lost /sub/dir suffix"
assert_repo_cd package

# prepare() without cd must receive cd "$srcdir/<repo>".
cat >| "$PKGBUILD0" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")
b2sums=('SKIP')

prepare() {
    echo prep
}

package() {
    true
}
PKG
run_git || fail "mode_git failed on cd-less prepare()"
assert_repo_cd prepare
assert_repo_cd package

# Only the archive root of the source cd changes in package().
cat >| "$PKGBUILD0" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc="Vendor files for $pkgname-$pkgver"
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")
b2sums=('SKIP')

package() {
    cd "$srcdir/${pkgname}-${pkgver}/tools"
    make DESTDIR="$pkgdir" install
    cd "$srcdir/vendor"
    install -Dm644 LICENSE "$pkgdir/usr/share/licenses/${pkgname}-${pkgver}/$pkgname-$pkgver.LICENSE"
}
PKG
REPO_NAME=upstream-demo run_git || fail "mode_git failed for a versioned install path"
grep -Fqx '    cd "$srcdir/upstream-demo/tools"' "$PKGBUILD" || fail "package() lost the clone subdirectory"
grep -qx '    cd "$srcdir/vendor"' "$PKGBUILD" || fail "later cd \"\$srcdir/vendor\" in package() was rewritten or dropped"
grep -Fqx '    install -Dm644 LICENSE "$pkgdir/usr/share/licenses/${pkgname}-${pkgver}/$pkgname-$pkgver.LICENSE"' "$PKGBUILD" \
    || fail "package() changed the versioned install destination"
grep -Fqx 'pkgdesc="Vendor files for ${pkgname%-git}-$pkgver"' "$PKGBUILD" || fail "mode_git put the clone directory into the package description"

# A comment before the source cd does not hide it: the cd is rewritten and no second cd is added.
cat >| "$PKGBUILD0" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")
b2sums=('SKIP')

package() {
    # enter the source tree
    cd "$srcdir/$pkgname-$pkgver"
    make DESTDIR="$pkgdir" install
}
PKG
run_git || fail "mode_git failed on a comment before the source cd"
grep -qx '    cd "$srcdir/demo"' "$PKGBUILD" || fail "the source cd after a comment was not rewritten to the clone"
pkg_cds="$(awk '/^package\(\)/ { f = 1; next } f && /^}/ { exit } f && /^[[:space:]]*cd / { n++ } END { print n + 0 }' "$PKGBUILD")"
[[ "$pkg_cds" == 1 ]] || fail "a comment before the source cd left $pkg_cds cd lines in package()"

# The -git pkgver() skips the tags pkgver detection skips: with v1.9.0 and a later
# nightly tag it must report 1.9.0.r<n>, not nightly.
pv_src="$tmp/pv-src"
mkdir -p "$pv_src/demo"
git -C "$pv_src/demo" init -q
git -C "$pv_src/demo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m one
git -C "$pv_src/demo" tag v1.9.0
git -C "$pv_src/demo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m two
git -C "$pv_src/demo" tag nightly
pv_out="$(
    # shellcheck disable=SC1090
    source "$PKGBUILD" >/dev/null 2>&1
    srcdir="$pv_src"
    pkgver
)" || fail "generated pkgver() failed"
[[ "$pv_out" == 1.9.0.r1.g* ]] || fail "pkgver() should skip the nightly tag, got: $pv_out"

# A hand-written template whose package() starts with a literal source cd: that cd is
# rewritten to the clone and no second cd is added.
cat >| "$PKGBUILD0" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
source=("git+https://github.com/example/demo.git#tag=v$pkgver?signed")
b2sums=('SKIP')

package() {
    cd "$srcdir/mytool"
    make DESTDIR="$pkgdir" install
}
PKG
run_git || fail "mode_git failed on a literal source cd"
assert_repo_cd package
pkg_cds="$(awk '/^package\(\)/ { f = 1; next } f && /^}/ { exit } f && /^[[:space:]]*cd / { n++ } END { print n + 0 }' "$PKGBUILD")"
[[ "$pkg_cds" == 1 ]] || fail "a literal source cd left $pkg_cds cd lines in package()"

# Braced ${srcdir} archive paths enter the clone in phases and hyphenated helpers, keeping
# their subdirectory. Helper scope ends only at the real closer, so a helper-local
# source_x86_64 does not keep an orphan checksum, and heredoc or string text stays literal.
cat >| "$PKGBUILD0" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64' 'aarch64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")
source_aarch64=('arm.patch')
b2sums=('SKIP')
sha256sums_x86_64=('orphan')
sha256sums_aarch64=('armsum')

_demo-helper() {
    source_x86_64=('helper-only.patch')
    cd "${srcdir}/${pkgname}-${pkgver}/tools"
    cd "${srcdir}/stage-$pkgver"
    cd "$srcdir/$pkgname-$_pkgver/doc"
    make -j${JOBS:-$(nproc)}
    cat > notes <<'EOF'
cd "${srcdir}/${pkgname}-${pkgver}"
}
EOF
    depends=(git)
}

build() {
    cd "${srcdir}/${pkgname}-${pkgver%.*}/sub"
    msg="text
}
cd \"$srcdir/$pkgname-$pkgver\""
    _demo-helper
}

check() (
    cd "$srcdir/$pkgname-${pkgver//./_}/t"
    case "$CARCH" in
        x86_64) echo x86 ;;
    esac
)

prepare() {
    if [[ -d "${srcdir}/${pkgname}-${pkgver}" ]]; then
        cd "${srcdir}/${pkgname}-${pkgver}"
    fi
}

package() {
    cd "${srcdir}/build"
    install -Dm644 x "$pkgdir/x"
}
PKG
REPO_NAME=upstream-demo run_git || fail "mode_git failed on braced srcdir paths and a hyphenated helper"
bash -n "$PKGBUILD" || fail "braced srcdir PKGBUILD failed bash -n"
# Print a function body without its header and closer; functions here end at a blank line.
fn_body() {
    awk -v fn="$1" '
        index($0, fn "()") == 1 || $0 == fn " {" { f = 1; next }
        f && /^$/ { exit }
        f { print }
    ' "$PKGBUILD" | sed '$d'
}
helper_body="$(fn_body _demo-helper)"
grep -Fqx '    cd "${srcdir}/upstream-demo/tools"' <<<"$helper_body" || fail "hyphenated helper did not enter the clone subdirectory"
grep -Fqx '    cd "${srcdir}/stage-$pkgver"' <<<"$helper_body" || fail "helper rewrote a staging cd"
grep -Fqx '    cd "$srcdir/upstream-demo/doc"' <<<"$helper_body" || fail "helper did not translate a \$_pkgver archive cd"
grep -Fqx 'cd "${srcdir}/${pkgname}-${pkgver}"' <<<"$helper_body" || fail "helper heredoc text was rewritten"
grep -Fqx '    make -j${JOBS:-$(nproc)}' <<<"$helper_body" || fail "helper body lost a nested expansion"
grep -Fqx '    depends=(git)' <<<"$helper_body" || fail "helper scope ended at a heredoc closer"
grep -Fqx 'makedepends=(git)' "$PKGBUILD" || fail "helper-local depends=(git) counted as a top-level dependency"
[[ "$(grep -c '^    cd ' <<<"$helper_body")" == 3 ]] || fail "helper received an entry cd"
build_body="$(fn_body build)"
[[ "$(sed -n '1p' <<<"$build_body")" == '    cd "${srcdir}/upstream-demo/sub"' ]] || fail "build() braced archive cd did not enter the clone subdirectory"
[[ "$(grep -c '^    cd ' <<<"$build_body")" == 1 ]] || fail "build() received a second entry cd"
grep -Fqx 'cd \"$srcdir/$pkgname-$pkgver\""' <<<"$build_body" || fail "build() string text was rewritten"
check_body="$(fn_body check)"
[[ "$(sed -n '1p' <<<"$check_body")" == '    cd "$srcdir/upstream-demo/t"' ]] || fail "subshell check() lost the clone subdirectory"
prepare_body="$(fn_body prepare)"
[[ "$(sed -n '1p' <<<"$prepare_body")" == '    cd "$srcdir/upstream-demo"' ]] || fail "a conditional braced cd suppressed the prepare() entry cd"
grep -Fqx '        cd "${srcdir}/upstream-demo"' <<<"$prepare_body" || fail "prepare() conditional braced cd was not rewritten"
package_body="$(fn_body package)"
[[ "$(sed -n '1p' <<<"$package_body")" == '    cd "$srcdir/upstream-demo"' ]] || fail "package() did not receive an entry cd"
grep -Fqx '    cd "${srcdir}/build"' <<<"$package_body" || fail "unrelated braced cd in package() was rewritten"
braced_sourced=$(bash --noprofile --norc -c '
    source "$1" || exit 1
    declare -p sha256sums_x86_64 >/dev/null 2>&1 && { echo "orphan sha256sums_x86_64 survived"; exit 1; }
    printf "%s %s\n" "${source_aarch64[*]}" "${sha256sums_aarch64[*]}"
' bash "$PKGBUILD") || fail "braced srcdir PKGBUILD: ${braced_sourced}"
[[ "$braced_sourced" == "arm.patch armsum" ]] || fail "real aarch64 source and checksum pair was lost: ${braced_sourced}"

# A phase that enters the release directory by its relative name runs in the clone instead, with or
# without braces, quotes, a trailing slash or a subdirectory. Only the first cd is the source cd.
# Usage: check_relative_cd <phase body> <expected body>
check_relative_cd() {
    local fn body
    {
        cat <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")
b2sums=('SKIP')
PKG
        for fn in prepare build package; do
            printf '\n%s() {\n%s\n}\n' "$fn" "$1"
        done
    } >| "$PKGBUILD0"
    REPO_NAME=upstream-demo run_git || fail "mode_git failed on a relative release cd: $1"
    for fn in prepare build package; do
        body="$(fn_body "$fn" | grep -Fvx -- "$base_line")"
        [[ "$body" == "$2" ]] || fail "${fn}() with a relative release cd: expected '$2', got '$body'"
    done
}
for rel_dir in '"$pkgname-$pkgver"' '"${pkgname}-${pkgver}"' '$pkgname-$pkgver' '"$pkgname"-"$pkgver"'; do
    check_relative_cd "    cd $rel_dir" '    cd "$srcdir/upstream-demo"'
done
check_relative_cd '    cd "$pkgname-$pkgver/"' '    cd "$srcdir/upstream-demo/"'
check_relative_cd '    cd ${pkgname}-${pkgver}/ || return 1' '    cd "$srcdir/upstream-demo"/ || return 1'
check_relative_cd '    cd "$pkgname-$pkgver/src/lib" && make' '    cd "$srcdir/upstream-demo/src/lib" && make'
check_relative_cd '    cd "$pkgname-$pkgver"/src' '    cd "$srcdir/upstream-demo"/src'
# Text outside the cd stays, and so does a cd that is relative to another directory.
check_relative_cd '    # cd "$pkgname-$pkgver"
    echo "$pkgname-$pkgver"
    cd "$srcdir"
    cd "$pkgname-$pkgver"
    install -Dm644 x "$pkgdir/usr/share/$pkgname-$pkgver/x"' '    # cd "$pkgname-$pkgver"
    echo "$pkgname-$pkgver"
    cd "$srcdir"
    cd "$srcdir/upstream-demo"
    install -Dm644 x "$pkgdir/usr/share/$pkgname-$pkgver/x"'
check_relative_cd '    cd "$pkgdir/opt"
    cd "$pkgname-$pkgver"' '    cd "$srcdir/upstream-demo"
    cd "$pkgdir/opt"
    cd "$pkgname-$pkgver"'
check_relative_cd '    cd "stage-$pkgver"' '    cd "$srcdir/upstream-demo"
    cd "stage-$pkgver"'
# A conditional cd does not stand for the entry cd.
check_relative_cd '    if true; then
        cd "$pkgname-$pkgver"
    fi' '    cd "$srcdir/upstream-demo"
    if true; then
        cd "$srcdir/upstream-demo"
    fi'
# Any other phase word that names the relative release directory names the clone too.
entry_cd='    cd "$srcdir/upstream-demo"
'
check_relative_cd '    cmake -B build -S "$pkgname-$pkgver" -DCMAKE_BUILD_TYPE=None
    install -Dm644 "$pkgname-$pkgver/LICENSE" "$pkgdir/usr/share/doc/$pkgname-$pkgver/LICENSE"' "$entry_cd"'    cmake -B build -S "$srcdir/upstream-demo" -DCMAKE_BUILD_TYPE=None
    install -Dm644 "$srcdir/upstream-demo/LICENSE" "$pkgdir/usr/share/doc/$pkgname-$pkgver/LICENSE"'
check_relative_cd '    arch-meson "$pkgname-$pkgver" build && make -C ${pkgname}-${pkgver}/src
    cp "$pkgname"-"$pkgver"/a "demo-$pkgver/b" .' "$entry_cd"'    arch-meson "$srcdir/upstream-demo" build && make -C "$srcdir/upstream-demo"/src
    cp "$srcdir/upstream-demo"/a "$srcdir/upstream-demo/b" .'
check_relative_cd '    local options=(
        -S "$pkgname-$pkgver"
    )
    cmake -B build \
        -S "$pkgname-$pkgver"
    (cd "$pkgname-$pkgver" && make)' "$entry_cd"'    local options=(
        -S "$srcdir/upstream-demo"
    )
    cmake -B build \
        -S "$srcdir/upstream-demo"
    (cd "$srcdir/upstream-demo" && make)'
check_relative_cd '    test -d "$pkgname-$pkgver" || return 1
    cd "$pkgname-$pkgver"
    make -C "$pkgname-$pkgver"' '    test -d "$srcdir/upstream-demo" || return 1
    cd "$srcdir/upstream-demo"
    make -C "$pkgname-$pkgver"'
# Text, another name and a path below another directory stay.
kept_words='    # make -C "$pkgname-$pkgver"
    echo building \
        "$pkgname-$pkgver"
    ln -s "$pkgname-$pkgver" "$pkgdir/opt/demo"
    make -C "$pkgname_$pkgver" VERSION="$pkgname-$pkgver"
    make -C "stage-$pkgver"
    cat > notes <<NOTES
make -C "$pkgname-$pkgver"
NOTES
    cd vendor
    make -C "$pkgname-$pkgver"'
check_relative_cd "$kept_words" "$entry_cd$kept_words"
# A one-line phase gets the same words; a helper runs wherever its caller is.
sed -i '/^prepare()/,$d' "$PKGBUILD0"
cat >> "$PKGBUILD0" <<'PKG'
_helper() {
    make -C "$pkgname-$pkgver"
}

build() { make -C "$pkgname-$pkgver"; }
PKG
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a one-line phase with a relative source word"
bash -n "$PKGBUILD" || fail "a one-line phase with a relative source word failed bash -n"
grep -Fqx '    make -C "$srcdir/upstream-demo"; }' "$PKGBUILD" || fail "a one-line phase kept its relative source word"
[[ "$(fn_body _helper)" == '    make -C "$pkgname-$pkgver"' ]] || fail "a word of a helper was rewritten"
# A space before the parentheses of the header changes nothing, on one line or several, and neither
# does the package name in the header of a split package.
check_relative_cd '    cd "$pkgname-$pkgver"
    make -C "$srcdir"' '    cd "$srcdir/upstream-demo"
    make -C "$srcdir"'
sed -i -E 's/^(prepare|build|package)\(\)/\1 ()/' "$PKGBUILD0"
cat >> "$PKGBUILD0" <<'PKG'

package_demo-doc() {
    cd "$pkgname-$pkgver"
    make -C "$srcdir"
}

_helper () {
    make -C "$pkgname-$pkgver"
}

check () { cd "$pkgname-$pkgver" && make; }
PKG
REPO_NAME=upstream-demo run_git || fail "mode_git failed on spaced phase headers"
bash -n "$PKGBUILD" || fail "spaced phase headers failed bash -n"
for fn in 'prepare ' 'build ' 'package ' package_demo-doc; do
    [[ "$(fn_body "$fn")" == $'    cd "$srcdir/upstream-demo"\n    make -C "$srcdir"' ]] ||
        fail "${fn}() kept its relative release cd: $(fn_body "$fn")"
done
[[ "$(fn_body '_helper ')" == '    make -C "$pkgname-$pkgver"' ]] || fail "a word of a spaced helper was rewritten"
[[ "$(grep -Fx -A 1 'check () {' "$PKGBUILD")" == $'check () {\n    cd "$srcdir/upstream-demo" && make; }' ]] ||
    fail "a one-line check () kept its relative release cd"
# The function keyword makes the same phases, with or without the parentheses.
check_relative_cd '    cmake -B build -S "$pkgname-$pkgver"' "$entry_cd"'    cmake -B build -S "$srcdir/upstream-demo"'
sed -i -E 's/^(prepare|package)\(\)/function \1/; s/^build\(\)/function build()/' "$PKGBUILD0"
cat >> "$PKGBUILD0" <<'PKG'

function package_demo-doc {
    cd "$pkgname-$pkgver"
    make -C "$srcdir"
}

function _helper {
    make -C "$pkgname-$pkgver"
}

function check { cd "$pkgname-$pkgver" && make; }

function package_demo-one { make -C "$pkgname-$pkgver"; }
PKG
REPO_NAME=upstream-demo run_git || fail "mode_git failed on function keyword phases"
bash -n "$PKGBUILD" || fail "function keyword phases failed bash -n"
for fn in 'function prepare' 'function build' 'function package'; do
    [[ "$(fn_body "$fn")" == "$entry_cd"'    cmake -B build -S "$srcdir/upstream-demo"' ]] ||
        fail "${fn} kept its relative source word: $(fn_body "$fn")"
done
[[ "$(fn_body 'function package_demo-doc')" == $'    cd "$srcdir/upstream-demo"\n    make -C "$srcdir"' ]] ||
    fail "function package_demo-doc kept its relative release cd"
[[ "$(fn_body 'function _helper')" == '    make -C "$pkgname-$pkgver"' ]] || fail "a word of a function keyword helper was rewritten"
[[ "$(grep -Fx -A 1 'function check {' "$PKGBUILD")" == $'function check {\n    cd "$srcdir/upstream-demo" && make; }' ]] ||
    fail "a one-line function check kept its relative release cd"
[[ "$(grep -Fx -A 2 'function package_demo-one {' "$PKGBUILD")" == $'function package_demo-one {\n'"$entry_cd"'    make -C "$srcdir/upstream-demo"; }' ]] ||
    fail "a one-line function package_demo-one kept its relative source word"
# A cd in a subshell ends with it, so the release cd after it is still the source cd. Inside the
# subshell, a cd after another one is relative to that directory.
check_relative_cd '    (
        cd "$pkgname-$pkgver/vendor"
        make
        cd "$pkgname-$pkgver"
    )
    (
        (
            cd vendor
        )
        cd "$pkgname-$pkgver/tools" && make
    )
    cd "$pkgname-$pkgver"
    make
    cd "$pkgname-$pkgver"' '    (
        cd "$srcdir/upstream-demo/vendor"
        make
        cd "$pkgname-$pkgver"
    )
    (
        (
            cd vendor
        )
        cd "$srcdir/upstream-demo/tools" && make
    )
    cd "$srcdir/upstream-demo"
    make
    cd "$pkgname-$pkgver"'
# A subshell cd does not stand for the entry cd.
check_relative_cd '    (
        cd "$pkgname-$pkgver/vendor" && make
    )
    make -C "$pkgname-$pkgver"' "$entry_cd"'    (
        cd "$srcdir/upstream-demo/vendor" && make
    )
    make -C "$srcdir/upstream-demo"'
# The generated phases really run in the checkout.
check_relative_cd '    cd "$pkgname-$pkgver" && pwd' '    cd "$srcdir/upstream-demo" && pwd'
mkdir -p "$tmp/rel-src/upstream-demo"
for fn in prepare build package; do
    # shellcheck disable=SC2016 # The child shell expands these.
    got=$(cd "$tmp/rel-src" && bash --noprofile --norc -c 'srcdir=$PWD; source "$1" && "$2"' bash "$PKGBUILD" "$fn") ||
        fail "${fn}() with a relative release cd failed"
    [[ "$got" == "$tmp/rel-src/upstream-demo" ]] || fail "${fn}() with a relative release cd ran in ${got}"
done

# A double-quoted string ending in $ holds a literal $, not a $" locale string, so each phase
# still closes at its own } and every later phase archive cd enters the clone.
cat >| "$PKGBUILD0" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")
b2sums=('SKIP')

build() {
    cd "$srcdir/demo-$pkgver"
    grep -q "^${pkgname}$" names
    [[ $x == *"$" ]] && echo 'dollar'
}

check() {
    cd "$srcdir/demo-$pkgver"
    printf '%s\n' "a $'b'"
}

package() {
    cd "$srcdir/demo-$pkgver"
    install -Dm644 x "$pkgdir/x"
}
PKG
run_git || fail "mode_git failed on a string ending in a dollar sign"
bash -n "$PKGBUILD" || fail "dollar-string PKGBUILD failed bash -n"
assert_repo_cd build
assert_repo_cd check
assert_repo_cd package
grep -Fqx '    grep -q "^${pkgname}$" names' "$PKGBUILD" || fail "string ending in a dollar sign was altered"
grep -Fqx '    [[ $x == *"$" ]] && echo '"'dollar'" "$PKGBUILD" || fail "pattern ending in a dollar sign was altered"
grep -Fqx "    printf '%s\\n' \"a \$'b'\"" "$PKGBUILD" || fail "string holding a dollar quote was altered"
[[ "$(grep -c 'demo-\$pkgver' "$PKGBUILD")" == 0 ]] || fail "a phase after a string ending in a dollar sign kept its archive cd"

# A helper defined inside a phase body, as name() { or function name {, pushes its own brace,
# so its indented } closes only the helper and a later root cd in the phase still enters the clone.
cat >| "$PKGBUILD0" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")
b2sums=('SKIP')

build() {
    cd "$srcdir/demo-$pkgver"
    helper() {
        echo build-helper
    }
    helper
    cd "$srcdir/demo-$pkgver/build-sub"
}

check() {
    cd "$srcdir/demo-$pkgver"
    function helper {
        echo check-helper
    }
    helper
    cd "$srcdir/demo-$pkgver/check-sub"
}

package() {
    cd "$srcdir/demo-$pkgver"
    function helper() {
        other () {
            echo package-other
        }
        echo package-helper
    }
    helper
    cd "$srcdir/demo-$pkgver/package-sub"
}
PKG
run_git || fail "mode_git failed on nested helper functions"
bash -n "$PKGBUILD" || fail "nested-helper PKGBUILD failed bash -n"
assert_repo_cd build
assert_repo_cd check
assert_repo_cd package
for sub in build-sub check-sub package-sub; do
    grep -Fqx "    cd \"\$srcdir/demo/$sub\"" "$PKGBUILD" || fail "a root cd after a nested helper was not rewritten ($sub)"
done
[[ "$(grep -c 'demo-\$pkgver' "$PKGBUILD")" == 0 ]] || fail "a phase with a nested helper kept an archive cd"

# A generated (stamped) template of every source kind enters the clone by the same rewrite of its
# source-root cd. The other lines stay as configured: $srcdir holds the local sources and the clone,
# and every value is quoted text.
prepare_repo "$tmp/stamped-source" main origin
: > "$AUR_DIR/.PKGBUILD.0.stamp"
mkdir -p "$tmp/stamped-src/upstream-demo/src"
: > "$tmp/stamped-src/upstream-demo/src/Makefile"
: > "$tmp/stamped-src/fix.patch"
stamped_lines='    test -f src/Makefile
    test -f "$srcdir/fix.patch"
    (cd "$srcdir" && test -f fix.patch)
    cd src
    test -f Makefile'
for source_row in 'release|$pkgname-$pkgver' 'archive|upstream-demo-$pkgver' 'signed-tag|$pkgname'; do
    IFS='|' read -r source_kind source_dir <<< "$source_row"
    write_pkgbuild0 "$PKGBUILD0"
    sed -i "s/^pkgdesc=.*/pkgdesc='Prints \$pkgname'/" "$PKGBUILD0"
    for fn in prepare build package; do
        printf '\n%s() {\n    cd "$srcdir/%s" || return 1\n%s\n}\n' "$fn" "$source_dir" "$stamped_lines" >> "$PKGBUILD0"
    done
    PKG_SOURCE="$source_kind" REPO_NAME=upstream-demo run_git || fail "mode_git failed on a stamped $source_kind template"
    grep -Fqx "pkgdesc='Prints \$pkgname'" "$PKGBUILD" || fail "the description of a stamped $source_kind template changed"
    for fn in prepare build package; do
        body="$(fn_body "$fn")"
        [[ "$body" == '    cd "$srcdir/upstream-demo" || return 1'$'\n'"$stamped_lines" ]] ||
            fail "${fn}() of a stamped $source_kind template should only have its source-root cd rewritten, got '$body'"
        # shellcheck disable=SC2016 # The child shell expands these.
        (cd "$tmp/stamped-src" && bash --noprofile --norc -c 'srcdir=$PWD; source "$1"; set -e; "$2"' bash "$PKGBUILD" "$fn") ||
            fail "${fn}() of a stamped $source_kind template failed in the checkout"
    done
done

# The copy rules of a generated template install to the paths of the release package in the -git
# package too. The license directory stays per package.
prepare_repo "$tmp/copy-dest" main origin
git -C "$PROJECT_ROOT" remote add origin https://github.com/example/demo.git
mkdir -p "$PROJECT_ROOT/lib" "$PROJECT_ROOT/bin" "$PROJECT_ROOT/notices"
printf 'echo common\n' > "$PROJECT_ROOT/lib/common.sh"
printf '#!/bin/bash\n. /usr/lib/demo/common.sh\n' > "$PROJECT_ROOT/bin/demo"
printf 'notice\n' > "$PROJECT_ROOT/notices/NOTICE"
printf 'license text\n' > "$PROJECT_ROOT/LICENSE"
cat > "$AUR_DIR/aurgen.install.yaml" <<'YAML'
executables:
  source: bin
  destination: usr/bin
  permissions: executable
libraries:
  source: lib
  destination: usr/lib/$pkgname
  permissions: read-only
  exclude: [$pkgname]
nested:
  source: lib
  destination: opt/$pkgname/$pkgname-data
  permissions: read-only
notices:
  source: notices
  destination: usr/share/licenses/$pkgname
  permissions: read-only
YAML
git -C "$PROJECT_ROOT" add lib bin notices LICENSE aur/aurgen.install.yaml
git -C "$PROJECT_ROOT" commit -q -m payload
# Usage: generate_copy_template <package>
generate_copy_template() {
    rm -f "$PKGBUILD0" "$AUR_DIR/.PKGBUILD.0.stamp"
    (
        export PKGNAME="$1" REPO_NAME=demo LIB_INSTALL_DIR="$ROOT/lib" AURGEN_MODE=test
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh" || exit 1
        load_aurgen_config || exit 1
        gen_pkgbuild0
    ) >"$tmp/gen.out" 2>"$tmp/gen.err" || { cat "$tmp/gen.err"; fail "gen_pkgbuild0 failed for $1"; }
    [[ -f "$AUR_DIR/.PKGBUILD.0.stamp" ]] || fail "the generated template of $1 has no stamp"
}
# Usage: staged_paths <recipe> <srcdir>; runs package() and lists the files it installs.
staged_paths() {
    rm -rf "$tmp/copy-pkg"
    mkdir -p "$tmp/copy-pkg"
    # shellcheck disable=SC2016 # The child shell expands these.
    (cd "$2" && bash --noprofile --norc -c 'srcdir=$PWD pkgdir=$2; source "$1" && package' bash "$1" "$tmp/copy-pkg") >&2 || return 1
    (cd "$tmp/copy-pkg" && find . -type f | LC_ALL=C sort)
}
generate_copy_template demo
cp "$PKGBUILD0" "$tmp/copy-release"
grep -Fqx '    copy_tree "lib" "usr/lib/$pkgname" "644" '"'\$pkgname'" "$PKGBUILD0" || fail "the release template changed its copy destination"
run_git || fail "mode_git failed on a generated template with copy rules"
cmp -s "$PKGBUILD0" "$tmp/copy-release" || fail "mode_git changed the release template"
[[ "$(fn_body package | head -n 1)" == "$base_line" ]] || fail "package() of the -git recipe does not name the release package"
grep -Fqx '    copy_tree "lib" "usr/lib/$pkgname" "644" '"'\$pkgname'" "$PKGBUILD" || fail "mode_git rewrote a copy rule"
grep -Fqx '    copy_tree "bin" "usr/bin" "755"' "$PKGBUILD" || fail "a destination without \$pkgname changed"
got="$(grep -F 'realpath -ez -- "$srcdir"' "$PKGBUILD0")" || fail "the release template has no source root check"
grep -Fqx -- "$got" "$PKGBUILD" || fail "mode_git changed the generated source root check"
mkdir -p "$tmp/copy-src/demo"
cp -R "$PROJECT_ROOT/lib" "$PROJECT_ROOT/bin" "$PROJECT_ROOT/notices" "$PROJECT_ROOT/LICENSE" "$tmp/copy-src/demo/"
# The release recipe enters its versioned directory: the same tree under the other name.
ln -s demo "$tmp/copy-src/demo-$(sed -n 's/^pkgver=//p' "$PKGBUILD0")"
release_paths="$(staged_paths "$PKGBUILD0" "$tmp/copy-src")" || fail "package() of the release template failed"
git_paths="$(staged_paths "$PKGBUILD" "$tmp/copy-src")" || fail "package() of the -git recipe failed"
grep -Fqx ./usr/lib/demo/common.sh <<<"$git_paths" || fail "the -git package does not install usr/lib/demo/common.sh: $git_paths"
grep -Fqx ./usr/share/licenses/demo-git/LICENSE <<<"$git_paths" || fail "the -git package lost its own license directory: $git_paths"
[[ "${git_paths//licenses\/demo-git\//licenses/demo/}" == "$release_paths" ]] ||
    fail "the -git package installs '$git_paths', the release package '$release_paths'"
touch "$tmp/copy-src/demo/bin/.gitkeep" "$tmp/copy-src/demo/bin/README.md"
[[ "$(staged_paths "$PKGBUILD0" "$tmp/copy-src")" == "$release_paths" ]] || fail "the release package installs a placeholder or a page in usr/bin"
[[ "$(staged_paths "$PKGBUILD" "$tmp/copy-src")" == "$git_paths" ]] || fail "the -git package installs a placeholder or a page in usr/bin"
# A line of the configuration sees the same name, so it finds the copied files. The license
# directory stays per package, whoever writes it.
cp "$AUR_DIR/aurgen.install.yaml" "$tmp/copy-rules.yaml"
# Usage: check_own_line <package key> <line>
check_own_line() {
    local release git_pkg
    { cat "$tmp/copy-rules.yaml"; printf 'package:\n  %s:\n    - %s\n' "$1" "$2"; } > "$AUR_DIR/aurgen.install.yaml"
    generate_copy_template demo
    grep -Fqx "    $2" "$PKGBUILD0" || fail "the template lacks the $1 line: $2"
    run_git || fail "mode_git failed with the $1 line: $2"
    [[ "$(fn_body "${1/post_/}" | head -n 1)" == "$base_line" ]] || fail "the phase of the $1 line does not name the release package: $2"
    release="$(staged_paths "$PKGBUILD0" "$tmp/copy-src")" || fail "package() of the release failed with the $1 line: $2"
    git_pkg="$(staged_paths "$PKGBUILD" "$tmp/copy-src")" || fail "package() of the -git recipe failed with the $1 line: $2"
    [[ "$git_pkg" == *./usr/share/licenses/demo-git/LICENSE* && "${git_pkg//licenses\/demo-git\//licenses/demo/}" == "$release" ]] ||
        fail "with the $1 line $2 the -git package installs '$git_pkg', the release package '$release'"
}
check_own_line post_package 'chmod 755 "$pkgdir/usr/lib/$pkgname/common.sh" || return 1'
check_own_line post_package 'chmod 755 "$pkgdir/usr/lib/${pkgname%-git}/common.sh" || return 1'
check_own_line post_package 'ln -s "/usr/lib/$pkgname/common.sh" "$pkgdir/usr/bin/demo-common"'
[[ -f "$tmp/copy-pkg$(readlink "$tmp/copy-pkg/usr/bin/demo-common")" ]] || fail "the post_package symlink dangles in the -git package"
check_own_line post_package 'install -Dm755 bin/demo "$pkgdir/usr/lib/${pkgname}/demo"'
check_own_line post_package 'install -Dm644 notices/NOTICE "$pkgdir/usr/share/licenses/$pkgname/$pkgname.txt"'
check_own_line post_package 'install -Dm644 notices/NOTICE "$pkgdir"/usr/share/licenses/"${pkgname}"/EXTRA'
check_own_line post_package 'install -d "$pkgdir"/usr/share/{doc,licenses}/$pkgname; cp notices/NOTICE "$pkgdir"/usr/share/licenses/$pkgname/'
check_own_line post_package 'dir="$pkgdir/usr/share/licenses"; install -Dm644 notices/NOTICE "$dir/$pkgname/EXTRA"'
for fn in prepare build; do
    check_own_line "$fn" 'test "$pkgname" = demo'
    # shellcheck disable=SC2016 # The child shell expands these.
    (cd "$tmp/copy-src" && bash --noprofile --norc -c 'srcdir=$PWD; source "$1"; "$2"' bash "$PKGBUILD" "$fn") || fail "$fn() does not see the release name"
done
# Only the license and the source directory name the package: such a recipe needs no other name.
cat > "$AUR_DIR/aurgen.install.yaml" <<'YAML'
executables:
  source: bin
  destination: usr/bin
  permissions: executable
package:
  source: signed-tag
  post_package:
    - install -Dm644 notices/NOTICE "$pkgdir/usr/share/licenses/$pkgname/EXTRA"
    - test "${pkgname%-git}" = demo
YAML
generate_copy_template demo
grep -Fqx '    cd "$srcdir/$pkgname"' "$PKGBUILD0" || fail "the signed-tag template has no source cd"
PKG_SOURCE=signed-tag run_git || fail "mode_git failed on a signed-tag template"
! grep -Eq 'local pkgname=|_release_name=' "$PKGBUILD" || fail "mode_git set the release name in a recipe that does not use it"
[[ "$(grep -F usr/share/licenses "$PKGBUILD")" == "$(grep -F usr/share/licenses "$PKGBUILD0")" ]] || fail "mode_git rewrote a license directory without need"
cp "$tmp/copy-rules.yaml" "$AUR_DIR/aurgen.install.yaml"
# A release package that is itself named demo-git has the same name, and so the same paths.
generate_copy_template demo-git
PKGNAME=demo-git REPO_NAME=demo run_git || fail "mode_git failed for a package named demo-git"
! grep -Fq 'local pkgname=' "$PKGBUILD" || fail "mode_git renamed a package named demo-git"
[[ "$(grep -F usr/share/licenses "$PKGBUILD")" == "$(grep -F usr/share/licenses "$PKGBUILD0")" ]] || fail "mode_git rewrote the license directory of a package named demo-git"
# The functions of a hand-written template see the release name too: backup= and package() name the
# same file, and a helper, a here-document and a quoted text need no rewrite. Only the clone exists
# from here on.
rm "$tmp"/copy-src/demo-*
generate_copy_template demo
rm -f "$AUR_DIR/.PKGBUILD.0.stamp"
cat > "$PKGBUILD0" <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
# $pkgname is the name of the program.
pkgdesc='Reads $pkgname.conf' # and $pkgname
arch=('any')
url="https://github.com/example/it's-$pkgname"
license=('MIT')
backup=("etc/$pkgname/$pkgname.conf"
        'etc/$pkgname.conf')
_plain='one
it is $pkgname'
_text="one
it's $pkgname"
_more="\$pkgname "a#$pkgname
_derived=${pkgname#de}-"${pkgname/mo/x}"-${#pkgname}-'${pkgname#de}'
source=("$pkgname-$pkgver.tar.gz")
b2sums=('SKIP')

_ldir=usr/share/licenses
_install_license() { install -Dm644 LICENSE "$pkgdir/$_ldir/$pkgname/LICENSE"; }

package() {
    cd "$srcdir/$pkgname-$pkgver"
    install -Dm644 lib/common.sh "$pkgdir/etc/$pkgname/$pkgname.conf"
    install -Dm755 /dev/stdin "$pkgdir/usr/bin/$pkgname" <<EOF
#!/bin/sh
exec cat /etc/$pkgname/$pkgname.conf
EOF
    _install_license
    : "$pkgdir/usr/share/licenses/$pkgname_x"
}
PKG
run_git || fail "mode_git failed on a hand-written template that names \$pkgname"
got="$(staged_paths "$PKGBUILD" "$tmp/copy-src")" || fail "package() of the hand-written -git recipe failed"
[[ "$got" == $'./etc/demo/demo.conf\n./usr/bin/demo\n./usr/share/licenses/demo-git/LICENSE' ]] || fail "the hand-written -git recipe installs: $got"
grep -Fqx 'exec cat /etc/demo/demo.conf' "$tmp/copy-pkg/usr/bin/demo" || fail "a here-document of package() does not name the release package"
got="$(env -i PATH="$PATH" bash --noprofile --norc -c 'source "$1"; printf "%s\n" "$pkgname" "$pkgdesc" "$url" "${backup[@]}" "$_plain" "$_text" "$_more" "$_derived"' bash "$PKGBUILD")"
[[ "$got" == $'demo-git\nReads $pkgname.conf\nhttps://github.com/example/it\'s-demo\netc/demo/demo.conf\netc/$pkgname.conf\none\nit is $pkgname\none\nit\'s demo\n$pkgname a#demo\nmo-dex-4-${pkgname#de}' ]] || fail "wrong fields of the hand-written -git recipe: $got"
grep -Fqx '# $pkgname is the name of the program.' "$PKGBUILD" || fail "mode_git rewrote a comment"
grep -Fqx "$(grep '^_install_license()' "$PKGBUILD0")" "$PKGBUILD" || fail "mode_git rewrote a helper without need"
grep -Fqx '    : "$pkgdir/usr/share/licenses/$pkgname_x"' "$PKGBUILD" || fail "mode_git rewrote another variable"
grep -Fqx "pkgdesc='Reads \$pkgname.conf' # and \$pkgname" "$PKGBUILD" || fail "mode_git rewrote quoted text or a comment"
# A package() on one line installs the same way.
sed '/^package() {$/,$d' "$PKGBUILD0" > "$tmp/one-line"
text='cd "$srcdir/$pkgname-$pkgver"; install -Dm755 bin/demo "$pkgdir/usr/bin/$pkgname"; _install_license'
relative='install -Dm755 "$pkgname-$pkgver/bin/demo" "$pkgdir/usr/bin/$pkgname"; cd "$srcdir/$pkgname-$pkgver"; _install_license'
for fn in "package() { $text; } # {}" "package() ( $text )" "function package { $text; }" "package() { $relative; }" \
    $'package()\n{ '"$text"$'\n}' $'function package ()\n{\n'"$text"$'\n} > >(cat >&2)' \
    $'_enter() { cd "$srcdir/$pkgname-$pkgver"; }\npackage() { _enter || return; '"${text#*; }; }"; do
    { cat "$tmp/one-line"; printf '%s\n' "$fn"; } > "$PKGBUILD0"
    run_git || fail "mode_git failed on: $fn"
    got="$(staged_paths "$PKGBUILD" "$tmp/copy-src")" || fail "the -git recipe failed for: $fn"
    [[ "$got" == $'./usr/bin/demo\n./usr/share/licenses/demo-git/LICENSE' ]] || fail "the -git recipe installs '$got' for: $fn"
done
# Every path through the release directory leads to the clone, wherever the function is. Files beside
# it, comments and quoted text keep their names.
sed '/^_ldir=/,$d' "$tmp/one-line" > "$PKGBUILD0"
cat > "$tmp/paths" <<'PKG'
_doc() { install -Dm644 "$srcdir/$pkgname-$pkgver/notices/NOTICE" "$pkgdir/usr/share/doc/$pkgname/NOTICE"; }
package() {
    cd "$pkgdir"
    # from $srcdir/$pkgname-$pkgver/bin
    install -Dm755 $srcdir/$pkgname-$pkgver/bin/demo usr/bin/demo
    cp -r $srcdir/$pkgname-$pkgver usr/src
    install -Dm644 "${srcdir}/${pkgname}-${pkgver//-/_}/LICENSE" "usr/share/licenses/$pkgname/LICENSE"
    : "$srcdir/$pkgname" "$srcdir/$pkgname-$pkgver.conf" "$srcdir/$_other-$pkgver/x" '
    $srcdir/$pkgname-$pkgver/x'
    _doc
    cd $srcdir/$pkgname-$pkgver && install -Dm644 lib/common.sh "$pkgdir/usr/lib/$pkgname/common.sh"
}
PKG
cat "$tmp/paths" >> "$PKGBUILD0"
run_git || fail "mode_git failed on paths through the release directory"
got="$(staged_paths "$PKGBUILD" "$tmp/copy-src")" || fail "the -git recipe does not find its files: $(sed -n '/^_doc()/,$p' "$PKGBUILD")"
[[ "$(grep -v ^./usr/src/ <<<"$got")" == $'./usr/bin/demo\n./usr/lib/demo/common.sh\n./usr/share/doc/demo/NOTICE\n./usr/share/licenses/demo-git/LICENSE' && "$got" == *./usr/src/bin/demo* ]] ||
    fail "the -git recipe installs: $got"
[[ "$(grep -c -Fx -f <(sed -n '/#/p; /: "/p; /^    \$srcdir/p' "$tmp/paths") "$PKGBUILD")" == 3 ]] || fail "mode_git rewrote a path that does not lead through the release directory"
# A license directory with a written name, or named at the top level, is the one of the release package.
for text in '$_dest' 'usr/share/licenses/demo' 'usr/share/licenses/$_pkgname'; do
    sed '/^_ldir=/,$d' "$tmp/one-line" > "$PKGBUILD0"
    echo '_pkgname=demo' >> "$PKGBUILD0"
    [[ "$text" != '$_dest' ]] || echo '_dest="usr/share/licenses/$pkgname"' >> "$PKGBUILD0"
    printf 'package() {\n    install -Dm644 "$srcdir/$pkgname-$pkgver/LICENSE" "$pkgdir/%s/LICENSE"\n}\n' "$text" >> "$PKGBUILD0"
    run_git || fail "mode_git failed on a license directory named $text"
    got="$(staged_paths "$PKGBUILD" "$tmp/copy-src")" || fail "the -git recipe failed for a license directory named $text"
    [[ "$got" == ./usr/share/licenses/demo-git/LICENSE ]] || fail "the -git recipe installs '$got' for a license directory named $text"
done
sed '/^_ldir=/,$d' "$tmp/one-line" > "$PKGBUILD0"
printf '# See licenses.\npackage() { # installs\n    install -Dm644 "$srcdir/$pkgname-$pkgver/LICENSE" "$pkgdir/usr/share/licenses/$pkgname/LICENSE"\n}\n' >> "$PKGBUILD0"
run_git || fail "mode_git failed on the usual license directory"
! grep -Eq 'local pkgname=|mv -T' "$PKGBUILD" || fail "mode_git renamed the usual license directory"
grep -Fqx 'package() { # installs' "$PKGBUILD" || fail "mode_git split a header with a comment"
# A local source named after the package keeps the release name.
touch "$tmp/copy-src/demo.desktop"
sed -i '/^package()/a\    install -Dm644 "$srcdir/$pkgname.desktop" -t "$pkgdir/usr/share/applications"' "$PKGBUILD0"
run_git || fail "mode_git failed on a local source named after the package"
got="$(staged_paths "$PKGBUILD" "$tmp/copy-src")" || fail "the -git recipe does not find a local source named after the package"
[[ "$got" == $'./usr/share/applications/demo.desktop\n./usr/share/licenses/demo-git/LICENSE' ]] || fail "the -git recipe installs '$got' with a local source"

# pkgrel comes from the published <name>-git AUR clone, as in aur mode: an unchanged recipe keeps
# the published pkgrel, a changed one gets the next, another pkgver starts at 1, and without a
# clone the template's pkgrel stays. The offline dry runs of test and golden never read the clone.
prepare_repo "$tmp/reconcile" main origin
sed -i 's/^pkgrel=.*/pkgrel=2/' "$PKGBUILD0"
reconcile_clone="$XDG_DATA_HOME/aurgen/aur/demo-git"
# Usage: run_reconcile [offline]; mode_git with the AUR integration library and aur mode loaded, as
# an offline dry run of test and golden when <offline> is 1.
run_reconcile() {
    (
        export LIB_INSTALL_DIR="$ROOT/lib" _AURGEN_OFFLINE_DRY_RUN="${1:-0}"
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh" || exit 1
        mode_git
    ) >"$tmp/git.out" 2>"$tmp/git.err"
}
# Usage: check_pkgrel <expected> <label>
check_pkgrel() {
    grep -qx "pkgrel=$1" "$PKGBUILD" || fail "$2: PKGBUILD does not have pkgrel=$1"
    grep -qx "pkgrel=$1" "$AUR_DIR/PKGBUILD.git" || fail "$2: PKGBUILD.git does not have pkgrel=$1"
}
# Usage: publish_clone <pkgver> <pkgrel>; the clone publishes the last generated recipe at that version.
publish_clone() {
    mkdir -p "$reconcile_clone" || exit 1
    sed -e "s/^pkgver=.*/pkgver=$1/" -e "s/^pkgrel=.*/pkgrel=$2/" "$PKGBUILD" >| "$reconcile_clone/PKGBUILD" || exit 1
    printf 'pkgbase = demo-git\n\tpkgver = %s\n\tpkgrel = %s\n\npkgname = demo-git\n' "$1" "$2" >| "$reconcile_clone/.SRCINFO" || exit 1
}
run_reconcile || fail "mode_git failed without an AUR clone"
check_pkgrel 2 "no clone"
publish_clone 1.0.0 3
run_reconcile || fail "mode_git failed with an unchanged recipe in the AUR clone"
check_pkgrel 3 "unchanged recipe"
grep -Fq "keeping pkgrel=3" "$tmp/git.out" || fail "unchanged recipe: the log does not say the published pkgrel is kept"
run_reconcile 1 || fail "mode_git failed in an offline dry run"
check_pkgrel 2 "offline dry run"
! grep -Fq "$reconcile_clone" "$tmp/git.out" "$tmp/git.err" || fail "offline dry run: the AUR clone was read"
sed -i "s/^pkgdesc=.*/pkgdesc='demo, changed'/" "$PKGBUILD0"
run_reconcile || fail "mode_git failed with a changed recipe"
check_pkgrel 4 "changed recipe"
publish_clone 0.9.0 3
run_reconcile || fail "mode_git failed with a new pkgver"
check_pkgrel 1 "new pkgver"
# At the published pkgver, AURGEN_BUMP_PKGREL=1 bumps an unchanged recipe as aur mode does, and a
# pkgrel raised in PKGBUILD.0 above the clone's is a rebuild that stays.
publish_clone 1.0.0 3
AURGEN_BUMP_PKGREL=1 run_reconcile || fail "mode_git failed under AURGEN_BUMP_PKGREL=1"
check_pkgrel 4 "AURGEN_BUMP_PKGREL=1"
sed -i 's/^pkgrel=.*/pkgrel=5/' "$PKGBUILD0"
run_reconcile || fail "mode_git failed with a raised template pkgrel"
check_pkgrel 5 "raised template pkgrel"
grep -Fq "keeping pkgrel=5" "$tmp/git.out" || fail "raised template pkgrel: the log does not say the raised pkgrel is kept"
sed -i 's/^pkgrel=.*/pkgrel=2/' "$PKGBUILD0"
run_reconcile || fail "mode_git failed with a template pkgrel below the clone's"
check_pkgrel 3 "template pkgrel below the clone's"
publish_clone 1.0.0 2.1
run_reconcile || fail "mode_git failed with a minor pkgrel in the AUR clone"
check_pkgrel 2.1 "minor pkgrel"

# A co-maintainer's pkgrel or pkgver that is not plain text stops a real and a dry run before it
# reaches a file makepkg sources, and the error shows no raw control character.
cp "$PKGBUILD" "$tmp/good-recipe"
# Usage: check_refused <label> <pkgver> <pkgrel>
check_refused() {
    local dry
    # The clone's recipe differs from the new one only in pkgrel, so its pkgrel would be kept.
    rel="$3" awk '/^pkgrel=/ { print "pkgrel=" ENVIRON["rel"]; next } { print }' "$tmp/good-recipe" >| "$reconcile_clone/PKGBUILD" || exit 1
    printf 'pkgbase = demo-git\n\tpkgver = %s\n\tpkgrel = %s\n' "$2" "$3" >| "$reconcile_clone/.SRCINFO" || exit 1
    for dry in 0 1; do
        rm -f "$PKGBUILD" "$AUR_DIR/PKGBUILD.git"
        if (
            # Source the recipe as makepkg does.
            generate_srcinfo() { bash -c '. "$1"' _ "$PKGBUILD"; }
            dry_run="$dry" run_reconcile
        ); then
            fail "$1 (dry_run=$dry): mode_git accepted the clone's version"
        fi
        [[ ! -e "$tmp/marker" ]] || fail "$1 (dry_run=$dry): the clone's text was run"
        grep -Fq "from $reconcile_clone/.SRCINFO" <<< "$(grep -F "Refusing the published" "$tmp/git.err")" ||
            fail "$1 (dry_run=$dry): the error does not name the clone's .SRCINFO"
        ! grep -Fqs "$tmp/marker" "$PKGBUILD" "$AUR_DIR/PKGBUILD.git" || fail "$1 (dry_run=$dry): the clone's text reached a PKGBUILD"
        ! grep -Fq $'\033' "$tmp/git.out" "$tmp/git.err" || fail "$1 (dry_run=$dry): a raw escape character was printed"
    done
}
check_refused "command in pkgrel" 1.0.0 "1;touch $tmp/marker"
check_refused "escape in pkgrel" 1.0.0 $'3\033[2J'
check_refused "command in pkgver" "1.0.0;touch $tmp/marker" 3
check_refused "hyphen in pkgver" 1.0-0 3
# A clone without a .SRCINFO is still only an unpublished one.
rm -f "$reconcile_clone/.SRCINFO"
run_reconcile || fail "mode_git failed with a clone without a .SRCINFO"
check_pkgrel 2 "clone without a .SRCINFO"
