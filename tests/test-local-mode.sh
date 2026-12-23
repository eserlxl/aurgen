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
tmp="$(mktemp -d)" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
unset RELEASE AURGEN_LIB_DIR AURGEN_CONFIG_FILE GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO

fail() {
    echo "$1"
    if [[ -f "$tmp/local.err" ]]; then
        echo "--- stderr ---"
        cat "$tmp/local.err"
    fi
    if [[ -f "$tmp/list" ]]; then
        echo "--- tar ---"
        cat "$tmp/list"
    fi
    if [[ -f "$tmp/verbose" ]]; then
        echo "--- tar -tv ---"
        cat "$tmp/verbose"
    fi
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub" "$HOME"
printf '#!/bin/bash\nexit 1\n' > "$stub/updpkgsums"
printf '#!/bin/bash\nexit 0\n' > "$stub/makepkg"
chmod +x "$stub/updpkgsums" "$stub/makepkg"

export PATH="$stub:$PATH"
export AURGEN_ERROR_LOG="$tmp/err.log"
export AURGEN_LOG="$tmp/out.log"
export color_enabled=0
export dry_run=1
export no_wait=1
export PKGNAME=demo
export DEBUG_LEVEL=0
: > "$AURGEN_ERROR_LOG"
: > "$AURGEN_LOG"

# shellcheck source=../lib/colors.sh
source "$ROOT/lib/colors.sh"
export color_enabled=0
init_colors
# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/modes/local.sh
source "$ROOT/lib/modes/local.sh"

# local.sh takes its archive helpers from the lib/aur-archive.sh leaf, never from the
# aur release mode, under every LIB_INSTALL_DIR state.
mkdir -p "$tmp/nolib"
for lib_state in current unset "$ROOT/lib" "$tmp/nolib"; do
    if [[ "$lib_state" != current ]]; then
        leaf_env=(env -u LIB_INSTALL_DIR)
        [[ "$lib_state" == unset ]] || leaf_env+=("LIB_INSTALL_DIR=$lib_state")
        if ! "${leaf_env[@]}" bash -c '
                source "$1/lib/colors.sh" && source "$1/lib/helpers.sh" && source "$1/lib/modes/local.sh" || exit 1
                declare -F aurgen_write_artifact aurgen_select_archive_files >/dev/null || exit 1
                ! declare -F mode_aur >/dev/null && ! declare -F _aur_make_check_dir >/dev/null
            ' _ "$ROOT" > "$tmp/leaf.err" 2>&1; then
            fail "sourcing local.sh alone with LIB_INSTALL_DIR=${lib_state} should load only the archive leaf: $(<"$tmp/leaf.err")"
        fi
    elif ! declare -F aurgen_write_artifact aurgen_select_archive_files >/dev/null ||
        declare -F mode_aur >/dev/null; then
        fail "sourcing local.sh should load the archive leaf without mode_aur"
    fi
done

# The archive leaf holds the only aur_integration.extra_files reader, so whichever modes are
# loaded, in any order and under every LIB_INSTALL_DIR state, a bad deploy-only value does not
# block it and a bad extra_files value does.
mkdir -p "$tmp/extra-good" "$tmp/extra-bad"
printf 'aur_integration:\n  auto_push: maybe\n  extra_files: [one.patch, two.txt]\n' > "$tmp/extra-good/aurgen.install.yaml"
printf 'aur_integration:\n  extra_files: [../escape.tar.gz]\n' > "$tmp/extra-bad/aurgen.install.yaml"
# Usage: read_extra_files <aur dir> <LIB_INSTALL_DIR or unset> <mode library...>
read_extra_files() {
    local aur_dir="$1" lib_state="$2"
    local -a reader_env=(env -u LIB_INSTALL_DIR "AUR_DIR=$aur_dir")
    shift 2
    [[ "$lib_state" == unset ]] || reader_env+=("LIB_INSTALL_DIR=$lib_state")
    "${reader_env[@]}" bash -c '
        root="$1"
        shift
        source "$root/lib/colors.sh" && source "$root/lib/helpers.sh" || exit 90
        for mode in "$@"; do
            source "$root/lib/modes/$mode.sh" || exit 90
        done
        _aurgen_configured_extra_files
    ' _ "$ROOT" "$@" 2> "$tmp/local.err"
}
for modes in local "aur clean" "clean aur"; do
    read -ra mode_libs <<< "$modes"
    for lib_state in unset "$ROOT/lib" "$tmp/nolib"; do
        listed=$(read_extra_files "$tmp/extra-good" "$lib_state" "${mode_libs[@]}") ||
            fail "sourcing $modes with LIB_INSTALL_DIR=$lib_state: a bad auto_push blocked the extra_files reader"
        [[ "$listed" == $'one.patch\ntwo.txt' ]] ||
            fail "sourcing $modes with LIB_INSTALL_DIR=$lib_state: extra_files reader printed [$listed]"
        if read_extra_files "$tmp/extra-bad" "$lib_state" "${mode_libs[@]}" > /dev/null; then
            fail "sourcing $modes with LIB_INSTALL_DIR=$lib_state: a bad extra_files value was accepted"
        fi
        grep -Fq 'Invalid configuration value for extra_files: ../escape.tar.gz' "$tmp/local.err" ||
            fail "sourcing $modes with LIB_INSTALL_DIR=$lib_state: the bad extra_files value was not named"
    done
done

filter_pkgbuild_sources() { cat; }

write_pkgbuild0() {
    local dest="$1"
    local body="$2"
    cat > "$dest" <<EOF
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
makedepends=('cmake')
source=(
  "https://example.com/demo-1.0.0.tar.gz"
)
b2sums=('SKIP')

build() {
${body}
}
EOF
}

prepare_repo() {
    local repo="$1"
    local body="$2"
    mkdir -p "$repo/aur"
    git -C "$repo" init -q -b main
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" config commit.gpgsign false
    printf 'x\n' > "$repo/payload.txt"
    printf 'cafe\n' > "$repo/café.txt"
    git -C "$repo" add payload.txt café.txt
    git -C "$repo" commit -q -m init
    write_pkgbuild0 "$repo/aur/PKGBUILD.0" "$body"
    export PROJECT_ROOT="$repo"
    export AUR_DIR="$repo/aur"
    export PKGBUILD0="$repo/aur/PKGBUILD.0"
    export PKGBUILD="$repo/aur/PKGBUILD"
    export SRCINFO="$repo/aur/.SRCINFO"
}

run_local() {
    (
        mode_local
    ) >"$tmp/local.out" 2>"$tmp/local.err"
}

list_tar() {
    local repo="$1"
    tar -tzf "$repo/aur/demo-1.0.0.tar.gz" > "$tmp/list"
}

prepare_repo "$tmp/archive" '    cd "$srcdir/demo-$pkgver"'
printf 'real\n' > "$tmp/archive/real.sh"
ln -s real.sh "$tmp/archive/link.sh"
git -C "$tmp/archive" add real.sh link.sh
git -C "$tmp/archive" commit -q -m link
run_local || fail "archive mode_local failed"
list_tar "$tmp/archive" || fail "archive tar -tzf failed"

# A tracked name with a newline is refused before any tarball is built.
prepare_repo "$tmp/newline" '    cd "$srcdir/demo-$pkgver"'
mkdir -p "$tmp/newline/tool"$'\n'".."
printf 'x\n' > "$tmp/newline/tool"$'\n'"../secret.sh"
git -C "$tmp/newline" add -A
git -C "$tmp/newline" commit -q -m newline
if run_local; then
    fail "mode_local built a tarball from a tree with a newline in a file name"
fi
grep -Fq 'contains a newline' "$tmp/local.err" || fail "missing newline refusal from mode_local" "$tmp/local.err"
[[ ! -e "$tmp/newline/aur/demo-1.0.0.tar.gz" ]] || fail "mode_local left a tarball after the newline refusal"
# Point the environment back at the archive repo for the checks below.
export PROJECT_ROOT="$tmp/archive" AUR_DIR="$tmp/archive/aur" PKGBUILD0="$tmp/archive/aur/PKGBUILD.0"
export PKGBUILD="$tmp/archive/aur/PKGBUILD" SRCINFO="$tmp/archive/aur/.SRCINFO"
# The new tarball is recorded so a failed run can remove it; an existing one is not.
recorded="$( (mode_local >/dev/null 2>&1; printf '%s\n' "${_AURGEN_RUN_ARTIFACTS[@]}") )"
[[ "$recorded" != *"demo-1.0.0.tar.gz"* ]] || fail "mode_local recorded a tarball that already existed: $recorded"
rm -f -- "$tmp/archive/aur/demo-1.0.0.tar.gz"
recorded="$( (mode_local >/dev/null 2>&1; printf '%s\n' "${_AURGEN_RUN_ARTIFACTS[@]}") )"
[[ "$recorded" == *"/aur/demo-1.0.0.tar.gz"* ]] || fail "mode_local did not record the tarball it created: [$recorded]"
grep -qx 'demo-1.0.0/payload.txt' "$tmp/list" || fail "archive tarball should extract into demo-1.0.0"
grep -qx 'demo-1.0.0/café.txt' "$tmp/list" || fail "archive tarball should include café.txt"
tar -tvzf "$tmp/archive/aur/demo-1.0.0.tar.gz" > "$tmp/verbose" || fail "archive tar -tvzf failed"
grep -q 'demo-1.0.0/link.sh -> real.sh' "$tmp/verbose" || fail "archive symlink should keep relative target real.sh"

prepare_repo "$tmp/signed" '    cd "$srcdir/$pkgname"'
run_local || fail "signed-tag mode_local failed"
list_tar "$tmp/signed" || fail "signed-tag tar -tzf failed"
grep -qx 'demo/payload.txt' "$tmp/list" || fail "signed-tag tarball should extract into demo"
grep -qx 'demo/café.txt' "$tmp/list" || fail "signed-tag tarball should include café.txt"

prepare_repo "$tmp/release" '    true'
printf "validpgpkeys=('0123456789ABCDEF0123456789ABCDEF01234567')\n" >> "$tmp/release/aur/PKGBUILD.0"
run_local || fail "release mode_local failed"
if grep -q '^validpgpkeys=' "$tmp/release/aur/PKGBUILD"; then
    fail "mode_local should strip validpgpkeys from unsigned local PKGBUILD"
fi
list_tar "$tmp/release" || fail "release tar -tzf failed"
grep -qx 'payload.txt' "$tmp/list" || fail "release tarball should list payload.txt"
grep -qx 'café.txt' "$tmp/list" || fail "release tarball should include café.txt"
if grep -q '/' "$tmp/list"; then
    fail "release tarball should stay flat"
fi

prepare_repo "$tmp/release-prepare-vendor" '    true'
cat >| "$tmp/release-prepare-vendor/aur/PKGBUILD.0" <<'EOF'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
makedepends=('cmake')
source=(
  "https://example.com/demo-1.0.0.tar.gz"
)
b2sums=('SKIP')

prepare() {
    cd "$srcdir/vendor"
    true
}

build() {
    true
}
EOF
run_local || fail "release with vendor cd in prepare() mode_local failed"
list_tar "$tmp/release-prepare-vendor" || fail "release with vendor cd in prepare() tar -tzf failed"
grep -qx 'payload.txt' "$tmp/list" || fail "release-prepare-vendor tarball should list payload.txt at root"
if grep -q '/' "$tmp/list"; then
    fail "release tarball with cd \"\$srcdir/vendor\" in prepare() should stay flat"
fi

# A hand-written template whose build() enters a literal directory keeps that prefix.
prepare_repo "$tmp/literal-dir" '    true'
cat >| "$tmp/literal-dir/aur/PKGBUILD.0" <<'EOF'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/example/demo'
license=('GPL-3.0-or-later')
depends=()
source=(
  "https://example.com/demo-1.0.0.tar.gz"
)
b2sums=('SKIP')

build() {
    # hand-written: the tarball unpacks into mytool/
    cd "$srcdir/mytool"
    true
}
EOF
run_local || fail "literal build() cd mode_local failed"
list_tar "$tmp/literal-dir" || fail "literal build() cd tar -tzf failed"
grep -qx 'mytool/payload.txt' "$tmp/list" || fail "a literal cd \"\$srcdir/mytool\" in build() should prefix the tarball with mytool/"

# In a generated (stamped) template the same line comes from package.build, so the tarball stays flat.
: > "$tmp/literal-dir/aur/.PKGBUILD.0.stamp"
run_local || fail "stamped literal build() cd mode_local failed"
list_tar "$tmp/literal-dir" || fail "stamped literal build() cd tar -tzf failed"
grep -qx 'payload.txt' "$tmp/list" || fail "a package.build cd \"\$srcdir/mytool\" should keep the generated tarball flat"

# A stamped release template stays flat even when a configured line of any function names the
# package or the version; a stamped archive or signed-tag template enters its source root.
# shellcheck disable=SC2016 # the cd lines hold makepkg variables
for source_row in 'release|$pkgname|' 'release|$pkgname-$pkgver|' 'archive|demo-$pkgver|demo-1.0.0/' 'signed-tag|$pkgname|demo/'; do
    IFS='|' read -r source_kind cd_dir prefix <<< "$source_row"
    for function_name in prepare build package; do
        row_name="stamped $source_kind template with cd \"\$srcdir/$cd_dir\" in $function_name()"
        stamped_repo="$tmp/stamped-$source_kind-$cd_dir-$function_name"
        body='    true'
        [[ "$function_name" != build ]] || body="    cd \"\$srcdir/$cd_dir\""
        prepare_repo "$stamped_repo" "$body"
        if [[ "$function_name" != build ]]; then
            printf '\n%s() {\n    cd "$srcdir/%s"\n}\n' "$function_name" "$cd_dir" >> "$PKGBUILD0"
        fi
        : > "$AUR_DIR/.PKGBUILD.0.stamp"
        PKG_SOURCE="$source_kind" run_local || fail "mode_local failed for a $row_name"
        list_tar "$stamped_repo" || fail "tar -tzf failed for a $row_name"
        grep -Fqx -- "${prefix}payload.txt" "$tmp/list" || fail "the tarball of a $row_name should have the prefix [$prefix]"
    done
done

# The first cd of a phase in a hand-written template may name the release directory relative to
# $srcdir, where makepkg starts each phase. Any other relative cd adds no prefix.
# Usage: check_relative_cd <function> <body> <prefix>
relative_count=0
check_relative_cd() {
    local row="hand-written $1() with [$2]" relative_repo
    relative_count=$((relative_count + 1))
    relative_repo="$tmp/relative-$relative_count"
    prepare_repo "$relative_repo" '    true'
    if [[ "$1" == build ]]; then
        write_pkgbuild0 "$PKGBUILD0" "$2"
    else
        printf '\n%s() {\n%s\n}\n' "$1" "$2" >> "$PKGBUILD0"
    fi
    run_local || fail "mode_local failed for a $row"
    list_tar "$relative_repo" || fail "tar -tzf failed for a $row"
    diff <(printf '%s\n' "$3café.txt" "$3payload.txt") <(LC_ALL=C sort "$tmp/list") > "$tmp/relative.diff" \
        || fail "the tarball of a $row should have the prefix [$3]"
}
for function_name in prepare build check package; do
    check_relative_cd "$function_name" '    cd "$pkgname-$pkgver"' demo-1.0.0/
done
for cd_dir in '"${pkgname}-${pkgver}"' '$pkgname-$pkgver' '"$pkgname"-"$pkgver"' '"demo-$pkgver"' 'demo-${pkgver}' \
    '"$pkgname-$pkgver/src"' '${pkgname}-${pkgver}/ || return 1' '"$pkgname-$pkgver" && true' '"$pkgname-$pkgver"; true'; do
    check_relative_cd build "    cd $cd_dir" demo-1.0.0/
done
check_relative_cd build '    cd "${pkgname}_v$pkgver"' demo_v1.0.0/
check_relative_cd build '    # cd elsewhere
    true
    cd "$srcdir"
    cd "$pkgname-$pkgver"' demo-1.0.0/
# The versioned directory of another phase wins over a leading cd "$srcdir/<dir>" in build().
check_relative_cd build '    cd "$srcdir/vendor"
}

package() {
    cd "$pkgname-$pkgver"' demo-1.0.0/
for cd_dir in src '"$srcdir"' .. '"stage-$pkgver"' '"$pkgname"' '"$pkgver"' '"$pkgname-$pkgver-extra"' '"$pkgname_$pkgver"' \
    '"$pkgdir/$pkgname-$pkgver"'; do
    check_relative_cd build "    cd $cd_dir" ""
done
check_relative_cd build '    cd vendor
    cd "$pkgname-$pkgver"' ""
check_relative_cd build '    # cd "$pkgname-$pkgver"
    echo cd "$pkgname-$pkgver"' ""
# A helper is no phase: it runs wherever its caller is.
check_relative_cd _helper '    cd "$pkgname-$pkgver"' ""

# Without such a cd, any other phase word that names the relative release directory gives the prefix
# too, as in the CMake and Meson forms of the Arch package guidelines.
for function_name in prepare build check package; do
    check_relative_cd "$function_name" '    cmake -B build -S "$pkgname-$pkgver" -DCMAKE_BUILD_TYPE=None' demo-1.0.0/
done
for body in '    arch-meson "$pkgname-$pkgver" build' '    CFLAGS=-O2 make -C ${pkgname}-${pkgver}/src' \
    '    install -Dm644 "${pkgname}-${pkgver}/LICENSE" "$pkgdir/usr/share/licenses/$pkgname/LICENSE"' \
    '    "demo-$pkgver/configure" --prefix=/usr' '    (cd "$pkgname-$pkgver" && make)' \
    '    [[ -d "$pkgname-$pkgver" ]] || return 1' '    version="$(cat "$pkgname-$pkgver/VERSION")"' \
    '    echo building; make -C "$pkgname-$pkgver"' \
    '    cmake -B build \
        -S "$pkgname-$pkgver" \
        -DCMAKE_BUILD_TYPE=None' \
    '    local options=(
        -B build
        -S "$pkgname-$pkgver"
    )
    cmake "${options[@]}"' \
    '    (cd vendor && make)
    make -C "$pkgname-$pkgver"' \
    '    cd build
    cd "$srcdir"
    make -C "$pkgname-$pkgver"'; do
    check_relative_cd build "$body" demo-1.0.0/
done
# Text, another name and a path below another directory name no source directory.
for body in '    install -d "$pkgdir/usr/share/doc/$pkgname-$pkgver"' '    install -d "$pkgdir"/opt/"$pkgname-$pkgver"' \
    '    make -C "$pkgname-$pkgver-extra"' '    make -C "$pkgname_$pkgver"' '    make -C "stage-$pkgver"' \
    '    bsdtar -xf "$pkgname-$pkgver.tar.gz"' '    # make -C "$pkgname-$pkgver"' '    make VERSION="$pkgname-$pkgver"' \
    '    printf "%s\n" "$pkgname-$pkgver"' '    [ "$name" = "$pkgname-$pkgver" ]' '    [[ -n "$pkgname-$pkgver" ]]' \
    '    case "$pkgname-$pkgver" in *) ;; esac' '    cat <<< "$pkgname-$pkgver"' \
    '    ln -s "$pkgname-$pkgver" "$pkgdir/opt/demo"' \
    '    echo building \
        "$pkgname-$pkgver"' \
    '    cat > notes <<NOTES
make -C "$pkgname-$pkgver"
NOTES' \
    '    cd vendor
    make -C "$pkgname-$pkgver"'; do
    check_relative_cd build "$body" ""
done
check_relative_cd _helper '    make -C "$pkgname-$pkgver"' ""

# The same holds for a header with a space before the parentheses and for a split package's phase.
for function_name in 'prepare ' 'build ' 'check ' 'package ' package_demo 'package_demo-doc '; do
    check_relative_cd "$function_name" '    cd "$pkgname-$pkgver"' demo-1.0.0/
    check_relative_cd "$function_name" '    cmake -B build -S "$pkgname-$pkgver"' demo-1.0.0/
done
check_relative_cd '_helper ' '    cd "$pkgname-$pkgver"' ""
spaced_repo="$tmp/spaced-literal-dir"
prepare_repo "$spaced_repo" '    cd "$srcdir/mytool"'
sed -i 's/^build() {$/build () {/' "$PKGBUILD0"
grep -Fqx 'build () {' "$PKGBUILD0" || fail "the spaced build () header was not written"
run_local || fail "mode_local failed for a build () header"
list_tar "$spaced_repo" || fail "tar -tzf failed for a build () header"
grep -qx 'mytool/payload.txt' "$tmp/list" || fail "a literal cd \"\$srcdir/mytool\" in build () should prefix the tarball with mytool/"

# The checksum rewrite skips the body of such a phase and finds the array after a one-line one.
(
    # shellcheck disable=SC2030,SC2031 # Scoped to this row
    export PKGBUILD="$tmp/spaced-sums" dry_run=1
    cat > "$PKGBUILD" <<'PKG'
source=("demo.tar.gz")
package () {
    cat <<NOTES
b2sums=('text')
NOTES
}
build () { :; }
b2sums=('old')
PKG
    update_checksums
) || fail "update_checksums failed for spaced headers"
[[ "$(grep '^b2sums=' "$tmp/spaced-sums")" == $'b2sums=(\'text\')\nb2sums=("SKIP")' ]] \
    || fail "update_checksums rewrote the wrong b2sums= line for spaced headers"

# The recipe really builds and installs from its own unpacked tarball.
check_relative_cd build '    cmake -B build -S "$pkgname-$pkgver"
}

package() {
    install -Dm644 "$pkgname-$pkgver/payload.txt" "$pkgdir/usr/share/doc/$pkgname-$pkgver/payload.txt"' demo-1.0.0/
mkdir -p "$tmp/relative-src"
tar -xzf "$AUR_DIR/demo-1.0.0.tar.gz" -C "$tmp/relative-src" || fail "unpacking the relative source tarball failed"
# shellcheck disable=SC2016 # The child shell expands these.
(cd "$tmp/relative-src" && bash --noprofile --norc -c '
    cmake() { [[ "$1 $2 $3" == "-B build -S" && -f "$4/payload.txt" ]] && mkdir "$2"; }
    srcdir=$PWD
    pkgdir=$2
    source "$1" && build && cd "$srcdir" && package
' bash "$PKGBUILD0" "$tmp/relative-pkg") || fail "build() and package() with a relative source directory failed in the unpacked tarball"
[[ -f "$tmp/relative-pkg/usr/share/doc/demo-1.0.0/payload.txt" ]] || fail "package() with a relative source directory installed nothing"

prepare_repo "$tmp/relative-one-line" '    true'
sed -i '/^build()/,$d' "$PKGBUILD0"
printf '%s\n' 'build() { cd "$pkgname-$pkgver"; make; }' >> "$PKGBUILD0"
run_local || fail "mode_local failed for a one-line build() with a relative cd"
list_tar "$tmp/relative-one-line" || fail "tar -tzf failed for a one-line build() with a relative cd"
grep -Fqx 'demo-1.0.0/payload.txt' "$tmp/list" || fail "a one-line build() with a relative cd got no prefix"

# In a generated template the same line is configured and enters a project subdirectory.
for body in '    cd "$pkgname-$pkgver"' '    make -C "$pkgname-$pkgver"'; do
    prepare_repo "$tmp/relative-stamped-${body:4:2}" "$body"
    : > "$AUR_DIR/.PKGBUILD.0.stamp"
    run_local || fail "mode_local failed for a stamped template with [$body]"
    list_tar "$tmp/relative-stamped-${body:4:2}" || fail "tar -tzf failed for a stamped template with [$body]"
    grep -Fqx 'payload.txt' "$tmp/list" || fail "a stamped template with [$body] should keep the tarball flat"
done

# $srcdir itself and its parent name no directory, so the tarball stays flat.
for dot_dir in . ..; do
    prepare_repo "$tmp/dot-dir$dot_dir" "    cd \"\$srcdir/$dot_dir\""
    run_local || fail "build() cd into \$srcdir/$dot_dir mode_local failed"
    list_tar "$tmp/dot-dir$dot_dir" || fail "build() cd into \$srcdir/$dot_dir tar -tzf failed"
    grep -qx 'payload.txt' "$tmp/list" || fail "a cd into \$srcdir/$dot_dir should keep the tarball flat"
done

prepare_repo "$tmp/leading-dash" '    true'
printf '#!/bin/bash\n' >| "$tmp/leading-dash/-n.sh"
git -C "$tmp/leading-dash" add -- -n.sh
run_local || fail "leading-dash mode_local failed"
tar tzf "$tmp/leading-dash/aur/demo-1.0.0.tar.gz" | grep -Fx -- '-n.sh' || fail "local tarball should include -n.sh"

prepare_repo "$tmp/deleted" '    true'
rm -f -- "$tmp/deleted/payload.txt"
printf 'working-tree edit\n' >| "$tmp/deleted/café.txt"
run_local || fail "unstaged deletion mode_local failed"
list_tar "$tmp/deleted" || fail "unstaged deletion tar -tzf failed"
if grep -qx 'payload.txt' "$tmp/list"; then
    fail "unstaged deletion payload.txt should not be in local tarball"
fi
grep -qx 'café.txt' "$tmp/list" || fail "unstaged deletion tarball should still include café.txt"
tar -xzOf "$tmp/deleted/aur/demo-1.0.0.tar.gz" café.txt >| "$tmp/extracted-cafe" || fail "failed to extract café.txt"
grep -qx 'working-tree edit' "$tmp/extracted-cafe" || fail "local tarball should include working-tree edits"

prepare_repo "$tmp/replaced" '    true'
rm -f -- "$tmp/replaced/payload.txt"
mkdir -p "$tmp/replaced/payload.txt"
printf 'secret\n' >| "$tmp/replaced/payload.txt/secret.txt"
run_local || fail "directory replacing tracked file mode_local failed"
list_tar "$tmp/replaced" || fail "directory replacing tracked file tar -tzf failed"
if grep -q 'payload.txt' "$tmp/list"; then
    fail "directory replacing tracked file should not be in local tarball"
fi
if grep -q 'secret.txt' "$tmp/list"; then
    fail "untracked file inside replaced directory should not be in local tarball"
fi
grep -qx 'café.txt' "$tmp/list" || fail "directory replacing tracked file tarball should still include café.txt"

# A symlinked parent directory is refused before replacing the tarball; tracked leaf symlinks stay links.
prepare_repo "$tmp/symlink-parent" '    cd "$srcdir/demo-$pkgver"'
mkdir -p "$tmp/symlink-parent/sub/deep" "$tmp/symlink-parent/links" "$tmp/outside/deep"
printf 'tracked\n' > "$tmp/symlink-parent/sub/secret.txt"
printf 'tracked-deep\n' > "$tmp/symlink-parent/sub/deep/leaf.txt"
ln -s ../payload.txt "$tmp/symlink-parent/links/rel.sh"
ln -s "$tmp/outside/external.txt" "$tmp/symlink-parent/links/ext.txt"
ln -s missing.sh "$tmp/symlink-parent/links/dangling.sh"
printf 'outside\n' > "$tmp/outside/secret.txt"
printf 'outside-deep\n' > "$tmp/outside/deep/leaf.txt"
printf 'outside-target\n' > "$tmp/outside/external.txt"
git -C "$tmp/symlink-parent" add sub/secret.txt sub/deep/leaf.txt links/rel.sh links/ext.txt links/dangling.sh
git -C "$tmp/symlink-parent" commit -q -m symlink-parent
TAR_OPTIONS=-h run_local || fail "symlink-parent baseline mode_local failed"
tar -tvzf "$AUR_DIR/demo-1.0.0.tar.gz" > "$tmp/verbose" || fail "symlink-parent baseline tar -tvzf failed"
grep -Eq '^l.* demo-1\.0\.0/links/rel\.sh -> \.\./payload\.txt$' "$tmp/verbose" ||
    fail "nested tracked leaf symlink should retain its original link text"
grep -Eq '^l.* demo-1\.0\.0/links/dangling\.sh -> missing\.sh$' "$tmp/verbose" ||
    fail "dangling tracked leaf symlink should retain its original link text"
grep -Fq -- "demo-1.0.0/links/ext.txt -> $tmp/outside/external.txt" "$tmp/verbose" ||
    fail "tracked leaf symlink to external target should keep its original link text"
grep -Eq '^l.* demo-1\.0\.0/links/ext\.txt -> ' "$tmp/verbose" ||
    fail "tracked leaf symlink should not be dereferenced"

good_parent_tarball="$tmp/symlink-parent-good.tar.gz"
cp -- "$AUR_DIR/demo-1.0.0.tar.gz" "$good_parent_tarball"
rm -f -- "$PKGBUILD" "$SRCINFO"
mkdir -p "$tmp/symlink-parent-tmp"

rm -rf -- "$tmp/symlink-parent/sub/deep"
ln -s "$tmp/outside/deep" "$tmp/symlink-parent/sub/deep"
if TMPDIR="$tmp/symlink-parent-tmp" run_local; then
    fail "mode_local archived files through a nested symlinked parent directory"
fi
grep -Fq -- 'sub/deep/leaf.txt' "$tmp/local.err" || fail "nested symlinked parent refusal should name the selected path"
grep -Fq -- '"sub/deep"' "$tmp/local.err" || fail "nested symlinked parent refusal should name the symlinked parent"
cmp -s "$good_parent_tarball" "$AUR_DIR/demo-1.0.0.tar.gz" || fail "nested symlinked parent refusal replaced the existing tarball"
[[ ! -e "$PKGBUILD" ]] || fail "nested symlinked parent refusal should not write PKGBUILD"
if compgen -G "$tmp/symlink-parent-tmp/*" > /dev/null; then
    fail "nested symlinked parent refusal should remove the temporary file list"
fi

rm -rf -- "$tmp/symlink-parent/sub"
ln -s "$tmp/outside" "$tmp/symlink-parent/sub"
if TMPDIR="$tmp/symlink-parent-tmp" run_local; then
    fail "mode_local archived files through a symlinked parent directory"
fi
grep -Fq -- 'sub/deep/leaf.txt' "$tmp/local.err" || fail "symlinked parent refusal should name the selected path"
grep -Fq -- '"sub"' "$tmp/local.err" || fail "symlinked parent refusal should name the symlinked parent"
cmp -s "$good_parent_tarball" "$AUR_DIR/demo-1.0.0.tar.gz" || fail "symlinked parent refusal replaced the existing tarball"
[[ -z "$(find "$AUR_DIR" -mindepth 1 ! -name PKGBUILD.0 ! -name .aurgen.lock ! -name demo-1.0.0.tar.gz -print -quit)" ]] ||
    fail "symlinked parent refusal left a temporary sibling"
[[ ! -e "$PKGBUILD" ]] || fail "symlinked parent refusal should not write PKGBUILD"
if compgen -G "$tmp/symlink-parent-tmp/*" > /dev/null; then
    fail "symlinked parent refusal should remove the temporary file list"
fi
(
    # shellcheck source=../lib/project-metadata.sh
    source "$ROOT/lib/project-metadata.sh"
    # shellcheck disable=SC2034 # The source filter reads PKG_EXCLUDE.
    PKG_EXCLUDE=("sub/")
    run_local || fail "an excluded symlinked parent directory blocked the local archive"
) || exit 1
list_tar "$tmp/symlink-parent" || fail "excluded symlinked parent tar -tzf failed"
if grep -q '^demo-1\.0\.0/sub/' "$tmp/list"; then
    fail "excluded symlinked parent directory should not appear in local tarball"
fi
tar -tvzf "$AUR_DIR/demo-1.0.0.tar.gz" > "$tmp/verbose" || fail "excluded symlinked parent tar -tvzf failed"
grep -Eq '^l.* demo-1\.0\.0/links/rel\.sh -> \.\./payload\.txt$' "$tmp/verbose" ||
    fail "tracked leaf symlink should stay a link after excluding symlinked sibling dir"

prepare_repo "$tmp/submodule" '    true'
submodule=$'vendor/embedded\tlibrary'
mkdir -p "$PROJECT_ROOT/$submodule"
git -C "$PROJECT_ROOT" update-index --add --cacheinfo "160000,$(git -C "$PROJECT_ROOT" rev-parse HEAD),$submodule"
# shellcheck disable=SC2034 # The source filter reads PKG_KEEP and PKG_EXCLUDE.
(
    # shellcheck source=../lib/project-metadata.sh
    source "$ROOT/lib/project-metadata.sh"
    assert_submodule_refused() {
        if run_local; then
            fail "mode_local archived a selected submodule staged only in the index"
        fi
        grep -Fxq -- "[local] Cannot archive selected submodule \"$submodule\"." "$tmp/local.err" || fail "submodule refusal should name the staged path"
        [[ ! -e "$AUR_DIR/demo-1.0.0.tar.gz" && ! -e "$PKGBUILD" ]] || fail "submodule refusal left local package artifacts"
    }
    assert_submodule_refused
    PKG_EXCLUDE=("$submodule/" payload.txt/)
    for keep in "$submodule" "$submodule/"; do
        PKG_KEEP=("$keep")
        assert_submodule_refused
    done
    PKG_KEEP=()
    run_local || fail "an excluded submodule blocked the local archive"
) || exit 1
list_tar "$PROJECT_ROOT" || fail "excluded submodule tar -tzf failed"
[[ "$(<"$tmp/list")" == $'café.txt\npayload.txt' ]] || fail "unexpected local archive contents after excluding the submodule"

prepare_repo "$tmp/tarfail" '    true'
mkdir -p "$tmp/tarfail-tmp"
cat >| "$stub/tar" <<'EOF'
#!/bin/bash
printf 'partial archive\n' >| "$2"
exit 1
EOF
chmod +x "$stub/tar"
hash -r
if TMPDIR="$tmp/tarfail-tmp" run_local; then
    fail "tar failure should stop mode_local"
fi
tarball="$AUR_DIR/demo-1.0.0.tar.gz"
[[ ! -e "$tarball" ]] || fail "tar failure left a partial local archive"
good_tarball="$tmp/archive/aur/demo-1.0.0.tar.gz"
cp -- "$good_tarball" "$tarball"
if TMPDIR="$tmp/tarfail-tmp" run_local; then
    fail "tar failure should stop mode_local when an archive already exists"
fi
cmp -s "$good_tarball" "$tarball" || fail "tar failure changed the previous local archive"
[[ -z "$(find "$AUR_DIR" -mindepth 1 ! -name PKGBUILD.0 ! -name .aurgen.lock ! -name "${tarball##*/}" -print -quit)" ]] ||
    fail "tar failure left a temporary sibling"
if compgen -G "$tmp/tarfail-tmp/*" > /dev/null; then
    fail "tar failure should remove the temporary file list"
fi
[[ ! -e "$PKGBUILD" ]] || fail "tar failure should not write PKGBUILD"
rm -f -- "$stub/tar"
hash -r

prepare_repo "$tmp/listfail" '    true'
real_git="$(command -v git)"
cat > "$stub/git" <<EOF
#!/bin/bash
for arg in "\$@"; do
    if [[ "\$arg" == "ls-files" ]]; then
        exit 1
    fi
done
exec ${real_git@Q} "\$@"
EOF
chmod +x "$stub/git"
hash -r
if run_local; then
    fail "ls-files failure should stop mode_local"
fi
if grep -q 'Created' "$tmp/local.out"; then
    fail "ls-files failure should not log Created"
fi
