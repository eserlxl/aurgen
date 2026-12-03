#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.
#
# Quoted recipe heredocs must emit makepkg's $pkgname and $pkgdir, not \$ or PKGNAME.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-recipes.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
unset GIT_CONFIG GIT_CONFIG_PARAMETERS

repo="$tmp/repo"
stub="$tmp/bin"
mkdir -p "$stub" "$repo" "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
printf '#!/bin/bash\nexit 0\n' > "$stub/gh"
chmod +x "$stub/gh"
printf 'int main(void){return 0;}\n' > "$repo/main.c"

git -C "$repo" init -q
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" add main.c
git -C "$repo" commit -q -m init

generate() {
    local marker="$1"
    rm -f "$repo/CMakeLists.txt" "$repo/Makefile" "$repo/pyproject.toml" "$repo/setup.py" \
        "$repo/package.json" "$repo/package-lock.json" "$repo/npm-shrinkwrap.json" \
        "$repo/Cargo.toml" "$repo/Cargo.lock" "$repo/go.mod" \
        "$repo/meson.build" "$repo/README.md"
    rm -rf "$repo/aur"
    if [[ "$marker" == Makefile ]]; then
        # The make recipe installs through the project's own install target.
        printf 'install:\n\ttrue\n' > "$repo/$marker"
    elif [[ "$marker" == pyproject.toml ]]; then
        printf '[build-system]\nrequires = ["setuptools"]\nbuild-backend = "setuptools.build_meta"\n' > "$repo/$marker"
    elif [[ "$marker" == package.json ]]; then
        cat > "$repo/$marker" <<'EOF'
{
  "name": "@example/hello",
  "version": "1.2.3",
  "bin": { "hello": "cli.js" },
  "scripts": { "prepack": "echo preparing package" }
}
EOF
    elif [[ -n "$marker" ]]; then
        printf 'x\n' > "$repo/$marker"
    fi
    if ! (
        cd "$repo" || exit 1
        export PATH="$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$repo"
        export AUR_DIR="$repo/aur"
        export PKGNAME=testpkg
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_MODE=test
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        gen_pkgbuild0
    ) >"$tmp/gen.out" 2>"$tmp/gen.err"; then
        echo "gen_pkgbuild0 failed for ${marker:-unknown}"
        cat "$tmp/gen.err"
        exit 1
    fi
}

check_pkgbuild() {
    local label="$1"
    local expect="${2:-}"
    local pkgbuild="$repo/aur/PKGBUILD.0"
    if [[ ! -f "$pkgbuild" ]]; then
        echo "PKGBUILD.0 missing for $label"
        exit 1
    fi
    if grep -F '\$' "$pkgbuild" >/dev/null; then
        echo "PKGBUILD.0 for $label contains a stray backslash"
        cat "$pkgbuild"
        exit 1
    fi
    if grep -F 'PKGNAME' "$pkgbuild" >/dev/null; then
        echo "PKGBUILD.0 for $label contains PKGNAME"
        cat "$pkgbuild"
        exit 1
    fi
    if [[ -n "$expect" ]] && ! grep -F -q -- "$expect" "$pkgbuild"; then
        echo "PKGBUILD.0 for $label is missing: $expect"
        cat "$pkgbuild"
        exit 1
    fi
    if ! bash -n "$pkgbuild"; then
        echo "bash -n failed for $label"
        cat "$pkgbuild"
        exit 1
    fi
}

generate CMakeLists.txt
check_pkgbuild cmake 'DESTDIR="$pkgdir" cmake --install build'
generate Makefile
check_pkgbuild make 'make install DESTDIR="$pkgdir" PREFIX=/usr'
generate pyproject.toml
check_pkgbuild python-pep517 'python -m build --wheel --no-isolation'
check_pkgbuild python-pep517 'python -m installer --destdir="$pkgdir" dist/*.whl'
generate setup.py
check_pkgbuild python 'python setup.py install --root="$pkgdir" --optimize=1 --skip-build'
generate package.json
check_pkgbuild node "depends=('nodejs')"
(
    command -v npm >/dev/null || exit 0
    cd "$repo" || exit 1
    # shellcheck disable=SC1091
    source ./aur/PKGBUILD.0 || exit 1
    srcdir="$tmp/node source"
    pkgdir="$tmp/node stage"
    mkdir -p "$srcdir" "$pkgdir" || exit 1
    cp package.json "$srcdir/" || exit 1
    printf '#!/usr/bin/env node\nconsole.log(require("./package.json").name)\n' > "$srcdir/cli.js"
    chmod +x "$srcdir/cli.js" || exit 1

    export npm_config_cache="$XDG_CACHE_HOME/npm" npm_config_prefix="$tmp/npm-global"
    export npm_config_offline=true npm_config_audit=false npm_config_update_notifier=false
    (cd "$srcdir" && build) || exit 1
    (cd "$srcdir" && package) || exit 1
    rm -rf "$srcdir" || exit 1

    module='usr/lib/node_modules/@example/hello'
    cli="$pkgdir/usr/bin/hello"
    if [[ ! -r "$pkgdir/$module/package.json" ||
          "$(realpath -e --relative-to="$pkgdir" "$cli")" != "$module/cli.js" ||
          "$("$cli")" != '@example/hello' ]]; then
        echo 'The staged npm command failed to run from its packaged module after source removal'
        exit 1
    fi
) || exit 1
check_pkgbuild node 'npm pack'
generate Cargo.toml
check_pkgbuild rust
(
    cd "$repo" || exit 1
    # shellcheck disable=SC1091
    source ./aur/PKGBUILD.0 || exit 1
    export srcdir="$repo"
    bindir="$tmp/custom target/release"
    mkdir -p "$bindir/other" || exit 1

    # shellcheck disable=SC2329 # Called by the generated build().
    cargo() {
        [[ "$1" == build && " $* " == *' --message-format=json'* ]] || return 1
        printf '%s\n' '{"reason":"compiler-artifact","target":{"kind":["example"]},"executable":"/unused/example"}'
        local bin
        for bin in "${bins[@]}"; do
            printf '#!/bin/sh\necho %s\n' "$bin" > "$bindir/$bin" || return 1
            chmod +x "$bindir/$bin" || return 1
            jq -nc --arg name "${bin##*/}" --arg path "$bindir/$bin" \
                '{reason:"compiler-artifact", package_id:"demo", target:{kind:["bin"], name:$name}, executable:$path}'
        done
        return "${cargo_status:-0}"
    }

    check_cargo_install() {
        local pkgname="$1" pkgdir="$tmp/$1"
        (build) || exit 1
        (package) || exit 1
        [[ "$("$pkgdir/usr/bin/${pkgname%-git}")" == "$2" ]] || exit 1
    }

    check_cargo_error() {
        local -a bins=("$@")
        local output
        if output=$(build 2>&1) || [[ "$output" != *"Expected exactly one Cargo binary, found $#"* ]]; then
            echo "Unexpected build result for Cargo binaries ($*): $output"
            exit 1
        fi
    }

    bins=(cleaner)
    check_cargo_install linux-cleaner cleaner
    check_cargo_install linux-cleaner-git cleaner
    bins=(helper demo)
    check_cargo_install demo demo
    check_cargo_install demo-git demo

    pkgname=demo
    check_cargo_error
    check_cargo_error cleaner helper
    check_cargo_error demo other/demo
    set +o pipefail
    if cargo_status=1 build; then
        echo "Rust build accepted an artifact from a failed Cargo command"
        exit 1
    fi
) || exit 1
generate go.mod
check_pkgbuild go
(
    cd "$repo" || exit 1
    # shellcheck disable=SC1091
    source ./aur/PKGBUILD.0 || exit 1
    export srcdir="$repo"

    # Main packages produce a runnable command. Libraries produce an archive.
    # shellcheck disable=SC2329 # Called by the generated build().
    go() {
        if [[ "$*" == 'list -e -f {{.Name}} .' ]]; then
            printf '%s\n' "${go_packages[@]}" | awk -v root="$module" '$2 == root { print $1 }'
            return
        fi
        [[ $# == 4 ]] || return 1
        case "$1" in
            list)
                [[ "$2" == -f && "$3" == '{{.Name}} {{.ImportPath}}' && "$4" == ./... ]] || return 1
                printf '%s\n' "${go_packages[@]}"
                return "${go_list_status:-0}"
                ;;
            build)
                [[ "$2" == -o ]] || return 1
                local target="$4" entry
                [[ "$target" != . ]] || target="$module"
                for entry in "${go_packages[@]}"; do
                    if [[ "$entry" == "main $target" ]]; then
                        printf '#!/bin/sh\necho %s\n' "$target" > "$3"
                        return
                    fi
                done
                printf '!<arch>\n' > "$3"
                ;;
            *) return 1 ;;
        esac
    }

    check_go_install() {
        local pkgname="$1" pkgdir="$tmp/$1" got
        (build) || exit 1
        (package) || exit 1
        if ! got=$("$pkgdir/usr/bin/testpkg") || [[ "$got" != "$2" ]]; then
            echo "$pkgname did not stage Go command $2 (got $got)"
            exit 1
        fi
    }

    module=example.com/demo
    go_packages=("main $module")
    check_go_install testpkg "$module"
    go_packages=("main $module/cmd/helper")
    check_go_install testpkg "$module/cmd/helper"
    go_packages+=("main $module")
    check_go_install testpkg "$module"
    go_packages=("demo $module" "main $module/cmd/tool")
    check_go_install testpkg-git "$module/cmd/tool"
    if go_list_status=1 build; then
        echo 'Go build accepted a partial package list'
        exit 1
    fi
    go_packages+=("main $module/cmd/helper")
    if output=$(build 2>&1) || [[ "$output" != *"$module/cmd/tool"* || "$output" != *"$module/cmd/helper"* ]]; then
        echo "Expected both Go command paths in the error, got: $output"
        exit 1
    fi
    go_packages=("demo $module")
    if output=$(build 2>&1) || [[ "$output" != *'No Go main package found'* ]]; then
        echo "Expected a missing Go main package error, got: $output"
        exit 1
    fi
) || exit 1
generate meson.build
check_pkgbuild meson 'meson setup --prefix=/usr build'
check_pkgbuild meson 'DESTDIR="$pkgdir" meson install -C build'
generate README.md
check_pkgbuild none
