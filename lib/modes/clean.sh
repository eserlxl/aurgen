#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen clean mode-specific logic

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

init_error_trap

_aurgen_validate_physical_dirs() {
    local dir physical requested
    for dir in "$@"; do
        physical=$(command -p realpath -m -- "$dir") || return 1
        requested=$(command -p realpath -ms -- "$dir") || return 1
        if [[ -L "$dir" || "$physical" != "$requested" || ( -e "$dir" && ! -d "$dir" ) ]] || aurgen_is_git_root "$dir"; then
            err "[aurgen] Unsafe report output directory '$dir'. Expected a non-symlink directory."
            return 1
        fi
    done
}

aurgen_validate_report_dirs() {
    if [[ -n "${PROJECT_ROOT:-}" ]]; then
        aurgen_validate_output_dirs "$@"
    else
        # Sourced callers can supply physical output directories without aurgen_init.
        _aurgen_validate_physical_dirs "$AUR_DIR" "$@"
    fi
}

_clean_test_report() {
    local report="$1"
    [[ -f "$report" && ! -L "$report" ]] || return 0
    [[ "$report" -ef "${AURGEN_LOG:-}" || "$report" -ef "${AURGEN_ERROR_LOG:-}" ]] && return 0
    rm -f -- "$report"
}

# Replace a file via a fresh sibling so symlinks and hard links never route writes outside.
_aurgen_replace_file_from() {
    local src="$1" dest="$2" dir='.' name="$2" staged
    [[ -n "$dest" ]] || return 1
    if [[ "$dest" == */* ]]; then
        dir="${dest%/*}"
        name="${dest##*/}"
        [[ -n "$dir" ]] || dir='/'
    fi
    [[ -n "$name" && "$name" != . && "$name" != .. ]] || return 1
    staged=$(mktemp -- "${dir%/}/.${name#.}.XXXXXX") || return 1
    if ! cp -pT -- "$src" "$staged" || ! mv -fT -- "$staged" "$dest"; then
        rm -f -- "$staged"
        return 1
    fi
}

# --- Cleanup lingering lock and generated files at script start or before modes ---
cleanup() {
    # Leave .aurgen.lock. Unlinking it lets a second run flock a new inode.
    # Snapshot the files the next run is about to replace.
    # aurgen test sets AURGEN_KEEP_PREV so later cleanups keep that first snapshot.
    # OUT_DIR is aur/dry-run during a dry run, so published files stay put.
    # 'keep-recipe' leaves PKGBUILD, .SRCINFO and their .prev copies untouched.
    local out="${OUT_DIR:-$AUR_DIR}" test_dir="${1:-${TEST_DIR:-}}" keep_recipe="${2:-}"
    aurgen_validate_output_dirs "$out" || return 1
    # Older standalone callers use a dedicated directory for timestamped logs.
    # Only completed run manifests identify reports in the shared test root.
    if [[ "${AURGEN_KEEP_PREV:-}" != 1 && -d "$test_dir" && ! "$test_dir" -ef "$AUR_DIR/test" ]]; then
        local report
        _aurgen_validate_physical_dirs "$test_dir" || return 1
        if [[ ! -e "$test_dir/.aurgen-reports" && ! -L "$test_dir/.aurgen-reports" ]]; then
            for report in "$test_dir"/test-*-*.log; do
                [[ "${report##*/}" =~ ^test-(local|aur|git)-[0-9]+\.log$ ]] || continue
                _clean_test_report "$report" || return 1
            done
        fi
    fi
    if [[ "$keep_recipe" == keep-recipe ]]; then
        rm -f -- "$out/PKGBUILD.git"
    else
        if [[ "${AURGEN_KEEP_PREV:-}" != 1 ]]; then
            if [[ -f "$out/PKGBUILD" ]]; then
                _aurgen_replace_file_from "$out/PKGBUILD" "$out/PKGBUILD.prev" || return 1
            fi
            if [[ -f "$out/.SRCINFO" ]]; then
                _aurgen_replace_file_from "$out/.SRCINFO" "$out/.SRCINFO.prev" || return 1
            fi
        fi
        rm -f -- "$out/PKGBUILD" "$out/PKGBUILD.git" "$out/.SRCINFO"
    fi
    # Remove any generated tarballs and signatures
    rm -f "$out/${PKGNAME}-"*.tar.gz
    rm -f "$out/${PKGNAME}-"*.tar.gz.sig
    rm -f "$out/${PKGNAME}-"*.tar.gz.asc
    # Remove any generated package files
    rm -f "$out"/*.pkg.tar.*
    if [[ "$out" == "$AUR_DIR/dry-run" ]]; then
        # aurgen_init already wrote this run's scriptlet next to the dry-run PKGBUILD.0;
        # keep the one it names and drop only stale copies.
        local keep_install="" f
        keep_install=$(pkgbuild_install_file "${PKGBUILD0:-$out/PKGBUILD.0}" 2>/dev/null || true)
        for f in "$out"/*.install; do
            [[ -e "$f" ]] || continue
            if [[ -n "$keep_install" && "${f##*/}" == "$keep_install" ]]; then
                continue
            fi
            rm -f -- "$f"
        done
    fi
}

_clean_test_reports() {
    local test_dir="$1" dir manifest name
    for dir in "$test_dir"/run.????????; do
        manifest="$dir/.aurgen-reports"
        [[ -d "$dir" && ! -L "$dir" && -f "$manifest" && ! -L "$manifest" ]] || continue
        [[ "$manifest" -ef "${AURGEN_LOG:-}" || "$manifest" -ef "${AURGEN_ERROR_LOG:-}" ]] && continue
        aurgen_is_git_root "$dir" && continue
        while IFS= read -r name; do
            [[ "$name" != */* && ( "$name" == test-*.log || "$name" == diff-*.log ) ]] || continue
            _clean_test_report "$dir/$name" || return 1
        done < "$manifest" || return 1
        rm -f -- "$manifest" || return 1
        rmdir --ignore-fail-on-non-empty -- "$dir" || return 1
    done
}

_clean_is_candidate_dir() {
    local dir="$1" clone_root="$2"
    [[ -d "$dir" && ! -L "$dir" && "$clone_root" != "$dir" && "$clone_root" != "$dir/"* ]]
}

# A recursive cleanup must leave the entire tree if it holds a repository or backup.
_clean_remove_dir() {
    local dir="$1" clone_root="$2" recorded="${3:-}" protected id
    _clean_is_candidate_dir "$dir" "$clone_root" || return 0
    if [[ -n "$recorded" ]]; then
        id=$(aurgen_build_dir_id "$dir") || return 1
        [[ "$id" == "$recorded" ]] || return 0
    fi
    # shellcheck disable=SC2016 # The child shell receives the HEAD path as $1.
    protected=$(find "$dir" \( -name .git -o -name '.aurgen-recovery.*' -o \
        -name '.aur-init-backup.*' -o -name '.aurgen-upload.*' -o \
        \( -name HEAD -exec /bin/sh -c 'test -d "${1%/*}/objects" && test -d "${1%/*}/refs"' sh {} \; \) \) \
        -print -quit) || return 1
    [[ -z "$protected" ]] || return 0
    if [[ -n "$recorded" ]]; then
        # The directory may have been replaced during the recursive scan.
        id=$(aurgen_build_dir_id "$dir") || return 1
        [[ "$id" == "$recorded" ]] || return 0
        rm -rf -- "$dir"
    else
        find "$dir" -depth \( -type f \( -name '*.shellcheck.txt' -o -name '*.bashn.txt' \) -o -type d -empty \) -delete
    fi
}

# makepkg extracts sources under src/. Some recipes also unpack beside the PKGBUILD.
_clean_build_dirs() (
    local LC_ALL=C published clone_root subdir slashes root dir prefix record recorded version
    local depth="${MAXDEPTH:-5}"
    local lib_dir="${LIB_INSTALL_DIR:-$(dirname -- "${BASH_SOURCE[0]}")/..}"
    # shellcheck disable=SC1091
    . "$lib_dir/config.sh" || return 1
    # shellcheck disable=SC1091
    . "$lib_dir/aur-integration.sh" || return 1
    _aur_validate_package_name "$PKGNAME" || return 1
    load_aur_integration_config >/dev/null || return 1
    clone_root=$(realpath -m -- "$AUR_REPO_DIR") || return 1
    published=$(realpath -e -- "$AUR_DIR") || return 1

    if [[ ! "$depth" =~ ^[0-9]+$ ]]; then
        err "[clean] Invalid search depth '$depth'."
        return 1
    fi
    _clean_remove_dir "$published/lint" "$clone_root" || return 1
    for subdir in '' /src /dry-run /dry-run/src; do
        # A child of this directory is one level deeper than its slash count.
        slashes="${subdir//[^\/]/}"
        (( ${#slashes} < 10#$depth )) || continue
        root="$published$subdir"
        if [[ -L "$root" ]] || aurgen_is_git_root "$root"; then
            continue
        fi
        # aur/ itself can serve as the clone parent alongside build outputs.
        if [[ "$clone_root" == "$published/"* && ( "$root" == "$clone_root" || "$root" == "$clone_root/"* ) ]]; then
            continue
        fi
        prefix=$(aurgen_build_record_prefix "${root%/src}" "$root")
        for record in "$prefix"*; do
            recorded=$(aurgen_read_build_record "$record") || continue
            dir="$root/$PKGNAME-${record#"$prefix"}"
            _clean_remove_dir "$dir" "$clone_root" "$recorded" || return 1
            [[ -d "$dir" && ! -L "$dir" ]] && continue
            rm -f -- "$record" || return 1
        done
        # Old previews may leave empty numeric release directories without a record.
        # rmdir checks emptiness at removal time.
        [[ "$subdir" == /dry-run ]] || continue
        for dir in "$root/$PKGNAME-"[0-9]*; do
            version=${dir#"$root/$PKGNAME-"}
            [[ "$version" =~ ^[0-9]+(\.[0-9]+)+$ ]] || continue
            [[ ! -e "$prefix$version" && ! -L "$prefix$version" ]] || continue
            _clean_is_candidate_dir "$dir" "$clone_root" || continue
            rmdir --ignore-fail-on-non-empty -- "$dir" || return 1
        done
    done
)

# True when Git can restore <dir>/PKGBUILD and, when present, <dir>/.SRCINFO:
# each is tracked and matches the committed version. git diff succeeds for an
# untracked file, so ls-files must vouch for it first. Read-only queries;
# outside a work tree the recipe is unrecoverable.
_clean_recipe_in_git() {
    local dir="$1" file
    for file in PKGBUILD .SRCINFO; do
        [[ "$file" == PKGBUILD || -e "$dir/$file" || -L "$dir/$file" ]] || continue
        GIT_OPTIONAL_LOCKS=0 git -C "$dir" ls-files --error-unmatch -- "$file" >/dev/null 2>&1 || return 1
        GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --quiet --no-ext-diff --no-textconv HEAD -- "$file" >/dev/null 2>&1 || return 1
    done
}

mode_clean() {
    local out="${OUT_DIR:-$AUR_DIR}" lock_fd
    local dry="$AUR_DIR/dry-run" dry_lock_fd
    local test_dir="$AUR_DIR/test" golden_dir="$AUR_DIR/golden"
    aurgen_validate_output_dirs "$out" "$dry" "$test_dir" "$golden_dir" || exit 1
    # An aur run holds this lock while it updates PKGBUILD. Refuse while it is
    # taken, and hold it until clean ends so a run that starts meanwhile aborts.
    mkdir -p "$out"
    exec {lock_fd}>>"$out/.aurgen.lock"
    if ! aurgen_lock_output "$lock_fd" "$out/.aurgen.lock"; then
        err "[clean] An aur run holds $out/.aurgen.lock; wait for it to finish, then run aurgen clean again."
        exit 1
    fi
    mkdir -p -- "$dry" || exit 1
    exec {dry_lock_fd}>>"$dry/.aurgen.lock" || exit 1
    if ! aurgen_lock_output "$dry_lock_fd" "$dry/.aurgen.lock"; then
        err "[clean] A dry run holds $dry/.aurgen.lock; wait for it to finish, then run aurgen clean again."
        exit 1
    fi
    # A hand-written recipe aurgen has not imported is user data, not output.
    # PKGBUILD.0 and its stamp are git-ignored, so a fresh clone of a project
    # that tracks its generated recipe and config lacks them: beside a config,
    # a recipe (PKGBUILD and any .SRCINFO) Git can restore unchanged is deleted
    # as documented. With no config at all the recipe is the pre-migration
    # source the next run imports.
    local keep_recipe=""
    if [[ "$out" == "$AUR_DIR" ]]; then
        local recipe_config="${AURGEN_CONFIG_FILE:-$AUR_DIR/aurgen.install.yaml}"
        if ! declare -F _import_recipe_unimported >/dev/null 2>&1; then
            local shell_opts
            shell_opts=$(set +o)
            # shellcheck source=../config-import.sh
            # shellcheck disable=SC1091
            . "${LIB_INSTALL_DIR:-$(dirname -- "${BASH_SOURCE[0]}")/..}/config-import.sh" || exit 1
            eval "$shell_opts"
        fi
        if _import_recipe_unimported "$recipe_config" "$AUR_DIR" &&
            { [[ ! -f "$recipe_config" ]] || ! _clean_recipe_in_git "$AUR_DIR"; }; then
            keep_recipe=keep-recipe
        fi
    fi
    warn "[clean] Removing generated files and directories..."
    _clean_build_dirs || exit 1
    _clean_test_reports "$test_dir" || exit 1
    cleanup "$test_dir" "$keep_recipe" || exit 1
    if [[ -n "$keep_recipe" ]]; then
        warn "[clean] Kept $AUR_DIR/PKGBUILD and .SRCINFO: aurgen has not imported them yet; run 'aurgen config import' to adopt the recipe."
    else
        rm -f "$out/PKGBUILD.prev" "$out/.SRCINFO.prev"
    fi
    # Dry runs write under aur/dry-run/ (lib/init.sh). Only generated files go;
    # the directory is removed when nothing else is left in it.
    rm -f "$dry/PKGBUILD" "$dry/PKGBUILD.git" "$dry/PKGBUILD.prev" \
        "$dry/PKGBUILD.0" "$dry/PKGBUILD.0.bak" "$dry/.PKGBUILD.0.stamp" "$dry/PKGBUILD.HEADER" \
        "$dry/aurgen.install.yaml" "$dry/aurgen.install.yaml.example" \
        "$dry/.SRCINFO" "$dry/.SRCINFO.prev" \
        "$dry/${PKGNAME}-"*.tar.gz "$dry/${PKGNAME}-"*.tar.gz.sig \
        "$dry/${PKGNAME}-"*.tar.gz.asc "$dry"/*.pkg.tar.* "$dry"/*.install
    rm -f -- "$golden_dir"/PKGBUILD.{local,aur,git}.golden
    rm -f -- "$dry/.aurgen.lock"
    rmdir --ignore-fail-on-non-empty "$dry"
    exec {dry_lock_fd}>&-
    # The lock goes last: until here a run that starts meanwhile still sees it held.
    rm -f "$out/.aurgen.lock"
    log "${GREEN}[clean] Clean complete.${RESET}"
    exec {lock_fd}>&-
}
