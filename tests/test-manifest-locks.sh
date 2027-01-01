#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Lockfile-pinned Rust/Node builds, active Node runtime depends, and
# Cargo.toml/package.json pkgdesc fallback edge cases.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-manifest-locks.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export LC_ALL=C
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export HOME="$tmp/home"
export XDG_DATA_HOME="$tmp/xdg"
export XDG_CONFIG_HOME="$tmp/config"
export XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_MODE AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CHROOT_DIR AURGEN_CONFIG_FILE AURGEN_MAKEPKG_FLAGS AURGEN_NOCHECK AURGEN_JSON AURGEN_STATUS_DIFF AURGEN_CONFIG_ACTION \
    AURGEN_TEST_DESC AURGEN_TEST_GH_DESC \
    GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT ALLOW_DIRTY SOURCE_DATE_EPOCH nocheck build_only COLOR NO_COLOR CI DEBUG_LEVEL \
    PKG_NAME PKG_DESCRIPTION PKG_GPG_KEY PKG_INSTALL PKG_CHECK PKG_SOURCE \
    PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS PKG_DEPENDS PKG_OPTDEPENDS PKG_MAKEDEPENDS \
    PKG_CONFLICTS PKG_PROVIDES PKG_BACKUP PKG_ARCH PKG_LICENSE PKG_INSTALL_VARS PKG_POST_PACKAGE PKG_KEEP \
    PROJECT_ROOT AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO
mkdir -p "$HOME" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"

stub="$tmp/bin"
mkdir -p "$stub"
printf '#!/bin/bash\nexit 0\n' > "$stub/gh"
chmod +x "$stub/gh"

run_gen() {
    local repo="$1" lc="${2:-C}"
    rm -f "$repo/aur/PKGBUILD.0" "$repo/aur/PKGBUILD.HEADER"
    if ! (
        cd "$repo" || exit 1
        export LC_ALL="$lc"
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
        gen_pkgbuild0 || exit 1
        # shellcheck source=../lib/check-pkgbuild0.sh
        source "$ROOT/lib/check-pkgbuild0.sh"
        export PKGBUILD0="$repo/aur/PKGBUILD.0"
        check_pkgbuild0 || exit 1
    ) >|"$tmp/gen.out" 2>|"$tmp/gen.err"; then
        echo "gen_pkgbuild0 failed for $repo"
        cat "$tmp/gen.err"
        exit 1
    fi
    if ! bash -n "$repo/aur/PKGBUILD.0"; then
        echo "bash -n failed for $repo/aur/PKGBUILD.0"
        cat "$repo/aur/PKGBUILD.0"
        exit 1
    fi
}

new_repo() {
    local name="$1"
    local repo="$tmp/$name"
    mkdir -p "$repo/aur"
    git -C "$repo" init -q
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" remote add origin "https://github.com/example/${name}.git"
    printf 'Fallback readme summary.\n' > "$repo/README.md"
    git -C "$repo" add README.md
    git -C "$repo" commit -q -m init
    printf '%s\n' "$repo"
}

assert_array_contains() {
    local pkgbuild="$1" array_name="$2" target="$3" expect="$4"
    local found=0
    if (
        # shellcheck disable=SC2034
        makedepends=()
        # shellcheck disable=SC2034
        depends=()
        # shellcheck disable=SC1090
        source "$pkgbuild" || exit 1
        local -n vals="$array_name"
        for v in "${vals[@]}"; do
            if [[ "$v" == "$target" ]]; then
                exit 0
            fi
        done
        exit 1
    ); then
        found=1
    fi
    if (( found != expect )); then
        echo "array ${array_name} membership mismatch for '${target}' (expected ${expect}) in ${pkgbuild}"
        cat "$pkgbuild"
        exit 1
    fi
}

# Developer files left out of a release cannot choose the build or add dependencies.
omit_repo="$(new_repo omitted)"
printf 'all:\n\tnpm run format\n' > "$omit_repo/Makefile"
printf '{"private":true}\n' > "$omit_repo/package.json"
printf '[project]\ndependencies = ["requests"]\n' > "$omit_repo/pyproject.toml"
printf 'find_package(Qt6 REQUIRED)\n' > "$omit_repo/CMakeLists.txt"
git -C "$omit_repo" add Makefile package.json pyproject.toml
printf 'package:\n  exclude: [Makefile, package.json, pyproject.toml]\n' > "$omit_repo/aur/aurgen.install.yaml"
run_gen "$omit_repo"
omit_pkg="$omit_repo/aur/PKGBUILD.0"
grep -Fq '# No build steps required' "$omit_pkg" || { echo "an unshipped file selected the build"; exit 1; }
for dep in npm python-build cmake qt6-base; do assert_array_contains "$omit_pkg" makedepends "$dep" 0; done
assert_array_contains "$omit_pkg" depends python-requests 0
printf '  keep: [package.json]\n' >> "$omit_repo/aur/aurgen.install.yaml"
run_gen "$omit_repo"
assert_array_contains "$omit_pkg" makedepends npm 1
assert_array_contains "$omit_pkg" depends nodejs 1

# 1. Rust Cargo.lock -> --locked in both build() and check(), absent -> omitted
rust_repo="$(new_repo rust-lock)"
cat > "$rust_repo/Cargo.toml" <<'EOF'
[package]
name = "demo"
version = "0.1.0"
description = """
Rust tool
with 'quotes' and $(pwn) `cmd`
"""

[[bin]]
name = "helper"
EOF
git -C "$rust_repo" add Cargo.toml
run_gen "$rust_repo"
rust_pkg="$rust_repo/aur/PKGBUILD.0"
grep -Eq '^[[:space:]]+cargo build --release( |$)' "$rust_pkg" || { echo "rust without lockfile missing release build"; cat "$rust_pkg"; exit 1; }
assert_array_contains "$rust_pkg" makedepends jq 1
if grep -Fq -- '--locked' "$rust_pkg"; then
    echo "rust without Cargo.lock unexpectedly used --locked"
    cat "$rust_pkg"
    exit 1
fi
if ! (
    pkgdesc=""
    # shellcheck disable=SC1090
    source "$rust_pkg" || exit 1
    [[ "$pkgdesc" == "Rust tool with 'quotes' and \$(pwn) \`cmd\`" ]]
); then
    echo "multiline quoted Cargo.toml pkgdesc corrupted or expanded"
    cat "$rust_pkg"
    exit 1
fi

# A gitignored Cargo.lock left by a local build is not in release archives.
printf 'version = 3\n' > "$rust_repo/Cargo.lock"
printf 'Cargo.lock\n' > "$rust_repo/.gitignore"
run_gen "$rust_repo"
if grep -Fq -- '--locked' "$rust_pkg"; then
    echo "rust with an untracked, ignored Cargo.lock unexpectedly used --locked"
    cat "$rust_pkg"
    exit 1
fi
grep -Fxq '    cargo test --release' "$rust_pkg" || { echo "rust with an untracked Cargo.lock missing plain check"; cat "$rust_pkg"; exit 1; }

# Staged is enough: the index is what an archive of the next commit carries.
git -C "$rust_repo" add -f Cargo.lock
run_gen "$rust_repo"
grep -Eq '^[[:space:]]+cargo build --release --locked( |$)' "$rust_pkg" || { echo "rust with staged Cargo.lock missing --locked build"; cat "$rust_pkg"; exit 1; }
grep -Fxq '    cargo test --release --locked' "$rust_pkg" || { echo "rust with staged Cargo.lock missing --locked check"; cat "$rust_pkg"; exit 1; }

git -C "$rust_repo" add Cargo.toml .gitignore
git -C "$rust_repo" commit -q -m lock
run_gen "$rust_repo"
grep -Eq '^[[:space:]]+cargo build --release --locked( |$)' "$rust_pkg" || { echo "rust with Cargo.lock missing --locked build"; cat "$rust_pkg"; exit 1; }
grep -Fxq '    cargo test --release --locked' "$rust_pkg" || { echo "rust with Cargo.lock missing --locked check"; cat "$rust_pkg"; exit 1; }

# 2. [[bin]] table after [package] without description must not bleed into pkgdesc
bin_repo="$(new_repo rust-bin-bleed)"
cat > "$bin_repo/Cargo.toml" <<'EOF'
[package]
name = "demo"
version = "0.1.0"

[[bin]]
name = "helper"
description = "Do not leak bin description"
EOF
git -C "$bin_repo" add Cargo.toml
run_gen "$bin_repo"
if ! (
    pkgdesc=""
    # shellcheck disable=SC1090
    source "$bin_repo/aur/PKGBUILD.0" || exit 1
    [[ "$pkgdesc" == "Fallback readme summary." ]]
); then
    echo "[[bin]] table leaked into [package] description lookup"
    cat "$bin_repo/aur/PKGBUILD.0"
    exit 1
fi

# 3. Node lockfiles (package-lock.json and npm-shrinkwrap.json) -> npm ci, plus runtime nodejs depends
node_repo="$(new_repo node-lock)"
python3 - "$node_repo/package.json" <<'PY'
import json, sys
json.dump({
    "name": "demo",
    "version": "1.0.0",
    "description": "Node CLI\nwith 'quotes' & $(evil)"
}, open(sys.argv[1], "w"))
PY
git -C "$node_repo" add package.json
run_gen "$node_repo"
node_pkg="$node_repo/aur/PKGBUILD.0"
grep -Fxq '    npm install "${workspace_root[@]}" || return 1' "$node_pkg" || { echo "node without lockfile missing npm install"; cat "$node_pkg"; exit 1; }
if grep -Fq '    npm ci' "$node_pkg"; then
    echo "node without lockfile unexpectedly used npm ci"
    cat "$node_pkg"
    exit 1
fi
assert_array_contains "$node_pkg" depends nodejs 1
assert_array_contains "$node_pkg" makedepends npm 1
if ! (
    pkgdesc=""
    # shellcheck disable=SC1090
    source "$node_pkg" || exit 1
    [[ "$pkgdesc" == "Node CLI with 'quotes' & \$(evil)" ]]
); then
    echo "multiline quoted package.json pkgdesc corrupted or expanded"
    cat "$node_pkg"
    exit 1
fi

printf '{"lockfileVersion":3}\n' > "$node_repo/package-lock.json"
# An untracked lock file is not in release archives, so npm ci would fail there.
run_gen "$node_repo"
grep -Fxq '    npm install "${workspace_root[@]}" || return 1' "$node_pkg" || { echo "node with untracked package-lock.json missing npm install"; cat "$node_pkg"; exit 1; }
git -C "$node_repo" add package-lock.json
run_gen "$node_repo"
grep -Fxq '    npm ci "${workspace_root[@]}" || return 1' "$node_pkg" || { echo "node with package-lock.json missing npm ci"; cat "$node_pkg"; exit 1; }
grep -Fxq '    npm run build --if-present "${workspace_root[@]}"' "$node_pkg" || { echo "node build() missing npm run build --if-present"; cat "$node_pkg"; exit 1; }

git -C "$node_repo" rm -qf package-lock.json
printf '{"lockfileVersion":3}\n' > "$node_repo/npm-shrinkwrap.json"
run_gen "$node_repo"
grep -Fxq '    npm install "${workspace_root[@]}" || return 1' "$node_pkg" || { echo "node with untracked npm-shrinkwrap.json missing npm install"; cat "$node_pkg"; exit 1; }
git -C "$node_repo" add npm-shrinkwrap.json
run_gen "$node_repo"
grep -Fxq '    npm ci "${workspace_root[@]}" || return 1' "$node_pkg" || { echo "node with npm-shrinkwrap.json missing npm ci"; cat "$node_pkg"; exit 1; }

# config import accepts the generated Node build(), workspace-root handling
# included, and still enforces the lockfile choice of npm ci vs npm install.
import_repo="$(new_repo node-import)"
printf '{"name":"node-import","version":"1.0.0"}\n' > "$import_repo/package.json"
mkdir -p "$tmp/node-hand"
git -C "$import_repo" add package.json
# Write a hand PKGBUILD whose build() is read from stdin.
write_node_hand() {
    {
        cat <<'EOF'
pkgname=node-import
pkgver=1.0.0
pkgrel=1
pkgdesc='node import'
arch=('any')
url='https://github.com/example/node-import'
license=('MIT')
depends=('nodejs')
makedepends=('npm')
source=("$url/archive/refs/tags/v$pkgver.tar.gz")

EOF
        cat
        # Import reproduces only a make install package(); build() is under test.
        printf '\npackage() {\n    cd "$srcdir/node-import-$pkgver"\n    make install DESTDIR="$pkgdir"\n}\n'
    } > "$tmp/node-hand/PKGBUILD"
}
import_node() {
    rm -f "$import_repo/aur/aurgen.install.yaml"
    (
        cd "$import_repo" || exit 1
        export PATH="$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$import_repo"
        export AUR_DIR="$import_repo/aur"
        export PKGNAME=node-import
        export AURGEN_LOG="$tmp/import.log"
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_MODE=test DEBUG_LEVEL=0 color_enabled=0
        # shellcheck source=../lib/colors.sh
        source "$ROOT/lib/colors.sh"
        init_colors
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/config.sh
        source "$ROOT/lib/config.sh"
        # shellcheck source=../lib/modes/config.sh
        source "$ROOT/lib/modes/config.sh"
        mode_config import "$tmp/node-hand/PKGBUILD"
    ) >|"$tmp/import.out" 2>|"$tmp/import.err"
}
expect_node_import() {
    local want="$1" what="$2" got=0
    import_node || got=1
    # A refusal must come from the build() comparison, not from another check.
    if (( got != want )) || { (( want )) && ! grep -Fq 'build() differs from the generated steps' "$tmp/import.err"; }; then
        echo "config import of $what: status $got, want $want"
        cat "$tmp/node-hand/PKGBUILD" "$tmp/import.out" "$tmp/import.err"
        exit 1
    fi
}
# The import reads each recipe in the real bubblewrap sandbox.
if fixture_bwrap_works; then
    for lockfile in npm-shrinkwrap.json package-lock.json ''; do
        npm_cmd='npm install' other_cmd='npm ci'
        if [[ -n "$lockfile" ]]; then
            printf '{"lockfileVersion":3}\n' > "$import_repo/$lockfile"
            git -C "$import_repo" add -- "$lockfile"
            npm_cmd='npm ci' other_cmd='npm install'
        fi
        run_gen "$import_repo"
        # The release and the archive recipe enter a directory of the same name.
        sed -n '/^build() {$/,/^}$/p' "$import_repo/aur/PKGBUILD.0" > "$tmp/node-build"
        grep -Fq 'workspace_root=(--include-workspace-root)' "$tmp/node-build" || { echo "generated node build() lost the workspace root"; cat "$tmp/node-build"; exit 1; }
        grep -Eq "^    $npm_cmd \"" "$tmp/node-build" || { echo "generated node build() missing $npm_cmd"; cat "$tmp/node-build"; exit 1; }
        write_node_hand < "$tmp/node-build"
        expect_node_import 0 "generated build() with ${lockfile:-no lockfile}"
        # The same build() with the other install command must be refused.
        sed "s/^    $npm_cmd \"/    $other_cmd \"/" "$tmp/node-build" | write_node_hand
        expect_node_import 1 "$other_cmd build() with ${lockfile:-no lockfile}"
        [[ -z "$lockfile" ]] || git -C "$import_repo" rm -qf -- "$lockfile"
        rm -f "$import_repo/aur/aurgen.install.yaml"
    done
else
    echo "SKIP: Node build() import checks need bubblewrap (bwrap)"
fi

# 4. Higher-priority build systems prevent spurious nodejs runtime depend; optdepends/depends overrides work
cat > "$node_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  optdepends:
    - nodejs
EOF
run_gen "$node_repo"
assert_array_contains "$node_pkg" depends nodejs 0

cat > "$node_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  depends:
    - nodejs-lts-iron
EOF
run_gen "$node_repo"
assert_array_contains "$node_pkg" depends nodejs-lts-iron 1

rm -f "$node_repo/aur/aurgen.install.yaml"
printf 'all:\n\t@true\n' > "$node_repo/Makefile"
git -C "$node_repo" add Makefile
run_gen "$node_repo"
assert_array_contains "$node_pkg" depends nodejs 0
# Beside the same Makefile a package with commands is a Node project, and needs the interpreter.
cp "$node_repo/package.json" "$tmp/no-commands.json"
jq '.bin = {"node-cli": "cli.js"}' "$tmp/no-commands.json" > "$node_repo/package.json"
run_gen "$node_repo"
assert_array_contains "$node_pkg" depends nodejs 1
cp "$tmp/no-commands.json" "$node_repo/package.json"
rm -f "$node_repo/Makefile"

printf '[build-system]\nrequires = ["setuptools"]\nbuild-backend = "setuptools.build_meta"\n' > "$node_repo/pyproject.toml"
git -C "$node_repo" add pyproject.toml
run_gen "$node_repo"
assert_array_contains "$node_pkg" depends nodejs 0

# A Makefile without an install rule does not hide the manifest that installs the project.
(
    export LIB_INSTALL_DIR="$ROOT/lib" color_enabled=0
    # shellcheck source=../lib/project-metadata.sh
    source "$ROOT/lib/project-metadata.sh"
    pep517='[build-system]\nrequires = ["setuptools"]\nbuild-backend = "setuptools.build_meta"\n'
    helper='.DEFAULT_GOAL := help\nhelp:\n\t@true\ntest:\n\t@true\nlint:\n\t@true\n'
    build='all: app\napp:\n\ttrue\n'
    install='test:\n\t@true\ninstall:\n\ttrue\n'
    # Usage: expect_choice <expected> <Makefile text or empty> <manifest> [text] [other file...]
    expect_choice() {
        local dir got file
        dir="$(mktemp -d "$tmp/choice.XXXXXX")" || exit 1
        git -C "$dir" init -q
        echo dist/ > "$dir/.git/info/exclude"
        [[ -z "$2" ]] || printf '%b' "$2" > "$dir/Makefile"
        for file in "${@:5}"; do
            mkdir -p "$(dirname "$dir/$file")"
            : > "$dir/$file"
        done
        printf '%b' "${4:-}" > "$dir/$3"
        git -C "$dir" add -A
        got="$(detect_buildsys "$dir")"
        [[ "$got" == "$1" ]] || { printf 'expected %s, got %s for %s beside the Makefile:\n%b' "$1" "$got" "$3" "$2"; exit 1; }
    }
    for text in "$helper" "$build"; do
        expect_choice python-pep517 "$text" pyproject.toml "$pep517"
        expect_choice python "$text" setup.py
        expect_choice node "$text" package.json '{"bin": "cli.js"}'
        expect_choice node "$text" package.json '{"directories": {"bin": "bin"}}'
        expect_choice rust "$text" Cargo.toml
        expect_choice go "$text" go.mod
        expect_choice meson "$text" meson.build
        expect_choice cmake "$text" CMakeLists.txt
        # These install nothing themselves.
        expect_choice make "$text" package.json '{"devDependencies": {"eslint": "9"}}'
        # npm init writes a main whose file may not exist.
        expect_choice make "$text" package.json '{"main": "index.js"}'
        expect_choice node "$text" package.json '{"main": "index.js"}' index.js
        expect_choice make "$text" pyproject.toml '[tool.ruff]\n'
        expect_choice make "$text" configure.ac
        expect_choice make "$text" README.md
    done
    expect_choice make "$install" pyproject.toml "$pep517"
    expect_choice make "$install" setup.py
    expect_choice make "$install" package.json '{"bin": "cli.js"}'
    expect_choice make "$install" Cargo.toml
    expect_choice make "$install" go.mod
    expect_choice make "$install" meson.build
    # A package.json with developer tools alone does not hide the manifest of a compiled project.
    tools='{"private": true, "devDependencies": {"prettier": "3"}}'
    expect_choice autotools "" package.json "$tools" configure.ac
    expect_choice make "$build" package.json '{"private":true,"main":"docs.js"}' docs.js
    expect_choice node "" package.json "$tools"
    for text in "" "$helper"; do
        for row in 'rust|Cargo.toml' 'go|go.mod' 'meson|meson.build'; do
            expect_choice "${row%%|*}" "$text" package.json "$tools" "${row#*|}"
            expect_choice node "$text" package.json '{"bin": "cli.js"}' "${row#*|}"
            expect_choice node "$text" package.json '{"main": "index.js"}' "${row#*|}" index.js
            expect_choice node "$text" package.json '{"main": "./lib/index"}' "${row#*|}" lib/index.js
            expect_choice node "$text" package.json '{"main": "lib"}' "${row#*|}" lib/index.js
            # Neither what a build left behind nor a directory of other files is a main.
            expect_choice "${row%%|*}" "$text" package.json '{"main": "dist/index.js"}' "${row#*|}" dist/index.js
            expect_choice "${row%%|*}" "$text" package.json '{"main": "src"}' "${row#*|}" src/main.rs
        done
    done
    expect_choice make "$install" package.json "$tools" Cargo.toml
) || exit 1

# 5. Placeholder invalid Cargo.toml/package.json falls back cleanly without failing; tr_TR locale check when available
bad_repo="$(new_repo bad-manifests)"
printf 'x\n' > "$bad_repo/Cargo.toml"
printf 'x\n' > "$bad_repo/package.json"
git -C "$bad_repo" add Cargo.toml package.json
tr_loc="$(LC_ALL=C grep -im1 '^tr_TR\.utf-\?8$' < <(locale -a 2>/dev/null) || true)"
if [[ -z "$tr_loc" ]]; then
    printf 'SKIP: tr_TR.UTF-8 unavailable, invalid-manifest fallback row runs under C only\n'
fi
run_gen "$bad_repo" "${tr_loc:-C}"
if ! (
    pkgdesc=""
    # shellcheck disable=SC1090
    source "$bad_repo/aur/PKGBUILD.0" || exit 1
    [[ "$pkgdesc" == "Fallback readme summary." ]]
); then
    echo "invalid manifests broke fallback description"
    cat "$bad_repo/aur/PKGBUILD.0"
    exit 1
fi

# 6. Guide row: generation picks npm ci / --locked only for a lock file in the Git
# index (release archives carry tracked files only), so every guide line naming
# either command must say the lock file is tracked, not merely present.
if [[ -d "$ROOT/doc" ]]; then
    lock_lines=""
    for guide in "$ROOT"/doc/AUR.md "$ROOT"/doc/PKGBUILD-GENERATION.md; do
        while IFS= read -r line; do
            [[ "$line" == *'`npm ci`'* || "$line" == *'--locked`'* ]] || continue
            if [[ "$line" != *"tracked by Git"* || "$line" =~ (is[[:space:]]+present|[[:space:]]exists)([[:space:]]|[[:punct:]]) ]]; then
                lock_lines+="${guide#"$ROOT"/}: $line"$'\n'
            fi
        done <"$guide"
    done
    if [[ -n "$lock_lines" ]]; then
        printf 'a guide line naming npm ci or --locked does not say the lock file is tracked by Git:\n%s' "$lock_lines"
        exit 1
    fi
else
    printf 'SKIP: doc/ absent (exported source tree), lock-file guide row not run\n'
fi

# 7. Guide rows: doc/AUR.md must describe the generated Rust, Node.js and Go
# recipes (jq + .aurgen-cargo-executable, npm pack, go list), not the old ones.
if [[ -f "$ROOT/doc/AUR.md" ]]; then
    recipe_errors=""
    rust_row=$(grep -F -- '- **Rust**: `build()`' "$ROOT/doc/AUR.md" || true)
    node_row=$(grep -F -- '- **Node.js**: `build()`' "$ROOT/doc/AUR.md" || true)
    go_row=$(grep -F -- '- **Go**: `build()`' "$ROOT/doc/AUR.md" || true)
    cargo_row=$(grep -F -- '- `Cargo.toml` → ' "$ROOT/doc/AUR.md" || true)
    [[ "$rust_row" == *'`jq`'* && "$rust_row" == *'.aurgen-cargo-executable'* &&
        "$rust_row" != *'target/release/'* ]] ||
        recipe_errors+="Rust row lacks jq/.aurgen-cargo-executable: $rust_row"$'\n'
    [[ "$rust_row" == *'adds `jq` to `makedepends` whenever Rust is the selected build system'* ]] ||
        recipe_errors+="Rust row does not say the Rust recipe adds jq: $rust_row"$'\n'
    # Detection reports rust alone for Cargo.toml; jq comes from the recipe.
    [[ "$cargo_row" == '- `Cargo.toml` → `rust`' ]] ||
        recipe_errors+="Cargo.toml detection row is not plain rust: $cargo_row"$'\n'
    [[ "$node_row" == *'`npm pack'* && "$node_row" == *'--include-workspace-root'* &&
        "$node_row" != *'--prefix "$pkgdir/usr" .`'* ]] ||
        recipe_errors+="Node.js row lacks npm pack: $node_row"$'\n'
    [[ "$go_row" == *'`go list`'* && "$go_row" != *'go build -o "${pkgname%-git}" .`'* ]] ||
        recipe_errors+="Go row lacks go list: $go_row"$'\n'
    if [[ -n "$recipe_errors" ]]; then
        printf 'doc/AUR.md describes stale Rust/Node.js/Go recipes:\n%s' "$recipe_errors"
        exit 1
    fi
else
    printf 'SKIP: doc/AUR.md absent (exported source tree), recipe guide rows not run\n'
fi
