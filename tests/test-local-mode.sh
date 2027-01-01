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

filter_shipped_sources() { cat; }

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
    ) >|"$tmp/local.out" 2>|"$tmp/local.err"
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
PKG_SOURCE=signed-tag run_local || fail "signed-tag mode_local failed"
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
[[ "$(LC_ALL=C sort "$tmp/list")" == $'demo-1.0.0/café.txt\ndemo-1.0.0/payload.txt' ]] ||
    fail "every member of the release tarball should be under demo-1.0.0/"

# The source kind alone names the directory, whatever the template enters and whether it is
# generated (stamped) or hand-written.
prepare_repo "$tmp/source-kinds" '    cd "$srcdir/$_vendor"'
for source_row in 'release|demo-1.0.0' 'archive|upstream-demo-1.0.0' 'signed-tag|demo'; do
    IFS='|' read -r source_kind source_dir <<< "$source_row"
    for stamp in "" stamped; do
        rm -f -- "$AUR_DIR/.PKGBUILD.0.stamp"
        [[ -z "$stamp" ]] || : > "$AUR_DIR/.PKGBUILD.0.stamp"
        # GH_REPO is the variable of the gh tool, in the form owner/repo; it names nothing here.
        PKG_SOURCE="$source_kind" REPO_NAME=upstream-demo GH_REPO=other/name run_local || fail "mode_local failed for a $stamp $source_kind template"
        list_tar "$PROJECT_ROOT" || fail "tar -tzf failed for a $stamp $source_kind template"
        [[ "$(LC_ALL=C sort "$tmp/list")" == "$source_dir/café.txt"$'\n'"$source_dir/payload.txt" ]] ||
            fail "the tarball of a $stamp $source_kind template should unpack into $source_dir"
        # Only a hand-written template can miss the directory.
        warned=0 expected=0
        ! grep -Fq "names $source_dir, the directory that holds the source" "$tmp/local.out" || warned=1
        [[ -n "$stamp" ]] || expected=1
        (( warned == expected )) || fail "a $stamp $source_kind template: source directory warning $warned, expected $expected"
    done
done

# The source entry of an archive or a signed tag, which the published recipe keeps, can name another directory.
for source_row in 'archive|demo-1.0.0|https://github.com/other/helper/archive/v$pkgver.tar.gz" "app.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz' \
    'archive|TestPkg-1.0.0-rc1|https://github.com/example/TestPkg/archive/refs/tags/v${pkgver}-rc1.tar.gz' \
    'archive|TestPkg-version-1.0.0|https://github.com/example/TestPkg/archive/version-$pkgver/$pkgname.tar.gz' \
    'archive|TestPkg-1.0.0-rc2|demo.conf" "https://github.com/example/TestPkg/archive/v$pkgver-rc2.zip' \
    'archive|TestPkg-1.0.0-rc3|https://codeload.github.com/example/TestPkg/tar.gz/refs/tags/v$pkgver-rc3' 'signed-tag|Tool|git+https://github.com/example/Tool.git#tag=v$pkgver' \
    'signed-tag|src|src::git+$url.git#tag=v$pkgver?signed'; do
    IFS='|' read -r source_kind source_dir entry <<< "$source_row"
    sed -i "s|^  \".*\"|  \"$entry\"|" "$PKGBUILD0"
    sed -i "s|^    cd .*|    cd \"\$srcdir/$source_dir\"|" "$PKGBUILD0"
    PKG_SOURCE="$source_kind" REPO_NAME=upstream-demo run_local || fail "mode_local failed for $entry"
    ! grep -F 'the directory that holds the source' "$tmp/local.out" || fail "mode_local does not know the directory of $entry"
    list_tar "$PROJECT_ROOT" || fail "tar -tzf failed for $entry"
    grep -Fxq "$source_dir/payload.txt" "$tmp/list" || fail "the tarball for $entry should unpack into $source_dir"
done

# A template that enters another directory is refused only when a function sets a variable that may
# name the right one, and quotes around parts of the name do not hide it.
# Usage: expect_source_check <ok|warn|refuse> <body of build()> [top-level lines]
expect_source_check() {
    local got=ok
    write_pkgbuild0 "$tmp/PKGBUILD.check" "$2"
    printf '%s\n' "${3-}" >> "$tmp/PKGBUILD.check"
    PKGVER=1.0.0 aurgen_check_source_dir local "$tmp/PKGBUILD.check" demo-1.0.0 >|"$tmp/check.out" 2>&1 || got=refuse
    [[ "$got" == refuse || ! -s "$tmp/check.out" ]] || got=warn
    [[ "$got" == "$1" ]] || fail "source directory check: $got, expected $1, for: $2" "$tmp/check.out"
}
expect_source_check ok $'    cd "$srcdir/build"\n    cmake "$srcdir"/"$pkgname"-"$pkgver"'
expect_source_check ok "    cd '../demo'-\${pkgver}"
expect_source_check warn $'    cd "$srcdir/build"\n    cmake "../$name-$pkgver"'
expect_source_check warn '    cd "$srcdir/$_name"'
expect_source_check refuse $'    cd "$srcdir/Demo-$pkgver"\n    make DESTDIR="$pkgdir" "$(nproc)" $1 install'
expect_source_check refuse '    cd ${srcdir}/build && make'
expect_source_check ok '    cd "$_archive"' $'_name=demo\n_archive="${_name}-$pkgver" # the release directory'
expect_source_check ok '    cd "$srcdir/$srcname"' 'srcname=$pkgname-$pkgver'
expect_source_check refuse '    cd "$srcdir/$_name-$pkgver"' '_name=tool'
expect_source_check ok '    cd "$srcdir/$_name-$pkgver"' '_name=$(basename /tmp/demo)'
expect_source_check ok '    cd "$srcdir/${_name,,}-${_tag#v}"' $'_name=Demo\n_tag=v$pkgver'
# The template is read in its own directory, as makepkg does.
printf 'demo-1.0.0\n' > "$tmp/dir.txt"
expect_source_check ok '    cd "$srcdir/$_dir"' '_dir=$(<dir.txt)'
expect_source_check ok '    cd "$srcdir/$_dir"' '_dir=$(<"$startdir/dir.txt")'

# The local tarball leaves out what git archive leaves out: export-ignore files and everything
# below an export-ignore directory. A signed-tag recipe checks out the whole tag.
prepare_repo "$tmp/export-ignore" '    cd "$srcdir/$pkgname-$pkgver"'
mkdir -p "$PROJECT_ROOT"/{tests/unit,.github/workflows,'a dir',src/tests}
touch "$PROJECT_ROOT"/{tests/run.sh,tests/unit/one.sh,.github/workflows/ci.yml,notes.txt,'a dir/café x.txt','a dir/keep.txt',src/tests/data,src/main.sh}
printf '%s\n' '/tests export-ignore' '/.github export-ignore' 'notes.txt export-ignore' '"a dir/*" export-ignore' \
    '"a dir/keep.txt" -export-ignore' 'src/ export-ignore=no' > "$PROJECT_ROOT/.gitattributes"
git -C "$PROJECT_ROOT" add -A -- . ':!aur'
git -C "$PROJECT_ROOT" commit -q -m attributes
( set -o noclobber; run_local ) || fail "mode_local failed with export-ignore attributes" "$tmp/local.err"
list_tar "$PROJECT_ROOT" || fail "tar -tzf failed with export-ignore attributes"
git -C "$PROJECT_ROOT" archive --prefix=demo-1.0.0/ HEAD | tar -t | LC_ALL=C sort | grep -v '/$' > "$tmp/published"
diff "$tmp/published" <(LC_ALL=C sort "$tmp/list") >&2 || fail "the local tarball differs from git archive"
grep -Fxq 'demo-1.0.0/src/tests/data' "$tmp/list" || fail "a root-anchored export-ignore dropped a directory of the same name"
grep -Fq 'Left out 5 tracked file(s) that .gitattributes marks export-ignore' "$tmp/local.out" || fail "no line about the files left out" "$tmp/local.out"
PKG_SOURCE=signed-tag run_local || fail "signed-tag mode_local failed with export-ignore attributes" "$tmp/local.err"
list_tar "$PROJECT_ROOT"
grep -Fxq 'demo/tests/unit/one.sh' "$tmp/list" || fail "the signed-tag tarball lacks a file of the tag"

# A project without a file to ship still unpacks into the directory its recipe enters.
prepare_repo "$tmp/empty" '    cd "$srcdir/$pkgname-$pkgver"'
(
    filter_shipped_sources() { cat > /dev/null; }
    set -o noclobber # as bin/aurgen does
    run_local
) || fail "mode_local failed without a file to ship"
mkdir "$tmp/empty-src"
tar -xzf "$tmp/empty/aur/demo-1.0.0.tar.gz" -C "$tmp/empty-src" || fail "the empty tarball does not unpack"
[[ "$(cd "$tmp/empty-src" && find . -mindepth 1)" == ./demo-1.0.0 ]] ||
    fail "a tarball without a file should hold only its directory"

# One warning names the directory when no phase of a hand-written template does, in any spelling.
# Usage: check_warning <count> <function> <body>
prepare_repo "$tmp/warning" '    true'
check_warning() {
    local count
    write_pkgbuild0 "$PKGBUILD0" '    true'
    printf '\n%s() {\n%s\n}\n' "$2" "$3" >> "$PKGBUILD0"
    run_local || fail "mode_local failed for a hand-written $2() with [$3]"
    count=$(grep -Fc 'Begin each function that uses the source with: cd "$srcdir/demo-$pkgver"' "$tmp/local.out" || true)
    [[ "$count" == "$1" ]] || fail "a hand-written $2() with [$3] got $count source directory warnings, expected $1"
}
for body in '    cd "$srcdir/$pkgname-$pkgver"' '    cd "${srcdir}/${pkgname}-${pkgver}/src"' '    cd "$pkgbase-$pkgver"' \
    '    cd ${pkgbase}-$pkgver' '    cd demo-1.0.0' '    cd "$srcdir/${pkgname%-git}-$pkgver"' '    cmake -B build -S "$pkgname-$pkgver"'; do
    check_warning 0 package "$body"
done
for function_name in prepare check 'package ' package_demo 'function package'; do
    check_warning 0 "$function_name" '    cd "$srcdir/$pkgname-$pkgver"'
done
for body in '    make install' '    # cd "$srcdir/$pkgname-$pkgver"' '    cd "$srcdir/$_name-$pkgver"' '    cd "$srcdir"' \
    '    cd "$srcdir/build"'$'\n''    cmake "../${_name}-$pkgver"' '    cd "$srcdir/data"'$'\n''    cd "$srcdir/${name}-$pkgver"'; do
    check_warning 1 package "$body"
done
check_warning 1 _helper '    cd "$srcdir/$pkgname-$pkgver"'
# A literal name of another directory cannot build, and no tarball is written for it.
for body in '    cd "$srcdir/$pkgname"' '    cd "${srcdir}/Demo-${pkgver}/src"' '    cd $srcdir/Demo-1.0.0; make'; do
    write_pkgbuild0 "$PKGBUILD0" '    true'
    printf '\npackage() {\n%s\n}\n' "$body" >> "$PKGBUILD0"
    rm -f -- "$AUR_DIR/demo-1.0.0.tar.gz"
    ! run_local || fail "mode_local accepted a template that enters another directory: $body"
    grep -Fq 'but the source unpacks into demo-1.0.0. Begin each function that uses the source with: cd "$srcdir/demo-$pkgver"' "$tmp/local.err" ||
        fail "no message for a template that enters another directory: $body" "$tmp/local.err"
    [[ ! -e "$AUR_DIR/demo-1.0.0.tar.gz" ]] || fail "a tarball was written for a refused template: $body"
done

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
check_warning 0 package '    install -Dm644 "$pkgname-$pkgver/payload.txt" "$pkgdir/usr/share/doc/$pkgname-$pkgver/payload.txt"'
mkdir -p "$tmp/relative-src"
tar -xzf "$AUR_DIR/demo-1.0.0.tar.gz" -C "$tmp/relative-src" || fail "unpacking the relative source tarball failed"
# shellcheck disable=SC2016 # The child shell expands these.
(cd "$tmp/relative-src" && srcdir=$PWD pkgdir="$tmp/relative-pkg" \
    bash --noprofile --norc -c 'source "$1" && package' bash "$PKGBUILD0") || fail "package() failed in the unpacked tarball"
[[ -f "$tmp/relative-pkg/usr/share/doc/demo-1.0.0/payload.txt" ]] || fail "package() installed nothing from the unpacked tarball"

prepare_repo "$tmp/leading-dash" '    true'
printf '#!/bin/bash\n' >| "$tmp/leading-dash/-n.sh"
git -C "$tmp/leading-dash" add -- -n.sh
run_local || fail "leading-dash mode_local failed"
tar tzf "$tmp/leading-dash/aur/demo-1.0.0.tar.gz" | grep -Fx -- 'demo-1.0.0/-n.sh' || fail "local tarball should include -n.sh"

prepare_repo "$tmp/deleted" '    true'
rm -f -- "$tmp/deleted/payload.txt"
printf 'working-tree edit\n' >| "$tmp/deleted/café.txt"
run_local || fail "unstaged deletion mode_local failed"
list_tar "$tmp/deleted" || fail "unstaged deletion tar -tzf failed"
if grep -qx 'demo-1.0.0/payload.txt' "$tmp/list"; then
    fail "unstaged deletion payload.txt should not be in local tarball"
fi
grep -qx 'demo-1.0.0/café.txt' "$tmp/list" || fail "unstaged deletion tarball should still include café.txt"
tar -xzOf "$tmp/deleted/aur/demo-1.0.0.tar.gz" demo-1.0.0/café.txt >| "$tmp/extracted-cafe" || fail "failed to extract café.txt"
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
grep -qx 'demo-1.0.0/café.txt' "$tmp/list" || fail "directory replacing tracked file tarball should still include café.txt"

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
[[ "$(<"$tmp/list")" == $'demo-1.0.0/café.txt\ndemo-1.0.0/payload.txt' ]] || fail "unexpected local archive contents after excluding the submodule"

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
