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
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-recipes.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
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
  "workspaces": ["packages/*"],
  "devDependencies": { "builder": "file:tools/builder" },
  "scripts": {
    "build": "node -e \"require('builder')\" && cp main.js cli.js",
    "prepack": "echo preparing package"
  }
}
EOF
    elif [[ -n "$marker" ]]; then
        printf 'x\n' > "$repo/$marker"
    fi
    git -C "$repo" add -A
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

# Put $repo where makepkg extracts the sourced recipe's tarball.
# shellcheck disable=SC2154 # pkgver comes from the recipe
unpack_source() {
    [[ ! -d "$srcdir/$pkgname-$pkgver" ]] || return 0
    mkdir -p "$srcdir" && cp -a -- "$repo" "$srcdir/$pkgname-$pkgver" || exit 1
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
check_pkgbuild node "depends=('glibc' 'nodejs')"
(
    if ! command -v npm >/dev/null; then
        echo "SKIP: node build() and package() checks need npm"
        exit 0
    fi
    cd "$repo" || exit 1
    # shellcheck disable=SC1091
    source ./aur/PKGBUILD.0 || exit 1
    srcdir="$tmp/node source" root="$tmp/node source/testpkg-1.0.0"
    export npm_config_cache="$XDG_CACHE_HOME/npm" npm_config_prefix="$tmp/npm-global"
    export npm_config_offline=true npm_config_audit=false npm_config_update_notifier=false

    # An optional third argument names the tarball npm pack produces; a staged
    # file of that name (or, with a fourth argument "symlink", a staged symlink
    # to a target outside $pkgdir) must come out of package() byte-identical.
    check_node_install() {
        local name="$1" entry="$root/$2" planted="${3:-}" kind="${4:-file}"
        local module="usr/lib/node_modules/$name" pkgdir="$tmp/node stage ${name##*/}"
        local cli="$pkgdir/usr/bin/${name##*/}" outside="$tmp/outside ${name##*/}.tgz"
        mkdir -p "$pkgdir" || exit 1
        printf '#!/usr/bin/env node\nconsole.log(require("./package.json").name)\n' > "$entry" || exit 1
        chmod +x "$entry" || exit 1
        if [[ -n "$planted" && "$kind" == symlink ]]; then
            printf 'outside payload\n' > "$outside" || exit 1
            ln -s "$outside" "$pkgdir/$planted" || exit 1
        elif [[ -n "$planted" ]]; then
            printf 'staged payload\n' > "$pkgdir/$planted" || exit 1
        fi
        (cd "$srcdir" && build) || exit 1
        (cd "$srcdir" && package) || exit 1
        if compgen -G "$srcdir/.aurgen-npm-pack.*" >/dev/null; then
            echo "package() for $name left its npm pack directory in the source directory"
            exit 1
        fi
        rm -rf "$srcdir" || exit 1

        if [[ -n "$planted" && "$kind" == symlink ]] &&
            ! { [[ -L "$pkgdir/$planted" && "$(readlink -- "$pkgdir/$planted")" == "$outside" ]] &&
                printf 'outside payload\n' | cmp -s - "$outside"; }; then
            echo "package() for $name overwrote or removed the staged symlink $planted or its target"
            exit 1
        elif [[ -n "$planted" && "$kind" != symlink ]] &&
            ! { [[ -f "$pkgdir/$planted" && ! -L "$pkgdir/$planted" ]] &&
                printf 'staged payload\n' | cmp -s - "$pkgdir/$planted"; }; then
            echo "package() for $name overwrote or removed the staged file $planted"
            exit 1
        fi
        local -a keep=()
        [[ -z "$planted" ]] || keep=(! -path "$pkgdir/$planted")
        if [[ -n "$(find "$pkgdir" \( -name '*.tgz' -o -name '.aurgen-npm-pack.*' \) \
                "${keep[@]}" -print -quit)" ]]; then
            echo "package() for $name left a tarball or pack directory in the package"
            exit 1
        fi

        if [[ ! -r "$pkgdir/$module/package.json" ||
              "$(realpath -e --relative-to="$pkgdir" "$cli")" != "$module/cli.js" ||
              "$("$cli")" != "$name" ]]; then
            echo "The staged npm command $name failed to run from its packaged module after source removal"
            exit 1
        fi
    }

    mkdir -p "$root" || exit 1
    cp package.json "$root/" || exit 1
    for workspace in one two; do
        mkdir -p "$root/packages/$workspace" || exit 1
        printf '{"name":"%s","version":"1.0.0"}\n' "$workspace" > "$root/packages/$workspace/package.json" || exit 1
        printf 'workspace[]=%s\n' "$workspace" >> "$root/.npmrc" || exit 1
    done
    # Two selected workspaces make npm skip the root unless build() includes it:
    # its build script needs the root devDependency and creates the packed cli.js.
    mkdir -p "$root/tools/builder" || exit 1
    printf '{"name":"builder","version":"1.0.0"}\n' > "$root/tools/builder/package.json" || exit 1
    printf 'module.exports = 1;\n' > "$root/tools/builder/index.js" || exit 1
    check_node_install @example/hello main.js example-hello-1.2.3.tgz

    mkdir -p "$root/packages/cliplib" || exit 1
    printf '%s\n' '{"name":"cliplib","version":"1.0.0","private":true}' > "$root/packages/cliplib/package.json"
    printf 'module.exports = 42;\n' > "$root/packages/cliplib/index.js"
    printf '%s\n' '{"name":"clip","version":"1.0.0","bin":"cli.js","workspaces":["packages/*"],"dependencies":{"cliplib":"1.0.0"}}' > "$root/package.json"
    check_node_install clip cli.js
    (cd "$tmp/node stage clip/usr/lib/node_modules/clip" && node -e 'process.exit(require("cliplib") === 42 ? 0 : 1)') ||
        { echo "the installed CLI lost its private workspace"; exit 1; }

    mkdir -p "$root/packages/cli" "$root/packages/other" || exit 1
    printf '{"private":true,"workspaces":["packages/*"]}\n' > "$root/package.json"
    printf 'workspace[]=cli\n' > "$root/.npmrc"
    printf '{"name":"other","version":"1.0.0"}\n' > "$root/packages/other/package.json"
    cat > "$root/packages/cli/package.json" <<'EOF'
{
  "name": "cli",
  "version": "1.0.0",
  "bin": { "cli": "cli.js" },
  "scripts": { "build": "cp main.js cli.js" }
}
EOF
    check_node_install cli packages/cli/main.js

    mkdir -p "$root/lib" || exit 1
    printf '{"name":"standalone","version":"1.0.0","bin":"cli.js","scripts":{"build":"mkdir out && cp cli.js out/ && cp cli.js lib/"}}\n' \
        > "$root/package.json"
    # npm reads each .gitignore that has no .npmignore beside it; the build output it lists must still ship.
    printf 'out/\n' > "$root/.gitignore"
    printf '*\n' > "$root/lib/.gitignore"
    check_node_install standalone cli.js standalone-1.0.0.tgz symlink
    for built in out/cli.js lib/cli.js; do
        if [[ ! -f "$tmp/node stage standalone/usr/lib/node_modules/standalone/$built" ]]; then
            echo "npm pack left out $built, build output that a .gitignore lists"
            exit 1
        fi
    done

    # A failed npm install -g or an unexpected npm pack result must remove the
    # pack directory, so a rebuild without makepkg -C does not repack it.
    check_node_failure() {
        local mode="$1" pkgdir="$tmp/node stage failing $1"
        mkdir -p "$root" "$pkgdir" || exit 1
        printf '{"name":"failing","version":"1.0.0","bin":"cli.js"}\n' > "$root/package.json"
        printf '#!/usr/bin/env node\n' > "$root/cli.js" || exit 1
        if ( npm() {
                 if [[ "$1" == install && "$mode" == install ]]; then return 1; fi
                 if [[ "$1" == pack && "$mode" == pack ]]; then echo 'not-a-tarball'; return 0; fi
                 command npm "$@"
             }
             cd "$srcdir" && package ) >/dev/null 2>&1; then
            echo "package() succeeded although npm $mode was made to fail"
            exit 1
        fi
        if compgen -G "$srcdir/.aurgen-npm-pack.*" >/dev/null; then
            echo "A failing npm $mode left the npm pack directory in the source directory"
            exit 1
        fi
        rm -rf "$srcdir" || exit 1
    }
    check_node_failure install
    check_node_failure pack
) || exit 1
check_pkgbuild node 'npm pack'
generate Cargo.toml
check_pkgbuild rust
(
    cd "$repo" || exit 1
    # shellcheck disable=SC1091
    source ./aur/PKGBUILD.0 || exit 1
    srcdir="$tmp/rust source"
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
        unpack_source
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

    # Reusing srcdir must replace linked markers without modifying external targets.
    marker="$srcdir/.aurgen-cargo-executable"
    for link_kind in symlink hardlink; do
        ext_marker="$tmp/ext-cargo-marker-$link_kind"
        printf '%s\n' "$bindir/cleaner" >| "$ext_marker"
        rm -rf -- "$marker"
        if [[ "$link_kind" == symlink ]]; then
            ln -s -- "$ext_marker" "$marker"
        else
            ln -- "$ext_marker" "$marker"
        fi
        bins=("fresh-$link_kind")
        check_cargo_install "demo-$link_kind" "fresh-$link_kind"
        if ! cmp -s "$ext_marker" <(printf '%s\n' "$bindir/cleaner"); then
            echo "Rust build wrote through $link_kind executable marker"
            exit 1
        fi
        if [[ ! -f "$marker" || -L "$marker" || "$(stat -c %h "$marker")" != 1 ]]; then
            echo "Rust build did not replace $link_kind executable marker with a detached file"
            exit 1
        fi
        if compgen -G "$marker.*" >/dev/null; then
            echo "Rust build left a temporary executable marker behind after $link_kind replacement"
            exit 1
        fi
    done

    ext_dangling="$tmp/ext-cargo-marker-dangling"
    rm -rf -- "$marker" "$ext_dangling"
    ln -s -- "$ext_dangling" "$marker"
    bins=(fresh-dangling)
    check_cargo_install demo-dangling fresh-dangling
    if [[ -e "$ext_dangling" ]]; then
        echo "Rust build created target through dangling executable marker symlink"
        exit 1
    fi
    if [[ ! -f "$marker" || -L "$marker" ]]; then
        echo "Rust build left dangling executable marker symlink behind"
        exit 1
    fi
    if compgen -G "$marker.*" >/dev/null; then
        echo "Rust build left a temporary executable marker behind after dangling symlink replacement"
        exit 1
    fi

    ext_dir="$tmp/ext-cargo-marker-dir"
    rm -rf -- "$marker" "$ext_dir"
    mkdir -p -- "$ext_dir"
    ln -s -- "$ext_dir" "$marker"
    bins=(fresh-dirlink)
    check_cargo_install demo-dirlink fresh-dirlink
    if [[ ! -f "$marker" || -L "$marker" || -n "$(find "$ext_dir" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
        echo "Rust build followed directory symlink for executable marker"
        exit 1
    fi
    if compgen -G "$marker.*" >/dev/null; then
        echo "Rust build left a temporary executable marker behind after directory symlink replacement"
        exit 1
    fi

    rm -rf -- "$marker"
    mkdir -- "$marker"
    bins=(blocked)
    pkgname=demo-blocked unpack_source
    if pkgname=demo-blocked build 2>/dev/null; then
        echo "Rust build succeeded when executable marker path is a directory"
        exit 1
    fi
    if compgen -G "$marker.*" >/dev/null; then
        echo "Rust build leaked a temporary executable marker on rename failure"
        exit 1
    fi
    rmdir -- "$marker"

    pkgname=demo
    unpack_source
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
    srcdir="$tmp/go source"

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
        unpack_source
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
    # Of several commands, the one named like the package.
    go_packages+=("main $module/cmd/testpkg")
    check_go_install testpkg "$module/cmd/testpkg"
    check_go_install testpkg-git "$module/cmd/testpkg"
    go_packages+=("main $module/doc/testpkg")
    if output=$(build 2>&1) || [[ "$output" != *"$module/doc/testpkg"* ]]; then
        echo "Expected an error for two Go commands named like the package, got: $output"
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
# Without package.meson_args, build() runs exactly these two lines.
meson_build_lines="$(grep -A1 -Fx '    meson setup --prefix=/usr build' "$repo/aur/PKGBUILD.0")"
if [[ "$meson_build_lines" != $'    meson setup --prefix=/usr build\n    meson compile -C build' ]]; then
    echo "Meson build() lines changed without package.meson_args"
    cat "$repo/aur/PKGBUILD.0"
    exit 1
fi
generate README.md
check_pkgbuild none

# Make without an install target relies on copy rules and post_package: script packages must
# reject license-only outputs while allowing real staged scripts and dependency-only metapackages.
make_script_repo="$tmp/make-script-repo"
mkdir -p "$make_script_repo/aur"
printf 'all:\n\t@true\n' >| "$make_script_repo/Makefile"
printf '#!/bin/sh\necho hello-make\n' >| "$make_script_repo/hello.sh"
chmod +x "$make_script_repo/hello.sh"
printf 'MIT License\n' >| "$make_script_repo/LICENSE"
git -C "$make_script_repo" init -q
git -C "$make_script_repo" config user.email "t@example.com"
git -C "$make_script_repo" config user.name "t"
git -C "$make_script_repo" config commit.gpgsign false
git -C "$make_script_repo" add Makefile hello.sh LICENSE
git -C "$make_script_repo" commit -q -m init

gen_make_case() {
    local target_repo="$1" label="$2"
    rm -f "$target_repo/aur/PKGBUILD.0" "$target_repo/aur/.PKGBUILD.0.stamp"
    if ! (
        cd "$target_repo" || exit 1
        export PATH="$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$target_repo"
        export AUR_DIR="$target_repo/aur"
        declare -gr PROJECT_ROOT AUR_DIR
        export PKGNAME=testpkg
        export AURGEN_ERROR_LOG="$tmp/err-${label}.log"
        export AURGEN_MODE=test
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export color_enabled=0
        set -E
        set -o errtrace
        trap 'echo "[FATAL] ${BASH_SOURCE[0]}:$LINENO: $BASH_COMMAND" >&2' ERR
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config || exit 1
        gen_pkgbuild0
    ) >"$tmp/gen-${label}.out" 2>"$tmp/gen-${label}.err"; then
        echo "gen_pkgbuild0 failed for $label"
        cat "$tmp/gen-${label}.err"
        exit 1
    fi
    if grep -Fq '[FATAL]' "$tmp/gen-${label}.err"; then
        echo "gen_pkgbuild0 emitted [FATAL] for $label"
        cat "$tmp/gen-${label}.err"
        exit 1
    fi
    local saved_repo="$repo"
    repo="$target_repo"
    check_pkgbuild "$label"
    repo="$saved_repo"
}

run_make_package() {
    local target_repo="$1" stage_dir="$2" label="$3"
    rm -rf "$stage_dir"
    mkdir -p "$stage_dir"
    (
        repo="$target_repo" srcdir="$stage_dir-src"
        export pkgdir="$stage_dir"
        # shellcheck disable=SC1090
        source "$target_repo/aur/PKGBUILD.0" || exit 1
        rm -rf "$srcdir"
        unpack_source
        cd "$srcdir" || exit 1
        package
    ) >"$tmp/pkg-${label}.out" 2>"$tmp/pkg-${label}.err"
}

printf 'MIT License\n' > "$repo/LICENSE"
printf 'all:\n\ttrue\n' > "$repo/Makefile"
git -C "$repo" add LICENSE Makefile
gen_make_case "$repo" compiled-empty
if run_make_package "$repo" "$tmp/pkg-compiled-empty" compiled-empty ||
    ! grep -Fq "install rule" "$tmp/pkg-compiled-empty.err"; then
    echo "compiled Make project accepted only a license or gave no install hint"
    exit 1
fi
printf 'include rules.mk\n' >> "$repo/Makefile"
printf '%s\n' '-include missing.mk install.mk' > "$repo/rules.mk"
printf 'install:\n\tinstall -Dm644 main.c "$(DESTDIR)/usr/share/demo/main.c"\n' > "$repo/install.mk"
git -C "$repo" add Makefile rules.mk install.mk
gen_make_case "$repo" make-included
if ! run_make_package "$repo" "$tmp/pkg-included" make-included || [[ ! -f "$tmp/pkg-included/usr/share/demo/main.c" ]]; then
    echo "make install from the included Makefile did not run"
    exit 1
fi
# An included file that does not ship defines no rule for the package.
printf '%s\n' '-include local.mk' >> "$repo/Makefile"
printf 'check:\n\ttrue\n' > "$repo/local.mk"
git -C "$repo" add Makefile
gen_make_case "$repo" make-local-include
if grep -Fq 'make check' "$repo/aur/PKGBUILD.0"; then
    echo "an untracked included Makefile gave the recipe a check()"
    exit 1
fi
git -C "$repo" add local.mk
gen_make_case "$repo" make-tracked-include
grep -Fq 'make check' "$repo/aur/PKGBUILD.0" || { echo "a tracked included Makefile gave no check()"; exit 1; }
git -C "$repo" rm -q --cached local.mk
rm -f "$repo/local.mk"

generate CMakeLists.txt
# cmake --install succeeds without staging anything when install() is absent.
if ( cmake() { return 0; }; run_make_package "$repo" "$tmp/pkg-cmake-empty" cmake-empty ) ||
    ! grep -Fq 'install()' "$tmp/pkg-cmake-empty.err"; then
    echo "CMake project accepted only a license or gave no install hint"
    exit 1
fi

# Default copy rules match no directories in this repo -> license-only output fails.
rm -f "$make_script_repo/aur/aurgen.install.yaml"
gen_make_case "$make_script_repo" make-script-default-empty
if run_make_package "$make_script_repo" "$tmp/pkg-make-default-empty" make-script-default-empty; then
    echo "Make script recipe without install target accepted license-only output with empty default copy rules"
    exit 1
fi
grep -Eq 'copy rule|post_package' "$tmp/pkg-make-script-default-empty.err" || {
    echo "Make script recipe error missing packaging hint"
    cat "$tmp/pkg-make-script-default-empty.err"
    exit 1
}

# No-op post_package does not bypass the payload check for Make without an install target.
cat >| "$make_script_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  post_package:
    - ":"
YAML
gen_make_case "$make_script_repo" make-script-noop-post
if run_make_package "$make_script_repo" "$tmp/pkg-make-noop-post" make-script-noop-post; then
    echo "Make script recipe without install target accepted a no-op post_package"
    exit 1
fi

# Real script installed by post_package passes.
cat >| "$make_script_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  post_package:
    - 'install -Dm755 hello.sh "$pkgdir/usr/bin/hello"'
YAML
gen_make_case "$make_script_repo" make-script-real-post
if ! run_make_package "$make_script_repo" "$tmp/pkg-make-real-post" make-script-real-post; then
    echo "Make script recipe without install target failed when post_package installed a real script"
    cat "$tmp/pkg-make-script-real-post.err"
    exit 1
fi
if [[ "$("$tmp/pkg-make-real-post/usr/bin/hello")" != hello-make ]]; then
    echo "Make script recipe post_package did not install runnable hello script"
    exit 1
fi

# Matching copy rule passes.
mkdir -p "$make_script_repo/bin"
cp "$make_script_repo/hello.sh" "$make_script_repo/bin/hello"
cat >| "$make_script_repo/aur/aurgen.install.yaml" <<'YAML'
executables:
  source: bin
  destination: usr/bin
  permissions: executable
YAML
gen_make_case "$make_script_repo" make-script-copy
if ! run_make_package "$make_script_repo" "$tmp/pkg-make-copy" make-script-copy; then
    echo "Make script recipe without install target failed with a matching copy rule"
    cat "$tmp/pkg-make-script-copy.err"
    exit 1
fi
if [[ "$("$tmp/pkg-make-copy/usr/bin/hello")" != hello-make ]]; then
    echo "Make script recipe copy rule did not install runnable hello script"
    exit 1
fi

# Make without an install target in a dependency-only metapackage (no script payloads) passes.
make_meta_repo="$tmp/make-meta-repo"
mkdir -p "$make_meta_repo/aur"
printf 'all:\n\t@true\n' >| "$make_meta_repo/Makefile"
printf '# Metapackage\n' >| "$make_meta_repo/README.md"
printf 'MIT License\n' >| "$make_meta_repo/LICENSE"
cat >| "$make_meta_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  depends:
    - bash
    - coreutils
YAML
git -C "$make_meta_repo" init -q
git -C "$make_meta_repo" config user.email "t@example.com"
git -C "$make_meta_repo" config user.name "t"
git -C "$make_meta_repo" config commit.gpgsign false
git -C "$make_meta_repo" add Makefile README.md LICENSE aur/aurgen.install.yaml
git -C "$make_meta_repo" commit -q -m init
gen_make_case "$make_meta_repo" make-meta
if ! run_make_package "$make_meta_repo" "$tmp/pkg-make-meta" make-meta; then
    echo "Make metapackage without install target failed package()"
    cat "$tmp/pkg-make-meta.err"
    exit 1
fi

