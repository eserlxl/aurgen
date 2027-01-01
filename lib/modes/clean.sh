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

# The maintainer file names (package.local_sources, aur_integration.extra_files) live in a leaf library.
if ! declare -F _aurgen_maintainer_files >/dev/null; then
    _clean_archive_dir="${LIB_INSTALL_DIR:-}"
    if [[ -z "$_clean_archive_dir" || ! -f "$_clean_archive_dir/aur-archive.sh" ]]; then
        _clean_archive_dir="$(dirname -- "$(dirname -- "${BASH_SOURCE[0]}")")"
    fi
    # shellcheck source=../aur-archive.sh
    # shellcheck disable=SC1091
    . "$_clean_archive_dir/aur-archive.sh" || return 1
    unset _clean_archive_dir
fi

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

# Set the named array to the release tarballs and signatures in <dir> that aurgen
# generates: <pkgname>-*.tar.gz and its .sig/.asc. package.local_sources and
# aur_integration.extra_files are maintainer files kept in aur/ under names that
# can match that pattern, so they are left out, together with every file in <dir>
# a configured symlink passes through on its way to its target (the set
# aurgen_protected_maintainer_files in lib/aur-archive.sh builds). cleanup deletes exactly this set
# and bin/aurgen moves exactly this set into the recovery directory first.
# Usage: aurgen_release_files <dir> <array name>
aurgen_release_files() {
    local dir="$1" f
    local -n _release_files="$2"
    local -A maintainer=()
    local -a candidates=()
    _release_files=()
    # With nothing to remove, the maintainer lists are not read at all.
    for f in "$dir/${PKGNAME}-"*.tar.gz "$dir/${PKGNAME}-"*.tar.gz.sig "$dir/${PKGNAME}-"*.tar.gz.asc; do
        [[ -e "$f" || -L "$f" ]] && candidates+=("$f")
    done
    (( ${#candidates[@]} )) || return 0
    aurgen_protected_maintainer_files "$dir" maintainer "[aurgen]" "refusing to remove release files from $dir" || return 1
    for f in "${candidates[@]}"; do
        [[ -n "${maintainer[${f##*/}]:-}" ]] && continue
        _release_files+=("$f")
    done
}

# Set the named array to the built packages in <dir> (*.pkg.tar.*) that cleanup removes.
# A maintainer file can be named like a package, and so can a file in <dir> that a
# maintainer symlink resolves through; neither is a build output, and nothing backs them
# up, so both stay.
# Usage: _clean_built_packages <dir> <array name>
_clean_built_packages() {
    local dir="$1" f
    local -n _built_packages="$2"
    local -A maintainer=()
    local -a candidates=()
    _built_packages=()
    for f in "$dir"/*.pkg.tar.*; do
        [[ -e "$f" || -L "$f" ]] && candidates+=("$f")
    done
    (( ${#candidates[@]} )) || return 0
    aurgen_protected_maintainer_files "$dir" maintainer "[aurgen]" "refusing to remove built packages from $dir" || return 1
    for f in "${candidates[@]}"; do
        [[ -n "${maintainer[${f##*/}]:-}" ]] && continue
        _built_packages+=("$f")
    done
}

_clean_save_recipe() {
    aurgen_keep_changed "$1" recipe "${2:-$1/}" PKGBUILD .SRCINFO PKGBUILD.git PKGBUILD.prev .SRCINFO.prev
}

_clean_protect_recipe() {
    local -n files="$2"
    # shellcheck disable=SC2034 # Output nameref.
    files=([PKGBUILD]=1 [PKGBUILD.git]=1 [.SRCINFO]=1 [PKGBUILD.prev]=1 [.SRCINFO.prev]=1)
    _aurgen_protect_symlink_chains "$1" "$2" clean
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
    # Settle which tarballs and packages go before anything is removed: a maintainer list
    # that cannot be read refuses the whole cleanup, not just its second half.
    local -a release_files=() built_packages=()
    aurgen_release_files "$out" release_files || return 1
    _clean_built_packages "$out" built_packages || return 1
    local -A kept_recipe=()
    if [[ "$keep_recipe" == keep-recipe ]]; then
        _clean_protect_recipe "$out" kept_recipe || return 1
    elif [[ -z "$keep_recipe" ]]; then
        _clean_save_recipe "$out" || return 1
    fi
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
    if [[ "$keep_recipe" != keep-recipe ]]; then
        if [[ -z "$keep_recipe" && "${AURGEN_KEEP_PREV:-}" != 1 ]]; then
            if [[ -f "$out/PKGBUILD" ]]; then
                _aurgen_replace_file_from "$out/PKGBUILD" "$out/PKGBUILD.prev" || return 1
            fi
            if [[ -f "$out/.SRCINFO" ]]; then
                _aurgen_replace_file_from "$out/.SRCINFO" "$out/.SRCINFO.prev" || return 1
            fi
        fi
        rm -f -- "$out/PKGBUILD" "$out/PKGBUILD.git" "$out/.SRCINFO" || return 1
    fi
    local file
    for file in "${release_files[@]}" "${built_packages[@]}"; do
        [[ -z "${kept_recipe[${file##*/}]:-}" ]] || continue
        rm -f -- "$file" || return 1
    done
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
            rm -f -- "$f" || return 1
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

# Print the first entry under a directory that marks a repository or backup.
_clean_find_protected() {
    # shellcheck disable=SC2016 # The child shell receives the HEAD path as $1.
    find "$1" \( -name .git -o -name '.aurgen-recovery.*' -o \
        -name '.aur-init-backup.*' -o -name '.aurgen-upload.*' -o \
        \( -name HEAD -exec /bin/sh -c 'test -d "${1%/*}/objects" && test -d "${1%/*}/refs"' sh {} \; \) \) \
        -print -quit
}

# Remove aurgen lint reports and the directories they leave empty; keep everything else.
_clean_lint_reports() {
    find "$1" -depth \( -type f \( -name '*.shellcheck.txt' -o -name '*.bashn.txt' \) -o -type d -empty \) -delete
}

# A recursive cleanup must leave the entire tree if it holds a repository or backup.
_clean_remove_dir() {
    local dir="$1" clone_root="$2" recorded="${3:-}" protected id
    _clean_is_candidate_dir "$dir" "$clone_root" || return 0
    if [[ -n "$recorded" ]]; then
        id=$(aurgen_build_dir_id "$dir") || return 1
        [[ "$id" == "$recorded" ]] || return 0
    fi
    protected=$(_clean_find_protected "$dir") || return 1
    [[ -z "$protected" ]] || return 0
    if [[ -n "$recorded" ]]; then
        # The directory may have been replaced during the recursive scan.
        id=$(aurgen_build_dir_id "$dir") || return 1
        [[ "$id" == "$recorded" ]] || return 0
        rm -rf -- "$dir"
    else
        _clean_lint_reports "$dir"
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
    # Only the clone directory matters here: a bad deploy-only value must not block clean.
    load_aur_repo_dir_config || return 1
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
            { [[ ! -f "$recipe_config" ]] || ! _import_recipe_in_git "$AUR_DIR"; }; then
            keep_recipe=keep-recipe
        fi
    fi
    # Refuse before removing anything when the maintainer files cannot be read.
    # shellcheck disable=SC2034 # filled by reference; only the check matters here
    local -a pending=()
    aurgen_release_files "$out" pending || exit 1
    _clean_built_packages "$out" pending || exit 1
    if [[ -z "$keep_recipe" ]]; then
        _clean_save_recipe "$out" || exit 1
    else
        local -A protected=()
        _clean_protect_recipe "$out" protected || exit 1
    fi
    _clean_save_recipe "$dry" "$out/dry-run." || exit 1
    aurgen_keep_changed "$dry" template "$out/dry-run." PKGBUILD.0.bak || exit 1
    warn "[clean] Removing generated files and directories..."
    _clean_build_dirs || exit 1
    _clean_test_reports "$test_dir" || exit 1
    cleanup "$test_dir" "${keep_recipe:-clean}" || exit 1
    if [[ -n "$keep_recipe" ]]; then
        warn "[clean] Kept $AUR_DIR/PKGBUILD and .SRCINFO: aurgen has not imported them yet; run 'aurgen config import' to adopt the recipe."
    else
        rm -f "$out/PKGBUILD.prev" "$out/.SRCINFO.prev"
        if aurgen_checksum_matches "$out/.aurgen-recipe.sha256" '# aurgen outputs'; then
            rm -f -- "$out/.aurgen-recipe.sha256"
        fi
    fi
    # Dry runs write under aur/dry-run/ (lib/init.sh). Only generated files go;
    # the directory is removed when nothing else is left in it.
    local record
    for record in "$dry/.aurgen-recipe.sha256" "$dry/.aurgen-template.sha256"; do
        if aurgen_checksum_matches "$record" '# aurgen outputs'; then
            rm -f -- "$record"
        fi
    done
    rm -f "$dry/PKGBUILD" "$dry/PKGBUILD.git" "$dry/PKGBUILD.prev" \
        "$dry/PKGBUILD.0" "$dry/PKGBUILD.0.bak" "$dry/.PKGBUILD.0.stamp" "$dry/PKGBUILD.HEADER" \
        "$dry/aurgen.install.yaml" "$dry/aurgen.install.yaml.example" \
        "$dry/.SRCINFO" "$dry/.SRCINFO.prev" \
        "$dry/${PKGNAME}-"*.tar.gz "$dry/${PKGNAME}-"*.tar.gz.sig \
        "$dry/${PKGNAME}-"*.tar.gz.asc "$dry"/*.pkg.tar.* "$dry"/*.install
    # A dry run copies package.local_sources beside its PKGBUILD; the originals in aur/ stay.
    local local_name
    for local_name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        rm -f -- "$dry/$local_name"
    done
    rm -f -- "$golden_dir"/PKGBUILD.{local,aur,git}.golden
    rm -f -- "$dry/.aurgen.lock"
    rmdir --ignore-fail-on-non-empty "$dry"
    exec {dry_lock_fd}>&-
    # The lock goes last: until here a run that starts meanwhile still sees it held.
    rm -f "$out/.aurgen.lock"
    log "${GREEN}[clean] Clean complete.${RESET}"
    exec {lock_fd}>&-
}
