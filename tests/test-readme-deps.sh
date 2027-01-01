#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.
#
# README detection keeps Arch package names from pacman -S and from
# requirement lists. Flags and apt/yum/brew names are not makedepends.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-readme-deps.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export AURGEN_ERROR_LOG="$tmp/err.log"
: > "$AURGEN_ERROR_LOG"

fail() {
    echo "$1"
    exit 1
}

# detect_readme_deps prints a trailing space. Compare the list, then reject flags.
assert_deps() {
    local got="$1"
    local expected="$2"
    local tok
    local -a toks=()
    if [[ "$got" != "$expected" ]]; then
        echo "expected [$expected], got [$got]"
        exit 1
    fi
    read -ra toks <<< "$got"
    for tok in "${toks[@]}"; do
        if [[ "$tok" == -* ]]; then
            echo "flag token: $tok"
            exit 1
        fi
    done
}

run_detect() {
    local repo="$1"
    if ! (
        export PROJECT_ROOT="$repo"
        export AURGEN_MODE=test
        export color_enabled=0
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/detect-deps.sh
        source "$ROOT/lib/detect-deps.sh"
        detect_readme_deps
    ) >"$tmp/out" 2>"$tmp/err"; then
        echo "detect_readme_deps failed"
        cat "$tmp/err"
        exit 1
    fi
}

repo="$tmp/pacman"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
sudo pacman -S cmake qt6-base
sudo apt install libqt6-dev
sudo yum install qt6-qtbase-devel
brew install qt@6
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "cmake qt6-base "

repo="$tmp/requirements"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
## Requirements
- meson
- ninja
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "meson ninja "

# Capitalized requirement words meet the lowercase exclusion list and package names.
repo="$tmp/capitalized"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
## Requirements
- Linux
- Meson
- jq
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "jq meson "

# A Turkish locale must still recognise headings that start with I and package names with i.
tr_loc="$(LC_ALL=C grep -im1 '^tr_TR\.utf-\?8$' < <(locale -a 2>/dev/null) || true)"
if [[ -n "$tr_loc" ]]; then
    repo="$tmp/tr-install"
    mkdir -p "$repo"
    printf '%s\n' '## Installation' '- jq' '- ninja' > "$repo/README.md"
    LC_ALL=tr_TR.UTF-8 run_detect "$repo"
    assert_deps "$(cat "$tmp/out")" "jq ninja "
else
    printf 'SKIP: tr_TR.UTF-8 unavailable, Turkish-locale README heading rows not run\n'
fi

# Required/Optional backticks count only inside a dependency section. Outside one,
# an "Optional" doc-table row must not pull in its neighbour row's `lint`.
repo="$tmp/explicit"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
## Requirements
Required:
- `meson`

## Documentation
| [docs/installation.md](docs/installation.md) | AURGen packaging flow and the `lint` target |
| [docs/qualification.md](docs/qualification.md) | Optional container qualification (`tests/qualify-container.sh`) |
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "meson "

# A "Required:" line list counts only inside a dependency section too.
repo="$tmp/required-list"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
## Requirements
Required:
meson (1.0+), ninja

## Usage
Required:
foo bar
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "meson ninja "

# Names written on the Required: line itself count.
repo="$tmp/required-same-line"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
## Requirements
Required: meson (1.0+), ninja
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "meson ninja "

# One letter in a sentence is not a package.
repo="$tmp/required-sentence"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
## Requirements
Required: a C compiler, ninja
EOF
run_detect "$repo"
[[ " $(cat "$tmp/out") " != *" "[a-z]" "* ]] || fail "one letter became a package: [$(cat "$tmp/out")]"
grep -qw ninja "$tmp/out" || fail "a sentence hid the next name: [$(cat "$tmp/out")]"

# Every backticked Required name counts. Optional names are not makedepends.
repo="$tmp/required-backticks"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
## Requirements
Required: `cmake`, `ninja`
Optional: `doxygen`
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "cmake ninja "

# "Required packages:" is a label as a whole, with the names after it or below it.
repo="$tmp/required-label"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
## Dependencies
Required packages: `cmake`, `ninja`
**Required build tools:** `meson`, `pkgconf`

Required tools:
- autoconf

Required gettext: for the translations
EOF
run_detect "$repo"
for dep in cmake ninja meson autoconf gettext; do
    grep -qw -- "$dep" "$tmp/out" || fail "a Required label lost $dep: [$(cat "$tmp/out")]"
done
! grep -qwE 'packages|tools|build|for' "$tmp/out" || fail "a Required label became a package: [$(cat "$tmp/out")]"

# A section label is not a package name.
repo="$tmp/dependencies-label"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
## Installation
Dependencies:
- meson
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "meson "

# Tool names in install prose and commands are runtime tools, not makedepends.
repo="$tmp/install-prose"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
## Installation
- meson

Install jq and gpg
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "meson "

# Prose labels like "Important:" or "First:" must not become dependencies.
repo="$tmp/prose-labels"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
## Installation
Important: run as root
First: clone the repo
- meson
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "meson "

# List items with a description after a colon still count.
repo="$tmp/list-colon-desc"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
## Requirements
- meson: build system
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "meson "

repo="$tmp/flags"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
sudo pacman -S --needed zlib
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "zlib "

repo="$tmp/package-names"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
sudo pacman -S --needed gtkmm-4.0 fmt libsigc++ @scope .hidden foo>=1.2 zstd.
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "@scope fmt foo gtkmm-4.0 libsigc++ zstd "

repo="$tmp/optional-block"
mkdir -p "$repo"
cat > "$repo/README.md" <<'EOF'
## Requirements
Required: cmake, ninja

On Ubuntu, install the dependencies with:
```sh
sudo apt install cmake ninja-build
```
Optional:
- doxygen
- `graphviz`
Required:
- `gtkmm-4.0`
Optional: extra
- rsync
Required: meson
sudo apt-get install libtool-dev
Required:
dnf install python3-devel
Required: yum install qt6-qtbase-devel
Required: zypper install gcc-c++
Required: `brew` install qt@6
Required: apk add build-base
Required: port install pkgconfig
EOF
run_detect "$repo"
assert_deps "$(cat "$tmp/out")" "cmake gtkmm-4.0 meson ninja "


# Presence checks read the whole file list: under pipefail an early-exiting
# grep -q made the producer die of SIGPIPE on a long list and hid the match.
repo="$tmp/many-ts"
mkdir -p "$repo/src"
git -C "$repo" init -q
for i in $(seq 1 600); do
    : > "$repo/src/component-with-a-fairly-long-file-name-$i.ts"
done
git -C "$repo" add src
git -C "$repo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
if ! (
    export PROJECT_ROOT="$repo"
    export AURGEN_MODE=test
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh"
    # lib/project-metadata.sh defines the real filter; every file here is a source.
    filter_pkgbuild_sources() { cat; }
    detect_makedepends
) >"$tmp/many.out" 2>"$tmp/many.err"; then
    echo "detect_makedepends failed"
    cat "$tmp/many.err"
    exit 1
fi
grep -qw typescript "$tmp/many.out" || fail "600 tracked .ts files did not give typescript: [$(cat "$tmp/many.out")]"

# Script text must not be scanned for makedepends: comment mentions like
# "# curl is not used" are not build dependencies.
repo="$tmp/script-comment"
mkdir -p "$repo"
git -C "$repo" init -q
cat > "$repo/script.sh" <<'EOF'
# curl is not used
EOF
git -C "$repo" add script.sh
git -C "$repo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
if ! (
    export PROJECT_ROOT="$repo"
    export AURGEN_MODE=test
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh"
    # lib/project-metadata.sh defines the real filter; every file here is a source.
    filter_pkgbuild_sources() { cat; }
    detect_makedepends
) >"$tmp/script.out" 2>"$tmp/script.err"; then
    echo "detect_makedepends failed"
    cat "$tmp/script.err"
    exit 1
fi
if grep -qw curl "$tmp/script.out"; then
    fail "expected no curl in makedepends: [$(cat "$tmp/script.out")]"
fi

# A caller that sources only helpers.sh and detect-deps.sh, with no filter stub,
# gets the real source filter at load, before any detect function runs: a tracked
# main.c gives gcc, and build/gen.c, which the filter drops, does not.
standalone_makedepends() {
    local repo="$1"
    (
        export PROJECT_ROOT="$repo"
        export AURGEN_MODE=test
        export color_enabled=0
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/detect-deps.sh
        source "$ROOT/lib/detect-deps.sh"
        for fn in filter_pkgbuild_sources pkg_shipped_source_files pyproject_is_pep517; do
            if ! declare -F "$fn" >/dev/null; then
                echo "$fn was not defined when detect-deps.sh finished loading" >&2
                exit 2
            fi
        done
        detect_makedepends
    )
}
repo="$tmp/standalone-c"
mkdir -p "$repo"
git -C "$repo" init -q
printf 'int main(void) { return 0; }\n' > "$repo/main.c"
git -C "$repo" add main.c
git -C "$repo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
standalone_makedepends "$repo" >"$tmp/standalone-c.out" 2>"$tmp/standalone-c.err" \
    || fail "standalone detect_makedepends failed: $(cat "$tmp/standalone-c.err")"
grep -qw gcc "$tmp/standalone-c.out" || fail "standalone detect_makedepends missed gcc for main.c: [$(cat "$tmp/standalone-c.out")]"
if grep -q 'command not found' "$tmp/standalone-c.err"; then
    fail "standalone detect_makedepends wrote 'command not found': $(cat "$tmp/standalone-c.err")"
fi
git -C "$repo" mv main.c main.C
got="$(standalone_makedepends "$repo")" || fail "detect_makedepends failed for main.C"
grep -qw gcc <<< "$got" || fail "standalone detect_makedepends missed gcc for main.C: [$got]"

repo="$tmp/standalone-build"
mkdir -p "$repo/build"
git -C "$repo" init -q
printf 'int main(void) { return 0; }\n' > "$repo/build/gen.c"
git -C "$repo" add build/gen.c
git -C "$repo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
standalone_makedepends "$repo" >"$tmp/standalone-build.out" 2>"$tmp/standalone-build.err" \
    || fail "standalone detect_makedepends failed: $(cat "$tmp/standalone-build.err")"
if grep -qw gcc "$tmp/standalone-build.out"; then
    fail "standalone detect_makedepends kept build/gen.c, which the filter drops: [$(cat "$tmp/standalone-build.out")]"
fi
if grep -q 'command not found' "$tmp/standalone-build.err"; then
    fail "standalone detect_makedepends wrote 'command not found': $(cat "$tmp/standalone-build.err")"
fi

# Beside the manifest of a compiled project a package.json of developer tools gives npm only when
# the build runs it.
# Usage: expect_npm <lines that name npm> <case> ["<file> <text>"...]
expect_npm() {
    local repo file
    repo="$(mktemp -d "$tmp/npm.XXXXXX")" || exit 1
    git -C "$repo" init -q
    printf '{"devDependencies": {"prettier": "3"}}\n' > "$repo/package.json"
    for file in "${@:3}"; do
        mkdir -p "$(dirname "$repo/${file%% *}")"
        printf '%s\n' "${file#* }" > "$repo/${file%% *}"
    done
    git -C "$repo" add -A
    standalone_makedepends "$repo" >|"$tmp/npm.out" 2>|"$tmp/npm.err" || fail "detect_makedepends failed for $2: $(cat "$tmp/npm.err")"
    [[ "$(grep -cw npm "$tmp/npm.out")" == "$1" ]] || fail "npm for $2, expected $1: [$(cat "$tmp/npm.out")]"
}
expect_npm 1 "a package.json alone"
for manifest in Cargo.toml go.mod meson.build; do
    expect_npm 0 "$manifest beside developer tools" "$manifest #"
    # A configured line may run npm itself, or a script or make that does.
    for name in PKG_PREPARE PKG_BUILD PKG_CHECK PKG_POST_PACKAGE; do
        declare "$name=./web.sh"
        expect_npm 1 "$manifest and a configured $name" "$manifest #"
        unset "$name"
    done
    for PKG_CHECK in true false; do expect_npm 0 "$manifest and check: $PKG_CHECK" "$manifest #"; done
    unset PKG_CHECK
done
expect_npm 0 "a build.rs that runs another tool" 'Cargo.toml #' 'crates/ui/build.rs Command::new("pnpm");'
expect_npm 1 "a build.rs that runs npm" 'Cargo.toml #' 'crates/ui/build.rs Command::new("npm").arg("ci");'
expect_npm 1 "a meson.build that runs npx" "meson.build subdir('ui')" "ui/meson.build find_program('npx')"

# Direct unit tests for lib/exclude-words.sh (guard and stopword list invariants).
if bash "$ROOT/lib/exclude-words.sh" >"$tmp/ew-direct.out" 2>"$tmp/ew-direct.err"; then
    fail "lib/exclude-words.sh should refuse direct execution"
fi
grep -Fq 'must be sourced, not executed' "$tmp/ew-direct.err" || fail "lib/exclude-words.sh guard message missing"

if ! (
    export LC_ALL=C
    # shellcheck source=../lib/exclude-words.sh
    source "$ROOT/lib/exclude-words.sh"
    mapfile -t words < <(get_exclude_words)
    (( ${#words[@]} >= 100 )) || exit 1
    declare -A seen=()
    for w in "${words[@]}"; do
        [[ -n "$w" && "$w" =~ ^[a-z0-9_-]+$ ]] || exit 2
        seen["$w"]=1
    done
    for must_have in linux pacman apt yum brew github install readme pkgbuild; do
        [[ -n "${seen[$must_have]:-}" ]] || exit 3
    done
); then
    fail "lib/exclude-words.sh unit assertions failed"
fi

echo "ok"
