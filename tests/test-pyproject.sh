#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.
#
# PEP 517/621 pyproject.toml build system, metadata, makedepends, and runtime depends.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-pyproject.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=tag.gpgsign GIT_CONFIG_VALUE_1=false
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_MODE AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CHROOT_DIR AURGEN_CONFIG_FILE AURGEN_MAKEPKG_FLAGS AURGEN_NOCHECK AURGEN_JSON AURGEN_STATUS_DIFF AURGEN_CONFIG_ACTION \
    AURGEN_TEST_DESC AURGEN_TEST_GH_DESC \
    GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT ALLOW_DIRTY SOURCE_DATE_EPOCH nocheck build_only COLOR NO_COLOR CI DEBUG_LEVEL \
    PROJECT_ROOT AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO \
    PKG_NAME PKG_DESCRIPTION PKG_GPG_KEY PKG_INSTALL PKG_CHECK PKG_SOURCE \
    PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS PKG_DEPENDS PKG_OPTDEPENDS PKG_MAKEDEPENDS \
    PKG_CONFLICTS PKG_PROVIDES PKG_BACKUP PKG_ARCH PKG_LICENSE PKG_INSTALL_VARS PKG_POST_PACKAGE PKG_KEEP

fail() {
    printf '%s\n' "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat "$2"
    fi
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub"
cat > "$stub/gh" <<'EOF'
#!/bin/bash
if [[ "${1:-} ${2:-}" == "repo view" && -n "${AURGEN_TEST_GH_DESC:-}" ]]; then
    printf '%s\n' "$AURGEN_TEST_GH_DESC"
fi
exit 0
EOF
chmod +x "$stub/gh"

new_repo() {
    local name="$1"
    local repo="$tmp/$name"
    mkdir -p "$repo/aur" "$repo/src/demo"
    git -C "$repo" init -q -b main
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" remote add origin "https://github.com/testuser/${name}.git"
    printf 'def main():\n    pass\n' > "$repo/src/demo/__init__.py"
    printf '# Demo\n\nFallback README description.\n' > "$repo/README.md"
    git -C "$repo" add -A
    git -C "$repo" commit -q -m init
    printf '%s\n' "$repo"
}

run_gen() {
    local repo="$1"
    local gh_desc="${2:-}"
    local run_lc="${3:-C}"
    (
        cd "$repo" || exit 1
        export PATH="$stub:$PATH"
        export LC_ALL="$run_lc"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$repo"
        export AUR_DIR="$repo/aur"
        export PKGNAME=demo
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_MODE=test
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export AURGEN_TEST_GH_DESC="$gh_desc"
        export color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config
        gen_pkgbuild0
    ) >"$tmp/gen.out" 2>"$tmp/gen.err"
}

array_contains() {
    local needle="$1"
    shift
    local item
    for item in "$@"; do
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

check_pkg_vars() {
    local pkgbuild="$1"
    [[ -f "$pkgbuild" ]] || fail "PKGBUILD.0 missing: $pkgbuild"
    bash -n "$pkgbuild" || fail "bash -n failed: $pkgbuild" "$pkgbuild"
}

# 1. PEP 621 [project] without explicit build-backend defaults to python-setuptools,
#    parses multi-line TOML arrays, normalizes PEP 508 names, skips Windows/macOS-only markers,
#    ignores [project.optional-dependencies], and falls back cleanly to [project] description.
pwned="$tmp/pwned"
repo_pep621="$(new_repo pep621)"
cat > "$repo_pep621/pyproject.toml" <<EOF
[project]
name = "demo"
version = "0.1.0"
classifiers = [
  "Topic :: [Python]",
]
description = "Tool \"A\" uses 'quotes' & \$(touch $pwned) # kept" # trailing comment
dependencies = [
  "Requests [socks] >= 2.28 ; python_version >= '3.8'", # inline comment
  'Pillow>=10.0',
  "certifi",
  "watchdog; sys_platform == 'win32' or sys_platform == 'linux'",
  "semantic-version; sys_platform == 'win32' or 'arm' in platform_machine",
  "unmapped-pypi-pkg >= 1.0",
  "pip; sys_platform == 'win32'",
  "wxpython; sys_platform == 'win32' and 'arm' in platform_machine",
  'pyqt5; (sys_platform == "linux" or os_name == "nt") and "Darwin" == platform_system',
]

[project.optional-dependencies]
dev = ["pytest", "numpy"]
EOF
git -C "$repo_pep621" add pyproject.toml
git -C "$repo_pep621" commit -q -m add-pyproject

run_gen "$repo_pep621" "" || fail "gen_pkgbuild0 failed for pep621" "$tmp/gen.err"
[[ ! -e "$pwned" ]] || fail "pyproject description payload executed"
# A declared requirement with no mapping is named once on stderr; platform-excluded,
# optional and mapped requirements are not.
py_unmapped_line="$(command grep -F 'no package mapping for pyproject dependencies:' "$tmp/gen.err" || true)"
[[ "$py_unmapped_line" == *' unmapped-pypi-pkg '* ]] || fail "unmapped pyproject dependency was not named" "$tmp/gen.err"
[[ "$(command grep -c 'no package mapping for pyproject dependencies:' "$tmp/gen.err")" == 1 ]] \
    || fail "unmapped pyproject dependencies were reported more than once" "$tmp/gen.err"
for bad in pip wxpython pyqt5 numpy pytest requests pillow certifi watchdog semantic-version; do
    [[ "$py_unmapped_line" != *" $bad "* ]] || fail "pyproject dependency wrongly named as unmapped: $bad" "$tmp/gen.err"
done
pkg="$repo_pep621/aur/PKGBUILD.0"
check_pkg_vars "$pkg"
(
    pkgdesc=""
    arch=()
    makedepends=()
    depends=()
    # shellcheck disable=SC1090
    source "$pkg" || exit 1
    [[ "$pkgdesc" == "Tool \"A\" uses 'quotes' & \$(touch $pwned) # kept" ]] || {
        printf 'unexpected pkgdesc: %s\n' "$pkgdesc"
        exit 1
    }
    [[ "${arch[*]}" == "any" ]] || { printf 'unexpected arch: %s\n' "${arch[*]}"; exit 1; }
    for md in python-build python-installer python-wheel python-setuptools; do
        array_contains "$md" "${makedepends[@]}" || { printf 'missing makedepend: %s\n' "$md"; exit 1; }
    done
    for dep in python python-requests python-pillow python-certifi python-watchdog python-semantic-version; do
        array_contains "$dep" "${depends[@]}" || { printf 'missing runtime depend: %s\n' "$dep"; exit 1; }
    done
    for bad in python-unmapped-pypi-pkg python-pip python-wxpython python-pyqt5 python-numpy python-pytest; do
        if array_contains "$bad" "${depends[@]}"; then
            printf 'unexpected runtime depend: %s\n' "$bad"
            exit 1
        fi
    done
) || fail "pep621 PKGBUILD assertions failed" "$pkg"
grep -Fq 'python -m build --wheel --no-isolation' "$pkg" || fail "missing PEP 517 build command" "$pkg"
grep -Fq 'python -m installer --destdir="$pkgdir" dist/*.whl' "$pkg" || fail "missing PEP 517 install command" "$pkg"

# Running build() and package() with a python stub records exact PEP 517 commands.
mkdir -p "$repo_pep621/dist"
: > "$repo_pep621/dist/demo-0.1.0-py3-none-any.whl"
cat > "$stub/python" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$PY_LOG"
exit 0
EOF
chmod +x "$stub/python"
export PY_LOG="$tmp/py.log"
: > "$PY_LOG"
(
    cd "$repo_pep621" || exit 1
    export PATH="$stub:$PATH"
    pkgdir="$tmp/pkgroot"
    mkdir -p "$pkgdir"
    # shellcheck disable=SC1090
    source "$pkg" || exit 1
    build || exit 1
    package || exit 1
) || fail "running generated build/package failed"
grep -Fxq -- '-m build --wheel --no-isolation' "$PY_LOG" || fail "build() did not run python -m build" "$PY_LOG"
grep -Fxq -- "-m installer --destdir=$tmp/pkgroot dist/demo-0.1.0-py3-none-any.whl" "$PY_LOG" || fail "package() did not run python -m installer" "$PY_LOG"

# 2. Precedence: gh repo description beats pyproject description, and package.description beats both.
run_gen "$repo_pep621" "From GitHub repo." || fail "gen_pkgbuild0 failed with gh description" "$tmp/gen.err"
(
    pkgdesc=""
    # shellcheck disable=SC1090
    source "$pkg" || exit 1
    [[ "$pkgdesc" == "From GitHub repo." ]] || exit 1
) || fail "gh description did not override pyproject description" "$pkg"

cat > "$repo_pep621/aur/aurgen.install.yaml" <<'EOF'
package:
  description: From config override
  optdepends:
    - "python-requests: HTTP support"
  depends:
    - "python-certifi>=2024.0"
EOF
run_gen "$repo_pep621" "From GitHub repo." || fail "gen_pkgbuild0 failed with config overrides" "$tmp/gen.err"
(
    pkgdesc=""
    depends=()
    # shellcheck disable=SC1090
    source "$pkg" || exit 1
    [[ "$pkgdesc" == "From config override" ]] || exit 1
    array_contains "python-certifi>=2024.0" "${depends[@]}" || exit 1
    ! array_contains "python-certifi" "${depends[@]}" || exit 1
    ! array_contains "python-requests" "${depends[@]}" || exit 1
) || fail "config overrides did not take precedence over pyproject detection" "$pkg"
py_unmapped_line="$(command grep -F 'no package mapping for pyproject dependencies:' "$tmp/gen.err" || true)"
[[ "$py_unmapped_line" == *' unmapped-pypi-pkg '* ]] || fail "unmapped pyproject dependency not named before it is configured" "$tmp/gen.err"

# A requirement the config lists in package.depends as python-<name> is no longer named.
cat > "$repo_pep621/aur/aurgen.install.yaml" <<'EOF'
package:
  depends:
    - "python-unmapped-pypi-pkg>=1.0"
EOF
run_gen "$repo_pep621" "" || fail "gen_pkgbuild0 failed with configured unmapped dependency" "$tmp/gen.err"
py_unmapped_line="$(command grep -F 'no package mapping for pyproject dependencies:' "$tmp/gen.err" || true)"
[[ "$py_unmapped_line" != *' unmapped-pypi-pkg '* ]] || fail "configured pyproject dependency was still named as unmapped" "$tmp/gen.err"
(
    depends=()
    # shellcheck disable=SC1090
    source "$pkg" || exit 1
    array_contains "python-unmapped-pypi-pkg>=1.0" "${depends[@]}" || exit 1
) || fail "configured pyproject dependency missing from depends" "$pkg"
rm -f "$repo_pep621/aur/aurgen.install.yaml"

# A requirement whose PyPI name already starts with python- is covered by that name itself:
# python-dateutil in depends, optdepends or dropped as !python-dateutil silences it.
repo_pyprefix="$(new_repo pyprefix)"
cat > "$repo_pyprefix/pyproject.toml" <<'EOF'
[project]
name = "demo"
version = "0.1.0"
dependencies = [
  "python-dateutil>=2.8",
  "unmapped-pypi-pkg >= 1.0",
]
EOF
git -C "$repo_pyprefix" add pyproject.toml
git -C "$repo_pyprefix" commit -q -m add-pyproject
run_gen "$repo_pyprefix" "" || fail "gen_pkgbuild0 failed for python-prefixed requirement" "$tmp/gen.err"
py_unmapped_line="$(command grep -F 'no package mapping for pyproject dependencies:' "$tmp/gen.err" || true)"
[[ "$py_unmapped_line" == *' python-dateutil '* ]] || fail "python-prefixed requirement not named before it is configured" "$tmp/gen.err"
[[ "$py_unmapped_line" == *' unmapped-pypi-pkg '* ]] || fail "unmapped requirement not named beside python-dateutil" "$tmp/gen.err"
[[ "$(command grep -c 'no package mapping for pyproject dependencies:' "$tmp/gen.err")" == 1 ]] \
    || fail "python-prefixed requirement reported more than once" "$tmp/gen.err"
for cfg in '  depends:\n    - "python-dateutil>=2.8"' \
    '  optdepends:\n    - "python-dateutil: date parsing"' \
    '  depends:\n    - "!python-dateutil"'; do
    printf 'package:\n%b\n' "$cfg" > "$repo_pyprefix/aur/aurgen.install.yaml"
    run_gen "$repo_pyprefix" "" || fail "gen_pkgbuild0 failed with configured python-dateutil" "$tmp/gen.err"
    py_unmapped_line="$(command grep -F 'no package mapping for pyproject dependencies:' "$tmp/gen.err" || true)"
    [[ "$py_unmapped_line" != *' python-dateutil '* ]] \
        || fail "configured python-dateutil still named as unmapped: $cfg" "$tmp/gen.err"
    [[ "$py_unmapped_line" == *' unmapped-pypi-pkg '* ]] \
        || fail "unmapped requirement not named beside configured python-dateutil: $cfg" "$tmp/gen.err"
    (
        depends=()
        # shellcheck disable=SC1090
        source "$repo_pyprefix/aur/PKGBUILD.0" || exit 1
        ! array_contains "python-python-dateutil" "${depends[@]}" || exit 1
    ) || fail "python-prefixed requirement was guessed into depends: $cfg" "$repo_pyprefix/aur/PKGBUILD.0"
done
rm -f "$repo_pyprefix/aur/aurgen.install.yaml"

# Importing a hand PKGBUILD that already lists python-<name> does not name that requirement:
# the import scan runs with an empty PKG_DEPENDS, so it never reports unmapped requirements.
if fixture_bwrap_works; then
    cat > "$repo_pep621/aur/PKGBUILD" <<'EOF'
pkgname=demo
pkgver=0.1.0
pkgrel=1
pkgdesc='Demo'
arch=('any')
url='https://github.com/testuser/pep621'
license=('MIT')
depends=('python' 'python-unmapped-pypi-pkg')
source=()
sha256sums=()
package() {
  make install DESTDIR="$pkgdir" PREFIX=/usr
}
EOF
    (
        cd "$repo_pep621" || exit 1
        export PATH="$stub:$PATH"
        export LC_ALL=C
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$repo_pep621"
        export AUR_DIR="$repo_pep621/aur"
        export PKGNAME=demo
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_MODE=test
        export color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        # shellcheck source=../lib/config-import.sh
        source "$ROOT/lib/config-import.sh"
        config_import "$AUR_DIR/PKGBUILD" "$AUR_DIR/aurgen.install.yaml"
    ) >"$tmp/import.out" 2>"$tmp/import.err" || fail "config_import failed for pep621" "$tmp/import.err"
    ! command grep -F 'unmapped-pypi-pkg' "$tmp/import.err" >/dev/null \
        || fail "config import named a requirement its PKGBUILD already lists" "$tmp/import.err"
    command grep -Fq "python-unmapped-pypi-pkg" "$repo_pep621/aur/aurgen.install.yaml" \
        || fail "config import lost the hand PKGBUILD's python dependency" "$repo_pep621/aur/aurgen.install.yaml"
    rm -f "$repo_pep621/aur/PKGBUILD" "$repo_pep621/aur/aurgen.install.yaml"
else
    echo "SKIP: config import check needs bubblewrap (bwrap)"
fi

# 3. [tool.*]-only pyproject.toml stays legacy setup.py when setup.py exists, or no-build alone.
repo_tool_setup="$(new_repo tool-only-with-setup)"
printf '[tool.ruff]\nline-length = 100\n' > "$repo_tool_setup/pyproject.toml"
printf 'from setuptools import setup\nsetup()\n' > "$repo_tool_setup/setup.py"
git -C "$repo_tool_setup" add pyproject.toml setup.py
git -C "$repo_tool_setup" commit -q -m add-setup
run_gen "$repo_tool_setup" "" || fail "gen_pkgbuild0 failed for tool-only + setup.py" "$tmp/gen.err"
grep -Fq 'python setup.py build' "$repo_tool_setup/aur/PKGBUILD.0" || fail "tool-only pyproject broke legacy setup.py build" "$repo_tool_setup/aur/PKGBUILD.0"
grep -Fq 'python setup.py install --root="$pkgdir" --optimize=1 --skip-build' "$repo_tool_setup/aur/PKGBUILD.0" || fail "tool-only pyproject broke legacy setup.py install" "$repo_tool_setup/aur/PKGBUILD.0"

repo_tool_only="$(new_repo tool-only)"
printf '[tool.ruff]\nline-length = 100\n' > "$repo_tool_only/pyproject.toml"
git -C "$repo_tool_only" add pyproject.toml
git -C "$repo_tool_only" commit -q -m add-tool-toml
run_gen "$repo_tool_only" "" || fail "gen_pkgbuild0 failed for tool-only pyproject" "$tmp/gen.err"
grep -Fq '# No build steps required' "$repo_tool_only/aur/PKGBUILD.0" || fail "tool-only pyproject unexpectedly triggered build steps" "$repo_tool_only/aur/PKGBUILD.0"

# 4. Backends: pure-Python (hatchling, flit_core, poetry.core, pdm.backend) vs compiled (maturin, scikit-build-core, meson-python).
check_backend() {
    local name="$1" backend="$2" requires="$3" extra_marker="$4" want_arch="$5"
    shift 5
    local repo pkgbuild
    repo="$(new_repo "be-$name")"
    cat > "$repo/pyproject.toml" <<EOF
[build-system]
requires = [$requires]
build-backend = "$backend"

[project]
name = "be-$name"
description = "Backend test $name"
EOF
    [[ -n "$extra_marker" ]] && printf 'stub\n' > "$repo/$extra_marker"
    git -C "$repo" add -A
    git -C "$repo" commit -q -m init-backend
    run_gen "$repo" "" || fail "gen_pkgbuild0 failed for backend $name" "$tmp/gen.err"
    pkgbuild="$repo/aur/PKGBUILD.0"
    check_pkg_vars "$pkgbuild"
    (
        arch=()
        makedepends=()
        # shellcheck disable=SC1090
        source "$pkgbuild" || exit 1
        [[ "${arch[*]}" == "$want_arch" ]] || { printf 'arch=%s want=%s\n' "${arch[*]}" "$want_arch"; exit 1; }
        local want_md
        for want_md in "$@"; do
            array_contains "$want_md" "${makedepends[@]}" || { printf 'missing makedepend %s in (%s)\n' "$want_md" "${makedepends[*]}"; exit 1; }
        done
    ) || fail "backend assertions failed for $name" "$pkgbuild"
}

check_backend hatchling "hatchling.build" \
    "\"hatchling>=1.18\", \"pip; os_name == 'nt' or python_version >= '3.10'\"" "" "any" \
    python-build python-installer python-wheel python-hatchling python-pip
check_backend flit "flit_core.buildapi" '"flit_core>=3.8"' "" "any" python-build python-installer python-wheel python-flit-core
check_backend poetry "poetry.core.masonry.api" '"poetry-core"' "" "any" python-build python-installer python-wheel python-poetry-core
check_backend pdm "pdm.backend" '"pdm-backend"' "" "any" python-build python-installer python-wheel python-pdm-backend
check_backend maturin "maturin" '"maturin>=1.0"' "Cargo.toml" "x86_64 aarch64" python-build python-installer python-wheel maturin rust
check_backend scikit "scikit_build_core.build" '"scikit-build-core"' "CMakeLists.txt" "x86_64 aarch64" python-build python-installer python-wheel python-scikit-build-core cmake ninja
check_backend mesonpy "mesonpy" '"meson-python"' "meson.build" "x86_64 aarch64" python-build python-installer python-wheel meson-python meson ninja

# 5. Turkish locale safety for ASCII case folding on [BUILD-SYSTEM] and PILLOW.
tr_loc="$(grep -im1 '^tr_TR\.utf-\?8$' < <(locale -a 2>/dev/null) || true)"
if [[ -n "$tr_loc" ]]; then
    repo_tr="$(new_repo turkish)"
    cat > "$repo_tr/pyproject.toml" <<'EOF'
[build-system]
requires = ["HATCHLING"]
build-backend = "hatchling.build"

[project]
name = "turkish"
dependencies = ["PILLOW", "CERTIFI"]
EOF
    git -C "$repo_tr" add pyproject.toml
    git -C "$repo_tr" commit -q -m init-tr
    run_gen "$repo_tr" "" "$tr_loc" || fail "gen_pkgbuild0 failed under $tr_loc" "$tmp/gen.err"
    (
        makedepends=()
        depends=()
        # shellcheck disable=SC1090
        source "$repo_tr/aur/PKGBUILD.0" || exit 1
        array_contains python-hatchling "${makedepends[@]}" || exit 1
        array_contains python-pillow "${depends[@]}" || exit 1
        array_contains python-certifi "${depends[@]}" || exit 1
    ) || fail "Turkish locale broke pyproject case folding" "$repo_tr/aur/PKGBUILD.0"
else
    printf 'SKIP: tr_TR.UTF-8 unavailable\n'
fi

# 6. Release file selection keeps the readme a PEP 517 manifest names (the backend
# aborts without it); other *.md files, non-Python projects and excluded readmes stay out.
release_files() {
    local repo="$1"
    shift
    (
        export LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$repo" LC_ALL=C
        # shellcheck disable=SC2034 # Read by filter_pkgbuild_sources.
        PKG_EXCLUDE=("$@")
        # shellcheck source=../lib/project-metadata.sh
        # shellcheck disable=SC1091
        source "$ROOT/lib/project-metadata.sh" || exit 1
        aurgen_ls_files "$repo" | filter_pkgbuild_sources
    )
}

readme_repo() {
    local name="$1" readme_lines="$2" backend="${3:-hatchling.build}" repo
    repo="$(new_repo "$name")"
    {
        printf '[build-system]\nrequires = ["%s"]\nbuild-backend = "%s"\n\n' "${backend%%.*}" "$backend"
        printf '[project]\nname = "%s"\nversion = "1.0.0"\n%s\n' "$name" "$readme_lines"
    } > "$repo/pyproject.toml"
    mkdir -p "$repo/doc"
    printf 'notes\n' > "$repo/CHANGES.md"
    printf 'doc readme\n' > "$repo/doc/README.md"
    git -C "$repo" add -A
    git -C "$repo" commit -q -m readme
    printf '%s\n' "$repo"
}

selection_has() {
    grep -qxF -- "$2" <<< "$1"
}

repo_rd="$(readme_repo readme-string 'readme = "README.md"')"
sel="$(release_files "$repo_rd")" || fail "release selection failed for readme-string"
selection_has "$sel" README.md || fail "release selection dropped the pyproject readme README.md"
selection_has "$sel" pyproject.toml || fail "release selection dropped pyproject.toml"
! selection_has "$sel" CHANGES.md || fail "release selection kept CHANGES.md, which no manifest names"
! selection_has "$sel" doc/README.md || fail "release selection kept doc/README.md, which no manifest names"
sel="$(release_files "$repo_rd" README.md)" || fail "release selection failed with exclude"
! selection_has "$sel" README.md || fail "package.exclude did not drop the pyproject readme"

repo_rd="$(readme_repo readme-table 'readme = { content-type = "text/markdown", file = "./doc/README.md" }')"
sel="$(release_files "$repo_rd")" || fail "release selection failed for readme-table"
selection_has "$sel" doc/README.md || fail "release selection dropped the inline-table pyproject readme"
! selection_has "$sel" README.md || fail "release selection kept README.md, which the manifest does not name"

repo_rd="$(readme_repo readme-section "$(printf '\n[project.readme]\nfile = %s\ncontent-type = "text/markdown"' "'README.md'")")"
sel="$(release_files "$repo_rd")" || fail "release selection failed for readme-section"
selection_has "$sel" README.md || fail "release selection dropped the [project.readme] file"

n=0
for bad in '"../README.md"' '"/README.md"' '"doc/../README.md"'; do
    n=$((n + 1))
    repo_rd="$(readme_repo "readme-bad-$n" "readme = $bad")"
    sel="$(release_files "$repo_rd")" || fail "release selection failed for readme = $bad"
    ! selection_has "$sel" README.md || fail "release selection honoured readme = $bad"
done

repo_rd="$(readme_repo readme-none '')"
sel="$(release_files "$repo_rd")" || fail "release selection failed for readme-none"
! selection_has "$sel" README.md || fail "release selection kept README.md for a pyproject without readme"

repo_rd="$(new_repo readme-make)"
printf 'all:\n\ttrue\n' > "$repo_rd/Makefile"
printf '[tool.other]\nreadme = "README.md"\n' > "$repo_rd/pyproject.toml"
git -C "$repo_rd" add -A
git -C "$repo_rd" commit -q -m make
sel="$(release_files "$repo_rd")" || fail "release selection failed for readme-make"
! selection_has "$sel" README.md || fail "release selection kept README.md in a Makefile project"

# Backends that abort without the readme keep it; setuptools only warns, so its
# release tarball (possibly already published) stays byte-identical without it.
for backend in flit_core.buildapi pdm.backend; do
    repo_rd="$(readme_repo "readme-${backend%%.*}" 'readme = "README.md"' "$backend")"
    sel="$(release_files "$repo_rd")" || fail "release selection failed for $backend"
    selection_has "$sel" README.md || fail "release selection dropped the $backend readme"
done
repo_rd="$(readme_repo readme-setuptools 'readme = "README.md"' setuptools.build_meta)"
sel="$(release_files "$repo_rd")" || fail "release selection failed for setuptools"
! selection_has "$sel" README.md || fail "release selection kept README.md for setuptools, changing its release tarball"
repo_rd="$(readme_repo readme-setuptools-poetry "$(printf '\n[tool.poetry]\nreadme = "README.md"')" setuptools.build_meta)"
sel="$(release_files "$repo_rd")" || fail "release selection failed for setuptools with [tool.poetry]"
! selection_has "$sel" README.md || fail "release selection read [tool.poetry] readme for setuptools"

# poetry-core aborts without its readme too; it reads [project] readme, else
# [tool.poetry] readme as a string or a list of strings.
poetry_backend=poetry.core.masonry.api
repo_rd="$(readme_repo readme-poetry-project 'readme = "README.md"' "$poetry_backend")"
sel="$(release_files "$repo_rd")" || fail "release selection failed for poetry [project] readme"
selection_has "$sel" README.md || fail "release selection dropped the poetry [project] readme"
! selection_has "$sel" CHANGES.md || fail "release selection kept CHANGES.md for poetry"

repo_rd="$(readme_repo readme-poetry-tool "$(printf '\n[tool.poetry]\nname = "x"\nreadme = "README.md"')" "$poetry_backend")"
sel="$(release_files "$repo_rd")" || fail "release selection failed for [tool.poetry] readme"
selection_has "$sel" README.md || fail "release selection dropped the [tool.poetry] readme"
! selection_has "$sel" CHANGES.md || fail "release selection kept CHANGES.md for [tool.poetry] readme"
sel="$(release_files "$repo_rd" README.md)" || fail "release selection failed for [tool.poetry] readme with exclude"
! selection_has "$sel" README.md || fail "package.exclude did not drop the [tool.poetry] readme"

repo_rd="$(readme_repo readme-poetry-list "$(printf '\n[tool.poetry]\nreadme = ["README.md", %s]' "'doc/README.md'")" "$poetry_backend")"
sel="$(release_files "$repo_rd")" || fail "release selection failed for a [tool.poetry] readme list"
selection_has "$sel" README.md || fail "release selection dropped README.md from a [tool.poetry] readme list"
selection_has "$sel" doc/README.md || fail "release selection dropped doc/README.md from a [tool.poetry] readme list"
! selection_has "$sel" CHANGES.md || fail "release selection kept CHANGES.md for a [tool.poetry] readme list"

repo_rd="$(readme_repo readme-poetry-multiline "$(printf '\n[tool.poetry]\nreadme = [\n    "./README.md", # main\n    "../CHANGES.md",\n]\nversion = "1.0.0"')" "$poetry_backend")"
sel="$(release_files "$repo_rd")" || fail "release selection failed for a multi-line [tool.poetry] readme list"
selection_has "$sel" README.md || fail "release selection dropped README.md from a multi-line [tool.poetry] readme list"
! selection_has "$sel" CHANGES.md || fail "release selection honoured ../CHANGES.md in a [tool.poetry] readme list"

# [project] readme wins over [tool.poetry] readme, whichever comes first.
repo_rd="$(readme_repo readme-poetry-both "$(printf 'readme = "CHANGES.md"\n\n[tool.poetry]\nreadme = "README.md"')" "$poetry_backend")"
sel="$(release_files "$repo_rd")" || fail "release selection failed for poetry with both readmes"
selection_has "$sel" CHANGES.md || fail "release selection dropped the poetry [project] readme next to [tool.poetry]"
! selection_has "$sel" README.md || fail "release selection kept the [tool.poetry] readme over [project] readme"

# Another backend never reads [tool.poetry].
repo_rd="$(readme_repo readme-hatch-poetry "$(printf '\n[tool.poetry]\nreadme = "README.md"')")"
sel="$(release_files "$repo_rd")" || fail "release selection failed for hatchling with [tool.poetry]"
! selection_has "$sel" README.md || fail "release selection read [tool.poetry] readme for hatchling"

# A Makefile or CMake build next to a hatchling manifest never runs the backend,
# so its release tarball stays as before.
for marker in Makefile CMakeLists.txt; do
    repo_rd="$(readme_repo "readme-hatch-$marker" 'readme = "README.md"')"
    printf '# build\n' > "$repo_rd/$marker"
    git -C "$repo_rd" add -A
    git -C "$repo_rd" commit -q -m marker
    sel="$(release_files "$repo_rd")" || fail "release selection failed for hatchling with $marker"
    ! selection_has "$sel" README.md || fail "release selection kept README.md for a $marker build"
done

# Data files inside a package directory (one with a tracked __init__.py) ship for a PEP 517
# or setup.py build. Compiled files, secrets, dotfiles, excluded files and directories, and
# files outside a package stay out, and a Makefile or CMake build keeps the usual rules.
pkgdata_repo() {
    local name="$1" repo file
    repo="$(new_repo "$name")"
    for file in src/pkg/__init__.py src/pkg/templates/page.html src/pkg/data/deep/rows.csv src/pkg/data/a.zip \
        "src/pkg/data/two words.md" src/pkg/x.pyc src/pkg/x.so src/pkg/tls.key src/pkg/tls.crt src/pkg/.hidden.html \
        src/pkgs/page.html build/lib/__init__.py build/lib/page.html __init__.py notes.md web/page.html; do
        mkdir -p "$repo/$(dirname "$file")"
        printf 'x\n' > "$repo/$file"
    done
    printf '%s\n' "$repo"
}
commit_all() {
    git -C "$1" add -A -f && git -C "$1" commit -q -m data
}
pkgdata_want='src/pkg/data/a.zip
src/pkg/data/deep/rows.csv
src/pkg/data/two words.md
src/pkg/templates/page.html'
pkgdata_kept() {
    grep -E '\.(html|csv|zip|md|pyc|so|key|crt)$' <<< "$1"
}

repo_pd="$(pkgdata_repo pkgdata-pep517)"
printf '[build-system]\nrequires = ["setuptools"]\nbuild-backend = "setuptools.build_meta"\n' > "$repo_pd/pyproject.toml"
commit_all "$repo_pd"
sel="$(release_files "$repo_pd")" || fail "release selection failed for package data"
[[ "$(pkgdata_kept "$sel")" == "$pkgdata_want" ]] || fail "PEP 517 release selection kept the wrong data files: $sel"
sel="$(release_files "$repo_pd" src/pkg/data/)" || fail "release selection failed for excluded package data"
[[ "$(pkgdata_kept "$sel")" == src/pkg/templates/page.html ]] || fail "package.exclude did not drop package data: $sel"
# A caller may ask about one path only; the index still names the package directory.
sel="$(
    export LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$repo_pd"
    # shellcheck source=../lib/project-metadata.sh
    # shellcheck disable=SC1091
    source "$ROOT/lib/project-metadata.sh" || exit 1
    printf 'src/pkg/templates/page.html\n' | filter_pkgbuild_sources
)" || fail "release selection failed for a single path"
[[ "$sel" == src/pkg/templates/page.html ]] || fail "a single package data path was dropped"

repo_pd="$(pkgdata_repo pkgdata-setup)"
printf 'from setuptools import setup\nsetup()\n' > "$repo_pd/setup.py"
commit_all "$repo_pd"
sel="$(release_files "$repo_pd")" || fail "release selection failed for setup.py package data"
[[ "$(pkgdata_kept "$sel")" == "$pkgdata_want" ]] || fail "setup.py release selection kept the wrong data files: $sel"

for marker in Makefile CMakeLists.txt; do
    repo_pd="$(pkgdata_repo "pkgdata-$marker")"
    printf '[build-system]\nrequires = ["setuptools"]\n' > "$repo_pd/pyproject.toml"
    printf '# build\n' > "$repo_pd/$marker"
    commit_all "$repo_pd"
    sel="$(release_files "$repo_pd")" || fail "release selection failed for package data with $marker"
    [[ -z "$(pkgdata_kept "$sel")" ]] || fail "a $marker build kept Python package data: $sel"
done

# 7. The manifest readers live in lib/manifest-read.sh, a leaf library. Sourcing
# lib/project-metadata.sh alone gives the readers and the source filter without the
# detect functions, and the compiled-backend check still reaches its private
# helpers (a marker requirement goes through _pyproject_marker_excludes_linux).
# A LIB_INSTALL_DIR without the libraries falls back to the sourced file's directory.
compiled_toml="$tmp/compiled-pyproject.toml"
printf '%s\n' '[build-system]' "requires = [\"maturin>=1; sys_platform == 'linux'\"]" > "$compiled_toml"
win_toml="$tmp/win-pyproject.toml"
printf '%s\n' '[build-system]' "requires = [\"maturin>=1; sys_platform == 'win32'\"]" \
    'build-backend = "hatchling.build"' > "$win_toml"
mkdir -p "$tmp/nolib"
for lib_dir in "$ROOT/lib" "$tmp/nolib"; do
    (
        export LIB_INSTALL_DIR="$lib_dir"
        # shellcheck source=../lib/project-metadata.sh
        # shellcheck disable=SC1091
        source "$ROOT/lib/project-metadata.sh" || exit 1
        for fn in pyproject_is_pep517 pyproject_readme_path pyproject_is_compiled _toml_extract \
            _package_json_description filter_pkgbuild_sources; do
            declare -F "$fn" >/dev/null || { echo "missing $fn"; exit 1; }
        done
        for fn in detect_makedepends detect_runtime_deps _pyproject_makedepends; do
            ! declare -F "$fn" >/dev/null || { echo "project-metadata.sh pulled in $fn"; exit 1; }
        done
        pyproject_is_compiled "$compiled_toml" || { echo "linux-marked maturin requirement not compiled"; exit 1; }
        ! pyproject_is_compiled "$win_toml" || { echo "win32-marked maturin requirement counted as compiled"; exit 1; }
    ) >"$tmp/leaf.out" 2>&1 || fail "standalone project-metadata.sh readers failed (LIB_INSTALL_DIR=$lib_dir)" "$tmp/leaf.out"
    [[ ! -s "$tmp/leaf.out" ]] || fail "standalone project-metadata.sh readers wrote output (LIB_INSTALL_DIR=$lib_dir)" "$tmp/leaf.out"
done

# Sourcing lib/detect-deps.sh alone defines the source filter at load, before any
# detect function runs, and a stub defined after sourcing still wins.
(
    # shellcheck source=../lib/detect-deps.sh
    # shellcheck disable=SC1091
    source "$ROOT/lib/detect-deps.sh" || exit 1
    for fn in filter_pkgbuild_sources pkg_shipped_source_files pyproject_is_pep517 detect_makedepends; do
        declare -F "$fn" >/dev/null || { echo "missing $fn after sourcing detect-deps.sh"; exit 1; }
    done
    filter_pkgbuild_sources() { printf 'stub\n'; }
    [[ "$(printf 'main.c\n' | filter_pkgbuild_sources)" == stub ]] || { echo "a stub defined after sourcing lost"; exit 1; }
) >"$tmp/leaf-dd.out" 2>&1 || fail "standalone detect-deps.sh did not define the source filter at load" "$tmp/leaf-dd.out"
