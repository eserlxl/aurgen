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
        mkdir -p src/demo || exit 1
        if git -C src/demo rev-parse --git-dir >/dev/null 2>&1; then
            echo "makepkg found the parent project from an extracted directory" >&2
            exit 1
        fi
        sed -i "s/^pkgver=.*/pkgver=${BUILT_VERSION:?}/" PKGBUILD || exit 1
        if [[ -n "${INTERRUPT_BUILD:-}" ]]; then
            kill -s "$INTERRUPT_BUILD" "${TEST_CLI_PID:?}"
            exit 1
        fi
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
    grep -qF 's/^v//;s/\([^-]*-g\)/r\1/;s/[^[:alnum:]._+]/./g' "$file" || fail "pkgver sed does not match the standard transform"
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

REPO_NAME=io.github.example.Demo run_git || fail "mode_git failed for a .github repository"
grep -Fxq 'source=("io.github.example.Demo::git+https://github.com/example/io.github.example.Demo.git#branch=release/1")' "$PKGBUILD" ||
    fail "makepkg would shorten the clone name at .git"
grep -Fq 'cd "$srcdir/io.github.example.Demo"' "$PKGBUILD" || fail "pkgver does not enter the named clone"

(
    # shellcheck disable=SC2034 # mode_git reads it
    PKG_LOCAL_SOURCES=(demo demo-src)
    printf '%s\n' 'package() {' '    cd "$srcdir/$pkgname-$pkgver"' '}' >> "$PKGBUILD0"
    run_git || fail "mode_git failed with a launcher named after the clone"
    grep -Fq 'source=("demo-src-src::git+https://github.com/example/demo.git#branch=release/1"' "$PKGBUILD" ||
        fail "the clone name collides with a local file"
    [[ "$(grep -Fc 'cd "$srcdir/demo-src-src"' "$PKGBUILD")" == 2 ]] ||
        fail "pkgver and package must both enter the renamed clone"
) || exit 1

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
    # Interrupt after makepkg changes pkgver, with no earlier pair to restore.
    for signal in INT KILL; do
        rm -f aur/PKGBUILD aur/.SRCINFO
        rc=0
        env -i HOME="$HOME" PATH="$PATH" GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file \
            BUILT_VERSION="$expect" INTERRUPT_BUILD="$signal" \
            bash -c 'export TEST_CLI_PID=$$; exec "$@"' _ "$ROOT/bin/aurgen" -n --build-only git \
            >| "$tmp/git.out" 2>| "$tmp/git.err" || rc=$?
        if [[ "$signal" == KILL ]]; then
            (( rc == 137 )) || fail "missed SIGKILL during build ($rc)"
            printf 'manual edit\n' >| aur/.SRCINFO
            "$ROOT/bin/aurgen" -n recover >| "$tmp/recover.out" 2>&1 || fail "recover after SIGKILL failed"
            grep -Fxq 'manual edit' aur/.aurgen-recover-saved.*/.SRCINFO || fail "recover lost the metadata edit"
        else
            (( rc == 130 )) || fail "interrupted build exited $rc"
        fi
        assert_paired_vcs_files "$signal during first build" "$PKGBUILD" "$PWD/aur/.SRCINFO" 1.2.3
    done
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

# The checkout takes the place of the release directory in inline functions. A phase that does not
# name it starts in $srcdir, as in the release recipe.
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
    [[ "$(build)" == "$srcdir/demo" ]] || fail "inline build() did not run in the checkout"
    for fn in prepare check package; do
        [[ "$("$fn")" == "$srcdir" ]] || fail "inline $fn() did not start in \$srcdir"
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
    cd "$srcdir/demo-$pkgver"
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
url="https://github.com/example/${pkgbase}"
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

# A pkgbase that the template sets is that of the -git package, too.
write_fields_pkgbuild0 demo
sed -i 's/^pkgbase=.*/pkgbase=demo-suite\n_title="${pkgbase^} ${pkgname^}"/' "$PKGBUILD0"
run_git || fail "mode_git failed for a template with a pkgbase of its own: $(cat "$tmp/git.err")"
grep -Fxq '_title="${pkgbase^} ${_release_name^}"' "$PKGBUILD" || fail "the pkgbase of a template: $(grep '^_title=' "$PKGBUILD")"
# Without one it is unset when makepkg reads the release recipe, and set in a later reading of the -git recipe.
write_fields_pkgbuild0 demo
sed -i 's/^pkgbase=.*/_title="${pkgbase:-suite} ${#pkgbase} ${pkgname^}"/' "$PKGBUILD0"
run_git || fail "mode_git failed for a template that asks for a pkgbase: $(cat "$tmp/git.err")"
[[ "$(pkgbase=demo-git _release_base=x bash -c 'source "$1"; echo "$_title"' bash "$PKGBUILD")" == 'suite 0 Demo' ]] || fail "a pkgbase that the template does not set: $(grep '^_title=' "$PKGBUILD")"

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
run_pkgver() (
    # shellcheck disable=SC1090
    source "$PKGBUILD" >/dev/null 2>&1
    srcdir="$pv_src"
    pkgver
)
pv_out="$(run_pkgver)" || fail "generated pkgver() failed"
[[ "$pv_out" == 1.9.0.r1.g* ]] || fail "pkgver() should skip the nightly tag, got: $pv_out"
# makepkg runs the version as a part of the recipe. git prints the name that is inside of an annotated tag, which can be another one.
pv_tag="$(printf 'object %s\ntype commit\ntag v9$(touch${IFS}mark);`x`/"\ntagger t <t@example.com> 1700000000 +0000\n\nx\n' "$(git -C "$pv_src/demo" rev-parse HEAD)" |
    git -C "$pv_src/demo" hash-object -t tag -w --stdin --literally)"
git -C "$pv_src/demo" update-ref refs/tags/v9 "$pv_tag"
pv_out="$(run_pkgver)" || fail "generated pkgver() failed on a tag with a command in its name"
[[ "$pv_out" == 9..touch..IFS.mark*.r0.g* && "$pv_out" != *[^[:alnum:]._+]* ]] || fail "pkgver() prints what makepkg would run: $pv_out"

# Print a function body without its header and closer; functions here end at a blank line.
# Usage: fn_body <function> [recipe]
fn_body() {
    awk -v fn="$1" '
        index($0, fn "()") == 1 || $0 == fn " {" { f = 1; next }
        f && /^$/ { exit }
        f { print }
    ' "${2:-$PKGBUILD}" | sed '$d'
}

# Function scope ends only at the real closer, so a helper-local source_x86_64 does not keep an orphan checksum.
# The text of the here-document and of the string names the release directory, so every function stays as it is.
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
_pkgver=${pkgver//_/-}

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
    local kind=$(case "$CARCH" in x86_64) { echo 64; } ;; esac)
    cd "${srcdir}/${pkgname}-${pkgver/_/-}/sub"
    msg="text
}
cd \"$srcdir/$pkgname-$pkgver\""
    _demo-helper
}

check() (
    cd "$srcdir/$pkgname-${pkgver%%-*}/t"
    case "$CARCH" in
        x86_64) echo x86 ;;
    esac
)

prepare() {
    if [[ -d "${srcdir}/${pkgname}-${pkgver}/x" ]]; then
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
[[ "$(fn_body _demo-helper)" == "$(fn_body _demo-helper "$PKGBUILD0")" ]] || fail "the hyphenated helper changed: $(fn_body _demo-helper)"
for fn in build check prepare package; do
    [[ "$(fn_body "$fn")" == *$'\n    _name_clone\n'"$(fn_body "$fn" "$PKGBUILD0")" ]] || fail "$fn() changed: $(fn_body "$fn")"
done
grep -Fqx 'makedepends=(git)' "$PKGBUILD" || fail "helper-local depends=(git) counted as a top-level dependency"
braced_sourced=$(bash --noprofile --norc -c '
    source "$1" || exit 1
    declare -p sha256sums_x86_64 >/dev/null 2>&1 && { echo "orphan sha256sums_x86_64 survived"; exit 1; }
    printf "%s %s\n" "${source_aarch64[*]}" "${sha256sums_aarch64[*]}"
' bash "$PKGBUILD") || fail "braced srcdir PKGBUILD: ${braced_sourced}"
[[ "$braced_sourced" == "arm.patch armsum" ]] || fail "real aarch64 source and checksum pair was lost: ${braced_sourced}"
# Without these texts, the phases and the helper enter the clone, and nothing else of them changes.
sed -i '/^    cat > notes/,/^EOF$/d; /^    msg=/,/^cd /d' "$PKGBUILD0"
sed -E '/^_demo/,$s/\$\{?pkgname\}?-\$(_pkgver|\{pkgver[^}]*\})/upstream-demo/' "$PKGBUILD0" > "$tmp/want-phases"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on braced srcdir paths"
for fn in _demo-helper build check prepare package; do
    [[ $'\n'"$(fn_body "$fn")" == *$'\n'"$(fn_body "$fn" "$tmp/want-phases")" ]] || fail "$fn() does not enter the clone: $(fn_body "$fn")"
done

# Usage: write_phases <phase body> [top-level lines]; a hand-written template with that body in three phases.
write_phases() {
    local fn
    {
        cat <<'PKG'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc="The demo of $pkgname-$pkgver"
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")
b2sums=('SKIP')
_dir="$pkgname-$pkgver"
_ver=${pkgver//_/-}
PKG
        [[ -z "${2:-}" ]] || printf '%s\n' "$2"
        for fn in prepare build package; do
            printf '\n%s() {\n%s\n}\n' "$fn" "$1"
        done
    } >| "$PKGBUILD0"
}
# Where the functions only enter the release directory or name a path below $srcdir/$pkgname-$pkgver, they get the
# name of the clone, however the template spells and quotes it. Nothing else of them changes.
# Usage: check_plain <phase body> <expected body> [repository] [top-level lines]
check_plain() {
    local fn
    write_phases "$1" "${4:-}"
    REPO_NAME="${3:-upstream-demo}" run_git || fail "mode_git failed on: $1"
    for fn in prepare build package; do
        [[ $'\n'"$(fn_body "$fn")" == *$'\n'"$2" ]] || fail "$fn(): expected '$2', got '$(fn_body "$fn")'"
    done
    ! grep -Fq _name_clone "$PKGBUILD" || fail "the recipe renames the clone for: $1"
}
check_plain '    # cp -r "$pkgname-$pkgver" _dir
    cd "$srcdir/$pkgname-$pkgver"
    cd -- "$srcdir/"$pkgname-$pkgver && make
    cd "${srcdir}"/"${pkgname}"-"${pkgver}"/ || return 1
    (cd ${srcdir:?}/demo-1.0.0; make)
    pushd "$srcdir/demo-$pkgver" >/dev/null
    cd "$srcdir/$_dir/src"; cd $srcdir/$pkgname-$_ver; cd "$srcdir/build"
    cd "$srcdir/${pkgname#$_ver}-$pkgver"; cd "$srcdir/${pkgname#${_ver}}-$pkgver"
    cmake -B build -S "$srcdir/$pkgname-$pkgver" -DVERSION=$pkgver && make -C "$srcdir/$pkgname-$pkgver" install
    git -C "$srcdir/$_dir" log; bsdtar -C "$srcdir/$_dir" -cf x .; ninja -C "$srcdir/$_dir"; samu -C "$srcdir/$_dir"
    meson compile -C "$srcdir/$_dir"; go -C "$srcdir/$_dir" build; env -C "$srcdir/$_dir" ls
    cd "$srcdir/$pkgname-"*; cd "$srcdir/$pkgname-"*/ || cd $srcdir/$pkgname-1.*/src; cat "$srcdir/$_dir"*/x
    cat "$srcdir/$pkgname-1."?.0/x "$srcdir/$pkgname-"*.0/x "$srcdir/$pkgname-1"[.]0.0/x "$srcdir/$pkgname-"[0-9]*/x "$srcdir/$pkgname-"[[:digit:]].*/x "$srcdir/$pkgname-"[!a-z]*/x "$srcdir/$pkgname-"[^a-z]*/x
    cat man/$pkgname-*.1 $pkgname-*.service "$srcdir/$pkgname-"*.jar "$srcdir/$pkgname-$pkgver"*.jar $pkgname-*[/x "$srcdir/$pkgname-"[0-9]/x "$srcdir/$pkgname-".*/x "$srcdir/$pkgname-"*.*.*.*/x "$srcdir/$pkgname-"[[:alpha:]]*/x "$srcdir/$pkgname-"[!0-9]*/x
    install -Dm644 "$srcdir/$pkgname-$pkgver/LICENSE" "$srcdir"/demo-1.0.0/doc/*.txt -t "$pkgdir/usr/share/doc/$pkgname-$pkgver"
    for f in "${srcdir}/${pkgname}-${pkgver}/"*.txt; do install "$f" "${pkgdir}/opt/$pkgname-$pkgver/${f##*/}"; done
    cp "$srcdir/stage-$pkgver/x" "$srcdir/$pkgname-docs-$pkgver/x" "$srcdir/$pkgname/x" "$srcdir/demo-1.0" .
    bash -c "cd $srcdir/$pkgname-$pkgver && make"; cd "$srcdir/"demo'\''-1.0.0/src'\' '    # cp -r "$pkgname-$pkgver" _dir
    cd "$srcdir/upstream-demo"
    cd -- "$srcdir/"upstream-demo && make
    cd "${srcdir}"/"upstream-demo"/ || return 1
    (cd ${srcdir:?}/upstream-demo; make)
    pushd "$srcdir/upstream-demo" >/dev/null
    cd "$srcdir/upstream-demo/src"; cd $srcdir/upstream-demo; cd "$srcdir/build"
    cd "$srcdir/upstream-demo"; cd "$srcdir/upstream-demo"
    cmake -B build -S "$srcdir/upstream-demo" -DVERSION=$pkgver && make -C "$srcdir/upstream-demo" install
    git -C "$srcdir/upstream-demo" log; bsdtar -C "$srcdir/upstream-demo" -cf x .; ninja -C "$srcdir/upstream-demo"; samu -C "$srcdir/upstream-demo"
    meson compile -C "$srcdir/upstream-demo"; go -C "$srcdir/upstream-demo" build; env -C "$srcdir/upstream-demo" ls
    cd "$srcdir/upstream-demo"; cd "$srcdir/upstream-demo"/ || cd $srcdir/upstream-demo/src; cat "$srcdir/upstream-demo"/x
    cat "$srcdir/upstream-demo"/x "$srcdir/upstream-demo"/x "$srcdir/upstream-demo"/x "$srcdir/upstream-demo"/x "$srcdir/upstream-demo"/x "$srcdir/upstream-demo"/x "$srcdir/upstream-demo"/x
    cat man/$pkgname-*.1 $pkgname-*.service "$srcdir/$pkgname-"*.jar "$srcdir/$pkgname-$pkgver"*.jar $pkgname-*[/x "$srcdir/$pkgname-"[0-9]/x "$srcdir/$pkgname-".*/x "$srcdir/$pkgname-"*.*.*.*/x "$srcdir/$pkgname-"[[:alpha:]]*/x "$srcdir/$pkgname-"[!0-9]*/x
    install -Dm644 "$srcdir/upstream-demo/LICENSE" "$srcdir"/upstream-demo/doc/*.txt -t "$pkgdir/usr/share/doc/$pkgname-$pkgver"
    for f in "${srcdir}/upstream-demo/"*.txt; do install "$f" "${pkgdir}/opt/$pkgname-$pkgver/${f##*/}"; done
    cp "$srcdir/stage-$pkgver/x" "$srcdir/$pkgname-docs-$pkgver/x" "$srcdir/$pkgname/x" "$srcdir/demo-1.0" .
    bash -c "cd $srcdir/upstream-demo && make"; cd "$srcdir/"upstream-demo'\''/src'\'
# The first command of a phase runs in $srcdir, so it can name the directory without it.
check_plain $'    \n    # The first command follows.\n    cd "$pkgname-$pkgver"\n    make' $'    \n    # The first command follows.\n    cd "upstream-demo"\n    make'
check_plain '    cd "$pkgname"-"$pkgver"/src || return 1' '    cd "upstream-demo"/src || return 1'
check_plain '    cd $_dir' '    cd upstream-demo'
check_plain '    cmake -B build -S "$pkgname-$pkgver" \
        -DCMAKE_BUILD_TYPE=None' '    cmake -B build -S "upstream-demo" \
        -DCMAKE_BUILD_TYPE=None'
check_plain '    arch-meson "$pkgname-$pkgver" build' '    arch-meson "upstream-demo" build'
check_plain '    cd "demo-$pkgver"' '    cd "demo@c++"' demo@c++
# These name no directory of the source, so the clone keeps its name.
text='    local d=x v=1; cd "$srcdir/$d"; cd "$pkgdir"; cd "$OLDPWD"; cd "$startdir"; echo "$d.$v" "$PWD" --x=$pkgver "x-$d" "$srcdir"'
check_plain "$text" "$text"
# With any other use each function stays as it is, and the clone gets the name of the release directory when a
# phase begins. The rows differ in what gives the name away.
# Usage: check_verbatim <phase body> [top-level lines] [expected body]
check_verbatim() {
    local fn want="${3:-$1}"
    write_phases "$1" "${2:-}"
    REPO_NAME=upstream-demo run_git || fail "mode_git failed on: $1"
    for fn in prepare build package; do
        [[ "$(fn_body "$fn")" == *"$base_line"$'\n    _name_clone\n'"$want" ]] || fail "$fn() does not name the clone and then go on with '$want': $(fn_body "$fn")"
    done
}
for text in 'cp -r "$pkgname-$pkgver" x' 'cp -r "$srcdir/$pkgname-$pkgver" x' 'cp -r "$srcdir/$pkgname-$pkgver/" x' 'cp -r "$srcdir/$pkgname-$pkgver"/ x' \
    'cd "$srcdir/$pkgname-$pkgver"; cd "$srcdir/$pkgname-$pkgver-qt"' 'local f=x; echo "${f#$pkgname-$pkgver/}"' 'make; cd "$pkgname-$pkgver"' 'true
    cd "$pkgname-$pkgver"' '(cd "$pkgname-$pkgver")' 'true; cd "src/$pkgname-$pkgver"' 'cat "$pkgname-$pkgver/LICENSE"' 'cat <<END
cd "$srcdir/$pkgname-$pkgver"
END' 'bash -c '\''cd "$srcdir/$pkgname-$pkgver"'\' 'echo "cd \$srcdir/$pkgname-$pkgver"' 'echo "cd \${srcdir}/$pkgname-$pkgver/x"' \
    'local n=demo; cat "$srcdir/$n-$pkgver/x"' 'local n=demo; cat "$srcdir/${n}-$pkgver/x"' 'local n=demo; n+="-$pkgver"' 'cat "$srcdir/"*"-$pkgver/x"' \
    'ls "$srcdir/$pkgname-"*/' 'ls "$srcdir/$pkgname-"*' 'make all; rsync -a -C "$srcdir/$pkgname-$pkgver" x' 'rsync -a -S "$srcdir/$pkgname-$pkgver" x' 'cat "$srcdir/$pkgname-1"{.0.0,}/x' \
    'local v=0; cat "$srcdir/$pkgname-1.0.$v/x"' 'cat $srcdir/$pkgname-1\.0.0/x' 'cat $srcdir/$pkgname-1.`echo 0.0`/x' 'local n="$pkgname-"; n+=$pkgver' \
    'local n=demo v=1.0.0; cat "$n-$v/x"' 'local n=demo v=1.0.0; cat "${n}-${v}/x"' 'cat "$(printf %s-%s "$pkgname" "$pkgver")/x"' \
    'set -- x; cat "$srcdir/${pkgname#$1}-$pkgver/x"' 'local d=x; cd "$d"' 'local d=x; cd -- "$d"' 'local d=x; true && pushd ${d}/x' 'echo "$(basename "$PWD")"' 'echo "$(basename -- "$(pwd)")"' 'echo "${PWD##*/}"' 'echo "${OLDPWD##*/}"' \
    'local f=x; echo "${f#"$srcdir"/}"' 'local f=x; echo "${f%"$srcdir/x"}"' 'sed "s|$srcdir/||" x' 'grep "^${srcdir}/x" x' \
    'local _ver=2; echo "$_ver"'; do
    check_verbatim "    $text"
done
check_verbatim '    for d in "${_dirs[@]}"; do ls "$d"; done' '_dirs=(doc "$pkgname-$pkgver/src")'
check_verbatim '    for i in 0 1; do ls "${_dirs[i]}"; done' '_dirs=(doc "$pkgname-$pkgver/src")'
check_verbatim '    for d in "${_dirs[@]}"; do ls "$d"; done' '_dirs+=("$pkgname-$pkgver")'
check_verbatim '    cat $_files' '_files="$pkgname-$pkgver/a $pkgname-$pkgver/b"'
check_verbatim '    cd "$srcdir/$_sub"' '_sub=$pkgname-$pkgver/src'
check_verbatim '    cd "$srcdir$_sub"' '_sub=/$pkgname-$pkgver'
check_verbatim '    local _name=demo; cat "$srcdir/$_name-$pkgver/x"' '_name=demo'
check_verbatim '    local _prefix=; cat "$srcdir/${pkgname#$_prefix}-$pkgver/x"' '_prefix=x-'
# The archive of a tag that is not the version.
check_verbatim '    cd "$srcdir/$pkgname-$_tag"; local n=demo; cat "$srcdir/$n-$_tag/x"' $'_tag=1.0.0-rc1\nsource=("$url/archive/refs/tags/v$_tag.tar.gz")'
# A glob finds a link at the name of an earlier build as well, so there is none. A directory of a local archive can
# have such a name, too.
for text in '*' '[0-9]*' '?.*'; do
    check_verbatim '    for d in "$srcdir/$pkgname-"'"$text"'/; do ls "$d"; done'
    ! grep -Fq '"$old"$' <<<"$(sed '1,/^_name_clone()/d; s/$/$/' "$PKGBUILD")" || fail "a link for the glob $text: $(sed '1,/^_name_clone()/d' "$PKGBUILD")"
done
write_phases '    cat "$srcdir/$pkgname-"*/x "$srcdir/$pkgname-$pkgver"*/x'
sed -i 's/^pkgver=.*/pkgver=1.0+b1/' "$PKGBUILD0"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a version with a plus sign"
[[ "$(fn_body build)" == '    cat "$srcdir/upstream-demo"/x "$srcdir/upstream-demo"/x' ]] || fail "globs for a version with a plus sign: $(fn_body build)"
# A glob for other files does not find it.
check_verbatim '    cp -r "$pkgname-$pkgver" x; ls man/$pkgname-* man/$pkgname-*.1 $pkgname-*.service'
grep -Fq '"$old"$' <<<"$(sed '1,/^_name_clone()/d; s/$/$/' "$PKGBUILD")" || fail "no link at the name of an earlier build: $(sed '1,/^_name_clone()/d' "$PKGBUILD")"
check_beside() {
    # shellcheck disable=SC2034 # mode_git reads it
    local -a PKG_LOCAL_SOURCES=(demo.conf my-demo-l10n.zip)
    check_plain '    cat "$srcdir/$pkgname-"*/x' '    cat "$srcdir/upstream-demo"/x'
    PKG_LOCAL_SOURCES=("demo-it's.zip")
    check_verbatim '    cat "$srcdir/$pkgname-"*/x'
    PKG_LOCAL_SOURCES=(demo-l10n.zip)
    check_verbatim '    cat "$srcdir/$pkgname-"*/x'
    check_plain '    cat "$srcdir/$pkgname-1"*/x' '    cat "$srcdir/upstream-demo"/x'
    # Only the whole name is that of such a file. Below $pkgdir, $pkgname-$pkgver is what the package installs.
    PKG_LOCAL_SOURCES=(docs-1.0.0.zip demo-1.0.0.zip fix-1.0.0.patch)
    # demo-1.0.0 is the directory of an archive, so the release directory is the other one.
    write_phases '    cd "$srcdir/upstream-$pkgname-$pkgver"; patch -i "$srcdir/fix-$pkgver.patch"; patch -ifix-$pkgver.patch; cp "$srcdir/docs-$pkgver/a" "$pkgdir/usr/share/doc/$pkgname-docs-$pkgver/"
    cp -r "$srcdir/$pkgname-$pkgver/"* "$pkgdir/usr/src/$pkgname-$pkgver/"; ln -s fix-$pkgver.patch "$pkgdir/usr/share/docs-$pkgver/fix-$pkgver.patch"
    cp x "$pkgdir/usr/share/my-ifix-$pkgver.patch"; cat > series <<X
fix-$pkgver.patch
X'
    REPO_NAME=upstream-demo run_git || fail "mode_git failed on archives beside the source"
    [[ "$(fn_body build)" == *'    cd "$srcdir/upstream-demo"; patch -i "$srcdir/fix-1.0.0.patch"; patch -ifix-1.0.0.patch; cp "$srcdir/docs-1.0.0/a" "$pkgdir/usr/share/doc/$pkgname-docs-$pkgver/"
    cp -r "$srcdir/$pkgname-1.0.0/"* "$pkgdir/usr/src/$pkgname-$pkgver/"; ln -s fix-1.0.0.patch "$pkgdir/usr/share/docs-1.0.0/fix-1.0.0.patch"
    cp x "$pkgdir/usr/share/my-ifix-$pkgver.patch"; cat > series <<X
fix-1.0.0.patch
X' ]] || fail "the names of files beside the source: $(fn_body build)"
}
check_beside
# What a function sets is not known by its value.
check_verbatim '    _dir=x; cat "$srcdir/$_dir/x"'
check_plain '    sed "s/_dir/x/; _dir=1" _dir; make _dir=$_ver; cat "$srcdir/$_dir/x" # _dir=x' \
    '    sed "s/_dir/x/; _dir=1" _dir; make _dir=$_ver; cat "$srcdir/upstream-demo/x" # _dir=x'
# A function can set a variable in many ways (@), and in the words of another command its name is a text. The name of
# a file beside the source tells whether the value is known: then the version is written out.
# Usage: check_set <value of the version in the file name, @ when it is not known> <line of a function>...
check_set() {
    # shellcheck disable=SC2034 # mode_git reads it
    local -a PKG_LOCAL_SOURCES=(fix-1.0.0.patch)
    local n=0 way text="" top="" files="" want="" version="$1"
    for way in "${@:2}"; do
        n=$((n + 1))
        top+="_v${n}_=\$pkgver"$'\n'
        text+="    ${way//@/_v${n}_}"$'\n'
        files+=" fix-\${_v${n}_}.patch"
        want+=" fix-${version/@/\$\{_v${n}_\}}.patch"
    done
    write_phases "$text    cp$files x" "$top"
    REPO_NAME=upstream-demo run_git || fail "mode_git failed on the ways to set a variable"
    [[ "$(fn_body build)" == *$'\n'"    cp$want x" ]] || fail "what sets a variable: expected '$want', got '$(fn_body build)'"
}
check_set @ '@=x' 'make && @=x' 'make || @=x' 'make; @=x' '(@=x)' '{ @=x; }' '@+=x' '@[0]=x' 'n=1 @=x' ': ${n}; @=x' 'local n @' 'declare n @' \
    'typeset n @' 'export n @' 'readonly n @' 'unset n @' 'read -r n @ <x' 'if IFS=: read -r n @; then make; fi' 'mapfile -t @ <x' 'readarray -t @ <x' \
    'for @ in a b; do make; done' 'select @ in a b; do make; done' 'while getopts ab @; do make; done' 'printf -v @ x' '(( n = 1, @ = 1 ))' 'let n=1 @=1' \
    'eval n=1 @=1' 'case $n in a) @=x ;; esac' 'if @=x; then make; fi' 'if make; then @=x; fi' 'if make; then make; else @=x; fi' \
    'if make; then make; elif @=x; then make; fi' 'while @=x; do make; done' 'until @=x; do make; done' 'while make; do @=x; done' '! @=x' 'time @=x' \
    'command export n @' 'builtin read -r @ <x'
check_set 1.0.0 'make @=x' 'echo @' 'printf @=%s @' 'sed "s/@/x/; @=1" x' 'make # x; @=x' 'echo local @' 'cat <<END
@=x
END'
# The release directory is named after the package or after the repository: the name that is below $srcdir or behind cd
# counts first, then one at the start of a path.
check_plain '    cd "$srcdir/upstream-$pkgname-$pkgver" && ./configure --docdir=/usr/share/doc/$pkgname-$pkgver
    mkdir -p "$pkgdir/usr/src/$pkgname-$pkgver"; echo "$pkgname-$pkgver" > x' '    cd "$srcdir/upstream-demo" && ./configure --docdir=/usr/share/doc/$pkgname-$pkgver
    mkdir -p "$pkgdir/usr/src/$pkgname-$pkgver"; echo "$pkgname-$pkgver" > x'
check_plain '    cd "$srcdir/upstream-$pkgname-"*/ && ./configure --docdir=/usr/share/doc/$pkgname-$pkgver' \
    '    cd "$srcdir/upstream-demo"/ && ./configure --docdir=/usr/share/doc/$pkgname-$pkgver'
check_plain '    cd "$srcdir/upstream-$pkgname-$pkgver"; cp "$srcdir/$pkgname-$pkgver"*.jar "$srcdir/$pkgname-"*.txt x' \
    '    cd "$srcdir/upstream-demo"; cp "$srcdir/$pkgname-$pkgver"*.jar "$srcdir/$pkgname-"*.txt x'
for text in '*' '1.*' '[0-9]*' '[[:digit:]]*' '?.?.?'; do
    check_verbatim '    cat "upstream-$pkgname-"'"$text"'/x "$pkgname-"1.*.jar "$pkgname-$pkgver.txt"; echo "$pkgname-$pkgver"'
    grep -Fq '    new="upstream-demo-$pkgver" old=' "$PKGBUILD" || fail "the clone gets another name for the glob $text: $(grep new= "$PKGBUILD")"
done
for text in 'make; cd "upstream-$pkgname-$pkgver"; echo "$pkgname-$pkgver" > x' 'make; pushd -- ./upstream-$pkgname-$pkgver; echo "$pkgname-$pkgver" > x' 'cat ./upstream-$pkgname-$pkgver/x "/usr/share/doc/$pkgname-$pkgver"' \
    'cat "upstream-$pkgname-$pkgver/x" # "$srcdir/$pkgname-$pkgver/x"' 'ls "upstream-$pkgname-$pkgver/x"; make "$pkgname-$pkgver" /x' '[[ -d "$srcdir/upstream-$pkgname-$pkgver" ]] && ls "$pkgname-$pkgver/x"' \
    'ls upstream-$pkgname-$pkgver; cat "/usr/share/doc/$pkgname-$pkgver/x"' 'cp * x; ls upstream-$pkgname-$pkgver'; do
    check_verbatim "    $text"
    grep -Fq '    new="upstream-$pkgname-$pkgver" old=' "$PKGBUILD" || fail "the clone gets another name for '$text': $(grep new= "$PKGBUILD")"
done
for text in 'cat "$PWD/upstream-$pkgname-$pkgver/x"' 'make -C$srcdir/upstream-$pkgname-$pkgver' $'ls upstream-$pkgname-$pkgver\nmake'; do
    check_verbatim "    $text"
    grep -Eq '^    new="upstream-(demo|[$]pkgname)-[$]pkgver" old=' "$PKGBUILD" || fail "the clone gets another name for '$text': $(grep new= "$PKGBUILD")"
done
# So does the spelling of the version.
for text in '"$PWD/$pkgname-1.0.0/x"' '"$(pwd)/$pkgname-$_tag/x"' '"$PWD/$_tagged/x" "/usr/share/doc/$pkgname-$pkgver.txt"'; do
    check_verbatim "    cat $text" $'_tag=1.0.0\n_tagged=$pkgname-1.0.0'
    grep -Eq '^    new="([$]pkgname-(1.0.0|[$]_tag)|[$]_tagged)" old=' "$PKGBUILD" || fail "the clone gets another name for $text: $(grep new= "$PKGBUILD")"
done
# The source can have a name of its own, as a Python sdist or an npm package has. The surest use of a name in the functions
# tells it. Each row is followed by what is expected.
other_source=$'_commit=abc1234\nsource=("https://files.example.org/$pkgver.tar.gz")'
while IFS= read -r text && IFS= read -r want; do
    check_plain "    $text" "    $want" '' "$other_source"
done <<'ROWS'
cd "$srcdir/demo_x-$pkgver"; ls "/usr/share/doc/$pkgname-$pkgver"
cd "$srcdir/upstream-demo"; ls "/usr/share/doc/$pkgname-$pkgver"
cd "demo_x-$pkgver"
cd "upstream-demo"
cd "$srcdir/demo_x-"*
cd "$srcdir/upstream-demo"
cd "$srcdir/demo_x-"[[:digit:]]*-src
cd "$srcdir/upstream-demo"
echo "Building $pkgname-$pkgver"; cd "$srcdir/demo_x-$pkgver"
echo "Building $pkgname-$pkgver"; cd "$srcdir/upstream-demo"
echo $pkgname-$pkgver; ls "$srcdir/demo_x-$pkgver/x"
echo $pkgname-$pkgver; ls "$srcdir/upstream-demo/x"
cmake -B build -S "demo_x-$pkgver" -DP="/opt/$pkgname-$pkgver"
cmake -B build -S "upstream-demo" -DP="/opt/$pkgname-$pkgver"
patch -d "$srcdir/demo_x-$pkgver" -i x; cd "$srcdir/demo_x-$pkgver/src"
patch -d "$srcdir/upstream-demo" -i x; cd "$srcdir/upstream-demo/src"
cp "$srcdir/docs/a" x; cd "$srcdir/demo_x-$pkgver"
cp "$srcdir/docs/a" x; cd "$srcdir/upstream-demo"
cp "$srcdir/docs/a" "$srcdir/x.so.$pkgver" x; cd "$srcdir/package"
cp "$srcdir/docs/a" "$srcdir/x.so.$pkgver" x; cd "$srcdir/upstream-demo"
cd package; echo --with-foo-$pkgver
cd upstream-demo; echo --with-foo-$pkgver
true; cd "$srcdir/demo_x-$pkgver"; cat $pkgname-$pkgver/x
true; cd "$srcdir/upstream-demo"; cat $pkgname-$pkgver/x
make -C package; echo $pkgname-$pkgver
make -C upstream-demo; echo $pkgname-$pkgver
install -dm755 "$srcdir/x/y"; tar -C "$srcdir/x/y" -xf z; cd "$srcdir/package"
install -dm755 "$srcdir/x/y"; tar -C "$srcdir/x/y" -xf z; cd "$srcdir/upstream-demo"
mkdir x; ls "$srcdir/package/x"
mkdir x; ls "$srcdir/upstream-demo/x"
cd "$srcdir/demo_x-$pkgver"; cd "$srcdir/demo_y-$pkgver"
cd "$srcdir/upstream-demo"; cd "$srcdir/demo_y-$pkgver"
cp "$srcdir/x-$pkgver.jar" "$srcdir/x.so.$pkgver" y; ls "$srcdir/package/x"
cp "$srcdir/x-$pkgver.jar" "$srcdir/x.so.$pkgver" y; ls "$srcdir/upstream-demo/x"
cd "$srcdir/demo_x-$pkgver"; ls "$srcdir/$pkgname-$pkgver/x"
cd "$srcdir/demo_x-$pkgver"; ls "$srcdir/upstream-demo/x"
cd "$srcdir/vendor"; cd "$srcdir/demo_x-$pkgver"
cd "$srcdir/vendor"; cd "$srcdir/upstream-demo"
cat $pkgname-$pkgver/x; cd "$srcdir/$pkgname-$_commit"
cat $pkgname-$pkgver/x; cd "$srcdir/upstream-demo"
cd "$srcdir/demo_x-"*; cd "$srcdir/demo_x-${pkgver//./_}"
cd "$srcdir/demo_x-"*; cd "$srcdir/upstream-demo"
ls "$srcdir/vendor/x"; cd "$srcdir/$pkgname-qt"
ls "$srcdir/vendor/x"; cd "$srcdir/upstream-demo"
cp foo-$pkgver x; ls "$srcdir/vendor/x"
cp foo-$pkgver x; ls "$srcdir/upstream-demo/x"
cd "$srcdir/demo_x-1."*/; ls "$srcdir/demo_x-$pkgver/x"
cd "$srcdir/upstream-demo"/; ls "$srcdir/upstream-demo/x"
ls "$srcdir/package/x"; echo --with-foo-$pkgver
ls "$srcdir/upstream-demo/x"; echo --with-foo-$pkgver
ROWS
while IFS= read -r text && IFS= read -r want; do
    check_verbatim "    $text" "$other_source"
    grep -Fq "    new=\"$want\" old=" "$PKGBUILD" || fail "the name of the clone for '$text' is not $want: $(grep new= "$PKGBUILD")"
done <<'ROWS'
cat demo_x-$pkgver/x; echo --with-foo-$pkgver
demo_x-$pkgver
mkdir -p x; cd package
package
ls x/package; cd "$srcdir/package"
package
cd "../demo_x-$pkgver/src"
demo_x-$pkgver
cp -r demo_x-$pkgver build; cd "$srcdir/build"; rm x-$pkgver.log
demo_x-$pkgver
cp -r "$srcdir/demo_x-$pkgver" x; ls "$srcdir/vendor/x"
demo_x-$pkgver
echo --with-foo-$pkgver v$pkgver $pkgver-x x-$pkgver.tar foo-* /foo-$pkgver/x; cp -r demo_x-$pkgver x
demo_x-$pkgver
abcd vendor; cat demo_x-$pkgver/x
demo_x-$pkgver
local x="$srcdir/demo_x-$pkgver"; cat $pkgname-$pkgver/x; cd "$srcdir/demo_x-$pkgver"
demo_x-$pkgver
tar -c --exclude=package/x package; cd "$srcdir/package"
package
cp -r $pkgname-$pkgver x; find "$srcdir" -path "$srcdir/*/x"
$pkgname-$pkgver
cat demo_x-$pkgver/x; cd "$srcdir"/demo_x-*/; cd dist
demo_x-$pkgver
mkdir -p "$srcdir/build"; cd "$srcdir/build"; ls "../$pkgname-$pkgver"
$pkgname-$pkgver
cp -r $pkgname-$pkgver x; cp "$srcdir/data-1.0/x" x
$pkgname-$pkgver
cp -r $pkgname-$pkgver "$srcdir/x-$pkgver"; cd "$srcdir/x-$pkgver"
$pkgname-$pkgver
cp -r $pkgname-$pkgver py$n-$pkgname-$pkgver; cd "$srcdir/py3-$pkgname-$pkgver"
$pkgname-$pkgver
cp -r py-$pkgname-$pkgver x; ls "/usr/share/doc/$pkgname-$pkgver"
py-$pkgname-$pkgver
cp -r $pkgname-$pkgver $pkgname-py3; cd "$srcdir/$pkgname-py3"
$pkgname-$pkgver
cp -r $pkgname-$pkgver x; cat demo_x-$pkgver/x
$pkgname-$pkgver
cp -r demo_x-$pkgver x; ls "/usr/share/doc/$pkgname-$pkgver"
demo_x-$pkgver
cat demo_x-$pkgver/a; cp -r demo_x-$pkgver x; cat $pkgname-$pkgver/x; cd "$srcdir/demo_x-$pkgver"
demo_x-$pkgver
mkdir -p "$srcdir/build/x"; cd "$srcdir/build/x"; ls "../../$pkgname-$pkgver"
$pkgname-$pkgver
ROWS
check_verbatim '    cat demo_x-$pkgver/x' "$other_source"$'\n_in() {\n    cd vendor\n}'
grep -Fq '    new="demo_x-$pkgver" old=' "$PKGBUILD" || fail "a directory that a helper enters: $(grep new= "$PKGBUILD")"
# A phase runs in $srcdir up to its first cd.
check_verbatim $'    mkdir -p x\n    cd package' "$other_source"
grep -Fq '    new="package" old=' "$PKGBUILD" || fail "the first cd of a phase: $(grep new= "$PKGBUILD")"
check_verbatim $'    tar -xf x -C "$pkgdir"\n    cd package' "$other_source"
grep -Fq '    new="package" old=' "$PKGBUILD" || fail "the first cd behind another command: $(grep new= "$PKGBUILD")"
check_verbatim $'    mkdir -p x\n    cd x\n    cd package; ls "../../demo_x-$pkgver/x"' "$other_source"
grep -Fq '    new="demo_x-$pkgver" old=' "$PKGBUILD" || fail "the second cd of a phase: $(grep new= "$PKGBUILD")"
text=$'cd "$srcdir"/*/\n    cd dist'
check_plain "    $text" "    $text"
write_phases '    cd "$srcdir/package"' "$other_source"
sed -i '/^prepare()/,/^}/d; /^build()/,/^}/d; s/^package() {/package()\n{/' "$PKGBUILD0"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a directory that is named like the function"
grep -Fxq '    cd "$srcdir/upstream-demo"' "$PKGBUILD" || fail "a directory that is named like the function: $(cat "$PKGBUILD")"
sed -i '/^package()/,$d' "$PKGBUILD0"
echo 'package() { cd "$srcdir/package"; }' >> "$PKGBUILD0"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a phase on one line"
grep -Fxq 'package() { cd "$srcdir/upstream-demo"; }' "$PKGBUILD" || fail "a phase on one line: $(cat "$PKGBUILD")"
# Directories that the functions make or that are in the source, and those of the other sources, are something else.
for text in 'mkdir "$srcdir/build"; cd "$srcdir"/*/; cd "$srcdir/build"' 'cd "$srcdir"/*/; cmake -B build -S .; cd build' 'cd "$srcdir"/*/; make; cd dist'; do
    check_plain "    $text" "    $text"
done
check_other_sources() {
    local -a PKG_LOCAL_SOURCES=(docs-1.0.0.zip)
    check_plain '    cd "$srcdir/docs-$pkgver"; cd "$srcdir"/*/' '    cd "$srcdir/docs-1.0.0"; cd "$srcdir"/*/'
}
check_other_sources
# A glob that finds the clone under its own name would find a link beside it, too, so the clone keeps that name.
check_plain '    echo "Building $pkgname-$pkgver"; cd "$srcdir"/*/; cat "$srcdir/$pkgname-$pkgver/x" $pkgname-$pkgver/y /opt/$pkgname-$pkgver/z' \
    '    echo "Building $pkgname-$pkgver"; cd "$srcdir"/*/; cat "$srcdir/upstream-demo/x" upstream-demo/y /opt/$pkgname-$pkgver/z'
check_plain '    cp -r "$srcdir/$pkgname-$pkgver" x; ls "$srcdir/$pkgname"*/x' '    cp -r "$srcdir/demo" x; ls "$srcdir/$pkgname"*/x' demo
check_plain '    cd "$srcdir"/*/; ln -s $pkgname-$pkgver/x y; ln -s "$srcdir/$pkgname-$pkgver/x" y' '    cd "$srcdir"/*/; ln -s $pkgname-$pkgver/x y; ln -s "$srcdir/upstream-demo/x" y'
check_verbatim '    cp -r "$srcdir/$pkgname-$pkgver" x; cd "$srcdir/$pkgname-$pkgver"; cd */'
check_verbatim '    cp -r "$srcdir/$pkgname-$pkgver" x; ls "$srcdir/$pkgname"*/x'
! grep -q 'ln -sfnT "$new" "$old"$' "$PKGBUILD" || fail "a glob finds the link at the old name: $(sed '1,/^_name_clone()/d' "$PKGBUILD")"
check_verbatim '    cp -r $pkgname-$pkgver x; ls "$srcdir"/*'
check_verbatim '    cp -r "$srcdir/$pkgname-$pkgver" x; cd "$srcdir/vendor-"*/'
grep -q 'ln -sfnT "$new" "$old"$' "$PKGBUILD" || fail "a glob of something else: $(sed '1,/^_name_clone()/d' "$PKGBUILD")"
check_plain '    cd "$srcdir/vendor"' '    cd "$srcdir/vendor"' '' 'source=("$pkgname::git+$url.git#tag=v$pkgver")'
# An archive from GitHub tells the name of its directory, so another directory of a like name does not count.
text='    cd "$srcdir/upstream-$pkgname-$_tag"; cp x "$srcdir/$pkgname-$pkgver/"'
for source_entry in '"demo.conf" "demo.patch" "https://github.com/example/upstream-demo/archive/v$_tag.tar.gz" "$pkgname-x::git+$url.git"' '"https://codeload.github.com/example/upstream-demo/tar.gz/v$_tag"'; do
    write_phases "$text" $'_tag=1.0.0-rc1\nsource=('"$source_entry)"
    REPO_NAME=upstream-demo run_git || fail "mode_git failed on the source $source_entry"
    [[ "$(fn_body build)" == *"${text/'$pkgname-$_tag'/demo}" ]] || fail "the directory of the source $source_entry: $(fn_body build)"
done
# aur mode puts the release tarball in the place of the archive, and its directory is named after the package.
write_phases '    cd "$srcdir/$pkgname-$pkgver"' 'source=("https://github.com/example/other/archive/v$pkgver.tar.gz")'
REPO_NAME=upstream-demo run_git || fail "mode_git failed on the archive of another repository"
[[ "$(fn_body build)" == '    cd "$srcdir/upstream-demo"' ]] || fail "the release directory of a template with an archive: $(fn_body build)"
check_verbatim '    ls "$pkgname-$pkgver"' 'source=("$pkgname-$pkgver.tar.gz")'
check_verbatim '    ls "upstream-$pkgname-$pkgver" "$pkgname-$pkgver"' 'source=("$url/archive/$pkgver.tar.gz")'
grep -Fq '    new="$pkgname-$pkgver" old=' "$PKGBUILD" || fail "the clone gets another name than the archive: $(grep new= "$PKGBUILD")"
# prepare() works with the version and the names that the later functions have.
version_lines='    # makepkg sets the new pkgver only after prepare().
    local pkgver; pkgver=$(pkgver)'
write_phases '    cp -r "$pkgname-$pkgver" x' 'url+="/$pkgver"
_plain=x'
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a copy of the source directory"
[[ "$(fn_body prepare)" == "$version_lines"$'\n'"$base_line"$'\n    _name_clone\n    cp -r "$pkgname-$pkgver" x' ]] || fail "prepare() of a verbatim recipe: $(fn_body prepare)"
[[ "$(fn_body build)" == "$base_line"$'\n    _name_clone\n    cp -r "$pkgname-$pkgver" x' ]] || fail "build() of a verbatim recipe: $(fn_body build)"
[[ "$(sed '1,/^# The functions above/d' "$PKGBUILD")" == '# The clone gets that name, and links stay in place of the old one for makepkg and pkgver().
_name_clone() (
    cd "$srcdir"
    new="$pkgname-$pkgver" old=$(readlink upstream-demo || echo upstream-demo)
    new=${new%%/*}
    if [[ "$old" != "$new" && -d "$old" ]]; then
        [[ ! -L "$new" ]] || rm "$new"
        mv -T "$old" "$new"
        ln -sfnT "$new" "$old"
        ln -sfnT "$new" upstream-demo
    fi
)' ]] || fail "the end of a verbatim recipe: $(sed '1,/^# The functions above/d' "$PKGBUILD")"
# Where it uses pkgrel or a variable that the top-level lines make from pkgver, in whatever way, it reads the recipe
# again, as makepkg does behind it.
reread_lines='    # makepkg sets the new pkgver, and reads this file again with it, only after prepare().
    local pkgver=$pkgver pkgrel=$pkgrel _new_pkgver; _new_pkgver=$(pkgver)
    if [[ "$_new_pkgver" != "$pkgver" ]]; then
        _read_again() { eval "$(sed "s/^pkgver=[^ ]*/pkgver=\$_new_pkgver/; s/^pkgrel=[^ ]*/pkgrel=1/" "${BASH_SOURCE[0]}")"; }
        cd "${BASH_SOURCE[0]%/*}"; shopt -u extglob; _read_again || :; shopt -s extglob; cd "$srcdir"
    fi'
# Usage: check_reread <top-level line> <command of the phases> [first lines of prepare()]
check_reread() {
    write_phases '    cd "$srcdir/$pkgname-$pkgver"; '"$2" "$1"
    REPO_NAME=upstream-demo run_git || fail "mode_git failed on: $1"
    [[ "$(fn_body prepare)" == "${3-$reread_lines$'\n'}    cd \"\$srcdir/upstream-demo\"; $2" ]] || fail "prepare() with '$1' and '$2': $(fn_body prepare)"
}
for text in '_late=$pkgver' '_late=x$_ver' '_late+=$pkgver' $'_late=(a\n"$pkgver")' $'_late="a\n$pkgver"' 'x= _late=$pkgver' '_late=${pkgver%%.*}' 'if [[ -n "$_ver" ]]; then _late=$pkgver; fi' \
    $'for x in $pkgver; do\n_late=$x\ndone' '[[ -n "$x" ]] || _late=$pkgver' '(( ${pkgver%%.*} < 2 )) || _late=2' '(( ${pkgver%%.*} > 1 )) || _late=2' 'export _late=$pkgver' 'readonly _late=$pkgver' ': "${_late:=$pkgver}"' \
    'IFS=. read -r _late x <<< "$pkgver"' $'read -r -d "" _late <<X\nof $pkgver\nX' 'printf -v _late %s "$pkgver"' 'mapfile -t _late <<< "$pkgver"' 'declare -A _late=([x]=$pkgver)' '_late=$pkgrel' $'pkgrel=3\n(( pkgrel > 1 )) && _late=x' $'pkgrel=1.1\n[[ $pkgrel != *.* ]] || _late=x' '[[ ! -f "${BASH_SOURCE[0]%/*}/PKGBUILD.0" ]] || _late=$pkgver' \
    '[[ -n "$CARCH" && -f "$startdir/PKGBUILD.0" ]] || exit 1; _late=$pkgver'; do
    check_reread "$text" 'echo "${_late[@]}"'
done
for text in 'echo ${#_late}' '(( _late > 1 ))' 'echo "${_late[$x]}"' 'echo ${!_late@}' 'echo "$pkgver-$pkgrel"'; do
    check_reread '_late=$pkgver' "$text"
done
for text in '_late=x' '_late=$pkgname' '_late=$pkgver; _late=x' '_late_=$pkgver' $'pkgdesc="$pkgver\n_late=$pkgver"' 'sed "s/_late=$pkgver//" <<< x' 'echo "declare -- _late=$pkgver"' '_pkgver=1; _late=$_pkgver'; do
    check_reread "$text" 'echo "$_late" _ver_ x_ver' ''
done
check_reread ': "$pkgver"' 'read -r _ x < x; source x "$EUID"' ''
# A function from another file can use both, one of the template itself is read here.
printf '_configure() { echo "$pkgver"; }\n' > "${PKGBUILD0%/*}/common.sh"
own_name="$base_line"$' pkgbase="${pkgbase%-git}"\n'
check_reread '. "$startdir/common.sh"' _configure "$reread_lines"$'\n'"$own_name"
check_reread $'. "$startdir/common.sh"\n_own() {\n    :\n}' _own "$own_name"
rm "${PKGBUILD0%/*}/common.sh"
check_reread '' 'echo ${pkgver//_/-}' "$version_lines"$'\n'
check_reread '' $'echo "$_ver"\n    echo "$pkgver"'
# Any command can use an exported one. makepkg exports the flags only behind prepare().
for text in 'export _late=$pkgver' 'export pkgver' 'export CFLAGS+=" -DV=$pkgver"'; do
    check_reread "$text" ./configure
done
check_reread $'export _late=x\nCFLAGS+=" -DV=$pkgver"' ./configure ''
for text in $'echo "$_ver"\n    echo "$pkgver"|' './configure|export _late=$pkgver'; do
    write_phases '    cp -r "$pkgname-$pkgver" x; '"${text%|*}" "${text##*|}"
    REPO_NAME=upstream-demo run_git || fail "mode_git failed on: $text"
    [[ "$(fn_body prepare)" == "$reread_lines"$'\n'"$base_line"$'\n    _name_clone\n'* ]] || fail "prepare() of a verbatim recipe with '$text': $(fn_body prepare)"
done
# The clone can get its name from another function. What else that function uses does not matter.
for text in 'cp -r "$_dir" x' 'cp -r "$pkgname-$pkgver" x; echo "$_ver"'; do
    write_phases "    $text"
    sed -i '/^prepare()/,/^}/s/cp .*/make/' "$PKGBUILD0"
    REPO_NAME=upstream-demo run_git || fail "mode_git failed on: $text"
    want="$reread_lines"
    [[ "$text" == *_dir* ]] || want="$version_lines"
    [[ "$(fn_body prepare)" == "$want"$'\n'"$base_line"$'\n    _name_clone\n    make' ]] || fail "prepare() before '$text': $(fn_body prepare)"
    grep -Eq '^    new="([$]_dir|[$]pkgname-[$]pkgver)" old=' "$PKGBUILD" || fail "the clone gets another name before '$text': $(grep new= "$PKGBUILD")"
done
write_phases '    cd "$srcdir/$pkgname-$pkgver"'
sed -i '/^prepare()/,/^}/c\prepare() { cd "$srcdir/$pkgname-$pkgver"; echo "$pkgver" > x; }' "$PKGBUILD0"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a prepare() on one line"
[[ "$(sed -n '/^prepare()/,/}$/p' "$PKGBUILD")" == 'prepare() {'$'\n'"$version_lines"$'\n    cd "$srcdir/upstream-demo"; echo "$pkgver" > x; }' ]] || fail "prepare() on one line: $(sed -n '/^prepare()/,/}$/p' "$PKGBUILD")"
write_phases '    echo "${PWD##*/}"'
REPO_NAME=upstream-demo run_git || fail "mode_git failed on the name of the current directory"
[[ "$(fn_body prepare)" == "$version_lines"$'\n'"$base_line"$'\n    _name_clone\n    echo "${PWD##*/}"' ]] || fail "prepare() names the clone after the old version: $(fn_body prepare)"
write_phases '    cd "$srcdir/$pkgname-$pkgver"; echo "$_ver" > version'
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a use of the version"
[[ "$(fn_body prepare)" == "$reread_lines"$'\n    cd "$srcdir/upstream-demo"; echo "$_ver" > version' ]] || fail "prepare() does not get the new version: $(fn_body prepare)"
[[ "$(fn_body build)" == '    cd "$srcdir/upstream-demo"; echo "$_ver" > version' ]] || fail "build() has a needless line: $(fn_body build)"
# A helper can be one that prepare() calls. A line of a later function does not matter.
write_phases '    cd "$pkgname-$pkgver"'
printf '\n_helper() {\n    echo "$pkgver" "$pkgver_x"\n}\n' >> "$PKGBUILD0"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a helper"
[[ "$(fn_body prepare)" == "$version_lines"$'\n    cd "upstream-demo"' ]] || fail "prepare() does not get the new version for a helper: $(fn_body prepare)"
sed -i 's/^_helper()/check()/' "$PKGBUILD0"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a version in check()"
[[ "$(fn_body prepare)" == '    cd "upstream-demo"' ]] || fail "prepare() has a needless line: $(fn_body prepare)"
sed -i 's/^check()/_helper()/; s/"$pkgver" "$pkgver_x"/"$pkgver_x"/' "$PKGBUILD0"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on another variable"
[[ "$(fn_body prepare)" == '    cd "upstream-demo"' ]] || fail "prepare() has a line for another variable: $(fn_body prepare)"
{ sed '/^prepare()/,$d' "$PKGBUILD0"; echo 'build() { cd "$pkgname-$pkgver"; make; }'; } > "$tmp/one-line"
cp "$tmp/one-line" "$PKGBUILD0"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a function on one line"
grep -Fqx 'build() { cd "upstream-demo"; make; }' "$PKGBUILD" || fail "a function on one line: $(grep '^build' "$PKGBUILD")"
{ sed '/^build()/,$d' "$tmp/one-line"; printf 'build()\n{\n    cd "$pkgname-$pkgver"\n}\n'; } > "$PKGBUILD0"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a brace on the next line"
grep -Fqx '    cd "upstream-demo"' "$PKGBUILD" || fail "the first command below a brace: $(sed -n '/^build/,$p' "$PKGBUILD")"
# makepkg gives a template with a pkgver() of its own the version that it prints, so prepare() keeps the written one.
write_phases '    cd "$srcdir/$pkgname-$pkgver"; echo "$_ver" > version'
printf '\npkgver() {\n    cd "$pkgname-$pkgver"\n    cat version\n}\n' >> "$PKGBUILD0"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a template with a pkgver()"
[[ "$(fn_body prepare)" == '    cd "$srcdir/upstream-demo"; echo "$_ver" > version' ]] || fail "prepare() before a pkgver() of the template: $(fn_body prepare)"
[[ "$(fn_body pkgver)" == $'    cd "upstream-demo"\n    cat version' ]] || fail "pkgver() of the template: $(fn_body pkgver)"
sed -i 's/^    cat version$/    cat "..\/$pkgname-$pkgver\/version"/; s/^pkgver()/pkgver ()/' "$PKGBUILD0"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a template with a verbatim pkgver()"
[[ "$(fn_body 'pkgver ')" == "$base_line"$'\n    _name_clone\n    cd "$pkgname-$pkgver"\n    cat "../$pkgname-$pkgver/version"' ]] || fail "a verbatim pkgver() of the template: $(fn_body 'pkgver ')"
[[ "$(grep -c '^pkgver *()' "$PKGBUILD")" == 1 ]] || fail "the recipe has a second pkgver()"
# The directory can have two spellings, one with $pkgver. The other one is a link, and a warning says so.
write_phases '    cat "$srcdir/$pkgname-$pkgver/a" demo-1.0.0/b; cp -r "$pkgname-$pkgver" x'
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a directory with two spellings"
grep -Fqx '    ln -sfnT "$new" "demo-1.0.0"' "$PKGBUILD" || fail "the other spelling is no link"
grep -Fq 'with and without $pkgver, as $pkgname-$pkgver and demo-1.0.0.' "$tmp/git.out" "$tmp/git.err" || fail "no warning about two spellings"
write_phases '    cd "$srcdir/demo-1.0.0"; cat "../$pkgname-$pkgver/a"; cp -r demo-1.0.0 x; echo "$pkgname-$pkgver" /opt/demo-1.0.0/x'
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a directory that is entered without \$pkgver"
grep -Fq '    new="demo-1.0.0" old=' "$PKGBUILD" || fail "the surest spelling does not name the clone"
grep -Fqx '    ln -sfnT "$new" "$pkgname-$pkgver"' "$PKGBUILD" || fail "the spelling with \$pkgver is no link"
write_phases '    cp -r "$srcdir/demo-1.0.0" x; echo "$pkgname-$pkgver/a"'
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a name below \$srcdir and a text with a slash"
grep -Fq '    new="demo-1.0.0" old=' "$PKGBUILD" || fail "a text with a slash names the clone"
write_phases '    cd "$srcdir/$pkgname-$pkgver"; cp -r "../$pkgname-$pkgver" x; echo demo-1.0.0 > /opt/demo-1.0.0/x'
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a text without \$pkgver"
! grep -Fq 'demo-1.0.0"' <<<"$(sed '1,/^_name_clone()/d' "$PKGBUILD")" || fail "a text counts as a spelling of the directory"
! grep -Fq 'with and without $pkgver' "$tmp/git.out" "$tmp/git.err" || fail "a warning about a text"
write_phases '    cp -r "$pkgname-$pkgver" x; echo demo-1.0.0'
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a bare name and a text"
grep -Fq '    new="$pkgname-$pkgver" old=' "$PKGBUILD" || fail "a text names the clone"
write_phases '    cp -r "$_only" x; ls "$pkgname-$pkgver.jar"' '_only=./demo-1.0.0'
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a directory without \$pkgver"
grep -Fq '    new="demo-1.0.0" old=' "$PKGBUILD" || fail "the clone does not get the name without \$pkgver"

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

# A template of every source kind enters the clone. The other lines stay as configured: $srcdir holds the
# local sources and the clone, and every value is quoted text. The source of a signed-tag template is a
# clone already, so it keeps the name it has there.
prepare_repo "$tmp/stamped-source" main origin
: > "$AUR_DIR/.PKGBUILD.0.stamp"
mkdir -p "$tmp"/stamped-src/{upstream-demo,demo,Tool}/src
touch "$tmp"/stamped-src/{{upstream-demo,demo,Tool}/src/Makefile,fix.patch}
stamped_lines='    test -f src/Makefile
    test -f "$srcdir/fix.patch"
    (cd "$srcdir" && test -f fix.patch)
    cd src
    test -f Makefile'
# The source entry of an archive or a signed tag can give the release directory another name.
for source_row in 'release|$pkgname-$pkgver|upstream-demo||x.tar.gz' 'archive|upstream-demo-$pkgver|upstream-demo||$url/archive/refs/tags/v$pkgver.tar.gz' \
    'signed-tag|$pkgname|demo|demo::|$pkgname::git+$url.git#tag=v$pkgver?signed' \
    'archive|TestPkg-$_tag|upstream-demo||https://github.com/example/TestPkg/archive/v$_tag/$pkgname-$_tag.tar.gz' \
    'archive|TestPkg-$_tag|upstream-demo||demo.conf" "https://github.com/example/TestPkg/archive/refs/tags/v$_tag.zip' \
    'archive|TestPkg-$_tag|upstream-demo||https://codeload.github.com/example/TestPkg/tar.gz/v$_tag' \
    'archive|demo-0a1b2c3|upstream-demo||$url/archive/0a1b2c3.tar.gz' \
    'signed-tag|Tool|Tool|Tool::|git+https://github.com/example/Tool.git#tag=v$pkgver" "git+https://github.com/example/sub.git' \
    'release|demo-$_tag|upstream-demo||$url/archive/refs/tags/v$_tag.tar.gz' \
    'signed-tag|Tool|Tool|Tool::|git+https://github.com/example/Tool.git#tag=v$pkgver'; do
    IFS='|' read -r source_kind source_dir clone_dir clone_name source_entry <<< "$source_row"
    write_pkgbuild0 "$PKGBUILD0"
    sed -i "s/^pkgdesc=.*/pkgdesc='Prints \$pkgname'\n_tag=1.0.0-rc1/; s|^  \"https:.*|  \"$source_entry\"|" "$PKGBUILD0"
    for fn in prepare build package; do
        printf '\n%s() {\n    cd "$srcdir/%s" || return 1\n%s\n}\n' "$fn" "$source_dir" "$stamped_lines" >> "$PKGBUILD0"
    done
    PKG_SOURCE="$source_kind" REPO_NAME=upstream-demo run_git || fail "mode_git failed on a stamped $source_kind template"
    grep -Fqx "pkgdesc='Prints \$pkgname'" "$PKGBUILD" || fail "the description of a stamped $source_kind template changed"
    grep -Fqx "source=(\"${clone_name}git+https://github.com/example/upstream-demo.git#branch=main\")" "$PKGBUILD" ||
        fail "the -git recipe of a stamped $source_kind template has another source"
    [[ "$(fn_body pkgver | head -n 1)" == "    cd \"\$srcdir/$clone_dir\"" ]] || fail "pkgver() of a stamped $source_kind template does not enter the clone"
    want="    cd \"\$srcdir/$clone_dir\" || return 1"$'\n'"$stamped_lines"
    for fn in prepare build package; do
        [[ "$(fn_body "$fn")" == "$want" ]] || fail "${fn}() of a stamped $source_kind template should only enter the clone, got '$(fn_body "$fn")'"
        # shellcheck disable=SC2016 # The child shell expands these.
        (cd "$tmp/stamped-src" && bash --noprofile --norc -c 'srcdir=$PWD; source "$1"; set -e; "$2"' bash "$PKGBUILD" "$fn") ||
            fail "${fn}() of a stamped $source_kind template failed in the checkout"
    done
done
# The recipe holds the name of the clone in double quotes, so one with an expansion is refused.
sed -i "s|^  \"git+|  '\$(id)::git+|; s|^\(  '.*\)\"$|\1'|" "$PKGBUILD0"
! PKG_SOURCE=signed-tag run_git || fail "mode_git took a clone name that holds an expansion"
grep -Fq "clone '\$(id)'" "$tmp/git.err" || fail "mode_git does not name the refused clone: $(cat "$tmp/git.err")"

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
# Usage: staged_paths <recipe> <srcdir>; runs the functions as makepkg does and lists the files package()
# installs. After prepare() the recipe gets the version that its pkgver() prints, which the list leaves out.
staged_paths() {
    rm -rf "$tmp/copy-pkg"
    mkdir -p "$tmp/copy-pkg"
    # shellcheck disable=SC2016 # The child shell expands these.
    (cd "$2" && bash --noprofile --norc -c '
        srcdir=$PWD pkgdir=$2 CARCH=x86_64
        cd "${1%/*}"
        source "$1"
        shopt -s extglob
        : "${pkgbase:=$pkgname}"
        set -e
        for fn in prepare pkgver build check package; do
            declare -F "$fn" >/dev/null || continue
            cd "$srcdir"
            if [[ "$fn" == pkgver ]]; then
                version=$(pkgver)
                shopt -u extglob
                source <(sed "s/^pkgver=.*/pkgver=$version/; s/^pkgrel=.*/pkgrel=1/" "$1") || :
                shopt -s extglob
            else
                "$fn"
            fi
        done' bash "$1" "$tmp/copy-pkg") >&2 || return 1
    (cd "$tmp/copy-pkg" && find . -name .git -prune -o -type f -print | sed 's/\.r[0-9]*\.g[0-9a-f]*//g' | LC_ALL=C sort)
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
# The release recipe has the tree in its versioned directory and the -git recipe has a clone, one commit later.
mkdir -p "$tmp/release-src/demo-1.0.0" "$tmp/git-src"
cp -R "$PROJECT_ROOT/lib" "$PROJECT_ROOT/bin" "$PROJECT_ROOT/notices" "$PROJECT_ROOT/LICENSE" "$tmp/release-src/demo-1.0.0/"
cp -R "$tmp/release-src/demo-1.0.0" "$tmp/git-src/demo"
clone_git() { git -C "$tmp/git-src/demo" -c user.name=t -c user.email=t@example.com "$@" || exit 1; }
clone_git init -q
clone_git add .
clone_git commit -q -m init
clone_git tag v1.0.0
clone_git commit -q --allow-empty -m next
release_paths="$(staged_paths "$PKGBUILD0" "$tmp/release-src")" || fail "package() of the release template failed"
git_paths="$(staged_paths "$PKGBUILD" "$tmp/git-src")" || fail "package() of the -git recipe failed"
grep -Fqx ./usr/lib/demo/common.sh <<<"$git_paths" || fail "the -git package does not install usr/lib/demo/common.sh: $git_paths"
grep -Fqx ./usr/share/licenses/demo-git/LICENSE <<<"$git_paths" || fail "the -git package lost its own license directory: $git_paths"
[[ "${git_paths//licenses\/demo-git\//licenses/demo/}" == "$release_paths" ]] ||
    fail "the -git package installs '$git_paths', the release package '$release_paths'"
touch "$tmp"/{release-src/demo-1.0.0,git-src/demo}/bin/{.gitkeep,README.md}
cp -R "$tmp/git-src/demo" "$tmp/fresh-clone"
[[ "$(staged_paths "$PKGBUILD0" "$tmp/release-src")" == "$release_paths" ]] || fail "the release package installs a placeholder or a page in usr/bin"
[[ "$(staged_paths "$PKGBUILD" "$tmp/git-src")" == "$git_paths" ]] || fail "the -git package installs a placeholder or a page in usr/bin"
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
    release="$(staged_paths "$PKGBUILD0" "$tmp/release-src")" || fail "package() of the release failed with the $1 line: $2"
    git_pkg="$(staged_paths "$PKGBUILD" "$tmp/git-src")" || fail "package() of the -git recipe failed with the $1 line: $2"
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
done
# Only the license and the source directory name the package: such a recipe needs no other name.
cat > "$AUR_DIR/aurgen.install.yaml" <<'YAML'
executables:
  source: bin
  destination: usr/bin
  permissions: executable
package:
  post_package:
    - install -Dm644 notices/NOTICE "$pkgdir/usr/share/licenses/$pkgname/EXTRA"
    - test "${pkgname%-git}" = demo
YAML
generate_copy_template demo
run_git || fail "mode_git failed on a template that names the package in the license directory only"
! grep -Eq 'local pkgname=|_release_name=' "$PKGBUILD" || fail "mode_git set the release name in a recipe that does not use it"
[[ "$(grep -F usr/share/licenses "$PKGBUILD")" == "$(grep -F usr/share/licenses "$PKGBUILD0")" ]] || fail "mode_git rewrote a license directory without need"
cp "$tmp/copy-rules.yaml" "$AUR_DIR/aurgen.install.yaml"
# A release package that is itself named demo-git has the same name, and so the same paths.
generate_copy_template demo-git
PKGNAME=demo-git REPO_NAME=demo run_git || fail "mode_git failed for a package named demo-git"
! grep -Fq 'local pkgname=' "$PKGBUILD" || fail "mode_git renamed a package named demo-git"
[[ "$(grep -F usr/share/licenses "$PKGBUILD")" == "$(grep -F usr/share/licenses "$PKGBUILD0")" ]] || fail "mode_git rewrote the license directory of a package named demo-git"
# The functions of a hand-written template see the release name too: backup= and package() name the
# same file, and a helper, a here-document and a quoted text need no rewrite.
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
got="$(staged_paths "$PKGBUILD" "$tmp/git-src")" || fail "package() of the hand-written -git recipe failed"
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
    got="$(staged_paths "$PKGBUILD" "$tmp/git-src")" || fail "the -git recipe failed for: $fn"
    [[ "$got" == $'./usr/bin/demo\n./usr/share/licenses/demo-git/LICENSE' ]] || fail "the -git recipe installs '$got' for: $fn"
done
# Every path below the release directory leads to the clone, wherever the function is. Files beside it
# and comments keep their names.
sed '/^_ldir=/,$d' "$tmp/one-line" > "$PKGBUILD0"
cat > "$tmp/paths" <<'PKG'
_doc() { install -Dm644 "$srcdir/$pkgname-$pkgver/notices/NOTICE" "$pkgdir/usr/share/doc/$pkgname/NOTICE"; }
package() {
    cd "$pkgdir"
    # from $srcdir/$pkgname-$pkgver/bin
    install -Dm755 $srcdir/$pkgname-$pkgver/bin/demo usr/bin/demo
    install -Dm644 "${srcdir}/${pkgname}-${pkgver//-/_}/LICENSE" "usr/share/licenses/$pkgname/LICENSE"
    : "$srcdir/$pkgname" "$srcdir/$pkgname-docs-$pkgver"
    _doc
    mkdir $pkgname && cd $pkgname && cd ../$pkgname && cd .. # stays
    cd $srcdir/$pkgname-$pkgver && install -Dm644 lib/common.sh "$pkgdir/usr/lib/$pkgname/common.sh"
}
PKG
cat "$tmp/paths" >> "$PKGBUILD0"
run_git || fail "mode_git failed on paths through the release directory"
got="$(staged_paths "$PKGBUILD" "$tmp/git-src")" || fail "the -git recipe does not find its files: $(sed -n '/^_doc()/,$p' "$PKGBUILD")"
[[ "$got" == $'./usr/bin/demo\n./usr/lib/demo/common.sh\n./usr/share/doc/demo/NOTICE\n./usr/share/licenses/demo-git/LICENSE' ]] || fail "the -git recipe installs: $got"
[[ "$(grep -c -Fx -f <(sed -n '/#/p; /: "/p' "$tmp/paths") "$PKGBUILD")" == 3 ]] || fail "mode_git rewrote a path that does not lead through the release directory"
! grep -Fq _name_clone "$PKGBUILD" || fail "the recipe renames the clone for paths below the release directory"
# A license directory with a written name, or named at the top level, is the one of the release package.
for text in '$_dest' 'usr/share/licenses/demo' 'usr/share/licenses/$_pkgname'; do
    sed '/^_ldir=/,$d' "$tmp/one-line" > "$PKGBUILD0"
    echo '_pkgname=demo' >> "$PKGBUILD0"
    [[ "$text" != '$_dest' ]] || echo '_dest="usr/share/licenses/$pkgname"' >> "$PKGBUILD0"
    printf 'package() {\n    install -Dm644 "$srcdir/$pkgname-$pkgver/LICENSE" "$pkgdir/%s/LICENSE"\n}\n' "$text" >> "$PKGBUILD0"
    run_git || fail "mode_git failed on a license directory named $text"
    got="$(staged_paths "$PKGBUILD" "$tmp/git-src")" || fail "the -git recipe failed for a license directory named $text"
    [[ "$got" == ./usr/share/licenses/demo-git/LICENSE ]] || fail "the -git recipe installs '$got' for a license directory named $text"
done
sed '/^_ldir=/,$d' "$tmp/one-line" > "$PKGBUILD0"
printf '_text="https://www.gnu.org/licenses/gpl-3.0.txt" # share/licenses\npackage() { # installs\n    : licenses/MIT.txt\n    install -Dm644 "$srcdir/$pkgname-$pkgver/LICENSE" "$pkgdir/usr/share/licenses/$pkgname/LICENSE"\n    install -Dm644 "$srcdir/$pkgname-$pkgver/notices/NOTICE" "$pkgdir/usr/share/licenses/$pkgbase/NOTICE"\n}\n' >> "$PKGBUILD0"
run_git || fail "mode_git failed on the usual license directory"
! grep -Eq 'local pkgname=|mv -T' "$PKGBUILD" || fail "mode_git renamed the usual license directory"
grep -Fqx 'package() { # installs' "$PKGBUILD" || fail "mode_git split a header with a comment"
# A local source named after the package keeps the release name.
touch "$tmp/git-src/demo.desktop"
sed -i '/^package()/a\    install -Dm644 "$srcdir/$pkgname.desktop" -t "$pkgdir/usr/share/applications"' "$PKGBUILD0"
run_git || fail "mode_git failed on a local source named after the package"
got="$(staged_paths "$PKGBUILD" "$tmp/git-src")" || fail "the -git recipe does not find a local source named after the package"
[[ "$got" == $'./usr/share/applications/demo.desktop\n./usr/share/licenses/demo-git/LICENSE\n./usr/share/licenses/demo-git/NOTICE' ]] || fail "the -git recipe installs '$got' with a local source"
# The version of the -git package changes after prepare(), so the recipe names a versioned file as it is written.
check_local_file() {
    # shellcheck disable=SC2034 # mode_git reads it
    local -a PKG_LOCAL_SOURCES=(demo demo.desktop "demo-$(uname -m).conf" demo-1.0.0-fix.patch fix-1.0.0.patch more-1.0.0-1.patch demo-1.0.0-l10n.tar.gz demo-1.0.0.zip po-1.0.0.txz db-1.0.0.tbz2 lib-1.0.0.tar one.conf two.conf)
    local text='    cp "$srcdir/$pkgname.desktop" "$srcdir/$pkgname-$CARCH.conf" "../${pkgname}-$pkgver-fix.patch" "$srcdir/"fix-$pkgver.patch "$pkgname-$pkgver-l10n/"*.po "$srcdir/po-$pkgver/x" "$srcdir/db-$pkgver/x" "$srcdir/lib-$pkgver/x" "$srcdir/more-$pkgver-$pkgrel.patch" .
    (cd "$srcdir"; patch -p1 -ifix-$pkgver.patch)
    for _f in one.conf two.conf; do install "$srcdir/$_f" x; done'
    local want='    cp "$srcdir/$pkgname.desktop" "$srcdir/$pkgname-$CARCH.conf" "../${pkgname}-1.0.0-fix.patch" "$srcdir/"fix-1.0.0.patch "$pkgname-1.0.0-l10n/"*.po "$srcdir/po-1.0.0/x" "$srcdir/db-1.0.0/x" "$srcdir/lib-1.0.0/x" "$srcdir/more-1.0.0-1.patch" .
    (cd "$srcdir"; patch -p1 -ifix-1.0.0.patch)
    for _f in one.conf two.conf; do install "$srcdir/$_f" x; done'
    check_plain '    cd "$pkgname-$pkgver"'$'\n'"$text" '    cd "upstream-demo"'$'\n'"$want"
    check_verbatim '    ls "$pkgname-$pkgver"'$'\n'"$text" "" '    ls "$pkgname-$pkgver"'$'\n'"$want"
}
check_local_file
# So is the version in the names of the files that a source_<arch> array takes, wherever they stand, and in
# the addresses, because a second build has the version of the first one.
write_phases '    cp "$srcdir/model-$pkgver.bin" "$srcdir/$pkgname-$_ver.dat" "$srcdir/$pkgname-$pkgver-data/x" "$srcdir/$pkgname-$pkgver/x-$pkgver" "$srcdir/more-$pkgver.bin" y-$pkgver "${_extra[@]}" .' 'export _ver
_extra=("model-$pkgver.bin" "x-$pkgver")
_model=model-$pkgver.bin
noextract=("$pkgname-$pkgver-data.zip")
source_x86_64=("model-$pkgver.bin::https://example.org/$_ver/latest" # not y-$pkgver
    "https://example.org/v$pkgver/$pkgname-$_ver.dat" $pkgname-"$pkgver"-data.zip)
_after=(y-$pkgver)
if true; then
    source_x86_64+=("more-$pkgver.bin::https://example.org/more")
fi'
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a source_x86_64 array"
want='_extra=("model-1.0.0.bin" "x-$pkgver")
_model=model-1.0.0.bin
noextract=("${pkgname%-git}-1.0.0-data.zip")
source_x86_64=("model-1.0.0.bin::https://example.org/1.0.0/latest" # not y-$pkgver
    "https://example.org/v1.0.0/${pkgname%-git}-1.0.0.dat" ${pkgname%-git}-"1.0.0"-data.zip)
_after=(y-$pkgver)
if true; then
    source_x86_64+=("more-1.0.0.bin::https://example.org/more")
fi'
[[ "$(sed -n '/^_extra=/,/^$/p' "$PKGBUILD")" == "$want" ]] || fail "the files of a source_x86_64 array: $(sed -n '/^_extra=/,/^$/p' "$PKGBUILD")"
want='    cp "$srcdir/model-1.0.0.bin" "$srcdir/$pkgname-1.0.0.dat" "$srcdir/$pkgname-1.0.0-data/x" "$srcdir/upstream-demo/x-$pkgver" "$srcdir/more-1.0.0.bin" y-$pkgver "${_extra[@]}" .'
[[ "$(fn_body prepare)" == "$reread_lines"$'\n'*"$want" ]] || fail "prepare() with a source_x86_64 array: $(fn_body prepare)"
[[ "$(fn_body build)" == *$'\n'"$want" ]] || fail "build() with a source_x86_64 array: $(fn_body build)"
# A template can have a clone as its source already, without package.source. The clone keeps its name, unless the version is in it.
for source_row in '$pkgname|$pkgname|demo|cd "$srcdir/$pkgname"|cd "$srcdir/demo"' '$pkgname|$pkgname-x|demo-x|cp -r $pkgname-x x' '$pkgname-git|$pkgname|demo-git|cp -r "$srcdir/$pkgname" x' '$pkgname|$pkgname-$pkgver||cp -r $pkgname-$pkgver x'; do
    IFS='|' read -r text source_dir clone_name got want <<< "$source_row"
    write_phases "    $got"
    sed -i "s|^pkgname=.*|pkgname=${text/'$pkgname'/demo}|; s|^source=.*|source=(\"$source_dir::git+\$url.git#tag=v\$pkgver?signed\")|" "$PKGBUILD0"
    for source_kind in '' signed-tag; do
        PKG_SOURCE="$source_kind" REPO_NAME=upstream-demo run_git || fail "mode_git failed on the source $source_dir::git+"
        grep -Fq "source=(\"${clone_name:+$clone_name::}git+https://github.com/example/upstream-demo.git#" "$PKGBUILD" || fail "the clone of $source_dir::git+ has another name: $(grep ^source= "$PKGBUILD")"
        [[ "$(fn_body build)" == *"    ${want:-$got}" && "$(grep -c '^_name_clone()' "$PKGBUILD")" == "$((${#clone_name} == 0))" ]] || fail "the functions of a template with the source $source_dir::git+: $(cat "$PKGBUILD")"
    done
done
write_phases '    cd "$srcdir/demo"' 'source=("git+$url.git#tag=v$pkgver")'
REPO_NAME=upstream-demo run_git || fail "mode_git failed on the source git+"
grep -Fq 'source=("demo::git+https://github.com/example/upstream-demo.git#' "$PKGBUILD" || fail "the clone of git+ has another name: $(grep ^source= "$PKGBUILD")"
# However a template usually names the release directory, its -git recipe installs what the release
# recipe does. The rows without $pkgver are of a signed tag, whose directory has no version.
license='install -Dm644 LICENSE "$pkgdir/usr/share/licenses/$pkgname/LICENSE"'
files='install -Dm755 bin/demo "$pkgdir/usr/bin/demo"; '"$license"
for text in '_archive="$pkgname-$pkgver" # the release directory
package() { cd "$_archive"; FILES; }' "_name='demo'"'
package() { cd "$_name-$pkgver"; FILES; }' '_name=${pkgname#x-}
_dir=${_name}-$pkgver/bin
package() { cd "$srcdir"; cd $_dir && test -f demo; cd ..; install -Dm755 "$srcdir/$_name-$pkgver/bin/demo" "$pkgdir/usr/bin/demo"; LICENSE_LINE; }' '_name=demo
_ver=${pkgver//_/-}
package() { test -f ./$_name-$_ver/LICENSE; cd "$srcdir/$_name-$_ver"; FILES; }' '_pkgver=1.0.0
package() { cd "$pkgname-$_pkgver"; FILES; }' '_prefix=x-
[[ -n "${CARCH-}" ]] || exit 1
package() { cd "${pkgname#$_prefix}-$pkgver"; test -d "$srcdir/${pkgname#${_prefix}}-$pkgver/bin"; FILES; }' '
package() { cd "$pkgbase-$pkgver"; install -Dm755 bin/demo "$pkgdir/usr/bin/$pkgbase"; LICENSE_LINE; }' '
package() { local dir="$pkgname-$pkgver" name='"'demo'"'; cd "$dir"; test -f LICENSE; cd "$srcdir/$name-$pkgver"; FILES; }' '
_jar() { cp "$pkgname-$pkgver/bin/demo" "$pkgname-$pkgver.jar"; }
build() { _jar; test -f "$pkgname-$pkgver-prepare.log"; }
package() { test -f "$pkgname-$pkgver"*.jar; install -Dm755 "$(cat <<<"$pkgname-$pkgver").jar" "$pkgdir/usr/bin/demo"; cd "$pkgname-$pkgver"; LICENSE_LINE; }
prepare() { rm -f "$pkgname-$pkgver"*.jar; echo x > "$pkgname-$pkgver-prepare.log"; test -f "$pkgname-$pkgver-prepare.log"; }' '
_copy() { cp -r "$pkgname-$pkgver" "$pkgname-$pkgver-$1"; }
_copies() { _copy qt; }
prepare() { _copies; mv "$pkgname-$pkgver-qt/bin/demo" x; }
package() { cd "$srcdir/$pkgname-$pkgver-qt"; install -Dm755 ../x "$pkgdir/usr/bin/demo"; LICENSE_LINE; }' '
prepare() { cp -r "$pkgname-$pkgver" "$pkgname-$pkgver-qt"; }
package() { for kind in qt; do cd "$srcdir/$pkgname-$pkgver-$kind"; done; FILES; }' '
build() { cp -r "$pkgname-$pkgver"{,-qt}; }
package() { cd "$srcdir/$pkgname-$pkgver-qt"; FILES; }' '
prepare() { echo demo-x > "$pkgname-$pkgver/name"; grep -rl demo-x --include=name "$pkgname-$pkgver" | xargs -r sed -i "s/-x//"; }
package() { cd "$pkgname-$pkgver"; install -Dm755 bin/demo "$pkgdir/usr/bin/$(<name)"; LICENSE_LINE; }' '
prepare() { cd "$pkgname-$pkgver"; echo "$pkgname-$pkgver" > name; sed -i "s/$pkgname-$pkgver/demo/" name; }
package() { cd "$pkgname-$pkgver"; install -Dm755 bin/demo "$pkgdir/usr/bin/$(<name)"; LICENSE_LINE; }' '
build() { cd "$pkgname-$pkgver"; mkdir "$PWD/$pkgname-$pkgver"; cp bin/demo "$PWD/$pkgname-$pkgver/$pkgname-$pkgver"; }
package() { cd "$pkgname-$pkgver"; for f in "$pkgname-$pkgver"/*; do f=${f##*/}; install -Dm755 bin/demo "$pkgdir/usr/bin/${f/$pkgname-$pkgver/$pkgname}"; done; LICENSE_LINE; }' '
package() { for f in `find "$pkgname-$pkgver/bin" -name demo`; do install -Dm755 "$f" -t "$pkgdir/usr/bin"; done; cd "$pkgname-$pkgver"; LICENSE_LINE; }' '
for _dir in x "$pkgname-$pkgver"; do :; done
_bin() { install -Dm755 "$_dir/demo" "$pkgdir/usr/bin/demo"; }
prepare() { mv "$pkgname-$pkgver/bin" .; }
package() { for _dir in bin; do _bin; done; cd "$pkgname-$pkgver"; LICENSE_LINE; }' '
prepare() { mkdir -p build/x; }
build() { cd build/x; cp ../../$pkgname-$pkgver/bin/demo ../out; }
package() { cd build; install -Dm755 out "$pkgdir/usr/bin/demo"; cd "../$pkgname-$pkgver"; LICENSE_LINE; }' '
build() { mkdir -p build && cd build; cp "$srcdir/$pkgname-$pkgver/bin/demo" out; }
package() { install -Dm755 build/out "$pkgdir/usr/bin/demo"; cd "$srcdir/$pkgname-$pkgver"; LICENSE_LINE; }' '
build() { cd "$srcdir/"$pkgname-$pkgver; test -f LICENSE; cd "${srcdir}"/"${pkgname}-${pkgver}"; test -f LICENSE; }
package() { cd "$srcdir"/$pkgname-$pkgver; FILES; test -f "$srcdir"/"$pkgname"-"$pkgver"/LICENSE; }' '
package() { test -f "$srcdir/${pkgname%-git}-$pkgver/LICENSE"; cd "${pkgname%-bin}-$pkgver"; FILES; }' '
check() {
    for dir in $(tr : " " <<<"$srcdir/$pkgname-$pkgver/bin:$srcdir/$pkgname-$pkgver:"); do test -d "$dir"; done
    test -d "$(sed "s#.*#$srcdir/$pkgname-$pkgver#" <<<x)"
    test -d "$(cut -d= -f2 <<<"map=$srcdir/$pkgname-$pkgver=/usr/src")"
}
package() { cd "$srcdir/$pkgname-$pkgver"; FILES; }' '
prepare() { cp -r "$pkgname-$pkgver"{,-qt}; mv "$pkgname-$pkgver-qt/bin/demo" "$srcdir/$pkgname-$pkgver-qt/bin/qt"; }
package() { cd "$srcdir/$pkgname-$pkgver-qt"; install -Dm755 bin/qt "$pkgdir/usr/bin/demo"; LICENSE_LINE; }' '
prepare() { mkdir "$pkgname-$pkgver/$pkgname"; mv "$pkgname-$pkgver/bin/demo" "$pkgname-$pkgver/$pkgname/x"; }
_bin() { cd "$pkgname"; install -Dm755 x "$pkgdir/usr/bin/demo"; }
package() { cd "$srcdir/$pkgname-$pkgver"; LICENSE_LINE; _bin; }' '
prepare() { pushd "$pkgname-$pkgver" >/dev/null; mv LICENSE COPYING; popd >/dev/null; mv "$pkgname-$pkgver/COPYING" x; }
build() { cd "$pkgname-$pkgver"; mv bin ..; cd ..; mv x "$pkgname-$pkgver/LICENSE"; cd "$pkgname-$pkgver"; cd - >/dev/null; mv bin "$pkgname-$pkgver"; }
package() { cd "$srcdir/$pkgname-$pkgver"; FILES; }' '
prepare() { echo x > "$pkgname-$pkgver/VERSION"; mkdir -p go/src; ln -rTsf "$pkgname-$pkgver" go/src/demo; }
package() { cd go/src/demo; test -f VERSION; FILES; }' 'srcname="$pkgname-$pkgver"
prepare() { test -d "$srcdir/$pkgname-$pkgver"; }
package() { cd "$srcdir/$srcname"; FILES; }' '
package() { cd "$srcdir/$pkgname-$pkgver"; FILES; cd "$pkgdir"; mkdir "$pkgname-$pkgver"; [[ "$(echo demo-1*)" == "demo-$pkgver" ]]; }' 'url="https://example.org/$pkgname"
_repo=$(basename "$url")
package() { cd "$_repo-$pkgver"; FILES; }' '_name=Demo
_tag=v$pkgver
package() { cd "$srcdir/${_name,,}-${_tag#v}"; FILES; }' '
package() { find "$pkgname-$pkgver/bin" -name demo | while read -r f; do install -Dm755 "$f" "$pkgdir/usr/${f#$pkgname-$pkgver/}"; done; cd "$pkgname-$pkgver"; LICENSE_LINE; }' '
prepare() { mv "$pkgname-$pkgver/bin" .; ln -s "$srcdir/bin" "$pkgname-$pkgver/bin"; }
package() { case "$pkgname" in x) cd "$pkgname-$pkgver/x" ;; *) cd "$pkgname-$pkgver" ;; esac; FILES; }' '
prepare() { for dir in a b; do mkdir $dir; cd $dir; touch x; cd ..; done; touch "$pkgname-$pkgver/LICENSE"; }
package() { cd "$pkgname-$pkgver"; FILES; }' '
_enter() { cd "$srcdir/$1"; }
package() { for dir in "$pkgname-$pkgver"; do _enter "$dir"; done; _enter "$pkgname-$pkgver"; FILES; }' '
_files() { cd "$pkgname-$pkgver"; FILES; }
package() { _files; }' '
package() { cd "$pkgname"; FILES; }' '
package() { local names=("$pkgname"); install -Dm755 "$pkgname/bin/$names" "$pkgdir/usr/bin/demo"; install -Dm644 "$srcdir/$pkgname/LICENSE" "$pkgdir/usr/share/licenses/$pkgname/LICENSE"; }' '
package() { find $pkgname -name demo -type f -exec install -Dm755 {} -t "$pkgdir/usr/bin" ";"; cp -a "$pkgname" build; cd build; LICENSE_LINE; }' '
package() { install -d "$pkgdir/usr/src"; cp -r "$pkgname-$pkgver" "$pkgdir/usr/src/"; cd "$pkgname-$pkgver"; FILES; }' '
package() { cd "$pkgname-$pkgver"; install -d "$pkgdir/usr/src/$pkgname-$pkgver"; cp -r . "$pkgdir/usr/src/$pkgname-$pkgver/"; FILES; }' '
build() { cd "$pkgname-$pkgver"; [[ "$(basename "$PWD")" == "$pkgname-$pkgver" && "${PWD##*/}" == "demo-$pkgver" ]]; }
package() { cd "$pkgname-$pkgver"; FILES; }' '_rc=
_ver=$pkgver
[[ -z "$_rc" ]] || _ver=$pkgver-$_rc
if !(( ${_ver%%.*} >= 2 )); then _low=$_ver; fi
IFS=. read -r _major _rest <<< "$_ver"
_opts=(--v=$_ver)
_opts+=(--b)
CFLAGS+=" -DV=$_rest"
_here=${BASH_SOURCE[0]%/*}
_beside=$(ls -d PKGBUILD.0 2>/dev/null)$PWD
_base=${pkgbase:-$pkgname}
prepare() { mkdir "stage-$_low"; echo "$pkgname $_major" "${_opts[@]}" > "stage-$_ver/x"; [[ "$CFLAGS" == *"$_rest" && x == @(x|y) && "$_beside" == "PKGBUILD.0$_here" && $_base == demo ]]; }
package() { [[ "$(cat "stage-$pkgver/x")" == "demo 1 --v=$pkgver --b" ]]; cd "$srcdir/$pkgname-$pkgver"; FILES; }
return 0' '_ver=${pkgver//_/-}
_stages=("stage-$_ver" "$pkgname-$pkgver-old")
prepare() { mkdir "${_stages[@]}"; echo "$_ver" > version; }
package() { cd "stage-$pkgver"; [[ -d "../$pkgname-$pkgver-old" && "$(<../version)" == "$pkgver" ]]; cd "$srcdir/$pkgname-$pkgver"; FILES; }' '
pkgver ()
{
    cd "$pkgname-$pkgver"
    test ! -d .git || git log -1 --format=1.0.0.r1.g%h
    test -d .git || echo 1.0.0
}
package() { cd "$pkgname-$pkgver"; FILES; }' '
package() { cd demo-*/; [[ "$PWD" == *"-$pkgver" ]]; FILES; }' '
_conf() { cd "$pkgname-$pkgver"; echo x > dkms.conf; }
package() { install -d "$pkgdir/usr/src/$pkgname-$pkgver"; cd "$pkgdir/usr/src"; _conf; cd "$srcdir/$pkgname-$pkgver"; FILES; }' '
prepare() { cd "$srcdir/$pkgname-$pkgver"; echo "$pkgver" > ../version; }
package() { [[ "$(<version)" == "$pkgver" ]]; cd "$srcdir/$pkgname-$pkgver"; FILES; }' '
pkgver() { [[ "$pkgname" == demo ]]; cd "$srcdir/$pkgname-$pkgver"; echo 1.0.0; }
package() { cd "$srcdir/$pkgname-$pkgver"; FILES; }' '
function pkgver { grep -q "" "$pkgname-$pkgver/LICENSE" && echo 1.0.0; }
package() { cd "$pkgname-$pkgver"; FILES; }'; do
    { sed '/^_ldir=/,$d' "$tmp/one-line"; printf '%s\n' "$text"; } > "$PKGBUILD0"
    sed -i "s|FILES|$files|; s|LICENSE_LINE|$license|" "$PKGBUILD0"
    row="$(mktemp -d "$tmp/row.XXXXXX")" || exit 1
    mkdir "$row/git" || exit 1
    cp -R "$tmp/release-src" "$row/release" || exit 1
    cp -R "$tmp/release-src/demo-1.0.0" "$row/release/demo" || exit 1
    kind=release clone_dir=upstream-demo
    [[ "$text" == *pkgver* ]] || kind=signed-tag clone_dir=demo
    cp -R "$tmp/fresh-clone" "$row/git/$clone_dir" || exit 1
    PKG_SOURCE="$kind" REPO_NAME=upstream-demo run_git || fail "mode_git failed on: $text"
    want="$(staged_paths "$PKGBUILD0" "$row/release")" || fail "the release recipe failed for: $text"
    [[ "$want" == *./usr/bin/demo$'\n'*./usr/share/licenses/demo/LICENSE* ]] || fail "the release recipe installs '$want' for: $text"
    got="$(staged_paths "$PKGBUILD" "$row/git")" || fail "the -git recipe failed for: $text"
    [[ "$got" == "${want/licenses\/demo/licenses\/demo-git}" ]] || fail "the -git recipe installs '$got' for: $text"
done
! grep -q '^pkgver()' "$PKGBUILD" || fail "the recipe has a second pkgver()"
# makepkg keeps $srcdir. A later build finds the clone under the name of the last version, and a path from then,
# as in the cache of CMake, still leads to it.
{
    sed '/^_ldir=/,$d' "$tmp/one-line"
    printf 'build() { cd "$pkgname-$pkgver"; [[ -f cache ]] || echo "$PWD" > cache; [[ "$(<cache)" -ef . ]]; cd ..; cp -r "$pkgname-$pkgver" "copy-$pkgver"; }\n'
    printf 'package() { cd "copy-$pkgver"; %s; }\n' "$files"
} > "$PKGBUILD0"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a copy of the source directory"
mkdir "$tmp/again"
cp -R "$tmp/fresh-clone" "$tmp/again/upstream-demo"
for run in first second third fourth; do
    got="$(staged_paths "$PKGBUILD" "$tmp/again")" || fail "the $run build failed"
    [[ "$got" == $'./usr/bin/demo\n./usr/share/licenses/demo-git/LICENSE' ]] || fail "the $run build installs: $got"
    [[ "$run" != second ]] || (cd "$tmp/again/upstream-demo" && git -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m later) || exit 1
done
for text in 'd demo-1.0.0.r2.g*' 'l demo-1.0.0.r1.g*' 'l upstream-demo'; do
    [[ -d "$(find "$tmp/again" -maxdepth 1 -type "${text%% *}" -name "${text#* }")" ]] || fail "the clone and its links have other names: $(ls -l "$tmp/again")"
done
# The version can be computed, and a template whose top-level lines fail is refused.
prepare_repo "$tmp/computed-version" main origin
sed -i 's|^pkgver=.*|_pkgver=1.0.0-1\npkgver=${_pkgver//-/_}|' "$PKGBUILD0"
printf '\nbuild() {\n    cd "$srcdir/$pkgname-$pkgver"\n}\n' >> "$PKGBUILD0"
REPO_NAME=upstream-demo run_git || fail "mode_git failed on a computed version"
[[ "$(fn_body build)" == '    cd "$srcdir/upstream-demo"' ]] || fail "build() does not enter the clone with a computed version: $(fn_body build)"
sed -i '1i exit 1' "$PKGBUILD0"
! run_git || fail "mode_git took a template whose top-level lines fail"
grep -Fq 'gives no pkgver' "$tmp/git.err" || fail "wrong refusal of a failing template: $(cat "$tmp/git.err")"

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

# Finding 8: bumping epoch at the same pkgver in git mode resets pkgrel to 1; same epoch keeps
# an unchanged recipe's pkgrel and bumps a changed one.
publish_clone 1.0.0 3
sed -i '/^pkgver=/i epoch=1' "$PKGBUILD0"
run_reconcile || fail "mode_git failed on epoch bump"
check_pkgrel 1 "epoch bump"
sed -i '/^pkgver=/i epoch=1' "$reconcile_clone/PKGBUILD"
printf 'pkgbase = demo-git\n\tpkgver = 1.0.0\n\tpkgrel = 3\n\tepoch = 1\n\npkgname = demo-git\n' >| "$reconcile_clone/.SRCINFO"
run_reconcile || fail "mode_git failed at same epoch with unchanged recipe"
check_pkgrel 3 "same epoch unchanged recipe"
sed -i "s/^pkgdesc=.*/pkgdesc='demo, epoch changed'/" "$PKGBUILD0"
run_reconcile || fail "mode_git failed at same epoch with changed recipe"
check_pkgrel 4 "same epoch changed recipe"
