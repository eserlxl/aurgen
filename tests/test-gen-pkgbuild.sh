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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-gen-pkgbuild.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
export XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_LOG AURGEN_ERROR_LOG AURGEN_CONFIG_FILE \
    GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"

# Usage: package_from <recipe> <source tree> <pkgdir>
# Run the recipe's package() from a $srcdir that holds a copy of the tree in
# $pkgname-$pkgver, as makepkg does.
package_from() (
    export srcdir pkgdir="$3"
    srcdir="$(mktemp -d "$tmp/srcdir.XXXXXX")" || exit 1
    # shellcheck disable=SC1090
    source "$1" || exit 1
    # shellcheck disable=SC2154 # set by the recipe
    cp -a -- "$2" "$srcdir/$pkgname-$pkgver" && cd "$srcdir" || exit 1
    package
)

repo="$tmp/repo"
pwned="$tmp/pwned"
payload='"; touch '"$pwned"'; echo "'
stub="$tmp/bin"
mkdir -p "$stub" "$repo/aur" "$repo/bin"
printf '#!/bin/bash\n' > "$repo/bin/hello"
printf 'hello project\n' > "$repo/README.md"
printf '1.0.0\n' >| "$repo/VERSION"

cat > "$stub/gh" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == "repo" && "${2:-}" == "view" ]]; then
    printf '%s\n' "${AURGEN_TEST_DESC}"
    exit 0
fi
exit 0
EOF
chmod +x "$stub/gh"

cat > "$repo/aur/aurgen.install.yaml" <<EOF
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: ['${payload}']
package:
  keep: [VERSION, share/help/, README.md]
EOF

git -C "$repo" init -q
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" remote add origin "https://example.com/testuser/testpkg.git"
git -C "$repo" add README.md bin/hello VERSION
git -C "$repo" commit -q -m init
# No trailing newline: gen_pkgbuild0 rewrites this file and must keep the rule.
{
    printf '%s\n' '*.md export-ignore' 'VERSION export-ignore export-subst'
    printf 'VERSION.txt\texport-ignore\n'
    printf '%s\n' \
        'share/help/a.md export-ignore' 'share/helper/a.md export-ignore' \
        'README.md export-ignore'
    printf '*.png binary'
} >| "$repo/.gitattributes"
chmod 0644 "$repo/.gitattributes"
cp "$repo/.gitattributes" "$tmp/gitattributes.original" || exit 1

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo"
    export AUR_DIR="$repo/aur"
    export PKGNAME=testpkg
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="$payload"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    # init.sh loads the config before gen_pkgbuild0, so package.keep is known.
    load_aurgen_config || exit 1
    gen_pkgbuild0 || exit 1
    cp "$repo/.gitattributes" "$tmp/gitattributes.first"
    stat -c %a "$repo/.gitattributes" >| "$tmp/gitattributes.mode"
    # A second run is byte-identical.
    generate_gitattributes_from_filter || exit 1
    cp "$repo/.gitattributes" "$tmp/gitattributes.second"
    # Fail one rule partway through both a new block and a replacement block.
    for original in "$tmp/gitattributes.original" "$tmp/gitattributes.second"; do
        cp "$original" "$repo/.gitattributes" || exit 1
        if (
            printf() {
                if [[ "${2:-}" == '/share/help/** -export-ignore' ]]; then
                    builtin printf '%s' '/share/help/'
                    return 1
                fi
                # shellcheck disable=SC2059 # Forward the caller's format and arguments.
                builtin printf "$@"
            }
            gen_pkgbuild0
        ); then
            echo "gen_pkgbuild0 succeeded after a partial .gitattributes write" >&2
            exit 1
        fi
        if ! cmp -s "$original" "$repo/.gitattributes" || [[ "$(stat -c %a "$repo/.gitattributes")" != 644 ]]; then
            echo "a failed rewrite changed the contents or mode of .gitattributes" >&2
            exit 1
        fi
        if compgen -G "$repo/.gitattributes.*" >/dev/null; then
            echo "a failed rewrite left a temporary .gitattributes file" >&2
            exit 1
        fi
    done
    # Removing a path from package.keep drops its override on the next run.
    # shellcheck disable=SC2034 # read by generate_gitattributes_from_filter
    PKG_KEEP=(VERSION share/help/)
    generate_gitattributes_from_filter || exit 1
    cp "$repo/.gitattributes" "$tmp/gitattributes.dropped"
    # A BEGIN marker without its END leaves the file untouched instead of eating user lines.
    printf '%s\n' '# BEGIN aurgen export-ignore' 'docs/** export-ignore' '*.png binary' >| "$repo/.gitattributes"
    cp "$repo/.gitattributes" "$tmp/gitattributes.unbalanced.want"
    generate_gitattributes_from_filter || exit 1
    cp "$repo/.gitattributes" "$tmp/gitattributes.unbalanced"
    # END before BEGIN is just as broken: the copy would drop the lines after BEGIN.
    printf '%s\n' '# END aurgen export-ignore' 'docs/** export-ignore' '# BEGIN aurgen export-ignore' '*.png binary' >| "$repo/.gitattributes"
    cp "$repo/.gitattributes" "$tmp/gitattributes.misordered.want"
    generate_gitattributes_from_filter || exit 1
    cp "$repo/.gitattributes" "$tmp/gitattributes.misordered"
) >"$tmp/gen.out" 2>"$tmp/gen.err"; then
    echo "gen_pkgbuild0 failed"
    cat "$tmp/gen.err"
    cat "$tmp/err.log"
    exit 1
fi

{
    printf '%s\n' '*.md export-ignore' 'VERSION export-ignore export-subst'
    printf 'VERSION.txt\texport-ignore\n'
    printf '%s\n' 'share/help/a.md export-ignore' 'share/helper/a.md export-ignore' \
        'README.md export-ignore' '*.png binary' \
        '# BEGIN aurgen export-ignore' \
        '/VERSION -export-ignore' \
        '/share/help/** -export-ignore' '/README.md -export-ignore' \
        '# END aurgen export-ignore'
} >| "$tmp/gitattributes.want"
if ! cmp -s "$tmp/gitattributes.want" "$tmp/gitattributes.first"; then
    echo "keep overrides are missing or existing attributes changed"
    diff -u "$tmp/gitattributes.want" "$tmp/gitattributes.first" || true
    exit 1
fi
if [[ "$(cat "$tmp/gitattributes.mode")" != 644 ]]; then
    echo "rewriting .gitattributes changed its mode to $(cat "$tmp/gitattributes.mode")"
    exit 1
fi
if compgen -G "$repo/.gitattributes.*" >/dev/null; then
    echo "rewriting .gitattributes left a temp file: $(compgen -G "$repo/.gitattributes.*")"
    exit 1
fi
if ! cmp -s "$tmp/gitattributes.first" "$tmp/gitattributes.second"; then
    echo "second generate_gitattributes_from_filter run was not byte-identical"
    diff -u "$tmp/gitattributes.first" "$tmp/gitattributes.second" || true
    exit 1
fi
{
    printf '%s\n' '*.md export-ignore' 'VERSION export-ignore export-subst'
    printf 'VERSION.txt\texport-ignore\n'
    printf '%s\n' 'share/help/a.md export-ignore' 'share/helper/a.md export-ignore' \
        'README.md export-ignore' '*.png binary' \
        '# BEGIN aurgen export-ignore' \
        '/VERSION -export-ignore' \
        '/share/help/** -export-ignore' \
        '# END aurgen export-ignore'
} >| "$tmp/gitattributes.dropped.want"
if ! cmp -s "$tmp/gitattributes.dropped.want" "$tmp/gitattributes.dropped"; then
    echo "dropped package.keep path kept its override or changed rules outside the block"
    diff -u "$tmp/gitattributes.dropped.want" "$tmp/gitattributes.dropped" || true
    exit 1
fi
cp "$tmp/gitattributes.first" "$repo/.gitattributes"
got=$(git -C "$repo" check-attr export-ignore -- VERSION share/help/a.md README.md \
    VERSION.txt share/helper/a.md notes.md docs/README.md) || exit 1
if [[ "$got" != $'VERSION: export-ignore: unset\nshare/help/a.md: export-ignore: unset\nREADME.md: export-ignore: unset\nVERSION.txt: export-ignore: set\nshare/helper/a.md: export-ignore: set\nnotes.md: export-ignore: set\ndocs/README.md: export-ignore: set' ]]; then
    echo "keep overrides did not preserve export-ignore for unkept paths"
    printf '%s\n' "$got"
    exit 1
fi
if [[ "$(git -C "$repo" check-attr export-subst -- VERSION)" != 'VERSION: export-subst: set' ]]; then
    echo "keep override lost export-subst"
    exit 1
fi
cp "$tmp/gitattributes.dropped" "$repo/.gitattributes"
if [[ "$(git -C "$repo" check-attr export-ignore -- README.md)" != 'README.md: export-ignore: set' ]]; then
    echo "path removed from package.keep stayed unignored"
    exit 1
fi
if ! cmp -s "$tmp/gitattributes.unbalanced.want" "$tmp/gitattributes.unbalanced"; then
    echo "an unbalanced aurgen block marker rewrote .gitattributes"
    diff -u "$tmp/gitattributes.unbalanced.want" "$tmp/gitattributes.unbalanced" || true
    exit 1
fi
if ! cmp -s "$tmp/gitattributes.misordered.want" "$tmp/gitattributes.misordered"; then
    echo "an END-before-BEGIN aurgen block rewrote .gitattributes"
    diff -u "$tmp/gitattributes.misordered.want" "$tmp/gitattributes.misordered" || true
    exit 1
fi

pkgbuild="$repo/aur/PKGBUILD.0"
if [[ ! -f "$pkgbuild" ]]; then
    echo "PKGBUILD.0 was not written"
    exit 1
fi
if [[ -e "$pwned" ]]; then
    echo "payload executed during generation"
    exit 1
fi
if ! grep -F -x -q -- "pkgdesc='${payload}'" "$pkgbuild"; then
    echo "pkgdesc was not emitted as a single-quoted value"
    cat "$pkgbuild"
    exit 1
fi
if ! grep -F -q -- "'${payload}'" < <(grep -F "copy_tree" "$pkgbuild"); then
    echo "exclude pattern was not emitted as a single-quoted argument"
    cat "$pkgbuild"
    exit 1
fi
if grep -E '(^|[^[:alnum:]_])eval([^[:alnum:]_]|$)' "$pkgbuild" >/dev/null; then
    echo "PKGBUILD.0 still evals a command string"
    exit 1
fi
if ! bash -n "$pkgbuild"; then
    echo "bash -n failed"
    cat "$pkgbuild"
    exit 1
fi

(
    mkdir -p "$tmp/pkgroot"
    package_from "$pkgbuild" "$repo" "$tmp/pkgroot"
    [[ -f "$tmp/pkgroot/usr/bin/hello" ]] || exit 1
) >"$tmp/src.out" 2>"$tmp/src.err"
status=$?
if [[ -e "$pwned" ]]; then
    echo "payload executed while sourcing PKGBUILD.0"
    exit 1
fi
if (( status != 0 )); then
    echo "sourcing PKGBUILD.0 failed: $status"
    cat "$tmp/src.err"
    cat "$pkgbuild"
    exit 1
fi

# check_pkgbuild0 accepts a description that starts with a quote, and still refuses an empty one.
check_desc() (
    export LIB_INSTALL_DIR="$ROOT/lib"
    export AUR_DIR="$tmp/desc"
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export color_enabled=0
    mkdir -p "$AUR_DIR"
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    # shellcheck source=../lib/check-pkgbuild0.sh
    source "$ROOT/lib/check-pkgbuild0.sh"
    {
        printf '%s\n' 'pkgname=demo' 'pkgver=1.0.0' 'pkgrel=1'
        printf 'pkgdesc=%s\n' "$(pkgbuild_squote "$1")"
        printf '%s\n' "url='https://github.com/example/demo'" "license=('MIT')" "source=('demo.tar.gz')"
    } >| "$AUR_DIR/PKGBUILD.0"
    check_pkgbuild0
)
if ! check_desc "'x' tool" >"$tmp/desc.out" 2>&1; then
    echo "check_pkgbuild0 refused a description that starts with a quote"
    cat "$tmp/desc.out"
    exit 1
fi
if check_desc "" >"$tmp/desc-empty.out" 2>&1; then
    echo "check_pkgbuild0 accepted an empty description"
    exit 1
fi

# A copy destination that breaks out of its double quotes is refused.
cat > "$repo/aur/aurgen.install.yaml" <<YAML
executables:
  source: bin
  destination: usr/bin${payload}
  permissions: executable
YAML
rm -f "$repo/aur/PKGBUILD.0"
if (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo"
    export AUR_DIR="$repo/aur"
    export PKGNAME=testpkg
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="demo"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0
) >"$tmp/gen2.out" 2>"$tmp/gen2.err"; then
    echo "gen_pkgbuild0 accepted an unsafe copy destination"
    exit 1
fi
if [[ -e "$repo/aur/PKGBUILD.0" ]]; then
    echo "a refused copy rule left a partial PKGBUILD.0"
    exit 1
fi

# A destination that climbs out of $pkgdir is refused and leaves no PKGBUILD.0.
cat > "$repo/aur/aurgen.install.yaml" <<'YAML'
executables:
  source: bin
  destination: ../outside
  permissions: executable
YAML
rm -f "$repo/aur/PKGBUILD.0"
if (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo"
    export AUR_DIR="$repo/aur"
    export PKGNAME=testpkg
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="demo"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0
) >"$tmp/gen-dotdot.out" 2>"$tmp/gen-dotdot.err"; then
    echo "gen_pkgbuild0 accepted a copy destination that climbs out of the package"
    exit 1
fi
if [[ -e "$repo/aur/PKGBUILD.0" ]]; then
    echo "a refused copy rule left a partial PKGBUILD.0"
    exit 1
fi
if ! grep -F -q 'Unsafe copy rule' "$tmp/gen-dotdot.err"; then
    echo "a climbing copy destination was not reported as an unsafe copy rule"
    cat "$tmp/gen-dotdot.err"
    exit 1
fi

# $pkgname stays a package-time expansion in an otherwise normal destination.
cat > "$repo/aur/aurgen.install.yaml" <<'YAML'
executables:
  source: bin
  destination: usr/lib/$pkgname
  permissions: executable
YAML
rm -f "$repo/aur/PKGBUILD.0"
if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo"
    export AUR_DIR="$repo/aur"
    export PKGNAME=testpkg
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="demo"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 || exit 1
) >"$tmp/gen-pkgname.out" 2>"$tmp/gen-pkgname.err"; then
    echo "gen_pkgbuild0 refused a destination that contains \$pkgname"
    cat "$tmp/gen-pkgname.err"
    exit 1
fi
if ! grep -F -q '"usr/lib/$pkgname"' < <(grep -F 'copy_tree' "$repo/aur/PKGBUILD.0"); then
    echo "\$pkgname was not kept in the copy destination"
    cat "$repo/aur/PKGBUILD.0"
    exit 1
fi

# Bracket lists keep a leading space and optional quotes on later items.
cat > "$repo/aur/aurgen.install.yaml" <<'YAML'
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: [test, "temp"]
YAML
if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo"
    export AUR_DIR="$repo/aur"
    export PKGNAME=testpkg
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="demo"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 || exit 1
) >"$tmp/gen3.out" 2>"$tmp/gen3.err"; then
    echo "gen_pkgbuild0 failed for bracketed exclusions"
    cat "$tmp/gen3.err"
    exit 1
fi
pkgbuild="$repo/aur/PKGBUILD.0"
matched=0
while IFS= read -r copy_line; do
    if [[ "$copy_line" == *" 'test' 'temp'" ]]; then
        matched=1
    fi
done < <(grep -F 'copy_tree' "$pkgbuild")
if (( matched != 1 )); then
    echo "copy_tree line does not end with 'test' 'temp'"
    cat "$pkgbuild"
    exit 1
fi

# A tracked name with shell metacharacters is not a release source entry.
trick='a$(touch pwned)b.txt'
printf 'x\n' > "$repo/$trick"
git -C "$repo" add -- "$trick"
git -C "$repo" commit -q -m "track metacharacter name"
git -C "$repo" remote remove origin
rm -f "$repo/aur/PKGBUILD.0" "$repo/pwned"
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
    export AURGEN_TEST_DESC="demo"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 || exit 1
) >"$tmp/gen4.out" 2>"$tmp/gen4.err"; then
    echo "gen_pkgbuild0 failed for a metacharacter source name"
    cat "$tmp/gen4.err"
    exit 1
fi
pkgbuild="$repo/aur/PKGBUILD.0"
if grep -F -q -- "$trick" "$pkgbuild"; then
    echo "release source array included a tracked filename"
    cat "$pkgbuild"
    exit 1
fi
if ! grep -F -x -q 'source=("$pkgname-$pkgver.tar.gz")' "$pkgbuild"; then
    echo "release PKGBUILD.0 should have one source entry"
    cat "$pkgbuild"
    exit 1
fi
if ! bash -n "$pkgbuild"; then
    echo "bash -n failed for a metacharacter source name"
    cat "$pkgbuild"
    exit 1
fi
(
    cd "$repo" || exit 1
    # shellcheck disable=SC1090
    source "$pkgbuild"
) >"$tmp/src4.out" 2>"$tmp/src4.err"
status=$?
if [[ -e "$repo/pwned" ]]; then
    echo "metacharacter source name executed while sourcing PKGBUILD.0"
    exit 1
fi
if (( status != 0 )); then
    echo "sourcing PKGBUILD.0 with a metacharacter source name failed: $status"
    cat "$tmp/src4.err"
    exit 1
fi

# Release kind writes the file list without asking the remote which tag exists.
real_git="$(command -v git)"
: > "$tmp/git-argv"
cat > "$stub/git" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$tmp/git-argv"
if [[ " \$* " == *" ls-remote "* ]]; then
    exit 1
fi
exec "$real_git" "\$@"
EOF
chmod +x "$stub/git"
"$real_git" -C "$repo" remote add origin "https://github.com/testuser/testpkg.git"
"$real_git" -C "$repo" tag v1.2.3
rm -f "$repo/aur/PKGBUILD.0"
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
    export AURGEN_TEST_DESC="demo"
    export color_enabled=0
    unset PKG_SOURCE
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 || exit 1
) >"$tmp/gen5.out" 2>"$tmp/gen5.err"; then
    echo "gen_pkgbuild0 failed while a git ls-remote stub was on PATH"
    cat "$tmp/gen5.err"
    exit 1
fi
if [[ ! -s "$tmp/git-argv" ]]; then
    echo "git stub recorded no invocations"
    exit 1
fi
if grep -Eq '(^|[[:space:]])ls-remote([[:space:]]|$)' "$tmp/git-argv"; then
    echo "gen_pkgbuild0 called git ls-remote"
    cat "$tmp/git-argv"
    exit 1
fi
pkgbuild="$repo/aur/PKGBUILD.0"
if grep -F -q 'source=("git+' "$pkgbuild"; then
    echo "release kind wrote a VCS source line"
    cat "$pkgbuild"
    exit 1
fi
tracked=$(git -C "$repo" ls-files | wc -l)
source_lines=$(grep -c -E '^source=' "$pkgbuild" || true)
if (( tracked < 2 )) || [[ "$source_lines" != 1 ]] || ! grep -F -x -q 'source=("$pkgname-$pkgver.tar.gz")' "$pkgbuild"; then
    echo "release PKGBUILD.0 should have one source entry"
    echo "tracked=$tracked source_lines=$source_lines"
    cat "$pkgbuild"
    exit 1
fi

# An unknown build system with release sources still produces a valid template.
unknown_repo="$tmp/unknown-repo"
mkdir -p "$unknown_repo/lib" "$tmp/unknown-aur"
printf 'int main(void) { return 0; }\n' >| "$unknown_repo/lib/unknown.c"
printf '1.0.0\n' >| "$unknown_repo/VERSION"
git -C "$unknown_repo" init -q
git -C "$unknown_repo" remote add origin "https://github.com/testuser/unknownpkg.git"
git -C "$unknown_repo" add lib/unknown.c VERSION
if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$unknown_repo"
    export AUR_DIR="$tmp/unknown-aur"
    export PKGNAME=unknownpkg
    export AURGEN_ERROR_LOG="$tmp/err-unknown.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="unknown project"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    # shellcheck source=../lib/check-pkgbuild0.sh
    source "$ROOT/lib/check-pkgbuild0.sh"
    export PKG_SOURCE=release
    gen_pkgbuild0 || exit 1
    grep -F -q '# Add your build steps here' "$AUR_DIR/PKGBUILD.0" || exit 1
    bash -n "$AUR_DIR/PKGBUILD.0" || exit 1
    check_pkgbuild0 || exit 1
) >| "$tmp/gen-unknown.out" 2>| "$tmp/gen-unknown.err"; then
    echo "gen_pkgbuild0 produced an invalid template for an unknown build system"
    cat "$tmp/gen-unknown.err"
    exit 1
fi

# A package.json project must fail the package when its build script fails.
# --if-present still lets a project with no build script through.
node_repo="$tmp/node-repo"
mkdir -p "$node_repo/aur"
printf '%s\n' '{"name":"nodepkg","version":"1.0.0"}' > "$node_repo/package.json"
printf '%s\n' 'node project' > "$node_repo/README.md"
git -C "$node_repo" init -q
git -C "$node_repo" config user.email "t@example.com"
git -C "$node_repo" config user.name "t"
git -C "$node_repo" remote add origin "https://example.com/testuser/nodepkg.git"
git -C "$node_repo" add package.json README.md
git -C "$node_repo" commit -q -m init
if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$node_repo"
    export AUR_DIR="$node_repo/aur"
    export PKGNAME=nodepkg
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="node project"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 || exit 1
) >"$tmp/gen-node.out" 2>"$tmp/gen-node.err"; then
    echo "gen_pkgbuild0 failed for a package.json project"
    cat "$tmp/gen-node.err"
    exit 1
fi
pkgbuild="$node_repo/aur/PKGBUILD.0"
build_fn="$(awk '/^build\(\)/,/^}/' "$pkgbuild")"
if ! grep -F -q 'npm run build --if-present' <<<"$build_fn"; then
    echo "node build() did not run npm with --if-present"
    printf '%s\n' "$build_fn"
    exit 1
fi
if grep -F -q '|| true' <<<"$build_fn"; then
    echo "node build() still ignores a failing build script"
    printf '%s\n' "$build_fn"
    exit 1
fi

if ! grep -qx '\*\.png binary' "$repo/.gitattributes"; then
    echo "gen_pkgbuild0 dropped the unterminated last line of .gitattributes"
    cat "$repo/.gitattributes"
    exit 1
fi

# A project without .gitattributes does not get one.
fresh="$tmp/no-attr"
mkdir -p "$fresh/bin" "$fresh/aur"
printf '#!/bin/bash\n' > "$fresh/bin/hello"
git -C "$fresh" init -q
git -C "$fresh" config user.email "t@example.com"
git -C "$fresh" config user.name "t"
git -C "$fresh" remote add origin "https://example.com/testuser/testpkg.git"
git -C "$fresh" add bin/hello
git -C "$fresh" commit -q -m init
if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$fresh"
    export AUR_DIR="$fresh/aur"
    export PKGNAME=testpkg
    export AURGEN_ERROR_LOG="$tmp/err-fresh.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="fresh"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 || exit 1
) >"$tmp/gen-fresh.out" 2>"$tmp/gen-fresh.err"; then
    echo "gen_pkgbuild0 failed without .gitattributes"
    cat "$tmp/gen-fresh.err"
    exit 1
fi
if [[ -e "$fresh/.gitattributes" ]]; then
    echo "gen_pkgbuild0 created .gitattributes in a project that had none"
    exit 1
fi


# The project's remote and tags come from PROJECT_ROOT, not from the cwd.
elsewhere="$tmp/elsewhere"
mkdir -p "$elsewhere"
git -C "$elsewhere" init -q
git -C "$elsewhere" config user.email "o@example.com"
git -C "$elsewhere" config user.name "o"
git -C "$elsewhere" remote add origin "https://github.com/other/unrelated.git"
git -C "$elsewhere" commit -q --allow-empty -m init
git -C "$elsewhere" tag v9.9.9
git -C "$fresh" remote set-url origin "https://github.com/fixture/testpkg.git"
if ! (
    cd "$elsewhere" || exit 1
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$fresh"
    export AUR_DIR="$fresh/aur"
    export PKGNAME=testpkg
    export AURGEN_ERROR_LOG="$tmp/err-cwd.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="cwd"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 || exit 1
) >"$tmp/gen-cwd.out" 2>"$tmp/gen-cwd.err"; then
    echo "gen_pkgbuild0 failed from another cwd"
    cat "$tmp/gen-cwd.err"
    exit 1
fi
if ! grep -F -q "url='https://github.com/fixture/testpkg'" "$fresh/aur/PKGBUILD.0"; then
    echo "gen_pkgbuild0 read the remote of the cwd, not PROJECT_ROOT"
    grep '^url=' "$fresh/aur/PKGBUILD.0"
    exit 1
fi
if grep -q '^pkgver=9\.9\.9$' "$fresh/aur/PKGBUILD.0"; then
    echo "gen_pkgbuild0 took the version from the cwd's tag"
    exit 1
fi

# filter_shipped_sources decides what the release tarball holds: everything but aur/ and the
# key and secret files, in any directory.
got=$(
    export LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$tmp"
    export AURGEN_ERROR_LOG="$tmp/err-ship.log"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    PKG_KEEP=(aur/kept.txt keys/)
    PKG_EXCLUDE=(LICENSE drop/)
    printf '%s\n' .env .env.local conf/.env conf/.env.prod secrets.yml .env.example conf/.env.sample secrets.go .netrc ci/id_ed25519 ci/id_ed25519.pub .ssh/config \
        .server.key.swp conf/.env~ ci.token tls/server.pem release.sig.asc a.gpg b.p12 .envrc conf/.my.cnf .vault-token \
        aur/PKGBUILD.0 drop/x LICENSE LICENSE-MIT aur/kept.txt keys/pub.asc node_modules/x.sh src/a.pyc lib/x.so \
        doc/guide.md VERSION .github/ci.yml dist/x.zip -n -e 'two words.html' café.csv | filter_shipped_sources
) || { echo "filter_shipped_sources failed"; exit 1; }
if [[ "$got" != $'.env.example\nconf/.env.sample\nsecrets.go\nci/id_ed25519.pub\nLICENSE\nLICENSE-MIT\naur/kept.txt\nkeys/pub.asc\nnode_modules/x.sh\nsrc/a.pyc\nlib/x.so\ndoc/guide.md\nVERSION\n.github/ci.yml\ndist/x.zip\n-n\n-e\ntwo words.html\ncafé.csv' ]]; then
    echo "filter_shipped_sources kept the wrong files:"
    printf '%s\n' "$got"
    exit 1
fi

# Every name that marks a key or credentials is held back, in the root and below it, and so
# is a backup copy. A settings template and the source code that handles secrets ship.
got=$(
    export LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$tmp"
    export AURGEN_ERROR_LOG="$tmp/err-secret.log"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    secret=(.env .env.prod .netrc .pypirc .git-credentials .htpasswd .pgpass .docker/config.json .dockercfg .envrc
        .my.cnf .mylogin.cnf .vault-token .s3cfg .boto id_rsa id_dsa id_ecdsa id_ed25519
        .ssh/config .gnupg/trustdb .aws/config .kube/config
        x.{token,secret,password,passwd,credentials,key,pem,crt,csr,pfx,p12,jks,keystore,asc,gpg,age,enc,dec})
    printf '%s\n' "${secret[@]}" "${secret[@]/#/conf/}" secrets.yml x.key~ x.key.{bak,orig,swp,swo} \
        {,conf/}.env.{example,sample,template} secrets.{go,rs,c,h,cpp,hpp} conf/secrets.yml x.key.txt | filter_shipped_sources
) || { echo "filter_shipped_sources failed on credential names"; exit 1; }
if [[ "$got" != "$(printf '%s\n' {,conf/}.env.{example,sample,template} secrets.{go,rs,c,h,cpp,hpp} conf/secrets.yml x.key.txt)" ]]; then
    echo "filter_shipped_sources shipped the wrong names:"
    printf '%s\n' "$got"
    exit 1
fi

# filter_pkgbuild_sources decides what detection looks at.
got=$(
    export LIB_INSTALL_DIR="$ROOT/lib"
    export AURGEN_ERROR_LOG="$tmp/err-filter.log"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    printf '%s\n' node_modules/x.sh src/a.pyc .env doc/guide.md notes.md VERSION \
        LICENSE.md docs/LICENSE.md bin/tool -n -e lib/x.sh share/data.csv share/help/a.md | filter_pkgbuild_sources
) || { echo "filter_pkgbuild_sources failed"; exit 1; }
if [[ "$got" != $'LICENSE.md\nbin/tool\n-n\n-e\nlib/x.sh' ]]; then
    echo "filter_pkgbuild_sources kept the wrong files:"
    printf '%s\n' "$got"
    exit 1
fi

# LICENSE-* files are license files only when no standard one exists (a dual-licensed repo);
# next to a LICENSE they follow the usual rules, so LICENSE-THIRD-PARTY.md is passed over.
lic_root="$tmp/filter-lic"
mkdir -p "$lic_root"
for with_license in 1 0; do
    rm -f "$lic_root/LICENSE"
    (( with_license )) && printf 'MIT License\n' > "$lic_root/LICENSE"
    got=$(
        export LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$lic_root"
        export AURGEN_ERROR_LOG="$tmp/err-filter-lic.log"
        export color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        printf '%s\n' LICENSE-THIRD-PARTY.md LICENSE-MIT bin/tool | filter_pkgbuild_sources
    ) || { echo "filter_pkgbuild_sources failed (license $with_license)"; exit 1; }
    if (( with_license )); then want=$'LICENSE-MIT\nbin/tool'; else want=$'LICENSE-THIRD-PARTY.md\nLICENSE-MIT\nbin/tool'; fi
    if [[ "$got" != "$want" ]]; then
        echo "filter_pkgbuild_sources with LICENSE=$with_license kept: $got"
        exit 1
    fi
done

got=$(
    export LIB_INSTALL_DIR="$ROOT/lib"
    export AURGEN_ERROR_LOG="$tmp/err-filter-keep.log"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    # shellcheck disable=SC2034 # read by filter_pkgbuild_sources
    PKG_KEEP=(VERSION share/help/)
    printf '%s\n' VERSION VERSION.txt share/help/a.md share/help/nested/b.csv \
        share/helper/a.md notes.md | filter_pkgbuild_sources
) || { echo "filter_pkgbuild_sources with keep failed"; exit 1; }
if [[ "$got" != $'VERSION\nshare/help/a.md\nshare/help/nested/b.csv' ]]; then
    echo "filter_pkgbuild_sources did not honour exact paths and directory prefixes:"
    printf '%s\n' "$got"
    exit 1
fi

# package.exclude drops exact paths and directory prefixes while an exact package.keep entry still wins.
excl_repo="$tmp/excl-repo"
mkdir -p "$excl_repo/aur" "$excl_repo/examples/sub" "$excl_repo/tests/fixtures"
printf '#!/bin/bash\necho hi\n' > "$excl_repo/tool.sh"
chmod +x "$excl_repo/tool.sh"
printf '#!/bin/bash\njq .\n' > "$excl_repo/examples/demo.sh"
printf '#!/bin/bash\ncurl https://example.com\n' > "$excl_repo/examples/sub/nested.sh"
printf '#!/bin/bash\necho kept\n' > "$excl_repo/examples/kept.sh"
printf '#!/bin/bash\nrsync -a a b\n' > "$excl_repo/tests/fixtures/fix.sh"
printf 'MIT License\n' > "$excl_repo/LICENSE"
: > "$excl_repo/.gitattributes"
cat > "$excl_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  keep: [examples/kept.sh]
  exclude: [examples/, tests/fixtures/fix.sh]
YAML
git -C "$excl_repo" init -q
git -C "$excl_repo" config user.email "t@example.com"
git -C "$excl_repo" config user.name "t"
git -C "$excl_repo" remote add origin "https://github.com/testuser/exclpkg.git"
git -C "$excl_repo" add tool.sh examples/demo.sh examples/sub/nested.sh examples/kept.sh tests/fixtures/fix.sh LICENSE .gitattributes
git -C "$excl_repo" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$excl_repo"
    export AUR_DIR="$excl_repo/aur"
    export PKGNAME=exclpkg
    export AURGEN_ERROR_LOG="$tmp/err-filter-exclude.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="exclude test"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    # shellcheck source=../lib/modes/config.sh
    source "$ROOT/lib/modes/config.sh"
    load_aurgen_config || exit 1
    filtered="$(git -C "$excl_repo" ls-files | filter_pkgbuild_sources)"
    [[ "$filtered" == $'LICENSE\nexamples/kept.sh\ntool.sh' ]] || {
        echo "unexpected filtered sources with package.exclude: [$filtered]"
        exit 1
    }
    generate_gitattributes_from_filter || exit 1
    for p in examples/demo.sh examples/sub/nested.sh tests/fixtures/fix.sh; do
        [[ "$(git -C "$excl_repo" check-attr -z export-ignore -- "$p" | tr '\0' '|')" == *"|set|" ]] || {
            echo "excluded path $p was not marked export-ignore"
            cat "$excl_repo/.gitattributes"
            exit 1
        }
    done
    for p in tool.sh examples/kept.sh LICENSE; do
        [[ "$(git -C "$excl_repo" check-attr -z export-ignore -- "$p" | tr '\0' '|')" != *"|set|" ]] || {
            echo "kept path $p was wrongly marked export-ignore"
            cat "$excl_repo/.gitattributes"
            exit 1
        }
    done
    rt_deps="$(detect_runtime_deps 2>/dev/null)"
    [[ " $rt_deps " != *" jq "* && " $rt_deps " != *" curl "* && " $rt_deps " != *" rsync "* ]] || {
        echo "excluded scripts leaked into runtime depends: [$rt_deps]"
        exit 1
    }
    eff="$(mode_config show effective)"
    grep -Fxq 'exclude:' <<< "$eff" || { echo "effective config missing exclude header"; exit 1; }
    grep -Fxq '  - examples/' <<< "$eff" || { echo "effective config missing examples/ entry"; exit 1; }
); then
    echo "package.exclude test failed"
    exit 1
fi

# copy_tree recreates symlinks alongside regular files in copied directories.
symrepo="$tmp/sym-repo"
mkdir -p "$symrepo/bin" "$symrepo/aur" "$symrepo/share/man/man1" "$symrepo/etc/private"
touch "$symrepo/share/man/man1/tool.1" "$symrepo/etc/private/"{conf,hook}
chmod +x "$symrepo/share/man/man1/tool.1" "$symrepo/etc/private/hook"
printf '#!/bin/bash\nexit 0\n' > "$symrepo/bin/tool"
chmod +x "$symrepo/bin/tool"
ln -s tool "$symrepo/bin/alias"
cat > "$symrepo/aur/aurgen.install.yaml" <<'YAML'
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: []
config:
  source: etc
  destination: etc/$pkgname
  permissions: read-only
shared_data:
  source: share
  destination: usr/share/$pkgname
  permissions: 640
YAML
git -C "$symrepo" init -q
git -C "$symrepo" config user.email "t@example.com"
git -C "$symrepo" config user.name "t"
git -C "$symrepo" remote add origin "https://example.com/testuser/testpkg.git"
git -C "$symrepo" add bin share etc aur/aurgen.install.yaml
git -C "$symrepo" commit -q -m "symlinks in copy rule"
if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$symrepo"
    export AUR_DIR="$symrepo/aur"
    export PKGNAME=testpkg
    export AURGEN_ERROR_LOG="$tmp/err-symlink.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="symlink"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 || exit 1
) >"$tmp/gen-symlink.out" 2>"$tmp/gen-symlink.err"; then
    echo "gen_pkgbuild0 failed for symlink repo"
    cat "$tmp/gen-symlink.err"
    exit 1
fi
# A share/ that mirrors the system tree by now is named; the private etc/ is not.
if [[ "$(command grep -F 'mirrors the system tree now' "$tmp/gen-symlink.err")" != \
      '[gen-pkgbuild0] share/ mirrors the system tree now, but the configuration still installs it below usr/share/$pkgname. Set its destination to usr/share.' ]]; then
    echo "wrong warning about destinations that no longer fit"
    cat "$tmp/gen-symlink.err"
    exit 1
fi

pkgdir="$tmp/sym-pkgdir"
mkdir -p "$pkgdir"
if ! package_from "$symrepo/aur/PKGBUILD.0" "$symrepo" "$pkgdir" >"$tmp/package-symlink.out" 2>"$tmp/package-symlink.err"; then
    echo "generated package() copy_tree failed"
    cat "$tmp/package-symlink.err"
    exit 1
fi
if [[ ! -f "$pkgdir/usr/bin/tool" || -L "$pkgdir/usr/bin/tool" ]]; then
    echo "tool missing or is a symlink in pkgdir"
    exit 1
fi
if [[ ! -L "$pkgdir/usr/bin/alias" ]]; then
    echo "alias missing or not a symlink in pkgdir"
    exit 1
fi
if [[ "$(readlink "$pkgdir/usr/bin/alias")" != "tool" ]]; then
    echo "alias symlink does not point to tool"
    exit 1
fi
# A read-only rule keeps a helper program executable; an octal mode applies to every file.
got="$(cd "$pkgdir" && stat -c '%a %n' etc/testpkg/private/* usr/share/testpkg/man/man1/*)"
if [[ "$got" != $'644 etc/testpkg/private/conf\n755 etc/testpkg/private/hook\n640 usr/share/testpkg/man/man1/tool.1' ]]; then
    echo "copy_tree installed wrong file modes:"
    printf '%s\n' "$got"
    exit 1
fi

# generate_gitattributes_from_filter must match kept paths literally (not as regexes).
litrepo="$tmp/literal-gitattr"
mkdir -p "$litrepo/bin" "$litrepo/docs" "$litrepo/aur"
printf '#!/bin/bash\nexit 0\n' > "$litrepo/bin/[draft]+1.sh"
printf 'keep me\n' >| "$litrepo/docs/[draft]+1.txt"
printf 'ignore me\n' >| "$litrepo/docs/temp.key"
: > "$litrepo/.gitattributes"
cat > "$litrepo/aur/aurgen.install.yaml" <<'YAML'
executables:
  source: bin
  destination: usr/bin
  permissions: executable
YAML
git -C "$litrepo" init -q
git -C "$litrepo" config user.email "t@example.com"
git -C "$litrepo" config user.name "t"
git -C "$litrepo" add 'bin/[draft]+1.sh' 'docs/[draft]+1.txt' docs/temp.key aur/aurgen.install.yaml .gitattributes
git -C "$litrepo" commit -q -m "literal path test"
if ! (
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$litrepo"
    export AUR_DIR="$litrepo/aur"
    export AURGEN_ERROR_LOG="$tmp/err-literal.log"
    export AURGEN_MODE=test
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    generate_gitattributes_from_filter || exit 1
) >"$tmp/lit.out" 2>"$tmp/lit.err"; then
    echo "generate_gitattributes_from_filter failed on regex-metachar paths"
    cat "$tmp/lit.err"
    exit 1
fi
for kept_path in 'bin/[draft]+1.sh' 'docs/[draft]+1.txt'; do
    if [[ "$(git -C "$litrepo" check-attr -z export-ignore -- "$kept_path" | tr '\0' '|')" == *"|set|" ]]; then
        echo "kept path $kept_path was wrongly marked export-ignore:"
        cat "$litrepo/.gitattributes"
        exit 1
    fi
done
[[ "$(git -C "$litrepo" check-attr -z export-ignore -- docs/temp.key | tr '\0' '|')" == *"|set|" ]] || {
    echo "non-kept path docs/temp.key should be marked export-ignore:"
    cat "$litrepo/.gitattributes"
    exit 1
}

# gen_pkgbuild0 must preserve caller nounset state across both validation errors and success.
nounset_repo="$tmp/nounset-repo"
mkdir -p "$nounset_repo/aur"
printf '#!/bin/bash\nexit 0\n' > "$nounset_repo/run.sh"
chmod +x "$nounset_repo/run.sh"
git -C "$nounset_repo" init -q
git -C "$nounset_repo" config user.email "t@example.com"
git -C "$nounset_repo" config user.name "t"
git -C "$nounset_repo" remote add origin "https://example.com/testuser/nounsetpkg.git"
git -C "$nounset_repo" add run.sh
git -C "$nounset_repo" commit -q -m init

if ! (
    set -u
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$nounset_repo"
    export AUR_DIR="$nounset_repo/aur"
    export AURGEN_ERROR_LOG="$tmp/err-nounset.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="nounset test"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"

    PKGNAME="Bad Name"
    if gen_pkgbuild0 2>/dev/null; then
        echo "gen_pkgbuild0 should fail on invalid PKGNAME"
        exit 1
    fi
    [[ "$-" == *u* ]] || { echo "nounset was cleared after invalid PKGNAME failure"; exit 1; }

    PKGNAME="nounsetpkg"
    # shellcheck disable=SC2034 # checked by gen_pkgbuild0
    PKG_INSTALL="../escape.install"
    if gen_pkgbuild0 2>/dev/null; then
        echo "gen_pkgbuild0 should fail on path-traversal PKG_INSTALL"
        exit 1
    fi
    [[ "$-" == *u* ]] || { echo "nounset was cleared after invalid PKG_INSTALL failure"; exit 1; }

    # shellcheck disable=SC2034 # checked by gen_pkgbuild0
    PKG_INSTALL=""
    gen_pkgbuild0 > /dev/null 2>&1 || { echo "gen_pkgbuild0 failed under set -u"; exit 1; }
    [[ "$-" == *u* ]] || { echo "nounset was cleared after gen_pkgbuild0 success"; exit 1; }
); then
    echo "gen_pkgbuild0 nounset preservation test failed"
    exit 1
fi

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$nounset_repo"
    export AUR_DIR="$nounset_repo/aur"
    export PKGNAME="nounsetpkg"
    export AURGEN_ERROR_LOG="$tmp/err-nou.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="no-nounset test"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    set +u
    gen_pkgbuild0 > /dev/null 2>&1 || exit 1
    [[ "$-" != *u* ]] || { echo "gen_pkgbuild0 enabled nounset on a set +u caller"; exit 1; }
); then
    echo "gen_pkgbuild0 set +u preservation test failed"
    exit 1
fi

# filter_pkgbuild_sources must keep go.mod and nested */go.mod while still skipping other *.mod and excluded paths.
go_repo="$tmp/go-repo"
mkdir -p "$go_repo/aur" "$go_repo/cmd/tool" "$go_repo/doc" "$go_repo/.cache"
printf 'module example.com/gopkga\n\ngo 1.22\n' > "$go_repo/go.mod"
printf 'module example.com/gopkga/cmd/tool\n\ngo 1.22\n' > "$go_repo/cmd/tool/go.mod"
printf 'package main\nfunc main() {}\n' > "$go_repo/main.go"
printf 'kernel-module\n' > "$go_repo/extra.mod"
printf 'doc-module\n' > "$go_repo/doc/go.mod"
printf 'aur-module\n' > "$go_repo/aur/go.mod"
printf 'cache-module\n' > "$go_repo/.cache/go.mod"
printf 'hidden-module\n' > "$go_repo/.go.mod"
printf 'Go test project\n' > "$go_repo/README.md"
: > "$go_repo/.gitattributes"
git -C "$go_repo" init -q
git -C "$go_repo" config user.email "t@example.com"
git -C "$go_repo" config user.name "t"
git -C "$go_repo" remote add origin "https://example.com/testuser/gopkga.git"
git -C "$go_repo" add go.mod cmd/tool/go.mod main.go extra.mod doc/go.mod aur/go.mod .cache/go.mod .go.mod README.md .gitattributes
git -C "$go_repo" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$go_repo"
    export AUR_DIR="$go_repo/aur"
    export PKGNAME=gopkga
    export AURGEN_ERROR_LOG="$tmp/go.err"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="go source filter test"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"

    filtered=$(git -C "$go_repo" ls-files | filter_pkgbuild_sources)
    grep -Fqx 'go.mod' <<< "$filtered" || { echo "filter_pkgbuild_sources dropped go.mod"; exit 1; }
    grep -Fqx 'cmd/tool/go.mod' <<< "$filtered" || { echo "filter_pkgbuild_sources dropped cmd/tool/go.mod"; exit 1; }
    grep -Fqx 'main.go' <<< "$filtered" || { echo "filter_pkgbuild_sources dropped main.go"; exit 1; }
    for dropped in extra.mod aur/go.mod .cache/go.mod .go.mod; do
        if grep -Fqx "$dropped" <<< "$filtered"; then
            echo "filter_pkgbuild_sources unexpectedly kept $dropped"
            exit 1
        fi
    done

    gen_pkgbuild0 > /dev/null 2>&1 || { echo "gen_pkgbuild0 failed on Go repo"; exit 1; }
    generate_gitattributes_from_filter > /dev/null 2>&1 || { echo "generate_gitattributes_from_filter failed on Go repo"; exit 1; }
    # shellcheck disable=SC2154 # populated by PKGBUILD.0
    (
        # shellcheck source=/dev/null
        source "$go_repo/aur/PKGBUILD.0"
        if [[ ${#source[@]} -ne 1 || "${source[0]}" != "$pkgname-$pkgver.tar.gz" ]]; then
            echo "release PKGBUILD.0 should have one source entry"
            printf '%s\n' "${source[@]}"
            exit 1
        fi
    ) || exit 1

    for kept in go.mod cmd/tool/go.mod extra.mod doc/go.mod .cache/go.mod .go.mod; do
        if [[ "$(git -C "$go_repo" check-attr -z export-ignore -- "$kept" | tr '\0' '|')" == *"|set|" ]]; then
            echo "$kept was wrongly marked export-ignore"
            exit 1
        fi
    done
    [[ "$(git -C "$go_repo" check-attr -z export-ignore -- aur/go.mod | tr '\0' '|')" == *"|set|" ]] || {
        echo "aur/go.mod was not marked export-ignore"
        exit 1
    }

    stamp_before=$(pkgbuild0_input_stamp)
    printf '\n// updated\n' >> "$go_repo/go.mod"
    git -C "$go_repo" add go.mod
    stamp_after=$(pkgbuild0_input_stamp)
    [[ "$stamp_before" != "$stamp_after" ]] || { echo "go.mod edit did not invalidate pkgbuild0_input_stamp"; exit 1; }
); then
    echo "Go go.mod source filter regression test failed"
    cat "$tmp/go.err" 2>/dev/null || true
    exit 1
fi

# lib/project-metadata.sh rejects direct execution and exposes inspection helpers standalone and via gen-pkgbuild0.sh.
if bash "$ROOT/lib/project-metadata.sh" >"$tmp/meta-direct.out" 2>"$tmp/meta-direct.err"; then
    echo "direct execution of lib/project-metadata.sh should exit non-zero"
    exit 1
fi
grep -Fq 'This script is a library and must be sourced, not executed.' "$tmp/meta-direct.err" || {
    echo "lib/project-metadata.sh direct execution guard message missing"
    cat "$tmp/meta-direct.err"
    exit 1
}

(
    set -euo pipefail
    unset PKG_KEEP
    source "$ROOT/lib/project-metadata.sh"
    for fn in detect_license_spdx filter_pkgbuild_sources generate_gitattributes_from_filter detect_buildsys project_compiles default_check_command pkgbuild0_input_stamp makefile_default_goal makefile_has_install_rule detect_project_version detect_project_description detect_project_license is_base_devel_package; do
        declare -F "$fn" >/dev/null || { echo "missing $fn in standalone project-metadata.sh"; exit 1; }
    done
    is_base_devel_package gcc || { echo "is_base_devel_package missed gcc"; exit 1; }
    ! is_base_devel_package ripgrep || { echo "is_base_devel_package accepted ripgrep"; exit 1; }
    grep -Fqx "main.c" < <(echo "main.c" | filter_pkgbuild_sources) || { echo "standalone filter_pkgbuild_sources failed"; exit 1; }
) || exit 1

# A match counts even when find exits non-zero, as it does after an unreadable directory.
mkdir -p "$tmp/nobuild-kind/aur" "$tmp/nobuild-empty/aur"
printf 'demo\n' > "$tmp/nobuild-kind/README.md"
(
    set -euo pipefail
    source "$ROOT/lib/project-metadata.sh"
    find() { command find "$@"; return 1; }
    got="$(nobuild_kind "$tmp/nobuild-kind" "$tmp/nobuild-kind/aur")"
    [[ "$got" == none ]] || { echo "nobuild_kind lost a match when find failed: [$got]"; exit 1; }
    got="$(nobuild_kind "$tmp/nobuild-empty" "$tmp/nobuild-empty/aur")"
    [[ "$got" == unknown ]] || { echo "nobuild_kind found a file in an empty project: [$got]"; exit 1; }
) || exit 1

# A helper script alone is a no-build project; beside tracked compiled sources it changes
# nothing, and a real git run refuses the placeholder recipe.
for helper in autogen.sh tools/gen.py; do
    helper_repo="$tmp/helper-${helper##*.}"
    mkdir -p "$helper_repo/aur" "$helper_repo/src" "$helper_repo/tools"
    printf '#!/bin/sh\n' > "$helper_repo/$helper"
    chmod +x "$helper_repo/$helper"
    git -C "$helper_repo" init -q
    git -C "$helper_repo" remote add origin "https://example.com/testuser/helperpkg.git"
    git -C "$helper_repo" add "$helper"
    (
        set -uo pipefail
        export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$helper_repo" AUR_DIR="$helper_repo/aur"
        export PKGNAME=helperpkg AURGEN_ERROR_LOG="$tmp/err-helper.log" AURGEN_MODE=test
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        got="$(nobuild_kind "$helper_repo" "$AUR_DIR")"
        [[ "$got" == none ]] || { echo "a project with only $helper is not no-build: [$got]"; exit 1; }
        printf 'int x;\n' > "$helper_repo/src/x.c"
        git -C "$helper_repo" add src/x.c
        got="$(nobuild_kind "$helper_repo" "$AUR_DIR")"
        [[ "$got" == unknown ]] || { echo "$helper hid the compiled sources: [$got]"; exit 1; }
        gen_pkgbuild0 > "$tmp/out-helper.log" 2>&1 || { echo "generation failed beside $helper"; cat "$tmp/out-helper.log"; exit 1; }
        : >| "$AUR_DIR/.PKGBUILD.0.stamp"
        export PKGBUILD0="$AUR_DIR/PKGBUILD.0"
        dry_run=0
        if pkgbuild0_refuse_placeholder git > "$tmp/out-helper.log" 2>&1; then
            echo "git accepted the placeholder recipe of a compiled project with $helper"
            exit 1
        fi
        grep -Fq '[git] No build system was detected for this compiled project' "$tmp/out-helper.log" \
            || { echo "the refusal beside $helper has another reason"; cat "$tmp/out-helper.log"; exit 1; }
    ) || exit 1
done

# A script or data project stays no-build with arch=any when its only compiled sources are test,
# example or contrib files, and a real git run accepts its recipe. The same file under src/ is a
# compiled source and the run is refused. Without any payload the project is unknown.
n=0
for pair in run.sh:tests/fixtures/sample.c app.py:FIXTURES/x.cpp app.pl:Examples/hello.go \
    app.rb:contrib/helper.rs app.js:pkg/testdata/x.vala red.yaml:examples/demo.c; do
    payload="${pair%%:*}" stray="${pair#*:}"
    stray_repo="$tmp/stray-$((n += 1))"
    mkdir -p "$stray_repo/aur" "$stray_repo/${stray%/*}" "$stray_repo/src"
    printf '#!/bin/sh\n' > "$stray_repo/$payload"
    chmod +x "$stray_repo/$payload"
    printf 'x\n' > "$stray_repo/$stray"
    git -C "$stray_repo" init -q
    git -C "$stray_repo" remote add origin "https://example.com/testuser/straypkg.git"
    git -C "$stray_repo" add "$payload" "$stray"
    (
        set -uo pipefail
        export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$stray_repo" AUR_DIR="$stray_repo/aur"
        export PKGNAME=straypkg AURGEN_ERROR_LOG="$tmp/err-stray.log" AURGEN_MODE=test
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        got="$(nobuild_kind "$stray_repo" "$AUR_DIR")"
        [[ "$got" == none ]] || { echo "$stray made the project with $payload compiled: [$got]"; exit 1; }
        gen_pkgbuild0 > "$tmp/out-stray.log" 2>&1 || { echo "generation failed beside $stray"; cat "$tmp/out-stray.log"; exit 1; }
        : >| "$AUR_DIR/.PKGBUILD.0.stamp"
        export PKGBUILD0="$AUR_DIR/PKGBUILD.0"
        grep -Fxq "arch=('any')" "$PKGBUILD0" \
            || { echo "$stray made the project with $payload arch-specific"; grep '^arch=' "$PKGBUILD0"; exit 1; }
        dry_run=0
        pkgbuild0_refuse_placeholder git > "$tmp/out-stray.log" 2>&1 \
            || { echo "git refused the project with $payload and $stray"; cat "$tmp/out-stray.log"; exit 1; }
        cp "$stray_repo/$stray" "$stray_repo/src/"
        git -C "$stray_repo" add src
        got="$(nobuild_kind "$stray_repo" "$AUR_DIR")"
        [[ "$got" == unknown ]] || { echo "src/${stray##*/} beside $payload is not a compiled source: [$got]"; exit 1; }
        dry_run=1
        gen_pkgbuild0 > "$tmp/out-stray.log" 2>&1 || { echo "generation failed with src/${stray##*/}"; cat "$tmp/out-stray.log"; exit 1; }
        : >| "$AUR_DIR/.PKGBUILD.0.stamp"
        grep -Fxq "arch=('x86_64' 'aarch64')" "$PKGBUILD0" \
            || { echo "src/${stray##*/} did not make the project arch-specific"; grep '^arch=' "$PKGBUILD0"; exit 1; }
        dry_run=0
        if pkgbuild0_refuse_placeholder git > "$tmp/out-stray.log" 2>&1; then
            echo "git accepted the placeholder recipe of a project with src/${stray##*/}"
            exit 1
        fi
        git -C "$stray_repo" rm -qrf src "$payload"
        got="$(nobuild_kind "$stray_repo" "$AUR_DIR")"
        [[ "$got" == unknown ]] || { echo "$stray without a payload is not unknown: [$got]"; exit 1; }
    ) || exit 1
done

(
    set -euo pipefail
    export LIB_INSTALL_DIR="$ROOT/lib"
    source "$ROOT/lib/gen-pkgbuild0.sh"
    for fn in gen_pkgbuild0 gen_pkgbuild_header generate_install_scriptlet detect_project_version filter_pkgbuild_sources; do
        declare -F "$fn" >/dev/null || { echo "missing $fn after sourcing gen-pkgbuild0.sh"; exit 1; }
    done
) || exit 1

# Only a version-shaped tag gives pkgver: a later nightly or pre-release tag is skipped.
tagrepo="$tmp/tag-shape"
mkdir -p "$tagrepo"
git -C "$tagrepo" init -q
git -C "$tagrepo" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m one
git -C "$tagrepo" tag v1.9.0
git -C "$tagrepo" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m two
git -C "$tagrepo" tag v2.0.0-rc1
git -C "$tagrepo" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m three
git -C "$tagrepo" tag nightly
(
    set -euo pipefail
    source "$ROOT/lib/project-metadata.sh"
    got="$(detect_project_version "$tagrepo")"
    [[ "$got" == $'tag\t1.9.0' ]] || { echo "version-shaped tag rule: got [$got]"; exit 1; }
) || exit 1

# Detect unknown build systems without counting aur/ and .git
# A repo with only main.c and no manifest generates BUILDSYS "unknown" (placeholder build steps)
# A repo with only a non-executable *.py still counts as a script payload (BUILDSYS "none")
unknown_prune_repo="$tmp/unknown-prune-repo"
mkdir -p "$unknown_prune_repo/aur"
printf 'int main() { return 0; }\n' > "$unknown_prune_repo/main.c"
git -C "$unknown_prune_repo" init -q
git -C "$unknown_prune_repo" config user.email "t@example.com"
git -C "$unknown_prune_repo" config user.name "t"
git -C "$unknown_prune_repo" remote add origin "https://example.com/testuser/unknownprune.git"
git -C "$unknown_prune_repo" add main.c
git -C "$unknown_prune_repo" commit -q -m init

# First test: only main.c -> unknown
if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$unknown_prune_repo"
    export AUR_DIR="$unknown_prune_repo/aur"
    export PKGNAME=unknownprune
    export AURGEN_ERROR_LOG="$tmp/err-prune1.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 > "$tmp/out-prune1.log" 2> "$tmp/err-prune1.log" || exit 1
    grep -F -q "(unknown)" "$tmp/out-prune1.log" && grep -F -q "placeholder build steps" "$tmp/err-prune1.log"
) ; then
    echo "Failed: repo with only main.c did not result in BUILDSYS unknown"
    cat "$tmp/out-prune1.log"
    cat "$tmp/err-prune1.log"
    exit 1
fi

# Second test: only a non-executable .py -> none (script payload). Without main.c, which would
# decide the kind before any payload file is looked at, here and in the third test.
git -C "$unknown_prune_repo" rm -q main.c
printf 'print("hello")\n' > "$unknown_prune_repo/main.py"
chmod -x "$unknown_prune_repo/main.py"
if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$unknown_prune_repo"
    export AUR_DIR="$unknown_prune_repo/aur"
    export PKGNAME=unknownprune
    export AURGEN_ERROR_LOG="$tmp/err-prune2.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 > "$tmp/out-prune2.log" 2> "$tmp/err-prune2.log" || exit 1
    grep -F -q "(no-build project)" "$tmp/out-prune2.log"
) ; then
    echo "Failed: repo with non-executable .py did not result in BUILDSYS none"
    cat "$tmp/out-prune2.log"
    cat "$tmp/err-prune2.log"
    exit 1
fi

# Third test: verify aur/aurgen.install.yaml doesn't trigger has_configs
rm "$unknown_prune_repo/main.py"
# We already have aur/aurgen.install.yaml because gen_pkgbuild0 creates it.
if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$unknown_prune_repo"
    export AUR_DIR="$unknown_prune_repo/aur"
    export PKGNAME=unknownprune
    export AURGEN_ERROR_LOG="$tmp/err-prune3.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 > "$tmp/out-prune3.log" 2> "$tmp/err-prune3.log" || exit 1
    grep -F -q "(unknown)" "$tmp/out-prune3.log" && grep -F -q "placeholder build steps" "$tmp/err-prune3.log"
) ; then
    echo "Failed: repo with only aur/aurgen.install.yaml resulted in BUILDSYS none (aur/ not pruned)"
    cat "$tmp/out-prune3.log"
    cat "$tmp/err-prune3.log"
    exit 1
fi

# Fourth test: README.md + src/main.c gives unknown (compiled sources not overridden by docs)
compiled_doc_repo="$tmp/compiled-doc-repo"
mkdir -p "$compiled_doc_repo/src" "$compiled_doc_repo/aur"
printf '# project\n' > "$compiled_doc_repo/README.md"
printf 'int main() { return 0; }\n' > "$compiled_doc_repo/src/main.c"
git -C "$compiled_doc_repo" init -q
git -C "$compiled_doc_repo" config user.email "t@example.com"
git -C "$compiled_doc_repo" config user.name "t"
git -C "$compiled_doc_repo" remote add origin "https://example.com/testuser/compiledoc.git"
git -C "$compiled_doc_repo" add README.md src/main.c
git -C "$compiled_doc_repo" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$compiled_doc_repo"
    export AUR_DIR="$compiled_doc_repo/aur"
    export PKGNAME=compiledoc
    export AURGEN_ERROR_LOG="$tmp/err-compiledoc.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 > "$tmp/out-compiledoc.log" 2> "$tmp/err-compiledoc.log" || exit 1
    # Only the subshell's last status counts, so the three checks form one list.
    grep -F -q "placeholder build steps" "$tmp/err-compiledoc.log" && grep -F -q "(unknown)" "$tmp/out-compiledoc.log" \
        && ! grep -F -q "(no-build project)" "$tmp/out-compiledoc.log"
) ; then
    echo "Failed: repo with README.md + src/main.c did not result in BUILDSYS unknown"
    cat "$tmp/out-compiledoc.log"
    cat "$tmp/err-compiledoc.log"
    exit 1
fi

# Fifth test: bin/app.py with --maxdepth 1 still gives none (MAXDEPTH does not alter classification)
maxdepth_script_repo="$tmp/maxdepth-script-repo"
mkdir -p "$maxdepth_script_repo/bin" "$maxdepth_script_repo/aur"
printf 'print("hello")\n' > "$maxdepth_script_repo/bin/app.py"
git -C "$maxdepth_script_repo" init -q
git -C "$maxdepth_script_repo" config user.email "t@example.com"
git -C "$maxdepth_script_repo" config user.name "t"
git -C "$maxdepth_script_repo" remote add origin "https://example.com/testuser/maxdepthscript.git"
git -C "$maxdepth_script_repo" add bin/app.py
git -C "$maxdepth_script_repo" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$maxdepth_script_repo"
    export AUR_DIR="$maxdepth_script_repo/aur"
    export PKGNAME=maxdepthscript
    export AURGEN_ERROR_LOG="$tmp/err-maxdepth.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    export MAXDEPTH=1
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 > "$tmp/out-maxdepth.log" 2> "$tmp/err-maxdepth.log" || exit 1
    grep -F -q "(no-build project)" "$tmp/out-maxdepth.log"
) ; then
    echo "Failed: repo with bin/app.py and MAXDEPTH=1 did not result in BUILDSYS none"
    cat "$tmp/out-maxdepth.log"
    cat "$tmp/err-maxdepth.log"
    exit 1
fi

# detect_project_description must query gh from the given root, not the caller cwd.
desc_root="$tmp/desc-root"
other_cwd="$tmp/other-cwd"
gh_cwd_stub="$tmp/gh-cwd"
mkdir -p "$desc_root" "$other_cwd" "$gh_cwd_stub"
cat > "$gh_cwd_stub/gh" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == "repo" && "${2:-}" == "view" ]]; then
    pwd
    exit 0
fi
exit 0
EOF
chmod +x "$gh_cwd_stub/gh"
if ! (
    set -euo pipefail
    export PATH="$gh_cwd_stub:$PATH"
    export AURGEN_ERROR_LOG="$tmp/err-desc-cwd.log"
    # shellcheck source=../lib/project-metadata.sh
    source "$ROOT/lib/project-metadata.sh"
    mapfile -t desc_lines < <(cd "$other_cwd" && detect_project_description "$desc_root" somepkg 1)
    # errexit is off inside an if condition, so each assertion must exit by itself.
    [[ "${desc_lines[0]}" == github ]] || exit 1
    [[ "$(realpath "${desc_lines[1]}")" == "$(realpath "$desc_root")" ]] || exit 1
); then
    echo "detect_project_description did not report a github description queried from the given root"
    exit 1
fi

# CMake's requested Qt major determines the Qt base package in generated makedepends.
for qt_major in 5 6; do
    qt_repo="$tmp/cmake-qt$qt_major"
    mkdir -p "$qt_repo/aur"
    printf '%s\n' 'cmake_minimum_required(VERSION 3.16)' 'project(qtpkg)' \
        "find_package(Qt$qt_major REQUIRED COMPONENTS Core)" > "$qt_repo/CMakeLists.txt"
    git -C "$qt_repo" init -q
    git -C "$qt_repo" add CMakeLists.txt
    if ! (
        export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$qt_repo" AUR_DIR="$qt_repo/aur"
        export PKGNAME=qtpkg AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export AURGEN_ERROR_LOG="$tmp/err-qt$qt_major.log" AURGEN_TEST_DESC="Qt project" color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        gen_pkgbuild0 || exit 1
        qt_deps=$(grep '^makedepends=' "$AUR_DIR/PKGBUILD.0" | grep -oE "'qt[56]-base'")
        [[ "$qt_deps" == "'qt${qt_major}-base'" ]]
    ) >"$tmp/qt$qt_major.out" 2>&1; then
        echo "Expected Qt$qt_major to generate only qt${qt_major}-base among the Qt makedepends"
        cat "$tmp/qt$qt_major.out"
        exit 1
    fi
done

# A top-level REQUIRED Qt component lookup adds its Qt base package. A top-level
# REQUIRED find_package(QT NAMES ...) adds the first major it lists, unless a known
# package already belongs to a Qt major. Optional and conditional forms of both add nothing.
# Arguments: case name, expected Qt makedepends (space separated), CMake body,
# optional aurgen.install.yaml content, optional README.md content.
check_qt_case() {
    local name=$1 expected=$2 body=$3 config=${4:-} readme=${5:-}
    local repo="$tmp/cmake-qtcase-$name"
    mkdir -p "$repo/aur"
    printf 'cmake_minimum_required(VERSION 3.16)\nproject(qtpkg)\n%s\n' "$body" > "$repo/CMakeLists.txt"
    [[ -z "$config" ]] || printf '%s\n' "$config" > "$repo/aur/aurgen.install.yaml"
    [[ -z "$readme" ]] || printf '%s\n' "$readme" > "$repo/README.md"
    git -C "$repo" init -q
    git -C "$repo" add CMakeLists.txt
    if ! (
        export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$repo" AUR_DIR="$repo/aur"
        export PKGNAME=qtpkg AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export AURGEN_ERROR_LOG="$tmp/err-qtcase-$name.log" AURGEN_TEST_DESC="Qt project" color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config || exit 1
        gen_pkgbuild0 || exit 1
        grep -q "^makedepends=.*'cmake'" "$AUR_DIR/PKGBUILD.0" || exit 1
        qt_deps=$(grep '^makedepends=' "$AUR_DIR/PKGBUILD.0" | grep -oE "qt[56]-base" | tr '\n' ' ' || true)
        echo "Qt makedepends: [${qt_deps% }]"
        [[ "${qt_deps% }" == "$expected" ]]
    ) >"$tmp/qtcase-$name.out" 2>&1; then
        echo "Qt case $name: expected Qt makedepends [$expected]"
        cat "$tmp/qtcase-$name.out"
        exit 1
    fi
}
check_qt_case qt6core-required qt6-base 'find_package(Qt6Core REQUIRED)'
check_qt_case qt5core-required qt5-base 'find_package(Qt5Core REQUIRED)'
check_qt_case component-quiet '' 'find_package(Qt6Widgets QUIET)'
# QUIET only silences messages: REQUIRED still fails configure without Qt.
check_qt_case component-required-quiet qt6-base 'find_package(Qt6Widgets REQUIRED QUIET)'
check_qt_case component-commented '' '# find_package(Qt6Widgets REQUIRED)'
check_qt_case component-in-if '' $'option(BUILD_GUI "GUI" OFF)\nif(BUILD_GUI)\n  find_package(Qt6Widgets REQUIRED)\nendif()'
check_qt_case component-in-function '' $'function(use_gui)\n  find_package(Qt6Widgets REQUIRED)\nendfunction()'
check_qt_case component-after-if qt6-base $'IF(WIN32)\n  set(X 1)\nENDIF()\nfind_package(Qt6Widgets REQUIRED)'
check_qt_case bare-quiet qt5-base 'find_package(Qt5 QUIET COMPONENTS Widgets)'
check_qt_case qt-names-declarative '' $'find_package(QT NAMES Qt6 Qt5 REQUIRED COMPONENTS Core)\nfind_package(Qt${QT_VERSION_MAJOR} REQUIRED COMPONENTS Core Quick)' \
    $'package:\n  depends: [qt5-declarative]'
check_qt_case component-probe '' $'find_package(Qt5Widgets)\nif(Qt5Widgets_FOUND)\n  set(HAVE_GUI ON)\nendif()'
check_qt_case names-probe '' 'find_package(QtWidgets NAMES Qt6Widgets Qt5Widgets)'
check_qt_case two-stage-optional '' $'find_package(QT NAMES Qt6 Qt5 COMPONENTS Core)\nif(QT_FOUND)\n  find_package(Qt${QT_VERSION_MAJOR} COMPONENTS Core)\nendif()'
check_qt_case dual-fallback qt5-base $'find_package(Qt6Core)\nif(NOT Qt6Core_FOUND)\n  find_package(Qt5 REQUIRED COMPONENTS Core)\nendif()'
check_qt_case bare-in-function qt6-base $'function(use_qt)\n  find_package(Qt6 REQUIRED COMPONENTS Core)\nendfunction()'
check_qt_case bare-in-include qt5-base $'include(CMakeFindDependencyMacro)\nfind_package(Qt5 COMPONENTS Core)'
check_qt_case bare-in-list qt6-base $'list(APPEND QT_LIBS Qt6::Core)\nfind_package(Qt6 COMPONENTS Core)'
check_qt_case both-passes qt6-base $'find_package(Qt6 REQUIRED COMPONENTS Core)\nfind_package(Qt6Widgets REQUIRED)'
# Qt Creator's default template names no literal major outside NAMES.
qt_second=$'\nfind_package(Qt${QT_VERSION_MAJOR} REQUIRED COMPONENTS Widgets)'
qt_template="find_package(QT NAMES Qt6 Qt5 REQUIRED COMPONENTS Widgets)$qt_second"
check_qt_case names-qt6-first qt6-base "$qt_template"
check_qt_case names-qt5-first qt5-base "find_package(QT NAMES Qt5 Qt6 REQUIRED COMPONENTS Widgets)$qt_second"
check_qt_case names-multiline qt6-base $'find_package(\n  QT 5.15\n  NAMES\n    Qt6 # preferred\n    Qt5\n  COMPONENTS Widgets\n  REQUIRED\n)'"$qt_second"
check_qt_case names-in-if '' $'option(BUILD_GUI "GUI" OFF)\nif(BUILD_GUI)\n  find_package(QT NAMES Qt6 Qt5 REQUIRED)\nendif()'
check_qt_case names-literal-major qt5-base $'find_package(QT NAMES Qt6 Qt5 REQUIRED)\nfind_package(Qt5 REQUIRED COMPONENTS Core)'
check_qt_case names-component-major qt5-base $'find_package(QT NAMES Qt6 Qt5 REQUIRED)\nfind_package(Qt5Core REQUIRED)'
# A package of either major, wherever it is known from, settles the choice.
check_qt_case names-readme-qt5 qt5-base "$qt_template" '' $'## Dependencies\n\n- qt5-base'
check_qt_case names-depends-qt5 '' "$qt_template" $'package:\n  depends: [poppler-qt5]'
check_qt_case names-makedepends-qt5 qt5-base "$qt_template" $'package:\n  makedepends: [qt5-base]'
check_qt_case names-optdepends-qt5 '' "$qt_template" $'package:\n  optdepends: ["qt5-base: Qt 5 interface"]'
# An optdepends reason and a !name entry name no package the build uses.
check_qt_case names-optdepends-reason qt6-base "$qt_template" $'package:\n  optdepends: ["kvantum: qt5 themes"]'
check_qt_case names-makedepends-drop qt6-base "$qt_template" $'package:\n  makedepends: ["!qt5-base"]'

# CMake build() appends single-quoted package.cmake_args tokens and refuses unsafe tokens.
cmake_repo="$tmp/cmake-repo"
mkdir -p "$cmake_repo/aur"
printf 'cmake_minimum_required(VERSION 3.16)\nproject(cmakepkg C)\n' > "$cmake_repo/CMakeLists.txt"
printf 'int main(void) { return 0; }\n' > "$cmake_repo/main.c"
printf '1.0.0\n' > "$cmake_repo/VERSION"
git -C "$cmake_repo" init -q
git -C "$cmake_repo" config user.email "t@example.com"
git -C "$cmake_repo" config user.name "t"
git -C "$cmake_repo" remote add origin "https://github.com/testuser/cmakepkg.git"
git -C "$cmake_repo" add CMakeLists.txt main.c VERSION
git -C "$cmake_repo" commit -q -m init

# Without package.cmake_args, CMake configure line is unchanged.
if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$cmake_repo"
    export AUR_DIR="$cmake_repo/aur"
    export PKGNAME=cmakepkg
    export AURGEN_ERROR_LOG="$tmp/err-cmake-default.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="cmake project"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    gen_pkgbuild0 || exit 1
    grep -Fxq '    cmake -B build -S . -DCMAKE_BUILD_TYPE=None -DCMAKE_INSTALL_PREFIX=/usr' "$AUR_DIR/PKGBUILD.0" || exit 1
    bash -n "$AUR_DIR/PKGBUILD.0" || exit 1
) >"$tmp/cmake-default.out" 2>"$tmp/cmake-default.err"; then
    echo "default CMake build() generation failed"
    cat "$tmp/cmake-default.err"
    exit 1
fi

# A !name in package.makedepends drops that detected build dependency; plain names still add.
printf 'package:\n  makedepends: ["!cmake", ninja]\n' > "$cmake_repo/aur/aurgen.install.yaml"
if ! (
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$cmake_repo" AUR_DIR="$cmake_repo/aur"
    export PKGNAME=cmakepkg AURGEN_ERROR_LOG="$tmp/err-cmake-drop.log" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="cmake project" color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    rm -f "$AUR_DIR/PKGBUILD.0" "$AUR_DIR/.PKGBUILD.0.stamp"
    gen_pkgbuild0 || exit 1
    md_line="$(grep -E '^makedepends=' "$AUR_DIR/PKGBUILD.0")"
    [[ "$md_line" == *"'ninja'"* && "$md_line" != *"'cmake'"* && "$md_line" != *'!'* ]] || { echo "makedepends: $md_line"; exit 1; }
) >"$tmp/cmake-drop.out" 2>"$tmp/cmake-drop.err"; then
    echo "makedepends: [\"!cmake\", ninja] did not drop cmake and keep ninja"
    cat "$tmp/cmake-drop.out" "$tmp/cmake-drop.err"
    exit 1
fi
rm -f "$cmake_repo/aur/aurgen.install.yaml"

# package.prepare writes a prepare() before build(), in the source tree; without it there is none.
printf 'package:\n  groups: [mygroup]\n  prepare:\n    - patch -Np1 -i ../fix.patch\n    - if true; then\n    -     autoreconf -fiv\n    - fi\n' > "$cmake_repo/aur/aurgen.install.yaml"
if ! (
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$cmake_repo" AUR_DIR="$cmake_repo/aur"
    export PKGNAME=cmakepkg AURGEN_ERROR_LOG="$tmp/err-prepare.log" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="cmake project" color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    rm -f "$AUR_DIR/PKGBUILD.0" "$AUR_DIR/.PKGBUILD.0.stamp"
    gen_pkgbuild0 || exit 1
    bash -n "$AUR_DIR/PKGBUILD.0" || exit 1
    prep_at="$(grep -n '^prepare() {' "$AUR_DIR/PKGBUILD.0" | cut -d: -f1)"
    build_at="$(grep -n '^build() {' "$AUR_DIR/PKGBUILD.0" | cut -d: -f1)"
    [[ -n "$prep_at" && -n "$build_at" && "$prep_at" -lt "$build_at" ]] || { echo "prepare() missing or after build()"; exit 1; }
    grep -Fxq '    patch -Np1 -i ../fix.patch' "$AUR_DIR/PKGBUILD.0" || { echo "prepare line missing"; exit 1; }
    grep -Fxq '        autoreconf -fiv' "$AUR_DIR/PKGBUILD.0" || { echo "nested prepare line lost its indent"; exit 1; }
    grep -Fxq "groups=('mygroup')" "$AUR_DIR/PKGBUILD.0" || { echo "package.groups not written"; exit 1; }
) >"$tmp/prepare.out" 2>"$tmp/prepare.err"; then
    echo "package.prepare did not produce the expected prepare()"
    cat "$tmp/prepare.out" "$tmp/prepare.err" "$cmake_repo/aur/PKGBUILD.0" 2>/dev/null
    exit 1
fi
rm -f "$cmake_repo/aur/aurgen.install.yaml"
if ! (
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$cmake_repo" AUR_DIR="$cmake_repo/aur"
    export PKGNAME=cmakepkg AURGEN_ERROR_LOG="$tmp/err-noprepare.log" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="cmake project" color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    rm -f "$AUR_DIR/PKGBUILD.0" "$AUR_DIR/.PKGBUILD.0.stamp"
    gen_pkgbuild0 || exit 1
    ! grep -q '^prepare() {' "$AUR_DIR/PKGBUILD.0" && ! grep -q '^groups=' "$AUR_DIR/PKGBUILD.0"
) >"$tmp/noprepare.out" 2>"$tmp/noprepare.err"; then
    echo "a PKGBUILD.0 without package.prepare or package.groups got a prepare() or groups="
    exit 1
fi

# package.build replaces the generated build() body: the source cd, then exactly the
# configured lines with their nested indent. package() still installs from build/.
cat > "$cmake_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  source: archive
  cmake_args: [-DBUILD_TESTING=OFF]
  build:
    - ./configure --prefix=/usr
    - "if true; then"
    -     make -C src
    - fi
YAML
if ! (
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$cmake_repo" AUR_DIR="$cmake_repo/aur"
    export PKGNAME=cmakepkg AURGEN_ERROR_LOG="$tmp/err-custom-build.log" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="cmake project" color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    rm -f "$AUR_DIR/PKGBUILD.0" "$AUR_DIR/.PKGBUILD.0.stamp"
    gen_pkgbuild0 || exit 1
    bash -n "$AUR_DIR/PKGBUILD.0" || exit 1
    build_body="$(sed -n '/^build() {$/,/^}$/p' "$AUR_DIR/PKGBUILD.0")"
    # shellcheck disable=SC2016 # makepkg variables in the expected text
    expected_body="$(printf '%s\n' 'build() {' '    cd "$srcdir/cmakepkg-$pkgver"' \
        '    ./configure --prefix=/usr' '    if true; then' '        make -C src' '    fi' '}')"
    [[ "$build_body" == "$expected_body" ]] || { printf 'build() body:\n%s\n' "$build_body"; exit 1; }
    ! grep -q 'cmake -B build' "$AUR_DIR/PKGBUILD.0" || { echo "generated cmake configure line kept"; exit 1; }
    grep -Fxq '    DESTDIR="$pkgdir" cmake --install build' "$AUR_DIR/PKGBUILD.0" || { echo "package() lost cmake --install"; exit 1; }
) >"$tmp/custom-build.out" 2>"$tmp/custom-build.err"; then
    echo "package.build did not replace the generated build() body"
    cat "$tmp/custom-build.out" "$tmp/custom-build.err" "$cmake_repo/aur/PKGBUILD.0" 2>/dev/null
    exit 1
fi
# config import compares against the default build(): a loaded package.build must not leak in.
if ! (
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$cmake_repo" AUR_DIR="$cmake_repo/aur"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    # shellcheck source=../lib/config-import.sh
    source "$ROOT/lib/config-import.sh"
    load_aurgen_config || exit 1
    # shellcheck disable=SC2153 # load_aurgen_config sets PKG_BUILD
    (( ${#PKG_BUILD[@]} == 4 )) || { echo "fixture config did not load package.build"; exit 1; }
    # _import_generated_build reads the source kind its caller (config import) sets.
    source_kind=release archive_repo=cmakepkg
    import_build="$(_import_generated_build "$cmake_repo/aur/PKGBUILD")" || exit 1
    printf '%s\n' "$import_build"
    grep -Fxq '    cmake -B build -S . -DCMAKE_BUILD_TYPE=None -DCMAKE_INSTALL_PREFIX=/usr' <<< "$import_build" || exit 1
    ! grep -Fq 'configure --prefix' <<< "$import_build"
) >"$tmp/import-build.out" 2>"$tmp/import-build.err"; then
    echo "_import_generated_build used the loaded package.build instead of the default build()"
    cat "$tmp/import-build.out" "$tmp/import-build.err"
    exit 1
fi
printf 'package:\n  source: archive\n' > "$cmake_repo/aur/aurgen.install.yaml"
if ! (
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$cmake_repo" AUR_DIR="$cmake_repo/aur"
    export PKGNAME=cmakepkg AURGEN_ERROR_LOG="$tmp/err-nocustom-build.log" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="cmake project" color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    rm -f "$AUR_DIR/PKGBUILD.0" "$AUR_DIR/.PKGBUILD.0.stamp"
    gen_pkgbuild0 || exit 1
    grep -Fxq '    cmake -B build -S . -DCMAKE_BUILD_TYPE=None -DCMAKE_INSTALL_PREFIX=/usr' "$AUR_DIR/PKGBUILD.0"
) >"$tmp/nocustom-build.out" 2>"$tmp/nocustom-build.err"; then
    echo "without package.build the cmake configure line is missing"
    cat "$tmp/nocustom-build.err" "$cmake_repo/aur/PKGBUILD.0" 2>/dev/null
    exit 1
fi
rm -f "$cmake_repo/aur/aurgen.install.yaml"

# package.build is refused for Cargo: package() reads a marker only the generated build() writes.
rust_build_repo="$tmp/rust-build-repo"
mkdir -p "$rust_build_repo/aur" "$rust_build_repo/src"
printf '[package]\nname = "rustpkg"\nversion = "1.0.0"\nedition = "2021"\n' > "$rust_build_repo/Cargo.toml"
printf 'fn main() {}\n' > "$rust_build_repo/src/main.rs"
printf '1.0.0\n' > "$rust_build_repo/VERSION"
printf 'package:\n  build: [cargo build --release]\n' > "$rust_build_repo/aur/aurgen.install.yaml"
git -C "$rust_build_repo" init -q
git -C "$rust_build_repo" config user.email "t@example.com"
git -C "$rust_build_repo" config user.name "t"
git -C "$rust_build_repo" config commit.gpgsign false
git -C "$rust_build_repo" remote add origin "https://github.com/testuser/rustpkg.git"
git -C "$rust_build_repo" add Cargo.toml src/main.rs VERSION
git -C "$rust_build_repo" commit -q -m init
if (
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$rust_build_repo" AUR_DIR="$rust_build_repo/aur"
    export PKGNAME=rustpkg AURGEN_ERROR_LOG="$tmp/err-rust-build.log" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="rust project" color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    gen_pkgbuild0
) >"$tmp/rust-build.out" 2>"$tmp/rust-build.err"; then
    echo "package.build was accepted for a Cargo project"
    exit 1
fi
grep -Fq 'Detected build system: rust' "$tmp/rust-build.out" "$tmp/rust-build.err" || {
    echo "rust fixture did not reach generation as a Cargo project"
    cat "$tmp/rust-build.out" "$tmp/rust-build.err"
    exit 1
}
grep -Fq 'package.build' "$tmp/rust-build.err" || {
    echo "Cargo package.build refusal does not name package.build"
    cat "$tmp/rust-build.err"
    exit 1
}
[[ ! -e "$rust_build_repo/aur/PKGBUILD.0" ]] || { echo "Cargo package.build refusal left a PKGBUILD.0"; exit 1; }

# With two valid package.cmake_args, each is single-quoted and appended to cmake -B build -S .
cat > "$cmake_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  cmake_args:
    - -DCMAKE_INSTALL_PREFIX=/usr
    - -DBUILD_TESTING:BOOL=OFF
YAML
if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$cmake_repo"
    export AUR_DIR="$cmake_repo/aur"
    export PKGNAME=cmakepkg
    export AURGEN_ERROR_LOG="$tmp/err-cmake-args.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="cmake project"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    gen_pkgbuild0 || exit 1
    grep -Fxq "    cmake -B build -S . -DCMAKE_BUILD_TYPE=None '-DCMAKE_INSTALL_PREFIX=/usr' '-DBUILD_TESTING:BOOL=OFF'" "$AUR_DIR/PKGBUILD.0" || exit 1
    bash -n "$AUR_DIR/PKGBUILD.0" || exit 1
) >"$tmp/cmake-args.out" 2>"$tmp/cmake-args.err"; then
    echo "CMake build() with package.cmake_args failed"
    cat "$tmp/cmake-args.err"
    cat "$cmake_repo/aur/PKGBUILD.0" 2>/dev/null || true
    exit 1
fi

# Unsafe token in package.cmake_args is rejected with a config error naming the token.
unsafe_cmake_token='-DFOO=$(id)'
cat > "$cmake_repo/aur/aurgen.install.yaml" <<YAML
package:
  cmake_args:
    - -DCMAKE_INSTALL_PREFIX=/usr
    - ${unsafe_cmake_token}
YAML
rm -f "$cmake_repo/aur/PKGBUILD.0"
if (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$cmake_repo"
    export AUR_DIR="$cmake_repo/aur"
    export PKGNAME=cmakepkg
    export AURGEN_ERROR_LOG="$tmp/err-cmake-unsafe.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="cmake project"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config && gen_pkgbuild0
) >"$tmp/cmake-unsafe.out" 2>"$tmp/cmake-unsafe.err"; then
    echo "unsafe package.cmake_args token was accepted"
    exit 1
fi
if ! grep -Fq -- "$unsafe_cmake_token" "$tmp/cmake-unsafe.err"; then
    echo "config error for unsafe package.cmake_args did not name the token"
    cat "$tmp/cmake-unsafe.err"
    exit 1
fi
if [[ -e "$cmake_repo/aur/PKGBUILD.0" ]]; then
    echo "refused package.cmake_args left a partial PKGBUILD.0"
    exit 1
fi

# package.meson_args is ignored for a non-Meson build system.
printf 'package:\n  meson_args: [-Dtests=false]\n' > "$cmake_repo/aur/aurgen.install.yaml"
if ! (
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$cmake_repo" AUR_DIR="$cmake_repo/aur"
    export PKGNAME=cmakepkg AURGEN_ERROR_LOG="$tmp/err-cmake-meson-args.log" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="cmake project" color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    rm -f "$AUR_DIR/PKGBUILD.0" "$AUR_DIR/.PKGBUILD.0.stamp"
    gen_pkgbuild0 || exit 1
    grep -Fxq '    cmake -B build -S . -DCMAKE_BUILD_TYPE=None -DCMAKE_INSTALL_PREFIX=/usr' "$AUR_DIR/PKGBUILD.0" || exit 1
    ! grep -Fq 'tests=false' "$AUR_DIR/PKGBUILD.0"
) >"$tmp/cmake-meson-args.out" 2>"$tmp/cmake-meson-args.err"; then
    echo "package.meson_args changed a CMake PKGBUILD.0"
    cat "$tmp/cmake-meson-args.err" "$cmake_repo/aur/PKGBUILD.0" 2>/dev/null
    exit 1
fi
rm -f "$cmake_repo/aur/aurgen.install.yaml"

# Meson build() appends single-quoted package.meson_args tokens to meson setup,
# a --prefix= token replaces the default prefix, and unsafe tokens are refused.
meson_repo="$tmp/meson-repo"
mkdir -p "$meson_repo/aur"
printf "project('mesonpkg', 'c')\nexecutable('mesonpkg', 'main.c', install: true)\n" > "$meson_repo/meson.build"
printf 'int main(void) { return 0; }\n' > "$meson_repo/main.c"
printf '1.0.0\n' > "$meson_repo/VERSION"
git -C "$meson_repo" init -q
git -C "$meson_repo" config user.email "t@example.com"
git -C "$meson_repo" config user.name "t"
git -C "$meson_repo" remote add origin "https://github.com/testuser/mesonpkg.git"
git -C "$meson_repo" add meson.build main.c VERSION
git -C "$meson_repo" commit -q -m init

# Generate PKGBUILD.0 for the meson repo with the given config ('' = none); $1 names the logs.
gen_meson_pkgbuild() {
    local name="$1" config="$2"
    if [[ -n "$config" ]]; then
        printf '%s\n' "$config" > "$meson_repo/aur/aurgen.install.yaml"
    else
        rm -f "$meson_repo/aur/aurgen.install.yaml"
    fi
    rm -f "$meson_repo/aur/PKGBUILD.0" "$meson_repo/aur/.PKGBUILD.0.stamp"
    (
        export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$meson_repo" AUR_DIR="$meson_repo/aur"
        export PKGNAME=mesonpkg AURGEN_ERROR_LOG="$tmp/err-$name.log" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export AURGEN_TEST_DESC="meson project" color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config && gen_pkgbuild0
    ) >"$tmp/$name.out" 2>"$tmp/$name.err"
}

# Without package.meson_args the build() lines are exactly today's.
gen_meson_pkgbuild meson-default '' || { echo "default Meson build() generation failed"; cat "$tmp/meson-default.err"; exit 1; }
meson_build_lines="$(grep -A1 -Fx '    meson setup --prefix=/usr build' "$meson_repo/aur/PKGBUILD.0")"
if [[ "$meson_build_lines" != $'    meson setup --prefix=/usr build\n    meson compile -C build' ]] ||
    ! grep -Fxq '    meson test -C build' "$meson_repo/aur/PKGBUILD.0" ||
    ! grep -Fxq '    DESTDIR="$pkgdir" meson install -C build' "$meson_repo/aur/PKGBUILD.0"; then
    echo "default Meson PKGBUILD.0 lines changed"
    cat "$meson_repo/aur/PKGBUILD.0"
    exit 1
fi

gen_meson_pkgbuild meson-args $'package:\n  meson_args: [-Dtests=false, --buildtype=plain]' ||
    { echo "Meson build() with package.meson_args failed"; cat "$tmp/meson-args.err"; exit 1; }
meson_setup_line="    meson setup --prefix=/usr build '-Dtests=false' '--buildtype=plain'"
meson_build_lines="$(grep -A1 -Fx "$meson_setup_line" "$meson_repo/aur/PKGBUILD.0")"
if [[ "$meson_build_lines" != "$meson_setup_line"$'\n    meson compile -C build' ]] ||
    ! bash -n "$meson_repo/aur/PKGBUILD.0"; then
    echo "package.meson_args were not appended to meson setup"
    cat "$meson_repo/aur/PKGBUILD.0"
    exit 1
fi

gen_meson_pkgbuild meson-prefix $'package:\n  meson_args: [--prefix=/opt/x]' ||
    { echo "Meson build() with a --prefix= token failed"; cat "$tmp/meson-prefix.err"; exit 1; }
if ! grep -Fxq "    meson setup build '--prefix=/opt/x'" "$meson_repo/aur/PKGBUILD.0"; then
    echo "a --prefix= token in package.meson_args did not replace --prefix=/usr"
    cat "$meson_repo/aur/PKGBUILD.0"
    exit 1
fi

# shellcheck disable=SC2016 # the literal $(id) is the unsafe token under test
unsafe_meson_token='-Dx=$(id)'
for unsafe_token in "$unsafe_meson_token" '--buildtype=plain;id'; do
    if gen_meson_pkgbuild meson-unsafe "package:"$'\n'"  meson_args: [-Dtests=false, '${unsafe_token}']"; then
        echo "unsafe package.meson_args token was accepted: $unsafe_token"
        exit 1
    fi
    if [[ -e "$meson_repo/aur/PKGBUILD.0" ]] || ! grep -Fq -- "$unsafe_token" "$tmp/meson-unsafe.err"; then
        echo "refused package.meson_args left a PKGBUILD.0 or did not name the token: $unsafe_token"
        cat "$tmp/meson-unsafe.err"
        exit 1
    fi
done

# A token set after config parsing is still refused before emission (validate_config
# and the meson emitter guard each refuse it on their own).
if (
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$meson_repo" AUR_DIR="$meson_repo/aur"
    export PKGNAME=mesonpkg AURGEN_ERROR_LOG="$tmp/err-meson-emit-unsafe.log" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="meson project" color_enabled=0
    rm -f "$AUR_DIR/aurgen.install.yaml" "$AUR_DIR/PKGBUILD.0" "$AUR_DIR/.PKGBUILD.0.stamp"
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    # shellcheck disable=SC2034 # Read by gen_pkgbuild0
    PKG_MESON_ARGS=("$unsafe_meson_token")
    gen_pkgbuild0
) >"$tmp/meson-emit-unsafe.out" 2>"$tmp/meson-emit-unsafe.err"; then
    echo "gen_pkgbuild0 accepted an unsafe package.meson_args token"
    exit 1
fi
if [[ -e "$meson_repo/aur/PKGBUILD.0" ]] || ! grep -Fq -- "$unsafe_meson_token" "$tmp/meson-emit-unsafe.err"; then
    echo "gen_pkgbuild0 left a PKGBUILD.0 or did not name the unsafe package.meson_args token"
    cat "$tmp/meson-emit-unsafe.err"
    exit 1
fi

# A tracked configure.ac without another build file gives Autotools build(), check() and
# package() steps, which a real run accepts. make install owns the layout, so the C sources in
# lib/ are not copied into the package.
autotools_repo="$tmp/autotools-repo"
mkdir -p "$autotools_repo/aur" "$autotools_repo/src" "$autotools_repo/lib"
printf 'AC_INIT([autopkg], [1.0.0])\nAM_INIT_AUTOMAKE([foreign])\nAC_PROG_CC\nAC_CONFIG_FILES([Makefile])\nAC_OUTPUT\n' > "$autotools_repo/configure.ac"
printf 'bin_PROGRAMS = autopkg\nautopkg_SOURCES = src/main.c lib/util.c\n' > "$autotools_repo/Makefile.am"
printf '#!/bin/sh\nautoreconf -fi\n' > "$autotools_repo/autogen.sh"
chmod +x "$autotools_repo/autogen.sh"
printf 'int main(void) { return 0; }\n' > "$autotools_repo/src/main.c"
printf 'int util;\n' > "$autotools_repo/lib/util.c"
git -C "$autotools_repo" init -q
git -C "$autotools_repo" config user.email "t@example.com"
git -C "$autotools_repo" config user.name "t"
git -C "$autotools_repo" remote add origin "https://github.com/testuser/autopkg.git"
git -C "$autotools_repo" add configure.ac Makefile.am autogen.sh src lib
git -C "$autotools_repo" commit -q -m init
git -C "$autotools_repo" tag v1.0.0
if ! (cd "$autotools_repo" && PATH="$stub:$PATH" AURGEN_TEST_DESC="autotools project" \
    GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN "$ROOT/bin/aurgen" -n --dry-run aur </dev/null) >"$tmp/autotools-aur.out" 2>&1; then
    echo "a dry aur run failed for an Autotools project"
    cat "$tmp/autotools-aur.out"
    exit 1
fi
autotools_recipe="$autotools_repo/aur/dry-run/PKGBUILD"
for line in '    autoreconf -fi' '    ./configure --prefix=/usr' '    make' '    make check' '    make DESTDIR="$pkgdir" install'; do
    if ! grep -Fxq -- "$line" "$autotools_recipe"; then
        echo "the dry aur PKGBUILD of an Autotools project lacks: $line"
        cat "$tmp/autotools-aur.out" "$autotools_recipe"
        exit 1
    fi
done
# Where the tools exist, the written functions build and install the program.
if command -v autoreconf >/dev/null 2>&1 && command -v automake >/dev/null 2>&1 &&
    command -v make >/dev/null 2>&1 && command -v gcc >/dev/null 2>&1; then
    mkdir -p "$tmp/autotools-build" "$tmp/autotools-pkg"
    git -C "$autotools_repo" archive --prefix=autopkg-1.0.0/ HEAD | tar -x -C "$tmp/autotools-build"
    # makepkg runs each function with errexit, which a condition would switch off.
    (
        set -e
        cd "$tmp/autotools-build"
        # shellcheck source=/dev/null
        source "$autotools_recipe"
        export srcdir="$tmp/autotools-build" pkgdir="$tmp/autotools-pkg"
        build
        check
        package
    ) >"$tmp/autotools-build.out" 2>&1
    autotools_rc=$?
    installed="$(cd "$tmp/autotools-pkg" && find . -type f)"
    if (( autotools_rc != 0 )) || [[ "$installed" != ./usr/bin/autopkg ]]; then
        echo "the Autotools recipe did not install exactly usr/bin/autopkg (status $autotools_rc): $installed"
        cat "$tmp/autotools-build.out"
        exit 1
    fi
fi
if ! (
    set -euo pipefail
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$autotools_repo" AUR_DIR="$autotools_repo/aur"
    export PKGNAME=autopkg AURGEN_ERROR_LOG="$tmp/err-autotools.log" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="autotools project" color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    # shellcheck source=../lib/config-import.sh
    source "$ROOT/lib/config-import.sh"
    template="$AUR_DIR/PKGBUILD.0"
    # Usage: expect_body <function> <line>...; compares the whole generated function, which
    # enters the source directory before these lines.
    expect_body() {
        local fn="$1" got want
        shift
        got="$(sed -n "/^$fn() {\$/,/^}\$/p" "$template")"
        want="$(printf '%s\n' "$fn() {" '    cd "$srcdir/$pkgname-$pkgver"' "$@" '}')"
        [[ "$got" == "$want" ]] || { printf '%s() is:\n%s\nexpected:\n%s\n' "$fn" "$got" "$want"; exit 1; }
    }
    expect_buildsys() {
        local got
        got="$(detect_buildsys "$PROJECT_ROOT")"
        [[ "$got" == "$1" ]] || { echo "$2: detected [$got], expected [$1]"; exit 1; }
    }

    load_aurgen_config
    gen_pkgbuild0
    bash -n "$template"
    expect_body build '    autoreconf -fi' '    ./configure --prefix=/usr' '    make'
    expect_body check '    make check'
    grep -Fxq '    make DESTDIR="$pkgdir" install' "$template" || { echo "package() lacks make install"; exit 1; }
    grep -Fxq "arch=('x86_64' 'aarch64')" "$template" || { echo "arch is not compiled"; exit 1; }
    if grep -Eq 'copy_tree|Add your (build|installation) steps' "$template"; then
        echo "copy rules or placeholder steps beside the Autotools steps"
        exit 1
    fi
    [[ -f "$AUR_DIR/.PKGBUILD.0.stamp" ]] || { echo "the template has no stamp"; exit 1; }
    PKGBUILD0="$template" dry_run=0 pkgbuild0_refuse_placeholder aur || { echo "aur refused the template"; exit 1; }

    # The usual hand-written recipe imports: its build() matches the generated steps.
    # shellcheck disable=SC2034 # the import functions read these
    source_kind=release archive_repo=autopkg pkg_name=autopkg pkg_ver=1.0.0
    imported="$(_import_build_steps "$(_import_generated_build "$AUR_DIR/PKGBUILD")")"
    [[ "$imported" == $'cd autopkg-1.0.0\nautoreconf -fi\n./configure --prefix=/usr\nmake' ]] || { echo "import compares with: $imported"; exit 1; }

    # package.install_vars reach the make install line.
    printf 'package:\n  install_vars: [sysconfdir=/etc]\n' > "$AUR_DIR/aurgen.install.yaml"
    load_aurgen_config
    gen_pkgbuild0
    grep -Fxq '    make DESTDIR="$pkgdir" install sysconfdir=/etc' "$template" || { echo "install_vars were dropped"; exit 1; }

    # package.build and package.post_package own the recipe: no generated install or check runs
    # beside them (this build leaves no Makefile in the root), and the copy rules still apply.
    # Usage: expect_configured_recipe <case>
    expect_configured_recipe() {
        printf 'libraries:\n  source: lib\n  destination: usr/lib/autopkg\n  permissions: read-only\n' >> "$AUR_DIR/aurgen.install.yaml"
        load_aurgen_config
        gen_pkgbuild0 2>"$tmp/autotools-configured.err"
        bash -n "$template"
        grep -Fq 'replaces all generated Autotools steps' "$tmp/autotools-configured.err" || { echo "$1: no warning"; exit 1; }
        if grep -Eq '^check\(\)|autoreconf|^    make DESTDIR=' "$template"; then
            echo "$1: generated Autotools steps beside the configured ones"
            exit 1
        fi
        grep -Eq '^    copy_tree "lib" ' "$template" || { echo "$1: the copy rules were dropped"; exit 1; }
    }
    own_build='mkdir build && cd build && ../configure --prefix=/usr && make'
    own_install='make -C build DESTDIR="$pkgdir" install'
    printf "package:\n  build: ['%s']\n  post_package: ['%s']\n" "$own_build" "$own_install" > "$AUR_DIR/aurgen.install.yaml"
    expect_configured_recipe "build and post_package"
    expect_body build "    $own_build"
    grep -Fxq "    $own_install" "$template" || { echo "post_package was dropped"; exit 1; }
    PKGBUILD0="$template" dry_run=0 pkgbuild0_refuse_placeholder aur || { echo "aur refused the configured recipe"; exit 1; }
    # The root Makefile of a local ./configure never ships, so package() must not run it.
    printf 'all:\n\ttrue\ninstall:\n\ttrue\n' > "$PROJECT_ROOT/Makefile"
    gen_pkgbuild0
    if grep -Fxq '    make install DESTDIR="$pkgdir" PREFIX=/usr' "$template"; then
        echo "an untracked Makefile added a make install beside the configured recipe"
        exit 1
    fi
    expect_body build "    $own_build"
    grep -Fxq "    $own_install" "$template" || { echo "an untracked Makefile dropped post_package"; exit 1; }
    PKGBUILD0="$template" dry_run=0 pkgbuild0_refuse_placeholder aur || { echo "aur refused the recipe beside an untracked Makefile"; exit 1; }
    # A tracked one ships and selects make, with the configured keys too.
    git -C "$PROJECT_ROOT" add Makefile
    gen_pkgbuild0
    grep -Fxq '    make install DESTDIR="$pkgdir" PREFIX=/usr' "$template" || { echo "a tracked Makefile lost its make install"; exit 1; }
    grep -Fxq "    $own_install" "$template" || { echo "a tracked Makefile dropped post_package"; exit 1; }
    git -C "$PROJECT_ROOT" rm -qf Makefile
    printf "package:\n  post_package: ['%s']\n" "$own_install" > "$AUR_DIR/aurgen.install.yaml"
    expect_configured_recipe "post_package alone"
    grep -Fxq "    $own_install" "$template" || { echo "post_package alone was dropped"; exit 1; }
    printf "package:\n  build: ['%s']\n" "$own_build" > "$AUR_DIR/aurgen.install.yaml"
    expect_configured_recipe "build alone"
    if PKGBUILD0="$template" dry_run=0 pkgbuild0_refuse_placeholder aur 2>/dev/null; then
        echo "aur accepted package.build without an install step"
        exit 1
    fi
    rm -f -- "$AUR_DIR/aurgen.install.yaml"
    load_aurgen_config

    # Local build output (an untracked configure and Makefile) changes nothing.
    printf 'all:\n\ttrue\ninstall:\n\ttrue\n' > "$PROJECT_ROOT/Makefile"
    printf '#!/bin/sh\n' > "$PROJECT_ROOT/configure"
    expect_buildsys autotools "an untracked Makefile"
    gen_pkgbuild0
    expect_body build '    autoreconf -fi' '    ./configure --prefix=/usr' '    make'
    # A tracked configure is used as it is; a tracked Makefile still selects make.
    git -C "$PROJECT_ROOT" add configure
    gen_pkgbuild0
    expect_body build '    ./configure --prefix=/usr' '    make'
    git -C "$PROJECT_ROOT" add Makefile
    expect_buildsys make "a tracked Makefile"
    git -C "$PROJECT_ROOT" rm -qf Makefile configure

    # A hand-written Makefile.in gets check() only for a check target.
    git -C "$PROJECT_ROOT" rm -qf Makefile.am
    printf 'all:\n\ttrue\ninstall:\n\ttrue\n' > "$PROJECT_ROOT/Makefile.in"
    [[ -z "$(default_check_command autotools "$PROJECT_ROOT")" ]] || { echo "check() without a check target"; exit 1; }
    printf 'check:\n\ttrue\n' >> "$PROJECT_ROOT/Makefile.in"
    [[ "$(default_check_command autotools "$PROJECT_ROOT")" == 'make check' ]] || { echo "the check target was missed"; exit 1; }

    # configure.in counts too; an untracked one does not, and the project stays unknown.
    git -C "$PROJECT_ROOT" mv configure.ac configure.in
    expect_buildsys autotools "configure.in"
    git -C "$PROJECT_ROOT" rm -q --cached configure.in
    expect_buildsys "" "an untracked configure.in"
    [[ "$(nobuild_kind "$PROJECT_ROOT" "$AUR_DIR")" == unknown ]] || { echo "the project is not unknown"; exit 1; }
) >"$tmp/autotools.out" 2>"$tmp/autotools.err"; then
    echo "Autotools generation failed"
    cat "$tmp/autotools.out" "$tmp/autotools.err" "$autotools_repo/aur/PKGBUILD.0" 2>/dev/null
    exit 1
fi
# ./configure writes the Makefile during the build, so generation must not look for it.
if grep -F 'No such file' "$tmp/autotools.err"; then
    echo "Autotools generation reads a file that does not exist"
    exit 1
fi

# A hand-written Autotools recipe imports, except when package() does more than make install:
# post_package would switch the generated steps off. A stand-in for the bubblewrap reader
# prints the recipe, so the import runs on every host.
autotools_import="$tmp/autotools-import"
mkdir -p "$autotools_import/aur"
printf 'AC_INIT([autopkg], [1.0.0])\nAC_OUTPUT\n' > "$autotools_import/configure.ac"
printf 'int main(void) { return 0; }\n' > "$autotools_import/main.c"
cat > "$autotools_import/aur/PKGBUILD" <<'EOF'
build() {
    cd "$srcdir/autopkg-$pkgver"
    autoreconf -fi
    ./configure --prefix=/usr
    make
}
package() {
    cd "$srcdir/autopkg-$pkgver"
    make DESTDIR="$pkgdir" install
}
EOF
sed '$i\    install -Dm644 a.desktop "$pkgdir/usr/share/applications/a.desktop"' \
    "$autotools_import/aur/PKGBUILD" > "$autotools_import/aur/PKGBUILD.more"
git -C "$autotools_import" init -q
git -C "$autotools_import" add configure.ac main.c
# Usage: run_autotools_import <recipe name>
run_autotools_import() (
    set -euo pipefail
    cd "$autotools_import"
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$autotools_import" AUR_DIR="$autotools_import/aur"
    export PKGNAME=autopkg AURGEN_ERROR_LOG="$tmp/err-autotools-import.log" AURGEN_MODE=test color_enabled=0
    export RED="" GREEN="" YELLOW="" RESET=""
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    # shellcheck source=../lib/config-import.sh
    source "$ROOT/lib/config-import.sh"
    bwrap() { return 1; }
    emit_field() { printf '%s %s %s\n' "$1" "$2" "$(printf '%s' "$3" | base64 -w0)"; }
    # shellcheck disable=SC2329,SC1090 # config_import calls it; the recipe is the fixture above
    _import_source_pkgbuild() {
        source "$1"
        emit_field s pkgname autopkg
        emit_field s pkgver 1.0.0
        emit_field a source 'https://github.com/testuser/autopkg/archive/refs/tags/v1.0.0.tar.gz'
        emit_field s build_fn "$(declare -f build)"
        emit_field s package_fn "$(declare -f package)"
    }
    config_import "$AUR_DIR/$1" "$AUR_DIR/aurgen.install.yaml"
)
if run_autotools_import PKGBUILD.more >"$tmp/autotools-import.out" 2>&1 ||
    ! grep -Fq 'package.post_package replaces all generated Autotools steps' "$tmp/autotools-import.out" ||
    [[ -e "$autotools_import/aur/aurgen.install.yaml" ]]; then
    echo "an Autotools recipe with more package() lines was not refused"
    cat "$tmp/autotools-import.out"
    exit 1
fi
if ! run_autotools_import PKGBUILD >"$tmp/autotools-import.out" 2>&1 ||
    ! grep -Eq '^  name: ' "$autotools_import/aur/aurgen.install.yaml" ||
    grep -Eq '^  (build|post_package):' "$autotools_import/aur/aurgen.install.yaml"; then
    echo "the plain Autotools recipe did not import cleanly"
    cat "$tmp/autotools-import.out" "$autotools_import/aur/aurgen.install.yaml" 2>/dev/null
    exit 1
fi

# package.build_vars appends validated NAME=value words to the Make build() line;
# without the key the line stays a bare make, and an unsafe entry is refused.
make_vars_repo="$tmp/make-vars-repo"
mkdir -p "$make_vars_repo/aur"
printf 'all:\n\ttrue\n' > "$make_vars_repo/Makefile"
printf '1.0.0\n' > "$make_vars_repo/VERSION"
git -C "$make_vars_repo" init -q
git -C "$make_vars_repo" config user.email "t@example.com"
git -C "$make_vars_repo" config user.name "t"
git -C "$make_vars_repo" remote add origin "https://github.com/testuser/makevars.git"
git -C "$make_vars_repo" add Makefile VERSION
git -C "$make_vars_repo" commit -q -m init
# Usage: gen_make_vars <label> <yaml or empty>; output goes to $tmp/make-vars-<label>.{out,err}
gen_make_vars() {
    local label="$1" yaml="$2"
    rm -f "$make_vars_repo/aur/PKGBUILD.0" "$make_vars_repo/aur/.PKGBUILD.0.stamp" "$make_vars_repo/aur/aurgen.install.yaml"
    [[ -z "$yaml" ]] || printf '%s\n' "$yaml" > "$make_vars_repo/aur/aurgen.install.yaml"
    (
        export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$make_vars_repo" AUR_DIR="$make_vars_repo/aur"
        export PKGNAME=makevars AURGEN_ERROR_LOG="$tmp/err-make-vars-$label.log" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export AURGEN_TEST_DESC="make project" color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config && gen_pkgbuild0
    ) >"$tmp/make-vars-$label.out" 2>"$tmp/make-vars-$label.err"
}
if ! gen_make_vars set $'package:\n  build_vars: [PREFIX=/usr, WITH_X=1]' ||
    ! grep -Fxq '    make PREFIX=/usr WITH_X=1' "$make_vars_repo/aur/PKGBUILD.0" ||
    ! bash -n "$make_vars_repo/aur/PKGBUILD.0"; then
    echo "package.build_vars did not yield '    make PREFIX=/usr WITH_X=1'"
    cat "$tmp/make-vars-set.err" "$make_vars_repo/aur/PKGBUILD.0" 2>/dev/null
    exit 1
fi
if ! gen_make_vars none '' || ! grep -Fxq '    make' "$make_vars_repo/aur/PKGBUILD.0"; then
    echo "a Make build() without package.build_vars is not a bare make"
    cat "$tmp/make-vars-none.err" "$make_vars_repo/aur/PKGBUILD.0" 2>/dev/null
    exit 1
fi
for make_vars_bad in 'PREFIX=$(id)' 'DESTDIR=/x'; do
    if gen_make_vars bad $'package:\n  build_vars: ['"$make_vars_bad"']'; then
        echo "unsafe package.build_vars entry $make_vars_bad was accepted"
        exit 1
    fi
    if ! grep -Fq -- "$make_vars_bad" "$tmp/make-vars-bad.err"; then
        echo "refusal of package.build_vars entry $make_vars_bad did not name it"
        cat "$tmp/make-vars-bad.err"
        exit 1
    fi
    if [[ -e "$make_vars_repo/aur/PKGBUILD.0" ]]; then
        echo "refused package.build_vars entry $make_vars_bad left a PKGBUILD.0"
        exit 1
    fi
done
# A default goal that builds nothing keeps the no-build body and ignores build_vars.
printf 'install:\n\ttrue\n' > "$make_vars_repo/Makefile"
if ! gen_make_vars install-goal $'package:\n  build_vars: [PREFIX=/usr]' ||
    ! grep -Fxq '    # No build steps required' "$make_vars_repo/aur/PKGBUILD.0" ||
    grep -q '^    make PREFIX' "$make_vars_repo/aur/PKGBUILD.0"; then
    echo "an install default goal did not keep the no-build body under package.build_vars"
    cat "$tmp/make-vars-install-goal.err" "$make_vars_repo/aur/PKGBUILD.0" 2>/dev/null
    exit 1
fi

# A Makefile repo whose only C file has a non-ASCII name (src/çevir.c) gets a compiled arch (not 'any').
nonascii_repo="$tmp/nonascii-repo"
mkdir -p "$nonascii_repo/src" "$nonascii_repo/aur"
printf 'all:\n\t$(CC) src/çevir.c -o çevir\n' > "$nonascii_repo/Makefile"
printf 'int main(void) { return 0; }\n' > "$nonascii_repo/src/çevir.c"
printf '1.0.0\n' > "$nonascii_repo/VERSION"
git -C "$nonascii_repo" init -q
git -C "$nonascii_repo" config user.email "t@example.com"
git -C "$nonascii_repo" config user.name "t"
git -C "$nonascii_repo" config commit.gpgsign false
git -C "$nonascii_repo" remote add origin "https://github.com/testuser/nonasciipkg.git"
git -C "$nonascii_repo" add Makefile "src/çevir.c" VERSION
git -C "$nonascii_repo" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$nonascii_repo"
    export AUR_DIR="$nonascii_repo/aur"
    export PKGNAME=nonasciipkg
    export AURGEN_ERROR_LOG="$tmp/err-nonascii.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="non-ascii C source project"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    gen_pkgbuild0 || exit 1
    ! grep -Fxq "arch=('any')" "$AUR_DIR/PKGBUILD.0" || exit 1
    grep -Fxq "arch=('x86_64' 'aarch64')" "$AUR_DIR/PKGBUILD.0" || exit 1
) >"$tmp/nonascii.out" 2>"$tmp/nonascii.err"; then
    echo "non-ASCII C source repo was not detected as compiled"
    cat "$tmp/nonascii.err"
    cat "$nonascii_repo/aur/PKGBUILD.0" 2>/dev/null || true
    exit 1
fi

# Names with spaces or a leading # or ! must reach .gitattributes as patterns git reads as that path.
qa_repo="$tmp/quoted-attr-repo"
mkdir -p "$qa_repo/docs" "$qa_repo/aur"
printf '#!/bin/sh\necho hi\n' > "$qa_repo/tool"
chmod +x "$qa_repo/tool"
printf 'guide\n' > "$qa_repo/docs/user guide.md"
printf 'n\n' > "$qa_repo/#notes.md"
printf 'b\n' > "$qa_repo/!bang.md"
printf 'q\n' > "$qa_repo/say \"hi\".md"
printf '1.0.0\n' > "$qa_repo/VERSION"
printf '*.png binary\n' > "$qa_repo/.gitattributes"
git -C "$qa_repo" init -q
git -C "$qa_repo" config user.email "t@example.com"
git -C "$qa_repo" config user.name "t"
git -C "$qa_repo" config commit.gpgsign false
git -C "$qa_repo" add -A
git -C "$qa_repo" commit -q -m init
if ! (
    export PROJECT_ROOT="$qa_repo" AUR_DIR="$qa_repo/aur" PKGNAME=qa color_enabled=0 dry_run=0
    export LIB_INSTALL_DIR="$ROOT/lib" AURGEN_ERROR_LOG="$tmp/err-qa.log"
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    PKG_EXCLUDE=("docs/user guide.md" "#notes.md" "!bang.md" 'say "hi".md')
    generate_gitattributes_from_filter || exit 1
) >"$tmp/qa.out" 2>"$tmp/qa.err"; then
    echo "generate_gitattributes_from_filter failed on quoted names"
    cat "$tmp/qa.err"
    exit 1
fi
for name in "docs/user guide.md" "#notes.md" "!bang.md" 'say "hi".md'; do
    # -z prints the path raw; the plain form C-quotes names with a quote in them.
    if [[ "$(git -C "$qa_repo" check-attr -z export-ignore -- "$name" | tr '\0' '|')" != "$name|export-ignore|set|" ]]; then
        echo "export-ignore did not apply to: $name"
        cat "$qa_repo/.gitattributes"
        exit 1
    fi
done

# bin/aurgen runs with errexit and pipefail: a .gitattributes without an aurgen block yet must not stop it.
strict_repo="$tmp/strict-attr-repo"
mkdir -p "$strict_repo/aur"
printf '#!/bin/sh\necho hi\n' > "$strict_repo/tool"
chmod +x "$strict_repo/tool"
printf 'readme\n' > "$strict_repo/README.md"
printf '* text=auto\n' > "$strict_repo/.gitattributes"
git -C "$strict_repo" init -q
git -C "$strict_repo" config user.email "t@example.com"
git -C "$strict_repo" config user.name "t"
git -C "$strict_repo" config commit.gpgsign false
git -C "$strict_repo" add -A
git -C "$strict_repo" commit -q -m init
# A separate bash: errexit is ignored inside an if condition, even in a subshell there.
strict_rc=0
PROJECT_ROOT="$strict_repo" AUR_DIR="$strict_repo/aur" PKGNAME=strict color_enabled=0 dry_run=0 \
    LIB_INSTALL_DIR="$ROOT/lib" AURGEN_ERROR_LOG="$tmp/err-strict.log" \
    bash -c 'set -euo pipefail; source "$1/lib/gen-pkgbuild0.sh"; generate_gitattributes_from_filter' _ "$ROOT" \
    >"$tmp/strict.out" 2>"$tmp/strict.err" || strict_rc=$?
if (( strict_rc != 0 )); then
    echo "generate_gitattributes_from_filter exited under set -euo pipefail on a file without a block"
    cat "$tmp/strict.err"
    exit 1
fi
if [[ "$(head -1 "$strict_repo/.gitattributes")" != '* text=auto' ]] || ! grep -Fxq '# BEGIN aurgen export-ignore' "$strict_repo/.gitattributes"; then
    echo "the first run did not keep the user line and add the block"
    cat "$strict_repo/.gitattributes"
    exit 1
fi

# Patterns are anchored: the excluded top-level VERSION must not also strip the kept
# src/VERSION, and the run that creates the block keeps the user's unanchored rule.
anchor_repo="$tmp/anchor-attr-repo"
mkdir -p "$anchor_repo/src" "$anchor_repo/aur"
printf '#!/bin/sh\necho hi\n' > "$anchor_repo/tool"
chmod +x "$anchor_repo/tool"
printf '1.0.0\n' > "$anchor_repo/VERSION"
printf 'src\n' > "$anchor_repo/src/VERSION"
printf 'notes\n' > "$anchor_repo/notes.md"
printf '%s\n' '* text=auto' 'notes.md export-ignore' > "$anchor_repo/.gitattributes"
git -C "$anchor_repo" init -q
git -C "$anchor_repo" add -A
git -C "$anchor_repo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
if ! (
    export PROJECT_ROOT="$anchor_repo" AUR_DIR="$anchor_repo/aur" PKGNAME=anchor color_enabled=0 dry_run=0
    export LIB_INSTALL_DIR="$ROOT/lib" AURGEN_ERROR_LOG="$tmp/err-anchor.log"
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    # shellcheck disable=SC2034 # Read by pkg_path_is_excluded
    PKG_EXCLUDE=(VERSION notes.md)
    generate_gitattributes_from_filter || exit 1
) >"$tmp/anchor.out" 2>"$tmp/anchor.err"; then
    echo "generate_gitattributes_from_filter failed on the anchoring repo"
    cat "$tmp/anchor.err"
    exit 1
fi
attr_of() { git -C "$1" check-attr -z export-ignore -- "$2" | tr '\0' '|'; }
[[ "$(attr_of "$anchor_repo" VERSION)" == *"|set|" ]] || { echo "top-level VERSION was not export-ignored"; cat "$anchor_repo/.gitattributes"; exit 1; }
[[ "$(attr_of "$anchor_repo" src/VERSION)" != *"|set|" ]] || { echo "the kept src/VERSION was export-ignored"; cat "$anchor_repo/.gitattributes"; exit 1; }
if ! grep -Fxq '/notes.md export-ignore' "$anchor_repo/.gitattributes" ||
    ! grep -Fxq 'notes.md export-ignore' "$anchor_repo/.gitattributes"; then
    echo "creating the block dropped the user's unanchored rule"
    cat "$anchor_repo/.gitattributes"
    exit 1
fi

# A symlinked .gitattributes is project-owned indirection: skip it before reading or replacing it.
symattr_repo="$tmp/symattr-repo"
external_attrs="$tmp/external-gitattributes"
mkdir -p "$symattr_repo/aur"
printf '#!/bin/sh\necho hi\n' > "$symattr_repo/tool"
chmod +x "$symattr_repo/tool"
printf 'secret-notes\n' > "$symattr_repo/notes.md"
printf '%s\n' '*.bin binary' '# external attributes target' >| "$external_attrs"
cp "$external_attrs" "$tmp/external-gitattributes.want"
ln -s "$external_attrs" "$symattr_repo/.gitattributes"
git -C "$symattr_repo" init -q
git -C "$symattr_repo" add -A 2>/dev/null
git -C "$symattr_repo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init 2>/dev/null
symattr_rc=0
PROJECT_ROOT="$symattr_repo" AUR_DIR="$symattr_repo/aur" PKGNAME=symattr color_enabled=0 dry_run=0 \
    LIB_INSTALL_DIR="$ROOT/lib" AURGEN_ERROR_LOG="$tmp/err-symattr.log" \
    bash -c 'set -euo pipefail; source "$1/lib/gen-pkgbuild0.sh"; generate_gitattributes_from_filter' _ "$ROOT" \
    >"$tmp/symattr.out" 2>"$tmp/symattr.err" || symattr_rc=$?
if (( symattr_rc != 0 )); then
    echo "generate_gitattributes_from_filter failed on a symlinked .gitattributes"
    cat "$tmp/symattr.err"
    exit 1
fi
if [[ ! -L "$symattr_repo/.gitattributes" || "$(readlink "$symattr_repo/.gitattributes")" != "$external_attrs" ]]; then
    echo "generate_gitattributes_from_filter replaced or altered a symlinked .gitattributes"
    ls -la "$symattr_repo/.gitattributes"
    exit 1
fi
if ! cmp -s "$tmp/external-gitattributes.want" "$external_attrs"; then
    echo "generate_gitattributes_from_filter modified the external symlink target"
    diff -u "$tmp/external-gitattributes.want" "$external_attrs" || true
    exit 1
fi
chmod 000 "$external_attrs"
symattr_rc=0
PROJECT_ROOT="$symattr_repo" AUR_DIR="$symattr_repo/aur" PKGNAME=symattr color_enabled=0 dry_run=0 \
    LIB_INSTALL_DIR="$ROOT/lib" AURGEN_ERROR_LOG="$tmp/err-symattr-unreadable.log" \
    bash -c 'set -euo pipefail; source "$1/lib/gen-pkgbuild0.sh"; generate_gitattributes_from_filter' _ "$ROOT" \
    >"$tmp/symattr-unreadable.out" 2>"$tmp/symattr-unreadable.err" || symattr_rc=$?
chmod 0644 "$external_attrs"
if (( symattr_rc != 0 )); then
    echo "generate_gitattributes_from_filter attempted to read an unreadable symlink target"
    cat "$tmp/symattr-unreadable.err"
    exit 1
fi
if compgen -G "$symattr_repo/.gitattributes.*" >/dev/null; then
    echo "symlinked .gitattributes check left a temporary file"
    exit 1
fi

# When a valid managed block already exists, refreshing archive rules replaces only that block
# and preserves user rules outside it (including unanchored rules matching nested files).
marked_repo="$tmp/marked-attr-repo"
mkdir -p "$marked_repo/sub" "$marked_repo/docs" "$marked_repo/aur"
printf '#!/bin/sh\necho hi\n' > "$marked_repo/tool"
chmod +x "$marked_repo/tool"
printf 'nested\n' > "$marked_repo/sub/VERSION.txt"
printf 'guide\n' > "$marked_repo/docs/guide.md"
printf '%s\n' \
    '* text=auto' \
    'VERSION.txt export-ignore' \
    '# BEGIN aurgen export-ignore' \
    '/docs/guide.md export-ignore' \
    '# END aurgen export-ignore' \
    '/docs/guide.md export-ignore' >| "$marked_repo/.gitattributes"
git -C "$marked_repo" init -q
git -C "$marked_repo" add -A
git -C "$marked_repo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
printf '1.0.0\n' > "$marked_repo/VERSION.txt"
git -C "$marked_repo" add -- VERSION.txt
marked_rc=0
PROJECT_ROOT="$marked_repo" AUR_DIR="$marked_repo/aur" PKGNAME=marked color_enabled=0 dry_run=0 \
    LIB_INSTALL_DIR="$ROOT/lib" AURGEN_ERROR_LOG="$tmp/err-marked.log" \
    bash -c 'set -euo pipefail; source "$1/lib/gen-pkgbuild0.sh"; PKG_EXCLUDE=(VERSION.txt docs/guide.md); generate_gitattributes_from_filter' _ "$ROOT" \
    >"$tmp/marked.out" 2>"$tmp/marked.err" || marked_rc=$?
if (( marked_rc != 0 )); then
    echo "generate_gitattributes_from_filter failed on a file with an existing managed block"
    cat "$tmp/marked.err"
    exit 1
fi
grep -Fxq '/VERSION.txt export-ignore' "$marked_repo/.gitattributes" || {
    echo "managed block did not add /VERSION.txt export-ignore"
    cat "$marked_repo/.gitattributes"
    exit 1
}
grep -Fxq 'VERSION.txt export-ignore' "$marked_repo/.gitattributes" || {
    echo "refreshing an existing managed block removed the user's unanchored rule outside the block"
    cat "$marked_repo/.gitattributes"
    exit 1
}
[[ "$(tail -n 1 "$marked_repo/.gitattributes")" == '/docs/guide.md export-ignore' ]] || {
    echo "refreshing an existing managed block removed a user rule after END"
    cat "$marked_repo/.gitattributes"
    exit 1
}
[[ "$(attr_of "$marked_repo" VERSION.txt)" == *"|set|" ]] || {
    echo "newly tracked root VERSION.txt was not export-ignored"
    cat "$marked_repo/.gitattributes"
    exit 1
}
[[ "$(attr_of "$marked_repo" sub/VERSION.txt)" == *"|set|" ]] || {
    echo "user rule outside the block stopped excluding nested sub/VERSION.txt"
    cat "$marked_repo/.gitattributes"
    exit 1
}

# Generated package() must confine the entered source root to canonical srcdir
# before reading inputs (both license files and copy rules).
confine_src_repo="$tmp/confine-src-repo"
mkdir -p "$confine_src_repo/bin" "$confine_src_repo/aur"
printf 'MIT License\n' >| "$confine_src_repo/LICENSE"
printf '#!/bin/bash\necho ok\n' >| "$confine_src_repo/bin/tool"
chmod +x "$confine_src_repo/bin/tool"
ln -s tool "$confine_src_repo/bin/alias"
printf '1.0.0\n' >| "$confine_src_repo/VERSION"
cat >| "$confine_src_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  source: archive
executables:
  source: bin
  destination: usr/bin
  permissions: executable
YAML
git -C "$confine_src_repo" init -q
git -C "$confine_src_repo" config user.email "t@example.com"
git -C "$confine_src_repo" config user.name "t"
git -C "$confine_src_repo" config commit.gpgsign false
git -C "$confine_src_repo" remote add origin "https://github.com/testuser/confinesrc.git"
git -C "$confine_src_repo" add LICENSE bin/tool bin/alias VERSION aur/aurgen.install.yaml
git -C "$confine_src_repo" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$confine_src_repo"
    export AUR_DIR="$confine_src_repo/aur"
    export PKGNAME=confinesrc
    export AURGEN_ERROR_LOG="$tmp/err-confine-src.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="source confinement"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    gen_pkgbuild0 || exit 1
) >"$tmp/confine-src-gen.out" 2>"$tmp/confine-src-gen.err"; then
    echo "gen_pkgbuild0 failed for source-root confinement repo"
    cat "$tmp/confine-src-gen.err"
    exit 1
fi
bash -n "$confine_src_repo/aur/PKGBUILD.0" || { echo "bash -n failed for confinesrc PKGBUILD.0"; exit 1; }

confine_srcdir="$tmp/confine-srcdir"
confine_outside="$tmp/confine-outside"
confine_sibling="$tmp/confine-srcdir-sibling"
mkdir -p "$confine_srcdir" "$confine_outside/bin" "$confine_sibling/bin"
printf 'EXTERNAL LICENSE\n' >| "$confine_outside/LICENSE"
printf '#!/bin/bash\necho external\n' >| "$confine_outside/bin/secret"
printf 'SIBLING LICENSE\n' >| "$confine_sibling/LICENSE"
printf '#!/bin/bash\necho sibling\n' >| "$confine_sibling/bin/secret"

for ext_target in "$confine_outside" "$confine_sibling"; do
    rm -rf "$confine_srcdir/confinesrc-1.0.0" "$tmp/confine-src-pkg"
    mkdir -p "$tmp/confine-src-pkg"
    ln -s "$ext_target" "$confine_srcdir/confinesrc-1.0.0"
    if (
        export srcdir="$confine_srcdir"
        export pkgdir="$tmp/confine-src-pkg"
        # shellcheck disable=SC1090
        source "$confine_src_repo/aur/PKGBUILD.0" || exit 1
        package
    ) >"$tmp/confine-src-run.out" 2>"$tmp/confine-src-run.err"; then
        echo "package() accepted an external source-root symlink to $ext_target"
        exit 1
    fi
    if [[ -e "$tmp/confine-src-pkg/usr/share/licenses/confinesrc/LICENSE" || -e "$tmp/confine-src-pkg/usr/bin/secret" ]]; then
        echo "package() read external files through source-root link to $ext_target"
        exit 1
    fi
done

# An in-srcdir source root (even via an internal link) still succeeds and packages leaf symlinks.
rm -rf "$confine_srcdir/confinesrc-1.0.0" "$confine_srcdir/real-tree" "$tmp/confine-src-pkg-ok"
mkdir -p "$confine_srcdir/real-tree/bin" "$tmp/confine-src-pkg-ok"
printf 'MIT License\n' >| "$confine_srcdir/real-tree/LICENSE"
printf '#!/bin/bash\necho ok\n' >| "$confine_srcdir/real-tree/bin/tool"
chmod +x "$confine_srcdir/real-tree/bin/tool"
ln -s tool "$confine_srcdir/real-tree/bin/alias"
ln -s real-tree "$confine_srcdir/confinesrc-1.0.0"
if ! (
    set -euo pipefail
    export srcdir="$confine_srcdir"
    export pkgdir="$tmp/confine-src-pkg-ok"
    # shellcheck disable=SC1090
    source "$confine_src_repo/aur/PKGBUILD.0" || exit 1
    package
) >"$tmp/confine-src-ok.out" 2>"$tmp/confine-src-ok.err"; then
    echo "package() failed for a valid in-srcdir source root"
    cat "$tmp/confine-src-ok.err"
    exit 1
fi
[[ -f "$tmp/confine-src-pkg-ok/usr/share/licenses/confinesrc/LICENSE" ]] || { echo "missing license for valid in-srcdir source root"; exit 1; }
[[ -f "$tmp/confine-src-pkg-ok/usr/bin/tool" && ! -L "$tmp/confine-src-pkg-ok/usr/bin/tool" ]] || { echo "missing tool binary for valid in-srcdir source root"; exit 1; }
[[ -L "$tmp/confine-src-pkg-ok/usr/bin/alias" && "$(readlink "$tmp/confine-src-pkg-ok/usr/bin/alias")" == "tool" ]] || { echo "ordinary leaf symlink was not preserved for valid in-srcdir source root"; exit 1; }

# Two copy rules must not follow a staged symlink in pkgdir to write outside the package,
# whether installing a file, creating nested directories, staging a link, or colliding at the leaf.
confine_pkg_repo="$tmp/confine-pkg-repo"
mkdir -p "$confine_pkg_repo/first" "$confine_pkg_repo/second" "$confine_pkg_repo/aur"
printf 'base\n' >| "$confine_pkg_repo/first/keep.txt"
printf 'extra\n' >| "$confine_pkg_repo/second/extra.txt"
cat >| "$confine_pkg_repo/aur/aurgen.install.yaml" <<'YAML'
first_stage:
  source: first
  destination: usr/share/demo
  permissions: read-only
second_stage:
  source: second
  destination: usr/share/demo/sub
  permissions: read-only
YAML
git -C "$confine_pkg_repo" init -q
git -C "$confine_pkg_repo" config user.email "t@example.com"
git -C "$confine_pkg_repo" config user.name "t"
git -C "$confine_pkg_repo" config commit.gpgsign false
git -C "$confine_pkg_repo" remote add origin "https://github.com/testuser/confinepkg.git"
git -C "$confine_pkg_repo" add first/keep.txt second/extra.txt aur/aurgen.install.yaml
git -C "$confine_pkg_repo" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$confine_pkg_repo"
    export AUR_DIR="$confine_pkg_repo/aur"
    export PKGNAME=confinepkg
    export AURGEN_ERROR_LOG="$tmp/err-confine-pkg.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="pkgdir confinement"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    gen_pkgbuild0 || exit 1
) >"$tmp/confine-pkg-gen.out" 2>"$tmp/confine-pkg-gen.err"; then
    echo "gen_pkgbuild0 failed for pkgdir confinement repo"
    cat "$tmp/confine-pkg-gen.err"
    exit 1
fi
bash -n "$confine_pkg_repo/aur/PKGBUILD.0" || { echo "bash -n failed for confinepkg PKGBUILD.0"; exit 1; }

pkg_escape_outside="$tmp/pkg-escape-outside"
for escape_kind in file link; do
    rm -rf "$pkg_escape_outside" "$tmp/pkg-escape-src" "$tmp/pkg-escape-pkg"
    mkdir -p "$pkg_escape_outside" "$tmp/pkg-escape-src/first" "$tmp/pkg-escape-src/second/nested" "$tmp/pkg-escape-pkg"
    ln -s "$pkg_escape_outside" "$tmp/pkg-escape-src/first/sub"
    if [[ "$escape_kind" == file ]]; then
        printf 'escaped\n' >| "$tmp/pkg-escape-src/second/nested/pwned.txt"
    else
        ln -s target "$tmp/pkg-escape-src/second/nested/pwned-link"
    fi
    if package_from "$confine_pkg_repo/aur/PKGBUILD.0" "$tmp/pkg-escape-src" "$tmp/pkg-escape-pkg" \
        >"$tmp/pkg-escape-$escape_kind.out" 2>"$tmp/pkg-escape-$escape_kind.err"; then
        echo "package() followed a staged directory symlink when installing a $escape_kind"
        exit 1
    fi
    if [[ -n "$(ls -A "$pkg_escape_outside")" ]]; then
        echo "package() touched external directory through staged directory symlink ($escape_kind)"
        ls -la "$pkg_escape_outside"
        exit 1
    fi
done

# Same-destination rules must also fail before writing into a staged directory symlink at the leaf.
cat >| "$confine_pkg_repo/aur/aurgen.install.yaml" <<'YAML'
first_stage:
  source: first
  destination: usr/share/demo
  permissions: read-only
second_stage:
  source: second
  destination: usr/share/demo
  permissions: read-only
YAML
if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$confine_pkg_repo"
    export AUR_DIR="$confine_pkg_repo/aur"
    export PKGNAME=confinepkg
    export AURGEN_ERROR_LOG="$tmp/err-confine-leaf.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export AURGEN_TEST_DESC="pkgdir leaf confinement"
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    gen_pkgbuild0 || exit 1
) >"$tmp/confine-leaf-gen.out" 2>"$tmp/confine-leaf-gen.err"; then
    echo "gen_pkgbuild0 failed for same-destination pkgdir confinement repo"
    cat "$tmp/confine-leaf-gen.err"
    exit 1
fi

for leaf_kind in file link; do
    rm -rf "$pkg_escape_outside" "$tmp/pkg-leaf-src" "$tmp/pkg-leaf-pkg"
    mkdir -p "$pkg_escape_outside" "$tmp/pkg-leaf-src/first" "$tmp/pkg-leaf-src/second" "$tmp/pkg-leaf-pkg"
    ln -s "$pkg_escape_outside" "$tmp/pkg-leaf-src/first/sub"
    if [[ "$leaf_kind" == file ]]; then
        printf 'escaped\n' >| "$tmp/pkg-leaf-src/second/sub"
    else
        ln -s target "$tmp/pkg-leaf-src/second/sub"
    fi
    if package_from "$confine_pkg_repo/aur/PKGBUILD.0" "$tmp/pkg-leaf-src" "$tmp/pkg-leaf-pkg" \
        >"$tmp/pkg-leaf-$leaf_kind.out" 2>"$tmp/pkg-leaf-$leaf_kind.err"; then
        echo "package() overwrote or followed a staged directory symlink at the leaf ($leaf_kind)"
        exit 1
    fi
    if [[ -n "$(ls -A "$pkg_escape_outside")" ]]; then
        echo "package() touched external directory through leaf collision ($leaf_kind)"
        ls -la "$pkg_escape_outside"
        exit 1
    fi
done

# Ordinary leaf symlinks alongside non-colliding rules still package as symlinks.
rm -rf "$tmp/pkg-leaf-ok-src" "$tmp/pkg-leaf-ok-pkg"
mkdir -p "$tmp/pkg-leaf-ok-src/first" "$tmp/pkg-leaf-ok-src/second/nested" "$tmp/pkg-leaf-ok-pkg"
printf 'hello\n' >| "$tmp/pkg-leaf-ok-src/first/real.txt"
ln -s real.txt "$tmp/pkg-leaf-ok-src/first/link.txt"
printf 'world\n' >| "$tmp/pkg-leaf-ok-src/second/nested/other.txt"
if ! package_from "$confine_pkg_repo/aur/PKGBUILD.0" "$tmp/pkg-leaf-ok-src" "$tmp/pkg-leaf-ok-pkg" \
    >"$tmp/pkg-leaf-ok.out" 2>"$tmp/pkg-leaf-ok.err"; then
    echo "package() failed for ordinary leaf symlink with two copy rules"
    cat "$tmp/pkg-leaf-ok.err"
    exit 1
fi
[[ -L "$tmp/pkg-leaf-ok-pkg/usr/share/demo/link.txt" && "$(readlink "$tmp/pkg-leaf-ok-pkg/usr/share/demo/link.txt")" == "real.txt" ]] || {
    echo "ordinary leaf symlink was not packaged as a symlink"
    exit 1
}
[[ -f "$tmp/pkg-leaf-ok-pkg/usr/share/demo/nested/other.txt" && ! -L "$tmp/pkg-leaf-ok-pkg/usr/share/demo/nested/other.txt" ]] || {
    echo "second copy rule regular file was not packaged"
    exit 1
}

# Script packages must reject license-only outputs across empty copy rules and no-op post_package,
# accept a real script or symlink staged by post_package, and still allow dependency-only metapackages.
payload_repo="$tmp/script-payload-repo"
mkdir -p "$payload_repo/aur"
printf '#!/bin/sh\necho hello\n' >| "$payload_repo/hello.sh"
chmod +x "$payload_repo/hello.sh"
printf 'MIT License\n' >| "$payload_repo/LICENSE"
git -C "$payload_repo" init -q
git -C "$payload_repo" config user.email "t@example.com"
git -C "$payload_repo" config user.name "t"
git -C "$payload_repo" config commit.gpgsign false
git -C "$payload_repo" remote add origin "https://github.com/testuser/payloadpkg.git"
git -C "$payload_repo" add hello.sh LICENSE
git -C "$payload_repo" commit -q -m init

gen_payload_case() {
    local target_repo="$1" pkg_name="$2" label="$3"
    rm -f "$target_repo/aur/PKGBUILD.0" "$target_repo/aur/.PKGBUILD.0.stamp"
    if ! (
        export PATH="$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$target_repo"
        export AUR_DIR="$target_repo/aur"
        declare -gr PROJECT_ROOT AUR_DIR
        export PKGNAME="$pkg_name"
        export AURGEN_ERROR_LOG="$tmp/err-${label}.log"
        export AURGEN_MODE=test
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export AURGEN_TEST_DESC="$label"
        export color_enabled=0
        set -E
        set -o errtrace
        trap 'echo "[FATAL] ${BASH_SOURCE[0]}:$LINENO: $BASH_COMMAND" >&2' ERR
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config || exit 1
        gen_pkgbuild0 || exit 1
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
    bash -n "$target_repo/aur/PKGBUILD.0" || { echo "bash -n failed for $label"; exit 1; }
}

run_payload_case() {
    local target_repo="$1" stage_dir="$2" label="$3"
    rm -rf "$stage_dir"
    mkdir -p "$stage_dir"
    package_from "$target_repo/aur/PKGBUILD.0" "$target_repo" "$stage_dir" \
        >"$tmp/pkg-${label}.out" 2>"$tmp/pkg-${label}.err"
}

cat >| "$payload_repo/aur/aurgen.install.yaml" <<'YAML'
executables:
  source: commands
  destination: usr/bin
  permissions: executable
YAML
gen_payload_case "$payload_repo" payloadpkg script-empty-copy
if run_payload_case "$payload_repo" "$tmp/pkg-script-empty-copy" script-empty-copy; then
    echo "script package with empty copy rules succeeded with only its license"
    exit 1
fi
grep -Fq 'commands' "$tmp/pkg-script-empty-copy.err" || {
    echo "empty copy rules error did not name copy source"
    cat "$tmp/pkg-script-empty-copy.err"
    exit 1
}

cat >| "$payload_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  post_package:
    - ":"
YAML
gen_payload_case "$payload_repo" payloadpkg script-noop-post
if run_payload_case "$payload_repo" "$tmp/pkg-script-noop-post" script-noop-post; then
    echo "script package with no-op post_package succeeded with only its license"
    exit 1
fi
grep -Eq 'copy rule|post_package' "$tmp/pkg-script-noop-post.err" || {
    echo "no-op post_package error missing packaging hint"
    cat "$tmp/pkg-script-noop-post.err"
    exit 1
}

cat >| "$payload_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  post_package:
    - 'install -d "$pkgdir/usr/bin"'
    - 'install -Dm644 LICENSE "$pkgdir/usr/share/licenses/$pkgname/COPYING"'
YAML
gen_payload_case "$payload_repo" payloadpkg script-dir-and-license-post
if run_payload_case "$payload_repo" "$tmp/pkg-script-dir-and-license-post" script-dir-and-license-post; then
    echo "script package with only empty directories and extra license files succeeded"
    exit 1
fi

cat >| "$payload_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  post_package:
    - 'install -Dm755 hello.sh "$pkgdir/usr/bin/hello"'
YAML
gen_payload_case "$payload_repo" payloadpkg script-real-post
if ! run_payload_case "$payload_repo" "$tmp/pkg-script-real-post" script-real-post; then
    echo "script package failed when post_package installed a real script"
    cat "$tmp/pkg-script-real-post.err"
    exit 1
fi
if [[ "$("$tmp/pkg-script-real-post/usr/bin/hello")" != hello ]]; then
    echo "post_package did not install runnable hello script"
    exit 1
fi

cat >| "$payload_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  post_package:
    - 'install -d "$pkgdir/usr/bin"'
    - 'ln -s /usr/lib/payloadpkg/hello "$pkgdir/usr/bin/hello"'
YAML
gen_payload_case "$payload_repo" payloadpkg script-symlink-post
if ! run_payload_case "$payload_repo" "$tmp/pkg-script-symlink-post" script-symlink-post; then
    echo "script package failed when post_package installed a symlink payload"
    cat "$tmp/pkg-script-symlink-post.err"
    exit 1
fi
if [[ ! -L "$tmp/pkg-script-symlink-post/usr/bin/hello" || "$(readlink "$tmp/pkg-script-symlink-post/usr/bin/hello")" != "/usr/lib/payloadpkg/hello" ]]; then
    echo "post_package symlink payload was not staged as expected"
    exit 1
fi

mkdir -p "$payload_repo/bin"
cp "$payload_repo/hello.sh" "$payload_repo/bin/hello"
cat >| "$payload_repo/aur/aurgen.install.yaml" <<'YAML'
executables:
  source: bin
  destination: usr/bin
  permissions: executable
package:
  post_package:
    - "false"
YAML
gen_payload_case "$payload_repo" payloadpkg script-failing-post
if run_payload_case "$payload_repo" "$tmp/pkg-script-failing-post" script-failing-post; then
    echo "staged payload check masked a failing post_package command"
    exit 1
fi

for meta_variant in docs-license license-only no-license; do
    meta_repo="$tmp/meta-${meta_variant}-repo"
    mkdir -p "$meta_repo/aur" "$meta_repo/tests"
    printf '#!/bin/sh\nexit 0\n' >| "$meta_repo/tests/smoke.sh"
    cat >| "$meta_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  depends:
    - bash
    - coreutils
YAML
    git -C "$meta_repo" init -q
    git -C "$meta_repo" config user.email "t@example.com"
    git -C "$meta_repo" config user.name "t"
    git -C "$meta_repo" config commit.gpgsign false
    git -C "$meta_repo" remote add origin "https://github.com/testuser/metapkg.git"
    if [[ "$meta_variant" == docs-license ]]; then
        printf '# Meta package\n' >| "$meta_repo/README.md"
        printf 'MIT License\n' >| "$meta_repo/LICENSE"
        git -C "$meta_repo" add README.md LICENSE tests/smoke.sh aur/aurgen.install.yaml
    elif [[ "$meta_variant" == license-only ]]; then
        printf 'MIT License\n' >| "$meta_repo/LICENSE"
        git -C "$meta_repo" add LICENSE tests/smoke.sh aur/aurgen.install.yaml
    else
        printf '# Meta package\n' >| "$meta_repo/README.md"
        git -C "$meta_repo" add README.md tests/smoke.sh aur/aurgen.install.yaml
    fi
    git -C "$meta_repo" commit -q -m init
    gen_payload_case "$meta_repo" metapkg "meta-${meta_variant}"
    grep -Fxq "depends=('bash' 'coreutils')" "$meta_repo/aur/PKGBUILD.0" || {
        echo "metapackage ($meta_variant) lost configured depends"
        cat "$meta_repo/aur/PKGBUILD.0"
        exit 1
    }
    if ! run_payload_case "$meta_repo" "$tmp/pkg-meta-${meta_variant}" "meta-${meta_variant}"; then
        echo "intentional dependency-only metapackage ($meta_variant) failed package()"
        cat "$tmp/pkg-meta-${meta_variant}.err"
        exit 1
    fi
done

# No-build (none) and non-compiling unknown projects with non-script payloads (configs, data,
# themes, systemd units, udev rules, and completions without script extensions or shebangs)
# must still reject license-only outputs on unmatched default copy rules or no-op post_package,
# while passing once a copy rule or post_package installs a real payload.
init_nonscript_repo() {
    local target_repo="$1" pkg_name="$2"
    mkdir -p "$target_repo/aur"
    printf 'MIT License\n' >| "$target_repo/LICENSE"
    git -C "$target_repo" init -q
    git -C "$target_repo" config user.email "t@example.com"
    git -C "$target_repo" config user.name "t"
    git -C "$target_repo" config commit.gpgsign false
    git -C "$target_repo" remote add origin "https://github.com/testuser/${pkg_name}.git"
}

# BUILDSYS=none: config payload
cfg_repo="$tmp/nonscript-config-repo"
init_nonscript_repo "$cfg_repo" cfgpkg
printf '[main]\nenabled=true\n' >| "$cfg_repo/app.conf"
git -C "$cfg_repo" add app.conf LICENSE
git -C "$cfg_repo" commit -q -m init
gen_payload_case "$cfg_repo" cfgpkg nonscript-config-empty
grep -Fq 'Detected no-build project' "$tmp/gen-nonscript-config-empty.out" || {
    echo "config repo did not select BUILDSYS=none"
    cat "$tmp/gen-nonscript-config-empty.out"
    exit 1
}
if run_payload_case "$cfg_repo" "$tmp/pkg-nonscript-config-empty" nonscript-config-empty; then
    echo "no-build config package succeeded with only its license under unmatched default copy rules"
    exit 1
fi
grep -Eq 'copy rule|post_package' "$tmp/pkg-nonscript-config-empty.err" || {
    echo "config empty-payload error missing packaging hint"
    cat "$tmp/pkg-nonscript-config-empty.err"
    exit 1
}
cat >| "$cfg_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  post_package:
    - ":"
YAML
gen_payload_case "$cfg_repo" cfgpkg nonscript-config-noop-post
if run_payload_case "$cfg_repo" "$tmp/pkg-nonscript-config-noop-post" nonscript-config-noop-post; then
    echo "no-build config package accepted a no-op post_package"
    exit 1
fi
cat >| "$cfg_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  post_package:
    - 'install -Dm644 app.conf "$pkgdir/etc/cfgpkg/app.conf"'
YAML
gen_payload_case "$cfg_repo" cfgpkg nonscript-config-post
if ! run_payload_case "$cfg_repo" "$tmp/pkg-nonscript-config-post" nonscript-config-post; then
    echo "no-build config package failed when post_package installed app.conf"
    cat "$tmp/pkg-nonscript-config-post.err"
    exit 1
fi
[[ -f "$tmp/pkg-nonscript-config-post/etc/cfgpkg/app.conf" ]] || {
    echo "config post_package did not stage app.conf"
    exit 1
}
rm -f "$cfg_repo/aur/aurgen.install.yaml"
mkdir -p "$cfg_repo/etc"
cp "$cfg_repo/app.conf" "$cfg_repo/etc/app.conf"
gen_payload_case "$cfg_repo" cfgpkg nonscript-config-copy
if ! run_payload_case "$cfg_repo" "$tmp/pkg-nonscript-config-copy" nonscript-config-copy; then
    echo "no-build config package failed with matching default etc copy rule"
    cat "$tmp/pkg-nonscript-config-copy.err"
    exit 1
fi
[[ -f "$tmp/pkg-nonscript-config-copy/etc/cfgpkg/app.conf" ]] || {
    echo "default etc copy rule did not stage app.conf"
    exit 1
}
# On a no-build project package.build replaces the no-op build() body.
cat >| "$cfg_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  build: [sed -i s/true/false/ app.conf]
YAML
gen_payload_case "$cfg_repo" cfgpkg nonscript-config-build
nobuild_body="$(sed -n '/^build() {$/,/^}$/p' "$cfg_repo/aur/PKGBUILD.0")"
[[ "$nobuild_body" == $'build() {\n    cd "$srcdir/$pkgname-$pkgver"\n    sed -i s/true/false/ app.conf\n}' ]] || {
    echo "package.build did not replace the no-build build() body"
    printf '%s\n' "$nobuild_body"
    exit 1
}
rm -f "$cfg_repo/aur/aurgen.install.yaml"

# BUILDSYS=none: data payload
data_repo="$tmp/nonscript-data-repo"
init_nonscript_repo "$data_repo" datapkg
mkdir -p "$data_repo/data"
printf '<items><item id="1"/></items>\n' >| "$data_repo/data/items.xml"
git -C "$data_repo" add data/items.xml LICENSE
git -C "$data_repo" commit -q -m init
gen_payload_case "$data_repo" datapkg nonscript-data-empty
grep -Fq 'Detected no-build project' "$tmp/gen-nonscript-data-empty.out" || {
    echo "data repo did not select BUILDSYS=none"
    cat "$tmp/gen-nonscript-data-empty.out"
    exit 1
}
if run_payload_case "$data_repo" "$tmp/pkg-nonscript-data-empty" nonscript-data-empty; then
    echo "no-build data package succeeded with only its license under unmatched default copy rules"
    exit 1
fi
cat >| "$data_repo/aur/aurgen.install.yaml" <<'YAML'
data:
  source: data
  destination: usr/share/datapkg
  permissions: read-only
YAML
gen_payload_case "$data_repo" datapkg nonscript-data-copy
if ! run_payload_case "$data_repo" "$tmp/pkg-nonscript-data-copy" nonscript-data-copy; then
    echo "no-build data package failed with matching copy rule"
    cat "$tmp/pkg-nonscript-data-copy.err"
    exit 1
fi
[[ -f "$tmp/pkg-nonscript-data-copy/usr/share/datapkg/items.xml" ]] || {
    echo "data copy rule did not stage items.xml"
    exit 1
}

# Non-compiling BUILDSYS=unknown: theme, systemd unit, udev rule, and extensionless completion
for unknown_kind in theme systemd udev completion; do
    uk_repo="$tmp/nonscript-${unknown_kind}-repo"
    init_nonscript_repo "$uk_repo" "${unknown_kind}pkg"
    case "$unknown_kind" in
        theme)
            printf 'window { color: #111; }\n' >| "$uk_repo/gtk.css"
            printf '[Icon Theme]\nName=Demo\n' >| "$uk_repo/index.theme"
            git -C "$uk_repo" add gtk.css index.theme LICENSE
            ;;
        systemd)
            printf '[Unit]\nDescription=Demo\n' >| "$uk_repo/demo.service"
            git -C "$uk_repo" add demo.service LICENSE
            ;;
        udev)
            printf 'ACTION=="add", SUBSYSTEM=="net", TAG+="demo"\n' >| "$uk_repo/99-demo.rules"
            git -C "$uk_repo" add 99-demo.rules LICENSE
            ;;
        completion)
            mkdir -p "$uk_repo/completions"
            printf '#compdef demo\n_arguments "*:file:_files"\n' >| "$uk_repo/completions/_demo"
            git -C "$uk_repo" add completions/_demo LICENSE
            ;;
    esac
    git -C "$uk_repo" commit -q -m init
    gen_payload_case "$uk_repo" "${unknown_kind}pkg" "nonscript-${unknown_kind}-empty"
    grep -Fq 'placeholder build steps' "$tmp/gen-nonscript-${unknown_kind}-empty.err" || {
        echo "$unknown_kind repo did not select BUILDSYS=unknown"
        cat "$tmp/gen-nonscript-${unknown_kind}-empty.err"
        exit 1
    }
    if run_payload_case "$uk_repo" "$tmp/pkg-nonscript-${unknown_kind}-empty" "nonscript-${unknown_kind}-empty"; then
        echo "non-compiling unknown $unknown_kind package succeeded with only its license"
        exit 1
    fi
    grep -Eq 'copy rule|post_package' "$tmp/pkg-nonscript-${unknown_kind}-empty.err" || {
        echo "$unknown_kind empty-payload error missing packaging hint"
        cat "$tmp/pkg-nonscript-${unknown_kind}-empty.err"
        exit 1
    }
done

# Non-compiling BUILDSYS=unknown: no-op post_package fails while real post_package/copy rule pass.
cat >| "$tmp/nonscript-systemd-repo/aur/aurgen.install.yaml" <<'YAML'
package:
  post_package:
    - ":"
YAML
gen_payload_case "$tmp/nonscript-systemd-repo" systemdpkg nonscript-systemd-noop-post
if run_payload_case "$tmp/nonscript-systemd-repo" "$tmp/pkg-nonscript-systemd-noop-post" nonscript-systemd-noop-post; then
    echo "systemd unit package accepted a no-op post_package"
    exit 1
fi
cat >| "$tmp/nonscript-systemd-repo/aur/aurgen.install.yaml" <<'YAML'
package:
  post_package:
    - 'install -Dm644 demo.service "$pkgdir/usr/lib/systemd/system/demo.service"'
YAML
gen_payload_case "$tmp/nonscript-systemd-repo" systemdpkg nonscript-systemd-post
if ! run_payload_case "$tmp/nonscript-systemd-repo" "$tmp/pkg-nonscript-systemd-post" nonscript-systemd-post; then
    echo "systemd unit package failed when post_package installed demo.service"
    cat "$tmp/pkg-nonscript-systemd-post.err"
    exit 1
fi
[[ -f "$tmp/pkg-nonscript-systemd-post/usr/lib/systemd/system/demo.service" ]] || {
    echo "systemd post_package did not stage demo.service"
    exit 1
}

cat >| "$tmp/nonscript-completion-repo/aur/aurgen.install.yaml" <<'YAML'
completions:
  source: completions
  destination: usr/share/zsh/site-functions
  permissions: read-only
YAML
gen_payload_case "$tmp/nonscript-completion-repo" completionpkg nonscript-completion-copy
if ! run_payload_case "$tmp/nonscript-completion-repo" "$tmp/pkg-nonscript-completion-copy" nonscript-completion-copy; then
    echo "completion package failed with matching copy rule"
    cat "$tmp/pkg-nonscript-completion-copy.err"
    exit 1
fi
[[ -f "$tmp/pkg-nonscript-completion-copy/usr/share/zsh/site-functions/_demo" ]] || {
    echo "completion copy rule did not stage _demo"
    exit 1
}

# Compiling BUILDSYS=unknown with only the placeholder steps must not build a license-only package.
compile_unknown_repo="$tmp/compile-unknown-repo"
init_nonscript_repo "$compile_unknown_repo" compunknown
printf 'int main(void) { return 0; }\n' >| "$compile_unknown_repo/main.c"
git -C "$compile_unknown_repo" add main.c LICENSE
git -C "$compile_unknown_repo" commit -q -m init
gen_payload_case "$compile_unknown_repo" compunknown compile-unknown
grep -Fq 'placeholder build steps' "$tmp/gen-compile-unknown.err" || {
    echo "compiling unknown repo did not select BUILDSYS=unknown"
    cat "$tmp/gen-compile-unknown.err"
    exit 1
}
if run_payload_case "$compile_unknown_repo" "$tmp/pkg-compile-unknown" compile-unknown; then
    echo "compiling unknown placeholder package succeeded with only its license"
    exit 1
fi
grep -Fq 'No package payload was installed' "$tmp/pkg-compile-unknown.err" || {
    echo "compiling unknown package failed without the payload message"
    cat "$tmp/pkg-compile-unknown.err"
    exit 1
}
cat >| "$compile_unknown_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  post_package:
    - 'install -Dm644 main.c "$pkgdir/usr/src/compunknown/main.c"'
YAML
gen_payload_case "$compile_unknown_repo" compunknown compile-unknown-post
if ! run_payload_case "$compile_unknown_repo" "$tmp/pkg-compile-unknown-post" compile-unknown-post; then
    echo "compiling unknown package failed although post_package installed a file"
    cat "$tmp/pkg-compile-unknown-post.err"
    exit 1
fi

# Doc/license-only repos with pattern license files, root docs, docs/, and tests/ stay exempt
# across both BUILDSYS=none (README.txt/CHANGELOG.rst) and non-compiling BUILDSYS=unknown (README).
for doc_variant in none-docs unknown-docs; do
    doc_repo="$tmp/doc-only-${doc_variant}-repo"
    mkdir -p "$doc_repo/aur" "$doc_repo/docs" "$doc_repo/tests"
    printf 'MIT License\n' >| "$doc_repo/LICENSE-MIT"
    printf 'Apache License\nVersion 2.0\n' >| "$doc_repo/LICENSE-APACHE"
    git -C "$doc_repo" init -q
    git -C "$doc_repo" config user.email "t@example.com"
    git -C "$doc_repo" config user.name "t"
    git -C "$doc_repo" config commit.gpgsign false
    git -C "$doc_repo" remote add origin "https://github.com/testuser/doconly.git"
    if [[ "$doc_variant" == none-docs ]]; then
        printf 'Plain readme\n' >| "$doc_repo/README.txt"
        printf 'Changes\n=======\n' >| "$doc_repo/CHANGELOG.rst"
        printf 'Run make install\n' >| "$doc_repo/INSTALL"
        printf 'Guide text\n' >| "$doc_repo/docs/guide.txt"
        printf 'fixture=1\n' >| "$doc_repo/tests/fixture.conf"
        git -C "$doc_repo" add LICENSE-MIT LICENSE-APACHE README.txt CHANGELOG.rst INSTALL docs/guide.txt tests/fixture.conf
    else
        printf 'Plain readme\n' >| "$doc_repo/README"
        printf 'Guide text\n' >| "$doc_repo/docs/guide"
        printf 'fixture\n' >| "$doc_repo/tests/fixture"
        git -C "$doc_repo" add LICENSE-MIT LICENSE-APACHE README docs/guide tests/fixture
    fi
    git -C "$doc_repo" commit -q -m init
    gen_payload_case "$doc_repo" doconly "doc-only-${doc_variant}"
    if [[ "$doc_variant" == none-docs ]]; then
        grep -Fq 'Detected no-build project' "$tmp/gen-doc-only-${doc_variant}.out" || {
            echo "doc-only none-docs repo did not select BUILDSYS=none"
            cat "$tmp/gen-doc-only-${doc_variant}.out"
            exit 1
        }
    else
        grep -Fq 'placeholder build steps' "$tmp/gen-doc-only-${doc_variant}.err" || {
            echo "doc-only unknown-docs repo did not select BUILDSYS=unknown"
            cat "$tmp/gen-doc-only-${doc_variant}.err"
            exit 1
        }
    fi
    if ! run_payload_case "$doc_repo" "$tmp/pkg-doc-only-${doc_variant}" "doc-only-${doc_variant}"; then
        echo "doc/license-only repo ($doc_variant) failed package()"
        cat "$tmp/pkg-doc-only-${doc_variant}.err"
        exit 1
    fi
done

# An install rule may list several targets; a target-specific variable, an assignment,
# a recipe line, a comment and define text are not rules.
(
    set -euo pipefail
    source "$ROOT/lib/project-metadata.sh"
    mk="$tmp/install-rule.mk"
    while IFS= read -r row; do
        printf '%b' "$row" >| "$mk"
        makefile_has_install_rule "$mk" || { echo "install rule not recognised: $row"; exit 1; }
    done <<'EOF'
install:\n\ttrue\n
install::\n\ttrue\n
install : all\n
install:
install uninstall check-paths:\n\ttrue\n
all install: deps\n
all\tinstall:\n
install all&: deps\n
install \\\n  uninstall:\n\ttrue\n
all \\\r\n  install: deps\r\n
$(BINS:.c=.o) install: deps\n
install: $(SRC:.c=.o)\n
install: ; DESTDIR=/x true\n
install: export X := y\ninstall: all\n
define HELP\ntext\nendef\ninstall:\n
EOF
    while IFS= read -r row; do
        printf '%b' "$row" >| "$mk"
        ! makefile_has_install_rule "$mk" || { echo "not an install rule: $row"; exit 1; }
    done <<'EOF'
all:\n\ttrue\n
install uninstall: export DESTDIR := x\n
install uninstall: X = y\n
install:: private X ?= y\n
install \\\n  uninstall: export X := y\n
install_file = a: b\n
install := x\n
install ::= x: y\n
export install := x\n
all:\n\techo \\\ninstall: x\n
all:\n\tinstall: x\n
# install:\n
# note \\\ninstall: x\n
install-man:\n
all: install\n
.PHONY: install\n
install$(SUFFIX): deps\n
$(info install: x)\n
vpath %.sh install :scripts\n
define HELP\ninstall: x\nendef\n
EOF
    ! makefile_has_install_rule "$tmp/no-such.mk" || { echo "a missing Makefile has an install rule"; exit 1; }
    # The default goal reads a continued target list as one rule too.
    printf 'all \\\n  install:\n\ttrue\n' >| "$mk"
    goal="$(makefile_default_goal "$mk")"
    [[ "$goal" == all ]] || { echo "continued target list: expected goal all, got '$goal'"; exit 1; }
) || exit 1

# package() runs make install for a multi-target install rule. Without an install rule
# the payload guard stops the package and names the missing rule.
multi_repo="$tmp/multi-target-repo"
init_nonscript_repo "$multi_repo" multipkg
printf '#!/bin/sh\necho hello\n' >| "$multi_repo/hello.sh"
chmod +x "$multi_repo/hello.sh"
printf 'install uninstall check-paths:\n\tinstall -Dm755 hello.sh "$(DESTDIR)$(PREFIX)/bin/$@"\n' >| "$multi_repo/Makefile"
git -C "$multi_repo" add hello.sh Makefile LICENSE
git -C "$multi_repo" commit -q -m init
gen_payload_case "$multi_repo" multipkg multi-target
grep -Fxq '    make install DESTDIR="$pkgdir" PREFIX=/usr' "$multi_repo/aur/PKGBUILD.0" || {
    echo "package() has no make install for a multi-target install rule"
    cat "$multi_repo/aur/PKGBUILD.0"
    exit 1
}
if ! run_payload_case "$multi_repo" "$tmp/pkg-multi-target" multi-target || [[ ! -x "$tmp/pkg-multi-target/usr/bin/install" ]]; then
    echo "package() did not stage the files of a multi-target install rule"
    cat "$tmp/pkg-multi-target.err"
    exit 1
fi
printf 'all:\n\ttrue\ninstall uninstall: export X := y\n' >| "$multi_repo/Makefile"
gen_payload_case "$multi_repo" multipkg no-install-rule
if grep -q '^    make install' "$multi_repo/aur/PKGBUILD.0"; then
    echo "a target-specific variable line was read as an install rule"
    exit 1
fi
if run_payload_case "$multi_repo" "$tmp/pkg-no-install-rule" no-install-rule; then
    echo "make package without an install rule succeeded with only its license"
    exit 1
fi
grep -Fq 'The Makefile has no install rule' "$tmp/pkg-no-install-rule.err" || {
    echo "make payload error does not name the missing install rule"
    cat "$tmp/pkg-no-install-rule.err"
    exit 1
}

# First-run defaults install FHS-mirroring lib, etc and share trees at their system paths.
# The second generation reads the configuration file the first one wrote.
fhs_repo="$tmp/fhs-repo"
init_nonscript_repo "$fhs_repo" fhspkg
mkdir -p "$fhs_repo/share/applications" "$fhs_repo/share/fhspkg" "$fhs_repo/etc/fhspkg" "$fhs_repo/lib/systemd/system"
for fhs_file in share/applications/x.desktop share/fhspkg/d.conf etc/fhspkg/x.conf lib/systemd/system/x.service; do
    printf 'x\n' >| "$fhs_repo/$fhs_file"
done
git -C "$fhs_repo" add LICENSE share etc lib
git -C "$fhs_repo" commit -q -m init
printf '%s\n' etc/fhspkg/x.conf usr/lib/systemd/system/x.service usr/share/applications/x.desktop \
    usr/share/fhspkg/d.conf usr/share/licenses/fhspkg/LICENSE >| "$tmp/fhs.want"
for fhs_run in first second; do
    gen_payload_case "$fhs_repo" fhspkg "fhs-$fhs_run"
    if [[ ! -f "$fhs_repo/aur/aurgen.install.yaml" ]]; then
        echo "generation wrote no default configuration for an FHS layout"
        exit 1
    fi
    if ! run_payload_case "$fhs_repo" "$tmp/pkg-fhs-$fhs_run" "fhs-$fhs_run"; then
        echo "package() failed for an FHS layout ($fhs_run run)"
        cat "$tmp/pkg-fhs-$fhs_run.err"
        exit 1
    fi
    find "$tmp/pkg-fhs-$fhs_run" -type f -printf '%P\n' | LC_ALL=C sort >| "$tmp/fhs.got"
    if ! diff "$tmp/fhs.want" "$tmp/fhs.got"; then
        echo "wrong package files for an FHS layout ($fhs_run run)"
        exit 1
    fi
done

# A wheel can ship the same share/ files as data files, and python -m installer refuses to
# overwrite, so copy_tree must not have written them when it runs.
wheel_repo="$tmp/fhs-wheel-repo"
init_nonscript_repo "$wheel_repo" fhswheel
mkdir -p "$wheel_repo/share/applications" "$tmp/fhs-wheel-bin"
printf 'x\n' >| "$wheel_repo/share/applications/x.desktop"
printf '[build-system]\nrequires = ["hatchling"]\nbuild-backend = "hatchling.build"\n' >| "$wheel_repo/pyproject.toml"
git -C "$wheel_repo" add LICENSE share pyproject.toml
git -C "$wheel_repo" commit -q -m init
gen_payload_case "$wheel_repo" fhswheel fhs-wheel
cat >| "$tmp/fhs-wheel-bin/python" <<'SH'
#!/bin/bash
# Stands in for python -m installer --destdir=<dir> <wheel>.
[[ "$2" == installer ]] || exit 1
dest="${3#--destdir=}/usr/share/applications/x.desktop"
[[ ! -e "$dest" ]] || { echo "FileExistsError: $dest" >&2; exit 1; }
install -Dm644 share/applications/x.desktop "$dest"
SH
chmod +x "$tmp/fhs-wheel-bin/python"
if ! (
    PATH="$tmp/fhs-wheel-bin:$PATH"
    run_payload_case "$wheel_repo" "$tmp/pkg-fhs-wheel" fhs-wheel
) || [[ ! -f "$tmp/pkg-fhs-wheel/usr/share/applications/x.desktop" ]]; then
    echo "package() failed for a wheel that ships its share/ files"
    cat "$tmp/pkg-fhs-wheel.err"
    exit 1
fi

# Without a configuration no default copy rule runs beside a build system that installs the
# project, and the first-run configuration has no active copy section. The default roots are
# still what the dependency scan reads: bin/ gives jq, scripts/ does not give curl.
inst_repo="$tmp/inst-repo"
init_nonscript_repo "$inst_repo" instpkg
mkdir -p "$inst_repo/lib" "$inst_repo/include/demo" "$inst_repo/bin" "$inst_repo/scripts"
printf 'int demo(void) { return 0; }\n' >| "$inst_repo/lib/demo.c"
printf 'int demo(void);\n' >| "$inst_repo/include/demo/demo.h"
printf '#!/bin/bash\njq -n 1\n' >| "$inst_repo/bin/demo"
printf '#!/bin/bash\ncurl https://example.org\n' >| "$inst_repo/scripts/ci.sh"
git -C "$inst_repo" add LICENSE lib include bin scripts
git -C "$inst_repo" commit -q -m init
inst_cfg="$inst_repo/aur/aurgen.install.yaml"
for build_file in CMakeLists.txt meson.build configure.ac setup.py; do
    want="depends=('bash' 'glibc' 'jq')"
    # Python and Node projects here are uncompiled ones.
    if [[ "$build_file" == setup.py ]]; then
        git -C "$inst_repo" mv lib/demo.c lib/demo.txt
        want="depends=('bash' 'jq')"
    fi
    printf '\n' >| "$inst_repo/$build_file"
    git -C "$inst_repo" add "$build_file"
    rm -f "$inst_cfg"
    gen_payload_case "$inst_repo" instpkg "inst-$build_file"
    if grep -Fq copy_tree "$inst_repo/aur/PKGBUILD.0"; then
        echo "$build_file: default copy rules run beside the project's own install"
        exit 1
    fi
    if [[ ! -f "$inst_cfg" ]] || grep -Eq '^ +source: ' "$inst_cfg"; then
        echo "$build_file: the first run wrote no configuration, or one with an active copy section"
        exit 1
    fi
    if ! grep -Fxq "$want" "$inst_repo/aur/PKGBUILD.0"; then
        echo "$build_file: the default roots were not scanned for depends"
        grep '^depends' "$inst_repo/aur/PKGBUILD.0"
        exit 1
    fi
    # The next run loads the file the first one wrote and must give the same recipe.
    cp "$inst_repo/aur/PKGBUILD.0" "$tmp/inst-first.PKGBUILD"
    gen_payload_case "$inst_repo" instpkg "inst-$build_file"
    if ! diff "$tmp/inst-first.PKGBUILD" "$inst_repo/aur/PKGBUILD.0"; then
        echo "$build_file: a second run with the generated configuration changed PKGBUILD.0"
        exit 1
    fi
    git -C "$inst_repo" rm -qf "$build_file"
done
# A section the configuration lists still copies.
printf 'cmake_minimum_required(VERSION 3.20)\n' >| "$inst_repo/CMakeLists.txt"
git -C "$inst_repo" add CMakeLists.txt
printf 'libraries:\n  source: lib\n  destination: usr/lib/$pkgname\n  permissions: read-only\n' >| "$inst_cfg"
gen_payload_case "$inst_repo" instpkg inst-configured
if [[ "$(grep '^    copy_tree "' "$inst_repo/aur/PKGBUILD.0")" != '    copy_tree "lib" "usr/lib/$pkgname" "644"' ]]; then
    echo "a configured libraries: section does not copy lib/ in a CMake project"
    exit 1
fi
git -C "$inst_repo" rm -qf CMakeLists.txt
# Rust and Go install only a binary, and npm installs no command that package.json does not
# declare, so every default rule stays.
for build_file in Cargo.toml go.mod package.json; do
    case "$build_file" in
        Cargo.toml) printf '[package]\nname = "instpkg"\nversion = "1.0.0"\n' ;;
        go.mod) printf 'module example.org/instpkg\n' ;;
        package.json) printf '{"name": "instpkg", "version": "1.0.0"}\n' ;;
    esac >| "$inst_repo/$build_file"
    git -C "$inst_repo" add "$build_file"
    rm -f "$inst_cfg"
    gen_payload_case "$inst_repo" instpkg "inst-$build_file"
    if [[ "$(grep -c '^    copy_tree "' "$inst_repo/aur/PKGBUILD.0")" != 8 ]]; then
        echo "$build_file: the default copy rules were dropped"
        exit 1
    fi
    git -C "$inst_repo" rm -qf "$build_file"
done

# npm installs the commands package.json declares and the modules they load, so package() copies
# share/ but neither bin/ nor lib/, unless the configuration lists the section.
node_bin_repo="$tmp/node-bin-repo"
init_nonscript_repo "$node_bin_repo" nodebin
mkdir -p "$node_bin_repo/bin" "$node_bin_repo/lib" "$node_bin_repo/share/man/man1"
printf '#!/usr/bin/env node\nrequire("../lib/main.js");\n' >| "$node_bin_repo/bin/cli.js"
printf 'console.log("tool");\n' >| "$node_bin_repo/lib/main.js"
printf '.TH TOOL 1\n' >| "$node_bin_repo/share/man/man1/tool.1"
printf '{"name": "nodebin", "version": "1.0.0", "bin": {"tool": "bin/cli.js"}}\n' >| "$node_bin_repo/package.json"
git -C "$node_bin_repo" add LICENSE bin lib share package.json
git -C "$node_bin_repo" commit -q -m init
# expect_node_copies LABEL SOURCES: generate, then compare which of bin, lib and share are copied.
expect_node_copies() {
    local got
    gen_payload_case "$node_bin_repo" nodebin "$1"
    got="$(sed -nE 's/^    copy_tree "(bin|lib|share)" .*/\1/p' "$node_bin_repo/aur/PKGBUILD.0" | tr '\n' ' ')"
    if [[ "$got" != "$2" ]] || ! grep -Fq 'npm install -g --prefix "$pkgdir/usr"' "$node_bin_repo/aur/PKGBUILD.0"; then
        echo "$1: expected the npm install and copies of '$2', got '$got'"
        exit 1
    fi
}
expect_node_copies node-bin "share "
# The next run loads the file the first one wrote and must give the same recipe.
cp "$node_bin_repo/aur/PKGBUILD.0" "$tmp/node-bin-first.PKGBUILD"
expect_node_copies node-bin "share "
if ! diff "$tmp/node-bin-first.PKGBUILD" "$node_bin_repo/aur/PKGBUILD.0"; then
    echo "a second run with the generated configuration changed the Node PKGBUILD.0"
    exit 1
fi
printf 'executables:\n  source: bin\n  destination: usr/bin\n  permissions: executable\n' >| "$node_bin_repo/aur/aurgen.install.yaml"
expect_node_copies node-bin-configured "bin "
rm "$node_bin_repo/aur/aurgen.install.yaml"
printf '{"name": "nodebin", "version": "1.0.0"}\n' >| "$node_bin_repo/package.json"
expect_node_copies node-no-bin "bin lib share "

