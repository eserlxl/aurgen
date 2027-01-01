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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-namcap-pkg.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

fail() {
    echo "$1"
    exit 1
}

stub="$tmp/bin"
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
mkdir -p "$stub" "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
trace="$tmp/makepkg-args"

export PATH="$stub:$PATH"
export AURGEN_ERROR_LOG="$tmp/err.log"
export AURGEN_LOG="$tmp/out.log"
export color_enabled=0
export DEBUG_LEVEL=0
export PKGNAME=demo
export dry_run=0 build_only=0
unset TEST_LOG_FILE TEST_ERRORS MAKEPKG_CONF EMIT_PACKAGES
: > "$AURGEN_ERROR_LOG"
: > "$AURGEN_LOG"
: > "$trace"
pkgdest="$tmp/PKGDEST dir"
mkdir -p "$pkgdest"
export PKGDEST="$pkgdest"
built="$pkgdest/${PKGNAME}-1.0-1-any.pkg.tar.zst"
stale="$tmp/${PKGNAME}-0.9-1-any.pkg.tar.zst"
printf 'old\n' > "$stale"
debug_pkg="$pkgdest/demo-suite-debug-1.0-1-any.pkg.tar.zst"
export PACKAGE_LIST="$built"
export PACKAGE_SRCINFO=$'pkgbase = demo-suite\npkgname = demo'
: > "$tmp/namcap-args"

# shellcheck source=../lib/colors.sh
source "$ROOT/lib/colors.sh"
export color_enabled=0
init_colors
# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"

cat > "$stub/makepkg" <<EOF
#!/bin/bash
printf '%s\\n' "\$*" >> "$trace"
if [[ "\$1" == "-sf" ]]; then
    if [[ -n "\${EMIT_PACKAGES:-}" ]]; then
        while IFS= read -r _pkg; do
            [[ -n "\$_pkg" ]] || continue
            printf 'pkg\\n' > "\$_pkg"
        done <<< "\$EMIT_PACKAGES"
    else
        printf 'pkg\\n' > "$built"
    fi
elif [[ "\$1" == "--packagelist" ]]; then
    printf '%s\\n' "\$PACKAGE_LIST"
elif [[ "\$1" == "--printsrcinfo" ]]; then
    printf '%s\\n' "\$PACKAGE_SRCINFO"
fi
exit 0
EOF
chmod +x "$stub/makepkg"

cat > "$stub/namcap" <<EOF
#!/bin/bash
printf '%s\\n' "\$1" >> "$tmp/namcap-args"
printf '%s\\n' "\$1 E: missing dependency"
exit 1
EOF
chmod +x "$stub/namcap"

cd "$tmp" || exit 1
if install_pkg local >"$tmp/e.out" 2>"$tmp/e.err"; then
    fail "E: finding should stop local install"
fi
grep -Fx -- '-sf -C' "$trace" >/dev/null || fail "E: case should build with makepkg -sf"
if grep -Fx -- '-i' "$trace" >/dev/null; then
    fail "E: finding should stop before makepkg -i"
fi
grep -F ' E: ' "$tmp/e.err" >/dev/null || fail "E: line was not printed"
[[ "$(cat "$tmp/namcap-args")" == "$built" ]] || fail "E: namcap should see only the listed package"

: >| "$trace"
: >| "$tmp/namcap-args"
rm -f "$built"
if build_only=1 install_pkg local >|"$tmp/build-e.out" 2>|"$tmp/build-e.err"; then
    fail "E: finding should fail build-only"
fi
[[ "$(cat "$trace")" == $'-sf -C\n--packagelist' ]] || fail "build-only E: case should build and list without installing"
[[ "$(cat "$tmp/namcap-args")" == "$built" ]] || fail "build-only E: case should check only the listed package"
grep -F ' E: ' "$tmp/build-e.err" >/dev/null || fail "build-only E: line was not printed"
grep -Fq 'belongs in depends (package.depends in aur/aurgen.install.yaml)' "$tmp/build-e.err" || fail "no hint for a missing dependency"

cat > "$stub/namcap" <<EOF
#!/bin/bash
printf '%s\\n' "\$1" >> "$tmp/namcap-args"
printf '%s\\n' "\$1 W: extra file"
exit 0
EOF
chmod +x "$stub/namcap"
: > "$trace"
: > "$tmp/namcap-args"
rm -f "$built"

# The split base differs from the built package and has no debug symbols.
PACKAGE_LIST="$built"$'\n'"$debug_pkg"
if ! install_pkg local >"$tmp/w.out" 2>"$tmp/w.err"; then
    fail "W: findings and an unbuilt debug package should still allow install"
fi
[[ "$(cat "$trace")" == $'-sf -C\n--packagelist\n--printsrcinfo\n-i' ]] || fail "W: case should build, list, then install"
[[ "$(cat "$tmp/namcap-args")" == "$built" ]] || fail "namcap should see only the built package"
grep -F ' W: ' "$tmp/w.out" >/dev/null || fail "W: line was not shown"
if grep -F ' E: ' "$tmp/w.out" "$tmp/w.err" >/dev/null; then
    fail "W-only namcap output should not report an error"
fi

: >| "$trace"
: >| "$tmp/namcap-args"
rm -f "$built"
if ! build_only=1 install_pkg local >|"$tmp/build-w.out" 2>|"$tmp/build-w.err"; then
    fail "W: findings should allow build-only to succeed"
fi
[[ "$(cat "$trace")" == $'-sf -C\n--packagelist\n--printsrcinfo' ]] || fail "build-only should build and list without installing"
[[ "$(cat "$tmp/namcap-args")" == "$built" ]] || fail "build-only should check only the built package"
grep -F ' W: ' "$tmp/build-w.out" >/dev/null || fail "build-only W: line was not shown"

: >| "$tmp/namcap-args"
EMIT_PACKAGES="$PACKAGE_LIST" build_only=1 install_pkg local >|"$tmp/debug.out" 2>|"$tmp/debug.err" || fail "built debug package failed"
[[ "$(cat "$tmp/namcap-args")" == "$built" ]] || fail "namcap checked the debug package makepkg adds"
# A split package the recipe itself names <pkgbase>-debug is checked like any other.
: >| "$tmp/namcap-args"
rm -f "$built" "$debug_pkg"
EMIT_PACKAGES="$PACKAGE_LIST" PACKAGE_SRCINFO="$PACKAGE_SRCINFO"$'\n'"pkgname = demo-suite-debug" \
    build_only=1 install_pkg local >|"$tmp/debug.out" 2>|"$tmp/debug.err" || fail "explicit debug split package failed"
[[ "$(cat "$tmp/namcap-args")" == "$PACKAGE_LIST" ]] || fail "namcap skipped a split package the recipe names"
rm -f "$debug_pkg"
PACKAGE_LIST="$built"

for name in demo-docs demo-debug demo-suite-debug-tools demo-suite-debug; do
    split="$pkgdest/$name-1.0-1-any.pkg.tar.zst"
    if PACKAGE_LIST="$built"$'\n'"$split" PACKAGE_SRCINFO="$PACKAGE_SRCINFO"$'\n'"pkgname = $name" \
        build_only=1 install_pkg local >|"$tmp/partial.out" 2>|"$tmp/partial.err"; then
        fail "build-only accepted a missing split package: $name"
    fi
    grep -Fq -- "Missing expected package file: $split" "$tmp/partial.err" || fail "missing split package was not named"
done

# A same-version split left in PKGDEST must fail before namcap or installation
# when the current build emits only the main package, and succeed once rebuilt.
split="$pkgdest/demo-docs-1.0-1-any.pkg.tar.zst"
printf 'old-main\n' > "$built"
printf 'old-split\n' > "$split"
: >| "$trace"
: >| "$tmp/namcap-args"
if PACKAGE_LIST="$built"$'\n'"$split" PACKAGE_SRCINFO="$PACKAGE_SRCINFO"$'\n'"pkgname = demo-docs" \
    install_pkg local >|"$tmp/stale-host.out" 2>|"$tmp/stale-host.err"; then
    fail "host install accepted a stale same-version split package"
fi
grep -Fq -- "$split" "$tmp/stale-host.err" || fail "stale host split package was not named"
[[ "$(cat "$trace")" == $'-sf -C\n--packagelist' ]] || fail "stale host split should stop before makepkg -i"
[[ ! -s "$tmp/namcap-args" ]] || fail "stale host split should stop before namcap"

: >| "$trace"
: >| "$tmp/namcap-args"
if PACKAGE_LIST="$built"$'\n'"$split" PACKAGE_SRCINFO="$PACKAGE_SRCINFO"$'\n'"pkgname = demo-docs" \
    build_only=1 install_pkg local >|"$tmp/stale-build-only.out" 2>|"$tmp/stale-build-only.err"; then
    fail "build-only accepted a stale same-version split package"
fi
grep -Fq -- "$split" "$tmp/stale-build-only.err" || fail "stale build-only split package was not named"
[[ ! -s "$tmp/namcap-args" ]] || fail "stale build-only split should stop before namcap"

: >| "$trace"
: >| "$tmp/namcap-args"
if ! EMIT_PACKAGES="$built"$'\n'"$split" PACKAGE_LIST="$built"$'\n'"$split" \
    PACKAGE_SRCINFO="$PACKAGE_SRCINFO"$'\n'"pkgname = demo-docs" \
    install_pkg local >|"$tmp/rebuilt-host.out" 2>|"$tmp/rebuilt-host.err"; then
    fail "rebuilding both main and split packages should succeed"
fi
[[ "$(cat "$trace")" == $'-sf -C\n--packagelist\n-i' ]] || fail "rebuilt split should build, list, and install"
[[ "$(cat "$tmp/namcap-args")" == "$built"$'\n'"$split" ]] || fail "namcap should check both rebuilt packages"

# Effective output directory configured via makepkg.conf (PKGDEST unset in env).
mkdir -p "$XDG_CONFIG_HOME/pacman"
printf 'PKGDEST=%q\n' "$pkgdest" > "$XDG_CONFIG_HOME/pacman/makepkg.conf"
: >| "$trace"
: >| "$tmp/namcap-args"
if (
    unset PKGDEST
    PACKAGE_LIST="$built"$'\n'"$split" PACKAGE_SRCINFO="$PACKAGE_SRCINFO"$'\n'"pkgname = demo-docs" \
        install_pkg local
) >|"$tmp/stale-conf.out" 2>|"$tmp/stale-conf.err"; then
    fail "host install accepted a stale split from makepkg.conf PKGDEST"
fi
grep -Fq -- "$split" "$tmp/stale-conf.err" || fail "stale makepkg.conf split package was not named"
[[ ! -s "$tmp/namcap-args" ]] || fail "stale makepkg.conf split should stop before namcap"
if grep -Fx -- '-i' "$trace" >/dev/null; then
    fail "stale makepkg.conf split should stop before makepkg -i"
fi
rm -f "$XDG_CONFIG_HOME/pacman/makepkg.conf"

# A custom MAKEPKG_CONF or --config file reads "<conf>.d/*.conf" drop-ins like
# makepkg does, while user makepkg.conf overrides stay limited to /etc/makepkg.conf.
custom_conf="$tmp/custom makepkg.conf"
decoy_dest="$tmp/decoy dest"
mkdir -p "$custom_conf.d" "$decoy_dest"
printf 'PKGDEST=%q\n' "$tmp/base dest" > "$custom_conf"
printf 'PKGDEST=%q\n' "$pkgdest" > "$custom_conf.d/50-pkgdest.conf"
printf 'PKGDEST=%q\n' "$decoy_dest" > "$XDG_CONFIG_HOME/pacman/makepkg.conf"
[[ "$(unset PKGDEST; MAKEPKG_CONF="$custom_conf" _makepkg_output_dir)" == "$pkgdest" ]] ||
    fail "custom MAKEPKG_CONF drop-in PKGDEST was not resolved"
[[ "$(unset PKGDEST; MAKEPKG_CONF=/nonexistent _makepkg_output_dir --config "$custom_conf")" == "$pkgdest" ]] ||
    fail "--config drop-in PKGDEST was not resolved"
printf 'PKGDEST=rel-dest\n' > "$custom_conf.d/60-relative.conf"
[[ "$(unset PKGDEST; _makepkg_output_dir --config "$custom_conf" -D "$tmp")" == "$tmp/rel-dest" ]] ||
    fail "relative drop-in PKGDEST was not resolved against the start directory"
rm -f "$custom_conf.d/60-relative.conf"
[[ "$(PKGDEST="$decoy_dest" MAKEPKG_CONF="$custom_conf" _makepkg_output_dir)" == "$decoy_dest" ]] ||
    fail "environment PKGDEST should override custom config drop-ins"
: >| "$trace"
: >| "$tmp/namcap-args"
if (
    unset PKGDEST
    export MAKEPKG_CONF="$custom_conf"
    PACKAGE_LIST="$built"$'\n'"$split" PACKAGE_SRCINFO="$PACKAGE_SRCINFO"$'\n'"pkgname = demo-docs" \
        install_pkg local
) >|"$tmp/stale-dropin.out" 2>|"$tmp/stale-dropin.err"; then
    fail "host install accepted a stale split from a custom config drop-in PKGDEST"
fi
grep -Fq -- "$split" "$tmp/stale-dropin.err" || fail "stale drop-in split package was not named"
[[ ! -s "$tmp/namcap-args" ]] || fail "stale drop-in split should stop before namcap"
if grep -Fx -- '-i' "$trace" >/dev/null; then
    fail "stale drop-in split should stop before makepkg -i"
fi
rm -rf "$custom_conf" "$custom_conf.d" "$decoy_dest" "$XDG_CONFIG_HOME/pacman/makepkg.conf"

# Effective output directory defaulting to PWD when PKGDEST is empty.
cwd_built="$tmp/${PKGNAME}-1.0-1-any.pkg.tar.zst"
cwd_split="$tmp/demo-docs-1.0-1-any.pkg.tar.zst"
printf 'old-main\n' > "$cwd_built"
printf 'old-split\n' > "$cwd_split"
: >| "$trace"
: >| "$tmp/namcap-args"
if PKGDEST='' EMIT_PACKAGES="$cwd_built" PACKAGE_LIST="$cwd_built"$'\n'"$cwd_split" \
    PACKAGE_SRCINFO="$PACKAGE_SRCINFO"$'\n'"pkgname = demo-docs" \
    install_pkg local >|"$tmp/stale-cwd.out" 2>|"$tmp/stale-cwd.err"; then
    fail "host install accepted a stale split in PWD"
fi
grep -Fq -- "$cwd_split" "$tmp/stale-cwd.err" || fail "stale PWD split package was not named"
[[ ! -s "$tmp/namcap-args" ]] || fail "stale PWD split should stop before namcap"
if grep -Fx -- '-i' "$trace" >/dev/null; then
    fail "stale PWD split should stop before makepkg -i"
fi
rm -f "$cwd_built" "$cwd_split" "$split"

# A namcap that crashes prints no finding line; the package was not checked.
cat > "$stub/namcap" <<'EOF'
#!/bin/bash
printf '%s\n' 'Traceback (most recent call last):' '  File "/usr/bin/namcap", line 1' 'ImportError: no module'
exit 1
EOF
chmod +x "$stub/namcap"
: > "$trace"
rm -f "$built"
if install_pkg local >"$tmp/c.out" 2>"$tmp/c.err"; then
    fail "a namcap crash should stop local install"
fi
if grep -Fx -- '-i' "$trace" >/dev/null; then
    fail "a namcap crash should stop before makepkg -i"
fi
grep -F 'namcap failed (exit 1): Traceback' "$tmp/c.err" >/dev/null || fail "a namcap crash was not reported" "$tmp/c.err"

mv "$stub/namcap" "$tmp/namcap"
: >| "$trace"
rm -f "$built"
if ! PATH="$stub" build_only=1 install_pkg local >|"$tmp/build-no-namcap.out" 2>|"$tmp/build-no-namcap.err"; then
    fail "build-only should succeed without namcap"
fi
[[ "$(cat "$trace")" == $'-sf -C\n--packagelist' && -f "$built" ]] || fail "build-only without namcap should build and list packages"

if PATH="$stub" PACKAGE_LIST='' build_only=1 install_pkg local >|"$tmp/empty.out" 2>|"$tmp/empty.err"; then
    fail "build-only accepted an empty package list without namcap"
fi
grep -Fq -- '--packagelist returned no packages' "$tmp/empty.err" || fail "empty package list was not reported"
