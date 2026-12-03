#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-aur-package-name.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
unset AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only dry_run AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF AURGEN_ROLLBACK PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS
export TMPDIR="$tmp" HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"

export color_enabled=0
export DEBUG_LEVEL=0
export SILVER=""
export RESET=""
export YELLOW=""
export PKGNAME="demopkg"
export LIB_INSTALL_DIR="$ROOT/lib"
export AURGEN_ERROR_LOG="$tmp/err.log"
: > "$AURGEN_ERROR_LOG"

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/config.sh
source "$ROOT/lib/config.sh"
# shellcheck source=../lib/aur-integration.sh
source "$ROOT/lib/aur-integration.sh"

assert_name_error() {
    local diagnostic="$1"
    shift
    if "$@" >|"$tmp/bad.out" 2>|"$tmp/bad.err" || ! grep -Fq "$diagnostic" "$tmp/bad.err"; then
        echo "Expected $* to fail with '$diagnostic'"
        cat "$tmp/bad.out" "$tmp/bad.err"
        exit 1
    fi
    if [[ "$1" == aur_package_name && -s "$tmp/bad.out" ]]; then
        echo "aur_package_name printed a name on failure"
        exit 1
    fi
}

export SRCINFO="$tmp/both.SRCINFO"
printf 'pkgbase = demopkg-git\n\tpkgname = othername\n' >|"$SRCINFO"
got=$(aur_package_name) || exit 1
if [[ "$got" != "demopkg-git" ]]; then
    echo "pkgbase did not win: $got"
    exit 1
fi

export SRCINFO="$tmp/pkgname.SRCINFO"
printf '\tpkgname = +demo_pkg@2.0-1\n' >|"$SRCINFO"
got=$(aur_package_name) || exit 1
if [[ "$got" != "+demo_pkg@2.0-1" ]]; then
    echo "pkgname fallback failed: $got"
    exit 1
fi
for bad_name in .hidden -option Upper 'two words' path/component; do
    printf 'pkgname = %s\n' "$bad_name" >|"$SRCINFO"
    assert_name_error 'Invalid AUR package name' aur_package_name
done
printf 'pkgbase = \t\npkgname = demopkg\n' >|"$SRCINFO"
assert_name_error 'Invalid AUR package name' aur_package_name
printf 'pkgver = 1\n' >|"$SRCINFO"
assert_name_error '.SRCINFO has no pkgbase or pkgname' aur_package_name

export SRCINFO="$tmp/missing.SRCINFO"
got=$(aur_package_name) || exit 1
if [[ "$got" != "demopkg" ]]; then
    echo "missing .SRCINFO did not use PKGNAME: $got"
    exit 1
fi
PKGNAME=-option assert_name_error 'Invalid AUR package name' aur_package_name
SRCINFO="$tmp" assert_name_error 'Cannot read .SRCINFO' aur_package_name

export AUR_DIR="$tmp/aurdir"
mkdir -p "$AUR_DIR"
printf '%s\n' 'aur_integration:' "  aur_repo_dir: $tmp/aur" >|"$AUR_DIR/aurgen.install.yaml"
export SRCINFO="$tmp/git.SRCINFO"
printf 'pkgbase = demopkg-git\n' >|"$SRCINFO"

stub="$tmp/bin"
mkdir -p "$stub"
printf '%s\n' '#!/bin/bash' 'exit 1' >|"$stub/curl"
printf '%s\n' '#!/bin/bash' "printf '%s\n' \"\$*\" >> \"$tmp/git.log\"" 'exit 0' >|"$stub/git"
# aur-init probes AUR SSH after a successful init; the test never connects.
printf '%s\n' '#!/bin/bash' 'exit 0' >|"$stub/ssh"
chmod +x "$stub/curl" "$stub/git" "$stub/ssh"
export PATH="$stub:$PATH"

# shellcheck source=../lib/modes/aur-status.sh
source "$ROOT/lib/modes/aur-status.sh"

if ! mode_aur_status >|"$tmp/status.out" 2>|"$tmp/status.err"; then
    echo "mode_aur_status failed"
    cat "$tmp/status.out"
    cat "$tmp/status.err"
    exit 1
fi
if ! grep -F -q '=== AUR Repository Status: demopkg-git ===' "$tmp/status.out"; then
    echo "status did not name demopkg-git"
    cat "$tmp/status.out"
    exit 1
fi
if ! grep -F -q 'Checking AUR repository status for package: demopkg-git' "$tmp/status.out"; then
    echo "status log did not name demopkg-git"
    cat "$tmp/status.out"
    exit 1
fi

# mode_aur_init sources $LIB_INSTALL_DIR/aur-integration.sh, so the init_aur_repo stub goes after the real file.
stub_lib="$tmp/lib"
mkdir -p "$stub_lib"
# The library has no trailing newline; the stub needs its own line.
{ cat "$ROOT/lib/aur-integration.sh"; printf '\n'; } >|"$stub_lib/aur-integration.sh"
cat >>"$stub_lib/aur-integration.sh" <<STUB
init_aur_repo() {
    printf '%s\n' "\$1" >|"$tmp/init.arg"
    git clone "https://aur.archlinux.org/\$1.git" "\$AUR_REPO_DIR/\$1"
}
STUB
export LIB_INSTALL_DIR="$stub_lib"

# shellcheck source=../lib/modes/aur-init.sh
source "$ROOT/lib/modes/aur-init.sh"

if ! mode_aur_init >|"$tmp/init.out" 2>&1; then
    echo "mode_aur_init failed"
    cat "$tmp/init.out"
    exit 1
fi
if [[ "$(cat "$tmp/init.arg" 2>/dev/null)" != "demopkg-git" ]]; then
    echo "aur-init did not clone demopkg-git: $(cat "$tmp/init.arg" 2>/dev/null)"
    cat "$tmp/init.out"
    exit 1
fi

# dry-run with an existing clone and reinit answer y must not delete or clone.
clone="$tmp/aur/demopkg-git"
mkdir -p "$clone/.git"
printf 'keep\n' >|"$clone/marker"
rm -f "$tmp/init.arg" "$tmp/git.log"
export dry_run=1
(
    prompt() { printf -v "$2" '%s' y; }
    mode_aur_init >|"$tmp/dry.out" 2>&1
) || exit 1
if [[ ! -f "$clone/marker" || "$(cat "$clone/marker")" != "keep" ]]; then
    echo "dry-run removed the existing clone"
    exit 1
fi
if [[ -f "$tmp/init.arg" || -f "$tmp/git.log" ]]; then
    echo "dry-run called git clone"
    cat "$tmp/init.arg" 2>/dev/null || true
    cat "$tmp/git.log" 2>/dev/null || true
    exit 1
fi
if ! grep -F -q "[aur-init] Dry run: would remove $clone" "$tmp/dry.out"; then
    echo "dry-run did not report the removal"
    cat "$tmp/dry.out"
    exit 1
fi
if ! grep -F -q "[aur-init] Dry run: would clone https://aur.archlinux.org/demopkg-git.git into $clone and set the push URL to ssh://aur@aur.archlinux.org/demopkg-git.git" "$tmp/dry.out"; then
    echo "dry-run did not report the clone"
    cat "$tmp/dry.out"
    exit 1
fi

# shellcheck source=../lib/modes/aur-deploy.sh
source "$ROOT/lib/modes/aur-deploy.sh"

# Simulate generation holding the published lock between removing and writing .SRCINFO.
export SRCINFO="$AUR_DIR/.SRCINFO"
unset OUT_DIR PKGBUILD _AURGEN_LOCK_FD
cat >>"$stub_lib/aur-integration.sh" <<'STUB'
_aur_rollback_repo() {
    if flock -n "$AUR_DIR/.aurgen.lock" true || flock -n "$AUR_REPO_DIR/.aurgen-locks/$1" true; then
        echo "Rollback reached $1 without holding both locks" >&2
        return 1
    fi
    printf '%s\n' "$1" >|"$tmp/rollback.arg"
}
STUB
exec {generation_fd}>>"$AUR_DIR/.aurgen.lock"
flock -n "$generation_fd" || exit 1
for dry_run in 0 1; do
    AURGEN_ROLLBACK=1 assert_name_error 'Another process is already updating PKGBUILD' mode_aur_deploy
done
printf 'pkgbase = demopkg-git\n' >|"$SRCINFO"
exec {generation_fd}>&-
export dry_run=0
AURGEN_ROLLBACK=1 mode_aur_deploy || exit 1
if [[ "$(<"$tmp/rollback.arg")" != demopkg-git ]]; then
    echo "Direct rollback selected the wrong clone after generation"
    exit 1
fi

# A bad pkgbase takes precedence over both the valid pkgname and PKGNAME.
export SRCINFO="$tmp/traversal.SRCINFO"
export PKGBUILD="$tmp/PKGBUILD"
: > "$PKGBUILD"
printf 'pkgbase = ../victim\npkgname = demopkg\n' >|"$SRCINFO"
mkdir -p "$tmp/victim"
printf 'safe\n' >|"$tmp/victim/keep"
cat >>"$stub_lib/aur-integration.sh" <<'STUB'
check_aur_repo_exists() { echo "lookup $1" >> "$tmp/clone.calls"; return 1; }
rollback_aur_repo() { echo "rollback $1" >> "$tmp/clone.calls"; return 1; }
deploy_to_aur() {
    echo "deploy $1" >> "$tmp/clone.calls"
    cmp -s "$2" "$tmp/generated.SRCINFO"
}
STUB
# shellcheck source=../lib/modes/aur.sh
source "$ROOT/lib/modes/aur.sh"
printf 'pkgbase = Bad\n' >|"$tmp/generated.SRCINFO"
makepkg() { cat "$tmp/generated.SRCINFO"; }

for mode in mode_aur_init mode_aur_status mode_aur_deploy mode_aur_push; do
    assert_name_error 'Invalid AUR package name: ../victim' "$mode"
done
AURGEN_JSON=1 assert_name_error 'Invalid AUR package name: ../victim' mode_aur_status
AURGEN_ROLLBACK=1 assert_name_error 'Invalid AUR package name: ../victim' mode_aur_deploy

exec {lock_fd}</dev/null
aur_clone=""
out="$AUR_DIR" assert_name_error 'Invalid AUR package name: ../victim' _aur_resolve_published_version
if [[ -n "$aur_clone" || -e "/dev/fd/$lock_fd" ]]; then
    echo "Published version lookup selected a clone or kept its lock after a bad name"
    exit 1
fi

# A previous preparation can leave an empty .SRCINFO. Only version lookup uses PKGNAME here.
: >| "$SRCINFO"
assert_name_error '.SRCINFO has no pkgbase or pkgname' mode_aur_push
exec {lock_fd}</dev/null
if ! dry_run=1 out="$AUR_DIR" _aur_resolve_published_version >/dev/null || [[ "$aur_clone" != "$tmp/aur/demopkg" ]]; then
    echo "Published version lookup did not use PKGNAME with an empty .SRCINFO"
    exit 1
fi
PKGNAME=-option out="$AUR_DIR" assert_name_error 'Invalid AUR package name: -option' _aur_resolve_published_version

# Both the deployment and its dry-run preview must check the regenerated name.
for dry_run in 0 1; do
    printf 'pkgbase = demopkg\n' >|"$SRCINFO"
    assert_name_error 'Invalid AUR package name: Bad' mode_aur_deploy
    if [[ "$(<"$SRCINFO")" != 'pkgbase = demopkg' ]]; then
        echo "Invalid regenerated name replaced the current .SRCINFO"
        exit 1
    fi
done

dry_run=0
printf 'pkgver = 2\npkgrel = 1\n' >|"$tmp/generated.SRCINFO"
printf 'pkgbase = \t\npkgname = demopkg\n' >|"$SRCINFO"
assert_name_error 'Invalid AUR package name' mode_aur_deploy

printf 'pkgver = 1\npkgrel = 3\n' >|"$SRCINFO"
cp -- "$SRCINFO" "$tmp/previous.SRCINFO"
assert_name_error '.SRCINFO has no pkgbase or pkgname' mode_aur_deploy
makepkg() { printf 'pkgbase = partial\n'; return 1; }
assert_name_error 'Could not regenerate .SRCINFO' mode_aur_deploy
if ! cmp -s "$SRCINFO" "$tmp/previous.SRCINFO"; then
    echo "Failed regeneration replaced the version-only .SRCINFO"
    exit 1
fi
if [[ ! -f "$tmp/victim/keep" || "$(cat "$tmp/victim/keep")" != "safe" ]]; then
    echo "traversal name touched the sibling directory"
    exit 1
fi
if [[ -f "$tmp/clone.calls" || -f "$tmp/git.log" ]]; then
    echo "Invalid package metadata reached a clone operation"
    cat "$tmp/clone.calls" "$tmp/git.log" 2>/dev/null || true
    exit 1
fi

# The CLI keeps the published path read-only while makepkg prints the replacement.
readonly SRCINFO
printf '%s\n' 'pkgname=demopkg-git' 'pkgver=2' 'pkgrel=1' "arch=('any')" 'package() { :; }' >|"$PKGBUILD"
printf 'pkgbase = demopkg-git\npkgver = 2\npkgrel = 1\npkgname = demopkg-git\n' >|"$tmp/generated.SRCINFO"
makepkg() {
    cat "$tmp/generated.SRCINFO"
    cmp -s "$SRCINFO" "$tmp/previous.SRCINFO"
}
for previous in '' $'pkgver = 1\npkgrel = 3\n'; do
    printf '%s' "$previous" >|"$SRCINFO"
    cp -- "$SRCINFO" "$tmp/previous.SRCINFO"
    : >|"$tmp/clone.calls"
    if ! mode_aur_deploy >|"$tmp/deploy.out" 2>&1 \
        || [[ "$(<"$tmp/clone.calls")" != 'deploy demopkg-git' ]] \
        || ! cmp -s "$SRCINFO" "$tmp/generated.SRCINFO"; then
        echo "Deploy did not publish the regenerated metadata over an incomplete .SRCINFO"
        cat "$tmp/deploy.out"
        exit 1
    fi
done
