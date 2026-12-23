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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-release-tarball.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
unset RELEASE AURGEN_LIB_DIR AURGEN_CONFIG_FILE GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO \
    AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

fail() {
    echo "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        echo "--- $2 ---"
        cat "$2"
    fi
    exit 1
}

repo="$tmp/repo"
mkdir -p "$repo" "$HOME"
git -C "$repo" init -q
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" config commit.gpgsign false
git -C "$repo" config tag.gpgsign false
printf 'tagged\n' > "$repo/src.txt"
printf 'readme\n' > "$repo/README.md"
printf 'cafe\n' > "$repo/café.txt"
touch "$repo/-n" "$repo/-e"
git -C "$repo" add -- src.txt README.md café.txt -n -e
git -C "$repo" commit -q -m init
git -C "$repo" tag v1.0.0
printf 'later\n' > "$repo/src.txt"
printf 'extra\n' > "$repo/extra.txt"
git -C "$repo" add src.txt extra.txt
git -C "$repo" commit -q -m later
printf 'dirty\n' > "$repo/src.txt"

export PROJECT_ROOT="$repo"
export LIB_INSTALL_DIR="$ROOT/lib"
export AURGEN_ERROR_LOG="$tmp/err.log"
export color_enabled=0
: > "$AURGEN_ERROR_LOG"

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/gen-pkgbuild0.sh
source "$ROOT/lib/gen-pkgbuild0.sh"
# shellcheck source=../lib/modes/aur.sh
source "$ROOT/lib/modes/aur.sh"
# gen-pkgbuild0.sh enables set -e; this file reports failures itself.
set +e

epoch=$(git -C "$repo" show -s --format=%ct v1.0.0)
export ARCHIVE_MTIME="--mtime=@${epoch}"

out1="$tmp/a.tar.gz"
out2="$tmp/b.tar.gz"
if ! aur_create_tarball v1.0.0 "$out1"; then
    fail "first archive failed" "$AURGEN_ERROR_LOG"
fi
if ! aur_create_tarball v1.0.0 "$out2"; then
    fail "second archive failed" "$AURGEN_ERROR_LOG"
fi
if ! cmp -s "$out1" "$out2"; then
    fail "two runs of the same ref differ"
fi

listing=$(tar -tzf "$out1")
if [[ "$listing" != "-e
-n
café.txt
src.txt" ]]; then
    fail "tarball should be the flat filtered tag, got: ${listing}"
fi

extract="$tmp/extract"
mkdir -p "$extract"
tar -xzf "$out1" -C "$extract"
if [[ "$(cat "$extract/src.txt")" != "tagged" ]]; then
    fail "extracted file is not the tagged content" "$extract/src.txt"
fi
if [[ "$(cat "$extract/café.txt")" != "cafe" ]]; then
    fail "extracted non-ASCII path is not the tagged content" "$extract/café.txt"
fi

# lib/aur-archive.sh is a leaf: it refuses direct execution, loads without mode_aur or
# the recipe verifier, and finds project-metadata.sh beside itself under every
# LIB_INSTALL_DIR state, producing the same bytes as the tarball built through aur.sh.
if bash "$ROOT/lib/aur-archive.sh" >/dev/null 2>&1; then
    fail "executing lib/aur-archive.sh directly should fail"
fi
mkdir -p "$tmp/nolib"
for lib_state in unset "$ROOT/lib" "$tmp/nolib"; do
    leaf_out="$tmp/leaf-${lib_state//\//_}.tar.gz"
    leaf_err="$tmp/leaf-${lib_state//\//_}.err"
    leaf_env=(env -u LIB_INSTALL_DIR)
    [[ "$lib_state" == unset ]] || leaf_env+=("LIB_INSTALL_DIR=$lib_state")
    if ! "${leaf_env[@]}" bash -c '
            set -u
            source "$1/lib/helpers.sh" || exit 1
            source "$1/lib/aur-archive.sh" || exit 1
            for fn in aurgen_write_artifact aur_create_tarball _aur_load_source_filter \
                aurgen_select_archive_files _aur_paths_fit_argv _aur_build_archive_exclusions _aur_write_tarball; do
                declare -F "$fn" >/dev/null || { echo "missing $fn"; exit 1; }
            done
            for fn in mode_aur aur_save_install_baseline _aur_make_check_dir filter_pkgbuild_sources; do
                if declare -F "$fn" >/dev/null; then echo "unexpected $fn"; exit 1; fi
            done
            aur_create_tarball v1.0.0 "$2"
        ' _ "$ROOT" "$leaf_out" > "$leaf_err" 2>&1; then
        fail "standalone lib/aur-archive.sh failed with LIB_INSTALL_DIR=${lib_state}" "$leaf_err"
    fi
    cmp -s "$out1" "$leaf_out" || fail "standalone lib/aur-archive.sh tarball differs with LIB_INSTALL_DIR=${lib_state}"
done

(
    dest="$tmp/failed-archives"
    mkdir "$dest"
    cp -- "$out1" "$dest/previous.tar.gz"
    _AURGEN_RUN_ARTIFACTS=()
    gzip() { cat >/dev/null; printf 'partial archive\n'; return 1; }
    for archive in "$dest/new.tar.gz" "$dest/previous.tar.gz"; do
        if aur_create_tarball v1.0.0 "$archive"; then
            fail "a failed compressor should fail the archive"
        fi
    done
    [[ ! -e "$dest/new.tar.gz" ]] || fail "a failed compressor left a partial release archive"
    unset -f gzip
    mv() { return 1; }
    if aur_create_tarball HEAD "$dest/previous.tar.gz"; then
        fail "a failed rename should fail the archive"
    fi
    cmp -s "$out1" "$dest/previous.tar.gz" || fail "archive failure changed the previous release archive"
    [[ -z "$(find "$dest" -mindepth 1 ! -name previous.tar.gz -print -quit)" ]] || fail "archive failure left a file behind"
    (( ${#_AURGEN_RUN_ARTIFACTS[@]} == 0 )) || fail "a failed archive was registered for recovery"
) || exit 1

filter_pkgbuild_sources() { cat >/dev/null; }
empty="$tmp/empty.tar.gz"
if ! TAR_OPTIONS=--gzip aur_create_tarball v1.0.0 "$empty"; then
    fail "empty filtered archive failed" "$AURGEN_ERROR_LOG"
fi
empty_listing=$(gzip -dc "$empty" | tar -tf -) || fail "empty filtered archive is not a single-compressed valid tar"
if [[ -n "$empty_listing" ]]; then
    fail "filtered-out tree should not be archived, got: ${empty_listing}"
fi

# A failed listing must not become an empty archive that aur signs and uploads.
missing="$tmp/missing.tar.gz"
if aur_create_tarball no-such-ref "$missing" 2>/dev/null; then
    fail "a missing ref should fail the archive"
fi
[[ ! -e "$missing" ]] || fail "a missing ref left an archive behind"
filter_pkgbuild_sources() { cat >/dev/null; return 1; }
failed="$tmp/failed-filter.tar.gz"
if aur_create_tarball v1.0.0 "$failed"; then
    fail "a failing source filter should fail the archive"
fi
[[ ! -e "$failed" ]] || fail "a failing source filter left an archive behind"

# A leading ":" and a "*" in a selected name must match literally.
printf 'c\n' > "$repo/:colon.txt"
printf 's\n' > "$repo/star*.txt"
printf 'x\n' > "$repo/starX.txt"
printf 'q\n' > "$repo/quote\"q.txt"
mkdir -p "$repo/tools/dropped" "$repo/outer/ignored"
printf '%s\n' 'tools/version export-subst' 'tools/ignored export-ignore' 'outer/ignored export-ignore' > "$repo/.gitattributes"
printf '%s\n' '$Format:%H$' > "$repo/tools/version"
chmod +x "$repo/tools/version"
ln -s version "$repo/tools/link"
: > "$repo/tools/ignored"
: > "$repo/tools/dropped/file"
: > "$repo/outer/ignored/file"
: > "$repo/outer/dropped"
git -C "$repo" add -- ':(literal):colon.txt' ':(literal)star*.txt' starX.txt 'quote"q.txt' .gitattributes tools outer
git -C "$repo" commit -q -m names
git -C "$repo" tag v2.0.0
filter_pkgbuild_sources() {
    grep -vxF -e 'starX.txt' -e 'src.txt' -e 'extra.txt' -e 'README.md' -e 'café.txt' -e '.gitattributes' \
        -e 'tools/dropped/file' -e 'outer/dropped'
}
names="$tmp/names.tar.gz"
# Exercise the restricted packaging PATH from test-doctor.sh and a caller's tar exclusion.
archive_bin="$tmp/archive-bin"
mkdir "$archive_bin"
for cmd in awk cat dirname git grep gzip head mktemp mv perl rm tail tar tr wc; do
    ln -s "$(command -v "$cmd")" "$archive_bin/$cmd" || exit 1
done
if ! PATH="$archive_bin" TAR_OPTIONS=--exclude=starX.txt aur_create_tarball v2.0.0 "$names"; then
    fail "archive with literal names failed" "$AURGEN_ERROR_LOG"
fi
# Published assets are compared byte for byte, including Git's headers, modes and timestamps.
git --literal-pathspecs -C "$repo" archive --format=tar "$ARCHIVE_MTIME" v2.0.0 -- \
    -e -n :colon.txt 'quote"q.txt' 'star*.txt' tools/ignored tools/link tools/version outer/ignored/file |
    gzip -n | cmp - "$names" || fail "archive differs from Git's literal selection"

(
    # On Linux this limits argv to 128 KiB. Build the tree without populating a worktree.
    ulimit -S -s 512 || exit 1
    awk 'BEGIN { for (i = 0; i < 700; i++) printf "%0200d\n", i }' > "$tmp/large.paths"
    (( $(wc -c < "$tmp/large.paths") > $(getconf ARG_MAX) )) || fail "selection fits in argv"
    blob=$(git -C "$repo" rev-parse v1.0.0:src.txt) || exit 1
    tree=$( { cat "$tmp/large.paths"; echo skip.txt; } |
        sed "s/^/100644 blob $blob\t/" | git -C "$repo" mktree) || exit 1
    filter_pkgbuild_sources() { grep -vxF skip.txt; }
    for archive in "$tmp/large-a.tar.gz" "$tmp/large-b.tar.gz"; do
        aur_create_tarball "$tree" "$archive" || fail "archive of oversized selection failed"
    done
    tar -tzf "$tmp/large-a.tar.gz" | cmp - "$tmp/large.paths" || fail "oversized selection differs in content or order"
    cmp -s "$tmp/large-a.tar.gz" "$tmp/large-b.tar.gz" || fail "repeated oversized archives differ"
) || exit 1

# An earlier excluded %(describe) file, a large excluded blob and PERL_UNICODE=S must not
# consume %(describe), spill excluded blobs into scratch, or skew multibyte tar padding,
# both when selected paths fit in argv and when private exclusion rules are used.
(
    direct_repo="$tmp/direct-selection"
    mkdir -p "$direct_repo/tools/dropped" "$direct_repo/outer/ignored"
    git -C "$direct_repo" init -q
    git -C "$direct_repo" config user.email "t@example.com"
    git -C "$direct_repo" config user.name "t"
    git -C "$direct_repo" config commit.gpgsign false
    git -C "$direct_repo" config tag.gpgsign false
    printf '%s\n' \
        'a-excluded.txt export-subst -export-ignore' \
        'z-describe.txt export-subst' \
        'tools/version export-subst' \
        'tools/ignored export-ignore' \
        'outer/ignored export-ignore' > "$direct_repo/.gitattributes"
    printf '%s\n' 'tools/info-subst export-subst' 'a-excluded.txt -export-ignore' > "$direct_repo/.git/info/attributes"
    printf '$Format:%%(describe)$\n' > "$direct_repo/a-excluded.txt"
    printf '$Format:%%(describe)$\n' > "$direct_repo/z-describe.txt"
    printf 'café naïve résumé 日本語\n' > "$direct_repo/café.txt"
    printf '$Format:%%H$\n' > "$direct_repo/tools/version"
    printf '$Format:%%H$\n' > "$direct_repo/tools/info-subst"
    chmod +x "$direct_repo/tools/version"
    ln -s version "$direct_repo/tools/link"
    : > "$direct_repo/tools/ignored"
    : > "$direct_repo/tools/dropped/file"
    : > "$direct_repo/outer/ignored/file"
    : > "$direct_repo/outer/dropped"
    head -c 4194304 /dev/zero > "$direct_repo/big-excluded.bin"
    git -C "$direct_repo" add -- .gitattributes a-excluded.txt big-excluded.bin café.txt z-describe.txt tools outer
    GIT_AUTHOR_DATE="@1700003000" GIT_COMMITTER_DATE="@1700003000" \
        git -C "$direct_repo" commit -q -m direct
    sub_oid=$(git -C "$direct_repo" rev-parse HEAD)
    git -C "$direct_repo" update-index --add --cacheinfo "160000,${sub_oid},vendor/sub"
    GIT_AUTHOR_DATE="@1700003000" GIT_COMMITTER_DATE="@1700003000" \
        git -C "$direct_repo" commit -q -m direct-with-sub
    git -C "$direct_repo" tag -a v5.0.0 -m "release v5.0.0"

    export PROJECT_ROOT="$direct_repo"
    export ARCHIVE_MTIME="--mtime=@1700003000"
    filter_pkgbuild_sources() {
        grep -vxF -e '.gitattributes' -e 'a-excluded.txt' -e 'big-excluded.bin' \
            -e 'tools/dropped/file' -e 'outer/dropped' -e 'vendor/sub'
    }

    direct_out="$tmp/direct.tar.gz"
    (
        # 512 KiB file limit: far smaller than the 4 MiB excluded blob, sized for the selection.
        ulimit -S -f 1024 || exit 1
        PATH="$archive_bin" PERL_UNICODE=S GIT_GLOB_PATHSPECS=1 \
            aur_create_tarball v5.0.0 "$direct_out" || exit 1
    ) || fail "direct literal-path release archive failed" "$AURGEN_ERROR_LOG"
    git --literal-pathspecs -C "$direct_repo" archive --format=tar "$ARCHIVE_MTIME" v5.0.0 -- \
        café.txt outer/ignored/file tools/ignored tools/info-subst tools/link tools/version z-describe.txt |
        gzip -n | cmp - "$direct_out" || fail "direct release archive differs from Git's literal selection"
    [[ "$(tar -xOzf "$direct_out" z-describe.txt)" == "v5.0.0" ]] \
        || fail "excluded file consumed %(describe) in direct release archive"

    # Oversized selection (> ARG_MAX): private exclusion rules must match literal pathspecs byte for byte.
    awk 'BEGIN { for (i = 0; i < 700; i++) printf "p%0199d\n", i }' > "$tmp/oversized-sel.paths"
    small_blob=$(git -C "$direct_repo" rev-parse v5.0.0:café.txt) || exit 1
    big_tree=$( {
        git -C "$direct_repo" ls-tree v5.0.0
        sed "s/^/100644 blob ${small_blob}\t/" "$tmp/oversized-sel.paths"
    } | git -C "$direct_repo" mktree) || exit 1
    big_commit=$(GIT_AUTHOR_DATE="@1700003000" GIT_COMMITTER_DATE="@1700003000" \
        git -C "$direct_repo" commit-tree "$big_tree" -m "oversized") || exit 1
    git -C "$direct_repo" tag -a v6.0.0 "$big_commit" -m "release v6.0.0"

    oversized_out="$tmp/oversized-rules.tar.gz"
    (
        ulimit -S -s 512 || exit 1
        (( $(wc -c < "$tmp/oversized-sel.paths") > $(getconf ARG_MAX) )) || exit 1
        ulimit -S -f 1024 || exit 1
        PATH="$archive_bin" PERL_UNICODE=S \
            aur_create_tarball v6.0.0 "$oversized_out" || exit 1
    ) || fail "oversized release archive with private exclusion rules failed" "$AURGEN_ERROR_LOG"
    mapfile -t oversized_ref_paths < <(
        cat "$tmp/oversized-sel.paths"
        printf '%s\n' café.txt outer/ignored/file tools/ignored tools/info-subst tools/link tools/version z-describe.txt
    )
    git --literal-pathspecs -C "$direct_repo" archive --format=tar "$ARCHIVE_MTIME" v6.0.0 -- \
        "${oversized_ref_paths[@]}" | gzip -n | cmp - "$oversized_out" \
        || fail "oversized release archive differs from Git's literal selection"
    [[ "$(tar -xOzf "$oversized_out" z-describe.txt)" == "v6.0.0" ]] \
        || fail "excluded file consumed %(describe) in oversized release archive"
    [[ "$(tar -xOzf "$oversized_out" tools/info-subst)" == "$big_commit" ]] \
        || fail "existing info/attributes was not preserved in oversized release archive"

    # Fallback tar processing when an excluded leaf exceeds Git's 2048-byte attributes line limit.
    seg=$(printf 'd%.0s' {1..100})
    ov_keep_blob=$(git -C "$direct_repo" rev-parse v5.0.0:café.txt) || exit 1
    ov_sub=$(printf '100644 blob %s\tkeep.txt\n100644 blob %s\tdrop.txt\n' "$ov_keep_blob" "$ov_keep_blob" |
        git -C "$direct_repo" mktree) || exit 1
    ov_prefix=""
    for (( depth = 0; depth < 21; depth++ )); do
        ov_sub=$(printf '040000 tree %s\t%s\n' "$ov_sub" "$seg" | git -C "$direct_repo" mktree) || exit 1
        ov_prefix+="${seg}/"
    done
    ov_keep_path="${ov_prefix}keep.txt"
    ov_drop_path="${ov_prefix}drop.txt"
    (( ${#ov_drop_path} > 2048 )) || exit 1
    ov_tree=$( {
        printf '040000 tree %s\tdeep\n' "$ov_sub"
        printf '100644 blob %s\tcafé.txt\n' "$ov_keep_blob"
        sed "s/^/100644 blob ${ov_keep_blob}\t/" "$tmp/oversized-sel.paths"
    } | git -C "$direct_repo" mktree) || exit 1
    ov_commit=$(GIT_AUTHOR_DATE="@1700003000" GIT_COMMITTER_DATE="@1700003000" \
        git -C "$direct_repo" commit-tree "$ov_tree" -m "overflow") || exit 1
    filter_pkgbuild_sources() { grep -vxF "deep/${ov_drop_path}"; }
    ov_out="$tmp/overflow.tar.gz"
    (
        ulimit -S -s 512 || exit 1
        PATH="$archive_bin" PERL_UNICODE=S \
            aur_create_tarball "$ov_commit" "$ov_out" || exit 1
    ) || fail "overflow fallback release archive failed" "$AURGEN_ERROR_LOG"
    mapfile -t ov_ref_paths < <(
        cat "$tmp/oversized-sel.paths"
        printf '%s\n' café.txt "deep/${ov_keep_path}"
    )
    git --literal-pathspecs -C "$direct_repo" archive --format=tar "$ARCHIVE_MTIME" "$ov_commit" -- \
        "${ov_ref_paths[@]}" | gzip -n | cmp - "$ov_out" \
        || fail "overflow fallback archive differs from Git's literal selection under PERL_UNICODE=S"

    # A source directory prefixes every member the same way on all three selection paths.
    prefix_out="$tmp/prefixed.tar.gz"
    (
        ulimit -S -s 512 || exit 1
        PATH="$archive_bin" aur_create_tarball "$ov_commit" "$prefix_out" demo-1.0.0 || exit 1
    ) || fail "prefixed overflow release archive failed" "$AURGEN_ERROR_LOG"
    git --literal-pathspecs -C "$direct_repo" archive --format=tar --prefix=demo-1.0.0/ "$ARCHIVE_MTIME" "$ov_commit" -- \
        "${ov_ref_paths[@]}" | gzip -n | cmp - "$prefix_out" \
        || fail "prefixed overflow archive differs from Git's literal selection"
    filter_pkgbuild_sources() {
        grep -vxF -e '.gitattributes' -e 'a-excluded.txt' -e 'big-excluded.bin' \
            -e 'tools/dropped/file' -e 'outer/dropped' -e 'vendor/sub'
    }
    (
        ulimit -S -s 512 || exit 1
        PATH="$archive_bin" aur_create_tarball v6.0.0 "$prefix_out" demo-1.0.0 || exit 1
    ) || fail "prefixed oversized release archive failed" "$AURGEN_ERROR_LOG"
    git --literal-pathspecs -C "$direct_repo" archive --format=tar --prefix=demo-1.0.0/ "$ARCHIVE_MTIME" v6.0.0 -- \
        "${oversized_ref_paths[@]}" | gzip -n | cmp - "$prefix_out" \
        || fail "prefixed oversized archive differs from Git's literal selection"
    PATH="$archive_bin" aur_create_tarball v5.0.0 "$prefix_out" demo-1.0.0 \
        || fail "prefixed direct release archive failed" "$AURGEN_ERROR_LOG"
    git --literal-pathspecs -C "$direct_repo" archive --format=tar --prefix=demo-1.0.0/ "$ARCHIVE_MTIME" v5.0.0 -- \
        café.txt outer/ignored/file tools/ignored tools/info-subst tools/link tools/version z-describe.txt |
        gzip -n | cmp - "$prefix_out" || fail "prefixed direct archive differs from Git's literal selection"
) || exit 1

# A tracked name with a newline would split into two archive paths; the archive is refused.
nl_dir="$repo/tool"$'\n'".."
mkdir -p "$nl_dir"
printf 'x\n' > "$nl_dir/secret.sh"
git -C "$repo" add -A
git -C "$repo" commit -q -m newline
git -C "$repo" tag v3.0.0
newline_tar="$tmp/newline.tar.gz"
if aur_create_tarball v3.0.0 "$newline_tar" 2>"$tmp/newline.err"; then
    fail "a tree with a newline in a file name was archived"
fi
grep -Fq 'contains a newline' "$tmp/newline.err" || fail "missing newline refusal" "$tmp/newline.err"
[[ ! -e "$newline_tar" ]] || fail "a refused newline tree left an archive behind"
git -C "$repo" rm -q -r -- "$nl_dir"
git -C "$repo" commit -q -m "drop newline name"

# mode_aur resolves release refs strictly under refs/tags/ even when branches or worktree paths collide.
stub="$tmp/bin"
mkdir -p "$stub" "$tmp/state" "$tmp/data"
for cmd in makepkg gh gpg updpkgsums; do
    printf '#!/bin/bash\nexit 0\n' > "$stub/$cmd"
    chmod +x "$stub/$cmd"
done
printf '#!/bin/bash\nexit 1\n' > "$stub/curl"
chmod +x "$stub/curl"

# Usage: run_mode_aur_repo <repo> <stdout file> <stderr file> [aur|local]
run_mode_aur_repo() {
    local target_repo="$1"
    local out_file="$2"
    local err_file="$3"
    local mode="${4:-aur}"
    (
        unset SOURCE_DATE_EPOCH ARCHIVE_MTIME
        export PATH="$stub:$PATH"
        export XDG_STATE_HOME="$tmp/state"
        export XDG_DATA_HOME="$tmp/data"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$target_repo"
        export AUR_DIR="$target_repo/aur"
        export PKGBUILD0="$target_repo/aur/PKGBUILD.0"
        export PKGBUILD="$target_repo/aur/PKGBUILD"
        export SRCINFO="$target_repo/aur/.SRCINFO"
        export PKGNAME=demo
        export REPO_NAME=demo
        export GH_USER=testuser
        export AURGEN_ERROR_LOG="$tmp/mode-aur.err.log"
        export AURGEN_LOG="$tmp/mode-aur.out.log"
        export AURGEN_MODE="$mode"
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export color_enabled=0
        export dry_run=1
        export no_wait=1
        export ascii_armor=0
        : >| "$AURGEN_ERROR_LOG"
        : >| "$AURGEN_LOG"
        cd "$target_repo" || exit 1
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config || exit 1
        # bin/aurgen keeps a valid hand-written template instead of generating one.
        [[ "${HANDWRITTEN:-0}" == 1 ]] || gen_pkgbuild0 || exit 1
        # shellcheck source=/dev/null
        source "$ROOT/lib/modes/$mode.sh"
        "mode_$mode"
    ) >"$out_file" 2>"$err_file"
}

# The release tarball has the layout local mode tests: a hand-written template that enters
# $srcdir/$pkgname-$pkgver, or the relative $pkgname-$pkgver, gets that directory, a generated
# one stays flat.
layout_repo="$tmp/layout"
mkdir -p "$layout_repo/aur" "$layout_repo/tools"
git -C "$layout_repo" init -q
git -C "$layout_repo" config user.email "t@example.com"
git -C "$layout_repo" config user.name "t"
git -C "$layout_repo" config commit.gpgsign false
git -C "$layout_repo" config tag.gpgsign false
git -C "$layout_repo" remote add origin "https://github.com/testuser/demo.git"
printf 'package:\n  name: demo\n  check: false\n' > "$layout_repo/aur/aurgen.install.yaml"
printf 'body\n' > "$layout_repo/src.txt"
printf 'cafe\n' > "$layout_repo/café.txt"
printf 'tool\n' > "$layout_repo/tools/run"
ln -s run "$layout_repo/tools/link"
git -C "$layout_repo" add src.txt café.txt tools
git -C "$layout_repo" commit -q -m init
git -C "$layout_repo" tag v1.0.0
layout_files=(café.txt src.txt tools/link tools/run)
layout_tarball="$layout_repo/aur/demo-1.0.0.tar.gz"
for layout in generated handwritten relative; do
    prefix="" handwritten=0
    if [[ "$layout" != generated ]]; then
        prefix=demo-1.0.0/ handwritten=1
        rm -f -- "$layout_repo/aur/.PKGBUILD.0.stamp"
        cat >| "$layout_repo/aur/PKGBUILD.0" <<'EOF'
# Maintainer: T <t@example.com>
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('any')
url='https://github.com/testuser/demo'
license=('GPL-3.0-or-later')
source=("https://github.com/testuser/demo/releases/download/v$pkgver/demo-$pkgver.tar.gz")
b2sums=('SKIP')

prepare() {
    cd "$srcdir/$pkgname-$pkgver"
    true
}

build() {
    cd "$srcdir/$pkgname-$pkgver"
    true
}

package() {
    cd "$srcdir/$pkgname-$pkgver"
    install -Dm644 src.txt "$pkgdir/usr/share/demo/src.txt"
}
EOF
    fi
    if [[ "$layout" == relative ]]; then
        # shellcheck disable=SC2016 # the cd lines hold makepkg variables
        sed -i 's|cd "$srcdir/|cd "|' "$layout_repo/aur/PKGBUILD.0"
        # shellcheck disable=SC2016 # the cd lines hold makepkg variables
        [[ "$(grep -cFx '    cd "$pkgname-$pkgver"' "$layout_repo/aur/PKGBUILD.0")" == 3 ]] \
            || fail "the relative template does not enter its source directory" "$layout_repo/aur/PKGBUILD.0"
    fi
    for mode in aur local; do
        rm -f -- "$layout_tarball" "$layout_tarball.sig"
        HANDWRITTEN="$handwritten" run_mode_aur_repo "$layout_repo" "$tmp/layout.out" "$tmp/layout.err" "$mode" \
            || fail "mode_$mode failed with a $layout template" "$tmp/layout.err"
        # git archive also lists directories; the file paths must be the same in both modes.
        tar --quoting-style=literal -tzf "$layout_tarball" > "$tmp/layout.members" || fail "unreadable $layout $mode tarball"
        if [[ -n "$prefix" ]] && grep -v "^$prefix" "$tmp/layout.members" >/dev/null; then
            fail "the $layout $mode tarball has a member outside $prefix" "$tmp/layout.members"
        fi
        diff <(printf '%s\n' "${layout_files[@]/#/$prefix}") <(grep -v '/$' "$tmp/layout.members" | LC_ALL=C sort) > "$tmp/layout.diff" \
            || fail "the $layout $mode tarball lists other files than expected" "$tmp/layout.diff"
        tar --quoting-style=literal -tvzf "$layout_tarball" > "$tmp/layout.verbose"
        grep -Fq -- "${prefix}tools/link -> run" "$tmp/layout.verbose" \
            || fail "the $layout $mode tarball rewrote a symlink target"
        [[ "$layout" == relative ]] || continue
        # makepkg is a stub here, so run each phase on the unpacked tarball, from $srcdir as it does.
        rm -rf -- "$tmp/layout-src" "$tmp/layout-pkg"
        mkdir -p "$tmp/layout-src"
        tar -xzf "$layout_tarball" -C "$tmp/layout-src" || fail "cannot unpack the $layout $mode tarball"
        for phase in prepare build package; do
            # shellcheck disable=SC2016 # the child shell expands these
            (cd "$tmp/layout-src" && srcdir="$PWD" pkgdir="$tmp/layout-pkg" \
                bash --noprofile --norc -ec 'source "$1"; "$2"' _ "$layout_repo/aur/PKGBUILD" "$phase") > "$tmp/layout.build" 2>&1 \
                || fail "$phase() of the $layout recipe fails on the $mode tarball" "$tmp/layout.build"
        done
        [[ -f "$tmp/layout-pkg/usr/share/demo/src.txt" ]] || fail "the $layout $mode recipe installed nothing"
    done
done

# A package.build line that enters a project subdirectory is no source-root cd, even when the
# subdirectory is named after the package or the version: the generated template keeps the
# flat tarball its build() needs. Without the stamp the same template is hand-written, and
# its leading cd names the directory the tarball unpacks into.
# shellcheck disable=SC2016 # the cd directories hold makepkg variables
for subdir_row in 'src|src' '$pkgname|demo' '$pkgname-$pkgver|demo-1.0.0'; do
    IFS='|' read -r subdir_cd subdir <<< "$subdir_row"
    subdir_repo="$tmp/subdir-build-$subdir"
    mkdir -p "$subdir_repo/aur" "$subdir_repo/$subdir"
    git -C "$subdir_repo" init -q
    git -C "$subdir_repo" config user.email "t@example.com"
    git -C "$subdir_repo" config user.name "t"
    git -C "$subdir_repo" remote add origin "https://github.com/testuser/demo.git"
    cat > "$subdir_repo/aur/aurgen.install.yaml" <<EOF
package:
  name: demo
  check: false
  build:
    - cd "\$srcdir/$subdir_cd"
    - test -f Makefile
  post_package:
    - install -Dm755 $subdir/hello "\$pkgdir/usr/bin/hello"
EOF
    printf 'MIT License\n' > "$subdir_repo/LICENSE"
    printf 'hello: hello.c\n' > "$subdir_repo/$subdir/Makefile"
    printf 'int main(void) { return 0; }\n' > "$subdir_repo/$subdir/hello.c"
    git -C "$subdir_repo" add LICENSE "$subdir"
    git -C "$subdir_repo" commit -q -m init
    git -C "$subdir_repo" tag v1.0.0
    subdir_tarball="$subdir_repo/aur/demo-1.0.0.tar.gz"
    for layout in generated handwritten; do
        prefix="" handwritten=0
        if [[ "$layout" == handwritten ]]; then
            prefix="$subdir/" handwritten=1
            rm -f -- "$subdir_repo/aur/.PKGBUILD.0.stamp"
        fi
        for mode in aur local; do
            rm -f -- "$subdir_tarball" "$subdir_tarball.sig"
            HANDWRITTEN="$handwritten" run_mode_aur_repo "$subdir_repo" "$tmp/subdir.out" "$tmp/subdir.err" "$mode" \
                || fail "mode_$mode failed with a $layout $subdir_cd subdirectory build" "$tmp/subdir.err"
            tar -tzf "$subdir_tarball" > "$tmp/subdir.members" || fail "unreadable $layout $subdir_cd subdirectory $mode tarball"
            diff <(printf '%s\n' "${prefix}LICENSE" "${prefix}$subdir/Makefile" "${prefix}$subdir/hello.c") \
                <(grep -v '/$' "$tmp/subdir.members" | LC_ALL=C sort) > "$tmp/subdir.diff" \
                || fail "the $layout $subdir_cd subdirectory $mode tarball lists other files than expected" "$tmp/subdir.diff"
            [[ "$layout" == generated ]] || continue
            # makepkg is a stub here, so run the generated build() on the unpacked tarball.
            rm -rf -- "$tmp/subdir-src"
            mkdir -p "$tmp/subdir-src"
            tar -xzf "$subdir_tarball" -C "$tmp/subdir-src" || fail "cannot unpack the $subdir_cd subdirectory $mode tarball"
            (
                set -e
                srcdir="$tmp/subdir-src"
                cd "$srcdir"
                # shellcheck source=/dev/null
                source "$subdir_repo/aur/PKGBUILD.0"
                build
                [[ "$PWD" == "$srcdir/$subdir" ]]
            ) > "$tmp/subdir.build" 2>&1
            # shellcheck disable=SC2181 # a condition would switch off errexit inside the subshell
            (( $? == 0 )) || fail "the generated build() with a $subdir_cd cd fails on the $mode tarball" "$tmp/subdir.build"
        done
    done
done

tag_vs_branch="$tmp/tag-vs-branch"
mkdir -p "$tag_vs_branch/aur"
git -C "$tag_vs_branch" init -q
git -C "$tag_vs_branch" config user.email "t@example.com"
git -C "$tag_vs_branch" config user.name "t"
git -C "$tag_vs_branch" config commit.gpgsign false
git -C "$tag_vs_branch" config tag.gpgsign false
git -C "$tag_vs_branch" remote add origin "https://example.com/testuser/demo.git"
printf 'package:\n  name: demo\n  check: false\n' > "$tag_vs_branch/aur/aurgen.install.yaml"
printf 'demo\n' > "$tag_vs_branch/README.md"
printf 'from-tag\n' > "$tag_vs_branch/src.txt"
git -C "$tag_vs_branch" add README.md src.txt
submodule='vendor/tagged dependency'
git -C "$tag_vs_branch" update-index --add --cacheinfo "160000,$(git -C "$repo" rev-parse HEAD),$submodule"
GIT_AUTHOR_DATE="@1700000100" GIT_COMMITTER_DATE="@1700000100" \
    git -C "$tag_vs_branch" commit -q -m "tag-commit"
git -C "$tag_vs_branch" tag v1.0.0
git -C "$tag_vs_branch" update-index --force-remove -- "$submodule"
printf 'from-branch\n' > "$tag_vs_branch/src.txt"
git -C "$tag_vs_branch" add src.txt
GIT_AUTHOR_DATE="@1700000900" GIT_COMMITTER_DATE="@1700000900" \
    git -C "$tag_vs_branch" commit -q -m "branch-commit"
git -C "$tag_vs_branch" branch v1.0.0

if run_mode_aur_repo "$tag_vs_branch" "$tmp/submodule.out" "$tmp/submodule.err"; then
    fail "mode_aur archived a selected submodule present only in the tag"
fi
grep -Fxq -- "[aur] Cannot archive selected submodule \"$submodule\"." "$tmp/submodule.err" || fail "submodule refusal should name the tagged path" "$tmp/submodule.err"
tarball="$tag_vs_branch/aur/demo-1.0.0.tar.gz"
[[ ! -e "$tarball" && ! -e "$tarball.sig" ]] || fail "submodule refusal left a release archive or signature"
printf '  exclude: ["%s/"]\n' "$submodule" >> "$tag_vs_branch/aur/aurgen.install.yaml"
if ! run_mode_aur_repo "$tag_vs_branch" "$tmp/tvb.out" "$tmp/tvb.err"; then
    fail "mode_aur failed when refs/tags/v1.0.0 collided with refs/heads/v1.0.0" "$tmp/tvb.err"
fi
if ! grep -Fq "[aur] Using tag v1.0.0 for archiving" "$tmp/tvb.out"; then
    fail "mode_aur did not log short tag v1.0.0 for archiving" "$tmp/tvb.out"
fi
if ! grep -Fq '[aur] Using commit date (epoch "1700000100") of "v1.0.0" for tarball mtime.' "$tmp/tvb.out"; then
    fail "mode_aur did not use refs/tags/v1.0.0 commit epoch with short label" "$tmp/tvb.out"
fi
mkdir -p "$tmp/tvb-extract"
tar -xzf "$tag_vs_branch/aur/demo-1.0.0.tar.gz" -C "$tmp/tvb-extract"
[[ ! -e "$tmp/tvb-extract/$submodule" ]] || fail "release archive contains the excluded submodule"
[[ "$(cat "$tmp/tvb-extract/src.txt")" == "from-tag" ]] || fail "mode_aur archived branch v1.0.0 instead of tag v1.0.0" "$tmp/tvb-extract/src.txt"
[[ "$(stat -c %Y "$tmp/tvb-extract/src.txt")" == "1700000100" ]] || fail "tarball mtime did not match tag commit epoch"

untagged_collision="$tmp/untagged-collision"
mkdir -p "$untagged_collision/aur" "$untagged_collision/1.0.0"
git -C "$untagged_collision" init -q
git -C "$untagged_collision" config user.email "t@example.com"
git -C "$untagged_collision" config user.name "t"
git -C "$untagged_collision" config commit.gpgsign false
git -C "$untagged_collision" config tag.gpgsign false
git -C "$untagged_collision" remote add origin "https://example.com/testuser/demo.git"
printf 'package:\n  name: demo\n  check: false\n' > "$untagged_collision/aur/aurgen.install.yaml"
printf '1.0.0\n' > "$untagged_collision/VERSION"
printf 'demo\n' > "$untagged_collision/README.md"
printf 'dir-file\n' > "$untagged_collision/1.0.0/file.txt"
printf 'from-branch\n' > "$untagged_collision/src.txt"
git -C "$untagged_collision" add VERSION README.md 1.0.0/file.txt src.txt
GIT_AUTHOR_DATE="@1700000200" GIT_COMMITTER_DATE="@1700000200" \
    git -C "$untagged_collision" commit -q -m "branch-base"
git -C "$untagged_collision" branch v1.0.0
printf 'from-head\n' > "$untagged_collision/src.txt"
git -C "$untagged_collision" add src.txt
GIT_AUTHOR_DATE="@1700000800" GIT_COMMITTER_DATE="@1700000800" \
    git -C "$untagged_collision" commit -q -m "head-commit"

if ! run_mode_aur_repo "$untagged_collision" "$tmp/uc.out" "$tmp/uc.err"; then
    fail "mode_aur failed on untagged repo with 1.0.0/ directory and v1.0.0 branch" "$tmp/uc.err"
fi
if ! grep -Fq "[aur] Warning: No tag found for version 1.0.0, using HEAD" "$tmp/uc.out"; then
    fail "mode_aur did not warn about falling back to HEAD on untagged repo" "$tmp/uc.out"
fi
mkdir -p "$tmp/uc-extract"
tar -xzf "$untagged_collision/aur/demo-1.0.0.tar.gz" -C "$tmp/uc-extract"
[[ "$(cat "$tmp/uc-extract/src.txt")" == "from-head" ]] || fail "mode_aur did not archive HEAD on untagged repo" "$tmp/uc-extract/src.txt"
[[ "$(stat -c %Y "$tmp/uc-extract/src.txt")" == "1700000800" ]] || fail "untagged fallback mtime did not match HEAD commit epoch"

# Moving a ref between path selection and archiving in aur_create_tarball keeps the original commit.
(
    race_repo="$tmp/tarball-race"
    mkdir -p "$race_repo"
    git -C "$race_repo" init -q
    git -C "$race_repo" config user.email "t@example.com"
    git -C "$race_repo" config user.name "t"
    git -C "$race_repo" config commit.gpgsign false
    git -C "$race_repo" config tag.gpgsign false
    printf 'from-c1\n' > "$race_repo/src.txt"
    printf 'only-c1\n' > "$race_repo/only-c1.txt"
    git -C "$race_repo" add src.txt only-c1.txt
    GIT_AUTHOR_DATE="@1700001000" GIT_COMMITTER_DATE="@1700001000" \
        git -C "$race_repo" commit -q -m "c1"
    git -C "$race_repo" tag v4.0.0
    git -C "$race_repo" rm -q only-c1.txt
    printf 'from-c2\n' > "$race_repo/src.txt"
    printf 'only-c2\n' > "$race_repo/only-c2.txt"
    git -C "$race_repo" add src.txt only-c2.txt
    GIT_AUTHOR_DATE="@1700002000" GIT_COMMITTER_DATE="@1700002000" \
        git -C "$race_repo" commit -q -m "c2"
    c2=$(git -C "$race_repo" rev-parse HEAD)

    export PROJECT_ROOT="$race_repo"
    export ARCHIVE_MTIME="--mtime=@1700001000"
    filter_pkgbuild_sources() {
        git -C "$race_repo" tag -f v4.0.0 "$c2" >/dev/null
        cat
    }
    race_tar="$tmp/tarball-race.tar.gz"
    aur_create_tarball v4.0.0 "$race_tar" || fail "aur_create_tarball failed when ref moved during selection" "$AURGEN_ERROR_LOG"
    race_listing=$(tar -tzf "$race_tar")
    if [[ "$race_listing" != $'only-c1.txt\nsrc.txt' ]]; then
        fail "aur_create_tarball mixed revisions when ref moved: ${race_listing}"
    fi
    race_extract="$tmp/tarball-race-extract"
    mkdir -p "$race_extract"
    tar -xzf "$race_tar" -C "$race_extract"
    [[ "$(cat "$race_extract/src.txt")" == "from-c1" ]] || fail "aur_create_tarball archived moved ref content" "$race_extract/src.txt"
    [[ "$(cat "$race_extract/only-c1.txt")" == "only-c1" ]] || fail "aur_create_tarball dropped original commit file"
) || exit 1

# mode_aur pins selection, commit timestamp, archive contents and new release target to one commit.
real_git="$(command -v git)"
release_stub="$tmp/release-bin"
mkdir -p "$release_stub"
cat > "$release_stub/git" <<'EOF'
#!/bin/bash
"$REAL_GIT" "$@"
rc=$?
if (( rc == 0 )) && [[ -n "${RACE_MARKER:-}" && ! -e "$RACE_MARKER" ]]; then
    case " $* " in
        *" rev-parse "*" ${RACE_MATCH}"*)
            : > "$RACE_MARKER"
            case "${RACE_ACTION:-}" in
                retag) "$REAL_GIT" -C "$RACE_REPO" tag -f "$RACE_REF" "$RACE_TARGET" >/dev/null ;;
                advance-head) "$REAL_GIT" -C "$RACE_REPO" update-ref HEAD "$RACE_TARGET" >/dev/null ;;
            esac
            ;;
    esac
fi
exit "$rc"
EOF
cat > "$release_stub/gpg" <<'EOF'
#!/bin/bash
if [[ "$1" == --detach-sign ]]; then
    while (( $# > 1 )) && [[ "$1" != --output ]]; do shift; done
    [[ "$1" == --output ]] || exit 1
    printf 'signature\n' >| "$2"
    exit 0
fi
exit 0
EOF
cat > "$release_stub/gh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 $2" in
    "auth status") exit 0 ;;
    "release view") exit 1 ;;
    "release create") exit 0 ;;
esac
exit 1
EOF
# Report a final 404 like curl -w: a bare exit 22 also covers a 403 or 503, which is not absence.
printf '#!/bin/bash\n[[ " $* " != *" -w "* ]] || printf "\\n404"\nexit 22\n' > "$release_stub/curl"
printf '#!/bin/bash\nexit 0\n' > "$release_stub/makepkg"
printf '#!/bin/bash\nexit 0\n' > "$release_stub/updpkgsums"
chmod +x "$release_stub/git" "$release_stub/gpg" "$release_stub/gh" "$release_stub/curl" "$release_stub/makepkg" "$release_stub/updpkgsums"

run_mode_aur_release_race() {
    local target_repo="$1" out_file="$2" err_file="$3"
    local gh_log="$4" race_marker="$5" race_match="$6" race_action="$7" race_ref="$8" race_target="$9"
    (
        unset SOURCE_DATE_EPOCH ARCHIVE_MTIME
        export PATH="$stub:$PATH"
        export XDG_STATE_HOME="$tmp/state"
        export XDG_DATA_HOME="$tmp/data"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$target_repo"
        export AUR_DIR="$target_repo/aur"
        export PKGBUILD0="$target_repo/aur/PKGBUILD.0"
        export PKGBUILD="$target_repo/aur/PKGBUILD"
        export SRCINFO="$target_repo/aur/.SRCINFO"
        export PKGNAME=demo
        export REPO_NAME=demo
        export GH_USER=testuser
        export AURGEN_ERROR_LOG="$tmp/mode-aur-race.err.log"
        export AURGEN_LOG="$tmp/mode-aur-race.out.log"
        export AURGEN_MODE=aur
        export GPG_KEY_ID=0123456789ABCDEF0123456789ABCDEF01234567
        export color_enabled=0
        export dry_run=0
        export no_wait=1
        export ascii_armor=0
        : >| "$AURGEN_ERROR_LOG"
        : >| "$AURGEN_LOG"
        : >| "$gh_log"
        cd "$target_repo" || exit 1
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config || exit 1
        gen_pkgbuild0 || exit 1
        # Enable the racing git wrapper and release stubs only for mode_aur itself.
        export PATH="$release_stub:$PATH"
        export REAL_GIT="$real_git"
        export GH_LOG="$gh_log"
        export RACE_MARKER="$race_marker"
        export RACE_MATCH="$race_match"
        export RACE_ACTION="$race_action"
        export RACE_REPO="$target_repo"
        export RACE_REF="$race_ref"
        export RACE_TARGET="$race_target"
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        mode_aur
    ) </dev/null >"$out_file" 2>"$err_file"
}

pinned_tag="$tmp/pinned-tag"
mkdir -p "$pinned_tag/aur"
git -C "$pinned_tag" init -q
git -C "$pinned_tag" config user.email "t@example.com"
git -C "$pinned_tag" config user.name "t"
git -C "$pinned_tag" config commit.gpgsign false
git -C "$pinned_tag" config tag.gpgsign false
git -C "$pinned_tag" remote add origin "https://github.com/testuser/demo.git"
printf 'package:\n  name: demo\n  check: false\n' > "$pinned_tag/aur/aurgen.install.yaml"
printf 'demo\n' > "$pinned_tag/README.md"
printf 'from-tag-c1\n' > "$pinned_tag/src.txt"
printf 'first-only\n' > "$pinned_tag/only-first.txt"
git -C "$pinned_tag" add README.md src.txt only-first.txt
GIT_AUTHOR_DATE="@1700001100" GIT_COMMITTER_DATE="@1700001100" \
    git -C "$pinned_tag" commit -q -m "first"
tag_c1=$(git -C "$pinned_tag" rev-parse HEAD)
git -C "$pinned_tag" tag -a v1.0.0 -m "release v1.0.0"
git -C "$pinned_tag" rm -q only-first.txt
printf 'from-tag-c2\n' > "$pinned_tag/src.txt"
printf 'second-only\n' > "$pinned_tag/only-second.txt"
git -C "$pinned_tag" add src.txt only-second.txt
GIT_AUTHOR_DATE="@1700009900" GIT_COMMITTER_DATE="@1700009900" \
    git -C "$pinned_tag" commit -q -m "second"
tag_c2=$(git -C "$pinned_tag" rev-parse HEAD)

if ! run_mode_aur_release_race "$pinned_tag" "$tmp/pt.out" "$tmp/pt.err" \
    "$tmp/pt.gh" "$tmp/pt.raced" "refs/tags/v1.0.0" "retag" "v1.0.0" "$tag_c2"; then
    fail "mode_aur failed when refs/tags/v1.0.0 moved after selection" "$tmp/pt.err"
fi
[[ -e "$tmp/pt.raced" ]] || fail "tag race trigger did not fire"
[[ "$(git -C "$pinned_tag" rev-parse "refs/tags/v1.0.0^{commit}")" == "$tag_c2" ]] || fail "tag race did not move v1.0.0"
pt_listing=$(tar -tzf "$pinned_tag/aur/demo-1.0.0.tar.gz")
if [[ "$pt_listing" != $'only-first.txt\nsrc.txt' ]]; then
    fail "retagged release archived wrong file list: ${pt_listing}"
fi
mkdir -p "$tmp/pt-extract"
tar -xzf "$pinned_tag/aur/demo-1.0.0.tar.gz" -C "$tmp/pt-extract"
[[ "$(cat "$tmp/pt-extract/src.txt")" == "from-tag-c1" ]] || fail "retagged release archived moved commit content" "$tmp/pt-extract/src.txt"
[[ "$(stat -c %Y "$tmp/pt-extract/src.txt")" == "1700001100" ]] || fail "retagged release used moved commit timestamp"
grep -Fq -- "--target $tag_c1" < <(grep -F 'release create v1.0.0 ' "$tmp/pt.gh") \
    || fail "retagged release did not target original commit $tag_c1" "$tmp/pt.gh"
if grep -Fq -- "--target $tag_c2" < <(grep -F 'release create' "$tmp/pt.gh"); then
    fail "retagged release targeted moved commit $tag_c2" "$tmp/pt.gh"
fi

pinned_head="$tmp/pinned-head"
mkdir -p "$pinned_head/aur"
git -C "$pinned_head" init -q
git -C "$pinned_head" config user.email "t@example.com"
git -C "$pinned_head" config user.name "t"
git -C "$pinned_head" config commit.gpgsign false
git -C "$pinned_head" config tag.gpgsign false
git -C "$pinned_head" remote add origin "https://github.com/testuser/demo.git"
printf 'package:\n  name: demo\n  check: false\n' > "$pinned_head/aur/aurgen.install.yaml"
printf '1.0.0\n' > "$pinned_head/VERSION"
printf 'demo\n' > "$pinned_head/README.md"
printf 'from-head-c1\n' > "$pinned_head/src.txt"
printf 'first-only\n' > "$pinned_head/only-first.txt"
git -C "$pinned_head" add VERSION README.md src.txt only-first.txt
GIT_AUTHOR_DATE="@1700001200" GIT_COMMITTER_DATE="@1700001200" \
    git -C "$pinned_head" commit -q -m "head-c1"
head_c1=$(git -C "$pinned_head" rev-parse HEAD)
git -C "$pinned_head" rm -q only-first.txt
printf 'from-head-c2\n' > "$pinned_head/src.txt"
printf 'second-only\n' > "$pinned_head/only-second.txt"
git -C "$pinned_head" add src.txt only-second.txt
GIT_AUTHOR_DATE="@1700009800" GIT_COMMITTER_DATE="@1700009800" \
    git -C "$pinned_head" commit -q -m "head-c2"
head_c2=$(git -C "$pinned_head" rev-parse HEAD)
git -C "$pinned_head" reset -q --hard "$head_c1"

if ! run_mode_aur_release_race "$pinned_head" "$tmp/ph.out" "$tmp/ph.err" \
    "$tmp/ph.gh" "$tmp/ph.raced" "HEAD^{commit}" "advance-head" "HEAD" "$head_c2"; then
    fail "mode_aur failed when HEAD advanced after selection" "$tmp/ph.err"
fi
[[ -e "$tmp/ph.raced" ]] || fail "HEAD race trigger did not fire"
[[ "$(git -C "$pinned_head" rev-parse HEAD)" == "$head_c2" ]] || fail "HEAD race did not advance HEAD"
ph_listing=$(tar -tzf "$pinned_head/aur/demo-1.0.0.tar.gz")
if [[ "$ph_listing" != $'only-first.txt\nsrc.txt' ]]; then
    fail "concurrent HEAD commit archived wrong file list: ${ph_listing}"
fi
mkdir -p "$tmp/ph-extract"
tar -xzf "$pinned_head/aur/demo-1.0.0.tar.gz" -C "$tmp/ph-extract"
[[ "$(cat "$tmp/ph-extract/src.txt")" == "from-head-c1" ]] || fail "concurrent HEAD commit archived newer content" "$tmp/ph-extract/src.txt"
[[ "$(stat -c %Y "$tmp/ph-extract/src.txt")" == "1700001200" ]] || fail "concurrent HEAD commit used newer timestamp"
grep -Fq -- "--target $head_c1" < <(grep -F 'release create 1.0.0 ' "$tmp/ph.gh") \
    || fail "concurrent HEAD commit did not target original commit $head_c1" "$tmp/ph.gh"
if grep -Fq -- "--target $head_c2" < <(grep -F 'release create' "$tmp/ph.gh"); then
    fail "concurrent HEAD commit targeted moved commit $head_c2" "$tmp/ph.gh"
fi

# Stop release preparation if RELEASE_COMMIT resolution fails (non-commit tag or unborn HEAD).
bad_tag_repo="$tmp/bad-tag-repo"
mkdir -p "$bad_tag_repo/aur"
git -C "$bad_tag_repo" init -q
git -C "$bad_tag_repo" config user.email "t@example.com"
git -C "$bad_tag_repo" config user.name "t"
git -C "$bad_tag_repo" config commit.gpgsign false
git -C "$bad_tag_repo" config tag.gpgsign false
git -C "$bad_tag_repo" remote add origin "https://github.com/testuser/demo.git"
printf 'package:\n  name: demo\n  check: false\n' > "$bad_tag_repo/aur/aurgen.install.yaml"
printf '1.0.0\n' > "$bad_tag_repo/VERSION"
printf 'demo\n' > "$bad_tag_repo/README.md"
printf 'body\n' > "$bad_tag_repo/src.txt"
git -C "$bad_tag_repo" add VERSION README.md src.txt
git -C "$bad_tag_repo" commit -q -m "init"
tree_oid=$(git -C "$bad_tag_repo" rev-parse "HEAD^{tree}")
git -C "$bad_tag_repo" update-ref refs/tags/v1.0.0 "$tree_oid"
if (
    export SOURCE_DATE_EPOCH=1700000000
    export PATH="$stub:$PATH"
    export XDG_STATE_HOME="$tmp/state"
    export XDG_DATA_HOME="$tmp/data"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$bad_tag_repo"
    export AUR_DIR="$bad_tag_repo/aur"
    export PKGBUILD0="$bad_tag_repo/aur/PKGBUILD.0"
    export PKGBUILD="$bad_tag_repo/aur/PKGBUILD"
    export SRCINFO="$bad_tag_repo/aur/.SRCINFO"
    export PKGNAME=demo
    export REPO_NAME=demo
    export GH_USER=testuser
    export AURGEN_ERROR_LOG="$tmp/bad-tag.err.log"
    export AURGEN_LOG="$tmp/bad-tag.out.log"
    export AURGEN_MODE=aur
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    export dry_run=1
    export no_wait=1
    export ascii_armor=0
    : >| "$AURGEN_ERROR_LOG"
    : >| "$AURGEN_LOG"
    cd "$bad_tag_repo" || exit 1
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    gen_pkgbuild0 || exit 1
    # shellcheck source=../lib/modes/aur.sh
    source "$ROOT/lib/modes/aur.sh"
    mode_aur
) >"$tmp/bad-tag.out" 2>"$tmp/bad-tag.err"; then
    fail "mode_aur continued when refs/tags/v1.0.0 did not resolve to a commit" "$tmp/bad-tag.out"
fi
grep -Fq 'Failed to resolve commit for v1.0.0' "$tmp/bad-tag.err" \
    || fail "missing commit resolution error for non-commit tag" "$tmp/bad-tag.err"
[[ ! -e "$bad_tag_repo/aur/demo-1.0.0.tar.gz" && ! -e "$bad_tag_repo/aur/demo-1.0.0.tar.gz.sig" ]] \
    || fail "failed commit resolution left a release archive or signature behind"

unborn_repo="$tmp/unborn-repo"
mkdir -p "$unborn_repo/aur"
git -C "$unborn_repo" init -q
git -C "$unborn_repo" remote add origin "https://github.com/testuser/demo.git"
printf 'package:\n  name: demo\n  check: false\n' > "$unborn_repo/aur/aurgen.install.yaml"
printf '1.0.0\n' > "$unborn_repo/VERSION"
printf 'demo\n' > "$unborn_repo/README.md"
printf 'body\n' > "$unborn_repo/src.txt"
if run_mode_aur_repo "$unborn_repo" "$tmp/unborn.out" "$tmp/unborn.err"; then
    fail "mode_aur continued when HEAD had no commits" "$tmp/unborn.out"
fi
grep -Fq 'Failed to resolve commit for HEAD' "$tmp/unborn.err" \
    || fail "missing commit resolution error for unborn HEAD" "$tmp/unborn.err"
[[ ! -e "$unborn_repo/aur/demo-1.0.0.tar.gz" && ! -e "$unborn_repo/aur/demo-1.0.0.tar.gz.sig" ]] \
    || fail "unborn HEAD failure left a release archive or signature behind"

# A compiled project without a detected build system gets placeholder install steps. A real aur or
# git run refuses that template before it archives, signs or uploads anything.
# Usage: run_unknown_cli <aurgen arguments...>
run_unknown_cli() {
    : >| "$tmp/unknown.gh"
    (
        cd "$unknown_repo" || exit 1
        unset PROJECT_ROOT LIB_INSTALL_DIR ARCHIVE_MTIME
        export PATH="$release_stub:$PATH" REAL_GIT="$real_git" GH_LOG="$tmp/unknown.gh"
        export GPG_KEY_ID=0123456789ABCDEF0123456789ABCDEF01234567
        "$ROOT/bin/aurgen" --no-color --no-wait "$@"
    ) </dev/null >|"$tmp/unknown.out" 2>|"$tmp/unknown.err"
}
unknown_repo="$tmp/unknown-build"
mkdir -p "$unknown_repo/aur" "$unknown_repo/src"
git -C "$unknown_repo" init -q
git -C "$unknown_repo" config user.email "t@example.com"
git -C "$unknown_repo" config user.name "t"
git -C "$unknown_repo" remote add origin "https://github.com/testuser/demo.git"
printf 'package:\n  name: demo\n' > "$unknown_repo/aur/aurgen.install.yaml"
printf 'int main(void) { return 0; }\n' > "$unknown_repo/src/main.c"
git -C "$unknown_repo" add src/main.c
git -C "$unknown_repo" commit -q -m init
git -C "$unknown_repo" tag v1.0.0
unknown_tarball="$unknown_repo/aur/demo-1.0.0.tar.gz"
# The second aur run reuses the current template, so the refusal cannot depend on generating it.
for mode in aur aur git; do
    if run_unknown_cli "$mode"; then
        fail "$mode accepted the placeholder recipe of a compiled project" "$tmp/unknown.out"
    fi
    refusal="$(grep -F -- "[$mode] No build system was detected" "$tmp/unknown.err")"
    for key in package.build package.post_package .PKGBUILD.0.stamp; do
        [[ "$refusal" == *"$key"* ]] || fail "the $mode placeholder refusal does not name $key" "$tmp/unknown.err"
    done
    for artifact in "$unknown_tarball" "$unknown_tarball.sig" "$unknown_repo/aur/PKGBUILD" "$unknown_repo/aur/PKGBUILD.git"; do
        [[ ! -e "$artifact" ]] || fail "the refused $mode run left ${artifact##*/}"
    done
    if grep -Eq '^release (create|upload)' "$tmp/unknown.gh"; then
        fail "the refused $mode run reached the GitHub release" "$tmp/unknown.gh"
    fi
done
for mode in aur git; do
    run_unknown_cli --dry-run "$mode" || fail "a dry $mode run refused the placeholder recipe" "$tmp/unknown.err"
done
# package.build alone still leaves the placeholder install steps; post_package replaces them.
printf 'package:\n  name: demo\n  build:\n    - cc -o demo src/main.c\n' >| "$unknown_repo/aur/aurgen.install.yaml"
if run_unknown_cli git; then
    fail "git accepted placeholder install steps beside package.build" "$tmp/unknown.out"
fi
printf '%s\n' '  post_package:' "    - 'install -Dm755 demo \"\$pkgdir/usr/bin/demo\"'" >> "$unknown_repo/aur/aurgen.install.yaml"
run_unknown_cli git || fail "git refused a compiled project with post_package" "$tmp/unknown.err"
run_unknown_cli aur || fail "aur refused a compiled project with post_package" "$tmp/unknown.err"
[[ -f "$unknown_tarball" && -f "$unknown_tarball.sig" ]] || fail "aur with post_package prepared no signed tarball" "$tmp/unknown.out"
# A template without a stamp is hand-written, whatever comments it keeps.
printf 'package:\n  name: demo\n' >| "$unknown_repo/aur/aurgen.install.yaml"
run_unknown_cli git && fail "git accepted the regenerated placeholder recipe" "$tmp/unknown.out"
rm -f -- "$unknown_repo/aur/.PKGBUILD.0.stamp"
run_unknown_cli git || fail "git refused a hand-written template" "$tmp/unknown.err"
# A metapackage without compiled sources has the same placeholder comments and stays publishable.
git -C "$unknown_repo" rm -q src/main.c
printf 'MIT License\n' > "$unknown_repo/LICENSE"
git -C "$unknown_repo" add LICENSE
git -C "$unknown_repo" commit -q -m metapackage
printf 'package:\n  name: demo\n  depends: [bash]\n' >| "$unknown_repo/aur/aurgen.install.yaml"
rm -f -- "$unknown_repo/aur/PKGBUILD.0"
run_unknown_cli git || fail "git refused a dependency-only metapackage" "$tmp/unknown.err"
grep -Fq '# Add your installation steps here' "$unknown_repo/aur/PKGBUILD.0" \
    || fail "the metapackage did not take the unknown build system path" "$unknown_repo/aur/PKGBUILD.0"

# The recipe word scanner: k*.md are words that name a file, no*.md are not.
cat > "$tmp/recipe-words" <<'WORDS'
install -Dm644 k1.md 'k2 b.md' "./k3.md" "$srcdir/$pkgname-$pkgver/k4.md" ${srcdir}/k5.md # no1.md
v="$(cat k6.md)"; docs=(k7.md k8.md); echo "see no2.md"; x=$(( 1 << n )); y=`cat k9.md`
cat <<-'END' > k10.md
	no3.md don't
	END
case $x in a) cat k11.md;; esac; cat k12.md>k13.md; echo "${x%"${y}"}" k14.md \
    k15.md; echo $'it\'s' k16.md; cat <<< k17.md; echo a#b $# k18.md; echo "$pkgdir/no4.md"
CC=cc make no5.md -f k19.md && cat k20.md; if make no6.md; then cat "$(make no7.md)" k21.md; fi
WORDS
cat > "$tmp/recipe-phases" <<'PHASES'
source=(no1.md)
_helper() { cat no2.md; }
prepare() { cat k1.md; }
package_demo()
{
    if true; then { cat k2.md; }; fi
    find . -exec cat {} \;
    cat k3.md
}
other() {
    cat no3.md
}
function check { cat k4.md; }
cat no4.md
package () {
    cat k5.md
}
_helper () { cat no5.md; }
check	( ) { cat k6.md; }
function package_demo () { cat k7.md; }
function other () { cat no6.md; }
build() (
    cat k8.md
)
PHASES
got="$(_recipe_shell_words < "$tmp/recipe-words" | grep -E '^(k|no)[0-9]')"
want="$(printf 'k%s.md\n' 1 '2 b' 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21)"
[[ "$got" == "$want" ]] || fail "the recipe word scanner printed: $got"
got="$(_recipe_shell_words phases < "$tmp/recipe-phases" | grep -E '^(k|no)[0-9]')"
[[ "$got" == $'k1.md\nk2.md\nk3.md\nk4.md\nk5.md\nk6.md\nk7.md\nk8.md' ]] || fail "the recipe phase scanner printed: $got"

# A tracked file that a configured line or a hand-written template installs ships in the release
# tarball, although the filter drops its kind. Other documentation stays out.
named_repo="$tmp/named-files"
named_tarball="$named_repo/aur/demo-1.0.0.tar.gz"
# Usage: run_named_cli <aurgen arguments...>
run_named_cli() {
    local rc=0
    unknown_repo="$named_repo" release_stub="$tmp/named-bin" run_unknown_cli "$@" || rc=$?
    cat -- "$tmp/unknown.err" >> "$tmp/unknown.out"
    return "$rc"
}
# --build-only asks makepkg which package it writes and expects that file.
cp -R -- "$release_stub" "$tmp/named-bin"
cat >| "$tmp/named-bin/makepkg" <<'STUB'
#!/bin/bash
package="$PWD/demo-1.0.0-1-any.pkg.tar.zst"
case " $* " in
    *" --packagelist "*) printf '%s\n' "$package" ;;
    *" --printsrcinfo "*) ;;
    *) : >| "$package" ;;
esac
STUB
printf '#!/bin/bash\nexit 0\n' > "$tmp/named-bin/namcap"
chmod +x "$tmp/named-bin/namcap"
# Usage: named_config <package lines...>
named_config() {
    printf '%s\n' 'package:' '  name: demo' '  check: false' "$@" >| "$named_repo/aur/aurgen.install.yaml"
}
# Fail unless the tarball holds exactly these files. git archive lists directories too.
# Usage: expect_named_members <row> <file...>
expect_named_members() {
    local row="$1" listing
    shift
    listing="$(tar -tzf "$named_tarball" | grep -v '/$' | LC_ALL=C sort)" || fail "$row: no tarball" "$tmp/unknown.out"
    [[ "$listing" == "$(printf '%s\n' "$@")" ]] || fail "$row: the tarball holds: $listing" "$tmp/unknown.out"
}
# Run package() of the written recipe on the unpacked tarball, as makepkg does.
expect_named_package() {
    local row="$1" file
    shift
    rm -rf -- "$tmp/named-src" "$tmp/named-pkg"
    mkdir -p "$tmp/named-src" "$tmp/named-pkg"
    tar -xzf "$named_tarball" -C "$tmp/named-src" || fail "$row: cannot unpack the tarball"
    (
        cd "$tmp/named-src" || exit 1
        # shellcheck disable=SC2034 # Read by package()
        srcdir="$tmp/named-src" pkgdir="$tmp/named-pkg"
        set -e
        # shellcheck source=/dev/null
        source "$named_repo/aur/PKGBUILD"
        package
    ) > "$tmp/named-package.out" 2>&1 || fail "$row: package() failed" "$tmp/named-package.out"
    for file in "$@"; do
        [[ -f "$tmp/named-pkg/$file" ]] || fail "$row: the package lacks $file"
    done
}
mkdir -p "$named_repo/aur" "$named_repo/bin"
git -C "$named_repo" init -q
git -C "$named_repo" config user.email "t@example.com"
git -C "$named_repo" config user.name "t"
git -C "$named_repo" config commit.gpgsign false
git -C "$named_repo" config tag.gpgsign false
git -C "$named_repo" remote add origin "https://github.com/testuser/demo.git"
printf '#!/bin/sh\necho demo\n' > "$named_repo/bin/demo"
chmod +x "$named_repo/bin/demo"
for name in README CHANGELOG NOTES; do
    printf '%s\n' "$name" > "$named_repo/$name.md"
done
printf '* text=auto\n' > "$named_repo/.gitattributes"
git -C "$named_repo" add bin/demo README.md CHANGELOG.md NOTES.md .gitattributes
git -C "$named_repo" commit -q -m init
git -C "$named_repo" tag v1.0.0

named_config
run_named_cli local --build-only || fail "local failed without a post_package line" "$tmp/unknown.out"
expect_named_members "no line names a file" bin/demo
grep -Fq 'Keeping ' "$tmp/unknown.out" && fail "local logged a kept file although no line names one" "$tmp/unknown.out"
grep -Fxq '/README.md export-ignore' "$named_repo/.gitattributes" || fail "README.md is not export-ignored by default" "$named_repo/.gitattributes"

# The changed config regenerates the template, and the next run finds that template current.
doc_line="    - 'install -Dm644 README.md \"CHANGELOG.md\" -t \"\$pkgdir/usr/share/doc/\$pkgname/\"'"
named_config '  post_package:' "$doc_line"
run_named_cli local --build-only || fail "local failed with a post_package line" "$tmp/unknown.out"
grep -Fq 'changed since PKGBUILD.0 was generated' "$tmp/unknown.out" || fail "a new post_package line did not regenerate the template" "$tmp/unknown.out"
expect_named_members "post_package" CHANGELOG.md README.md bin/demo
expect_named_package "post_package" usr/share/doc/demo/README.md usr/share/doc/demo/CHANGELOG.md
[[ "$(grep -o 'Keeping [^ ]*' "$tmp/unknown.out")" == $'Keeping CHANGELOG.md\nKeeping README.md' ]] \
    || fail "local did not log exactly the files a line keeps" "$tmp/unknown.out"
grep -Eq '^/(README|CHANGELOG)\.md ' "$named_repo/.gitattributes" && fail "a named file is still export-ignored" "$named_repo/.gitattributes"
grep -Fxq '/NOTES.md export-ignore' "$named_repo/.gitattributes" || fail "NOTES.md lost its export-ignore line" "$named_repo/.gitattributes"
run_named_cli local --build-only || fail "a second local run failed" "$tmp/unknown.out"
grep -Fq 'changed since PKGBUILD.0 was generated' "$tmp/unknown.out" && fail "an unchanged config regenerated the template" "$tmp/unknown.out"
run_named_cli aur || fail "aur failed with a post_package line" "$tmp/unknown.out"
expect_named_members "aur post_package" CHANGELOG.md README.md bin/demo

# package.exclude naming the file still drops it; prepare, build and check lines count too.
named_config '  exclude: [README.md]' '  post_package:' "$doc_line"
run_named_cli local --build-only || fail "local failed with an excluded file" "$tmp/unknown.out"
expect_named_members "package.exclude" CHANGELOG.md bin/demo
# shellcheck disable=SC2016 # $srcdir is for makepkg
printf '%s\n' 'package:' '  name: demo' '  check: test -f NOTES.md' '  prepare:' '    - test -f ./README.md' \
    '  build:' '    - test -f "$srcdir/CHANGELOG.md"' >| "$named_repo/aur/aurgen.install.yaml"
run_named_cli local --build-only || fail "local failed with prepare, build and check lines" "$tmp/unknown.out"
expect_named_members "prepare, build and check" CHANGELOG.md NOTES.md README.md bin/demo

# A hand-written template has no stamp; its package() names the file. Its comments do not count.
named_config
run_named_cli local --build-only || fail "local failed before the hand-written template" "$tmp/unknown.out"
expect_named_members "a removed line" bin/demo
rm -f -- "$named_repo/aur/.PKGBUILD.0.stamp"
# shellcheck disable=SC2016 # $pkgdir and $pkgname are for makepkg
sed -i 's|^package() {$|&\n    # NOTES.md stays out\n    install -Dm644 README.md "$pkgdir/usr/share/doc/$pkgname/README.md"|' "$named_repo/aur/PKGBUILD.0"
for mode in "local --build-only" aur; do
    # shellcheck disable=SC2086 # The row holds the mode and its option.
    run_named_cli $mode || fail "$mode failed with a hand-written template" "$tmp/unknown.out"
    expect_named_members "hand-written template, $mode" README.md bin/demo
    grep -Fq 'Keeping README.md in the tarball' "$tmp/unknown.out" || fail "$mode did not log README.md" "$tmp/unknown.out"
done
expect_named_package "hand-written template" usr/share/doc/demo/README.md
# So does one whose header has a space before the parentheses.
sed -i 's|^package() {$|package () {|' "$named_repo/aur/PKGBUILD.0"
grep -Fqx 'package () {' "$named_repo/aur/PKGBUILD.0" || fail "the spaced package () header was not written"
run_named_cli local --build-only || fail "local failed with a package () header" "$tmp/unknown.out"
expect_named_members "package () header" README.md bin/demo
expect_named_package "package () header" usr/share/doc/demo/README.md

# local and aur ship the data files inside a Python package directory and log each one once,
# also one that a recipe line names.
printf '[build-system]\nrequires = ["setuptools"]\nbuild-backend = "setuptools.build_meta"\n' > "$named_repo/pyproject.toml"
mkdir -p "$named_repo/src/pkg/templates" "$named_repo/src/pkg/data"
touch "$named_repo/src/pkg/__init__.py" "$named_repo/src/pkg/templates/page.html" \
    "$named_repo/src/pkg/data/rows.csv" "$named_repo/src/pkg/x.pyc"
rm -f -- "$named_repo/aur/PKGBUILD.0"
git -C "$named_repo" add -f pyproject.toml src
git -C "$named_repo" commit -q -m python
git -C "$named_repo" tag -f v1.0.0 >/dev/null
named_config '  post_package:' "    - 'test -f src/pkg/data/rows.csv'"
for mode in "local --build-only" aur; do
    # shellcheck disable=SC2086 # The row holds the mode and its option.
    run_named_cli $mode || fail "$mode failed with Python package data" "$tmp/unknown.out"
    expect_named_members "Python package data, $mode" bin/demo pyproject.toml src/pkg/__init__.py \
        src/pkg/data/rows.csv src/pkg/templates/page.html
    [[ "$(grep -o '\[[a-z]*\] Keeping [^ ]* .*directory' "$tmp/unknown.out")" == \
        "[${mode%% *}] Keeping src/pkg/data/rows.csv in the tarball because it is in a Python package directory
[${mode%% *}] Keeping src/pkg/templates/page.html in the tarball because it is in a Python package directory" ]] \
        || fail "$mode did not log each package data file once" "$tmp/unknown.out"
    [[ "$(grep -c 'Keeping ' "$tmp/unknown.out")" == 2 ]] || fail "$mode logged a kept file twice" "$tmp/unknown.out"
done

# Gitlink filtering matches slash-terminated directory rules (including built-in
# excluded directories) without applying file-extension rules to gitlinks or
# slash-terminated rules to regular files.
(
    gitlink_repo="$tmp/gitlink-rules"
    mkdir -p "$gitlink_repo"
    git -C "$gitlink_repo" init -q
    git -C "$gitlink_repo" config user.email "t@example.com"
    git -C "$gitlink_repo" config user.name "t"
    git -C "$gitlink_repo" config commit.gpgsign false
    git -C "$gitlink_repo" config tag.gpgsign false
    printf 'payload\n' > "$gitlink_repo/src.txt"
    git -C "$gitlink_repo" add src.txt
    git -C "$gitlink_repo" commit -q -m base
    sub_oid=$(git -C "$gitlink_repo" rev-parse HEAD)
    git -C "$gitlink_repo" update-index --add --cacheinfo "160000,${sub_oid},doc"
    git -C "$gitlink_repo" update-index --add --cacheinfo "160000,${sub_oid},vendor/lib.md"
    git -C "$gitlink_repo" commit -q -m with-gitlinks
    git -C "$gitlink_repo" tag v1.0.0

    export PROJECT_ROOT="$gitlink_repo"
    export ARCHIVE_MTIME="--mtime=@1700000000"
    # shellcheck source=../lib/project-metadata.sh
    source "$ROOT/lib/project-metadata.sh"
    set +e

    # A gitlink ending in .md is a directory, not a markdown file, so *.md must not hide it.
    # shellcheck disable=SC2034 # Read by filter_pkgbuild_sources
    PKG_KEEP=()
    # shellcheck disable=SC2034 # Read by filter_pkgbuild_sources
    PKG_EXCLUDE=()
    if aur_create_tarball v1.0.0 "$tmp/gitlink-md.tar.gz" 2>"$tmp/gitlink-md.err"; then
        fail "gitlink named vendor/lib.md was silently excluded by *.md"
    fi
    grep -Fxq -- '[aur] Cannot archive selected submodule "vendor/lib.md".' "$tmp/gitlink-md.err" \
        || fail "gitlink refusal should name vendor/lib.md" "$tmp/gitlink-md.err"
    [[ ! -e "$tmp/gitlink-md.tar.gz" ]] || fail "refused vendor/lib.md left a tarball behind"

    # Built-in directory exclusion (doc/*) excludes gitlink doc, slash-terminated vendor/lib.md/
    # excludes gitlink vendor/lib.md, and slash-terminated src.txt/ must not exclude regular file src.txt.
    # shellcheck disable=SC2034 # Read by filter_pkgbuild_sources
    PKG_EXCLUDE=("vendor/lib.md/" "src.txt/")
    aur_create_tarball v1.0.0 "$tmp/gitlink-ok.tar.gz" 2>"$tmp/gitlink-ok.err" \
        || fail "excluded gitlinks blocked release tarball" "$tmp/gitlink-ok.err"
    gl_listing=$(tar -tzf "$tmp/gitlink-ok.tar.gz")
    if [[ "$gl_listing" != "src.txt" ]]; then
        fail "unexpected tarball listing for gitlink rules: ${gl_listing}"
    fi

    # Slash-terminated keep overrides built-in directory exclusion for gitlink doc.
    # shellcheck disable=SC2034 # Read by filter_pkgbuild_sources
    PKG_KEEP=("doc/")
    if aur_create_tarball v1.0.0 "$tmp/gitlink-keep-doc.tar.gz" 2>"$tmp/gitlink-keep-doc.err"; then
        fail "gitlink doc kept via doc/ was archived"
    fi
    grep -Fxq -- '[aur] Cannot archive selected submodule "doc".' "$tmp/gitlink-keep-doc.err" \
        || fail "kept doc gitlink refusal should name doc" "$tmp/gitlink-keep-doc.err"
    [[ ! -e "$tmp/gitlink-keep-doc.tar.gz" ]] || fail "refused doc gitlink left a tarball behind"
) || exit 1

# doc/AUR.md must say that a selected submodule is refused, not silently omitted, and how to exclude it.
if [[ -f "$ROOT/doc/AUR.md" ]]; then
    tarball_section="$(awk '
        /^#+ / { in_section = ($0 == "### Tarball Creation"); next }
        in_section
    ' "$ROOT/doc/AUR.md")"
    [[ -n "$tarball_section" ]] || fail "doc/AUR.md has no Tarball Creation section"
    grep -F -q -- "only the main repository's files" <<<"$tarball_section" \
        && fail "doc/AUR.md still says submodules are silently left out of the tarball"
    submodule_bullet="$(grep -F -- '- **Submodules:**' <<<"$tarball_section")"
    [[ -n "$submodule_bullet" ]] || fail "doc/AUR.md Tarball Creation has no submodule note"
    for phrase in 'does not silently omit them' '`local` mode and `aur` mode' 'refuse to build or accept the archive' \
        'Cannot archive selected submodule "<path>".' '`package.exclude: [<path>/]`' '`tests/` is not one of them'; do
        grep -F -q -- "$phrase" <<<"$submodule_bullet" \
            || fail "doc/AUR.md submodule note does not say: $phrase"
    done

    # Every directory the note names as a built-in excluded directory must really drop a
    # submodule under it, and a submodule under tests/ (bats, googletest) must still be refused.
    example_list="$(sed -n 's/.*built-in excluded directory (such as \([^)]*\)).*/\1/p' <<<"$submodule_bullet")"
    [[ -n "$example_list" ]] || fail "doc/AUR.md submodule note names no built-in excluded directory example"
    example_dirs=()
    while IFS= read -r example_dir; do
        example_dirs+=("$example_dir")
    done < <(grep -o -- '`[^`]*/`' <<<"$example_list" | tr -d '`')
    (( ${#example_dirs[@]} > 0 )) || fail "doc/AUR.md submodule note example has no directory: $example_list"
    (
        doc_repo="$tmp/gitlink-doc-dirs"
        mkdir -p "$doc_repo"
        git -C "$doc_repo" init -q
        git -C "$doc_repo" config user.email "t@example.com"
        git -C "$doc_repo" config user.name "t"
        git -C "$doc_repo" config commit.gpgsign false
        git -C "$doc_repo" config tag.gpgsign false
        printf 'payload\n' > "$doc_repo/src.txt"
        git -C "$doc_repo" add src.txt
        git -C "$doc_repo" commit -q -m base
        sub_oid=$(git -C "$doc_repo" rev-parse HEAD)
        for example_dir in "${example_dirs[@]}"; do
            git -C "$doc_repo" update-index --add --cacheinfo "160000,${sub_oid},${example_dir}sub"
        done
        git -C "$doc_repo" commit -q -m documented-dirs
        git -C "$doc_repo" tag v1.0.0
        git -C "$doc_repo" update-index --add --cacheinfo "160000,${sub_oid},tests/bats"
        git -C "$doc_repo" commit -q -m tests-submodule
        git -C "$doc_repo" tag v2.0.0

        export PROJECT_ROOT="$doc_repo"
        export ARCHIVE_MTIME="--mtime=@1700000000"
        # shellcheck source=../lib/project-metadata.sh
        source "$ROOT/lib/project-metadata.sh"
        set +e
        # shellcheck disable=SC2034 # Read by filter_pkgbuild_sources
        PKG_KEEP=()
        # shellcheck disable=SC2034 # Read by filter_pkgbuild_sources
        PKG_EXCLUDE=()

        aur_create_tarball v1.0.0 "$tmp/gitlink-doc-dirs.tar.gz" 2>"$tmp/gitlink-doc-dirs.err" \
            || fail "submodules under documented built-in excluded directories (${example_dirs[*]}) were refused" \
                "$tmp/gitlink-doc-dirs.err"
        [[ "$(tar -tzf "$tmp/gitlink-doc-dirs.tar.gz")" == "src.txt" ]] \
            || fail "unexpected tarball listing for documented built-in excluded directories"

        if aur_create_tarball v2.0.0 "$tmp/gitlink-tests.tar.gz" 2>"$tmp/gitlink-tests.err"; then
            fail "submodule under tests/ was silently left out"
        fi
        grep -Fxq -- '[aur] Cannot archive selected submodule "tests/bats".' "$tmp/gitlink-tests.err" \
            || fail "tests/ submodule refusal should name tests/bats" "$tmp/gitlink-tests.err"
        [[ ! -e "$tmp/gitlink-tests.tar.gz" ]] || fail "refused tests/ submodule left a tarball behind"
    ) || exit 1
else
    printf 'SKIP: doc/AUR.md absent (trimmed source tree), submodule doc row not run\n'
fi
