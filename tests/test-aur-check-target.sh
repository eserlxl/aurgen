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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-check-target.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_CACHE_HOME="$tmp/cache"
export XDG_STATE_HOME="$tmp/state" XDG_DATA_HOME="$tmp/data"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_STATE_HOME" "$XDG_DATA_HOME"
unset RELEASE AURGEN_LIB_DIR AURGEN_CONFIG_FILE AURGEN_MAKEPKG_FLAGS AURGEN_NOCHECK AURGEN_JSON AURGEN_STATUS_DIFF \
    GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH nocheck build_only \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO \
    PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

stub="$tmp/bin"
mkdir -p "$stub"
printf '#!/bin/bash\nexit 0\n' > "$stub/makepkg"
printf '#!/bin/bash\nexit 0\n' > "$stub/gh"
printf '#!/bin/bash\nexit 0\n' > "$stub/gpg"
printf '#!/bin/bash\nexit 0\n' > "$stub/updpkgsums"
printf '#!/bin/bash\nexit 1\n' > "$stub/curl"
chmod +x "$stub/makepkg" "$stub/gh" "$stub/gpg" "$stub/updpkgsums" "$stub/curl"

: > "$tmp/run.out"
: > "$tmp/run.err"

fail() {
    echo "$1"
    if [[ -f "$tmp/run.out" ]]; then
        echo "--- run.out ---"
        cat "$tmp/run.out"
    fi
    if [[ -f "$tmp/run.err" ]]; then
        echo "--- run.err ---"
        cat "$tmp/run.err"
    fi
    exit 1
}

refuse_msg() {
    printf "[aur] check() runs 'make %s', but the Makefile at v1.0.0 has no '%s' target. Tag a release that contains it, or change package.check." "$1" "$1"
}

new_repo() {
    local repo="$tmp/$1"
    mkdir -p "$repo/aur"
    git -C "$repo" init -q
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" config commit.gpgsign false
    git -C "$repo" config tag.gpgsign false
    git -C "$repo" remote add origin "https://example.com/testuser/testpkg.git"
    printf 'demo package\n' > "$repo/README.md"
    git -C "$repo" add README.md
    git -C "$repo" commit -q -m init
    printf '%s\n' "$repo"
}

# text is the Makefile body. The commit is what a following tag records.
commit_makefile() {
    local repo="$1"
    local text="$2"
    printf '%s\n' "$text" > "$repo/Makefile"
    git -C "$repo" add Makefile
    git -C "$repo" commit -q -m makefile
}

write_config() {
    local repo="$1"
    local check="$2"
    if [[ -n "$check" ]]; then
        printf 'package:\n  check: %s\n' "$check" > "$repo/aur/aurgen.install.yaml"
    else
        printf 'package:\n  name: testpkg\n' > "$repo/aur/aurgen.install.yaml"
    fi
}

run_aur() {
    local repo="$1"
    (
        export PATH="$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$repo"
        export AUR_DIR="$repo/aur"
        export PKGBUILD0="$repo/aur/PKGBUILD.0"
        export PKGBUILD="$repo/aur/PKGBUILD"
        export SRCINFO="$repo/aur/.SRCINFO"
        export PKGNAME=testpkg
        cd "$repo" || exit 1
        export REPO_NAME=testpkg
        export GH_USER=testuser
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_LOG="$tmp/out.log"
        export AURGEN_MODE=aur
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export color_enabled=0
        export dry_run=1
        export no_wait=1
        export ascii_armor=0
        : >| "$AURGEN_ERROR_LOG"
        : >| "$AURGEN_LOG"
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config
        # init.sh keeps a valid template without a stamp instead of generating one.
        (( ${hand_template:-0} )) || gen_pkgbuild0
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        mode_aur
    ) >"$tmp/run.out" 2>"$tmp/run.err"
}

# Tag v1.0.0 lacks check-package; HEAD has it. check() still runs the tag's Makefile.
repo="$(new_repo missing-at-tag)"
commit_makefile "$repo" $'all:\n\t@true\n'
git -C "$repo" tag v1.0.0
commit_makefile "$repo" $'all:\n\t@true\ncheck-package:\n\t@true\n'
write_config "$repo" "make check-package"
run_aur "$repo"
status=$?
if (( status == 0 )); then
    fail "tag v1.0.0 missing check-package should fail"
fi
msg="$(refuse_msg check-package)"
if ! grep -F -q "$msg" "$tmp/run.err"; then
    fail "tag v1.0.0 missing check-package should name check-package and v1.0.0" "$tmp/run.err"
fi

# The same target at the tag is enough.
repo="$(new_repo present-at-tag)"
commit_makefile "$repo" $'all:\n\t@true\ncheck-package:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_config "$repo" "make check-package"
run_aur "$repo"
status=$?
if (( status != 0 )); then
    fail "tag Makefile with check-package should succeed, got $status"
fi
if grep -F -q "has no 'check-package' target" "$tmp/run.err"; then
    fail "tag Makefile with check-package should not refuse" "$tmp/run.err"
fi

# No package.check: the generator's make check matches check: at the tag.
repo="$(new_repo default-check)"
commit_makefile "$repo" $'all:\n\t@true\ncheck:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_config "$repo" ""
run_aur "$repo"
status=$?
if (( status != 0 )); then
    fail "default make check should succeed, got $status"
fi
if grep -F -q "has no 'check' target" "$tmp/run.err"; then
    fail "default make check should not refuse" "$tmp/run.err"
fi

# .PHONY lists prerequisites; it does not define them.
repo="$(new_repo phony-only)"
commit_makefile "$repo" $'.PHONY: check-package\nall:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_config "$repo" "make check-package"
run_aur "$repo"
status=$?
if (( status == 0 )); then
    fail ".PHONY check-package without a rule should fail"
fi
msg="$(refuse_msg check-package)"
if ! grep -F -q "$msg" "$tmp/run.err"; then
    fail ".PHONY check-package without a rule should name check-package and v1.0.0" "$tmp/run.err"
fi

# check: false omits check(), so a missing target is not an error.
repo="$(new_repo check-false)"
commit_makefile "$repo" $'all:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_config "$repo" "false"
run_aur "$repo"
status=$?
if (( status != 0 )); then
    fail "check: false should succeed, got $status"
fi
if grep -q '^check()' "$repo/aur/PKGBUILD.0"; then
    fail "check: false should omit check()" "$repo/aur/PKGBUILD.0"
fi
if grep -F -q "has no '" "$tmp/run.err"; then
    fail "check: false should not refuse" "$tmp/run.err"
fi

# include may define the target in a file this read does not expand.
repo="$(new_repo include-file)"
commit_makefile "$repo" $'include extra.mk\nall:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_config "$repo" "make check-package"
run_aur "$repo"
status=$?
if (( status != 0 )); then
    fail "include without a rule should succeed, got $status"
fi
msg="$(refuse_msg check-package)"
if ! grep -F -q "${msg} (it may come from an included file)" "$tmp/run.out"; then
    fail "include without a rule should warn that the target may come from an included file" "$tmp/run.out"
fi

# A check() line that chains commands is checked command by command.
for chain in "make check-package; make lint" "make check-package && make lint"; do
    repo="$(new_repo "chain-${#chain}")"
    commit_makefile "$repo" $'all:\n\t@true\ncheck-package:\n\t@true\nlint:\n\t@true\n'
    git -C "$repo" tag v1.0.0
    write_config "$repo" "$chain"
    run_aur "$repo"
    status=$?
    if (( status != 0 )); then
        fail "chained check '$chain' with both targets at the tag should succeed, got $status" "$tmp/run.err"
    fi
done
repo="$(new_repo chain-missing)"
commit_makefile "$repo" $'all:\n\t@true\ncheck-package:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_config "$repo" "make check-package && make lint"
run_aur "$repo"
status=$?
if (( status == 0 )); then
    fail "a chained check whose second target is missing should fail"
fi
if ! grep -F -q "$(refuse_msg lint)" "$tmp/run.err"; then
    fail "a chained check should name the missing second target" "$tmp/run.err"
fi

# Space-separated make flag arguments (-j 4, -l 2.5, -I mk) must not be mistaken for targets,
# while bare -j check still checks target 'check', and leading VAR=VALUE assignments still check make.
opt_idx=0
for check_cmd in "make -j 4 check" "make -j check" "make -l 2.5 check" "make -I mk check" "LC_ALL=C make check"; do
    opt_idx=$((opt_idx + 1))
    repo="$(new_repo "make-opts-$opt_idx")"
    commit_makefile "$repo" $'all:\n\t@true\ncheck:\n\t@true\n'
    git -C "$repo" tag v1.0.0
    write_config "$repo" "$check_cmd"
    run_aur "$repo"
    status=$?
    if (( status != 0 )); then
        fail "valid check '$check_cmd' failed with status $status"
    fi
done
# The same option forms with a missing target must still be refused, so the parser
# cannot pass the cases above by collecting no target at all.
for check_cmd in "make -j 4 nosuch" "make -l 2.5 nosuch" "make -I mk nosuch"; do
    opt_idx=$((opt_idx + 1))
    repo="$(new_repo "make-opts-$opt_idx")"
    commit_makefile "$repo" $'all:\n\t@true\ncheck:\n\t@true\n'
    git -C "$repo" tag v1.0.0
    write_config "$repo" "$check_cmd"
    run_aur "$repo"
    status=$?
    if (( status == 0 )); then
        fail "check '$check_cmd' with a missing target was accepted"
    fi
    grep -F -q "$(refuse_msg nosuch)" "$tmp/run.err" || fail "check '$check_cmd' did not name the missing target" "$tmp/run.err"
done

repo="$(new_repo "env-missing-target")"
commit_makefile "$repo" $'all:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_config "$repo" "LC_ALL=C make missing-target"
run_aur "$repo"
status=$?
if (( status == 0 )); then
    fail "LC_ALL=C make missing-target should fail when missing-target is absent at v1.0.0"
fi
if ! grep -F -q "$(refuse_msg missing-target)" "$tmp/run.err"; then
    fail "LC_ALL=C make missing-target did not report missing-target"
fi

repo="$(new_repo "bare-j-missing")"
commit_makefile "$repo" $'all:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_config "$repo" "make -j missing-target"
run_aur "$repo"
status=$?
if (( status == 0 )); then
    fail "make -j missing-target should treat missing-target as a target, not a job count"
fi
if ! grep -F -q "[aur] check() runs 'make missing-target', but the Makefile at v1.0.0 has no 'missing-target' target." "$tmp/run.err"; then
    fail "make -j missing-target did not report missing-target"
fi

# Untagged repo with a tracked 1.0.0/ directory and diverging v1.0.0 branch falls back to HEAD.
repo="$(new_repo untagged-branch-and-dir-collision)"
printf '1.0.0\n' > "$repo/VERSION"
mkdir -p "$repo/1.0.0"
printf 'note\n' > "$repo/1.0.0/note.txt"
printf 'all:\n\t@true\n' > "$repo/Makefile"
git -C "$repo" add VERSION 1.0.0/note.txt Makefile
git -C "$repo" commit -q -m "branch-without-check"
git -C "$repo" branch v1.0.0
commit_makefile "$repo" $'all:\n\t@true\ncheck-package:\n\t@true\n'
write_config "$repo" "make check-package"
run_aur "$repo"
status=$?
if (( status != 0 )); then
    fail "untagged repo with colliding v1.0.0 branch and 1.0.0/ directory should inspect HEAD, got $status"
fi
if ! grep -F -q "[aur] Warning: No tag found for version 1.0.0, using HEAD" "$tmp/run.out"; then
    fail "untagged repo with colliding v1.0.0 branch should warn that HEAD is used"
fi

# Diverging refs/tags/v1.0.0 and refs/heads/v1.0.0: refs/tags/v1.0.0 governs target checks.
repo="$(new_repo tag-vs-branch-pass)"
commit_makefile "$repo" $'all:\n\t@true\ncheck-package:\n\t@true\n'
git -C "$repo" tag v1.0.0
commit_makefile "$repo" $'all:\n\t@true\n'
git -C "$repo" branch v1.0.0
write_config "$repo" "make check-package"
run_aur "$repo"
status=$?
if (( status != 0 )); then
    fail "tag v1.0.0 with check-package should succeed even when branch v1.0.0 lacks it, got $status"
fi

repo="$(new_repo tag-vs-branch-fail)"
commit_makefile "$repo" $'all:\n\t@true\n'
git -C "$repo" tag v1.0.0
commit_makefile "$repo" $'all:\n\t@true\ncheck-package:\n\t@true\n'
git -C "$repo" branch v1.0.0
write_config "$repo" "make check-package"
run_aur "$repo"
status=$?
if (( status == 0 )); then
    fail "tag v1.0.0 lacking check-package should fail even when branch v1.0.0 defines it"
fi
if ! grep -F -q "$(refuse_msg check-package)" "$tmp/run.err"; then
    fail "refusal message should name short v1.0.0 when tag lacks check-package"
fi
if grep -F -q "refs/tags/v1.0.0" "$tmp/run.err"; then
    fail "refusal message leaked full refs/tags/v1.0.0 ref name"
fi

# Single-line check() definitions and quoted ; / | / && separators must be parsed accurately.
write_pkgbuild0_with_check() {
    local repo="$1" check_block="$2" pkg_block="$3"
    cat >| "$repo/aur/PKGBUILD.0" <<EOF
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('any')
url='https://example.com/example/demo'
license=('GPL-3.0-or-later')
source=("https://example.com/example/demo/archive/v1.0.0.tar.gz")
b2sums=('SKIP')

${check_block}

${pkg_block}
EOF
}

run_check_targets() {
    local repo="$1"
    (
        export PATH="$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$repo"
        export AUR_DIR="$repo/aur"
        export PKGBUILD0="$repo/aur/PKGBUILD.0"
        export PKGNAME=demo
        export PKG_SOURCE="${2:-release}"
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_LOG="$tmp/out.log"
        export AURGEN_MODE=aur
        export color_enabled=0
        : >| "$AURGEN_ERROR_LOG"
        : >| "$AURGEN_LOG"
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        extract_pkgbuild_data
        aur_check_make_targets
    ) >"$tmp/run.out" 2>"$tmp/run.err"
}

repo="$(new_repo singleline-check-pass)"
commit_makefile "$repo" $'all:\n\t@true\ncheck:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_pkgbuild0_with_check "$repo" 'check() { cd "$srcdir/$pkgname-$pkgver"; MSG="{keep}"; make check; }' $'package() {\n    make nonexistent_in_package\n}'
run_check_targets "$repo"
status=$?
if (( status != 0 )); then
    cat "$tmp/run.err"
    fail "single-line check() { make check; } should not bleed into package()"
fi

repo="$(new_repo singleline-check-fail)"
commit_makefile "$repo" $'all:\n\t@true\ncheck:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_pkgbuild0_with_check "$repo" 'check() { cd "$srcdir/$pkgname-$pkgver"; make nonexistent; }' $'package() {\n    true\n}'
run_check_targets "$repo"
status=$?
if (( status == 0 )); then
    fail "single-line check() { make nonexistent; } should fail"
fi
if ! grep -F -q "$(refuse_msg nonexistent)" "$tmp/run.err"; then
    cat "$tmp/run.err"
    fail "single-line check() missing nonexistent target refusal"
fi

repo="$(new_repo quoted-sep-pass)"
commit_makefile "$repo" $'all:\n\t@true\ncheck:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_pkgbuild0_with_check "$repo" $'check() {\n    cd "$srcdir/$pkgname-$pkgver"\n    FOO="a; b | c && make bogus_inside_dq" BAR=\'x||y;make also_bogus\' make check\n}' $'package() {\n    true\n}'
run_check_targets "$repo"
status=$?
if (( status != 0 )); then
    cat "$tmp/run.err"
    fail "quoted separators inside env prefix before make check should succeed"
fi

repo="$(new_repo quoted-sep-fail)"
commit_makefile "$repo" $'all:\n\t@true\ncheck:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_pkgbuild0_with_check "$repo" $'check() {\n    cd "$srcdir/$pkgname-$pkgver"\n    FOO="ok;ok|ok" make nonexistent\n}' $'package() {\n    true\n}'
run_check_targets "$repo"
status=$?
if (( status == 0 )); then
    fail "env prefix with quoted separators before make nonexistent should fail"
fi
if ! grep -F -q "$(refuse_msg nonexistent)" "$tmp/run.err"; then
    cat "$tmp/run.err"
    fail "quoted-separator check() missing nonexistent target refusal"
fi

# Usage: check_command <commands> [source kind]. Without a kind, the commands run in the source
# root of a release template.
check_command() {
    local enter=""
    # shellcheck disable=SC2016 # the recipe expands these
    (( $# > 1 )) || enter='cd "$srcdir/$pkgname-$pkgver"; '
    write_pkgbuild0_with_check "$repo" "check() { $enter$1; }" 'package() { :; }'
    run_check_targets "$repo" "${2:-release}"
}

repo="$(new_repo check-context)"
mkdir -p "$repo/tests"
printf 'unit:\n\t@true\n' > "$repo/tests/Makefile"
git -C "$repo" add tests/Makefile
commit_makefile "$repo" $'check root-only:\n\t@true\ncheck-%:\n\t@true\n'
git -C "$repo" tag v1.0.0
printf 'unit root-only:\n\t@true\n' > "$repo/tests/Makefile"
git -C "$repo" add tests/Makefile
git -C "$repo" commit -q -m 'add root-only to tests after release'

check_command '<input make 2>> "error log" check>output 3<&0 >&3; make &>log check' ||
    fail "redirections and their operands should leave only the check target"
[[ ! -s "$tmp/run.out" ]] || fail "redirections on a known target should not produce warnings"
check_command $'make check <<-\'END\' > >(tee "check log")\n\tmake bogus }\n\tEND\nmake check' ||
    fail "here-document contents and process substitution operands should stay out of Make arguments"
if check_command 'make check >| log missing 2>&1'; then
    fail "a missing target after a redirection should fail"
fi
grep -Fq "$(refuse_msg missing)" "$tmp/run.err" || fail "expected the missing target after the redirection"
if check_command 'make "quoted>target"'; then
    fail "a quoted redirection character belongs to the target"
fi
grep -Fq "$(refuse_msg 'quoted>target')" "$tmp/run.err" || fail "expected the complete quoted target"

check_command 'cd tests && make unit; cd .. && make root-only' || fail "each make should use its shell directory"
check_command 'make -Ctests unit; make --directory=tests unit; make root-only' || fail "-C should apply to one make only"
check_command '(cd tests && make unit); make root-only' || fail "a subshell directory should stay local"
for check_cmd in 'cd tests && make root-only' 'cd tests || return; make root-only' 'probe && cd tests && make root-only' 'make -sC tests root-only'; do
    if check_command "$check_cmd"; then
        fail "'$check_cmd' should fail for a target found only at the root or after the tag"
    fi
    grep -Fq "tests/Makefile at v1.0.0 has no 'root-only' target" "$tmp/run.err" || fail "expected the tagged subdirectory Makefile"
done
if check_command 'cd "${srcdir}/demo-$pkgver" && make -C tests root-only' archive; then
    fail "the generated archive directory should resolve to the tagged tree"
fi
grep -Fq "tests/Makefile at v1.0.0 has no 'root-only' target" "$tmp/run.err" || fail "expected the archive subdirectory Makefile"

# A hand-written (stamp-less) release template names its source root, and check() enters it
# through $srcdir or relative to the $srcdir makepkg starts each phase in.
hand_check() {
    local root_cd='cd "$srcdir/$pkgname-$pkgver"'
    write_pkgbuild0_with_check "$repo" \
        $'build() {\n    '"$root_cd"$'\n    make\n}\n\ncheck() {\n    '"$1"$'\n}' \
        $'package() {\n    '"$root_cd"$'\n    make install\n}'
    run_check_targets "$repo"
}
for root_cd in 'cd "$srcdir/$pkgname-$pkgver"' 'cd "$pkgname-$pkgver"' 'cd "${pkgname}-${pkgver}"' \
    'cd demo-$pkgver' 'cd "$srcdir"; cd "$pkgname-$pkgver"' 'cd "$srcdir/demo-1.0.0"' 'cd demo-1.0.0'; do
    if hand_check "$root_cd"$'\n    make missing'; then
        fail "a hand-written check() with '$root_cd' should refuse a missing target"
    fi
    grep -Fq "$(refuse_msg missing)" "$tmp/run.err" || fail "expected a refusal after '$root_cd'"
    hand_check "$root_cd"$' || return 1\n    make check\n    make -C tests unit' ||
        fail "a hand-written check() with '$root_cd' should accept defined targets"
    [[ ! -s "$tmp/run.out" ]] || fail "defined targets after '$root_cd' should not warn"
done
# $srcdir itself, another directory in it, a quoted literal and another variable are not
# the source root.
for other_cd in ':' 'cd "$srcdir"' 'cd vendor' 'cd "$srcdir/vendor"' "cd '\$pkgname-\$pkgver'" \
    'cd "$srcdir/$pkgname_-$pkgver"' 'cd "$_name-$pkgver"'; do
    hand_check "$other_cd"$'\n    make missing' || fail "'$other_cd' should only warn"
    grep -Fq "Cannot determine the working directory for 'make missing'" "$tmp/run.out" ||
        fail "expected a working directory warning after '$other_cd'"
done

# Array words are data, a negated cd swaps its paths, and a background group is a subshell.
for check_cmd in 'args=(make missing); make check' 'local -a args=(make "missing" $(echo x)) && make check' \
    '! cd tests && make root-only' '! cd tests || make unit' 'if ! cd tests; then make root-only; fi' \
    'if cd tests; then make unit; else make root-only; fi' '{ cd tests; } & make root-only' \
    '{ cd tests; make unit; } | cat; make root-only' '(case "$1" in (a) make check;; esac); make root-only'; do
    check_command "$check_cmd" || fail "'$check_cmd' should use the directory where each make runs"
    [[ ! -s "$tmp/run.out" ]] || fail "'$check_cmd' should check every make without warnings"
done
if check_command 'args=(make check) && make missing'; then
    fail "a missing target after an array assignment should fail"
fi
grep -Fq "$(refuse_msg missing)" "$tmp/run.err" || fail "expected the missing target after the array assignment"
for check_cmd in '! cd tests || make root-only' 'if cd tests; then make root-only; fi' \
    'if ! cd tests; then :; else make root-only; fi' '{ cd tests; } && make root-only' \
    '(cd tests; case "$1" in a) make unit;; esac; make root-only)'; do
    if check_command "$check_cmd"; then
        fail "'$check_cmd' should fail for a target found only at the root"
    fi
    grep -Fq "tests/Makefile at v1.0.0 has no 'root-only' target" "$tmp/run.err" ||
        fail "'$check_cmd' should name the tagged subdirectory Makefile"
done
check_command 'if [ -d tests ]; then cd tests; fi; make root-only' || fail "a directory test condition should stay conservative"
grep -Fq 'working directory' "$tmp/run.out" || fail "expected a warning after a test-guarded directory change"

# A pipeline or list around a group applies to the group as a whole, not to its commands.
for check_cmd in 'yes | (cd tests && make unit)' 'yes | { cd tests && make unit; }' \
    'yes | (cd tests && make unit); make root-only' 'yes | { cd tests; make unit; }; make root-only' \
    'yes | (cd tests && make unit) | cat; make root-only' 'yes | (:); cd tests && make unit' \
    'yes | { :; }; cd tests; make unit' \
    'yes | (cd tests && (make unit; cd ..; make root-only) && make unit); make root-only' \
    'probe && { cd tests && make unit; }' 'cd tests && (:) & make root-only' \
    '(probe && exit 0) && make root-only' 'yes | { probe && exit 0; } && make root-only' \
    'if { cd tests; }; then make unit; else make root-only; fi'; do
    check_command "$check_cmd" || fail "'$check_cmd' should check each make in its own directory"
    [[ ! -s "$tmp/run.out" ]] || fail "'$check_cmd' should check every make without warnings"
done
for check_cmd in 'yes | (cd tests && make root-only)' 'yes | { cd tests; make root-only; }' \
    'yes | (:); cd tests; make root-only' 'cd tests || { echo no; exit 1; }; make root-only'; do
    if check_command "$check_cmd"; then
        fail "'$check_cmd' should fail for a target found only at the root"
    fi
    grep -Fq "tests/Makefile at v1.0.0 has no 'root-only' target" "$tmp/run.err" ||
        fail "'$check_cmd' should name the tagged subdirectory Makefile"
done
for check_cmd in 'probe && { cd tests; }; make root-only' '(probe) && cd tests; make root-only' \
    '{ cd tests; } || make root-only' 'if yes | (:) then cd tests; make root-only; fi'; do
    check_command "$check_cmd" || fail "'$check_cmd' should warn after a directory change that can be skipped"
    grep -Fq 'working directory' "$tmp/run.out" || fail "'$check_cmd' should warn about the working directory"
done

check_command 'cd "$build_dir" && make missing' || fail "an unknown working directory should warn"
grep -Fq 'working directory' "$tmp/run.out" || fail "expected an unknown working directory warning"
check_command 'probe && cd tests; make root-only' || fail "a directory change that can be skipped should warn"
grep -Fq 'working directory' "$tmp/run.out" || fail "expected a warning after the conditional directory change"
check_command 'make check-fast' || fail "a matching pattern rule should warn"
grep -Fq 'pattern rule' "$tmp/run.out" || fail "expected a pattern rule warning"
check_command 'make "$goal"' || fail "an expanded goal should warn"
grep -Fq 'dynamic target' "$tmp/run.out" || fail "expected a dynamic target warning"
# Makefiles or rules supplied on the command line skip verification with a warning, unlike -C.
for check_cmd in 'make -f other.mk missing' 'make --file=other.mk missing' 'make --makefile other.mk missing' \
    'make -sE "missing:;@true" missing' 'make --eval=missing: missing'; do
    check_command "$check_cmd" || fail "'$check_cmd' should warn instead of refusing"
    grep -Fq 'supplied on the command line' "$tmp/run.out" || fail "'$check_cmd' should warn about command-line makefiles or rules"
done

# The build can generate a Makefile that the tag does not track. A generator in the
# directory or at the root makes the target unknown; without one it is refused.
gen_idx=0
for generator in tests/Makefile.am tests/Makefile.in tests/CMakeLists.txt tests/tests.pro \
    configure configure.ac configure.in CMakeLists.txt demo.pro; do
    gen_idx=$((gen_idx + 1))
    repo="$(new_repo "generated-makefile-$gen_idx")"
    mkdir -p "$repo/tests"
    printf 'x\n' > "$repo/tests/unit.sh"
    printf 'x\n' > "$repo/$generator"
    git -C "$repo" add tests "$generator"
    commit_makefile "$repo" $'all:\n\t@true\n'
    git -C "$repo" tag v1.0.0
    check_command 'make -C tests check' || fail "a tests/Makefile that $generator can generate should warn"
    grep -Fq "Cannot verify 'make check' in check(): v1.0.0:tests has no Makefile, but the build may generate it from $generator." "$tmp/run.out" ||
        fail "expected a warning that names $generator"
    # A tracked Makefile is still checked.
    check_command 'make check' && fail "$generator should not excuse a target missing from the tracked root Makefile"
    grep -Fq "$(refuse_msg check)" "$tmp/run.err" || fail "expected a refusal for the root Makefile beside $generator"
done
# A generator in an unrelated directory, or a directory with a generator's name, does not count.
repo="$(new_repo no-makefile-generator)"
mkdir -p "$repo/tests/configure" "$repo/other"
printf 'x\n' > "$repo/tests/configure/unit.sh"
printf 'x\n' > "$repo/other/Makefile.am"
git -C "$repo" add tests other
commit_makefile "$repo" $'all:\n\t@true\n'
git -C "$repo" tag v1.0.0
check_command 'make -C tests check' && fail "tests/ without a Makefile or a generator should be refused"
grep -Fq "check() runs 'make check', but v1.0.0:tests has no Makefile." "$tmp/run.err" ||
    fail "expected a refusal for tests/ without a Makefile"

repo="$(new_repo dynamic-rule)"
commit_makefile "$repo" $'CHECKS := integration\n$(CHECKS):\n\t@true\n'
git -C "$repo" tag v1.0.0
check_command 'make integration' || fail "a variable-defined Make target should warn"
grep -Fq 'dynamic target' "$tmp/run.out" || fail "expected a dynamic Makefile target warning"

# A tracked file is an up-to-date goal only if the source mode delivers it. The release
# filter drops server.key, and no rule creates it.
repo="$(new_repo filtered-goal)"
touch "$repo/server.key"
git -C "$repo" add server.key
commit_makefile "$repo" $'all:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_config "$repo" "make server.key"
if run_aur "$repo"; then
    fail "a release check() running make server.key should fail when the filter drops server.key"
fi
grep -Fq "$(refuse_msg server.key | sed 's/ Tag a release.*//') The tracked server.key is left out of the release tarball; list it in package.keep" "$tmp/run.err" ||
    fail "expected the refusal to name the filtered server.key"
printf 'package:\n  check: make server.key\n  keep: [server.key]\n' > "$repo/aur/aurgen.install.yaml"
run_aur "$repo" || fail "make server.key should pass when package.keep ships server.key"
grep -Fq "server.key" "$tmp/run.out" && fail "a delivered server.key goal should not warn"
# archive and signed-tag recipes enter the source directory before make.
archive_cd='cd "${srcdir}/demo-$pkgver" && '
signed_cd='cd "$srcdir/$pkgname" && '
check_command "${signed_cd}make server.key" signed-tag || fail "a signed-tag checkout delivers every tracked file"
[[ ! -s "$tmp/run.out" ]] || fail "a signed-tag checkout of server.key should not warn"
check_command 'make Makefile README.md' || fail "a delivered file goal should pass"
[[ ! -s "$tmp/run.out" ]] || fail "a delivered file goal should not warn"
check_command "${archive_cd}make server.key" archive || fail "the tag archive keeps server.key without export-ignore"
[[ ! -s "$tmp/run.out" ]] || fail "the tag archive's server.key goal should not warn"

for ignored in Makefile GNUmakefile; do
    repo="$(new_repo "ignore-$ignored")"
    printf '/%s export-ignore\n' "$ignored" > "$repo/.gitattributes"
    printf 'all:\n\t@true\n' > "$repo/GNUmakefile"
    git -C "$repo" add .gitattributes
    [[ "$ignored" != GNUmakefile ]] || git -C "$repo" add GNUmakefile
    commit_makefile "$repo" $'check:\n\t@true\n'
    git -C "$repo" tag v1.0.0
    if [[ "$ignored" == Makefile ]]; then
        check_command 'make check' && fail "an excluded Makefile supplied check"
        grep -Fq 'v1.0.0 has no Makefile' "$tmp/run.err" || fail "missing Makefile refusal"
    else
        check_command "${archive_cd}make check" archive || fail "an excluded GNUmakefile hid Makefile"
    fi
done

# export-ignore removes a file from the release tarball and from the tag archive. A
# directory rule applies to the files under it.
repo="$(new_repo export-ignored-goal)"
mkdir -p "$repo/data/sub"
printf 'x\n' > "$repo/data/sub/table.txt"
printf 'y\n' > "$repo/notes.txt"
printf '/data/ export-ignore\n/notes.txt export-ignore\n' > "$repo/.gitattributes"
git -C "$repo" add .gitattributes data notes.txt
commit_makefile "$repo" $'all:\n\t@true\n'
git -C "$repo" tag v1.0.0
for source_kind in release archive; do
    for goal in notes.txt data/sub/table.txt data; do
        # shellcheck disable=SC2016 # the recipe expands these
        cd_prefix='cd "$srcdir/$pkgname-$pkgver" && '
        [[ "$source_kind" != archive ]] || cd_prefix="$archive_cd"
        if check_command "${cd_prefix}make $goal" "$source_kind"; then
            fail "$source_kind should refuse the export-ignored goal $goal"
        fi
        grep -Fq "has no '$goal' target. The tracked $goal is left out of the" "$tmp/run.err" ||
            fail "$source_kind should name the export-ignored goal $goal"
    done
done
grep -Fq 'left out of the tag archive or drop its export-ignore attribute.' "$tmp/run.err" ||
    fail "the tag archive refusal should not suggest package.keep"
check_command "${signed_cd}make data" signed-tag || fail "signed-tag ignores export-ignore"
[[ ! -s "$tmp/run.out" ]] || fail "a signed-tag directory goal should not warn"
# Make reads goals relative to the shell directory.
check_command "${archive_cd}cd data && make sub/table.txt" archive && fail "a subdirectory goal should use the directory prefix"
grep -Fq 'The tracked data/sub/table.txt is left out of the tag archive' "$tmp/run.err" ||
    fail "the subdirectory refusal should name the repository path"

# Without a tag, the release tree is not final, so a left-out file only warns.
repo="$(new_repo filtered-goal-head)"
touch "$repo/server.key"
git -C "$repo" add server.key
commit_makefile "$repo" $'all:\n\t@true\n'
check_command 'make server.key' || fail "a left-out file at the HEAD fallback should only warn"
grep -Fq "Cannot verify that the release tarball delivers 'server.key'" "$tmp/run.out" ||
    fail "expected a warning for the left-out file at the HEAD fallback"

# Make cannot see a goal reached through a symbolic link in the tree.
repo="$(new_repo symlinked-goal)"
mkdir -p "$repo/real"
printf 'z\n' > "$repo/real/file.txt"
ln -s real "$repo/link"
git -C "$repo" add real link
commit_makefile "$repo" $'all:\n\t@true\n'
git -C "$repo" tag v1.0.0
check_command 'make link/file.txt' || fail "a goal through a symbolic link should only warn"
grep -Fq "goes through a symbolic link" "$tmp/run.out" || fail "expected a symbolic link warning"
check_command 'make real/missing.txt' && fail "a missing goal under a real directory should still fail"

# .SUFFIXES rules: .c.o is the pattern %.o, and .in builds a goal only from goal.in.
repo="$(new_repo suffix-rules)"
printf 'tool\n' > "$repo/tool.in"
touch "$repo/server.key"
git -C "$repo" add tool.in server.key
commit_makefile "$repo" $'.SUFFIXES: .in .key\n.in:\n\tcp $< $@\n.key:\n\tcp $< $@\n.c.o:\n\t@true\n'
git -C "$repo" tag v1.0.0
check_command 'make tool' || fail "a single-suffix rule with its source file should warn"
grep -Fq "suffix rule '.in'" "$tmp/run.out" || fail "expected a single-suffix rule warning"
# The release filter drops server.key, so the .key rule has no source in the tarball.
check_command 'make server' && fail "a single-suffix rule whose source is left out should not supply server"
grep -Fq "$(refuse_msg server)" "$tmp/run.err" || fail "expected a refusal for server"
check_command 'cd "$srcdir/$pkgname" && make server' signed-tag || fail "a signed-tag checkout has server.key for the .key rule"
grep -Fq "suffix rule '.key'" "$tmp/run.out" || fail "expected a .key suffix rule warning"
check_command 'make main.o' || fail "a double-suffix rule should warn like a pattern rule"
grep -Fq "pattern rule '%.o'" "$tmp/run.out" || fail "expected the double-suffix rule as %.o"
check_command 'make other' && fail "a single-suffix rule without other.in should not supply other"
grep -Fq "$(refuse_msg other)" "$tmp/run.err" || fail "expected a refusal for other"
check_command 'make .c.o' || fail "a suffix rule target is still a defined name"
repo="$(new_repo cleared-suffixes)"
printf 'gen\n' > "$repo/gen.x"
git -C "$repo" add gen.x
commit_makefile "$repo" $'.SUFFIXES:\n.SUFFIXES: .x\n.c.o:\n\t@true\n.x: dep\n\t@true\n'
git -C "$repo" tag v1.0.0
check_command 'make main.o' && fail "an empty .SUFFIXES makes .c.o an ordinary target"
grep -Fq "$(refuse_msg main.o)" "$tmp/run.err" || fail "expected a refusal for main.o"
# A rule with prerequisites is an ordinary target even when its name is a known suffix.
check_command 'make gen' && fail "'.x: dep' is not a suffix rule for gen"
grep -Fq "$(refuse_msg gen)" "$tmp/run.err" || fail "expected a refusal for gen"

# A dry-run aur keeps a stamp-less PKGBUILD.0 and checks it in the directory it packs the
# tarball under.
for root_cd in 'cd "$srcdir/$pkgname-$pkgver"' 'cd "$pkgname-$pkgver"'; do
    for goal in test check; do
        repo="$(new_repo "hand-template-$goal-${#root_cd}")"
        commit_makefile "$repo" $'all:\n\t@true\ncheck:\n\t@true\ninstall:\n\t@true\n'
        git -C "$repo" tag v1.0.0
        write_config "$repo" ""
        cat >| "$repo/aur/PKGBUILD.0" <<EOF
pkgname=testpkg
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('any')
url='https://github.com/testuser/testpkg'
license=('GPL-3.0-or-later')
source=("\$url/releases/download/v\$pkgver/\$pkgname-\$pkgver.tar.gz")
b2sums=('SKIP')

build() {
    $root_cd
    make
}

check() {
    $root_cd
    make $goal
}

package() {
    $root_cd
    make DESTDIR="\$pkgdir" install
}
EOF
        hand_template=1 run_aur "$repo"
        status=$?
        if [[ "$goal" == test ]]; then
            (( status == 1 )) || fail "aur should refuse the undefined make test after '$root_cd', got $status"
            grep -Fq "$(refuse_msg test)" "$tmp/run.err" || fail "expected a refusal for make test after '$root_cd'"
        else
            (( status == 0 )) || fail "aur should accept make check after '$root_cd', got $status"
            grep -Fq 'Cannot determine the working directory' "$tmp/run.out" "$tmp/run.err" &&
                fail "make check after '$root_cd' should not warn about the working directory"
        fi
        # doctor reports the same verdict. Its exit status also covers unrelated checks.
        (cd "$repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" doctor) >"$tmp/run.out" 2>"$tmp/run.err" </dev/null || true
        grep -Fq 'Build system' "$tmp/run.out" || fail "doctor should finish the checks for '$root_cd'"
        if [[ "$goal" == test ]]; then
            grep -Eq "Check target.*'make test'" "$tmp/run.out" ||
                fail "doctor should report the undefined make test after '$root_cd'"
        else
            grep -Fq 'Check target' "$tmp/run.out" && fail "doctor should accept make check after '$root_cd'"
        fi
    done
done

# --build-only --nocheck never runs check(), so its Make targets are not checked.
repo="$(new_repo nocheck-build)"
commit_makefile "$repo" $'all:\n\t@true\n'
git -C "$repo" tag v1.0.0
write_config "$repo" "make missing-target"
[[ ! -e "$repo/aur/PKGBUILD" ]] || fail "the --build-only --nocheck fixture should start without a PKGBUILD"
build_only=1 nocheck=1 run_aur "$repo"
status=$?
grep -Fq "$(refuse_msg missing-target)" "$tmp/run.err" && fail "--build-only --nocheck should skip the check() target check"
if (( status != 0 )); then
    fail "--build-only --nocheck with a missing check() target should succeed, got $status"
fi
grep -Fq "[aur] Preparation complete." "$tmp/run.out" || fail "--build-only --nocheck should finish preparing the recipe"
grep -Fxq 'pkgver=1.0.0' "$repo/aur/PKGBUILD" || fail "--build-only --nocheck should write the PKGBUILD for v1.0.0"
grep -Fq 'make missing-target' "$repo/aur/PKGBUILD" || fail "the prepared PKGBUILD should keep check() with the missing target"
nocheck=1 run_aur "$repo" && fail "--nocheck without --build-only should still check targets"
grep -Fq "$(refuse_msg missing-target)" "$tmp/run.err" || fail "expected the missing target without --build-only"

# The check guide must match the verifier: -C is checked, command-line makefiles and rules are not.
guide="$ROOT/doc/PKGBUILD-GENERATION.md"
if [[ -f "$guide" ]]; then
    check_section="$(awk '/^### check$/ { on = 1; next } on && /^#/ { exit } on' "$guide")"
    [[ -n "$check_section" ]] || fail "doc/PKGBUILD-GENERATION.md has no ### check section"
    if command grep -Eq -- '`-C`[^.]*(is|are) not checked' <<<"$check_section"; then
        fail "doc/PKGBUILD-GENERATION.md still says make -C lines are not checked"
    fi
    command grep -Fq -- 'with `-C` or `--directory`' <<<"$check_section" ||
        fail "doc/PKGBUILD-GENERATION.md should say make -C and --directory lines are checked"
    command grep -Fq -- '(`Makefile.am`, `Makefile.in`, `configure`, `configure.ac`, `configure.in`, `CMakeLists.txt` or `*.pro`)' <<<"$check_section" ||
        fail "doc/PKGBUILD-GENERATION.md should list the files that can generate a Makefile"
    command grep -Fq -- 'on the command line with `-f`, `--file`, `--makefile`, `-E` or `--eval`' <<<"$check_section" ||
        fail "doc/PKGBUILD-GENERATION.md should list the command-line overrides that skip verification"
fi
