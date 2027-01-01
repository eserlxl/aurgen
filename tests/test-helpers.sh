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

(
    set +u
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    require bash
)
status=$?
if (( status != 0 )); then
    echo "require bash should succeed, got $status"
    exit 1
fi

(
    set +u
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    require aurgen-missing-tool-xyz
)
status=$?
if (( status == 0 )); then
    echo "require aurgen-missing-tool-xyz should fail"
    exit 1
fi

stub="$tmp/bin"
mkdir -p "$stub"
cat > "$stub/makepkg" <<'EOF'
#!/bin/bash
exit 1
EOF
chmod +x "$stub/makepkg"

(
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    export AUR_DIR="$tmp/work:dev/aur"
    mkdir -p "$AUR_DIR/src/demo" || exit 1
    git init -q "$tmp/work:dev" || exit 1
    cd "$AUR_DIR" || exit 1
    makepkg() { git -C src/demo rev-parse --show-toplevel > "$tmp/parent"; }
    SRCINFO="$AUR_DIR/.SRCINFO" PKGBUILD="$AUR_DIR/PKGBUILD" generate_srcinfo 2>"$tmp/colon.err" || :
    [[ ! -s "$tmp/parent" ]] || { echo "makepkg found the project through a colon in its path"; exit 1; }
) || exit 1

(
    set +u
    export PATH="$stub:$PATH"
    export PROJECT_ROOT="$tmp/srcinfo"
    export SRCINFO="$tmp/srcinfo/aur/.SRCINFO"
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export color_enabled=0
    mkdir -p "$PROJECT_ROOT/aur"
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    generate_srcinfo
)
status=$?
if (( status == 0 )); then
    echo "generate_srcinfo should fail when makepkg --printsrcinfo fails"
    exit 1
fi
if [[ -e "$tmp/srcinfo/aur/.SRCINFO" ]]; then
    echo "generate_srcinfo should remove partial .SRCINFO"
    exit 1
fi

(
    set +u
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export color_enabled=0
    export PKGBUILD0="$tmp/dynamic/PKGBUILD.0"
    mkdir -p "$tmp/dynamic"
    printf '%s\n' 'pkgver=$(date)' >| "$PKGBUILD0"
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    extract_pkgbuild_data
)
status=$?
if (( status == 0 )); then
    echo "extract_pkgbuild_data should fail on dynamic pkgver"
    exit 1
fi

(
    set +u
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export color_enabled=0
    export PKGBUILD0="$tmp/missing-pkgver/PKGBUILD.0"
    mkdir -p "$tmp/missing-pkgver"
    printf '%s\n' 'pkgname=example' >| "$PKGBUILD0"
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    extract_pkgbuild_data
)
status=$?
if (( status == 0 )); then
    echo "extract_pkgbuild_data should fail when pkgver is missing"
    exit 1
fi

(
    set +u
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export color_enabled=0
    export PKGBUILD0="$tmp/static/PKGBUILD.0"
    mkdir -p "$tmp/static"
    printf '%s\n' 'pkgver=1.2.3' >| "$PKGBUILD0"
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    extract_pkgbuild_data || exit 1
    [[ "$PKGVER" == "1.2.3" ]] || exit 1
)
status=$?
if (( status != 0 )); then
    echo "extract_pkgbuild_data should set PKGVER=1.2.3"
    exit 1
fi

(
    set +u
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    have_tty() { return 0; }
    answer=
    payload='a"b$(touch '"$tmp"'/pwned)'
    prompt 'msg: ' answer <<< "$payload" || exit 1
    [[ "$answer" == "$payload" ]] || exit 1
    [[ ! -e "$tmp/pwned" ]] || exit 1
    prompt 'msg: ' answer 'fallback' <<< '' || exit 1
    [[ "$answer" == 'fallback' ]] || exit 1
)
status=$?
if (( status != 0 )); then
    echo "prompt should store the answer verbatim and use the default when empty"
    exit 1
fi

okstub="$tmp/bin-ok"
mkdir -p "$okstub"
printf '#!/bin/bash\nexit 0\n' >| "$okstub/makepkg"
chmod +x "$okstub/makepkg"
pkg="$tmp/noclobber/PKGBUILD"
mkdir -p "$tmp/noclobber"
printf '%s\n' 'pkgname=demo' 'source=("https://example.com/old.tar.gz")' >| "$pkg"
printf 'stale\n' >| "$pkg.tmp"

(
    set +u
    set -o noclobber
    export PATH="$okstub:$PATH"
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    update_source_array_in_pkgbuild "$pkg" "https://example.com/new.tar.gz" || exit 1
    grep -qx 'source=("https://example.com/new.tar.gz")' "$pkg" || exit 1
)
status=$?
if (( status != 0 )); then
    echo "update_source_array_in_pkgbuild should replace source= when PKGBUILD.tmp already exists"
    exit 1
fi

pkg="$tmp/rollback/PKGBUILD"
mkdir -p "$tmp/rollback/home"
printf '%s\n' 'pkgname=demo' 'source=("https://example.com/old.tar.gz")' >| "$pkg"
printf 'unpublished edits\n' > "$pkg.backup"
cp "$pkg" "$pkg.original"
(
    set +u
    export HOME="$tmp/rollback/home"
    export PATH="$stub:$PATH"
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    update_source_array_in_pkgbuild "$pkg" "https://example.com/new.tar.gz"
)
status=$?
if (( status == 0 )); then
    echo "update_source_array_in_pkgbuild should fail when makepkg --printsrcinfo fails"
    exit 1
fi
if ! cmp -s "$pkg.original" "$pkg"; then
    echo "update_source_array_in_pkgbuild should restore the original PKGBUILD when makepkg fails"
    exit 1
fi

cmp -s "$pkg.backup" <(printf 'unpublished edits\n') || { echo "source rewrite lost PKGBUILD.backup"; exit 1; }

# A multi-line source array may close on its last element; the lines after it stay.
pkg="$tmp/lastclose/PKGBUILD"
mkdir -p "$tmp/lastclose"
printf '%s\n' 'pkgname=demo' 'source=("https://example.com/old.tar.gz"' '        "fix.patch")' "b2sums=('SKIP' 'SKIP')" '' 'package() {' '    :' '}' >| "$pkg"
(
    set +u
    export PATH="$okstub:$PATH"
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    update_source_array_in_pkgbuild "$pkg" "https://example.com/new.tar.gz" || exit 1
    grep -qx 'source=("https://example.com/new.tar.gz")' "$pkg" || exit 1
    grep -q '^package() {' "$pkg" || exit 1
    ! grep -q 'fix.patch' "$pkg" || exit 1
)
status=$?
if (( status != 0 )); then
    echo "a source array closed on its last element dropped the lines after it"
    cat "$pkg"
    exit 1
fi

# PKG_HINT associative-array fallback in hint() resolves tools (flock -> util-linux, updpkgsums -> pacman-contrib)
# as soon as lib/init.sh is sourced, even before aurgen_init or tool-mapping.sh runs.
if ! (
    set +u
    export LIB_INSTALL_DIR="$ROOT/lib"
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=local
    export color_enabled=0
    # shellcheck source=../lib/init.sh
    source "$ROOT/lib/init.sh"
    export color_enabled=0
    hint flock >"$tmp/hint-flock.out" 2>&1
    grep -F -q "sudo pacman -S util-linux" "$tmp/hint-flock.out" || exit 1
    hint updpkgsums local >"$tmp/hint-updpkg.out" 2>&1
    grep -F -q "sudo pacman -S pacman-contrib (required for local package building and testing)" "$tmp/hint-updpkg.out" || exit 2
); then
    echo "PKG_HINT associative-array lookup in hint() failed"
    cat "$tmp/hint-flock.out" "$tmp/hint-updpkg.out" 2>/dev/null || true
    exit 1
fi

for pkgver_decl in \
    'pkgver=1.2.3 # (rc)' \
    "pkgver='1.2.3' # \$(dynamic)" \
    'pkgver="1.2.3" # comment'; do
    (
        set +u
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_MODE=test
        export color_enabled=0
        export PKGBUILD0="$tmp/comment-pkgver/PKGBUILD.0"
        mkdir -p "$tmp/comment-pkgver"
        printf '%s\n' "$pkgver_decl" >| "$PKGBUILD0"
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        extract_pkgbuild_data || exit 1
        [[ "$PKGVER" == "1.2.3" ]] || exit 1
    ) || {
        echo "extract_pkgbuild_data failed on inline comment: $pkgver_decl"
        exit 1
    }
done

for bad_pkgver_decl in 'pkgver= # empty' 'pkgver="" # empty' 'pkgver=$(date) # comment'; do
    if (
        set +u
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_MODE=test
        export color_enabled=0
        export PKGBUILD0="$tmp/comment-bad/PKGBUILD.0"
        mkdir -p "$tmp/comment-bad"
        printf '%s\n' "$bad_pkgver_decl" >| "$PKGBUILD0"
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        extract_pkgbuild_data 2>/dev/null
    ); then
        echo "extract_pkgbuild_data should reject: $bad_pkgver_decl"
        exit 1
    fi
done

if ! (
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    controls=$(python3 -c 'print("".join(map(chr, range(1, 32))), end="")') || exit 1
    _aurgen_json_nullable_string "$controls" | python3 -c '
import json, sys
assert json.load(sys.stdin) == sys.argv[1]
' "$controls"
); then
    echo "JSON encoding failed to preserve control bytes"
    exit 1
fi

# Under --json a colored hint goes to stderr, so stdout stays one JSON document.
(
    set +u
    export color_enabled=1 AURGEN_JSON=1
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    hint makepkg local
    hint aurgen-missing-tool-xyz local
) >| "$tmp/hint-json.out" 2>| "$tmp/hint-json.err"
if [[ -s "$tmp/hint-json.out" ]]; then
    echo "hint wrote to stdout under AURGEN_JSON=1"
    cat "$tmp/hint-json.out"
    exit 1
fi
grep -Fq 'Hint: Install' "$tmp/hint-json.err" || { echo "hint printed nothing to stderr under AURGEN_JSON=1"; cat "$tmp/hint-json.err"; exit 1; }

# err and log print their messages literally: backslash sequences are not escapes.
literal='a\\b \c \n \t %s end'
(
    set +u
    export color_enabled=0 RED='' RESET=''
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    err "$literal"
    log "$literal"
    AURGEN_JSON=1 log "json $literal"
) >| "$tmp/literal.out" 2>| "$tmp/literal.err"
if [[ "$(<"$tmp/literal.out")" != "$literal" ]]; then
    echo "log did not print its message literally"
    cat "$tmp/literal.out"
    exit 1
fi
if [[ "$(<"$tmp/literal.err")" != "[ERROR] $literal"$'\n'"json $literal" ]]; then
    echo "err or log under AURGEN_JSON=1 did not print its message literally to stderr"
    cat "$tmp/literal.err"
    exit 1
fi
# Colors still wrap the error message.
(
    set +u
    export RED=$'\033[31m' RESET=$'\033[0m'
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    err "$literal"
) 2>| "$tmp/literal-color.err"
if [[ "$(<"$tmp/literal-color.err")" != $'\033[31m'"[ERROR] $literal"$'\033[0m' ]]; then
    echo "err did not wrap its literal message in RED and RESET"
    cat -v "$tmp/literal-color.err"
    exit 1
fi

# aurgen_read_records returns the command's records and its success without wait, whose status
# for a finished process substitution is not reliable; the wait stub fails like bash does then.
(
    set -e
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck disable=SC2329 # Called only if the helper goes back to wait.
    wait() { return 127; }
    # expect_records <what> <expected-status> <expected-record-count> <record>... -- <command>...
    expect_records() {
        local what="$1" want_status="$2" count="$3" got_status=0
        local -a want=("${@:4:count}") got=(left over)
        shift "$((3 + count))"
        aurgen_read_records got "$@" || got_status=$?
        if (( got_status != want_status )) || [[ "${got[*]@Q}" != "${want[*]@Q}" || ${#got[@]} != "$count" ]]; then
            echo "aurgen_read_records, $what: status $got_status, ${#got[@]} record(s): ${got[*]@Q}"
            exit 1
        fi
    }
    # shellcheck disable=SC2329 # Run through expect_records.
    print_then() { local status="$1"; shift; (( $# == 0 )) || printf '%s\0' "$@"; return "$status"; }
    # shellcheck disable=SC2329 # Run through expect_records.
    print_then_exit() { printf '%s\0' "$@"; exit 0; }

    expect_records "items" 0 3 'a b' '' $'new\nline' print_then 0 'a b' '' $'new\nline'
    expect_records "no output" 0 0 print_then 0
    expect_records "failure without output" 1 0 print_then 3
    expect_records "failure after items" 1 0 print_then 3 a b
    # Items equal to an end record are data, whatever the command's status.
    expect_records "end records as items" 0 4 ok failed ok ok print_then 0 ok failed ok ok
    expect_records "a last item equal to the failure record" 0 1 failed print_then 0 failed
    expect_records "failure after an item equal to the end record" 1 0 print_then 3 a ok
    expect_records "a producer that ends without an end record" 1 0 print_then_exit a b
) || exit 1
# Every library that needs the status of such a command goes through the helper.
# shellcheck disable=SC2016 # The literal text is searched for.
if grep -nF 'wait "$!"' "$ROOT"/lib/*.sh "$ROOT"/lib/modes/*.sh | grep -vF 'wait "$!" 2>/dev/null || :'; then
    echo "a library waits for a process substitution; use aurgen_read_records"
    exit 1
fi
# The functions of a generated recipe run under fakeroot. A helper that still ends while the next file test
# asks fakeroot makes it print an internal error, so each one is waited for.
if ! awk '
    waiting { if ($0 !~ /^ *wait "\$!" 2>\/dev\/null \|\| :$/) { print "not waited for: " line; bad = 1 } waiting = 0 }
    /< <\((realpath|readlink|find "\$abs_src")/ { waiting = 1; line = $0; n++ }
    END { if (n < 7) { print "only " n + 0 " helpers found"; bad = 1 } exit bad }
' "$ROOT/lib/gen-pkgbuild0.sh"; then
    echo "a generated recipe goes on while a helper is still ending"
    exit 1
fi

