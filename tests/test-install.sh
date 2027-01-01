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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-install.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_CACHE_HOME="$tmp/cache"
export XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset GIT_CONFIG GIT_CONFIG_PARAMETERS AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

stub="$tmp/bin"
mkdir -p "$stub" "$HOME"
printf '#!/bin/bash\nexit 0\n' > "$stub/gh"
chmod +x "$stub/gh"

fail() {
    echo "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        echo "--- $2 ---"
        cat "$2"
    fi
    exit 1
}

new_repo() {
    local repo="$tmp/$1"
    mkdir -p "$repo/aur" "$repo/bin"
    git -C "$repo" init -q
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" remote add origin "https://example.com/testuser/testpkg.git"
    printf '#!/bin/bash\n' > "$repo/bin/hello"
    printf 'hello\n' > "$repo/README.md"
    git -C "$repo" add bin/hello README.md
    git -C "$repo" commit -q -m init
    printf '%s\n' "$repo"
}

run_gen() {
    local repo="$1"
    if ! (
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
        load_aurgen_config || exit 1
        gen_pkgbuild0
    ) >"$tmp/gen.out" 2>"$tmp/gen.err"; then
        return 1
    fi
}

# Run package() on a copy of the tree in $1, unpacked where makepkg puts it. A tree named
# $1-sibling goes beside it.
run_package() (
    srcdir="$(mktemp -d "$tmp/srcdir.XXXXXX")" || exit 1
    # shellcheck disable=SC1090
    source "$pkgbuild" || exit 1
    # shellcheck disable=SC2154 # set by the recipe
    cp -a "$1" "$srcdir/$pkgname-$pkgver" && cd "$srcdir" || exit 1
    [[ ! -d "$1-sibling" ]] || cp -a "$1-sibling" "$srcdir/$pkgname-$pkgver-sibling" || exit 1
    pkgdir="$2" package
)

repo="$(new_repo make-install)"
printf 'all:\n\t@true\ninstall:\n\t@true\n' > "$repo/Makefile"
git -C "$repo" add Makefile
# A configured variable that aurgen passes anyway is written once.
cat > "$repo/aur/aurgen.install.yaml" <<'EOF'
package:
  install_vars: [PREFIX=/usr, UNITDIR=/usr/lib/systemd/system]
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: []
EOF
if ! run_gen "$repo"; then
    echo "gen_pkgbuild0 failed for make-install"
    cat "$tmp/gen.err"
    exit 1
fi
pkgbuild="$repo/aur/PKGBUILD.0"
[[ -f "$pkgbuild" ]] || fail "PKGBUILD.0 missing for make-install"
if ! bash -n "$pkgbuild"; then
    echo "bash -n failed for make-install"
    exit 1
fi
expected='    make install DESTDIR="$pkgdir" PREFIX=/usr UNITDIR=/usr/lib/systemd/system'
if ! grep -F -x -q -- "$expected" "$pkgbuild"; then
    echo "install line missing for make-install"
    cat "$pkgbuild"
    exit 1
fi
# A Makefile that reads the lowercase GNU variable gets that one too, unless it builds the
# value from PREFIX or DESTDIR itself.
(
    # shellcheck source=../lib/project-metadata.sh
    source "$ROOT/lib/project-metadata.sh"
    while IFS='|' read -r text want; do
        printf '%b\n' "$text" > "$tmp/prefix.mk"
        got="$(makefile_prefix_vars "$tmp/prefix.mk")"
        [[ "$got" == "$want" ]] || { echo "Makefile [$text]: expected $want, got $got"; exit 1; }
    done <<'ROWS'
PREFIX ?= /usr/local|PREFIX=/usr
prefix ?= /usr/local|PREFIX=/usr prefix=/usr
export prefix := /usr/local\nbindir = $(prefix)/bin|PREFIX=/usr prefix=/usr
prefix = $(PREFIX)|PREFIX=/usr
prefix = /usr/local\nifdef PREFIX\nprefix = $(PREFIX)\nendif|PREFIX=/usr
prefix = $(DESTDIR)/usr/local|PREFIX=/usr
#prefix = /usr/local\nexec_prefix = /usr/local|PREFIX=/usr
ROWS
) || exit 1
cp "$repo/Makefile" "$tmp/Makefile.orig"
printf 'prefix = /usr/local\n' >> "$repo/Makefile"
run_gen "$repo" || { cat "$tmp/gen.err"; fail "gen_pkgbuild0 failed for a lowercase prefix"; }
grep -Fxq '    make install DESTDIR="$pkgdir" PREFIX=/usr prefix=/usr UNITDIR=/usr/lib/systemd/system' "$pkgbuild" ||
    fail "install line without the lowercase prefix: $(grep 'make install' "$pkgbuild")"
grep -Fxq '    make PREFIX=/usr prefix=/usr' "$pkgbuild" || fail "build missed the lowercase prefix" "$pkgbuild"
printf 'PREFIX ?= /usr/local\n' > "$repo/Makefile"
cat "$tmp/Makefile.orig" >> "$repo/Makefile"
run_gen "$repo" || fail "generation failed for PREFIX" "$tmp/gen.err"
grep -Fxq '    make PREFIX=/usr' "$pkgbuild" || fail "build missed PREFIX" "$pkgbuild"
cp "$tmp/Makefile.orig" "$repo/Makefile"
if grep -E -q '^    copy_tree "' "$pkgbuild"; then
    echo "copy rules must not run next to make install"
    cat "$pkgbuild"
    exit 1
fi
if grep -E -q '^copy_tree\(\)' "$pkgbuild"; then
    echo "copy_tree() helper emitted without a copy rule calling it"
    cat "$pkgbuild"
    exit 1
fi
if grep -E -q '^makedepends=\(\)$' "$pkgbuild"; then
    echo "empty makedepends array emitted"
    cat "$pkgbuild"
    exit 1
fi

repo="$(new_repo make-copy)"
printf 'all:\n\t@true\n' > "$repo/Makefile"
git -C "$repo" add Makefile
cat > "$repo/aur/aurgen.install.yaml" <<'EOF'
executables:
  source: bin
  destination: usr/bin
  permissions: executable
libraries:
  source: lib
  destination: usr/lib/demo
  permissions: read-only
  exclude: [skip, "Design notes", 'Theme[1]']
EOF
if ! run_gen "$repo"; then
    echo "gen_pkgbuild0 failed for make-copy"
    cat "$tmp/gen.err"
    exit 1
fi
pkgbuild="$repo/aur/PKGBUILD.0"
[[ -f "$pkgbuild" ]] || fail "PKGBUILD.0 missing for make-copy"
if ! grep -E -q '^[[:space:]]+copy_tree "' "$pkgbuild" || ! grep -E -q '^copy_tree\(\) \{$' "$pkgbuild"; then
    echo "copy_tree call or helper missing for make-copy"
    cat "$pkgbuild"
    exit 1
fi
if grep -F -q 'make install' "$pkgbuild"; then
    echo "make install was emitted without an install target"
    cat "$pkgbuild"
    exit 1
fi

# A copy root may link to a directory inside the extracted project.
deep="$tmp/deep"
sibling="$tmp/deep-sibling"
mkdir -p "$deep/src/a/b/c/d/e" "$deep/src/skip" "$deep/pkg" "$sibling"
printf 'x\n' > "$deep/src/a/b/c/d/e/six.sh"
printf 'x\n' > "$deep/src/skip/no.sh"
printf 'outside\n' > "$sibling/outside"
for dir in 'Design notes' 'Theme[1]' Theme1; do
    mkdir -p "$deep/src/$dir"
    touch "$deep/src/$dir/sample"
done
ln -s ../../deep-sibling "$deep/src/alias"
ln -s src "$deep/lib"
if ! run_package "$deep" "$deep/pkg" 2>"$tmp/deep.err"; then
    fail "package failed for an in-project copy root" "$tmp/deep.err"
fi
[[ -f "$deep/pkg/usr/lib/demo/a/b/c/d/e/six.sh" ]] || fail "copy_tree left out a file six levels deep"
[[ ! -e "$deep/pkg/usr/lib/demo/skip/no.sh" ]] || fail "copy_tree ignored its exclude"
[[ ! -e "$deep/pkg/usr/lib/demo/Design notes" && ! -e "$deep/pkg/usr/lib/demo/Theme[1]" &&
    -f "$deep/pkg/usr/lib/demo/Theme1/sample" ]] || fail "copy_tree exclusions must match literal directory names"
[[ "$(readlink "$deep/pkg/usr/lib/demo/alias")" == ../../deep-sibling ]] || fail "copy_tree changed a leaf symlink"

# A sibling with the same path prefix is outside the project. The later lib rule must not mask the failure.
mkdir -p "$tmp/rejected"
ln -s "../testpkg-$(sed -n 's/^pkgver=//p' "$pkgbuild")-sibling" "$deep/bin"
if run_package "$deep" "$tmp/rejected" 2>"$tmp/rejected.err"; then
    fail "package accepted a copy root linked to a sibling directory"
fi
[[ ! -e "$tmp/rejected/usr/bin/outside" ]] || fail "package copied a file from the sibling directory"
[[ ! -e "$tmp/rejected/usr/lib/demo" ]] || fail "package continued after rejecting a copy root"

repo="$tmp/script-only"
pkgbuild="$repo/aur/PKGBUILD.0"
mkdir -p "$repo/aur"
printf '#!/bin/sh\necho hello\n' > "$repo/hello"
chmod +x "$repo/hello"
printf 'MIT License\n' > "$repo/LICENSE"
git -C "$repo" init -q
git -C "$repo" add hello LICENSE

expect_no_payload() {
    if run_package "$repo" "$tmp/script-pkg" 2>"$tmp/script.err"; then
        fail "$1"
    fi
    grep -Eq 'copy rule|post_package' "$tmp/script.err" || fail "missing packaging hint" "$tmp/script.err"
}

printf 'package:\n  post_package: []\n' > "$repo/aur/aurgen.install.yaml"
run_gen "$repo" || fail "template generation failed without copy rules" "$tmp/gen.err"
expect_no_payload "package accepted an extensionless root script with only its license installed"

git -C "$repo" mv hello hello.sh
cat >| "$repo/aur/aurgen.install.yaml" <<'EOF'
executables:
  source: commands
  destination: usr/bin
  permissions: executable
  exclude: [skip]
EOF
run_gen "$repo" || fail "no-build template generation failed" "$tmp/gen.err"
expect_no_payload "package accepted a root script with only its license installed"
grep -Fq 'commands' "$tmp/script.err" || fail "missing copy source in the error" "$tmp/script.err"

mkdir -p "$repo/commands/skip"
cp "$repo/hello.sh" "$repo/commands/skip/hello"
expect_no_payload "package accepted a copy rule that excluded every file"
mv "$repo/commands/skip/hello" "$repo/commands/hello"
run_package "$repo" "$tmp/script-pkg" || fail "package failed with a matching copy rule"
[[ "$("$tmp/script-pkg/usr/bin/hello")" == hello ]] || fail "copy rule did not install a runnable script"

cat >| "$repo/aur/aurgen.install.yaml" <<'EOF'
package:
  post_package:
    - install -Dm755 hello.sh "$pkgdir/usr/bin/hello"
EOF
run_gen "$repo" || fail "no-build template generation failed with post_package" "$tmp/gen.err"
run_package "$repo" "$tmp/script-post" || fail "package failed with a post_package installer"
[[ "$("$tmp/script-post/usr/bin/hello")" == hello ]] || fail "post_package did not install a runnable script"

repo="$(new_repo make-unsafe)"
printf 'all:\n\t@true\ninstall:\n\t@true\n' > "$repo/Makefile"
cat > "$repo/aur/aurgen.install.yaml" <<'EOF'
package:
  install_vars: [UNITDIR=/usr/lib;touch]
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: []
EOF
if run_gen "$repo"; then
    echo "unsafe install variable was accepted"
    cat "$repo/aur/PKGBUILD.0"
    exit 1
fi
if [[ -f "$repo/aur/PKGBUILD.0" ]]; then
    echo "PKGBUILD.0 kept after refusing an unsafe install variable"
    exit 1
fi
if ! grep -F -q 'Unsafe install variable' "$tmp/gen.err"; then
    echo "unsafe install variable was not reported"
    cat "$tmp/gen.err"
    exit 1
fi

repo="$tmp/make-destdir"
mkdir -p "$repo/aur"
printf 'install:\n\t@true\n' > "$repo/Makefile"
(
    export LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$repo" AUR_DIR="$repo/aur"
    export PATH="$stub:$PATH" dry_run=1 OUT_DIR="$AUR_DIR" PKGNAME=testpkg AURGEN_ERROR_LOG="$tmp/err.log"
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh" || exit 1
    detect_runtime_deps() { : > "$tmp/destdir-scan"; }
    expect_destdir_rejected() {
        if "$1" >"$tmp/destdir.out" 2>"$tmp/destdir.err"; then
            fail "$1 accepted DESTDIR"
        fi
        grep -Eq 'package\.install_vars.*DESTDIR.*reserved' "$tmp/destdir.err" || fail "missing DESTDIR diagnostic from $1" "$tmp/destdir.err"
    }
    PKG_INSTALL_VARS=(UNITDIR=/old-units "DESTDIR=$tmp/override")
    expect_destdir_rejected validate_config
    expect_destdir_rejected gen_pkgbuild0
    [[ ! -e "$AUR_DIR/PKGBUILD.0" ]] || fail "gen_pkgbuild0 emitted a recipe with a reserved install variable"

    original=$'# Hand-edited template\n\n'
    printf '%s' "$original" > "$AUR_DIR/PKGBUILD.0" || exit 1
    printf 'package:\n  install_vars: [%s, %s]\n' "${PKG_INSTALL_VARS[@]}" >| "$AUR_DIR/aurgen.install.yaml"
    PKG_INSTALL_VARS=()
    expect_destdir_rejected gen_pkgbuild0
    printf '%s' "$original" | cmp -s - "$AUR_DIR/PKGBUILD.0" || fail "rejected YAML changed the existing template"
    [[ ! -e "$tmp/destdir-scan" ]] || fail "gen_pkgbuild0 invoked the scan with a reserved install variable"
    (expect_destdir_rejected load_aurgen_config) || exit 1

    printf 'package:\n  install_vars: [UNITDIR=/usr/lib/systemd/system]\n' >| "$AUR_DIR/aurgen.install.yaml"
    gen_pkgbuild0 >"$tmp/gen.out" 2>"$tmp/gen.err" || fail "gen_pkgbuild0 rejected a valid UNITDIR" "$tmp/gen.err"
    grep -Fxq -- "$expected" "$AUR_DIR/PKGBUILD.0" || fail "direct generation dropped UNITDIR" "$AUR_DIR/PKGBUILD.0"
) || exit 1

# Turkish LC_ALL must not misparse INSTALL_DIR := in makefile_default_goal or reject UNITDIR install_vars.
tr_loc="$(LC_ALL=C grep -im1 '^tr_TR\.utf-\?8$' < <(locale -a 2>/dev/null) || true)"
if [[ -n "$tr_loc" ]]; then
    repo="$(new_repo make-tr)"
    printf 'INSTALL_DIR := /usr/bin\ninstall:\n\t@true\n' > "$repo/Makefile"
    git -C "$repo" add Makefile
    cat > "$repo/aur/aurgen.install.yaml" <<'EOF'
package:
  name: linux-tool
  install_vars: [UNITDIR=/usr/lib/systemd/system]
EOF
    if ! LC_ALL=tr_TR.UTF-8 run_gen "$repo"; then
        fail "Turkish LC_ALL rejected INSTALL_DIR := or UNITDIR in gen_pkgbuild0" "$tmp/gen.err"
    fi
    if ! LC_ALL=C grep -F -q '# No build steps required' "$repo/aur/PKGBUILD.0"; then
        fail "makefile_default_goal treated INSTALL_DIR := as a build goal under Turkish LC_ALL" "$repo/aur/PKGBUILD.0"
    fi
    LC_ALL=C grep -F -q 'UNITDIR=/usr/lib/systemd/system' "$repo/aur/PKGBUILD.0" || fail "UNITDIR missing from PKGBUILD.0 under Turkish LC_ALL" "$repo/aur/PKGBUILD.0"
else
    printf 'SKIP: tr_TR.UTF-8 unavailable, Turkish-locale INSTALL_DIR and UNITDIR rows not run\n'
fi

# define ... endef bodies are text: a `Usage: make install` line must not become the default goal.
repo="$(new_repo make-define)"
cat > "$repo/Makefile" <<'EOF'
PREFIX ?= /usr
export define HELP_TEXT
Usage: make install
	tabbed: line
define INNER
endef
inner: still in the outer body
.DEFAULT_GOAL := inner
override define NOT_NESTED
endef
install:
	@true
EOF
git -C "$repo" add Makefile
run_gen "$repo" || fail "generation failed for a Makefile with define ... endef" "$tmp/gen.err"
grep -F -q '# No build steps required' "$repo/aur/PKGBUILD.0" || fail "makefile_default_goal read a define body line as the default goal" "$repo/aur/PKGBUILD.0"
(
    export LIB_INSTALL_DIR="$ROOT/lib" AURGEN_ERROR_LOG="$tmp/err.log"
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh" || exit 1
    goal="$(makefile_default_goal "$repo/Makefile")"
    [[ "$goal" == install ]] || fail "define body: expected install, got '$goal'"
    printf 'define HELP\nUsage: make install\nendef\nall:\n\t@true\ninstall: all\n\t@true\n' > "$tmp/define-all.mk"
    goal="$(makefile_default_goal "$tmp/define-all.mk")"
    [[ "$goal" == all ]] || fail "all after define ... endef: expected all, got '$goal'"
    printf 'define := x\nUsage: x\n' > "$tmp/define-var.mk"
    goal="$(makefile_default_goal "$tmp/define-var.mk")"
    [[ "$goal" == Usage ]] || fail "define := assignment opened a block: got '$goal'"
) || exit 1
printf 'define HELP\nUsage: make install\nendef\nall:\n\t@true\ninstall: all\n\t@true\n' > "$repo/Makefile"
run_gen "$repo" || fail "generation failed for a define ... endef Makefile with all" "$tmp/gen.err"
grep -Eq '^    make$' "$repo/aur/PKGBUILD.0" || fail "all after define ... endef did not emit make in build()" "$repo/aur/PKGBUILD.0"

printf 'install: mode = 755\ninstall: private X ?= y\nall: ; CC=gcc true\ninstall:\n\ttrue\n' > "$repo/Makefile"
run_gen "$repo" || fail "generation failed for target-specific variables" "$tmp/gen.err"
grep -Fxq '    make' "$repo/aur/PKGBUILD.0" || fail "target-specific variables hid the default all goal"
