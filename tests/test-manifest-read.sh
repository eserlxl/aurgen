#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.
#
# Direct tests for lib/manifest-read.sh: the direct-execution guard, standalone loading
# under every LIB_INSTALL_DIR mode, and unit contracts of its eight manifest readers.
# tests/test-pyproject.sh and tests/test-description.sh cover them through their callers.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
# An empty tmp would create HOME and the XDG directories under the root.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-manifest-read.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
unset BASH_ENV ENV LIB_INSTALL_DIR

lib="$ROOT/lib/manifest-read.sh"

fail() {
    printf '%s\n' "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat "$2"
    fi
    exit 1
}

# 1. Executing the library refuses with the sourcing-required message and runs nothing else.
rc=0
bash "$lib" >"$tmp/exec.out" 2>"$tmp/exec.err" || rc=$?
(( rc != 0 )) || fail "executing lib/manifest-read.sh directly succeeded"
[[ ! -s "$tmp/exec.out" ]] || fail "executing lib/manifest-read.sh wrote to stdout" "$tmp/exec.out"
[[ "$(cat "$tmp/exec.err")" == "This script is a library and must be sourced, not executed." ]] \
    || fail "executing lib/manifest-read.sh printed the wrong refusal" "$tmp/exec.err"

# 2. Standalone loading. A fresh bash sources the library and prints the functions it
# added. With no map_tool_to_package defined it loads tool-mapping.sh from LIB_INSTALL_DIR,
# or from the library's own directory when LIB_INSTALL_DIR is unset, empty or lacks the file;
# it never pulls in project-metadata.sh or detect-deps.sh. A stub defined first is kept.
readers="_package_json_description
_pyproject_backend_to_pkg
_pyproject_marker_excludes_linux
_pyproject_pep508_name
_toml_extract
pyproject_is_compiled
pyproject_is_pep517
pyproject_readme_path"
with_mapping="$(printf '%s\nmap_tool_to_package\n' "$readers" | LC_ALL=C sort)"

# Usage: load_child <stub:0|1> <library path> [VAR=value ...]; run from $tmp/cwd.
# Prints the added functions, then "map=<map_tool_to_package python-setuptools>" and
# "backend=<_pyproject_backend_to_pkg hatchling.build>".
load_child() {
    local stub="$1" path="$2"
    shift 2
    (
        cd "$tmp/cwd" || exit 1
        env "$@" bash --noprofile --norc -c '
            fns() { declare -F | while read -r _ _ name; do printf "%s\n" "$name"; done | LC_ALL=C sort; }
            if [[ "$1" == 1 ]]; then
                map_tool_to_package() { printf "stub:%s\n" "$1"; }
            fi
            before="$(fns)"
            # shellcheck disable=SC1090
            source "$2" || exit 1
            after="$(fns)"
            LC_ALL=C comm -13 <(printf "%s\n" "$before") <(printf "%s\n" "$after")
            printf "map=%s\n" "$(map_tool_to_package python-setuptools)"
            printf "backend=%s\n" "$(_pyproject_backend_to_pkg hatchling.build)"
        ' _ "$stub" "$path"
    )
}

mkdir -p "$tmp/cwd" "$tmp/empty-lib" "$tmp/decoy-lib"
cat > "$tmp/decoy-lib/tool-mapping.sh" <<'EOF'
map_tool_to_package() { printf 'decoy:%s\n' "$1"; }
EOF

# Usage: check_load <label> <stub:0|1> <expected functions> <expected map> <expected backend> <path> [VAR=value ...]
check_load() {
    local label="$1" stub="$2" fns="$3" map="$4" backend="$5" path="$6" expected rc=0
    shift 6
    expected="$(printf '%s\nmap=%s\nbackend=%s' "$fns" "$map" "$backend")"
    load_child "$stub" "$path" "$@" >"$tmp/load.out" 2>"$tmp/load.err" || rc=$?
    (( rc == 0 )) || fail "sourcing lib/manifest-read.sh failed ($label, rc=$rc)" "$tmp/load.err"
    [[ ! -s "$tmp/load.err" ]] || fail "sourcing lib/manifest-read.sh wrote to stderr ($label)" "$tmp/load.err"
    [[ "$(cat "$tmp/load.out")" == "$expected" ]] || {
        printf 'Expected:\n%s\nGot:\n' "$expected"
        fail "standalone lib/manifest-read.sh loaded the wrong functions ($label)" "$tmp/load.out"
    }
}

check_load "LIB_INSTALL_DIR=\$ROOT/lib" 0 "$with_mapping" python-setuptools python-hatchling \
    "$lib" LIB_INSTALL_DIR="$ROOT/lib"
check_load "LIB_INSTALL_DIR unset" 0 "$with_mapping" python-setuptools python-hatchling \
    "$lib" -u LIB_INSTALL_DIR
check_load "LIB_INSTALL_DIR empty string" 0 "$with_mapping" python-setuptools python-hatchling \
    "$lib" LIB_INSTALL_DIR=
check_load "LIB_INSTALL_DIR without tool-mapping.sh" 0 "$with_mapping" python-setuptools python-hatchling \
    "$lib" LIB_INSTALL_DIR="$tmp/empty-lib"
check_load "LIB_INSTALL_DIR missing" 0 "$with_mapping" python-setuptools python-hatchling \
    "$lib" LIB_INSTALL_DIR="$tmp/no-such-dir"
check_load "relative path, LIB_INSTALL_DIR unset" 0 "$with_mapping" python-setuptools python-hatchling \
    "$(realpath --relative-to="$tmp/cwd" "$lib")" -u LIB_INSTALL_DIR
# LIB_INSTALL_DIR's tool-mapping.sh wins over the sibling copy when it exists.
check_load "LIB_INSTALL_DIR with its own tool-mapping.sh" 0 "$with_mapping" decoy:python-setuptools decoy:python-hatchling \
    "$lib" LIB_INSTALL_DIR="$tmp/decoy-lib"
# A map_tool_to_package defined before sourcing is kept, whatever LIB_INSTALL_DIR says.
check_load "stub, LIB_INSTALL_DIR=\$ROOT/lib" 1 "$readers" stub:python-setuptools stub:python-hatchling \
    "$lib" LIB_INSTALL_DIR="$ROOT/lib"
check_load "stub, LIB_INSTALL_DIR without tool-mapping.sh" 1 "$readers" stub:python-setuptools stub:python-hatchling \
    "$lib" LIB_INSTALL_DIR="$tmp/empty-lib"
check_load "stub, LIB_INSTALL_DIR with its own tool-mapping.sh" 1 "$readers" stub:python-setuptools stub:python-hatchling \
    "$lib" LIB_INSTALL_DIR="$tmp/decoy-lib"

# 3. Unit contracts. Source the library here for the rows below; it turns on set -e,
# which the rows must not inherit.
# shellcheck source=../lib/manifest-read.sh
source "$lib" || fail "sourcing lib/manifest-read.sh failed"
set +e

# Usage: expect <label> <expected rc> <expected stdout> <command...>; stderr must stay empty.
expect() {
    local label="$1" want_rc="$2" want_out="$3" rc=0 out
    shift 3
    out="$("$@" 2>"$tmp/unit.err")" || rc=$?
    [[ ! -s "$tmp/unit.err" ]] || fail "$label: wrote to stderr" "$tmp/unit.err"
    (( rc == want_rc )) || fail "$label: rc=$rc, want $want_rc (stdout: $out)"
    [[ "$out" == "$want_out" ]] || fail "$(printf '%s: wrong output\nExpected:\n%s\nGot:\n%s' "$label" "$want_out" "$out")"
}

# Usage: toml <name> <lines...>; prints the path of $tmp/toml/<name>.toml holding the lines.
toml() {
    local file="$tmp/toml/$1.toml"
    shift
    mkdir -p "$tmp/toml"
    printf '%s\n' "$@" > "$file"
    printf '%s\n' "$file"
}

# Usage: pyroot <name> <lines...>; prints a directory whose pyproject.toml holds the lines.
pyroot() {
    local dir="$tmp/roots/$1"
    shift
    mkdir -p "$dir"
    printf '%s\n' "$@" > "$dir/pyproject.toml"
    printf '%s\n' "$dir"
}

# --- pyproject_is_pep517 ---
expect "is_pep517: missing file" 1 "" pyproject_is_pep517 "$tmp/none.toml"
expect "is_pep517: [build-system]" 0 "" pyproject_is_pep517 "$(toml pep-bs '[build-system]' 'requires = []')"
expect "is_pep517: indented [project] with comment" 0 "" \
    pyproject_is_pep517 "$(toml pep-proj '  [project]   # metadata' 'name = "x"')"
expect "is_pep517: only [tool.poetry]" 1 "" pyproject_is_pep517 "$(toml pep-poetry '[tool.poetry]' 'name = "x"')"
expect "is_pep517: subtable only" 1 "" pyproject_is_pep517 "$(toml pep-sub '[project.urls]' 'home = "x"')"
expect "is_pep517: header with trailing text" 1 "" pyproject_is_pep517 "$(toml pep-junk '[project] name = "x"')"
expect "is_pep517: commented-out header" 1 "" pyproject_is_pep517 "$(toml pep-comment '# [build-system]')"

# --- _toml_extract ---
expect "toml: missing file" 0 "" _toml_extract "$tmp/none.toml" project name scalar
t="$(toml basic \
    '# name = "commented"' \
    '[tool.other]' \
    'name = "other"' \
    '[project] # metadata' \
    'name = "demo"   # trailing comment' \
    "license = 'GPL # not a comment \\n'" \
    'url = "https://example.com/#frag"' \
    'quoted = "say \"hi\"\tthere"' \
    'empty = ""' \
    '[[project.authors]]' \
    'version = "9.9"')"
expect "toml: scalar in its section" 0 demo _toml_extract "$t" project name scalar
expect "toml: same key in another section" 0 other _toml_extract "$t" tool.other name scalar
expect "toml: literal string keeps # and backslash" 0 'GPL # not a comment \n' _toml_extract "$t" project license scalar
expect "toml: # inside a basic string" 0 "https://example.com/#frag" _toml_extract "$t" project url scalar
expect "toml: escapes in a basic string" 0 'say "hi" there' _toml_extract "$t" project quoted scalar
expect "toml: empty string prints nothing" 0 "" _toml_extract "$t" project empty scalar
expect "toml: absent key" 0 "" _toml_extract "$t" project missing scalar
expect "toml: key under an array-of-tables header is not in [project]" 0 "" _toml_extract "$t" project version scalar
expect "toml: array-of-tables header is not a plain section" 0 "" _toml_extract "$t" project.authors version scalar
t="$(toml multiline \
    '[project]' \
    'description = """' \
    'First line' \
    'second line' \
    '"""' \
    "summary = '''raw \\d" \
    "text'''" \
    'name = "after"')"
expect "toml: multi-line basic string joins lines" 0 "First line second line" _toml_extract "$t" project description scalar
expect "toml: multi-line literal string" 0 'raw \d text' _toml_extract "$t" project summary scalar
expect "toml: key after a multi-line string" 0 after _toml_extract "$t" project name scalar
t="$(toml lists \
    '[build-system]' \
    'requires = [' \
    '    "setuptools>=61",  # build tool' \
    "    'wheel'," \
    '    # "commented>=1",' \
    '    "maturin[patchelf]>=1; sys_platform == '"'"'linux'"'"'",' \
    ']' \
    'build-backend = "setuptools.build_meta"' \
    '[project]' \
    'requires = ["inline-a", "inline-b"]  # same key, other section' \
    'keywords = []')"
expect "toml: multi-line list with comments" 0 "$(printf '%s\n' 'setuptools>=61' wheel \
    "maturin[patchelf]>=1; sys_platform == 'linux'")" _toml_extract "$t" build-system requires list
expect "toml: inline list in another section" 0 "$(printf '%s\n' inline-a inline-b)" \
    _toml_extract "$t" project requires list
expect "toml: empty list" 0 "" _toml_extract "$t" project keywords list
expect "toml: scalar after a multi-line list" 0 setuptools.build_meta _toml_extract "$t" build-system build-backend scalar
t="$(toml quoted-headers \
    '[project]' \
    'name = "demo"' \
    '[tool.hatch.envs."py3.12"]  # quoted key' \
    'description = "hatch env"' \
    'dependencies = ["pytest"]' \
    '[project.entry-points."sphinx.html_themes"]' \
    'description = "entry point"' \
    "[[tool.hatch.envs.'all'.matrix]]" \
    'dependencies = ["coverage"]' \
    '[ project . urls ]' \
    'Homepage = "https://example.com"' \
    '[package]' \
    'description = "crate"' \
    "[target.'cfg(unix)'.dependencies]" \
    'description = "unix"')"
expect "toml: quoted table header ends [project] for scalars" 0 "" _toml_extract "$t" project description scalar
expect "toml: quoted table header ends [project] for lists" 0 "" _toml_extract "$t" project dependencies list
expect "toml: [project] before quoted headers still extracts" 0 demo _toml_extract "$t" project name scalar
expect "toml: spaced dotted header names its section" 0 https://example.com \
    _toml_extract "$t" project.urls Homepage scalar
expect "toml: [package] before a quoted header keeps its own key" 0 crate _toml_extract "$t" package description scalar
t="$(toml cargo-quoted \
    '[package]' \
    'name = "demo"' \
    "[target.'cfg(unix)'.dependencies]" \
    'description = "unix"')"
expect "toml: quoted Cargo target header ends [package]" 0 "" _toml_extract "$t" package description scalar

# --- pyproject_readme_path ---
expect "readme: no pyproject.toml" 0 "" pyproject_readme_path "$tmp/roots/none"
r="$(pyroot hatch-string '[build-system]' 'build-backend = "hatchling.build"' '[project]' 'readme = "README.md"')"
expect "readme: hatchling string form" 0 README.md pyproject_readme_path "$r"
r="$(pyroot hatch-inline '[build-system]' 'build-backend = "hatchling.build"' '[project]' \
    'readme = {content-type = "text/x-rst", file = "docs/README.rst"}')"
expect "readme: inline table file key" 0 docs/README.rst pyproject_readme_path "$r"
r="$(pyroot flit-table '[build-system]' 'build-backend = "flit_core.buildapi"' '[project]' 'name = "x"' \
    '[project.readme]' 'file = "./README.txt"' 'content-type = "text/plain"')"
expect "readme: [project.readme] table, ./ stripped" 0 README.txt pyproject_readme_path "$r"
r="$(pyroot pdm-up '[build-system]' 'build-backend = "pdm.backend"' '[project]' 'readme = "../README.md"')"
expect "readme: path with .. skipped" 0 "" pyproject_readme_path "$r"
r="$(pyroot pdm-abs '[build-system]' 'build-backend = "pdm.backend"' '[project]' 'readme = "/etc/README"')"
expect "readme: absolute path skipped" 0 "" pyproject_readme_path "$r"
r="$(pyroot setuptools '[build-system]' 'build-backend = "setuptools.build_meta"' '[project]' 'readme = "README.md"')"
expect "readme: setuptools prints nothing" 0 "" pyproject_readme_path "$r"
r="$(pyroot no-backend '[project]' 'readme = "README.md"')"
expect "readme: no build backend prints nothing" 0 "" pyproject_readme_path "$r"
r="$(pyroot poetry-list '[build-system]' 'build-backend = "poetry.core.masonry.api"' \
    '[tool.poetry]' 'readme = [' '    "README.md",  # main' "    'CHANGES.md'," ']')"
expect "readme: poetry multi-line list" 0 "$(printf '%s\n' README.md CHANGES.md)" pyproject_readme_path "$r"
r="$(pyroot poetry-project '[tool.poetry]' 'readme = "POETRY.md"' \
    '[build-system]' 'build-backend = "poetry.core.masonry.api"' '[project]' 'readme = "PROJECT.md"')"
expect "readme: [project] readme wins over [tool.poetry]" 0 PROJECT.md pyproject_readme_path "$r"
r="$(pyroot hatch-poetry '[build-system]' 'build-backend = "hatchling.build"' '[tool.poetry]' 'readme = "POETRY.md"')"
expect "readme: [tool.poetry] ignored for hatchling" 0 "" pyproject_readme_path "$r"

# --- _package_json_description ---
pj() {
    local file="$tmp/pkg/$1.json"
    mkdir -p "$tmp/pkg"
    printf '%s\n' "$2" > "$file"
    printf '%s\n' "$file"
}
expect "package.json: missing file" 0 "" _package_json_description "$tmp/pkg/none.json"
if command -v jq >/dev/null 2>&1; then
    expect "package.json: plain description" 0 "A demo tool" \
        _package_json_description "$(pj plain '{"description": "A demo tool"}')"
    expect "package.json: newlines become spaces, ends trimmed" 0 "First line second line" \
        _package_json_description "$(pj multi '{"description": "\n  First line\nsecond line\r\n  "}')"
    expect "package.json: carriage return becomes a space" 0 "a b" \
        _package_json_description "$(pj cr '{"description": "a\rb"}')"
    expect "package.json: whitespace-only description" 0 "" \
        _package_json_description "$(pj blank '{"description": " \n\t "}')"
    expect "package.json: non-string description" 0 "" \
        _package_json_description "$(pj number '{"description": 42}')"
    expect "package.json: no description" 0 "" _package_json_description "$(pj none '{"name": "x"}')"
    expect "package.json: invalid JSON" 0 "" _package_json_description "$(pj broken '{"description": ')"
fi
# Without jq on PATH it prints nothing and succeeds.
expect "package.json: jq missing" 0 "" \
    bash --noprofile --norc -c 'source "$1" && PATH="$3" _package_json_description "$2"' \
    _ "$lib" "$(pj nojq '{"description": "A demo tool"}')" "$tmp/no-bin"

# --- _pyproject_marker_excludes_linux ---
# Its callers (_pyproject_pep508_name) pin LC_ALL=C before the ${1,,} fold; do the same here so a
# Turkish login locale does not fold 'I' to dotless 'ı' and break the uppercase markers.
marker_c() {
    local -x LC_ALL=C
    _pyproject_marker_excludes_linux "$@"
}
# Regression: the uppercase rows must hold whatever locale the suite starts under. Call the
# production caller directly, so only its own LC_ALL=C guard protects the fold.
pep508_tr() {
    local -x LC_ALL=tr_TR.UTF-8
    _pyproject_pep508_name "$@"
}
# Usage: tr_locale_gate <locale -a output>; prints "run" when tr_TR.UTF-8 is listed and
# "skip" when it is not. The functional workflow generates the locale and sets
# AURGEN_TEST_REQUIRE_TR_LOCALE=1, so a missing one there fails instead of skipping. Every
# other run skips, including a GitHub Actions job that does not set the flag.
tr_locale_gate() {
    if command grep -qiE '^tr_TR\.utf-?8$' <<<"$1"; then
        printf 'run\n'
    elif [[ "${AURGEN_TEST_REQUIRE_TR_LOCALE:-}" == 1 ]]; then
        printf 'tr_TR.UTF-8 is missing in functional CI; generate it before tests/run.sh\n' >&2
        return 1
    else
        printf 'skip\n'
    fi
}
gate_local() (
    unset -v AURGEN_TEST_REQUIRE_TR_LOCALE GITHUB_ACTIONS
    tr_locale_gate "$@"
)
# A GitHub Actions job that does not ask for the locale (GITHUB_ACTIONS is set in every job).
gate_gha() (
    unset -v AURGEN_TEST_REQUIRE_TR_LOCALE
    export GITHUB_ACTIONS=true
    tr_locale_gate "$@"
)
gate_ci() {
    local -x AURGEN_TEST_REQUIRE_TR_LOCALE=1
    tr_locale_gate "$@"
}
expect "tr gate: listed locale runs locally" 0 run gate_local $'C\nC.utf8\ntr_TR.utf8\nPOSIX'
expect "tr gate: listed locale runs in CI" 0 run gate_ci $'C\ntr_TR.UTF-8'
expect "tr gate: missing locale skips locally" 0 skip gate_local $'C\nC.utf8\nPOSIX'
expect "tr gate: tr_TR without UTF-8 skips locally" 0 skip gate_local $'C\ntr_TR\ntr_TR.iso88599'
expect "tr gate: missing locale skips in a GitHub Actions job without the flag" 0 skip gate_gha $'C\nC.utf8\nPOSIX'
expect "tr gate: listed locale runs in a GitHub Actions job without the flag" 0 run gate_gha $'C\ntr_TR.utf8'
rc=0
out="$(gate_ci $'C\nC.utf8\nPOSIX' 2>"$tmp/tr-gate.err")" || rc=$?
(( rc == 1 )) || fail "tr gate: missing locale in CI returned rc=$rc, want 1 (stdout: $out)"
[[ -z "$out" ]] || fail "tr gate: missing locale in CI printed '$out' on stdout"
grep -q 'tr_TR.UTF-8 is missing in functional CI' "$tmp/tr-gate.err" \
    || fail "tr gate: missing locale in CI gave no reason" "$tmp/tr-gate.err"

tr_locales="$(LC_ALL=C locale -a 2>/dev/null)"
tr_gate="$(tr_locale_gate "$tr_locales" 2>"$tmp/tr-gate.err")" || fail "Turkish-locale gate failed" "$tmp/tr-gate.err"
if [[ "$tr_gate" == run ]]; then
    for marker in "PLATFORM_SYSTEM == 'DARWIN'" "SYS_PLATFORM == 'WIN32'"; do
        expect "pep508: marker excludes Linux under a Turkish outer locale: $marker" 0 "" pep508_tr "demo>=1; $marker"
    done
else
    printf 'SKIP: tr_TR.UTF-8 unavailable, Turkish-locale PEP 508 marker rows not run\n'
fi
for marker in "sys_platform == 'win32'" 'sys_platform=="darwin"' "sys_platform == 'cygwin'" \
    "'win32' == sys_platform" 'platform_system == "Windows"' "PLATFORM_SYSTEM == 'DARWIN'" "os_name == 'nt'" \
    "sys_platform == 'win32' or sys_platform == 'darwin'" \
    "sys_platform == 'win32' and python_version >= '3.8'" \
    "(sys_platform == 'win32' or os_name == 'nt') and python_version > '3'"; do
    expect "marker excludes Linux: $marker" 0 "" marker_c "$marker"
done
for marker in "sys_platform == 'linux'" "sys_platform != 'win32'" "python_version < '3.8'" \
    "sys_platform == 'win32' or python_version >= '3'" "sys_platform in 'win32'" \
    "extra == 'windows'" "sys_platform ~~ 'win32'" "sys_platform == 'win32' and (" "" "   "; do
    expect "marker may hold on Linux: '$marker'" 1 "" marker_c "$marker"
done

# --- _pyproject_pep508_name ---
expect "pep508: extras and version" 0 requests _pyproject_pep508_name "Requests[security]>=2.0"
expect "pep508: separators normalized" 0 foo-bar-baz _pyproject_pep508_name "Foo.Bar__baz ~= 1.0"
expect "pep508: direct reference" 0 pkg _pyproject_pep508_name "pkg @ https://example.com/pkg.tar.gz"
expect "pep508: parenthesized version" 0 name _pyproject_pep508_name "name (>=1.0)"
expect "pep508: Linux marker kept" 0 maturin _pyproject_pep508_name "maturin>=1; sys_platform == 'linux'"
expect "pep508: Windows-only marker dropped" 0 "" _pyproject_pep508_name "maturin>=1; sys_platform == 'win32'"
expect "pep508: invalid name" 0 "" _pyproject_pep508_name ">=1.0"
expect "pep508: punctuation only" 0 "" _pyproject_pep508_name "-._"

# --- _pyproject_backend_to_pkg ---
while read -r backend pkg; do
    expect "backend: $backend" 0 "$pkg" _pyproject_backend_to_pkg "$backend"
done <<'EOF'
setuptools.build_meta python-setuptools
setuptools.build_meta:__legacy__ python-setuptools
hatchling.build python-hatchling
flit_core.buildapi python-flit-core
flit.buildapi python-flit-core
poetry.core.masonry.api python-poetry-core
pdm.backend python-pdm-backend
pdm.pep517.api python-pdm-backend
maturin maturin
scikit_build_core.build python-scikit-build-core
mesonpy meson-python
meson-python meson-python
EOF
expect "backend: unknown module" 0 "" _pyproject_backend_to_pkg "custom_backend:build"
expect "backend: empty" 0 "" _pyproject_backend_to_pkg ""
# It maps through map_tool_to_package, so a caller's stub sees the canonical name.
expect "backend: goes through map_tool_to_package" 0 "stub:python-hatchling" \
    bash --noprofile --norc -c 'map_tool_to_package() { printf "stub:%s\n" "$1"; }
        source "$1" && _pyproject_backend_to_pkg hatchling.build' _ "$lib"

# --- pyproject_is_compiled ---
expect "compiled: missing file" 1 "" pyproject_is_compiled "$tmp/none.toml"
expect "compiled: not PEP 517" 1 "" pyproject_is_compiled "$(toml c-poetry '[tool.poetry]' 'name = "x"')"
expect "compiled: maturin backend" 0 "" \
    pyproject_is_compiled "$(toml c-maturin '[build-system]' 'build-backend = "maturin"')"
expect "compiled: mesonpy backend" 0 "" \
    pyproject_is_compiled "$(toml c-meson '[build-system]' 'build-backend = "mesonpy"')"
expect "compiled: scikit-build-core backend" 0 "" \
    pyproject_is_compiled "$(toml c-skbuild '[build-system]' 'build-backend = "scikit_build_core.build"')"
expect "compiled: pure hatchling" 1 "" pyproject_is_compiled "$(toml c-hatch '[build-system]' \
    'requires = ["hatchling"]' 'build-backend = "hatchling.build"')"
expect "compiled: scikit-build-core in a multi-line requires" 0 "" pyproject_is_compiled "$(toml c-req '[build-system]' \
    'requires = [' '  "setuptools>=61",' '  "Scikit_Build.Core>=0.5",' ']' 'build-backend = "setuptools.build_meta"')"
expect "compiled: Windows-only maturin requirement" 1 "" pyproject_is_compiled "$(toml c-win '[build-system]' \
    "requires = [\"maturin>=1; sys_platform == 'win32'\"]" 'build-backend = "hatchling.build"')"
expect "compiled: maturin required outside [build-system]" 1 "" pyproject_is_compiled "$(toml c-other '[build-system]' \
    'requires = ["hatchling"]' 'build-backend = "hatchling.build"' '[tool.other]' 'requires = ["maturin"]')"

# A failing mktemp stops this file before it builds a path from an empty tmp: the
# mkdir probe logs any call, which would otherwise create $tmp/home as /home. The
# probes are functions, so they also run when the temp mount is noexec.
if ! fixture_mktemp_probe_child; then
    if fixture_probe_failing_mktemp "$ROOT/tests/test-manifest-read.sh" "$tmp/probe.log" >"$tmp/probe.out" 2>&1; then
        fail "test-manifest-read.sh succeeded although mktemp failed" "$tmp/probe.out"
    fi
    grep -q '^mktemp ' "$tmp/probe.log" || fail "the failing mktemp probe never ran" "$tmp/probe.out"
    ! grep -q '^mkdir ' "$tmp/probe.log" || fail "test-manifest-read.sh created directories after mktemp failed" "$tmp/probe.log"
fi

printf 'manifest-read tests passed.\n'
