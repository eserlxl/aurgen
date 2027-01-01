#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -euo pipefail
set -o noclobber

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-chroot.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home"
export XDG_CONFIG_HOME="$tmp/config"
export XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
export AURGEN_LOG="$tmp/aurgen.log"
export AURGEN_ERROR_LOG="$tmp/aurgen-error.log"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"

fail() {
    echo "$1" >&2
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub" "$tmp/chroot dir/root" "$tmp/PKGDEST dir"
printf '#!/bin/bash\nexit 1\n' >| "$stub/gh"
chmod +x "$stub/gh"
export PATH="$stub:$PATH"

export AURGEN_CHROOT_DIR="$tmp/chroot dir"
export CHROOT_TRACE="$tmp/chroot-args"
export MAKEPKG_TRACE="$tmp/makepkg-args"
export NAMCAP_TRACE="$tmp/namcap-args"
export PACMAN_TRACE="$tmp/pacman-args"
export PKGDEST="$tmp/PKGDEST dir"
export BUILT="$PKGDEST/demo-1.0-1-any.pkg.tar.zst"
export SPLIT="$PKGDEST/demo-docs-1.0-1-any.pkg.tar.zst"
export PKGNAME=demo
export color_enabled=0
export dry_run=0 build_only=0
export DEBUG_LEVEL=0
: >| "$AURGEN_LOG"
: >| "$AURGEN_ERROR_LOG"
unset RELEASE AURGEN_LIB_DIR TEST_LOG_FILE TEST_ERRORS BUILD_STATUS LIST_STATUS OMIT_SPLIT NAMCAP_LEVEL AURGEN_MAKEPKG_FLAGS AURGEN_CONFIG_FILE AURGEN_JSON nocheck AURGEN_NOCHECK MAKEPKG_CONF

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
init_error_trap

cat >| "$stub/makechrootpkg" <<'EOF'
#!/bin/bash
printf '<%s>\n' "$@" >> "$CHROOT_TRACE"
if (( ${BUILD_STATUS:-0} )); then
    exit "$BUILD_STATUS"
fi
printf 'pkg\n' >| "$BUILT"
if [[ ${OMIT_SPLIT:-0} != 1 ]]; then
    printf 'pkg\n' >| "$SPLIT"
fi
EOF
cat >| "$stub/makepkg" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$MAKEPKG_TRACE"
case "$1" in
    --packagelist)
        if (( ${LIST_STATUS:-0} )); then
            exit "$LIST_STATUS"
        fi
        printf '%s\n' "$BUILT" "$SPLIT"
        ;;
    --printsrcinfo)
        [[ " $* " == *' -pPKGBUILD-local '* ]] || exit 99
        printf 'pkgbase = chroot-base\npkgname = demo\n'
        ;;
    -sf|-sif)
        printf 'pkg\n' >| "$BUILT"
        if [[ ${OMIT_SPLIT:-0} != 1 ]]; then
            printf 'pkg\n' >| "$SPLIT"
        fi
        ;;
    -i) ;;
    *) exit 99 ;;
esac
EOF
cat >| "$stub/namcap" <<'EOF'
#!/bin/bash
printf '%s\n' "$1" >> "$NAMCAP_TRACE"
printf '%s %s: stub finding\n' "$1" "${NAMCAP_LEVEL:-W}"
EOF
cat >| "$stub/pacman" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$PACMAN_TRACE"
exit 99
EOF
chmod +x "$stub/makechrootpkg" "$stub/makepkg" "$stub/namcap" "$stub/pacman"

reset_trace() {
    : >| "$CHROOT_TRACE"
    : >| "$MAKEPKG_TRACE"
    : >| "$NAMCAP_TRACE"
    : >| "$PACMAN_TRACE"
}

run_local() {
    (
        # Only stubs are reachable, including when an optional tool is absent.
        export PATH="$stub"
        install_pkg local
    ) >| "$tmp/out" 2>| "$tmp/err"
}

cd "$tmp"
reset_trace
run_local || fail "chroot build failed"
[[ "$(cat "$CHROOT_TRACE")" == "<-c>"$'\n'"<-r>"$'\n'"<$AURGEN_CHROOT_DIR>" ]] || fail "chroot path must be one argument"
[[ "$(cat "$MAKEPKG_TRACE")" == '--packagelist' ]] || fail "chroot mode must only list packages on the host"
[[ "$(cat "$NAMCAP_TRACE")" == "$BUILT"$'\n'"$SPLIT" ]] || fail "namcap must check the listed packages"
[[ ! -s "$PACMAN_TRACE" ]] || fail "chroot mode must not install with pacman"

reset_trace
status=0
BUILD_STATUS=23 run_local || status=$?
[[ "$status" == 23 ]] || fail "chroot build status must propagate"
[[ ! -s "$MAKEPKG_TRACE" && ! -s "$NAMCAP_TRACE" && ! -s "$PACMAN_TRACE" ]] || fail "failed build must stop before host commands"

reset_trace
if AURGEN_CHROOT_DIR="$tmp/missing" run_local; then
    fail "missing root must be refused"
fi
grep -F 'Chroot root directory missing' "$tmp/err" >/dev/null || fail "missing root error not shown"
[[ ! -s "$CHROOT_TRACE" && ! -s "$MAKEPKG_TRACE" && ! -s "$PACMAN_TRACE" ]] || fail "missing root must not build or install"

mv "$stub/makechrootpkg" "$tmp/makechrootpkg"
reset_trace
if run_local; then
    fail "missing makechrootpkg must be refused"
fi
grep -F 'makechrootpkg is required' "$tmp/err" >/dev/null || fail "missing tool error not shown"
[[ ! -s "$MAKEPKG_TRACE" && ! -s "$NAMCAP_TRACE" && ! -s "$PACMAN_TRACE" ]] || fail "missing tool must not fall back to host build"

reset_trace
AURGEN_CHROOT_DIR="$tmp/missing" dry_run=1 run_local || fail "dry run must skip chroot validation"
[[ ! -s "$CHROOT_TRACE" && ! -s "$MAKEPKG_TRACE" && ! -s "$NAMCAP_TRACE" && ! -s "$PACMAN_TRACE" ]] || fail "dry run must skip all commands"
mv "$tmp/makechrootpkg" "$stub/makechrootpkg"

reset_trace
if NAMCAP_LEVEL=E run_local; then
    fail "namcap errors must fail chroot mode"
fi
[[ "$(cat "$MAKEPKG_TRACE")" == '--packagelist' && ! -s "$PACMAN_TRACE" ]] || fail "namcap errors must not install"

reset_trace
if LIST_STATUS=17 run_local; then
    fail "package listing failure must fail chroot mode"
fi
grep -F 'makepkg --packagelist failed' "$tmp/err" >/dev/null || fail "package listing error not shown"
[[ ! -s "$NAMCAP_TRACE" && ! -s "$PACMAN_TRACE" ]] || fail "failed listing must stop before checks or install"

mv "$stub/namcap" "$tmp/namcap"
reset_trace
LIST_STATUS=17 run_local || fail "plain chroot build without namcap failed"
[[ "$(cat "$CHROOT_TRACE")" == "<-c>"$'\n'"<-r>"$'\n'"<$AURGEN_CHROOT_DIR>" ]] || fail "plain chroot without namcap must run makechrootpkg"
[[ ! -s "$MAKEPKG_TRACE" && ! -s "$NAMCAP_TRACE" && ! -s "$PACMAN_TRACE" ]] || fail "plain chroot without namcap must not list host packages or install"
grep -Fq -- 'Next: aurgen aur' "$tmp/out" || fail "plain chroot without namcap must print next command"

reset_trace
SPLIT="${BUILT%/*}/chroot-base-debug-1.0-1-any.pkg.tar.zst" OMIT_SPLIT=1 \
    build_only=1 AURGEN_MAKEPKG_FLAGS=-pPKGBUILD-local run_local || fail "build-only chroot without debug symbols failed"
[[ -s "$CHROOT_TRACE" && "$(cat "$MAKEPKG_TRACE")" == $'--packagelist -pPKGBUILD-local\n--printsrcinfo -pPKGBUILD-local' && ! -s "$PACMAN_TRACE" ]] || fail "build-only chroot without namcap must check outputs from the selected PKGBUILD"

reset_trace
if build_only=1 OMIT_SPLIT=1 run_local; then
    fail "chroot build-only accepted a stale split package without namcap"
fi
grep -Fq -- "$SPLIT" "$tmp/err" || fail "stale chroot build-only split package was not named"
[[ ! -s "$NAMCAP_TRACE" && ! -s "$PACMAN_TRACE" ]] || fail "stale chroot build-only split must stop before checks or install"

rm -f "$SPLIT"
if build_only=1 OMIT_SPLIT=1 run_local; then
    fail "chroot build-only accepted a missing split package without namcap"
fi
grep -Fq -- "$SPLIT" "$tmp/err" || fail "missing chroot split package was not named"

reset_trace
unset AURGEN_CHROOT_DIR
run_local || fail "host build without namcap failed"
[[ ! -s "$CHROOT_TRACE" && "$(cat "$MAKEPKG_TRACE")" == '-sif -C' ]] || fail "unset chroot must keep makepkg -sif"

mv "$tmp/namcap" "$stub/namcap"
reset_trace
run_local || fail "host build with namcap failed"
[[ ! -s "$CHROOT_TRACE" && "$(cat "$MAKEPKG_TRACE")" == $'-sf -C\n--packagelist\n-i' ]] || fail "unset chroot must keep build, check, install"

reset_trace
AURGEN_CHROOT_DIR='' run_local || fail "empty chroot must use host build"
[[ ! -s "$CHROOT_TRACE" && "$(cat "$MAKEPKG_TRACE")" == $'-sf -C\n--packagelist\n-i' ]] || fail "empty chroot must keep host behavior"

for reuse in -de --noextract -R --repackage; do
    reset_trace
    AURGEN_MAKEPKG_FLAGS="$reuse" run_local || fail "host build with $reuse failed"
    [[ "$(cat "$MAKEPKG_TRACE")" == "-sf $reuse"$'\n--packagelist\n-i' ]] || fail "$reuse must keep the existing sources"
done

# Same-version split left in PKGDEST must fail host build before namcap or install.
reset_trace
if OMIT_SPLIT=1 run_local; then
    fail "host build accepted a stale split package"
fi
grep -Fq -- "$SPLIT" "$tmp/err" || fail "stale host split package was not named"
[[ "$(cat "$MAKEPKG_TRACE")" == $'-sf -C\n--packagelist' ]] || fail "stale host split must stop before makepkg -i"
[[ ! -s "$NAMCAP_TRACE" && ! -s "$PACMAN_TRACE" ]] || fail "stale host split must stop before namcap or install"

reset_trace
run_local || fail "host rebuild of both packages failed"
[[ "$(cat "$MAKEPKG_TRACE")" == $'-sf -C\n--packagelist\n-i' ]] || fail "host rebuild must check and install"
[[ "$(cat "$NAMCAP_TRACE")" == "$BUILT"$'\n'"$SPLIT" ]] || fail "host rebuild must check both packages"

# Same-version split left in PKGDEST must fail chroot build before namcap.
export AURGEN_CHROOT_DIR="$tmp/chroot dir"
reset_trace
if OMIT_SPLIT=1 run_local; then
    fail "chroot build accepted a stale split package"
fi
grep -Fq -- "$SPLIT" "$tmp/err" || fail "stale chroot split package was not named"
[[ "$(cat "$MAKEPKG_TRACE")" == '--packagelist' ]] || fail "stale chroot split must only list packages once"
[[ ! -s "$NAMCAP_TRACE" && ! -s "$PACMAN_TRACE" ]] || fail "stale chroot split must stop before namcap or install"

reset_trace
run_local || fail "chroot rebuild of both packages failed"
[[ "$(cat "$NAMCAP_TRACE")" == "$BUILT"$'\n'"$SPLIT" ]] || fail "chroot rebuild must check both packages"
[[ ! -s "$PACMAN_TRACE" ]] || fail "chroot rebuild must not install with pacman"

# --nocheck and AURGEN_MAKEPKG_FLAGS forwarding + validation
reset_trace
nocheck=1 AURGEN_MAKEPKG_FLAGS="--cleanbuild --noconfirm" run_local || fail "chroot with --nocheck and flags failed"
[[ "$(cat "$CHROOT_TRACE")" == $'<-c>\n<-r>\n<'"$AURGEN_CHROOT_DIR"$'>\n<-->\n<--nocheck>\n<--cleanbuild>\n<--noconfirm>' ]] || fail "chroot flags mismatch: $(cat "$CHROOT_TRACE")"

reset_trace
nocheck=1 AURGEN_MAKEPKG_FLAGS="--nodeps --check --chec" run_local || fail "conflicting makepkg flags failed"
[[ "$(cat "$CHROOT_TRACE")" == $'<-c>\n<-r>\n<'"$AURGEN_CHROOT_DIR"$'>\n<-->\n<--nocheck>\n<--nodeps>' ]] || fail "environment overrode --nocheck"

reset_trace
nocheck=1 AURGEN_MAKEPKG_FLAGS="--nocheck --skipinteg --skipinteg" run_local || fail "chroot flag deduplication failed"
[[ "$(cat "$CHROOT_TRACE")" == $'<-c>\n<-r>\n<'"$AURGEN_CHROOT_DIR"$'>\n<-->\n<--nocheck>\n<--skipinteg>' ]] || fail "duplicate flags not deduplicated: $(cat "$CHROOT_TRACE")"

unset AURGEN_CHROOT_DIR
mv "$stub/namcap" "$tmp/namcap"
reset_trace
nocheck=1 AURGEN_MAKEPKG_FLAGS="--noconfirm --holdver" run_local || fail "host makepkg -sif with flags failed"
[[ ! -s "$CHROOT_TRACE" && "$(cat "$MAKEPKG_TRACE")" == '-sif --nocheck --noconfirm --holdver -C' ]] || fail "host -sif flags mismatch: $(cat "$MAKEPKG_TRACE")"

mv "$tmp/namcap" "$stub/namcap"
reset_trace
nocheck=1 AURGEN_MAKEPKG_FLAGS="--cleanbuild --noconfirm" run_local || fail "host makepkg -sf/-i with flags failed"
[[ "$(cat "$MAKEPKG_TRACE")" == $'-sf --nocheck --cleanbuild --noconfirm\n--packagelist\n-i --noconfirm' ]] || fail "host -sf/-i flags mismatch: $(cat "$MAKEPKG_TRACE")"

reset_trace
build_only=1 nocheck=1 AURGEN_MAKEPKG_FLAGS="--noconfirm -pPKGBUILD-local" run_local || fail "build-only host with flags failed"
[[ "$(cat "$MAKEPKG_TRACE")" == $'-sf --nocheck --noconfirm -pPKGBUILD-local -C\n--packagelist --nocheck --noconfirm -pPKGBUILD-local' ]] || fail "build-only must use the same flags to build and list packages: $(cat "$MAKEPKG_TRACE")"

reset_trace
AURGEN_MAKEPKG_FLAGS="--cleanbuild" run_local || fail "host without --noconfirm failed"
[[ "$(cat "$MAKEPKG_TRACE")" == $'-sf --cleanbuild\n--packagelist\n-i' ]] || fail "makepkg -i must only receive --noconfirm: $(cat "$MAKEPKG_TRACE")"

reset_trace
AURGEN_MAKEPKG_FLAGS="   " run_local || fail "whitespace-only AURGEN_MAKEPKG_FLAGS failed"
[[ "$(cat "$MAKEPKG_TRACE")" == $'-sf -C\n--packagelist\n-i' ]] || fail "whitespace-only AURGEN_MAKEPKG_FLAGS altered args: $(cat "$MAKEPKG_TRACE")"

# A relative chroot is resolved from the project root before aur/ is entered.
rel_repo="$tmp/rel-project"
rel_stub="$tmp/rel-bin"
rel_trace="$tmp/rel-chroot-args"
rel_built="$tmp/rel-built.pkg.tar.zst"
mkdir -p "$rel_repo/chroot/root" "$rel_stub"
git -C "$rel_repo" init -q -b main
git -C "$rel_repo" config user.email "t@example.com"
git -C "$rel_repo" config user.name "t"
git -C "$rel_repo" config commit.gpgsign false
printf 'payload\n' >| "$rel_repo/payload.txt"
mkdir -p "$rel_repo/aur"
printf '%s\n' 'package:' '  name: demo' '  description: relative chroot' '  license: GPL-3.0-or-later' '  check: false' >| "$rel_repo/aur/aurgen.install.yaml"
git -C "$rel_repo" add payload.txt aur/aurgen.install.yaml
git -C "$rel_repo" commit -q -m init
git -C "$rel_repo" remote add origin "https://github.com/example/demo.git"
cat >| "$rel_stub/makechrootpkg" <<'EOF'
#!/bin/bash
printf '<%s>\n' "$@" >> "$REL_CHROOT_TRACE"
printf 'pkg\n' >| "$REL_BUILT"
EOF
cat >| "$rel_stub/makepkg" <<'EOF'
#!/bin/bash
case "$1" in
    --printsrcinfo) printf 'pkgbase = demo\n\tpkgver = 1.0.0\n\tpkgrel = 1\n' ;;
    --packagelist) printf '%s\n' "$REL_BUILT" ;;
    *) exit 99 ;;
esac
EOF
cat >| "$rel_stub/namcap" <<'EOF'
#!/bin/bash
exit 0
EOF
printf '#!/bin/bash\nexit 0\n' >| "$rel_stub/updpkgsums"
printf '#!/bin/bash\nexit 0\n' >| "$rel_stub/curl"
printf '#!/bin/bash\nexit 1\n' >| "$rel_stub/gh"
chmod +x "$rel_stub/makechrootpkg" "$rel_stub/makepkg" "$rel_stub/namcap" "$rel_stub/updpkgsums" "$rel_stub/curl" "$rel_stub/gh"
: >| "$rel_trace"
rel_root="$(cd "$rel_repo" && realpath -m -- ./chroot)"
if ! (
    cd "$rel_repo" || exit 1
    export XDG_STATE_HOME="$tmp/rel-state" REL_CHROOT_TRACE="$rel_trace" REL_BUILT="$rel_built"
    mkdir -p "$XDG_STATE_HOME"
    PATH="$rel_stub:$PATH" AURGEN_CHROOT_DIR=./chroot "$ROOT/bin/aurgen" -n local
) >| "$tmp/rel.out" 2>| "$tmp/rel.err"; then
    cat "$tmp/rel.err" >&2
    fail "relative AURGEN_CHROOT_DIR local build failed"
fi
[[ "$(cat "$rel_trace")" == $'<-c>\n<-r>\n<'"$rel_root"'>' ]] || fail "relative chroot was not anchored at the project root: $(cat "$rel_trace")"

for bad_flags in 'badtoken' '--clean;rm' '--foo=bar' '--' '-' $'--nocheck\n--holdver' ' --skipinteg ../evil'; do
    reset_trace
    if AURGEN_MAKEPKG_FLAGS="$bad_flags" run_local; then
        fail "malformed AURGEN_MAKEPKG_FLAGS unexpectedly succeeded: $bad_flags"
    fi
    grep -F 'Invalid AURGEN_MAKEPKG_FLAGS' "$tmp/err" >/dev/null || fail "malformed AURGEN_MAKEPKG_FLAGS error missing for: $bad_flags"
    [[ ! -s "$CHROOT_TRACE" && ! -s "$MAKEPKG_TRACE" && ! -s "$NAMCAP_TRACE" && ! -s "$PACMAN_TRACE" ]] || fail "malformed flags ran commands before failing: $bad_flags"
done
