#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aur-init ends with one Next: line naming the real next step: aur-deploy only
# when aur/PKGBUILD and aur/.SRCINFO exist, else aur; after a dry run, the real
# aur-init. A refused collision or a failed clone prints no Next: line.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-aur-init-next.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'chmod -R u+w "$tmp" 2>/dev/null || true; rm -rf "$tmp"' EXIT

export LC_ALL=C
export HOME="$tmp/home"
export XDG_DATA_HOME="$tmp/xdg"
export XDG_CONFIG_HOME="$tmp/config"
export XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
export AURGEN_ERROR_LOG="$tmp/err.log"
export color_enabled=0 DEBUG_LEVEL=0
mkdir -p "$HOME" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
: >| "$AURGEN_ERROR_LOG"

fail() {
    echo "FAIL: $1"
    shift
    local f
    for f in "$@"; do
        [[ -f "$f" ]] && { echo "--- $f"; cat "$f"; }
    done
    exit 1
}

# The AUR https origin resolves to local bare repositories, one per package name.
origin="$tmp/aur-origin"
mkdir -p "$origin"
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"
printf '[url "file://%s/"]\n\tinsteadOf = https://aur.archlinux.org/\n' "$origin" >| "$GIT_CONFIG_GLOBAL"
for pkg in plainpkg deploypkg-git halfpkg cfgpkg drypkg; do
    git init -q --bare "$origin/$pkg.git" || fail "cannot create the fake AUR origin for $pkg"
done

# ssh answers the AUR probe; curl and gh must never be reached.
stub="$tmp/bin"
mkdir -p "$stub"
cat > "$stub/ssh" << 'EOF'
#!/bin/bash
printf '%s\n' 'AUR help'
exit 0
EOF
for tool in curl gh; do
    printf '#!/bin/bash\necho "%s stub: network use in a test" >&2\nexit 1\n' "$tool" >| "$stub/$tool"
done
chmod +x "$stub/ssh" "$stub/curl" "$stub/gh"
export PATH="$stub:$PATH"

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/config.sh
source "$ROOT/lib/config.sh"

repo="$tmp/project"
mkdir -p "$repo/aur"
export AUR_DIR="$repo/aur" PKGBUILD="$repo/aur/PKGBUILD" SRCINFO="$repo/aur/.SRCINFO"
aur_clones="$XDG_DATA_HOME/aurgen/aur"

# run_init TAG [NAME=VALUE...]: run mode_aur_init noninteractively in a subshell
# with the given variables; stdout and stderr go to $tmp/TAG.out and $tmp/TAG.err.
run_init() {
    local tag="$1"
    shift
    (
        local assignment
        for assignment in "$@"; do
            export "${assignment?}"
        done
        # shellcheck source=../lib/modes/aur-init.sh
        source "$ROOT/lib/modes/aur-init.sh"
        SILVER="" RESET="" YELLOW="" LIB_INSTALL_DIR="$ROOT/lib" mode_aur_init </dev/null
    ) >|"$tmp/$tag.out" 2>|"$tmp/$tag.err"
}

# expect_next TAG EXPECTED: stdout holds exactly one Next: line, it is EXPECTED,
# it is the last line, and stderr holds none.
expect_next() {
    local out="$tmp/$1.out" err="$tmp/$1.err" lines
    # lib/config.sh sets -e; a zero count must reach fail, not end the test silently.
    lines="$(command grep -c '^Next:' "$out" || true)"
    [[ "$lines" == 1 ]] || fail "$1: expected one Next: line on stdout, found $lines" "$out" "$err"
    [[ "$(tail -n 1 "$out")" == "$2" ]] || fail "$1: expected last line [$2]" "$out" "$err"
    ! command grep -q 'Next:' "$err" || fail "$1: a Next: line reached stderr" "$err"
}

write_srcinfo() {
    printf 'pkgbase = %s\n\tpkgver = 1.0\n\tpkgrel = 1\n\npkgname = %s\n' "$1" "$1" >| "$SRCINFO"
}

# 1. No aur/.SRCINFO yet: the next step generates it.
rm -f "$PKGBUILD" "$SRCINFO"
run_init plain PKGNAME=plainpkg dry_run=0 || fail "aur-init without .SRCINFO failed" "$tmp/plain.out" "$tmp/plain.err"
[[ -d "$aur_clones/plainpkg/.git" ]] || fail "aur-init did not clone plainpkg" "$tmp/plain.out" "$tmp/plain.err"
expect_next plain "Next: aurgen aur"
command grep -Fq 'AUR SSH: ok' "$tmp/plain.out" || fail "aur-init no longer probes AUR SSH after the clone" "$tmp/plain.out"
! command grep -Fq "You can now use" "$tmp/plain.out" || fail "the old aur-deploy sentence is still printed" "$tmp/plain.out"

# 2. aur/PKGBUILD and a -git aur/.SRCINFO: the clone is named by pkgbase and the next step deploys.
printf 'pkgname=deploypkg-git\n' >| "$PKGBUILD"
write_srcinfo deploypkg-git
run_init deploy PKGNAME=deploypkg dry_run=0 || fail "aur-init with PKGBUILD and .SRCINFO failed" "$tmp/deploy.out" "$tmp/deploy.err"
[[ -d "$aur_clones/deploypkg-git/.git" ]] || fail "aur-init did not clone the -git pkgbase" "$tmp/deploy.out" "$tmp/deploy.err"
expect_next deploy "Next: aurgen aur-deploy"

# 3. The skip path of an existing clone names the same next step.
run_init skip PKGNAME=deploypkg dry_run=0 || fail "aur-init on an existing clone failed" "$tmp/skip.out" "$tmp/skip.err"
command grep -Fq 'Skipping initialization - repository already exists' "$tmp/skip.out" ||
    fail "aur-init did not skip the existing clone" "$tmp/skip.out" "$tmp/skip.err"
expect_next skip "Next: aurgen aur-deploy"
rm -f "$PKGBUILD"
run_init skip-nopkgbuild PKGNAME=deploypkg dry_run=0 || fail "aur-init skip without PKGBUILD failed" "$tmp/skip-nopkgbuild.out" "$tmp/skip-nopkgbuild.err"
expect_next skip-nopkgbuild "Next: aurgen aur"

# 4. .SRCINFO without PKGBUILD cannot be deployed yet.
write_srcinfo halfpkg
run_init half PKGNAME=halfpkg dry_run=0 || fail "aur-init with only .SRCINFO failed" "$tmp/half.out" "$tmp/half.err"
expect_next half "Next: aurgen aur"

# 5. A -c config file is kept, quoted, in the suggested command.
rm -f "$PKGBUILD" "$SRCINFO"
cfg="$tmp/my config.yaml"
printf 'aur_integration:\n  auto_push: false\n' >| "$cfg"
run_init cfg PKGNAME=cfgpkg dry_run=0 "AURGEN_CONFIG_FILE=$cfg" || fail "aur-init with a config file failed" "$tmp/cfg.out" "$tmp/cfg.err"
expect_next cfg "Next: aurgen -c $(printf '%q' "$cfg") aur"

# 6. A dry run clones nothing and names the real run, even when the files to deploy exist.
printf 'pkgname=drypkg\n' >| "$PKGBUILD"
write_srcinfo drypkg
run_init dry PKGNAME=drypkg dry_run=1 || fail "aur-init dry run failed" "$tmp/dry.out" "$tmp/dry.err"
[[ ! -e "$aur_clones/drypkg" ]] || fail "aur-init dry run created a clone" "$tmp/dry.out"
command grep -Fq 'Dry run: would clone' "$tmp/dry.out" || fail "aur-init dry run did not preview the clone" "$tmp/dry.out"
expect_next dry "Next: aurgen aur-init"

# 7. A refused collision with a non-git path prints no Next: line.
rm -f "$PKGBUILD" "$SRCINFO"
printf 'not a clone\n' >| "$aur_clones/collidepkg"
if run_init collide PKGNAME=collidepkg dry_run=0; then
    fail "aur-init accepted a colliding non-git path" "$tmp/collide.out" "$tmp/collide.err"
fi
command grep -Fq 'Not initialized:' "$tmp/collide.err" || fail "aur-init did not explain the refused collision" "$tmp/collide.err"
! command grep -q 'Next:' "$tmp/collide.out" "$tmp/collide.err" || fail "a refused collision printed a Next: line" "$tmp/collide.out" "$tmp/collide.err"
[[ "$(cat "$aur_clones/collidepkg")" == "not a clone" ]] || fail "a refused collision changed the colliding path"

# 8. A failed clone (no such AUR repository) prints no Next: line.
if run_init clonefail PKGNAME=missingpkg dry_run=0; then
    fail "aur-init succeeded without an AUR origin" "$tmp/clonefail.out" "$tmp/clonefail.err"
fi
command grep -Fq 'Failed to initialize AUR repository' "$tmp/clonefail.err" || fail "aur-init did not report the failed clone" "$tmp/clonefail.err"
! command grep -q 'Next:' "$tmp/clonefail.out" "$tmp/clonefail.err" || fail "a failed clone printed a Next: line" "$tmp/clonefail.out" "$tmp/clonefail.err"

echo "PASS: aur-init Next: line"
