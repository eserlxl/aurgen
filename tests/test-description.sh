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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-description.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset GIT_CONFIG GIT_CONFIG_PARAMETERS AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

stub="$tmp/bin"
mkdir -p "$stub"

fail() {
    echo "$1"
    exit 1
}

write_gh() {
    local text="$1"
    cat > "$stub/gh" <<EOF
#!/bin/bash
printf '%s\n' '${text}'
exit 0
EOF
    chmod +x "$stub/gh"
}

new_repo() {
    local repo="$tmp/demo"
    mkdir -p "$repo/aur"
    git -C "$repo" init -q
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" remote add origin "https://example.com/testuser/demo.git"
    printf 'all:\n\t@true\n' > "$repo/Makefile"
    cat > "$repo/README.md" <<'EOF'
# Demo

[![ci](x)](y)

**A demo tool.**

## Usage

Run it.
EOF
    git -C "$repo" add Makefile README.md
    git -C "$repo" commit -q -m init
    printf '%s\n' "$repo"
}

run_gen() {
    local repo="$1"
    (
        export PATH="$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$repo"
        export AUR_DIR="$repo/aur"
        export PKGNAME=demo
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_MODE=test
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config
        gen_pkgbuild0
    ) >"$tmp/gen.out" 2>"$tmp/gen.err"
}

assert_pkgdesc() {
    local pkgbuild="$1"
    local expect="$2"
    [[ -f "$pkgbuild" ]] || fail "PKGBUILD.0 was not written"
    if ! grep -F -x -q "pkgdesc='${expect}'" "$pkgbuild"; then
        echo "expected pkgdesc='${expect}'"
        grep '^pkgdesc=' "$pkgbuild" || true
        exit 1
    fi
}

repo="$(new_repo)"
pkgbuild="$repo/aur/PKGBUILD.0"
write_gh ""

if ! run_gen "$repo"; then
    echo "gen_pkgbuild0 failed for the README fallback"
    cat "$tmp/gen.err"
    exit 1
fi
assert_pkgdesc "$pkgbuild" "A demo tool."

write_gh "From GitHub."
if ! run_gen "$repo"; then
    echo "gen_pkgbuild0 failed for the GitHub description"
    cat "$tmp/gen.err"
    exit 1
fi
assert_pkgdesc "$pkgbuild" "From GitHub."

cat > "$repo/aur/aurgen.install.yaml" <<'EOF'
package:
  description: "Configured summary."
EOF
if ! run_gen "$repo"; then
    echo "gen_pkgbuild0 failed for package.description"
    cat "$tmp/gen.err"
    exit 1
fi
assert_pkgdesc "$pkgbuild" "Configured summary."

rm -f "$repo/aur/aurgen.install.yaml"
write_gh ""
printf '{"name":"demo","version":"1.0.0","description":"From package.json."}\n' > "$repo/package.json"
git -C "$repo" add package.json
if ! run_gen "$repo"; then
    echo "gen_pkgbuild0 failed for package.json description fallback"
    cat "$tmp/gen.err"
    exit 1
fi
assert_pkgdesc "$pkgbuild" "From package.json."

printf '[package]\nname = "demo"\nversion = "0.1.0"\ndescription = "From Cargo.toml."\n' > "$repo/Cargo.toml"
git -C "$repo" add Cargo.toml
if ! run_gen "$repo"; then
    echo "gen_pkgbuild0 failed for Cargo.toml description precedence"
    cat "$tmp/gen.err"
    exit 1
fi
assert_pkgdesc "$pkgbuild" "From Cargo.toml."

printf '[project]\nname = "demo"\nversion = "0.1.0"\ndescription = "From pyproject.toml."\n' > "$repo/pyproject.toml"
git -C "$repo" add pyproject.toml
if ! run_gen "$repo"; then
    echo "gen_pkgbuild0 failed for pyproject.toml description precedence"
    cat "$tmp/gen.err"
    exit 1
fi
assert_pkgdesc "$pkgbuild" "From pyproject.toml."

write_gh "From GitHub over manifests."
if ! run_gen "$repo"; then
    echo "gen_pkgbuild0 failed for GitHub description over manifests"
    cat "$tmp/gen.err"
    exit 1
fi
assert_pkgdesc "$pkgbuild" "From GitHub over manifests."
