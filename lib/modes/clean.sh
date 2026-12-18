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

# Print aur_integration.extra_files, one name per line, without changing the caller's AUR_* settings.
# Cleanup and the release collision check need that list alone, so this replaces the
# aur-archive.sh reader, which loads and validates the whole aur_integration section: a bad
# deploy-only value (auto_push, ssh_key, keywords) must not stop local or git runs. The modes
# that deploy still validate every key through load_aur_integration_config.
_aurgen_configured_extra_files() (
    if ! declare -F load_aur_extra_files_config >/dev/null 2>&1; then
        # A LIB_INSTALL_DIR without the leaf (a test stub directory) falls back to this library's own.
        local lib_dir="${LIB_INSTALL_DIR:-}"
        if [[ -z "$lib_dir" || ! -f "$lib_dir/aur-integration.sh" ]]; then
            lib_dir="$(dirname -- "$(dirname -- "${BASH_SOURCE[0]}")")"
        fi
        # shellcheck source=../aur-integration.sh
        # shellcheck disable=SC1091
        . "$lib_dir/aur-integration.sh" || exit 1
    fi
    load_aur_extra_files_config >/dev/null || exit 1
    if (( ${#AUR_EXTRA_FILES[@]} )); then
        printf '%s\n' "${AUR_EXTRA_FILES[@]}"
    fi
)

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

# Set the named array to the release tarballs and signatures in <dir> that aurgen
# generates: <pkgname>-*.tar.gz and its .sig/.asc. package.local_sources and
# aur_integration.extra_files are maintainer files kept in aur/ under names that
# can match that pattern, so they are left out, together with every file in <dir>
# a configured symlink passes through on its way to its target. cleanup deletes exactly this set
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
    _aurgen_maintainer_files maintainer || {
        err "[aurgen] Could not read aur_integration.extra_files; refusing to remove release files from $dir."
        return 1
    }
    _clean_default_maintainer_files "$dir" maintainer || {
        err "[aurgen] Could not read the maintainer files in $AUR_DIR/aurgen.install.yaml; refusing to remove release files from $dir."
        return 1
    }
    _clean_protect_symlink_chains "$dir" maintainer
    for f in "${candidates[@]}"; do
        [[ -n "${maintainer[${f##*/}]:-}" ]] && continue
        _release_files+=("$f")
    done
}

# Add to the named maintainer set the package.local_sources and aur_integration.extra_files
# of the project's default aur/aurgen.install.yaml when an alternate config (-c) is active
# and <dir> is aur/ itself: maintainer files stay in aur/ whichever config a run selects,
# so a name only the default config lists must survive cleanup too. Only those two lists
# are read, so the caller's PKG_* and AUR_* settings stay as loaded and a part of the
# default config the run does not use (an unfinished copy rule) does not block it.
# Usage: _clean_default_maintainer_files <dir> <assoc name>
# shellcheck disable=SC2004 # _default_maintainer names an associative array; keys are file names
_clean_default_maintainer_files() {
    local dir="$1" default key name listed
    local -n _default_maintainer="$2"
    [[ -n "${AURGEN_CONFIG_FILE:-}" && -n "${AUR_DIR:-}" && "$dir" -ef "$AUR_DIR" ]] || return 0
    default="$AUR_DIR/aurgen.install.yaml"
    [[ -f "$default" ]] || return 0
    [[ "$AURGEN_CONFIG_FILE" == "$default" || "$AURGEN_CONFIG_FILE" -ef "$default" ]] && return 0
    listed=$(_clean_read_maintainer_lists "$default") || return 1
    while IFS=$'\t' read -r key name; do
        [[ -z "$name" || -n "${_default_maintainer[$name]:-}" ]] || _default_maintainer[$name]="$key"
    done <<<"$listed"
}

# Print the package.local_sources and aur_integration.extra_files entries of <config>, one
# "<key><TAB><name>" line each, checked by the same rules as a full load. Every other
# section and key is skipped. Runs in a subshell, so no PKG_* or AUR_* setting changes.
# Usage: _clean_read_maintainer_lists <config>
_clean_read_maintainer_lists() (
    local config="$1" lib_dir line section="" key="" value name
    local -a extra=()
    if ! declare -F _pkg_set_inline >/dev/null 2>&1 || ! declare -F _aur_parse_extra_files >/dev/null 2>&1; then
        lib_dir="${LIB_INSTALL_DIR:-}"
        if [[ -z "$lib_dir" || ! -f "$lib_dir/config.sh" || ! -f "$lib_dir/aur-integration.sh" ]]; then
            lib_dir="$(dirname -- "$(dirname -- "${BASH_SOURCE[0]}")")"
        fi
        # shellcheck disable=SC1091
        . "$lib_dir/config.sh" || exit 1
        # shellcheck disable=SC1091
        . "$lib_dir/aur-integration.sh" || exit 1
    fi
    local LC_ALL=C
    if [[ ! -r "$config" ]]; then
        err "[config] Configuration file is not readable: $config"
        exit 1
    fi
    PKG_LOCAL_SOURCES=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        line="$(_yaml_strip_comment "$line")"
        [[ -z "${line//[[:space:]]}" ]] && continue
        if [[ "$line" != [[:space:]]* ]]; then
            section=""
            key=""
            [[ "$line" =~ ^([a-zA-Z_][a-zA-Z0-9_]*):[[:space:]]*$ ]] && section="${BASH_REMATCH[1]}"
            continue
        fi
        [[ "$section" == package || "$section" == aur_integration ]] || continue
        # A block-list item belongs to the last key header.
        if [[ "$line" =~ ^[[:space:]]*-[[:space:]]*(.*)$ ]]; then
            value="$(_yaml_trim "$(_yaml_unquote "$(_yaml_trim "${BASH_REMATCH[1]}")")")"
            [[ -n "$value" ]] || continue
            case "$section:$key" in
                package:local_sources) _pkg_add local_sources "$value" || exit 1 ;;
                aur_integration:extra_files)
                    _aur_parse_extra_files "$value" || exit 1
                    extra+=("${AUR_EXTRA_FILES[@]+"${AUR_EXTRA_FILES[@]}"}")
                    ;;
            esac
            continue
        fi
        if [[ ! "$line" =~ ^[[:space:]]+([^:]+):[[:space:]]*(.*)$ ]]; then
            key=""
            continue
        fi
        key="$(_yaml_trim "${BASH_REMATCH[1]}")"
        value="$(_yaml_trim "${BASH_REMATCH[2]}")"
        case "$section:$key" in
            package:local_sources) _pkg_set_inline local_sources "$value" || exit 1 ;;
            aur_integration:extra_files)
                value="$(_yaml_trim "$(_yaml_unquote "$value")")"
                [[ -n "$value" ]] || continue
                _aur_parse_extra_files "$value" || exit 1
                extra+=("${AUR_EXTRA_FILES[@]+"${AUR_EXTRA_FILES[@]}"}")
                ;;
        esac
    done < "$config" || exit 1
    for name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        printf 'package.local_sources\t%s\n' "$name"
    done
    for name in "${extra[@]+"${extra[@]}"}"; do
        printf 'aur_integration.extra_files\t%s\n' "$name"
    done
)

# Add to the named maintainer set every file directly in <dir> that a configured
# maintainer symlink passes through: each intermediate link and the final target.
# Removing any of them would leave the configured entry dangling, and nothing backs
# them up. The walk is bounded, so a symlink cycle cannot hang cleanup; a broken or
# external link simply ends it, and later validation still reports the entry.
# Usage: _clean_protect_symlink_chains <dir> <assoc name>
# shellcheck disable=SC2004 # _chain_maintainer names an associative array; keys are file names
_clean_protect_symlink_chains() {
    local dir="$1" physical name path link parent base hops
    local -n _chain_maintainer="$2"
    local -a names=("${!_chain_maintainer[@]}")
    physical=$(realpath -e -- "$dir" 2>/dev/null) || return 0
    for name in "${names[@]+"${names[@]}"}"; do
        path="$dir/$name"
        for (( hops = 0; hops < 40; hops++ )); do
            [[ -L "$path" ]] || break
            link=$(readlink -- "$path") || break
            # A relative target resolves against the physical directory holding the link.
            parent=$(realpath -e -- "${path%/*}" 2>/dev/null) || break
            [[ "$link" == /* ]] || link="${parent%/}/$link"
            path="$link"
            base="${path##*/}"
            [[ -n "$base" && "$base" != . && "$base" != .. ]] || break
            parent=$(realpath -e -- "${path%/*}" 2>/dev/null) || break
            if [[ "$parent" == "$physical" && -z "${_chain_maintainer[$base]:-}" ]]; then
                _chain_maintainer[$base]="${_chain_maintainer[$name]}"
            fi
        done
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
    _aurgen_maintainer_files maintainer || {
        err "[aurgen] Could not read aur_integration.extra_files; refusing to remove built packages from $dir."
        return 1
    }
    _clean_default_maintainer_files "$dir" maintainer || {
        err "[aurgen] Could not read the maintainer files in $AUR_DIR/aurgen.install.yaml; refusing to remove built packages from $dir."
        return 1
    }
    _clean_protect_symlink_chains "$dir" maintainer
    for f in "${candidates[@]}"; do
        [[ -n "${maintainer[${f##*/}]:-}" ]] && continue
        _built_packages+=("$f")
    done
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
        rm -f -- "$out/PKGBUILD.git" || return 1
    else
        if [[ "${AURGEN_KEEP_PREV:-}" != 1 ]]; then
            if [[ -f "$out/PKGBUILD" ]]; then
                _aurgen_replace_file_from "$out/PKGBUILD" "$out/PKGBUILD.prev" || return 1
            fi
            if [[ -f "$out/.SRCINFO" ]]; then
                _aurgen_replace_file_from "$out/.SRCINFO" "$out/.SRCINFO.prev" || return 1
            fi
        fi
        rm -f -- "$out/PKGBUILD" "$out/PKGBUILD.git" "$out/.SRCINFO" || return 1
    fi
    # Remove the generated tarballs and signatures; maintainer files of the same name stay.
    if (( ${#release_files[@]} )); then
        rm -f -- "${release_files[@]}" || return 1
    fi
    # Remove the built packages; maintainer files named like one stay.
    if (( ${#built_packages[@]} )); then
        rm -f -- "${built_packages[@]}" || return 1
    fi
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
