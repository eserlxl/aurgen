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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-config-import.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home"
export XDG_CONFIG_HOME="$tmp/config"
export XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
export AURGEN_LOG="$tmp/aurgen.log"
export AURGEN_ERROR_LOG="$tmp/aurgen-error.log"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
# An inherited GIT_OPTIONAL_LOCKS=0 would hide an import that rewrites an index.
unset GIT_OPTIONAL_LOCKS
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"

stub="$tmp/bin"
mkdir -p "$stub"
printf '#!/bin/bash\nexit 1\n' > "$stub/gh"
chmod +x "$stub/gh"
export PATH="$stub:$PATH"

unset AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

: > "$AURGEN_LOG"
: > "$AURGEN_ERROR_LOG"
export AURGEN_MODE=test
export DEBUG_LEVEL=0
export color_enabled=0
export LIB_INSTALL_DIR="$ROOT/lib"
# shellcheck source=../lib/colors.sh
source "$ROOT/lib/colors.sh"
init_colors
# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/config.sh
source "$ROOT/lib/config.sh"
# shellcheck source=../lib/modes/config.sh
source "$ROOT/lib/modes/config.sh"

# shellcheck disable=SC2329
emit_list() {
    local key="$1"
    shift
    local item
    printf '%s\n' "$key"
    for item in "$@"; do
        printf '%s\n' "$item"
    done
}

pkg_snapshot() {
    # shellcheck disable=SC2153 # PKG_NAME comes from load_aurgen_config
    printf 'NAME\n%s\n' "$PKG_NAME"
    printf 'DESCRIPTION\n%s\n' "$PKG_DESCRIPTION"
    # install is not compared: the fixtures replaced their hand .install with
    # install_messages, while import keeps the hand PKGBUILD's install= file name.
    printf 'CHECK\n%s\n' "$PKG_CHECK"
    printf 'SOURCE\n%s\n' "$PKG_SOURCE"
    emit_list ARCH "${PKG_ARCH[@]}"
    emit_list DEPENDS "${PKG_DEPENDS[@]}"
    emit_list OPTDEPENDS "${PKG_OPTDEPENDS[@]}"
    emit_list MAKEDEPENDS "${PKG_MAKEDEPENDS[@]}"
    emit_list CHECKDEPENDS "${PKG_CHECKDEPENDS[@]}"
    emit_list CONFLICTS "${PKG_CONFLICTS[@]}"
    emit_list PROVIDES "${PKG_PROVIDES[@]}"
    emit_list BACKUP "${PKG_BACKUP[@]}"
    emit_list INSTALL_VARS "${PKG_INSTALL_VARS[@]}"
    emit_list LICENSE "${PKG_LICENSE[@]}"
    emit_list POST_PACKAGE "${PKG_POST_PACKAGE[@]}"
}

prepare_repo() {
    local name="$1"
    local repo="$tmp/repo-$name"
    mkdir -p "$repo" || return 1
    cp -a "$ROOT/tests/fixtures/$name/." "$repo/" || return 1
    rm -f "$repo/aur/aurgen.install.yaml"
    git -C "$repo" init -q || return 1
    git -C "$repo" config user.email "t@example.com" || return 1
    git -C "$repo" config user.name "t" || return 1
    git -C "$repo" config commit.gpgsign false || return 1
    # The checkout can be a fork with a different owner and repository name.
    git -C "$repo" remote add origin "https://github.com/example/$name-fork.git" || return 1
    git -C "$repo" add -A || return 1
    git -C "$repo" commit -q -m init || return 1
    printf '%s\n' "$repo"
}

# Fail the metadata write after its first bytes reach the file.
(
    unset PROJECT_ROOT
    export AUR_DIR="$tmp/publish"
    mkdir -p "$AUR_DIR" || exit 1
    : > "$AUR_DIR/PKGBUILD" || exit 1
    _import_source_pkgbuild() { printf 's pkgname %s\n' "$(printf %s demo | base64)"; }
    # The stubbed reader never starts a sandbox; import only needs bwrap on PATH.
    mkdir -p "$tmp/publish-bin" || exit 1
    printf '#!/bin/bash\nexit 1\n' > "$tmp/publish-bin/bwrap" || exit 1
    chmod +x "$tmp/publish-bin/bwrap" || exit 1
    export PATH="$tmp/publish-bin:$PATH"
    config="$AUR_DIR/aurgen.install.yaml"
    printf '%s' '# Keep this comment without a final newline' > "$tmp/original.yaml" || exit 1
    for initial in absent existing; do
        if [[ "$initial" == existing ]]; then
            cp "$tmp/original.yaml" "$config" || exit 1
            chmod 640 "$config" || exit 1
        fi
        if (
            printf() {
                if [[ "${2:-}" == package:$'\n'* ]]; then
                    builtin printf '\npack'
                    echo 'simulated partial write' >&2
                    return 1
                fi
                # shellcheck disable=SC2059 # Forward the caller's format and arguments.
                builtin printf "$@"
            }
            mode_config import
        ) 2>|"$tmp/publish.err"; then
            echo "import succeeded after a partial write"
            exit 1
        fi
        grep -Fq 'simulated partial write' "$tmp/publish.err" || { cat "$tmp/publish.err"; exit 1; }
        if [[ "$initial" == absent ]]; then
            [[ ! -e "$config" ]] || { echo "partial import left a config"; exit 1; }
        else
            cmp "$tmp/original.yaml" "$config" || exit 1
        fi
    done

    mode_config import 2>|"$tmp/publish.err" || { cat "$tmp/publish.err"; exit 1; }
    cmp -n "$(stat -c %s "$tmp/original.yaml")" "$tmp/original.yaml" "$config" || exit 1
    grep -Fxq "  name: 'demo'" "$config" || { echo "retry lost the imported package"; exit 1; }
    [[ "$(stat -c %a "$config")" == 640 ]] || { echo "retry changed config permissions"; exit 1; }

    # An alternate init must use the same import path as the default.
    AURGEN_CONFIG_FILE="$tmp/trial.yaml" mode_config init 2>|"$tmp/init.err" || { cat "$tmp/init.err"; exit 1; }
    grep -Fxq "  name: 'demo'" "$tmp/trial.yaml" || { echo "alternate init skipped the recipe"; exit 1; }

    # The existing AUR settings must also pass validation with the imported package.
    printf '%s\n' 'aur_integration:' '  auto_push: invalid' >| "$tmp/original.yaml" || exit 1
    cp "$tmp/original.yaml" "$config" || exit 1
    if mode_config import 2>|"$tmp/publish.err"; then
        echo "import published invalid AUR settings"
        exit 1
    fi
    grep -Fq 'Invalid configuration value for auto_push' "$tmp/publish.err" || { cat "$tmp/publish.err"; exit 1; }
    cmp "$tmp/original.yaml" "$config" || exit 1

    _import_source_pkgbuild() {
        printf 's pkgname %s\na source %s\n' "$(printf %s demo-git | base64)" \
            "$(printf %s "git+https://github.com/example/demo.git#branch=$branch" | base64 -w0)"
    }
    branch=feature/next
    config_import "$AUR_DIR/PKGBUILD" "$tmp/git.yaml" || exit 1
    load_aurgen_config "$tmp/git.yaml" || exit 1
    [[ "$PKG_GIT_BRANCH" == feature/next ]] || { echo "import lost the Git branch"; exit 1; }
    branch=bad..branch
    if config_import "$AUR_DIR/PKGBUILD" "$tmp/bad.yaml" || [[ -e "$tmp/bad.yaml" ]]; then
        echo "import accepted a malformed branch"
        exit 1
    fi
) || exit 1

# A PATH that offers every host tool except bwrap.
no_bwrap_bin="$tmp/no-bwrap-bin"
mkdir -p "$no_bwrap_bin" || exit 1
IFS=: read -ra path_dirs <<< "$PATH"
for dir in "${path_dirs[@]}"; do
    for tool in "$dir"/*; do
        name="${tool##*/}"
        [[ "$name" != bwrap && -f "$tool" && -x "$tool" && ! -e "$no_bwrap_bin/$name" ]] || continue
        ln -s "$tool" "$no_bwrap_bin/$name" || exit 1
    done
done
[[ ! -e "$no_bwrap_bin/bwrap" ]] || exit 1

# Without bwrap, import names the package before any snapshot, sandbox or write.
(
    unset PROJECT_ROOT
    export AUR_DIR="$tmp/no-bwrap"
    mkdir -p "$AUR_DIR" "$tmp/no-bwrap-tmp" || exit 1
    printf '%s\n' 'pkgname=no-bwrap' > "$AUR_DIR/PKGBUILD" || exit 1
    _import_source_pkgbuild() { : > "$tmp/no-bwrap-sourced"; }
    if PATH="$no_bwrap_bin" TMPDIR="$tmp/no-bwrap-tmp" mode_config import 2>|"$tmp/no-bwrap.err"; then
        echo "import succeeded without bwrap"
        exit 1
    fi
    grep -Fq '[config] Importing a PKGBUILD needs bubblewrap (sudo pacman -S bubblewrap)' "$tmp/no-bwrap.err" ||
        { echo "missing bubblewrap requirement message"; cat "$tmp/no-bwrap.err"; exit 1; }
    [[ ! -e "$tmp/no-bwrap-sourced" ]] || { echo "import read the recipe without bwrap"; exit 1; }
    [[ ! -e "$AUR_DIR/aurgen.install.yaml" ]] || { echo "import without bwrap wrote a config"; exit 1; }
    [[ -z "$(ls -A "$tmp/no-bwrap-tmp")" ]] || { echo "import without bwrap left scratch files"; exit 1; }
) || exit 1

# The phase readers need no sandbox: a relative first cd into the source tree is the
# source-root cd, any other first cd is refused, and DESTDIR may end in one slash.
(
    # shellcheck disable=SC2034 # read by _import_root_component through dynamic scope
    pkg_name=demo
    for cd_line in 'cd "$srcdir/$pkgname-$pkgver"' 'cd "$pkgname-$pkgver"' 'cd "${pkgname}-${pkgver}/"' \
        'cd $pkgname-$pkgver' 'cd demo-1.0 || exit 1' 'cd -- "demo"'; do
        for destdir in '"$pkgdir"' '"$pkgdir/"' '${pkgdir}/'; do
            tail_out="$(_import_package_tail "$(printf 'package ()\n{\n    %s;\n    make DESTDIR=%s PREFIX=/usr install;\n    echo done\n}' "$cd_line" "$destdir")" PKGBUILD)" ||
                { echo "package() refused $cd_line with DESTDIR=$destdir"; exit 1; }
            [[ "$tail_out" == 'P echo done' ]] || { echo "package() $cd_line gave: $tail_out"; exit 1; }
        done
        prepare_out="$(_import_prepare_lines "$(printf 'prepare ()\n{\n    %s;\n    ./gen.sh;\n    cd docs\n}' "$cd_line")" PKGBUILD)" ||
            { echo "prepare() refused $cd_line"; exit 1; }
        [[ "$prepare_out" == $'./gen.sh\ncd docs' ]] || { echo "prepare() $cd_line gave: $prepare_out"; exit 1; }
        for check_line in "$cd_line;"$'\n    ./run.sh' "${cd_line%% ||*} && ./run.sh"; do
            check_out="$(_import_check_command "$(printf 'check ()\n{\n    %s\n}' "$check_line")")"
            [[ "$check_out" == ./run.sh ]] || { echo "check() $check_line gave: $check_out"; exit 1; }
        done
    done
    check_out=$(_import_check_command 'check ()
{
    cd "$srcdir/$pkgname-$pkgver/tests";
    make test;
    cd "$srcdir/$pkgname-$pkgver";
    make test
}')
    [[ "$check_out" == 'cd "tests"; make test; cd "$srcdir/$pkgname-$pkgver"; make test' ]] ||
        { echo "check() did not return to the source root: $check_out"; exit 1; }
    # Generation enters the source directory before every prepare line, for each source kind.
    if _import_prepare_lines $'prepare ()\n{\n    ./gen.sh;\n    cd "$srcdir/$pkgname-$pkgver"\n}' PKGBUILD >/dev/null 2>|"$tmp/first-cd.err"; then
        echo "prepare() accepted a command before the source-root cd"
        exit 1
    fi
    grep -Fq 'prepare() runs ./gen.sh before it enters the source tree' "$tmp/first-cd.err" ||
        { echo "missing message for a command before the source-root cd"; cat "$tmp/first-cd.err"; exit 1; }
    for cd_line in 'cd src' 'cd vendor' 'cd' 'cd ..' 'cd ../other' 'cd "$pkgname/src"' 'cd /tmp' 'cd "$pkgdir"'; do
        for phase in package prepare; do
            reader=_import_package_tail
            [[ "$phase" == prepare ]] && reader=_import_prepare_lines
            if "$reader" "$(printf '%s ()\n{\n    %s;\n    make install\n}' "$phase" "$cd_line")" PKGBUILD >/dev/null 2>|"$tmp/first-cd.err"; then
                echo "$phase() accepted a first $cd_line"
                exit 1
            fi
            grep -Fxq "[config] Cannot import PKGBUILD: $phase() changes directory with $cd_line" "$tmp/first-cd.err" ||
                { echo "missing $phase() message for $cd_line"; cat "$tmp/first-cd.err"; exit 1; }
        done
    done
    # After another cd the same relative words name a subdirectory, not the source root.
    for reader in _import_package_tail _import_prepare_lines; do
        if "$reader" $'phase ()\n{\n    cd "$pkgname-$pkgver";\n    cd "$pkgname";\n    make install\n}' PKGBUILD >/dev/null 2>|"$tmp/first-cd.err"; then
            echo "$reader dropped a second relative cd as the source root"
            exit 1
        fi
        grep -Fq 'changes directory with cd "$pkgname"' "$tmp/first-cd.err" || { echo "missing second cd message"; cat "$tmp/first-cd.err"; exit 1; }
    done
    for destdir in '"$pkgdir/stage"' '"$pkgdir//"' "'\$pkgdir/'" '/'; do
        if _import_package_tail "$(printf 'package ()\n{\n    make DESTDIR=%s install\n}' "$destdir")" PKGBUILD >/dev/null 2>&1; then
            echo "package() accepted DESTDIR=$destdir"
            exit 1
        fi
    done
) || exit 1

# Source classification reads expanded entries, so it needs no sandbox.
(
    # shellcheck disable=SC2034 # _import_source_kind reads these variables
    pkgbuild=PKGBUILD pkg_name=imp pkg_ver=1.0.0 archive_repo=imp
    # shellcheck disable=SC2034
    pkg_url=https://github.com/someone/imp default_gh_url=https://github.com/someone/imp
    # shellcheck disable=SC2034
    classify() {
        sources=("$@")
        source_keys=("${@/*/source}")
        message="$(_import_source_kind 2>&1)"
    }
    tarball=imp-1.0.0.tar.gz
    asset="$pkg_url/releases/download/v1.0.0/$tarball"
    for row in "archive $tarball::$pkg_url/archive/v1.0.0.tar.gz" "archive $pkg_url/archive/v1.0.0.tar.gz" \
        "archive $tarball::$pkg_url/archive/1.0.0.tar.gz" "archive 1.0.0.tar.gz::$pkg_url/archive/1.0.0.tar.gz" \
        "archive $tarball::$pkg_url/archive/refs/tags/v1.0.0.tar.gz" "archive $pkg_url/archive/refs/tags/1.0.0.tar.gz" \
        "signed-tag imp::git+$pkg_url.git#tag=v1.0.0?signed" "release $asset $asset.sig" "release $asset $asset.asc"; do
        read -ra words <<< "$row"
        if ! classify "${words[@]:1}" || [[ "$message" != "${words[0]}" ]]; then
            echo "wrong source kind for $row: $message"
            exit 1
        fi
    done
    # Another repository, version or file name is no tag archive of this package. With no
    # upstream source at all, the message names the entry and claims no package.source value.
    for bad_source in https://github.com/someone/vendor/archive/v1.0.0.tar.gz "$pkg_url/archive/v2.0.0.tar.gz" \
        "other.tar.gz::$pkg_url/archive/v1.0.0.tar.gz" https://example.invalid/other.zip; do
        if classify "$bad_source"; then
            echo "accepted the source $bad_source as $message"
            exit 1
        fi
        if [[ "$message" != *"source entry $bad_source is not a recognized upstream source"* ||
            "$message" != *"Import accepts $pkg_url/archive/refs/tags/[v]1.0.0.tar.gz"* || "$message" == *package.source=* ]]; then
            echo "wrong message for the source $bad_source: $message"
            exit 1
        fi
    done
    # Beside a recognized upstream source, the other entry is still the one refused.
    if classify fix.patch "$pkg_url/archive/v1.0.0.tar.gz" ||
        [[ "$message" != '[config] Cannot import PKGBUILD: package.source=archive cannot regenerate source entry fix.patch' ]]; then
        echo "wrong message for an extra source beside a tag archive: $message"
        exit 1
    fi
) || exit 1

# Every row below reads a recipe in the real bubblewrap sandbox.
if ! fixture_bwrap_works; then
    echo "SKIP: real PKGBUILD import checks need bubblewrap (bwrap)"
    exit 0
fi

# A recipe can read project inputs and compute metadata in its private home.
isolated_repo="$tmp/isolated project"
mkdir -p "$isolated_repo/aur/src" || exit 1
ln -s aur/src "$isolated_repo/src" || exit 1
printf '%s\n' 'isolated metadata' > "$isolated_repo/description" || exit 1
readlink /proc/self/ns/net > "$isolated_repo/caller-netns" || exit 1
: > "$HOME/maintainer-file" || exit 1
ln -s "$HOME/maintainer-file" "$isolated_repo/maintainer-file" || exit 1
cat > "$isolated_repo/aur/PKGBUILD" <<'EOF'
pkgname=isolated
cat ../description > "$HOME/import-description"
pkgdesc=$(<"$HOME/import-description")
[[ ! -w ../description ]] || { echo "project input is writable" >&2; exit 1; }
[[ ! -e ../maintainer-file ]] || { echo "caller home file is visible" >&2; exit 1; }
netns=$(readlink /proc/self/ns/net)
[[ "$netns" != "$(<../caller-netns)" ]] || { echo "recipe shares the caller's network namespace" >&2; exit 1; }
EOF
if ! (
    export PROJECT_ROOT="$isolated_repo" AUR_DIR="$isolated_repo/aur"
    cd "$AUR_DIR" || exit 1
    # The parent of the src symlink's target contains the selected recipe.
    mode_config import ../src/../PKGBUILD
) >"$tmp/isolated.out" 2>"$tmp/isolated.err"; then
    echo "could not import metadata with isolated project, home and network access"
    cat "$tmp/isolated.err"
    exit 1
fi
[[ ! -e "$HOME/import-description" ]] || { echo "import wrote to the caller's home"; exit 1; }
grep -Fxq "  description: 'isolated metadata'" "$isolated_repo/aur/aurgen.install.yaml" || { echo "lost metadata computed in the sandbox"; exit 1; }

# A recipe can describe the selected checkout with Git, also from a linked worktree whose
# gitdir lies outside the project, but sees no other part of the repository.
meta_git() {
    git -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false -c protocol.file.allow=always "$@"
}
# Usage: write_meta_recipe <checkout> <branch> <hidden branch> <file> <staged> <describe> <submodule head>
write_meta_recipe() {
    mkdir -p "$1/aur" || return 1
    {
        printf 'branch=%q hidden=%q file=%q staged=%q describe=%q sub_head=%q\n' "${@:2}"
        cat <<'EOF'
pkgname=gitmeta
pkgdesc="rev $(git rev-parse --short HEAD)"
gitdir=$(git rev-parse --absolute-git-dir)
[[ "$(git symbolic-ref HEAD)" == "refs/heads/$branch" ]] || { echo "lost the attached branch" >&2; exit 1; }
[[ "$(git describe --tags)" == "$describe" ]] || { echo "git describe differs" >&2; exit 1; }
[[ "$(git rev-list --count HEAD)" == 2 ]] || { echo "git rev-list differs" >&2; exit 1; }
git ls-tree --full-tree --name-only HEAD | grep -Fx "$file" >/dev/null || { echo "git ls-tree lost $file" >&2; exit 1; }
[[ "$(git diff --cached --name-only)" == "$staged" ]] || { echo "lost the staged entries" >&2; exit 1; }
[[ "$(git config --get remote.origin.url)" == https://github.com/example/meta.git ]] || { echo "origin URL differs" >&2; exit 1; }
[[ -z "$sub_head" || "$(git -C ../mod rev-parse HEAD)" == "$sub_head" ]] || { echo "lost the submodule" >&2; exit 1; }
! git rev-parse -q --verify "refs/heads/$hidden" >/dev/null || { echo "another branch is visible" >&2; exit 1; }
[[ -z "$(git config --get aurgen.secret)" ]] || { echo "the repository config is visible" >&2; exit 1; }
[[ -z "$(git config --get aurgen.home)" ]] || { echo "the caller's Git config is visible" >&2; exit 1; }
[[ "$(git worktree list --porcelain | grep -c '^worktree ')" == 1 ]] || { echo "sibling worktrees are visible" >&2; exit 1; }
[[ ! -e "$gitdir/hooks" && ! -e "$gitdir/logs" && ! -e "$gitdir/FETCH_HEAD" ]] || { echo "repository state is visible" >&2; exit 1; }
! git tag probe 2>/dev/null || { echo "the repository is writable" >&2; exit 1; }
! touch ../probe 2>/dev/null || { echo "the checkout is writable" >&2; exit 1; }
EOF
    } >| "$1/aur/PKGBUILD"
}
meta="$tmp/git-meta"
meta_main="$meta/main"
meta_linked="$meta/linked"
mkdir -p "$meta" || exit 1
printf '[aurgen]\n\thome = leak\n' > "$HOME/.gitconfig" || exit 1
{
    meta_git init -q -b main "$meta/sub" &&
        printf 'sub\n' > "$meta/sub/s" && meta_git -C "$meta/sub" add s && meta_git -C "$meta/sub" commit -q -m sub &&
        meta_git init -q -b main "$meta_main" &&
        printf 'a\n' > "$meta_main/a" && meta_git -C "$meta_main" add a && meta_git -C "$meta_main" commit -q -m A &&
        meta_git -C "$meta_main" tag v1 &&
        meta_git -C "$meta_main" worktree add -q -b linked "$meta_linked" v1 &&
        meta_git -C "$meta_main" submodule add -q "$meta/sub" mod &&
        printf 'b\n' > "$meta_main/b" && meta_git -C "$meta_main" add b && meta_git -C "$meta_main" commit -q -m B &&
        meta_git -C "$meta_main" branch other &&
        meta_git -C "$meta_main" config core.abbrev 12 &&
        meta_git -C "$meta_main" config aurgen.secret hush &&
        meta_git -C "$meta_main" remote add origin https://user:token@github.com/example/meta.git &&
        : > "$meta_main/.git/FETCH_HEAD" && : > "$meta_main/.git/hooks/probe" &&
        printf 'w\n' > "$meta_linked/w" && meta_git -C "$meta_linked" add w && meta_git -C "$meta_linked" commit -q -m W &&
        printf 'staged\n' > "$meta_linked/staged" && meta_git -C "$meta_linked" add staged
} || { echo "could not set up the Git metadata checkouts"; exit 1; }
write_meta_recipe "$meta_main" main linked b "" "v1-1-g$(git -C "$meta_main" rev-parse --short=12 HEAD)" \
    "$(git -C "$meta/sub" rev-parse HEAD)" || exit 1
write_meta_recipe "$meta_linked" linked main w staged "v1-1-g$(git -C "$meta_linked" rev-parse --short=12 HEAD)" "" || exit 1
[[ "$(git -C "$meta_main" rev-parse HEAD)" != "$(git -C "$meta_linked" rev-parse HEAD)" ]] || exit 1
for checkout in "$meta_main" "$meta_linked"; do
    if ! (
        export PROJECT_ROOT="$checkout" AUR_DIR="$checkout/aur"
        cd "$AUR_DIR" || exit 1
        set -o noclobber
        mode_config import
    ) >|"$tmp/meta.out" 2>|"$tmp/meta.err"; then
        echo "could not import Git metadata from the ${checkout##*/} checkout"
        cat "$tmp/meta.err"
        exit 1
    fi
    expected="rev $(git -C "$checkout" rev-parse --short HEAD)"
    grep -Fxq "  description: '$expected'" "$checkout/aur/aurgen.install.yaml" ||
        { echo "imported the wrong revision from the ${checkout##*/} checkout"; cat "$checkout/aur/aurgen.install.yaml"; exit 1; }
done
[[ ! -e "$meta_main/probe" && ! -e "$meta_linked/probe" ]] || { echo "the recipe wrote to the checkout"; exit 1; }
[[ -z "$(git -C "$meta_main" tag -l probe)" ]] || { echo "the recipe wrote to the repository"; exit 1; }
rm -f "$HOME/.gitconfig"

# The sandbox sees a snapshot of the tracked files only. Its index keeps the
# staged entries and reports the checkout's dirty state, also when a filter or
# core.filemode=false makes a clean file differ from its blob.
snap_repo="$tmp/snap-repo"
snap_scratch="$tmp/snap-scratch"
{
    meta_git init -q -b main "$tmp/snap-sub" &&
        printf 'sub\n' > "$tmp/snap-sub/s" && meta_git -C "$tmp/snap-sub" add s && meta_git -C "$tmp/snap-sub" commit -q -m sub &&
        meta_git init -q -b main "$snap_repo" &&
        printf 'a\nb\n' > "$snap_repo/crlf" && printf 'x\n' > "$snap_repo/exe" && chmod +x "$snap_repo/exe" &&
        printf 'plain\n' > "$snap_repo/plain" && printf 'ignored\n' > "$snap_repo/.gitignore" &&
        meta_git -C "$snap_repo" add -A && meta_git -C "$snap_repo" commit -q -m A && meta_git -C "$snap_repo" tag v1 &&
        meta_git -C "$snap_repo" submodule add -q "$tmp/snap-sub" mod && meta_git -C "$snap_repo" commit -q -m sub &&
        meta_git -C "$snap_repo" config core.autocrlf true && meta_git -C "$snap_repo" config core.filemode false &&
        rm "$snap_repo/crlf" && meta_git -C "$snap_repo" checkout -q -- crlf && cmp -s "$snap_repo/crlf" <(printf 'a\r\nb\r\n') &&
        chmod -x "$snap_repo/exe" && printf 'token\n' > "$snap_repo/private" && printf 'token\n' > "$snap_repo/ignored"
} || { echo "could not set up the snapshot checkout"; exit 1; }
# Build the snapshot and its Git views in $snap_scratch. bwrap would bind the
# submodule's gitfile over this mount point; write it here.
snapshot_view() {
    rm -rf "$snap_scratch" && mkdir -p "$snap_scratch" || return 1
    # shellcheck disable=SC2034 # _import_git_view appends to both
    safe_dirs=() git_mounts=()
    _import_tracked_snapshot "$snap_repo" "$snap_scratch/tree" &&
        _import_git_view "$snap_repo" "$snap_scratch" "$snap_scratch/tree" &&
        [[ -f "$snap_scratch/gitfile-1" && ! -s "$snap_scratch/tree/mod/.git" ]] &&
        printf 'gitdir: %s\n' "$snap_scratch/git-1" >| "$snap_scratch/tree/mod/.git"
}
snap_git() {
    git --git-dir="$snap_scratch/git-0" --work-tree="$snap_scratch/tree" "$@"
}
snapshot_view || { echo "could not build the tracked snapshot"; exit 1; }
for item in crlf exe plain .gitignore mod/s; do
    [[ -f "$snap_scratch/tree/$item" ]] || { echo "the snapshot lost the tracked file $item"; exit 1; }
done
[[ ! -e "$snap_scratch/tree/private" && ! -e "$snap_scratch/tree/ignored" ]] || { echo "the snapshot holds untracked files"; exit 1; }
[[ "$(snap_git config --get core.filemode)" == false ]] || { echo "the snapshot lost core.filemode"; exit 1; }
[[ "$(snap_git describe --tags --dirty)" == "$(git -C "$snap_repo" describe --tags --dirty)" ]] &&
    [[ "$(snap_git describe --tags --dirty)" != *-dirty ]] ||
    { echo "a clean checkout looks dirty in the snapshot"; snap_git status --short; exit 1; }
[[ -z "$(snap_git diff-index --name-only HEAD)" && -z "$(snap_git status --porcelain --ignore-submodules)" ]] ||
    { echo "the snapshot index reports clean files as changed"; snap_git status --short; exit 1; }
# A checkout file whose stat changed but whose content did not (a moved mtime
# or ctime, as the snapshot's own hard link makes) is still clean.
touch -d '2001-02-03 04:05:06' "$snap_repo/crlf" || exit 1
snapshot_view || { echo "could not rebuild the touched snapshot"; exit 1; }
[[ "$(snap_git describe --tags --dirty)" != *-dirty && -z "$(snap_git status --porcelain --ignore-submodules)" ]] ||
    { echo "a file the checkout only touched looks dirty in the snapshot"; snap_git status --short; exit 1; }
printf 'edit\n' >> "$snap_repo/plain" && printf 'staged\n' > "$snap_repo/staged" && meta_git -C "$snap_repo" add staged || exit 1
snapshot_view || { echo "could not rebuild the tracked snapshot"; exit 1; }
[[ "$(snap_git describe --tags --dirty)" == *-dirty ]] || { echo "the snapshot hid a changed file"; exit 1; }
[[ "$(snap_git diff --cached --name-only)" == staged && "$(snap_git diff --name-only)" == plain ]] ||
    { echo "the snapshot index lost the checkout's changes"; snap_git status --short; exit 1; }
index_state() {
    printf '%s %s' "$(stat -c '%s %Y %Z' "$1")" "$(sha256sum < "$1")"
}
# The dirty check never writes a real index: a stat-only change it refreshes
# away leaves the checkout's index as it was, and the git status it runs in a
# populated submodule whose HEAD matches its gitlink leaves that submodule's
# index as it was, though a file in it is stale (the snapshot's hard links
# move every ctime; a touched mtime makes that reliable within one second).
# An unreadable diff.orderFile keeps the view.
{
    meta_git -C "$snap_repo" config diff.orderFile "$tmp/missing-order-file" &&
        touch -d '2002-03-04 05:06:07' "$snap_repo/crlf" "$snap_repo/mod/s" &&
        [[ "$(git -C "$snap_repo/mod" rev-parse HEAD)" == "$(git -C "$snap_repo" rev-parse :mod)" ]] &&
        index_before="$(index_state "$snap_repo/.git/index")" &&
        sub_index_before="$(index_state "$snap_repo/.git/modules/mod/index")"
} || { echo "could not set up the diff settings checkout"; exit 1; }
snapshot_view || { echo "a bad diff.orderFile dropped the Git view"; exit 1; }
[[ "$(snap_git diff-files --name-only | sort | tr '\n' ' ')" == "plain " ]] ||
    { echo "the snapshot lost the checkout's changes under diff.orderFile"; snap_git diff-files --name-only; exit 1; }
[[ "$(index_state "$snap_repo/.git/index")" == "$index_before" ]] ||
    { echo "the dirty check wrote the checkout's index"; exit 1; }
[[ "$(index_state "$snap_repo/.git/modules/mod/index")" == "$sub_index_before" ]] ||
    { echo "the dirty check wrote the submodule's index"; exit 1; }
[[ -z "$(find "$snap_scratch" -maxdepth 1 -name 'index-*')" ]] || { echo "the dirty check left its index copy"; exit 1; }
# diff.ignoreSubmodules cannot hide a dirty path from the check either: a
# submodule removed from the checkout stays deleted in the snapshot under
# diff.ignoreSubmodules=all, instead of being marked assume-unchanged there.
{
    meta_git -C "$snap_repo" config diff.ignoreSubmodules all &&
        mv "$snap_repo/mod" "$tmp/snap-mod-away" &&
        rm -rf "$snap_scratch" && mkdir -p "$snap_scratch"
} || { echo "could not set up the removed submodule checkout"; exit 1; }
# shellcheck disable=SC2034 # _import_git_view appends to both
safe_dirs=() git_mounts=()
if ! _import_tracked_snapshot "$snap_repo" "$snap_scratch/tree" ||
    ! _import_git_view "$snap_repo" "$snap_scratch" "$snap_scratch/tree"; then
    echo "a removed submodule dropped the Git view"
    exit 1
fi
[[ ! -e "$snap_scratch/tree/mod" && "$(snap_git ls-files -v -- mod)" == "H mod" &&
    "$(snap_git diff-files --name-only | sort | tr '\n' ' ')" == "mod plain " ]] ||
    { echo "diff.ignoreSubmodules hid a removed submodule from the snapshot"; snap_git ls-files -v; exit 1; }
{
    mv "$tmp/snap-mod-away" "$snap_repo/mod" && meta_git -C "$snap_repo" config --unset diff.ignoreSubmodules
} || { echo "could not restore the removed submodule"; exit 1; }

# The sandbox reads only objects that HEAD, the tags and the index reach: one
# that exists only on another branch, in a stash or nowhere stays unreadable.
# The private store is built without writing into the checkout's objects, also
# for a shallow clone, for a clone that borrows objects through alternates and
# with the scratch on another filesystem. Each row imports into a fresh project.
hide_repo="$tmp/hide-repo"
{
    meta_git init -q -b main "$hide_repo" &&
        printf 'a\n' > "$hide_repo/a" && meta_git -C "$hide_repo" add a && meta_git -C "$hide_repo" commit -q -m A &&
        meta_git -C "$hide_repo" tag -a -m one v1 &&
        printf 'b\n' > "$hide_repo/b" && meta_git -C "$hide_repo" add b && meta_git -C "$hide_repo" commit -q -m B &&
        meta_git -C "$hide_repo" switch -q -c other &&
        printf 'other secret\n' > "$hide_repo/o" && meta_git -C "$hide_repo" add o && meta_git -C "$hide_repo" commit -q -m O &&
        meta_git -C "$hide_repo" switch -q main &&
        printf 'stash secret\n' > "$hide_repo/a" && meta_git -C "$hide_repo" stash -q &&
        printf 'staged\n' > "$hide_repo/s" && meta_git -C "$hide_repo" add s &&
        hidden=("$(git -C "$hide_repo" rev-parse other)" "$(git -C "$hide_repo" rev-parse other:o)"
            "$(git -C "$hide_repo" rev-parse 'stash@{0}')" "$(git -C "$hide_repo" rev-parse 'stash@{0}:a')"
            "$(printf 'loose secret\n' | git -C "$hide_repo" hash-object -w --stdin)") &&
        meta_git clone -q --depth 1 "file://$hide_repo" "$tmp/hide-shallow" &&
        meta_git clone -q --shared "$hide_repo" "$tmp/hide-shared" &&
        [[ "$(git -C "$tmp/hide-shallow" rev-parse --is-shallow-repository)" == true &&
            -s "$tmp/hide-shared/.git/objects/info/alternates" ]]
} || { echo "could not set up the hidden-object checkouts"; exit 1; }
# A directory on another filesystem than the checkouts, where one is writable.
hide_xdev=""
for base in /dev/shm "${XDG_RUNTIME_DIR:-}" /var/tmp; do
    [[ -n "$base" && -d "$base" && -w "$base" && "$(stat -c %d "$base")" != "$(stat -c %d "$tmp")" ]] || continue
    hide_xdev="$(mktemp -d "$base/aurgen-config-import.XXXXXX")" && break
    hide_xdev=""
done
trap 'rm -rf "$tmp" ${hide_xdev:+"$hide_xdev"}' EXIT
# Usage: import_frozen <checkout> <TMPDIR or ""> <objects directory>...
# Imports with the objects directories read-only and fails when one changed.
import_frozen() {
    local checkout="$1" tmpdir="$2" before after status=0
    shift 2
    before="$(find "$@" -printf '%p %s\n' | LC_ALL=C sort)" || return 1
    find "$@" -type d -exec chmod a-w {} + || return 1
    (
        export PROJECT_ROOT="$checkout" AUR_DIR="$checkout/aur"
        [[ -z "$tmpdir" ]] || export TMPDIR="$tmpdir"
        cd "$AUR_DIR" || exit 1
        mode_config import
    ) >"$tmp/hide.out" 2>"$tmp/hide.err" || status=$?
    find "$@" -type d -exec chmod u+w {} + || return 1
    after="$(find "$@" -printf '%p %s\n' | LC_ALL=C sort)" || return 1
    [[ "$before" == "$after" ]] || { echo "the import wrote into the checkout's objects" >> "$tmp/hide.err"; return 1; }
    return "$status"
}
for row in "hide-repo||$hide_repo" "hide-shallow||" "hide-shared|$hide_xdev|$hide_repo"; do
    IFS='|' read -r name tmpdir extra <<< "$row"
    checkout="$tmp/$name"
    mkdir -p "$checkout/aur" || exit 1
    {
        printf 'hidden=%q\n' "${hidden[*]}"
        cat <<'EOF'
pkgname=hide
pkgdesc="$(git rev-parse HEAD) $(git describe --tags --always) $(git log --format=%s | tr '\n' ,) $(git -C .. ls-files | tr '\n' ,)"
git cat-file --batch-all-objects --batch-check='%(objectname)' > "$HOME/objects" || { echo "cannot list the objects" >&2; exit 1; }
for sha in $hidden; do
    ! git cat-file -e "$sha" 2>/dev/null || { echo "hidden object $sha is readable" >&2; exit 1; }
    ! grep -Fqx "$sha" "$HOME/objects" || { echo "hidden object $sha is listed" >&2; exit 1; }
done
EOF
    } >| "$checkout/aur/PKGBUILD" || exit 1
    git -C "$checkout" cat-file -e "${hidden[1]}" 2>/dev/null || [[ "$name" == hide-shallow ]] ||
        { echo "the $name checkout cannot read the object it must hide"; exit 1; }
    if ! import_frozen "$checkout" "$tmpdir" "$checkout/.git/objects" ${extra:+"$extra/.git/objects"}; then
        echo "could not import from the $name checkout without its hidden objects"
        cat "$tmp/hide.err"
        exit 1
    fi
    expected="$(git -C "$checkout" rev-parse HEAD) $(git -C "$checkout" describe --tags --always)"
    expected+=" $(git -C "$checkout" log --format=%s | tr '\n' ,) $(git -C "$checkout" ls-files | tr '\n' ,)"
    grep -Fxq "  description: '$expected'" "$checkout/aur/aurgen.install.yaml" ||
        { echo "the $name checkout's Git metadata differs in the sandbox"; cat "$checkout/aur/aurgen.install.yaml"; exit 1; }
done

# With the scratch on another filesystem, the snapshot still lies on the
# checkout's, under the XDG cache when that shares it, else in the Git
# directory: the sandbox sees the checkout's own inodes, and the import leaves
# no snapshot behind. A scratch beside the checkout keeps the links as before.
# The Git view's pack follows the snapshot onto the checkout's filesystem, and
# a failed pack step names itself instead of dropping the view silently.
link_repo="$tmp/link-repo"
git_stub="$tmp/git-stub"
mkdir -p "$git_stub" || exit 1
cat > "$git_stub/git" <<'EOF'
#!/bin/bash
dir=""
for arg; do
    case "$arg" in
        --git-dir=*) dir="${arg#--git-dir=}" ;;
        pack-objects)
            if [[ -n "${AURGEN_TEST_PACK_OBJECTS_FAIL:-}" ]]; then
                cat > /dev/null
                echo "fatal: simulated: pack-objects died" >&2
                exit 128
            fi
            ;;
        index-pack)
            [[ -n "$dir" ]] || continue
            printf '%s %s\n' "$(stat -c %d -- "$dir/objects")" "$dir" >> "$AURGEN_TEST_PACK_LOG"
            if [[ -n "${AURGEN_TEST_PACK_FAIL:-}" ]]; then
                cat > /dev/null
                echo "fatal: simulated: No space left on device" >&2
                exit 128
            fi
            ;;
    esac
done
exec "$AURGEN_TEST_REAL_GIT" "$@"
EOF
chmod +x "$git_stub/git" || exit 1
AURGEN_TEST_REAL_GIT="$(command -v git)" || exit 1
export AURGEN_TEST_REAL_GIT AURGEN_TEST_PACK_LOG="$tmp/pack.log"
{
    meta_git init -q -b main "$link_repo" && mkdir -p "$link_repo/aur" && printf 'top\n' > "$link_repo/top" &&
        printf 'pkgname=link\npkgdesc="inode $(stat -c %%i ../top)"\n' > "$link_repo/aur/PKGBUILD" &&
        meta_git -C "$link_repo" add -A && meta_git -C "$link_repo" commit -q -m A
} || { echo "could not set up the hard-link checkout"; exit 1; }
# A cache directory that is a symlink to another filesystem counts as that
# filesystem: the snapshot goes to the Git directory, not through the link.
# So does a cache directory on the checkout's filesystem whose aurgen entry
# links to another: the new snapshot directory is checked once it is made.
link_gitdir="$(realpath "$link_repo")/.git/aurgen-import-snapshot."
link_rows=("same||$XDG_CACHE_HOME|")
if [[ -n "$hide_xdev" ]]; then
    mkdir -p "$hide_xdev/cache-target" "$hide_xdev/aurgen-target" "$tmp/cache-inner" &&
        ln -s "$hide_xdev/cache-target" "$tmp/cache-link" &&
        ln -s "$hide_xdev/aurgen-target" "$tmp/cache-inner/aurgen" || exit 1
    link_rows+=("cache|$hide_xdev/tmp|$XDG_CACHE_HOME|$XDG_CACHE_HOME/aurgen/import-snapshot."
        "gitdir|$hide_xdev/tmp|$hide_xdev/cache|$link_gitdir" "symlinked cache|$hide_xdev/tmp|$tmp/cache-link|$link_gitdir"
        "symlinked cache entry|$hide_xdev/tmp|$tmp/cache-inner|$link_gitdir")
else
    echo "skipping the cross-filesystem snapshot rows: no writable directory on another filesystem"
fi
for row in "${link_rows[@]}"; do
    IFS='|' read -r name tmpdir cache where <<< "$row"
    mkdir -p "$cache" ${tmpdir:+"$tmpdir"} && rm -f "$link_repo/aur/aurgen.install.yaml" "$AURGEN_TEST_PACK_LOG" || exit 1
    if ! (
        export PROJECT_ROOT="$link_repo" AUR_DIR="$link_repo/aur" XDG_CACHE_HOME="$cache" PATH="$git_stub:$PATH"
        [[ -z "$tmpdir" ]] || export TMPDIR="$tmpdir"
        cd "$AUR_DIR" && mode_config import
    ) >"$tmp/link.out" 2>"$tmp/link.err"; then
        echo "could not import with the $name snapshot"; cat "$tmp/link.err"; exit 1
    fi
    read -r pack_dev pack_dir < "$AURGEN_TEST_PACK_LOG" ||
        { echo "the $name import built no Git view pack"; cat "$tmp/link.err"; exit 1; }
    [[ "$pack_dev" == "$(stat -c %d "$link_repo")" ]] ||
        { echo "the $name import wrote the Git view pack off the checkout's filesystem: $pack_dir"; exit 1; }
    [[ -z "$where" || "$pack_dir" == "$where"* ]] ||
        { echo "the $name import put its snapshot in $pack_dir, not under $where"; exit 1; }
    [[ ! -e "$pack_dir" ]] || { echo "the $name import left its Git view behind: $pack_dir"; exit 1; }
    grep -Fxq "  description: 'inode $(stat -c %i "$link_repo/top")'" "$link_repo/aur/aurgen.install.yaml" ||
        { echo "the $name snapshot copied a file it could hard-link"; cat "$link_repo/aur/aurgen.install.yaml"; exit 1; }
    left="$(find -H "$cache" ${tmpdir:+"$tmpdir"} -mindepth 1 ! -path "$cache/aurgen"; find "$link_repo/.git" -maxdepth 1 -name 'aurgen-*')"
    [[ -z "$left" ]] || { echo "the $name import left its snapshot behind:"; printf '%s\n' "$left"; exit 1; }
done
if [[ -n "$hide_xdev" ]]; then
    left="$(find "$hide_xdev/aurgen-target" -mindepth 1)"
    [[ -z "$left" ]] || { echo "the import left a snapshot made through a cache link:"; printf '%s\n' "$left"; exit 1; }
fi
# A snapshot an import killed before its trap ran (SIGKILL, OOM, power loss)
# left in either place is swept by the next import once it is a day old, even
# when that import needs no snapshot directory; a fresh one may belong to a
# running import and stays, and a symlink is never followed.
sweep_cache="$XDG_CACHE_HOME/aurgen" sweep_git="$link_repo/.git"
{
    mkdir -p "$sweep_cache/import-snapshot.stale/tree" "$sweep_cache/import-snapshot.fresh" \
        "$sweep_git/aurgen-import-snapshot.stale/tree" "$sweep_git/aurgen-import-snapshot.fresh" "$tmp/sweep-target" &&
        printf 'stale\n' > "$sweep_cache/import-snapshot.stale/tree/top" &&
        printf 'stale\n' > "$sweep_git/aurgen-import-snapshot.stale/tree/top" &&
        printf 'keep\n' > "$tmp/sweep-target/top" &&
        ln -s "$tmp/sweep-target" "$sweep_cache/import-snapshot.link" &&
        touch -h -d '2 days ago' "$sweep_cache/import-snapshot.stale" "$sweep_git/aurgen-import-snapshot.stale" \
            "$sweep_cache/import-snapshot.link" "$tmp/sweep-target"
} || { echo "could not set up the stale snapshots"; exit 1; }
rm -f "$link_repo/aur/aurgen.install.yaml" || exit 1
if ! (
    export PROJECT_ROOT="$link_repo" AUR_DIR="$link_repo/aur"
    cd "$AUR_DIR" && mode_config import
) >"$tmp/link.out" 2>"$tmp/link.err"; then
    echo "could not import beside the stale snapshots"; cat "$tmp/link.err"; exit 1
fi
[[ ! -e "$sweep_cache/import-snapshot.stale" && ! -e "$sweep_git/aurgen-import-snapshot.stale" ]] ||
    { echo "the import kept a snapshot older than a day"; exit 1; }
[[ -d "$sweep_cache/import-snapshot.fresh" && -d "$sweep_git/aurgen-import-snapshot.fresh" ]] ||
    { echo "the import removed a fresh snapshot"; exit 1; }
[[ -L "$sweep_cache/import-snapshot.link" && "$(< "$tmp/sweep-target/top")" == keep ]] ||
    { echo "the snapshot sweep followed or removed a symlink"; exit 1; }
rm -rf "$sweep_cache/import-snapshot.fresh" "$sweep_git/aurgen-import-snapshot.fresh" "$sweep_cache/import-snapshot.link" || exit 1
rm -f "$link_repo/aur/aurgen.install.yaml" "$AURGEN_TEST_PACK_LOG" || exit 1
if ! (
    export PROJECT_ROOT="$link_repo" AUR_DIR="$link_repo/aur" PATH="$git_stub:$PATH" AURGEN_TEST_PACK_FAIL=1
    cd "$AUR_DIR" && mode_config import
) >"$tmp/link.out" 2>"$tmp/link.err"; then
    echo "a failed Git view pack stopped an import that needs no Git"; cat "$tmp/link.err"; exit 1
fi
[[ -s "$AURGEN_TEST_PACK_LOG" ]] || { echo "the forced pack failure never ran"; exit 1; }
if ! grep -Fq "[config] The pack step of the Git view for $(realpath "$link_repo") failed (index-pack)" "$tmp/link.err" ||
    ! grep -Fq 'simulated: No space left on device' "$tmp/link.err"; then
    echo "a failed Git view pack was dropped silently"; cat "$tmp/link.err"; exit 1
fi
# A pack-objects that dies leaves index-pack a truncated stream: the failure
# names pack-objects, not the index-pack that fails after it.
rm -f "$link_repo/aur/aurgen.install.yaml" "$AURGEN_TEST_PACK_LOG" || exit 1
if ! (
    export PROJECT_ROOT="$link_repo" AUR_DIR="$link_repo/aur" PATH="$git_stub:$PATH" AURGEN_TEST_PACK_OBJECTS_FAIL=1
    cd "$AUR_DIR" && mode_config import
) >"$tmp/link.out" 2>"$tmp/link.err"; then
    echo "a failed pack-objects stopped an import that needs no Git"; cat "$tmp/link.err"; exit 1
fi
[[ -s "$AURGEN_TEST_PACK_LOG" ]] || { echo "the forced pack-objects failure never reached index-pack"; exit 1; }
if ! grep -Fq "[config] The pack step of the Git view for $(realpath "$link_repo") failed (pack-objects)" "$tmp/link.err" ||
    ! grep -Fq 'simulated: pack-objects died' "$tmp/link.err"; then
    echo "a failed pack-objects was not named"; cat "$tmp/link.err"; exit 1
fi

# A partial clone's import fetches nothing from its promisor remote: a staged
# blob the clone lacks stays missing instead of being fetched into its objects.
lazy_src="$tmp/lazy-src"
lazy_repo="$tmp/lazy-repo"
{
    meta_git init -q -b main "$lazy_src" && meta_git -C "$lazy_src" config uploadpack.allowFilter true &&
        printf 'old\n' > "$lazy_src/f" && meta_git -C "$lazy_src" add f && meta_git -C "$lazy_src" commit -q -m A &&
        lazy_blob="$(git -C "$lazy_src" rev-parse HEAD:f)" &&
        printf 'new\n' > "$lazy_src/f" && mkdir -p "$lazy_src/aur" && printf 'pkgname=lazy\n' > "$lazy_src/aur/PKGBUILD" &&
        meta_git -C "$lazy_src" add -A && meta_git -C "$lazy_src" commit -q -m B &&
        meta_git clone -q --filter=blob:none "file://$lazy_src" "$lazy_repo" &&
        ! GIT_NO_LAZY_FETCH=1 git -C "$lazy_repo" cat-file -e "$lazy_blob" 2>/dev/null &&
        git -C "$lazy_repo" update-index --add --cacheinfo "100644,$lazy_blob,staged-old"
} || { echo "could not set up the partial clone"; exit 1; }
if ! (
    export PROJECT_ROOT="$lazy_repo" AUR_DIR="$lazy_repo/aur"
    cd "$AUR_DIR" && mode_config import
) >"$tmp/lazy.out" 2>"$tmp/lazy.err"; then
    echo "could not import from a partial clone"; cat "$tmp/lazy.err"; exit 1
fi
if GIT_NO_LAZY_FETCH=1 git -C "$lazy_repo" cat-file -e "$lazy_blob" 2>/dev/null; then
    echo "the import fetched a missing object into the partial clone"; exit 1
fi
[[ -z "$hide_xdev" ]] || rm -rf "$hide_xdev"

# A tracked directory replaced by a symlink to an outside tree adds none of
# that tree to the snapshot. Files are hard-linked where the filesystem allows
# it and copied otherwise; a failed copy names its reason and the snapshot step.
redir_repo="$tmp/redir-repo"
redir_out="$tmp/redir-outside"
{
    mkdir -p "$redir_out/deep" && printf 'token\n' > "$redir_out/key" && printf 'token\n' > "$redir_out/deep/key" &&
        meta_git init -q -b main "$redir_repo" && mkdir -p "$redir_repo/inc/deep" "$redir_repo/aur" &&
        printf 'a\n' > "$redir_repo/inc/key" && printf 'b\n' > "$redir_repo/inc/deep/key" &&
        printf 'top\n' > "$redir_repo/top" && ln -s top "$redir_repo/link" &&
        printf 'pkgname=redir\n' > "$redir_repo/aur/PKGBUILD" &&
        meta_git -C "$redir_repo" add -A && meta_git -C "$redir_repo" commit -q -m A &&
        rm -rf "$redir_repo/inc" && ln -s "$redir_out" "$redir_repo/inc"
} || { echo "could not set up the redirected checkout"; exit 1; }
# Usage: check_redir_snapshot <directory> <how>
check_redir_snapshot() {
    [[ ! -e "$1/tree/inc" ]] || { echo "the $2 snapshot followed a redirected directory"; find "$1/tree"; exit 1; }
    [[ -L "$1/tree/link" && "$(readlink "$1/tree/link")" == top && "$(< "$1/tree/top")" == top &&
        -f "$1/tree/aur/PKGBUILD" ]] || { echo "the $2 snapshot lost an in-tree file or symlink"; exit 1; }
    [[ "$(< "$redir_repo/top")" == top ]] || { echo "the $2 snapshot changed the checkout"; exit 1; }
}
_import_tracked_snapshot "$redir_repo" "$tmp/redir-linked/tree" || { echo "could not snapshot the redirected checkout"; exit 1; }
check_redir_snapshot "$tmp/redir-linked" linked
[[ "$tmp/redir-linked/tree/top" -ef "$redir_repo/top" ]] || { echo "the snapshot copied a file it could hard-link"; exit 1; }

cp_stub="$tmp/cp-stub"
mkdir -p "$cp_stub/partial" "$cp_stub/fail" || exit 1
cat > "$cp_stub/partial/cp" <<'EOF'
#!/bin/bash
for arg; do
    if [[ "$arg" == -l ]]; then
        # Link everything, then fail as if one file could not be linked.
        "$AURGEN_TEST_REAL_CP" "$@" 2>/dev/null
        echo "cp: cannot create hard link: Invalid cross-device link" >&2
        exit 1
    fi
done
exec "$AURGEN_TEST_REAL_CP" "$@"
EOF
cat > "$cp_stub/fail/cp" <<'EOF'
#!/bin/bash
echo "cp: cannot create regular file: No space left on device" >&2
exit 1
EOF
chmod +x "$cp_stub/partial/cp" "$cp_stub/fail/cp" || exit 1
AURGEN_TEST_REAL_CP="$(command -v cp)" || exit 1
export AURGEN_TEST_REAL_CP
(
    export PATH="$cp_stub/partial:$PATH"
    _import_tracked_snapshot "$redir_repo" "$tmp/redir-copied/tree"
) 2>"$tmp/redir-copied.err" || { echo "the snapshot did not fall back to a copy"; cat "$tmp/redir-copied.err"; exit 1; }
check_redir_snapshot "$tmp/redir-copied" copied
[[ ! "$tmp/redir-copied/tree/top" -ef "$redir_repo/top" ]] || { echo "the fallback copy kept a hard link"; exit 1; }
if (
    export PATH="$cp_stub/fail:$PATH" PROJECT_ROOT="$redir_repo"
    cd "$redir_repo/aur" && _import_source_pkgbuild "$redir_repo/aur/PKGBUILD"
) >/dev/null 2>"$tmp/redir-failed.err"; then
    echo "a failed snapshot copy did not stop the import"
    exit 1
fi
if ! grep -Fq 'No space left on device' "$tmp/redir-failed.err" ||
    ! grep -Fq "[config] Cannot snapshot the tracked files of $(realpath "$redir_repo")" "$tmp/redir-failed.err" ||
    grep -Fq 'Cannot list' "$tmp/redir-failed.err"; then
    echo "a failed snapshot copy hid its reason"
    cat "$tmp/redir-failed.err"
    exit 1
fi

# A recipe that derives its homepage from Git gets the public URL and cannot
# read an untracked credential file. A traced import keeps the token out of
# the YAML and stderr. The import runs under noclobber, as the CLI does.
priv="$tmp/private-checkout"
{
    meta_git init -q -b main "$priv" &&
        printf 'tracked\n' > "$priv/notes" && meta_git -C "$priv" add notes && meta_git -C "$priv" commit -q -m init &&
        meta_git -C "$priv" remote add origin https://user:import-token-123@github.com/example/private-checkout.git &&
        mkdir -p "$priv/aur"
} || { echo "could not set up the private checkout"; exit 1; }
printf 'import-token-123\n' > "$priv/credentials.txt" || exit 1
public_origin="$( (set -x; _import_origin_url git -C "$priv") 2>|"$tmp/origin.err")" || { echo "could not read the origin"; exit 1; }
[[ "$public_origin" == https://github.com/example/private-checkout.git ]] || { echo "the origin kept its credential: $public_origin"; exit 1; }
grep -Fq _import_origin_url "$tmp/origin.err" || { echo "the origin read was not traced"; exit 1; }
! grep -Fq import-token-123 "$tmp/origin.err" || { echo "tracing wrote the origin credential"; exit 1; }
cat >| "$priv/aur/PKGBUILD" <<'EOF'
pkgname=private-checkout
pkgver=1.0.0
pkgrel=1
pkgdesc='private checkout'
arch=('any')
url=$(git config --get remote.origin.url)
license=('MIT')
[[ "$url" == https://github.com/example/private-checkout.git ]] || { echo "origin URL differs" >&2; exit 1; }
[[ "$(< ../notes)" == tracked ]] || { echo "lost a tracked file" >&2; exit 1; }
[[ ! -e ../credentials.txt ]] || { echo "an untracked file is visible" >&2; exit 1; }
package() {
  make install DESTDIR="$pkgdir" PREFIX=/usr
}
EOF
if ! (
    export PROJECT_ROOT="$priv" AUR_DIR="$priv/aur"
    cd "$AUR_DIR" || exit 1
    set -o noclobber
    set -x
    mode_config import
) >|"$tmp/priv.out" 2>|"$tmp/priv.err"; then
    echo "could not import a recipe that derives its homepage from Git"
    cat "$tmp/priv.err"
    exit 1
fi
grep -Fq 'github.com/example/private-checkout.git' "$priv/aur/aurgen.install.yaml" ||
    { echo "lost the homepage derived from Git"; cat "$priv/aur/aurgen.install.yaml"; exit 1; }
grep -Fq '_import_git_view' "$tmp/priv.err" || { echo "the import was not traced"; exit 1; }
if grep -Fq import-token-123 "$priv/aur/aurgen.install.yaml" "$tmp/priv.out" "$tmp/priv.err"; then
    echo "the import wrote the origin credential"
    grep -Fn import-token-123 "$priv/aur/aurgen.install.yaml" "$tmp/priv.out" "$tmp/priv.err"
    exit 1
fi

# A submodule whose view fails leaves its slot to the next one: a view builds
# over the slot's leftover scratch files, also under noclobber.
if ! (
    set -o noclobber
    slot_scratch="$tmp/slot-scratch"
    mkdir -p "$slot_scratch" && _import_tracked_snapshot "$priv" "$slot_scratch/tree" || exit 1
    for _ in first reused; do
        # shellcheck disable=SC2034 # _import_git_view appends to both
        safe_dirs=() git_mounts=()
        _import_git_view "$priv" "$slot_scratch" "$slot_scratch/tree" || exit 1
    done
) 2>|"$tmp/slot.err"; then
    echo "could not build a Git view in a reused slot"
    cat "$tmp/slot.err"
    exit 1
fi

# A config that already has package: must come back byte for byte.
refuse_dir="$tmp/refuse/aur"
mkdir -p "$refuse_dir" || exit 1
cp "$ROOT/tests/fixtures/cleaner/aur/aurgen.install.yaml" "$refuse_dir/aurgen.install.yaml" || exit 1
cp "$ROOT/tests/fixtures/cleaner/hand/PKGBUILD" "$refuse_dir/PKGBUILD" || exit 1
before="$(cksum "$refuse_dir/aurgen.install.yaml")" || exit 1
if (
    export AUR_DIR="$refuse_dir"
    export PROJECT_ROOT="$tmp/refuse"
    set -o noclobber
    mode_config import
) >"$tmp/refuse.out" 2>"$tmp/refuse.err"; then
    echo "import overwrote an existing package: section"
    exit 1
fi
after="$(cksum "$refuse_dir/aurgen.install.yaml")" || exit 1
if [[ "$before" != "$after" ]]; then
    echo "existing package: section was modified"
    exit 1
fi

# Multiple names and package-specific functions each prevent a single-package import.
split_dir="$tmp/split/aur"
mkdir -p "$split_dir" || exit 1
printf '# Existing config\n' > "$split_dir/aurgen.install.yaml" || exit 1
for recipe in 'pkgname=(demo-cli demo-docs)' $'pkgname=demo-cli\npackage_demo-docs() { :; }'; do
    printf '%s\n' "$recipe" 'package() { make install; }' >| "$split_dir/PKGBUILD" || exit 1
    before="$(cksum "$split_dir/PKGBUILD" "$split_dir/aurgen.install.yaml")" || exit 1
    if (
        export PROJECT_ROOT="$tmp/split" AUR_DIR="$split_dir"
        mode_config import
    ) >|"$tmp/split.out" 2>|"$tmp/split.err"; then
        echo "import accepted a split recipe: $recipe"
        exit 1
    fi
    for expected in 'split packages' demo-cli demo-docs; do
        grep -Fq "$expected" "$tmp/split.err" || { echo "missing '$expected' in split import error"; cat "$tmp/split.err"; exit 1; }
    done
    after="$(cksum "$split_dir/PKGBUILD" "$split_dir/aurgen.install.yaml")" || exit 1
    [[ "$before" == "$after" ]] || { echo "split import changed the recipe or config"; exit 1; }
done

# Each failure identifies the lost logic and leaves the destination as it was.
logic_repo="$tmp/build-logic"
mkdir -p "$logic_repo/aur" || exit 1
printf 'all:\n\t@:\ninstall:\n\t@:\n' > "$logic_repo/Makefile" || exit 1
config="$logic_repo/aur/aurgen.install.yaml"
while IFS='|' read -r phase expected body; do
    {
        printf '%s\n' 'pkgname=demo' '_recipe_step() { :; }' 'recipe::docs() { :; }' 'printf() { :; }'
        printf '%s() { %s; }\n' "$phase" "$body"
    } >| "$logic_repo/aur/PKGBUILD" || exit 1
    if [[ "$phase" != build ]]; then
        printf '# Keep this config\n' >| "$config" || exit 1
    fi
    if message="$(
        export PROJECT_ROOT="$logic_repo" AUR_DIR="$logic_repo/aur"
        mode_config import 2>&1
    )"; then
        echo "import accepted custom logic in $phase(): $body"
        exit 1
    fi
    [[ "$message" == *"$phase()"* && "$message" == *"$expected"* ]] || { echo "missing $phase() or $expected in: $message"; exit 1; }
    if [[ "$phase" == build ]]; then
        [[ ! -e "$config" ]] || { echo "rejected build created a config"; exit 1; }
    else
        cmp -s "$config" <(printf '# Keep this config\n') || { echo "rejected $phase changed the config"; exit 1; }
    fi
done <<'EOF'
build|FEATURE=custom|make FEATURE=custom
build|vendor|cd "$srcdir/vendor" && make
build|cargo build|cargo build --release
prepare|_recipe_step|[[ -f fix.patch ]] && _recipe_step patch
check|_recipe_step|test -n "$(_recipe_step check)"
check|printf|printf '%s\n' done
package|recipe::docs|make install; "recipe::docs"
package|DESTDIR=/stage|make install DESTDIR=/stage
package|DESTDIR="${pkgdir}/stage"|make install PREFIX=/opt/demo DESTDIR="${pkgdir}/stage"
package|DESTDIR='$pkgdir'|make install DESTDIR='$pkgdir'
package|PREFIX="$pkgdir/usr"|make install PREFIX="$pkgdir/usr"
EOF

# A read-only config without package: must report a failed append.
readonly_dir="$tmp/readonly/aur"
mkdir -p "$readonly_dir" "$tmp/readonly-home" || exit 1
cp "$ROOT/tests/fixtures/cleaner/hand/PKGBUILD" "$readonly_dir/PKGBUILD" || exit 1
printf '# Existing config\n' >| "$readonly_dir/aurgen.install.yaml" || exit 1
chmod 444 "$readonly_dir/aurgen.install.yaml" || exit 1
if (
    export HOME="$tmp/readonly-home"
    export AUR_DIR="$readonly_dir"
    export PROJECT_ROOT="$tmp/readonly"
    set -o noclobber
    mode_config import
) >|"$tmp/readonly.out" 2>|"$tmp/readonly.err"; then
    echo "import accepted a read-only config"
    exit 1
fi
if ! grep -Fq "[config] Cannot write $readonly_dir/aurgen.install.yaml" "$tmp/readonly.err"; then
    echo "failed append did not explain the write failure"
    cat "$tmp/readonly.err"
    exit 1
fi
if grep -Fq 'Imported package metadata' "$tmp/readonly.out" "$tmp/readonly.err"; then
    echo "failed append reported import success"
    exit 1
fi

# A package() without make install must fail before creating a config.
install_dir="$tmp/install-only/aur"
mkdir -p "$install_dir" "$tmp/install-home" || exit 1
cat >| "$install_dir/PKGBUILD" <<'EOF'
pkgname=installonly

package() {
  install -Dm755 tool "$pkgdir/usr/bin/tool"
  install -Dm755 helper "$pkgdir/usr/bin/helper"
}
EOF
if (
    export HOME="$tmp/install-home"
    export AUR_DIR="$install_dir"
    export PROJECT_ROOT="$tmp/install-only"
    set -o noclobber
    mode_config import
) >|"$tmp/install-only.out" 2>|"$tmp/install-only.err"; then
    echo "import accepted package() without make install"
    exit 1
fi
if [[ -e "$install_dir/aurgen.install.yaml" ]]; then
    echo "failed import created a config"
    exit 1
fi
if ! grep -Fq "Cannot import $install_dir/PKGBUILD: package() has no make install line" "$tmp/install-only.err"; then
    echo "failed import did not explain the unsupported package() body"
    cat "$tmp/install-only.err"
    exit 1
fi

# A package() running a command other than cd before make install must fail
# before creating a config.
preinstall_dir="$tmp/preinstall/aur"
mkdir -p "$preinstall_dir" "$tmp/preinstall-home" || exit 1
cat >| "$preinstall_dir/PKGBUILD" <<'EOF'
pkgname=preinstallpkg

package() {
  cd "$srcdir/$pkgname"
  install -Dm644 extra.conf "$pkgdir/etc/extra.conf"
  make install DESTDIR="$pkgdir" PREFIX=/usr
}
EOF
if (
    export HOME="$tmp/preinstall-home"
    export AUR_DIR="$preinstall_dir"
    export PROJECT_ROOT="$tmp/preinstall"
    set -o noclobber
    mode_config import
) >|"$tmp/preinstall.out" 2>|"$tmp/preinstall.err"; then
    echo "import accepted a command before make install"
    exit 1
fi
if [[ -e "$preinstall_dir/aurgen.install.yaml" ]]; then
    echo "failed preinstall import created a config"
    exit 1
fi
if ! grep -Fq "Cannot import $preinstall_dir/PKGBUILD: package() runs install -Dm644 extra.conf \"\$pkgdir/etc/extra.conf\" before make install" "$tmp/preinstall.err"; then
    echo "failed import did not explain the pre-install command"
    cat "$tmp/preinstall.err"
    exit 1
fi

# A package() using a heredoc must fail before creating a config.
heredoc_dir="$tmp/heredoc/aur"
mkdir -p "$heredoc_dir" "$tmp/heredoc-home" || exit 1
cat >| "$heredoc_dir/PKGBUILD" <<'EOF'
pkgname=heredocpkg

package() {
  make install DESTDIR="$pkgdir" PREFIX=/usr
  cat > "$pkgdir/x.conf" <<'END'
key=value
END
}
EOF
if (
    export HOME="$tmp/heredoc-home"
    export AUR_DIR="$heredoc_dir"
    export PROJECT_ROOT="$tmp/heredoc"
    set -o noclobber
    mode_config import
) >|"$tmp/heredoc.out" 2>|"$tmp/heredoc.err"; then
    echo "import accepted package() with a heredoc"
    exit 1
fi
if [[ -e "$heredoc_dir/aurgen.install.yaml" ]]; then
    echo "failed heredoc import created a config"
    exit 1
fi
if ! grep -Fq "Cannot import $heredoc_dir/PKGBUILD: package() uses a heredoc" "$tmp/heredoc.err"; then
    echo "failed import did not explain the heredoc rejection"
    cat "$tmp/heredoc.err"
    exit 1
fi

# want_check: the check command the import must write when the hand PKGBUILD
# ran a suite other than the Makefile default (make check).
import_one() {
    local name="$1" want_check="${2:-}"
    local repo config before after
    repo="$(prepare_repo "$name")" || {
        echo "could not prepare $name"
        exit 1
    }
    # set -e is off inside if ! ( ); every check has to exit itself.
    if ! (
        export AUR_DIR="$repo/aur"
        export PROJECT_ROOT="$repo"
        set -o noclobber
        mode_config import "$repo/hand/PKGBUILD" || exit 1
        load_aurgen_config || exit 1
        pkg_snapshot >"$tmp/$name.got" || exit 1
        AUR_DIR="$ROOT/tests/fixtures/$name/aur"
        load_aurgen_config || exit 1
        [[ -z "$want_check" ]] || PKG_CHECK="$want_check"
        pkg_snapshot >"$tmp/$name.want" || exit 1
        # The second import must hit the config the first one wrote, not the tracked fixture.
        AUR_DIR="$repo/aur"
        config="$repo/aur/aurgen.install.yaml"
        before="$(cksum "$config")" || exit 1
        if mode_config import "$repo/hand/PKGBUILD"; then
            echo "second import overwrote package: for $name"
            exit 1
        fi
        after="$(cksum "$config")" || exit 1
        if [[ "$before" != "$after" ]]; then
            echo "second import changed $name"
            exit 1
        fi
    ) >"$tmp/$name.out" 2>"$tmp/$name.err"; then
        echo "import failed for $name"
        cat "$tmp/$name.err"
        exit 1
    fi
    if ! cmp -s "$tmp/$name.got" "$tmp/$name.want"; then
        echo "package fields differ for $name"
        diff -u "$tmp/$name.want" "$tmp/$name.got" || true
        exit 1
    fi
}

# The hand tmpcleaner and ramcleaner PKGBUILDs ran the developer suite; the
# hand cleaner PKGBUILD had no check(), which must survive a check: target.
import_one tmpcleaner 'make test' || exit 1
import_one cleaner false || exit 1
import_one ramcleaner 'make test' || exit 1

# install_vars followed by find -exec with an escaped semicolon, both quote
# kinds, an inner brace group, and a top-level $CARCH (unset under set -u).
quote_repo="$tmp/repo-quote"
mkdir -p "$quote_repo/hand" "$quote_repo/aur" "$tmp/quote-bin" || exit 1
printf '#!/bin/bash\nexit 1\n' > "$tmp/quote-bin/gh" || exit 1
chmod +x "$tmp/quote-bin/gh" || exit 1
printf 'all:\n\t@true\ninstall:\n\t@true\n' > "$quote_repo/Makefile" || exit 1
cat > "$quote_repo/hand/PKGBUILD" <<'EOF'
pkgname=quotepkg
pkgver=1.0.0
pkgrel=1
_metadata() { printf 'quote round trip'; }
pkgdesc=$(_metadata)
arch=('any')
url='https://example.com/quotepkg'
license=('GPL-3.0-or-later')
checkdepends=('bats' 'python-pytest>=8')
_arch=$CARCH

build() {
  cd -- "${srcdir}/${pkgname}-${pkgver}/" || return 1
  make
}

check() { printf '%s\n' "_metadata" | env _metadata; }

package() {
  make install DESTDIR="$pkgdir" PREFIX=/usr UNITDIR=/usr/lib/systemd/system
  find "$pkgdir" -name "*.sh" -exec chmod 755 {} \;
  python -c "print('x')"
  { echo a; echo b; }
}
EOF
git -C "$quote_repo" init -q || exit 1
git -C "$quote_repo" config user.email "t@example.com" || exit 1
git -C "$quote_repo" config user.name "t" || exit 1
git -C "$quote_repo" config commit.gpgsign false || exit 1
git -C "$quote_repo" add Makefile || exit 1
git -C "$quote_repo" commit -q -m init || exit 1
cat > "$tmp/quote.want" <<'EOF'
    make install DESTDIR="$pkgdir" PREFIX=/usr UNITDIR=/usr/lib/systemd/system
    find "$pkgdir" -name "*.sh" -exec chmod 755 {} \;
    python -c "print('x')"
    {
    echo a
    echo b
    }
EOF
if ! (
    export PATH="$tmp/quote-bin:$PATH"
    export AUR_DIR="$quote_repo/aur"
    export PROJECT_ROOT="$quote_repo"
    export PKGNAME=quotepkg
    set -o noclobber
    mode_config import "$quote_repo/hand/PKGBUILD" || exit 1
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    if [[ "${#PKG_CHECKDEPENDS[@]}" -ne 2 || "${PKG_CHECKDEPENDS[0]}" != bats || "${PKG_CHECKDEPENDS[1]}" != 'python-pytest>=8' ]]; then
        echo "import lost checkdepends"
        exit 1
    fi
    if [[ "${#PKG_INSTALL_VARS[@]}" -ne 1 || "${PKG_INSTALL_VARS[0]}" != "UNITDIR=/usr/lib/systemd/system" ]]; then
        echo "install_vars lost UNITDIR"
        printf '%s\n' "${PKG_INSTALL_VARS[@]}"
        exit 1
    fi
    gen_pkgbuild0 || exit 1
    bash -n "$quote_repo/aur/PKGBUILD.0" || exit 1
    grep -Fxq "    printf '%s\n' \"_metadata\" | env _metadata" "$quote_repo/aur/PKGBUILD.0" || { echo "lost the literal helper name in check()"; exit 1; }
    if ! grep -Fxq "checkdepends=('bats' 'python-pytest>=8')" "$quote_repo/aur/PKGBUILD.0"; then
        echo "generated PKGBUILD lost checkdepends"
        exit 1
    fi
    : > "$tmp/quote.got" || exit 1
    seen=0
    while IFS= read -r line; do
        if [[ "$seen" -eq 0 && "$line" == '    make install DESTDIR="$pkgdir" PREFIX=/usr UNITDIR=/usr/lib/systemd/system' ]]; then
            seen=1
        fi
        if [[ "$seen" -eq 1 ]]; then
            # The payload check aurgen adds follows the imported commands.
            [[ "$line" == '}' || "$line" == '    local _aurgen_post_status=$?' ]] && break
            printf '%s\n' "$line" >> "$tmp/quote.got" || exit 1
        fi
    done < "$quote_repo/aur/PKGBUILD.0" || exit 1
    if ! cmp -s "$tmp/quote.want" "$tmp/quote.got"; then
        echo "package() body was not reproduced"
        diff -u "$tmp/quote.want" "$tmp/quote.got" || true
        exit 1
    fi
) >"$tmp/quote.out" 2>"$tmp/quote.err"; then
    echo "quote import failed"
    cat "$tmp/quote.out" "$tmp/quote.err"
    exit 1
fi

# A CMake project's hand PKGBUILD without check() keeps no check: generation
# would otherwise add ctest.
cmake_repo="$tmp/repo-cmake"
mkdir -p "$cmake_repo/hand" "$cmake_repo/aur" || exit 1
printf 'cmake_minimum_required(VERSION 3.20)\nproject(demo)\n' > "$cmake_repo/CMakeLists.txt" || exit 1
cat > "$cmake_repo/hand/PKGBUILD" <<'EOF'
pkgname=cmakepkg
pkgver=1.0.0
pkgrel=1
pkgdesc='cmake without check'
arch=('x86_64')
url='https://example.com/cmakepkg'
license=('MIT')
source=("$url/archive/refs/tags/v$pkgver.tar.gz")

build() {
  cd -- "${srcdir}/${pkgname}-${pkgver}/" || return 1
  cmake -B build -S . -DCMAKE_BUILD_TYPE="None" '-DCMAKE_INSTALL_PREFIX=/usr' && cmake --build build
}

package() {
  cd "$srcdir/$pkgname-$pkgver"
  make install DESTDIR="$pkgdir"
}
EOF
git -C "$cmake_repo" init -q || exit 1
git -C "$cmake_repo" config user.email "t@example.com" || exit 1
git -C "$cmake_repo" config user.name "t" || exit 1
git -C "$cmake_repo" config commit.gpgsign false || exit 1
git -C "$cmake_repo" add CMakeLists.txt || exit 1
git -C "$cmake_repo" commit -q -m init || exit 1
if ! (
    export AUR_DIR="$cmake_repo/aur"
    export PROJECT_ROOT="$cmake_repo"
    export PKGNAME=cmakepkg
    set -o noclobber
    mode_config import "$cmake_repo/hand/PKGBUILD" || exit 1
    load_aurgen_config || exit 1
    if [[ "$PKG_CHECK" != "false" ]]; then
        echo "a CMake import without check() wrote check: '$PKG_CHECK', want false"
        exit 1
    fi
) >"$tmp/cmake.out" 2>"$tmp/cmake.err"; then
    echo "cmake import failed"
    cat "$tmp/cmake.out" "$tmp/cmake.err"
    exit 1
fi

# A check() with if/then and a loop imports as one valid command.
compound_repo="$tmp/repo-compound"
mkdir -p "$compound_repo/hand" "$compound_repo/aur" || exit 1
printf 'all:\n\t@true\ninstall:\n\t@true\n' > "$compound_repo/Makefile" || exit 1
cat > "$compound_repo/hand/PKGBUILD" <<'EOF'
pkgname=compoundpkg
pkgver=1.0.0
pkgrel=1
pkgdesc='compound check'
arch=('any')
url='https://example.com/compoundpkg'
license=('MIT')

check() {
  if [ -f Makefile ]; then
    make check
  fi
  for t in a b; do
    echo "$t"
  done
  case "$CARCH" in
    x86_64)
      make check
      ;;
    *)
      true
      ;;
  esac
}

package() {
  make install DESTDIR="$pkgdir"
}
EOF
git -C "$compound_repo" init -q || exit 1
git -C "$compound_repo" config user.email "t@example.com" || exit 1
git -C "$compound_repo" config user.name "t" || exit 1
git -C "$compound_repo" config commit.gpgsign false || exit 1
git -C "$compound_repo" add Makefile || exit 1
git -C "$compound_repo" commit -q -m init || exit 1
if ! (
    export AUR_DIR="$compound_repo/aur"
    export PROJECT_ROOT="$compound_repo"
    export PKGNAME=compoundpkg
    set -o noclobber
    mode_config import "$compound_repo/hand/PKGBUILD" || exit 1
    load_aurgen_config || exit 1
    if ! bash -n <<< "$PKG_CHECK"; then
        echo "imported check is not valid bash: $PKG_CHECK"
        exit 1
    fi
    [[ "$PKG_CHECK" == *'then make check; fi'* && "$PKG_CHECK" == *'do echo "$t"; done'* ]] || { echo "imported check lost its structure: $PKG_CHECK"; exit 1; }
    [[ "$PKG_CHECK" == *'in x86_64) make check;'* ]] || { echo "imported check lost the case statement: $PKG_CHECK"; exit 1; }
) >"$tmp/compound.out" 2>"$tmp/compound.err"; then
    echo "compound check import failed"
    cat "$tmp/compound.out" "$tmp/compound.err"
    exit 1
fi

# Case arms, fallthrough and multiline subshells keep valid check() syntax.
for check_kind in fallthrough multipattern armcommands subshell; do
    check_dir="$tmp/check-$check_kind/aur"
    mkdir -p "$check_dir" || exit 1
    {
        printf 'pkgname=compoundpkg\npkgver=1.0.0\npkgrel=1\n'
        printf 'pkgdesc="compound check"\narch=(any)\n'
        printf 'url="https://example.com/compoundpkg"\nlicense=(MIT)\n'
        if [[ "$check_kind" == fallthrough ]]; then
            cat <<'EOF'
check() {
  case "$CARCH" in
    x86_64)
      make check
      ;&
    aarch64)
      true
      ;;&
    *)
      true
      ;;
  esac
}
EOF
        elif [[ "$check_kind" == multipattern ]]; then
            cat <<'EOF'
check() {
  case "$CARCH" in
    x86_64|aarch64)
      make test
      ;;
    "with space"|'other space')
      make test
      ;;
    *)
      true
      ;;
  esac
}
EOF
        elif [[ "$check_kind" == armcommands ]]; then
            cat <<'EOF'
check() {
  case $mode in
    fast)
      ((runs++))
      make check
      ;;
    *)
      ./run-$(uname -m)
      make check
      ;;
  esac
}
EOF
        else
            cat <<'EOF'
check() {
  (
    cd tests && pytest
  )
  echo done
}
EOF
        fi
        printf 'package() {\n  make install DESTDIR="$pkgdir"\n}\n'
    } >| "$check_dir/PKGBUILD" || exit 1
    if ! (
        export AUR_DIR="$check_dir"
        export PROJECT_ROOT="$compound_repo"
        export PKGNAME=compoundpkg
        set -o noclobber
        mode_config import || exit 1
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config || exit 1
        if [[ "$check_kind" == fallthrough ]]; then
            [[ "$PKG_CHECK" == *';& aarch64)'* && "$PKG_CHECK" == *';;& *)'* ]] || exit 1
        elif [[ "$check_kind" == multipattern ]]; then
            [[ "$PKG_CHECK" == *'x86_64 | aarch64) make test; ;;'* ]] || exit 1
            [[ "$PKG_CHECK" == *"\"with space\" | 'other space') make test; ;;"* ]] || exit 1
        elif [[ "$check_kind" == armcommands ]]; then
            [[ "$PKG_CHECK" == *'fast) ((runs++)); make check; ;;'* ]] || exit 1
            [[ "$PKG_CHECK" == *'*) ./run-$(uname -m); make check; ;;'* ]] || exit 1
        else
            [[ "$PKG_CHECK" == '( cd tests && pytest ); echo done' ]] || exit 1
        fi
        gen_pkgbuild0 || exit 1
        bash -n "$check_dir/PKGBUILD.0" || exit 1
        if [[ "$check_kind" == multipattern ]]; then
            grep -Fq 'x86_64 | aarch64) make test; ;;' "$check_dir/PKGBUILD.0" || exit 1
        elif [[ "$check_kind" == armcommands ]]; then
            grep -Fq '((runs++)); make check' "$check_dir/PKGBUILD.0" || exit 1
            grep -Fq './run-$(uname -m); make check' "$check_dir/PKGBUILD.0" || exit 1
        fi
    ) >|"$tmp/check-$check_kind.out" 2>|"$tmp/check-$check_kind.err"; then
        echo "$check_kind check import failed"
        cat "$tmp/check-$check_kind.out" "$tmp/check-$check_kind.err"
        exit 1
    fi
done

# A package() with a case block after make install imports and keeps the case
# terminators intact so the generated PKGBUILD.0 passes bash -n.
case_repo="$tmp/repo-case"
mkdir -p "$case_repo/hand" "$case_repo/aur" || exit 1
printf 'all:\n\t@true\ninstall:\n\t@true\n' > "$case_repo/Makefile" || exit 1
cat >| "$case_repo/hand/PKGBUILD" <<'EOF'
pkgname=casepkg
pkgver=1.0.0
pkgrel=1
pkgdesc='case block in package'
arch=('x86_64')
url='https://example.com/casepkg'
license=('MIT')

package() {
  make install DESTDIR="$pkgdir" PREFIX=/usr
  case "$CARCH" in
    x86_64)
      install -Dm644 a "$pkgdir/a"
      ;;
    *)
      install -Dm644 b "$pkgdir/b"
      ;;
  esac
}
EOF
git -C "$case_repo" init -q || exit 1
git -C "$case_repo" config user.email "t@example.com" || exit 1
git -C "$case_repo" config user.name "t" || exit 1
git -C "$case_repo" config commit.gpgsign false || exit 1
git -C "$case_repo" add Makefile || exit 1
git -C "$case_repo" commit -q -m init || exit 1
cat >| "$tmp/case.want" <<'EOF'
    make install DESTDIR="$pkgdir" PREFIX=/usr
    case "$CARCH" in
    x86_64)
    install -Dm644 a "$pkgdir/a"
    ;;
    *)
    install -Dm644 b "$pkgdir/b"
    ;;
    esac
EOF
if ! (
    export AUR_DIR="$case_repo/aur"
    export PROJECT_ROOT="$case_repo"
    export PKGNAME=casepkg
    set -o noclobber
    mode_config import "$case_repo/hand/PKGBUILD" || exit 1
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    gen_pkgbuild0 || exit 1
    if ! bash -n "$case_repo/aur/PKGBUILD.0"; then
        echo "generated PKGBUILD is not valid bash"
        exit 1
    fi
    : >| "$tmp/case.got" || exit 1
    seen=0
    while IFS= read -r line; do
        if [[ "$seen" -eq 0 && "$line" == '    make install DESTDIR="$pkgdir" PREFIX=/usr'* ]]; then
            seen=1
        fi
        if [[ "$seen" -eq 1 ]]; then
            # The payload check aurgen adds follows the imported commands.
            [[ "$line" == '}' || "$line" == '    local _aurgen_post_status=$?' ]] && break
            printf '%s\n' "$line" >> "$tmp/case.got" || exit 1
        fi
    done < "$case_repo/aur/PKGBUILD.0" || exit 1
    if ! cmp -s "$tmp/case.want" "$tmp/case.got"; then
        echo "package() case block was not reproduced"
        diff -u "$tmp/case.want" "$tmp/case.got" || true
        exit 1
    fi
) >|"$tmp/case.out" 2>|"$tmp/case.err"; then
    echo "case import failed"
    cat "$tmp/case.out" "$tmp/case.err"
    exit 1
fi

# A quoted default PREFIX is redundant. Other literal values lose their quotes.
quoted_repo="$tmp/repo-quoted"
mkdir -p "$quoted_repo/hand" "$quoted_repo/aur" "$tmp/quoted-home" || exit 1
printf 'all:\n\t@true\ninstall:\n\t@true\n' >| "$quoted_repo/Makefile" || exit 1
cat >| "$quoted_repo/hand/PKGBUILD" <<'EOF'
pkgname=quotedpkg
pkgver=1.0.0
pkgrel=1
pkgdesc='quoted install var'
arch=('any')
url='https://example.com/quotedpkg'
license=('MIT')

package() {
  make install DESTDIR="$pkgdir" PREFIX="/usr" UNITDIR="/usr/lib/systemd/system"
}
EOF
git -C "$quoted_repo" init -q || exit 1
git -C "$quoted_repo" config user.email "t@example.com" || exit 1
git -C "$quoted_repo" config user.name "t" || exit 1
git -C "$quoted_repo" config commit.gpgsign false || exit 1
git -C "$quoted_repo" add Makefile || exit 1
git -C "$quoted_repo" commit -q -m init || exit 1
if ! (
    export HOME="$tmp/quoted-home"
    export AUR_DIR="$quoted_repo/aur"
    export PROJECT_ROOT="$quoted_repo"
    export PKGNAME=quotedpkg
    set -o noclobber
    mode_config import "$quoted_repo/hand/PKGBUILD" || exit 1
    load_aurgen_config || exit 1
    if [[ "${#PKG_INSTALL_VARS[@]}" -ne 1 || "${PKG_INSTALL_VARS[0]}" != "UNITDIR=/usr/lib/systemd/system" ]]; then
        echo "expected only UNITDIR in install_vars"
        printf '%s\n' "${PKG_INSTALL_VARS[@]}"
        exit 1
    fi
) >|"$tmp/quoted.out" 2>|"$tmp/quoted.err"; then
    echo "quoted install var import failed"
    cat "$tmp/quoted.err"
    exit 1
fi

# A value outside the install-variable alphabet stops the import.
unsafe_repo="$tmp/repo-unsafe"
mkdir -p "$unsafe_repo/hand" "$unsafe_repo/aur" "$tmp/unsafe-home" || exit 1
printf 'all:\n\t@true\ninstall:\n\t@true\n' >| "$unsafe_repo/Makefile" || exit 1
cat >| "$unsafe_repo/hand/PKGBUILD" <<'EOF'
pkgname=unsafepkg
pkgver=1.0.0
pkgrel=1
pkgdesc='unsafe install var'
arch=('any')
url='https://example.com/unsafepkg'
license=('MIT')

package() {
  make install DESTDIR="$pkgdir" PREFIX=/usr EVIL='$(reboot)'
}
EOF
git -C "$unsafe_repo" init -q || exit 1
git -C "$unsafe_repo" config user.email "t@example.com" || exit 1
git -C "$unsafe_repo" config user.name "t" || exit 1
git -C "$unsafe_repo" config commit.gpgsign false || exit 1
git -C "$unsafe_repo" add Makefile || exit 1
git -C "$unsafe_repo" commit -q -m init || exit 1
if (
    export HOME="$tmp/unsafe-home"
    export AUR_DIR="$unsafe_repo/aur"
    export PROJECT_ROOT="$unsafe_repo"
    export PKGNAME=unsafepkg
    set -o noclobber
    mode_config import "$unsafe_repo/hand/PKGBUILD"
) >|"$tmp/unsafe.out" 2>|"$tmp/unsafe.err"; then
    echo "import accepted an unsafe install variable"
    exit 1
fi
if [[ -e "$unsafe_repo/aur/aurgen.install.yaml" ]]; then
    echo "unsafe import created a config"
    exit 1
fi
if ! grep -Fq "[config] Cannot import" "$tmp/unsafe.err"; then
    echo "unsafe import did not explain the rejected install word"
    cat "$tmp/unsafe.err"
    exit 1
fi

# An apostrophe before " #" must stay in the scalar and reach PKGBUILD.0.
apos_repo="$tmp/repo-apos"
mkdir -p "$apos_repo/hand" "$apos_repo/aur" "$tmp/apos-home" "$tmp/apos-bin" || exit 1
printf '#!/bin/bash\nexit 1\n' >| "$tmp/apos-bin/gh" || exit 1
chmod +x "$tmp/apos-bin/gh" || exit 1
printf 'all:\n\t@true\ninstall:\n\t@true\n' >| "$apos_repo/Makefile" || exit 1
cat >| "$apos_repo/hand/PKGBUILD" <<'EOF'
pkgname=apospkg
pkgver=1.0.0
pkgrel=1
pkgdesc="Don't fail on #1"
arch=('any')
url='https://example.com/apospkg'
license=('MIT')

package() {
  make install DESTDIR="$pkgdir"
}
EOF
git -C "$apos_repo" init -q || exit 1
git -C "$apos_repo" config user.email "t@example.com" || exit 1
git -C "$apos_repo" config user.name "t" || exit 1
git -C "$apos_repo" config commit.gpgsign false || exit 1
git -C "$apos_repo" add Makefile || exit 1
git -C "$apos_repo" commit -q -m init || exit 1
if ! (
    export HOME="$tmp/apos-home"
    export PATH="$tmp/apos-bin:$PATH"
    export AUR_DIR="$apos_repo/aur"
    export PROJECT_ROOT="$apos_repo"
    export PKGNAME=apospkg
    set -o noclobber
    mode_config import "$apos_repo/hand/PKGBUILD" || exit 1
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    [[ "$PKG_DESCRIPTION" == "Don't fail on #1" ]] || { echo "description: [$PKG_DESCRIPTION]"; exit 1; }
    gen_pkgbuild0 || exit 1
    if ! grep -Fxq "pkgdesc='Don'\\''t fail on #1'" "$apos_repo/aur/PKGBUILD.0"; then
        echo "generated pkgdesc lost the apostrophe or the hash"
        grep -n '^pkgdesc=' "$apos_repo/aur/PKGBUILD.0" || true
        exit 1
    fi
) >|"$tmp/apos.out" 2>|"$tmp/apos.err"; then
    echo "apostrophe import failed"
    cat "$tmp/apos.err"
    exit 1
fi

# A Makefile plus a tracked C source is compiled, so arch=('any') is explicit
# and must stay any through import and generation.
cany_repo="$tmp/repo-cany"
mkdir -p "$cany_repo/hand" "$cany_repo/aur" "$tmp/cany-home" "$tmp/cany-bin" || exit 1
printf '#!/bin/bash\nexit 1\n' >| "$tmp/cany-bin/gh" || exit 1
chmod +x "$tmp/cany-bin/gh" || exit 1
printf 'all:\n\tcc -o main main.c\ninstall:\n\t@true\n' >| "$cany_repo/Makefile" || exit 1
printf 'int main(void){return 0;}\n' >| "$cany_repo/main.c" || exit 1
cat >| "$cany_repo/hand/PKGBUILD" <<'EOF'
pkgname=canypkg
pkgver=1.0.0
pkgrel=1
pkgdesc='explicit arch any'
arch=('any')
url='https://example.com/canypkg'
license=('MIT')

package() {
  make install DESTDIR="$pkgdir"
}
EOF
git -C "$cany_repo" init -q || exit 1
git -C "$cany_repo" config user.email "t@example.com" || exit 1
git -C "$cany_repo" config user.name "t" || exit 1
git -C "$cany_repo" config commit.gpgsign false || exit 1
git -C "$cany_repo" add Makefile main.c || exit 1
git -C "$cany_repo" commit -q -m init || exit 1
if ! (
    export HOME="$tmp/cany-home"
    export PATH="$tmp/cany-bin:$PATH"
    export AUR_DIR="$cany_repo/aur"
    export PROJECT_ROOT="$cany_repo"
    export PKGNAME=canypkg
    set -o noclobber
    mode_config import "$cany_repo/hand/PKGBUILD" || exit 1
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    if [[ "${#PKG_ARCH[@]}" -ne 1 || "${PKG_ARCH[0]}" != any ]]; then
        echo "import dropped explicit arch any"
        printf '%s\n' "${PKG_ARCH[@]}"
        exit 1
    fi
    gen_pkgbuild0 || exit 1
    if ! grep -Fxq "arch=('any')" "$cany_repo/aur/PKGBUILD.0"; then
        echo "generation replaced explicit arch any"
        grep -n '^arch=' "$cany_repo/aur/PKGBUILD.0" || true
        exit 1
    fi
) >|"$tmp/cany.out" 2>|"$tmp/cany.err"; then
    echo "compiled arch any import failed"
    cat "$tmp/cany.err"
    exit 1
fi

# A cd into $srcdir is dropped; a cd into another directory stays in check.
cdsub_repo="$tmp/repo-cdsub"
mkdir -p "$cdsub_repo/hand" "$cdsub_repo/aur" || exit 1
printf 'all:\n\t@true\ninstall:\n\t@true\n' >| "$cdsub_repo/Makefile" || exit 1
cat >| "$cdsub_repo/hand/PKGBUILD" <<'EOF'
pkgname=cdsubpkg
pkgver=1.0.0
pkgrel=1
pkgdesc='cd into a subdirectory'
arch=('any')
url='https://example.com/cdsubpkg'
license=('MIT')

check() {
  cd "$srcdir"
  cd tests
  bash smoke.sh
}

package() {
  make install DESTDIR="$pkgdir"
}
EOF
git -C "$cdsub_repo" init -q || exit 1
git -C "$cdsub_repo" config user.email "t@example.com" || exit 1
git -C "$cdsub_repo" config user.name "t" || exit 1
git -C "$cdsub_repo" config commit.gpgsign false || exit 1
git -C "$cdsub_repo" add Makefile || exit 1
git -C "$cdsub_repo" commit -q -m init || exit 1
if ! (
    export AUR_DIR="$cdsub_repo/aur"
    export PROJECT_ROOT="$cdsub_repo"
    export PKGNAME=cdsubpkg
    set -o noclobber
    mode_config import "$cdsub_repo/hand/PKGBUILD" || exit 1
    load_aurgen_config || exit 1
    if ! grep -Fq "check: 'cd tests; bash smoke.sh'" "$cdsub_repo/aur/aurgen.install.yaml"; then
        echo "subdirectory cd was dropped from check"
        cat "$cdsub_repo/aur/aurgen.install.yaml"
        exit 1
    fi
    if [[ "$PKG_CHECK" != 'cd tests; bash smoke.sh' ]]; then
        echo "imported check: '$PKG_CHECK'"
        exit 1
    fi
) >|"$tmp/cdsub.out" 2>|"$tmp/cdsub.err"; then
    echo "subdirectory cd import failed"
    cat "$tmp/cdsub.out" "$tmp/cdsub.err"
    exit 1
fi

# Each later absolute cd starts from $srcdir, even after entering a subdirectory.
cddeep_repo="$tmp/repo-cddeep"
mkdir -p "$cddeep_repo/hand" "$cddeep_repo/aur" || exit 1
printf 'all:\n\t@true\ninstall:\n\t@true\n' >| "$cddeep_repo/Makefile" || exit 1
cat >| "$cddeep_repo/hand/PKGBUILD" <<'EOF'
pkgname=cddeeppkg
pkgver=1.0.0
pkgrel=1
pkgdesc='cd below the source root'
arch=('any')
url='https://example.com/cddeeppkg'
license=('MIT')

check() {
  cd "$srcdir"
  cd "${srcdir}/${pkgname}-${pkgver}"
  cd "$srcdir/${pkgname}-${pkgver}/t"
  cd "${srcdir}/${pkgname}-${pkgver}/src"
  cd $srcdir/${pkgname}-${pkgver}/extra
  bash smoke.sh
}

package() {
  make install DESTDIR="$pkgdir"
}
EOF
git -C "$cddeep_repo" init -q || exit 1
git -C "$cddeep_repo" config user.email "t@example.com" || exit 1
git -C "$cddeep_repo" config user.name "t" || exit 1
git -C "$cddeep_repo" config commit.gpgsign false || exit 1
git -C "$cddeep_repo" add Makefile || exit 1
git -C "$cddeep_repo" commit -q -m init || exit 1
if ! (
    export AUR_DIR="$cddeep_repo/aur"
    export PROJECT_ROOT="$cddeep_repo"
    export PKGNAME=cddeeppkg
    set -o noclobber
    mode_config import "$cddeep_repo/hand/PKGBUILD" || exit 1
    load_aurgen_config || exit 1
    # shellcheck disable=SC2016 # These variables belong to makepkg.
    expected='cd "${srcdir}/${pkgname}-${pkgver}"; cd "$srcdir/${pkgname}-${pkgver}/t"; cd "${srcdir}/${pkgname}-${pkgver}/src"; cd $srcdir/${pkgname}-${pkgver}/extra; bash smoke.sh'
    if ! grep -Fq "check: '$expected'" "$cddeep_repo/aur/aurgen.install.yaml"; then
        echo "import changed a later absolute cd"
        cat "$cddeep_repo/aur/aurgen.install.yaml"
        exit 1
    fi
    if [[ "$PKG_CHECK" != "$expected" ]]; then
        echo "imported check: '$PKG_CHECK'"
        exit 1
    fi
) >|"$tmp/cddeep.out" 2>|"$tmp/cddeep.err"; then
    echo "deeper source cd import failed"
    cat "$tmp/cddeep.out" "$tmp/cddeep.err"
    exit 1
fi

# A cd with another command or word is not a standalone source-root change.
while IFS= read -r cd_line; do
    if [[ "$(_import_cd_place "$cd_line")" != other ]]; then
        echo "non-standalone cd was classified as a source directory: $cd_line"
        exit 1
    fi
done <<'EOF'
cd $srcdir/demo-1.0 && pytest
cd "$srcdir/demo-1.0" && pytest
cd $srcdir/demo-1.0 || pytest
cd $srcdir/demo-1.0; pytest
cd $srcdir/demo-1.0 | pytest
cd $srcdir/demo-1.0 extra
cd "$srcdir/demo-1.0" "extra"
cd "$srcdir/.."
cd "$srcdir/."
cd "$srcdir/demo/../tests"
cd "$srcdir/demo/./tests"
EOF
for cd_line in 'cd "$srcdir/a && b"' 'cd "$srcdir/a || b"' 'cd "$srcdir/a; b"' 'cd "$srcdir/a | b"'; do
    if [[ "$(_import_cd_place "$cd_line")" != root ]]; then
        echo "quoted source-root target was rejected: $cd_line"
        exit 1
    fi
done
# config_import holds the PKGBUILD's pkgname; the literal demo-1.0 is its source tree.
# shellcheck disable=SC2034 # read by _import_named_cd_place through dynamic scope
pkg_name=demo
for cd_line in 'cd $srcdir/demo-1.0 && pytest' 'cd "$srcdir/demo-1.0" && pytest'; do
    check_fn="$(printf 'check ()\n{\n    %s\n}\n' "$cd_line")" || exit 1
    if [[ "$(_import_check_command "$check_fn")" != pytest ]]; then
        echo "chained source-root cd lost its check command: $cd_line"
        exit 1
    fi
done

for cd_line in 'cd "$srcdir/$pkgname/tests" && pytest' 'cd $srcdir/$pkgname/tests && pytest'; do
    check_fn="$(printf 'check ()\n{\n    %s\n}\n' "$cd_line")" || exit 1
    expected='cd tests && pytest'
    [[ "$cd_line" == *'"'* ]] && expected='cd "tests" && pytest'
    if [[ "$(_import_check_command "$check_fn")" != "$expected" ]]; then
        echo "chained subdirectory cd was not relative to the source root: $cd_line"
        exit 1
    fi
done
cd_line='cd "$srcdir/../tests" && pytest'
check_fn="$(printf 'check ()\n{\n    %s\n}\n' "$cd_line")" || exit 1
if [[ "$(_import_check_command "$check_fn")" != "$cd_line" ]]; then
    echo "unrecognized chained cd was changed: $cd_line"
    exit 1
fi
# Another tree under $srcdir is not the source root, so a chained cd into it stays as written.
cd_line='cd "$srcdir/vendor" && make test'
check_fn="$(printf 'check ()\n{\n    %s\n}\n' "$cd_line")" || exit 1
if [[ "$(_import_check_command "$check_fn")" != "$cd_line" ]]; then
    echo "a chained cd into the vendor tree was dropped: $(_import_check_command "$check_fn")"
    exit 1
fi
# A -git package's tree is the repository name; a word after the name is another tree.
pkg_name=demo-git
cd_line='cd "$srcdir/demo" && make test'
check_fn="$(printf 'check ()\n{\n    %s\n}\n' "$cd_line")" || exit 1
[[ "$(_import_check_command "$check_fn")" == 'make test' ]] || { echo "the -git source tree cd was not dropped: $(_import_check_command "$check_fn")"; exit 1; }
# shellcheck disable=SC2034 # read by _import_named_cd_place through dynamic scope
pkg_name=demo
cd_line='cd "$srcdir/demo-vendor" && make test'
check_fn="$(printf 'check ()\n{\n    %s\n}\n' "$cd_line")" || exit 1
[[ "$(_import_check_command "$check_fn")" == "$cd_line" ]] || { echo "a cd into demo-vendor was dropped as the source root"; exit 1; }
unset pkg_name

# Only a package() cd into the source root may be dropped.
deeppkg_dir="$tmp/deeppkg/aur"
mkdir -p "$deeppkg_dir" "$tmp/deeppkg-home" || exit 1
for cd_line in 'cd "$srcdir/${pkgname}-${pkgver}/src"' 'cd src' 'cd -- "$srcdir/demo-1.0/src"' 'cd' 'cd "$srcdir/.."' 'cd "$srcdir/demo-1.0" && pytest'; do
    {
        printf 'pkgname=deeppkg\n\npackage() {\n  %s\n' "$cd_line"
        printf '  make install DESTDIR="$pkgdir" PREFIX=/usr\n}\n'
    } >| "$deeppkg_dir/PKGBUILD" || exit 1
    if (
        export HOME="$tmp/deeppkg-home"
        export AUR_DIR="$deeppkg_dir"
        export PROJECT_ROOT="$tmp/deeppkg"
        set -o noclobber
        mode_config import
    ) >|"$tmp/deeppkg.out" 2>|"$tmp/deeppkg.err"; then
        echo "import accepted package() $cd_line"
        exit 1
    fi
    if [[ -e "$deeppkg_dir/aurgen.install.yaml" ]]; then
        echo "refused package cd created a config"
        exit 1
    fi
    if ! grep -Fq "Cannot import $deeppkg_dir/PKGBUILD: package() changes directory with $cd_line" "$tmp/deeppkg.err"; then
        echo "failed import did not explain the package() cd"
        cat "$tmp/deeppkg.err"
        exit 1
    fi
done

# A cd into another directory under $srcdir is not the source root, so it is not dropped.
for cd_line in 'cd "$srcdir/vendor"' 'cd "$srcdir/vendor/lib"'; do
    {
        printf 'pkgname=deeppkg\n\npackage() {\n  %s\n' "$cd_line"
        printf '  make install DESTDIR="$pkgdir" PREFIX=/usr\n}\n'
    } >| "$deeppkg_dir/PKGBUILD" || exit 1
    if (
        export HOME="$tmp/deeppkg-home"
        export AUR_DIR="$deeppkg_dir"
        export PROJECT_ROOT="$tmp/deeppkg"
        set -o noclobber
        mode_config import
    ) >|"$tmp/vendorcd.out" 2>|"$tmp/vendorcd.err"; then
        echo "import dropped package() $cd_line as the source-root cd"
        exit 1
    fi
    if ! grep -Fq "package() changes directory with $cd_line" "$tmp/vendorcd.err"; then
        echo "import did not explain the package() $cd_line"
        cat "$tmp/vendorcd.err"
        exit 1
    fi
done

# Source-root cds accept trailing slashes, a failure guard, and --.
rootcd_index=0
for cd_line in 'cd "$srcdir/demo-1.0/"' 'cd "$srcdir/demo-1.0" || return' 'cd "$srcdir/demo-1.0" || exit' 'cd "$srcdir/demo-1.0" || return 1' 'cd -- "$srcdir/demo-1.0///" || exit 2'; do
    rootcd_index=$((rootcd_index + 1))
    rootcd_dir="$tmp/rootcd-$rootcd_index/aur"
    mkdir -p "$rootcd_dir" || exit 1
    {
        printf 'pkgname=demo\npkgver=1.0\npkgrel=1\npkgdesc="root cd"\n'
        printf 'arch=(any)\nurl="https://example.com/demo"\nlicense=(MIT)\n'
        printf 'check() {\n  cd "$srcdir/demo-1.0" && pytest\n}\n'
        printf 'package() {\n  %s\n' "$cd_line"
        printf '  make install DESTDIR="$pkgdir" PREFIX=/usr\n}\n'
    } >| "$rootcd_dir/PKGBUILD" || exit 1
    if ! (
        export HOME="$tmp/deeppkg-home"
        export AUR_DIR="$rootcd_dir"
        export PROJECT_ROOT="$quote_repo"
        set -o noclobber
        mode_config import || exit 1
        load_aurgen_config || exit 1
        [[ "$PKG_NAME" == demo ]] || exit 1
        [[ "$PKG_CHECK" == pytest ]] || exit 1
        [[ "${#PKG_POST_PACKAGE[@]}" -eq 0 ]] || exit 1
    ) >|"$tmp/rootcd.out" 2>|"$tmp/rootcd.err"; then
        echo "source-root package() $cd_line did not import"
        cat "$tmp/rootcd.out" "$tmp/rootcd.err"
        exit 1
    fi
done

# Turkish LC_ALL must not reject ASCII i/I in install_vars during config_import.
tr_loc="$(LC_ALL=C grep -im1 '^tr_TR\.utf-\?8$' < <(locale -a 2>/dev/null) || true)"
if [[ -n "$tr_loc" ]]; then
    tr_imp="$tmp/tr-import/aur"
    mkdir -p "$tr_imp" || exit 1
    cat >| "$tr_imp/PKGBUILD" <<'EOF'
pkgname=linux-tool
pkgver=1.0.0
pkgrel=1
pkgdesc='tr import'
arch=('any')
url='https://github.com/example/linux-tool'
license=('MIT')
package() {
  make install DESTDIR="$pkgdir" PREFIX=/usr UNITDIR=/usr/lib/systemd/system
}
EOF
    if ! (
        export LC_ALL=tr_TR.UTF-8
        export AUR_DIR="$tr_imp"
        export PROJECT_ROOT="$quote_repo"
        set -o noclobber
        mode_config import || exit 1
        load_aurgen_config || exit 1
        [[ "${#PKG_INSTALL_VARS[@]}" -eq 1 && "${PKG_INSTALL_VARS[0]}" == "UNITDIR=/usr/lib/systemd/system" ]] || exit 1
    ) >|"$tmp/tr-imp.out" 2>|"$tmp/tr-imp.err"; then
        echo "Turkish LC_ALL rejected UNITDIR install_var during config_import"
        cat "$tmp/tr-imp.out" "$tmp/tr-imp.err"
        exit 1
    fi
else
    printf 'SKIP: tr_TR.UTF-8 unavailable, Turkish-locale install_vars import rows not run\n'
fi

# A config with a commented package: header must be recognized without duplicating package:.
comment_pkg_dir="$tmp/comment-pkg-hdr/aur"
mkdir -p "$comment_pkg_dir" || exit 1
cat >| "$comment_pkg_dir/aurgen.install.yaml" <<'EOF'
package: # custom section comment
  name: existingpkg
EOF
cp "$ROOT/tests/fixtures/cleaner/hand/PKGBUILD" "$comment_pkg_dir/PKGBUILD" || exit 1
before="$(cksum "$comment_pkg_dir/aurgen.install.yaml")" || exit 1
if (
    export AUR_DIR="$comment_pkg_dir"
    export PROJECT_ROOT="$tmp/comment-pkg-hdr"
    set -o noclobber
    mode_config import
) >"$tmp/comment-pkg-hdr.out" 2>"$tmp/comment-pkg-hdr.err"; then
    echo "import overwrote a config with commented package: # header"
    exit 1
fi
after="$(cksum "$comment_pkg_dir/aurgen.install.yaml")" || exit 1
if [[ "$before" != "$after" ]]; then
    echo "config with commented package: header was modified"
    exit 1
fi

# A singleton pkgname array round-trips, and pkgdesc folds CR/LF sequences into single spaces.
ml_dir="$tmp/multiline-desc/aur"
mkdir -p "$ml_dir" || exit 1
cat >| "$ml_dir/PKGBUILD" <<'EOF'
pkgname=(multiline-demo)
pkgver=1.0.0
pkgrel=1
pkgdesc=$'First line\r\n\nsecond'\''s line'
arch=('any')
url='https://github.com/example/multiline-demo'
license=('MIT')
package() {
  make install DESTDIR="$pkgdir" PREFIX=/usr
}
EOF
if ! (
    export AUR_DIR="$ml_dir"
    export PROJECT_ROOT="$quote_repo"
    set -o noclobber
    mode_config import || exit 1
    load_aurgen_config || exit 1
    [[ "$PKG_NAME" == "multiline-demo" ]] || exit 1
    [[ "$PKG_DESCRIPTION" == "First line second's line" ]] || exit 1
) >|"$tmp/ml-desc.out" 2>|"$tmp/ml-desc.err"; then
    echo "multi-line pkgdesc did not round-trip cleanly through config_import + load_aurgen_config"
    cat "$tmp/ml-desc.out" "$tmp/ml-desc.err"
    cat "$ml_dir/aurgen.install.yaml" 2>/dev/null || true
    exit 1
fi

# url (only when differing from origin), epoch, replaces, groups, and options round-trip through config_import.
meta_repo="$tmp/meta-import"
mkdir -p "$meta_repo/aur" || exit 1
git -C "$meta_repo" init -q || exit 1
git -C "$meta_repo" remote add origin https://github.com/example/meta-import.git || exit 1
cat >| "$meta_repo/aur/PKGBUILD" <<'EOF'
pkgname=meta-import
pkgver=1.0.0
pkgrel=1
epoch=3
pkgdesc='metadata import'
arch=('any')
url='https://example.org/meta-import'
license=('MIT')
replaces=('old-meta<1.0')
groups=('meta-a' 'meta-b')
validpgpkeys=('0123456789ABCDEF0123456789ABCDEF01234567')
options=('!lto' '!debug')
package() {
  make install DESTDIR="$pkgdir" PREFIX=/usr
}
EOF
if ! (
    export AUR_DIR="$meta_repo/aur"
    export PROJECT_ROOT="$meta_repo"
    set -o noclobber
    mode_config import || exit 1
    load_aurgen_config || exit 1
    [[ "$PKG_URL" == "https://example.org/meta-import" ]] || exit 1
    [[ "$PKG_EPOCH" == "3" ]] || exit 1
    [[ "${PKG_REPLACES[*]}" == "old-meta<1.0" ]] || exit 1
    [[ "${PKG_GROUPS[*]}" == "meta-a meta-b" ]] || exit 1
    [[ "$PKG_GPG_KEY" == "0123456789ABCDEF0123456789ABCDEF01234567" ]] || exit 1
    [[ "${PKG_OPTIONS[*]}" == "!lto !debug" ]] || exit 1
) >|"$tmp/meta-imp.out" 2>|"$tmp/meta-imp.err"; then
    echo "url/epoch/replaces/groups/options failed config_import round-trip"
    cat "$tmp/meta-imp.out" "$tmp/meta-imp.err"
    exit 1
fi

# prepare() commands import into package.prepare without the source-root cd;
# a cd elsewhere stops the import, and no prepare() means no prepare key.
prep_repo="$tmp/prep-import"
mkdir -p "$prep_repo/aur" || exit 1
git -C "$prep_repo" init -q || exit 1
git -C "$prep_repo" remote add origin https://github.com/example/prep-import.git || exit 1
write_prep_pkgbuild() {
    {
        printf '%s\n' 'pkgname=prep-import' 'pkgver=1.0.0' 'pkgrel=1' "pkgdesc='prepare import'" "arch=('any')" "license=('MIT')"
        [[ -n "$1" ]] && printf 'prepare() {\n%s\n}\n' "$1"
        printf '%s\n' 'package() {' '  make install DESTDIR="$pkgdir" PREFIX=/usr' '}'
    } >| "$prep_repo/aur/PKGBUILD"
    rm -f "$prep_repo/aur/aurgen.install.yaml"
}

assert_sources_rejected() {
    local message entry
    printf '# Existing config\n' >| "$prep_repo/aur/aurgen.install.yaml" || exit 1
    if message="$(
        export AUR_DIR="$prep_repo/aur" PROJECT_ROOT="$prep_repo"
        mode_config import 2>&1
    )"; then
        echo "import accepted unsupported sources: $*"
        exit 1
    fi
    for entry in "$@"; do
        [[ "$message" == *"$entry"* ]] || { echo "missing source $entry in: $message"; exit 1; }
    done
    cmp -s "$prep_repo/aur/aurgen.install.yaml" <(printf '# Existing config\n') || { echo "rejected sources changed the config"; exit 1; }
}

# The archive supplies the tree, but prepare() also needs a patch in $srcdir.
write_prep_pkgbuild '  cd "$srcdir/$pkgname-$pkgver"
  patch -Np1 -i ../fix.patch'
cat >> "$prep_repo/aur/PKGBUILD" <<'EOF'
arch=(x86_64 aarch64)
archive="https://github.com/example/prep-import/archive/refs/tags/v$pkgver.tar.gz"
vendor="https://github.com/example/vendor/archive/refs/tags/v$pkgver.tar.gz"
source=(fix.patch "$vendor" "$pkgname-$pkgver.tar.gz::$archive" "$archive.sig")
source+=("extra.patch::https://example.invalid/extra.patch")
source_aarch64=('arm tuning.patch')
source_x86_64=(x86.conf)
EOF
assert_sources_rejected fix.patch 'https://github.com/example/vendor/archive/refs/tags/v1.0.0.tar.gz' \
    v1.0.0.tar.gz.sig 'extra.patch::https://example.invalid/extra.patch' 'arm tuning.patch' x86.conf

# A release can regenerate one tarball and its matching detached signature.
for ext in '' .sig .asc; do
    write_prep_pkgbuild ''
    cat >> "$prep_repo/aur/PKGBUILD" <<'EOF'
asset="$pkgname-$pkgver.tar.gz"
url="https://github.com/upstream/prep-import"
source_url="$url/releases/download/v$pkgver/$asset"
source=("$source_url")
EOF
    if [[ -n "$ext" ]]; then
        printf 'source=("$asset%s::$source_url%s" "${source[@]}")\n' "$ext" "$ext" >> "$prep_repo/aur/PKGBUILD"
    fi
    if ! message="$(
        export AUR_DIR="$prep_repo/aur" PROJECT_ROOT="$prep_repo"
        mode_config import 2>&1 && load_aurgen_config && [[ "$PKG_SOURCE" == release ]]
    )"; then
        echo "could not import a release tarball with signature extension '$ext'"
        echo "$message"
        exit 1
    fi
done

# Neither an unrelated signature nor an architecture-specific companion is regenerated.
write_prep_pkgbuild ''
cat >> "$prep_repo/aur/PKGBUILD" <<'EOF'
asset="$pkgname-$pkgver.tar.gz"
source=("$asset" "different.sig::$asset.sig" "https://example.invalid/$asset.asc")
source_aarch64=("$asset.sig")
EOF
assert_sources_rejected 'different.sig::prep-import-1.0.0.tar.gz.sig' \
    'https://example.invalid/prep-import-1.0.0.tar.gz.asc' 'source_aarch64 entry prep-import-1.0.0.tar.gz.sig'

# Generation writes no per-architecture metadata arrays, so such a recipe is refused
# instead of losing the dependency; a variable named after no arch entry is ignored.
write_prep_pkgbuild ''
cat >> "$prep_repo/aur/PKGBUILD" <<'EOF'
arch=(x86_64 aarch64)
depends_note='not an architecture'
EOF
cp "$prep_repo/aur/PKGBUILD" "$tmp/arch-fields.PKGBUILD" || exit 1
for field in depends makedepends checkdepends optdepends conflicts provides replaces; do
    cp "$tmp/arch-fields.PKGBUILD" "$prep_repo/aur/PKGBUILD" || exit 1
    printf '%s_aarch64=(arm-only)\n' "$field" >> "$prep_repo/aur/PKGBUILD"
    assert_sources_rejected "${field}_aarch64 cannot be regenerated"
done
cp "$tmp/arch-fields.PKGBUILD" "$prep_repo/aur/PKGBUILD" || exit 1
printf '%s\n' 'depends_x86_64=(lib32-glibc)' >> "$prep_repo/aur/PKGBUILD"
assert_sources_rejected depends_x86_64
cp "$tmp/arch-fields.PKGBUILD" "$prep_repo/aur/PKGBUILD" || exit 1
rm -f "$prep_repo/aur/aurgen.install.yaml"
if ! message="$(
    export AUR_DIR="$prep_repo/aur" PROJECT_ROOT="$prep_repo"
    mode_config import 2>&1 && load_aurgen_config && [[ "${PKG_ARCH[*]}" == "x86_64 aarch64" ]]
)"; then
    echo "a recipe without per-architecture arrays did not import"
    echo "$message"
    exit 1
fi

write_prep_pkgbuild '  cd "$srcdir/$pkgname-$pkgver"
  patch -Np1 -i ../fix.patch
  cd docs'
if ! (
    export AUR_DIR="$prep_repo/aur" PROJECT_ROOT="$prep_repo"
    set -o noclobber
    mode_config import || exit 1
    load_aurgen_config || exit 1
    [[ "${#PKG_PREPARE[@]}" == 2 && "${PKG_PREPARE[0]}" == "patch -Np1 -i ../fix.patch" && "${PKG_PREPARE[1]}" == "cd docs" ]] || { declare -p PKG_PREPARE; exit 1; }
) >|"$tmp/prep-imp.out" 2>|"$tmp/prep-imp.err"; then
    echo "prepare() did not import into package.prepare"
    cat "$tmp/prep-imp.out" "$tmp/prep-imp.err" "$prep_repo/aur/aurgen.install.yaml"
    exit 1
fi
# The literal package directory is the source root in prepare() too, as in check() and package().
write_prep_pkgbuild '  cd "$srcdir/prep-import-1.0.0"
  patch -Np1 -i ../fix.patch'
if ! (
    export AUR_DIR="$prep_repo/aur" PROJECT_ROOT="$prep_repo"
    set -o noclobber
    mode_config import || exit 1
    load_aurgen_config || exit 1
    [[ "${#PKG_PREPARE[@]}" == 1 && "${PKG_PREPARE[0]}" == "patch -Np1 -i ../fix.patch" ]] || { declare -p PKG_PREPARE; exit 1; }
) >|"$tmp/prep-lit.out" 2>|"$tmp/prep-lit.err"; then
    echo "prepare() with the literal package directory did not import"
    cat "$tmp/prep-lit.out" "$tmp/prep-lit.err"
    exit 1
fi
for bad_cd in 'cd /tmp' 'cd ../other'; do
    write_prep_pkgbuild "  cd \"\$srcdir/\$pkgname-\$pkgver\"
  $bad_cd
  patch -Np1 -i ../fix.patch"
    if (
        export AUR_DIR="$prep_repo/aur" PROJECT_ROOT="$prep_repo"
        mode_config import
    ) >|"$tmp/prep-bad.out" 2>|"$tmp/prep-bad.err"; then
        echo "prepare() with $bad_cd was imported"
        exit 1
    fi
    grep -Fq "prepare() changes directory with $bad_cd" "$tmp/prep-bad.err" || { echo "missing prepare() cd message for $bad_cd"; cat "$tmp/prep-bad.err"; exit 1; }
done
# makepkg starts prepare() and package() in $srcdir, so a relative first cd into the
# source tree and DESTDIR="$pkgdir/" import like the $srcdir and $pkgdir spellings.
write_rel_pkgbuild() {
    {
        printf '%s\n' 'pkgname=prep-import' 'pkgver=1.0.0' 'pkgrel=1' "pkgdesc='relative cd'" "arch=('any')" "license=('MIT')" \
            'source=("$pkgname-$pkgver.tar.gz::https://github.com/example/prep-import/archive/refs/tags/v$pkgver.tar.gz")'
        printf 'prepare() {\n  %s\n  patch -Np1 -i ../fix.patch\n  cd docs\n}\n' "$1"
        printf 'package() {\n  %s\n  make DESTDIR=%s PREFIX=/usr install\n  install -Dm644 LICENSE "$pkgdir/usr/share/licenses/$pkgname/LICENSE"\n}\n' "$1" "$2"
    } >| "$prep_repo/aur/PKGBUILD"
    rm -f "$prep_repo/aur/aurgen.install.yaml"
}
write_rel_pkgbuild 'cd "$srcdir/$pkgname-$pkgver"' '"$pkgdir"'
if ! (
    export AUR_DIR="$prep_repo/aur" PROJECT_ROOT="$prep_repo"
    mode_config import || exit 1
    load_aurgen_config || exit 1
    [[ "$PKG_SOURCE" == archive && "${#PKG_POST_PACKAGE[@]}" == 1 ]] || exit 1
    [[ "${#PKG_PREPARE[@]}" == 2 && "${PKG_PREPARE[1]}" == "cd docs" ]] || exit 1
) >|"$tmp/rel.out" 2>|"$tmp/rel.err"; then
    echo "the \$srcdir spelling of an archive recipe did not import"
    cat "$tmp/rel.out" "$tmp/rel.err"
    exit 1
fi
cp "$prep_repo/aur/aurgen.install.yaml" "$tmp/rel-expected.yaml" || exit 1
for rel_case in 'cd "$pkgname-$pkgver"@"$pkgdir/"' 'cd "${pkgname}-${pkgver}/"@"${pkgdir}/"' \
    'cd $pkgname-$pkgver@$pkgdir/' 'cd -- prep-import-1.0.0 || exit 1@"$pkgdir"'; do
    write_rel_pkgbuild "${rel_case%@*}" "${rel_case#*@}"
    if ! (
        export AUR_DIR="$prep_repo/aur" PROJECT_ROOT="$prep_repo"
        mode_config import
    ) >|"$tmp/rel.out" 2>|"$tmp/rel.err"; then
        echo "a relative source-root cd did not import: $rel_case"
        cat "$tmp/rel.out" "$tmp/rel.err"
        exit 1
    fi
    if ! diff "$tmp/rel-expected.yaml" "$prep_repo/aur/aurgen.install.yaml"; then
        echo "a relative source-root cd imported another package: section: $rel_case"
        exit 1
    fi
done
# GitHub's short tag-archive URL downloads the refs/tags tarball, so it imports as the
# same package: section and generation writes the refs/tags URL for it.
for short_tag in 'v$pkgver' '$pkgver'; do
    write_rel_pkgbuild 'cd "$srcdir/$pkgname-$pkgver"' '"$pkgdir"'
    printf 'source=("$pkgname-$pkgver.tar.gz::https://github.com/example/prep-import/archive/%s.tar.gz")\n' "$short_tag" >> "$prep_repo/aur/PKGBUILD"
    if ! (
        export AUR_DIR="$prep_repo/aur" PROJECT_ROOT="$prep_repo"
        mode_config import
    ) >|"$tmp/short.out" 2>|"$tmp/short.err"; then
        echo "a short tag-archive URL did not import: $short_tag"
        cat "$tmp/short.out" "$tmp/short.err"
        exit 1
    fi
    if ! diff "$tmp/rel-expected.yaml" "$prep_repo/aur/aurgen.install.yaml"; then
        echo "a short tag-archive URL imported another package: section: $short_tag"
        exit 1
    fi
done
# Only the first cd is relative to $srcdir: after another cd the same words name a
# subdirectory, so dropping that cd would run the next lines in the wrong directory.
for rel_case in 'package@cd "$srcdir"' 'package@cd "$pkgname-$pkgver"' 'prepare@cd "$pkgname-$pkgver"'; do
    write_prep_pkgbuild ''
    printf '%s() {\n  %s\n  cd "$pkgname"\n  make install DESTDIR="$pkgdir/" PREFIX=/usr\n}\n' \
        "${rel_case%%@*}" "${rel_case#*@}" >> "$prep_repo/aur/PKGBUILD"
    if (
        export AUR_DIR="$prep_repo/aur" PROJECT_ROOT="$prep_repo"
        mode_config import
    ) >|"$tmp/rel.out" 2>|"$tmp/rel.err"; then
        echo "a second relative cd was dropped as the source root: $rel_case"
        exit 1
    fi
    grep -Fq "${rel_case%%@*}() changes directory with cd \"\$pkgname\"" "$tmp/rel.err" || { echo "missing second cd message: $rel_case"; cat "$tmp/rel.err"; exit 1; }
done
# An archive source gets a generated cd before every prepare line: a command
# before the PKGBUILD's own cd, or a cd back to the root after a sub cd,
# would run elsewhere, so both stop the import.
for bad_prep in 'patch -Np1 -d "$pkgname-$pkgver" -i ../fix.patch|before it enters the source tree' \
    'cd "$srcdir/$pkgname-$pkgver/sub"
  ./gen.sh
  cd "$srcdir/$pkgname-$pkgver"
  sed -i s/a/b/ Makefile|changes directory with cd "$srcdir/$pkgname-$pkgver"' \
    'cd "$srcdir/$pkgname-$pkgver"
  cd a
  cd b|changes directory with cd b' \
    'cd "$srcdir"
  bsdtar -xf extra.tar.gz
  cd "$srcdir/$pkgname-$pkgver"|changes directory with cd "$srcdir"' \
    'cd vendor
  make|changes directory with cd vendor' \
    'cd "$srcdir/vendor"
  make|changes directory with cd "$srcdir/vendor"' \
    'cd "$srcdir/vendor/lib"
  make|changes directory with cd "$srcdir/vendor/lib"'; do
    write_prep_pkgbuild "  ${bad_prep%%|*}"
    sed -i '/^license=/a source=("https://github.com/example/prep-import/archive/refs/tags/v$pkgver.tar.gz")' "$prep_repo/aur/PKGBUILD"
    if (
        export AUR_DIR="$prep_repo/aur" PROJECT_ROOT="$prep_repo"
        mode_config import
    ) >|"$tmp/prep-bad.out" 2>|"$tmp/prep-bad.err"; then
        echo "archive prepare() was imported: ${bad_prep%%|*}"
        exit 1
    fi
    grep -Fq "${bad_prep#*|}" "$tmp/prep-bad.err" || { echo "missing '${bad_prep#*|}'"; cat "$tmp/prep-bad.err"; exit 1; }
done
write_prep_pkgbuild ''
if ! (
    export AUR_DIR="$prep_repo/aur" PROJECT_ROOT="$prep_repo"
    mode_config import || exit 1
    load_aurgen_config || exit 1
    (( ${#PKG_PREPARE[@]} == 0 )) || exit 1
    ! grep -q '^  prepare:' "$AUR_DIR/aurgen.install.yaml"
) >|"$tmp/prep-none.out" 2>|"$tmp/prep-none.err"; then
    echo "a PKGBUILD without prepare() imported a prepare key"
    cat "$tmp/prep-none.out" "$tmp/prep-none.err"
    exit 1
fi

# validpgpkeys: spaces are removed, and the first valid fingerprint becomes gpg_key.
vpk_repo="$tmp/vpk-import"
mkdir -p "$vpk_repo/aur"
git -C "$vpk_repo" init -q
git -C "$vpk_repo" remote add origin https://github.com/example/vpk-import.git
for vpk_case in "'0123 4567 89AB CDEF 0123 4567 89AB CDEF 0123 4567'|0123456789ABCDEF0123456789ABCDEF01234567" \
    "'not-a-key' 'FEDCBA9876543210FEDCBA9876543210FEDCBA98'|FEDCBA9876543210FEDCBA9876543210FEDCBA98"; do
    printf '%s\n' 'pkgname=vpk-import' 'pkgver=1.0.0' 'pkgrel=1' "arch=('any')" "license=('MIT')" "validpgpkeys=(${vpk_case%%|*})" \
        'package() {' '  make install DESTDIR="$pkgdir" PREFIX=/usr' '}' >| "$vpk_repo/aur/PKGBUILD"
    rm -f "$vpk_repo/aur/aurgen.install.yaml"
    if ! (
        export AUR_DIR="$vpk_repo/aur" PROJECT_ROOT="$vpk_repo"
        mode_config import || exit 1
        load_aurgen_config || exit 1
        [[ "$PKG_GPG_KEY" == "${vpk_case#*|}" ]] || { echo "gpg_key: [$PKG_GPG_KEY]"; exit 1; }
    ) >|"$tmp/vpk.out" 2>|"$tmp/vpk.err"; then
        echo "validpgpkeys (${vpk_case%%|*}) did not import ${vpk_case#*|}"
        cat "$tmp/vpk.out" "$tmp/vpk.err"
        exit 1
    fi
done

# Arch puts assignments before the install target. A custom prefix must still
# override the generated default after import.
archmake_repo="$tmp/repo-archmake"
mkdir -p "$archmake_repo/hand" "$archmake_repo/aur" "$tmp/archmake-home" "$tmp/archmake-bin" || exit 1
printf '#!/bin/bash\nexit 1\n' >| "$tmp/archmake-bin/gh" || exit 1
chmod +x "$tmp/archmake-bin/gh" || exit 1
printf 'all:\n\t@true\ninstall:\n\t@true\n' >| "$archmake_repo/Makefile" || exit 1
cat >| "$archmake_repo/hand/PKGBUILD" <<'EOF'
pkgname=archmakepkg
pkgver=1.0.0
pkgrel=1
pkgdesc='variables before install'
arch=('any')
url='https://example.com/archmakepkg'
license=('MIT')

package() {
  make UNITDIR=/usr/lib/systemd/system PREFIX='/opt/demo' DESTDIR="${pkgdir}" install
}
EOF
git -C "$archmake_repo" init -q || exit 1
git -C "$archmake_repo" config user.email "t@example.com" || exit 1
git -C "$archmake_repo" config user.name "t" || exit 1
git -C "$archmake_repo" config commit.gpgsign false || exit 1
git -C "$archmake_repo" add Makefile || exit 1
git -C "$archmake_repo" commit -q -m init || exit 1
if ! (
    export PATH="$tmp/archmake-bin:$PATH"
    export HOME="$tmp/archmake-home"
    export AUR_DIR="$archmake_repo/aur"
    export PROJECT_ROOT="$archmake_repo"
    export PKGNAME=archmakepkg
    set -o noclobber
    mode_config import "$archmake_repo/hand/PKGBUILD" || exit 1
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    if [[ "${#PKG_INSTALL_VARS[@]}" -ne 2 || "${PKG_INSTALL_VARS[0]}" != "UNITDIR=/usr/lib/systemd/system" ||
          "${PKG_INSTALL_VARS[1]}" != "PREFIX=/opt/demo" ]]; then
        echo "install_vars before install lost UNITDIR or the custom PREFIX"
        printf '%s\n' "${PKG_INSTALL_VARS[@]}"
        exit 1
    fi
    if ! grep -Fq 'UNITDIR=/usr/lib/systemd/system' "$archmake_repo/aur/aurgen.install.yaml"; then
        echo "generated config lost UNITDIR"
        exit 1
    fi
    gen_pkgbuild0 || exit 1
    bash -n "$archmake_repo/aur/PKGBUILD.0" || exit 1
    if ! grep -Fxq '    make install DESTDIR="$pkgdir" PREFIX=/usr UNITDIR=/usr/lib/systemd/system PREFIX=/opt/demo' "$archmake_repo/aur/PKGBUILD.0"; then
        echo "PKGBUILD.0 lost PREFIX, DESTDIR, or UNITDIR"
        exit 1
    fi
) >|"$tmp/archmake.out" 2>|"$tmp/archmake.err"; then
    echo "import of make variables before install failed"
    cat "$tmp/archmake.err"
    exit 1
fi

# A final /usr assignment restores the default after an explicit custom prefix.
prefix_fn=$'package ()\n{\n  make install PREFIX=/opt/demo PREFIX=/usr\n}'
if [[ "$(_import_package_tail "$prefix_fn" PKGBUILD)" != $'V PREFIX=/opt/demo\nV PREFIX=/usr' ]]; then
    echo "import lost the final PREFIX=/usr override"
    exit 1
fi

# Matching GitHub origin url does not emit a redundant url: line in imported YAML.
same_repo="$tmp/same-url-import"
mkdir -p "$same_repo/aur" || exit 1
git -C "$same_repo" init -q || exit 1
git -C "$same_repo" remote add origin https://github.com/example/same-url-import.git || exit 1
cat >| "$same_repo/aur/PKGBUILD" <<'EOF'
pkgname=same-url-import
pkgver=1.0.0
pkgrel=1
pkgdesc='same url'
arch=('any')
url='https://github.com/example/same-url-import'
license=('MIT')
package() {
  make install DESTDIR="$pkgdir" PREFIX=/usr
}
EOF
if ! (
    export AUR_DIR="$same_repo/aur"
    export PROJECT_ROOT="$same_repo"
    set -o noclobber
    mode_config import || exit 1
    load_aurgen_config || exit 1
    [[ -z "$PKG_URL" ]] || exit 1
) >|"$tmp/same-imp.out" 2>|"$tmp/same-imp.err"; then
    echo "matching origin url unexpectedly emitted url: during config_import"
    cat "$tmp/same-imp.out" "$tmp/same-imp.err"
    exit 1
fi
