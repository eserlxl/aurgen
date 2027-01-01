#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Read-only static recipe checks for AUR integration: .SRCINFO field readers,
# install= and extra-file source resolution, local source and checksum checks, and
# the PKGBUILD hook reference analysis. A leaf library sourced by
# lib/aur-integration.sh; it reads the AUR_* configuration and calls the clone
# helpers defined there at run time, and never changes the AUR clone.

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

set -euo pipefail

# First "key = value" in a makepkg .SRCINFO. Leading tabs are normal.
# Usage: aur_srcinfo_field <key> <file> [keep-empty]
aur_srcinfo_field() {
    local key="$1"
    local file="$2"
    local line value
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*${key}[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
        value="${BASH_REMATCH[1]}"
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        if [[ -n "$value" || "${3:-}" == keep-empty ]]; then
            printf '%s\n' "$value"
            return 0
        fi
    done < "$file"
    return 1
}

# Collect distinct scriptlets from the pkgbase and all split-package sections.
# Usage: _aur_srcinfo_install_files <srcinfo> <array> [pkgbuild for incomplete metadata]
_aur_srcinfo_install_files() {
    local -n _files="$2"
    local LC_ALL=C line name fallback_pkgbuild="${3:-}"
    local -A seen=()
    _files=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*(install|pkgname)[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
        fallback_pkgbuild=""
        [[ "${BASH_REMATCH[1]}" == install ]] || continue
        name="${BASH_REMATCH[2]}"
        [[ -n "$name" ]] || continue
        [[ -z "${seen[$name]:-}" ]] || continue
        seen["$name"]=1
        _files+=("$name")
    done < "${1:-/dev/null}" || return 1

    # makepkg emits a pkgname section. A fragment without install or pkgname
    # leaves the recipe as the source of the active hook.
    if [[ -n "$fallback_pkgbuild" ]]; then
        name=$(pkgbuild_install_file "$fallback_pkgbuild") || return 1
        [[ -z "$name" ]] || _files+=("$name")
    fi
    for name in "${_files[@]}"; do
        if [[ "$name" == */* || "$name" == .* ]]; then
            err "[aur-integration] Invalid install= path in ${fallback_pkgbuild:-.SRCINFO}: $name"
            return 1
        fi
    done
}

_aur_resolve_install_source() {
    local path="$1" project="$2" preview_file="${4:-}" label="${5:-install file}" target
    local -n _resolved_source="$3"
    if IFS= read -r -d '' target < <(realpath -eqz -- "$path") && [[ -f "$target" ]] \
        && [[ "$target" == "${project%/}/"* || ( "$target" == "$preview_file" && ! -L "$path" ) ]]; then
        _resolved_source="$target"
        return 0
    fi
    err "[aur-integration] $label must resolve to a regular file within the project: $path"
    return 1
}

# Generated scriptlets live beside PKGBUILD. Hand-written ones can remain in AUR_DIR.
_aur_install_sources() {
    local srcinfo="$1" pkgbuild_src="$2" dir project name path resolved
    local preview_dir="" recipe_dir preview_file
    local -n _names="$3" _sources="$4"
    _aur_srcinfo_install_files "$srcinfo" "$3" "$pkgbuild_src" || return 1
    (( ${#_names[@]} )) || return 0
    dir=$(dirname -- "$pkgbuild_src") || return 1
    # Direct library callers can omit PROJECT_ROOT when the recipe directory is the project.
    IFS= read -r -d '' project < <(realpath -ez -- "${PROJECT_ROOT:-$dir}") || return 1
    if [[ "${5:-}" == preview && -n "${OUT_DIR:-}" ]]; then
        # A caller may preview a hook generated in a separate OUT_DIR. Keep links
        # unresolved here so only the exact output file can match outside the project.
        IFS= read -r -d '' preview_dir < <(realpath -msz -- "$OUT_DIR") || return 1
        IFS= read -r -d '' recipe_dir < <(realpath -msz -- "$dir") || return 1
        [[ "$recipe_dir" == "$preview_dir" ]] || preview_dir=""
    fi
    for name in "${_names[@]}"; do
        path="$dir/$name"
        preview_file="${preview_dir:+${preview_dir%/}/$name}"
        if [[ ! -e "$path" && ! -L "$path" && -n "${AUR_DIR:-}" ]]; then
            path="$AUR_DIR/$name"
            preview_file=""
        elif [[ -n "${AUR_DIR:-}" && "$dir" != "$AUR_DIR" && "$dir" -ef "${OUT_DIR:-}" && -f "$AUR_DIR/$name" ]]; then
            # copy_install_for_makepkg may already have copied the hand-written hook into OUT_DIR.
            _aur_resolve_install_source "$AUR_DIR/$name" "$project" resolved || return 1
        fi
        if [[ ! -e "$path" && ! -L "$path" ]]; then
            if [[ "${5:-}" == allow-missing ]]; then
                _sources["$name"]=""
                continue
            fi
            err "[aur-integration] install file not found: $path"
            return 1
        fi
        _aur_resolve_install_source "$path" "$project" resolved "$preview_file" || return 1
        _sources["$name"]="$resolved"
    done
}

# aur_integration.extra_files live in AUR_DIR and must resolve to regular files within the
# project. A name already in the sources map (an install scriptlet) is staged once, as the
# scriptlet. A missing file stops the caller unless allow-missing maps it to an empty source.
# package.local_sources, which source= lists, are staged the same way after the extra files.
# Usage: _aur_extra_sources <names-var> <sources-var> [allow-missing]
_aur_extra_sources() {
    local name path project resolved key
    local -a configured=("${AUR_EXTRA_FILES[@]+"${AUR_EXTRA_FILES[@]}"}")
    local -a local_sources=("${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}")
    local -A from_local=()
    local -n _extra_names="$1" _extra_sources="$2"
    _extra_names=()
    for name in "${local_sources[@]+"${local_sources[@]}"}"; do
        from_local["$name"]=1
        configured+=("$name")
    done
    (( ${#configured[@]} )) || return 0
    if [[ -z "${AUR_DIR:-}" ]]; then
        err "[aur-integration] aur_integration.extra_files and package.local_sources need the aur/ directory, but AUR_DIR is not set"
        return 1
    fi
    IFS= read -r -d '' project < <(realpath -ez -- "${PROJECT_ROOT:-$AUR_DIR}") || return 1
    for name in "${configured[@]}"; do
        [[ -z "${_extra_sources[$name]+set}" ]] || continue
        path="$AUR_DIR/$name"
        key=aur_integration.extra_files
        [[ -z "${from_local[$name]:-}" ]] || key=package.local_sources
        if [[ ! -e "$path" && ! -L "$path" ]]; then
            if [[ "${3:-}" != allow-missing ]]; then
                err "[aur-integration] extra file not found: $path (listed in $key)"
                return 1
            fi
            _extra_sources["$name"]=""
        else
            _aur_resolve_install_source "$path" "$project" resolved "" "extra file" || return 1
            _extra_sources["$name"]="$resolved"
        fi
        _extra_names+=("$name")
    done
}

# Deploy stages the extra files, so a tracked *.install among them is not stale.
# Usage: _aur_keep_staged_files <stale-array-var> [staged-name ...]
_aur_keep_staged_files() {
    local -n _stale_list="$1"
    shift
    (( $# && ${#_stale_list[@]} )) || return 0
    local name
    local -a kept=()
    local -A staged=()
    for name in "$@"; do
        staged["$name"]=1
    done
    for name in "${_stale_list[@]}"; do
        [[ -n "${staged[$name]:-}" ]] || kept+=("$name")
    done
    _stale_list=("${kept[@]+"${kept[@]}"}")
}

# A missing clone artifact is a new file on deploy. Existing entries must be regular files.
_aur_safe_clone_artifact() {
    [[ ! -L "$1" && ( ! -e "$1" || -f "$1" ) ]]
}

# AUR clone name. pkgbase wins (git mode stores the -git name there); else pkgname.
# An absent .SRCINFO uses PKGNAME. Preparation can also allow an empty file.
# Before regeneration, if-present accepts missing name fields without choosing a clone.
# Usage: aur_package_name [srcinfo [allow-empty-file|if-present]]
aur_package_name() {
    local LC_ALL=C
    local srcinfo="${1:-${SRCINFO:-}}" name
    if [[ ! -e "$srcinfo" && ! -L "$srcinfo" ]]; then
        name="${PKGNAME:-}"
    elif [[ ! -f "$srcinfo" || ! -r "$srcinfo" ]]; then
        err "[aur-integration] Cannot read .SRCINFO: $srcinfo"
        return 1
    elif ! name=$(aur_srcinfo_field pkgbase "$srcinfo" keep-empty) \
        && ! name=$(aur_srcinfo_field pkgname "$srcinfo" keep-empty); then
        [[ "${2:-}" == if-present ]] && return 0
        if [[ "${2:-}" != allow-empty-file || -s "$srcinfo" ]]; then
            err "[aur-integration] .SRCINFO has no pkgbase or pkgname"
            return 1
        fi
        name="${PKGNAME:-}"
    fi
    _aur_validate_package_name "$name" || return 1
    printf '%s\n' "$name"
}

# The AUR clone a deploy of <pkgbuild> targets, before any .SRCINFO exists: the pkgbase
# makepkg --printsrcinfo would write, else its first pkgname. The recipe is sourced as makepkg
# sources it: a fresh bash in the recipe's directory, makepkg's effective configuration loaded
# first (makepkg.conf, its .d drop-ins and the user's override, so CARCH is set), extglob off.
# Names built from variables or expansions (pkgbase=$_name, pkgbase=${pkgname%-bin}) resolve as
# they do for the deploy. Unlike the rest of this file it runs the recipe's top level, which
# makepkg runs on the same file later in the run. A recipe that fails to source or names no
# valid package is refused. <pkgname-var>, when given, receives the first pkgname: the AUR RPC
# looks a package up by pkgname, not by pkgbase.
# Strict preflight can also collect install fields from the same makepkg environment.
# Usage: aur_recipe_package_base <pkgbuild> <base-var> [pkgname-var] [hooks-var]
aur_recipe_package_base() {
    local _arpb_pkgbuild="$1" _arpb_out="" _arpb_base="" _arpb_name=""
    if [[ ! -f "$_arpb_pkgbuild" || ! -r "$_arpb_pkgbuild" ]]; then
        err "[aur-integration] Cannot read the recipe: $_arpb_pkgbuild"
        return 1
    fi
    # shellcheck disable=SC2016 # expanded by the recipe's shell, not this one
    if _arpb_out=$(cd -- "$(dirname -- "$_arpb_pkgbuild")" &&
        env -u BASH_ENV bash --noprofile --norc -c '
            exec 3>&1 1>/dev/null
            source "${MAKEPKG_LIBRARY:-/usr/share/makepkg}/util/config.sh" || exit 1
            load_makepkg_config || exit 1
            startdir=$PWD
            shopt -u extglob
            _arpb_hooks=$2
            set -- "$1"
            source "$startdir/$1" || exit 1
            printf "%s\n%s\n" "${pkgbase:-${pkgname[0]:-}}" "${pkgname[0]:-}" >&3
            if [[ -n "$_arpb_hooks" ]]; then
                source "${MAKEPKG_LIBRARY:-/usr/share/makepkg}/srcinfo.sh" || exit 1
                : "${pkgbase:=$pkgname}"
                pkgbuild_extract_to_srcinfo "" install 0 >&3
                for pkg in "${pkgname[@]}"; do
                    srcinfo_open_section pkgname "$pkg" >&3
                    pkgbuild_extract_to_srcinfo "$pkg" install 0 >&3
                done
            fi' aurgen-recipe "${_arpb_pkgbuild##*/}" "${4:-}" </dev/null); then
        { IFS= read -r _arpb_base; IFS= read -r _arpb_name; } <<< "$_arpb_out"
    fi
    if [[ -z "$_arpb_base" || -z "$_arpb_name" ]]; then
        err "[aur-integration] Cannot resolve the package base of $_arpb_pkgbuild; check its pkgbase and pkgname"
        return 1
    fi
    _aur_validate_package_name "$_arpb_base" || return 1
    printf -v "$2" '%s' "$_arpb_base"
    if [[ -n "${3:-}" ]]; then
        _aur_validate_package_name "$_arpb_name" || return 1
        printf -v "$3" '%s' "$_arpb_name"
    fi
    if [[ -n "${4:-}" ]]; then
        printf -v "$4" '%s' "${_arpb_out#*$'\n'*$'\n'}"
    fi
}

# Store the protocol makepkg's get_protocol gives a source entry: "local" for a file of the
# build directory, else the scheme before "://" (or "lp:") without its "+transport" suffix.
# Usage: _aur_source_protocol <entry> <protocol-var>
_aur_source_protocol() {
    local -n _aur_sp_out="$2"
    if [[ "$1" == *://* ]]; then
        _aur_sp_out="${1#*::}"
        _aur_sp_out="${_aur_sp_out%%://*}"
        _aur_sp_out="${_aur_sp_out%%+*}"
    elif [[ "$1" == *lp:* ]]; then
        _aur_sp_out="${1#*::}"
        _aur_sp_out="${_aur_sp_out%%+lp:*}"
    else
        _aur_sp_out=local
    fi
}

# Store the file name makepkg looks up for a local .SRCINFO source in the build directory:
# the download name before "::", else the last path component (makepkg's get_filename).
_aur_srcinfo_local_source() {
    local -n _source="$2"
    local proto
    [[ "$1" =~ ^[[:space:]]*source(_[A-Za-z0-9_]+)?[[:space:]]*=[[:space:]]*(.*)$ ]] || return 1
    _aur_source_protocol "${BASH_REMATCH[2]}" proto
    [[ "$proto" == local ]] || return 1
    if [[ "${BASH_REMATCH[2]}" == *::* ]]; then
        _source="${BASH_REMATCH[2]%%::*}"
    else
        _source="${BASH_REMATCH[2]##*/}"
    fi
}

# makepkg uses a file in the build directory instead of downloading it. A VCS
# checkout needs a directory there instead (get_filename in libmakepkg).
_aur_srcinfo_download_source() {
    local -n _download="$2" _checkout="$3"
    local proto
    [[ "$1" =~ ^[[:space:]]*source(_[A-Za-z0-9_]+)?[[:space:]]*=[[:space:]]*(.*)$ ]] || return 1
    _aur_source_protocol "${BASH_REMATCH[2]}" proto
    case "$proto" in
        local|fossil) return 1 ;;
        bzr|git|hg|svn) _checkout=1 ;;
    esac
    if [[ "${BASH_REMATCH[2]}" == *::* ]]; then
        _download="${BASH_REMATCH[2]%%::*}"
    elif (( _checkout )); then
        _download="${BASH_REMATCH[2]%%[?#]*}"
        _download="${_download%/}"
        _download="${_download##*/}"
        case "$proto" in
            bzr) _download="${_download#*lp:}" ;;
            git) _download="${_download%%.git*}" ;;
        esac
    else
        _download="${BASH_REMATCH[2]##*/}"
    fi
}

# Follow a relative path through <tree> (a commit, or :0 for the index) as makepkg's -f test
# follows it in a checkout: components resolve left to right, so a symlink, also one to a
# directory, is expanded relative to its resolved parent before a later .. applies to it,
# and the path must end at a regular file. Entries in the caller's _aur_planned map (path ->
# missing|blob) override the tree. Stores the blob id, empty for a planned file. With a
# paths-var, appends each in-tree symlink the walk expands and the path it ends at. Never
# reads the maintainer's checkout. Returns 1 when the path is not a file there (absolute,
# above the root, dangling, or more than 40 symlinks deep), 2 when the clone cannot be read.
# Usage: _aur_tree_file <repo> <tree> <path> <blob-var> [paths-var] [project]
_aur_tree_file() {
    local LC_ALL=C repo="$1" tree="$2" rest="$3" hops=0 prefix="" path name more line mode type oid target count
    local -n _blob="$4"
    local -a git_cmd=(_aur_clone_git "$repo")
    [[ "${6:-}" != project ]] || git_cmd=(git -C "$repo")
    if [[ -n "${5:-}" ]]; then
        local -n _aur_chain_paths="$5"
    else
        local -a _aur_chain_paths=()
    fi
    local -
    set -o pipefail
    _blob=""
    # A newline would split the batch-check spec, so only its first line would be checked.
    [[ "$rest" != /* && "$rest" != *$'\n'* ]] || return 1
    while [[ -n "$rest" ]]; do
        name="${rest%%/*}"
        more=0
        if [[ "$rest" == */* ]]; then
            rest="${rest#*/}"
            more=1
        else
            rest=""
        fi
        case "$name" in
            ''|.) continue ;;
            ..)
                [[ -n "$prefix" ]] || return 1
                if [[ "$prefix" == */* ]]; then prefix="${prefix%/*}"; else prefix=""; fi
                continue
                ;;
        esac
        path="${prefix:+$prefix/}$name"
        (( more )) || _aur_chain_paths+=("$path")
        # A planned file is a regular file, never a directory a later component could enter.
        case "${_aur_planned[$path]-}" in
            blob) return "$more" ;;
            missing) return 1 ;;
        esac
        [[ "${6:-}" == project ]] || aur_is_clone_root "$repo" || return 2
        line=$("${git_cmd[@]}" cat-file --batch-check='%(objectmode) %(objecttype) %(objectname)' <<< "$tree:$path") || return 2
        if [[ "$line" =~ ^([0-7]{6})\ ([a-z]+)\ ([0-9a-f]+)$ ]]; then
            mode="${BASH_REMATCH[1]}" type="${BASH_REMATCH[2]}" oid="${BASH_REMATCH[3]}"
        elif [[ "$tree" == :0 ]]; then
            # The index holds no tree entries: a directory there is a prefix of tracked paths.
            count=$(_aur_clone_git "$repo" ls-files -z -- ":(top,literal)$path/" | wc -c) || return 2
            (( count )) || return 1
            mode=040000 type=tree oid=""
        else
            return 1
        fi
        case "$mode $type" in
            '100644 blob'|'100755 blob')
                (( ! more )) || return 1
                _blob="$oid"
                return 0
                ;;
            '040000 tree')
                # Ending at a directory (a trailing /, . or ..) is not a file either.
                prefix="$path"
                continue
                ;;
            '120000 blob') ;;
            *) return 1 ;;
        esac
        (( more )) && _aur_chain_paths+=("$path")
        (( ++hops <= 40 )) || return 1
        # The sentinel keeps trailing newlines, which command substitution would strip.
        target=$("${git_cmd[@]}" cat-file blob "$oid" && printf x) || return 2
        target="${target%x}"
        [[ -n "$target" && "$target" != /* && "$target" != *$'\n'* ]] || return 1
        # The target replaces the link's own component; prefix stays its parent directory.
        if (( more )); then
            rest="$target/$rest"
        else
            rest="$target"
        fi
    done
    return 1
}

# Read .SRCINFO on stdin. Every local source, install= hook and changelog= file must be a
# file of the tree the AUR receives. Deploy overlays its planned changes on the index (:0),
# each added file paired with the file it will copy; push checks the commit it will publish.
# A pinned checksum of a local source must match the bytes that tree holds at its path. So
# must one of a download whose file name that tree holds: makepkg uses that file unfetched.
# Usage: aur_validate_local_sources <repo> <tree> <removed-count> [removed-file ...] [added-file added-source ...]
aur_validate_local_sources() {
    local LC_ALL=C
    local repo="$1" tree="$2" removed_count="$3" name line value path blob status in_base=1 group download checkout
    shift 3
    local -A _aur_planned=() planned_sources=() source_counts=() sums=()
    # Each pinned local source: its arch group, position in that group, label, bytes (a blob
    # id of the tree, or a file the deploy will copy) and 1 for a download the tree shadows.
    local -a local_groups=() local_indexes=() local_labels=() local_blobs=() local_files=() local_downloads=() chain=()
    for name in "${@:1:removed_count}"; do
        _aur_planned["$name"]=missing
    done
    shift "$removed_count"
    if (( $# % 2 )); then
        err "[aur-integration] aur_validate_local_sources needs a source file for every added file"
        return 1
    fi
    while (( $# )); do
        _aur_planned["$1"]=blob
        planned_sources["$1"]="$2"
        shift 2
    done

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*pkgname[[:space:]]*= ]] && in_base=0
        group=""
        download=0 checkout=0
        if (( in_base )) && [[ "$line" =~ ^[[:space:]]*(ck|md5|sha1|sha224|sha256|sha384|sha512|b2)sums(_[A-Za-z0-9_]+)?[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            # makepkg pairs each checksum array with the source array of the same suffix.
            sums["${BASH_REMATCH[1]}sums${BASH_REMATCH[2]}"]+="${BASH_REMATCH[3]}"$'\n'
            continue
        elif (( in_base )) && [[ "$line" =~ ^[[:space:]]*source(_[A-Za-z0-9_]+)?[[:space:]]*= ]]; then
            group="${BASH_REMATCH[1]:-_}"
            source_counts["$group"]=$(( ${source_counts[$group]:-0} + 1 ))
        fi
        if [[ "$line" =~ ^[[:space:]]*(install|changelog)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            # Split packages declare their own hooks; makepkg tests each path from the build directory.
            value="${BASH_REMATCH[2]}"
            [[ -n "$value" ]] || continue
            # An absolute hook path is outside the clone; leaving path empty rejects it.
            path=""
            [[ "$value" == /* ]] || path="$value"
        elif (( in_base )) && _aur_srcinfo_local_source "$line" value; then
            # makepkg looks the name up as $startdir/<name>, even when it starts with a slash.
            path="${value#"${value%%[!/]*}"}"
        elif (( in_base )) && _aur_srcinfo_download_source "$line" value checkout; then
            # makepkg tests $startdir/<name> with -f before downloading; no such file downloads.
            path="${value#"${value%%[!/]*}"}"
            [[ -n "$path" ]] || continue
            download=1
        else
            continue
        fi
        status=1
        chain=()
        # The raw path goes to the walk: a lexical .. would skip a symlinked directory.
        if [[ -n "$path" ]]; then
            if _aur_tree_file "$repo" "$tree" "$path" blob chain; then
                status=0
            else
                status=$?
            fi
        fi
        if (( status == 0 )); then
            if (( checkout )); then
                err "[aur-integration] VCS checkout $value conflicts with a file in the AUR commit. Give the checkout another name with name:: in source=."
                return 1
            fi
            [[ -n "$group" ]] || continue
            local_groups+=("$group")
            local_indexes+=($(( source_counts[$group] - 1 )))
            local_labels+=("$value")
            local_blobs+=("$blob")
            local_downloads+=("$download")
            # An empty blob id is a planned file; the walk ended at the last path of its chain.
            if [[ -z "$blob" && ${#chain[@]} -gt 0 ]]; then
                local_files+=("${planned_sources[${chain[-1]}]:-}")
            else
                local_files+=("")
            fi
            continue
        fi
        # A download nothing shadows is fetched; a clone a dry run has not created yet holds no file.
        (( ! download || status == 2 )) || continue
        (( ! download )) || [[ -e "$repo" || -L "$repo" ]] || continue
        if (( status == 2 )); then
            err "[aur-integration] Cannot check local source $value against the AUR clone at $repo"
        else
            err "[aur-integration] .SRCINFO names $value, a local file the AUR build cannot fetch. Include it in the AUR commit or regenerate with $(aurgen_next_cmd) aur or $(aurgen_next_cmd) git."
        fi
        return 1
    done

    _aur_check_sum_counts || return 1
    _aur_verify_local_checksums || return 1
    return 0
}

# Each checksum kind covers the entire source array with the same suffix.
_aur_check_sum_counts() {
    local key group
    local -a values=()
    local -A covered=()
    for key in "${!sums[@]}"; do
        group="${key#*sums}"
        mapfile -t values <<< "${sums[$key]%$'\n'}"
        if (( ${#values[@]} != ${source_counts[${group:-_}]:-0} )); then
            err "[aur-integration] $key and source$group differ in size in .SRCINFO"
            return 1
        fi
        covered["${group:-_}"]=1
    done
    for group in "${!source_counts[@]}"; do
        if [[ -z "${covered[$group]:-}" ]]; then
            err "[aur-integration] Missing checksums for source${group%_} in .SRCINFO"
            return 1
        fi
    done
}

# Compare the pinned checksums with the bytes of each local source aur_validate_local_sources
# found. SKIP, VCS sources and downloads the tree does not shadow need no comparison.
_aur_verify_local_checksums() {
    local algo group array expected actual i
    local -a values=()
    local -A computed=()
    local -
    set -o pipefail
    for array in "${!sums[@]}"; do
        algo="${array%%sums*}" group="${array#*sums}"
        group="${group:-_}"
        mapfile -t values <<< "${sums[$array]%$'\n'}"
        for i in "${!local_groups[@]}"; do
            [[ "${local_groups[i]}" == "$group" ]] || continue
            expected="${values[local_indexes[i]]:-}"
            [[ -n "$expected" && "$expected" != SKIP ]] || continue
            if [[ -z "${computed["$algo $i"]+set}" ]]; then
                if [[ -n "${local_blobs[i]}" ]]; then
                    actual=$(_aur_clone_git "$repo" cat-file blob "${local_blobs[i]}" | "${algo}sum") || actual=""
                elif [[ -n "${local_files[i]}" ]]; then
                    actual=$("${algo}sum" < "${local_files[i]}") || actual=""
                else
                    actual=""
                fi
                if [[ -z "$actual" ]]; then
                    err "[aur-integration] Cannot compute the ${algo}sum of local source ${local_labels[i]}"
                    return 1
                fi
                computed["$algo $i"]="${actual%% *}"
            fi
            if [[ "${expected,,}" != "${computed["$algo $i"]}" && "${local_downloads[i]}" == 1 ]]; then
                err "[aur-integration] File ${local_labels[i]} in the AUR commit does not match the $array entry of the download saved under that name, and makepkg would use it instead of downloading, so the AUR build would fail source verification. Remove it from the AUR clone or replace it with the downloaded file."
                return 1
            elif [[ "${expected,,}" != "${computed["$algo $i"]}" ]]; then
                err "[aur-integration] Local source ${local_labels[i]} does not match its $array entry in .SRCINFO, so the AUR build would fail source verification. Regenerate the checksums with $(aurgen_next_cmd) aur or $(aurgen_next_cmd) git."
                return 1
            fi
        done
    done
    return 0
}

# A downloaded file must be pinned before it reaches the AUR: SKIP is only valid for a
# VCS source (git+...), a local file, or a signature file. Reads .SRCINFO, where sources and each
# checksum array are listed in the same order.
aur_srcinfo_checksums_pinned() {
    local LC_ALL=C
    local srcinfo="$1" line key value i src fname arch_suffix
    local -A sources_by_arch=() source_counts=()
    local -A sums=()
    local -a arch_sources=()
    [[ -f "$srcinfo" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*([a-zA-Z0-9_]+)[[:space:]]=[[:space:]](.*)$ ]] || continue
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        case "$key" in
            pkgname) break ;;
            source|source_*)
                arch_suffix="${key#source}"
                arch_suffix="${arch_suffix:-_}"
                sources_by_arch["$arch_suffix"]+="$value"$'\n'
                source_counts["$arch_suffix"]=$(( ${source_counts[$arch_suffix]:-0} + 1 )) ;;
            md5sums|sha1sums|sha224sums|sha256sums|sha384sums|sha512sums|b2sums|cksums|\
            md5sums_*|sha1sums_*|sha224sums_*|sha256sums_*|sha384sums_*|sha512sums_*|b2sums_*|cksums_*)
                sums["$key"]+="$value"$'\n' ;;
        esac
    done < "$srcinfo"
    _aur_check_sum_counts || return 1
    for key in "${!sums[@]}"; do
        if [[ "$key" == *_* ]]; then
            arch_suffix="_${key#*_}"
        else
            arch_suffix="_"
        fi
        arch_sources=()
        if [[ -n "${sources_by_arch[$arch_suffix]:-}" ]]; then
            mapfile -t arch_sources <<< "${sources_by_arch[$arch_suffix]%$'\n'}"
        fi
        i=0
        while IFS= read -r value; do
            # makepkg itself writes SKIP for signature files (*.sig, *.sign, *.asc), judged by
            # the name before "::"; gpg verifies those, so they are not unpinned downloads.
            src="${arch_sources[i]:-}"
            fname="${src%%::*}"
            if [[ "$value" == SKIP && "$src" =~ ^([^:/]+::)?(https?|ftp|rsync|scp):// \
                  && "$fname" != *.sig && "$fname" != *.sign && "$fname" != *.asc ]]; then
                err "[aur-integration] $key is SKIP for downloaded source $src; run $(aurgen_next_cmd) aur so the checksum is pinned before deploying"
                return 1
            fi
            i=$((i + 1))
        done <<< "${sums[$key]%$'\n'}"
    done
    return 0
}

# Tracked root *.install files unused by the incoming PKGBUILD and .SRCINFO. Hooks,
# changelogs and local sources in any section keep the file, and so does every in-tree
# path of a tracked symlink chain one of them starts. Submodules (gitlinks) are never
# listed. Prints one name per line, or NUL-terminated with -z.
# Usage: aur_stale_install_files <repo> <install-file> [srcinfo [-z]]
aur_stale_install_files() {
    local LC_ALL=C
    local aur_repo_path="$1" install_file="$2" srcinfo="${3:-}" format='%s\n'
    local line value name start metadata_hook=""
    [[ "${4:-}" != -z ]] || format='%s\0'
    # No clone yet is a first deploy, which has no tracked hooks. Anything else at the path
    # must be a clone we can list, or the stale set would be guessed as empty.
    if [[ ! -e "$aur_repo_path" && ! -L "$aur_repo_path" ]]; then
        return 0
    fi
    if ! aur_is_clone_root "$aur_repo_path"; then
        err "[aur-integration] Cannot list tracked install files: $aur_repo_path exists but is not a readable AUR clone root. Move it aside or run $(aurgen_next_cmd) aur-init."
        return 1
    fi
    local -A keep_names=()
    [[ -z "$install_file" ]] || keep_names["$install_file"]=1
    if [[ -n "$srcinfo" ]]; then
        # A tracked symlink keeps every in-tree path of its chain, as aur_validate_local_sources
        # follows it in the index. Nothing is planned here: the walk reads the index as it is.
        # shellcheck disable=SC2034 # Filled through _aur_tree_file's nameref; only the chain matters here.
        local blob status
        local -a chain=()
        local -A _aur_planned=()
        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ "$line" =~ ^[[:space:]]*(install|changelog)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
                value="${BASH_REMATCH[2]}"
                # makepkg tests an absolute hook path as is, never inside the clone.
                [[ "$value" != /* ]] || continue
            elif ! _aur_srcinfo_local_source "$line" value; then
                continue
            fi
            [[ -n "$value" ]] || continue
            start=$(realpath -ms --relative-to="$aur_repo_path" -- "$aur_repo_path/$value") || return 1
            chain=()
            status=0
            # The walk gets the raw path: a lexical .. would skip a symlinked directory.
            _aur_tree_file "$aur_repo_path" :0 "${value#"${value%%[!/]*}"}" blob chain || status=$?
            if (( status == 2 )); then
                err "[aur-integration] Cannot follow $value in the AUR clone at $aur_repo_path"
                return 1
            fi
            for name in "$start" "${chain[@]}"; do
                keep_names["$name"]=1
                [[ "$name" == */* || "$name" != *.install || "$name" == "$install_file" ]] && continue
                # Name the metadata entry itself when only its symlink chain reaches the hook.
                metadata_hook="$value"
                [[ "$name" != "$start" ]] || metadata_hook="$name"
            done
        done < "$srcinfo" || return 1
        # A pkgbase fragment can accompany the explicitly staged hook. Additional
        # references need the package sections to give us the complete keep set.
        if [[ -n "$metadata_hook" ]] && ! aur_srcinfo_field pkgname "$srcinfo" >/dev/null; then
            err "[aur-integration] .SRCINFO names $metadata_hook, but declares no pkgname. Regenerate .SRCINFO before deploying."
            return 1
        fi
    fi
    # A gitlink (mode 160000) is a submodule checkout, which git rm would remove along with
    # ignored local files inside it, so it is never stale. A conflicted path appears once
    # per stage; print it once.
    local -a index_entries=()
    if ! aurgen_read_records index_entries _aur_clone_git "$aur_repo_path" ls-files -s -z -- ':(top,glob)*.install'; then
        err "[aur-integration] Failed to list install files in $aur_repo_path"
        return 1
    fi
    local entry mode
    local -A seen_names=()
    for entry in "${index_entries[@]}"; do
        [[ "$entry" == *$'\t'* ]] || continue
        mode="${entry%% *}"
        name="${entry#*$'\t'}"
        [[ "$mode" != 160000 && -z "${seen_names[$name]:-}" ]] || continue
        seen_names["$name"]=1
        [[ -z "${keep_names[$name]:-}" ]] || continue
        # shellcheck disable=SC2059 # The format is one of two fixed literals.
        printf "$format" "$name"
    done
}

# With aur_integration.prune_extra_files: true, print (NUL-terminated) each tracked root
# file of the clone that nothing keeps any more: not PKGBUILD, not a dotfile, not an
# install=, changelog= or local source= of .SRCINFO in any section, not in
# aur_integration.extra_files or package.local_sources, and not a kept name argument.
# Prints nothing when the key is off or the clone does not exist yet; fails when .SRCINFO
# declares no pkgname, as omitted package sections could keep more files.
# Usage: aur_pruned_extra_files <repo> <srcinfo> [kept-name ...]
aur_pruned_extra_files() {
    local LC_ALL=C
    local aur_repo_path="$1" srcinfo="$2" line value name
    shift 2
    [[ "${AUR_PRUNE_EXTRA_FILES:-false}" == true ]] || return 0
    if [[ ! -e "$aur_repo_path" && ! -L "$aur_repo_path" ]]; then
        return 0
    fi
    if ! aur_is_clone_root "$aur_repo_path"; then
        err "[aur-integration] Cannot list tracked files: $aur_repo_path exists but is not a readable AUR clone root. Move it aside or run $(aurgen_next_cmd) aur-init."
        return 1
    fi
    # Without the incoming metadata the keep set is unknown; prune nothing.
    [[ -n "$srcinfo" && -f "$srcinfo" ]] || return 0
    # A pkgbase fragment leaves out the package sections, whose install=, changelog= and
    # hooks would keep files; the keep set is incomplete, so refuse rather than prune.
    if ! aur_srcinfo_field pkgname "$srcinfo" >/dev/null; then
        err "[aur-integration] .SRCINFO declares no pkgname, so the files its package sections keep are unknown. Regenerate .SRCINFO before pruning extra files."
        return 1
    fi
    local -A keep_names=([PKGBUILD]=1)
    for name in "$@" "${AUR_EXTRA_FILES[@]+"${AUR_EXTRA_FILES[@]}"}" \
        "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        [[ -z "$name" ]] || keep_names["$name"]=1
    done
    # A tracked symlink keeps every in-tree path of its chain, as aur_validate_local_sources
    # follows it in the index. Nothing is planned here: the walk reads the index as it is.
    # shellcheck disable=SC2034 # Filled through _aur_tree_file's nameref; only the chain matters here.
    local blob status follow
    local -a chain=()
    local -A _aur_planned=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        follow=1
        if [[ "$line" =~ ^[[:space:]]*(install|changelog)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            value="${BASH_REMATCH[2]}"
            # makepkg tests an absolute hook path as is, never inside the clone.
            [[ "$value" != /* ]] || follow=0
        elif ! _aur_srcinfo_local_source "$line" value; then
            continue
        fi
        [[ -n "$value" ]] || continue
        name=$(realpath -ms --relative-to="$aur_repo_path" -- "$aur_repo_path/$value") || return 1
        keep_names["$name"]=1
        [[ "$follow" == 1 ]] || continue
        chain=()
        status=0
        # The walk gets the raw path: a lexical .. would skip a symlinked directory.
        _aur_tree_file "$aur_repo_path" :0 "${value#"${value%%[!/]*}"}" blob chain || status=$?
        if (( status == 2 )); then
            err "[aur-integration] Cannot follow $value in the AUR clone at $aur_repo_path"
            return 1
        fi
        for name in "${chain[@]}"; do
            keep_names["$name"]=1
        done
    done < "$srcinfo" || return 1
    # List index entries with their mode: a gitlink (mode 160000) is a submodule checkout,
    # which git rm would remove along with ignored local files inside it, so it is never
    # pruned. A conflicted path appears once per stage; print it once.
    local -a index_entries=()
    if ! aurgen_read_records index_entries _aur_clone_git "$aur_repo_path" ls-files -s -z -- ':(top,glob)*'; then
        err "[aur-integration] Failed to list tracked files in $aur_repo_path"
        return 1
    fi
    local entry mode
    local -A seen_names=()
    for entry in "${index_entries[@]}"; do
        [[ "$entry" == *$'\t'* ]] || continue
        mode="${entry%% *}"
        name="${entry#*$'\t'}"
        [[ "$mode" != 160000 && -z "${seen_names[$name]:-}" ]] || continue
        seen_names["$name"]=1
        [[ "$name" != .* && -z "${keep_names[$name]:-}" ]] || continue
        printf '%s\0' "$name"
    done
}

# Print the 1-based index of each candidate root file the recipe may name, without running
# it. Reads what makepkg --printsrcinfo reads: top-level install=, changelog= and source*=
# values, and install= and changelog= overrides in package functions, where $pkgname is the
# package being written.
# Other function bodies are skipped unless the top level calls them. An expansion that
# cannot be resolved statically matches any text; a construct that can set these values
# out of static sight (eval, sourcing, a top-level function call) marks every candidate.
# Usage: _aur_recipe_hook_references <pkgbuild> <name>...
_aur_recipe_hook_references() {
    local pkgbuild="$1"
    shift
    (( $# )) || return 0
    LC_ALL=C awk -v sq="'" '
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    # Index of the character closing the ( or { group that opens at i.
    function skip_group(s, i,    opn, cls, d, c, q, n) {
        opn = substr(s, i, 1); cls = (opn == "(") ? ")" : "}"
        d = 0; q = ""; n = length(s)
        for (; i <= n; i++) {
            c = substr(s, i, 1)
            if (q == sq) { if (c == sq) q = ""; continue }
            if (q == "\"") { if (c == "\\") i++; else if (c == "\"") q = ""; continue }
            if (c == "\\") { i++; continue }
            if (c == sq || c == "\"") { q = c; continue }
            if (c == opn) d++
            else if (c == cls && --d == 0) return i
        }
        return n
    }
    # Physical-line lexer: append the comment-free text to buf and track open quotes,
    # parentheses, the brace balance, a trailing backslash and a heredoc starting here.
    function scan(s,    i, n, c, prev, out, j, d, strip) {
        n = length(s); out = ""; prev = " "; cont = 0
        for (i = 1; i <= n; i++) {
            c = substr(s, i, 1)
            if (insq) { out = out c; if (c == sq) insq = 0; prev = c; continue }
            if (indq) {
                out = out c
                if (c == "\\" && i < n) { i++; out = out substr(s, i, 1); c = "_" }
                else if (c == "\"") indq = 0
                prev = c; continue
            }
            if (c == "\\") {
                if (i == n) { cont = 1; break }
                i++; out = out c substr(s, i, 1); prev = "_"; continue
            }
            if (c == "#" && prev ~ /[[:space:];&|()]/) break
            if (c == sq) insq = 1
            else if (c == "\"") indq = 1
            else if (c == "(") {
                par++
                # (( and $(( open arithmetic, where << is a shift until the pair closes.
                if (prev == "(" && !arith) arith = par
            }
            else if (c == ")") { if (par > 0) par--; if (arith && par < arith) arith = 0 }
            else if (c == "{") br++
            else if (c == "}") br--
            else if (c == "<" && !arith && prev != "<" && substr(s, i + 1, 1) == "<" && substr(s, i + 2, 1) != "<") {
                j = i + 2; strip = 0; d = ""
                if (substr(s, j, 1) == "-") { strip = 1; j++ }
                while (j <= n && substr(s, j, 1) ~ /[[:space:]]/) j++
                for (; j <= n; j++) {
                    c = substr(s, j, 1)
                    if (c == sq || c == "\"" || c == "\\") continue
                    if (c ~ /[[:space:];&|()<>]/) break
                    d = d c
                }
                # A number is an arithmetic shift, not a delimiter.
                if (d != "" && d !~ /^[0-9]+$/) { newhd = d; newstrip = strip }
                out = out "<<"; i++; prev = "<"; continue
            }
            out = out c; prev = c
        }
        buf = buf out (cont ? "" : "\n")
    }
    # Split at ; and newlines outside quotes and parentheses.
    function split_cmds(s, arr,    n, i, c, q, d, cur) {
        split("", arr); n = 0; q = ""; d = 0; cur = ""
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            if (q == sq) { cur = cur c; if (c == sq) q = ""; continue }
            if (q == "\"") {
                cur = cur c
                if (c == "\\") { i++; cur = cur substr(s, i, 1) } else if (c == "\"") q = ""
                continue
            }
            if (c == "\\") { cur = cur c substr(s, i + 1, 1); i++; continue }
            if (c == sq || c == "\"") q = c
            else if (c == "(") d++
            else if (c == ")") { if (d > 0) d-- }
            else if ((c == ";" || c == "\n") && d == 0) { arr[++n] = cur; cur = ""; continue }
            cur = cur c
        }
        arr[++n] = cur
        return n
    }
    function strip_keywords(s) {
        while (match(s, /^[[:space:]]*(then|do|else|\{)([[:space:]]|$)/)) s = substr(s, RLENGTH + 1)
        return trim(s)
    }
    # The first shell word of s, quotes kept. The text after it goes to word_rest.
    function first_word(s,    i, j, c, q, w) {
        sub(/^[[:space:]]+/, "", s)
        q = ""; w = ""
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            if (q == sq) { w = w c; if (c == sq) q = ""; continue }
            if (q == "\"") {
                w = w c
                if (c == "\\") { i++; w = w substr(s, i, 1) } else if (c == "\"") q = ""
                continue
            }
            if (c == "\\") { w = w c substr(s, i + 1, 1); i++; continue }
            if (c == sq || c == "\"") { q = c; w = w c; continue }
            if (c == "$" && substr(s, i + 1, 1) ~ /[({]/) {
                j = skip_group(s, i + 1); w = w substr(s, i, j - i + 1); i = j; continue
            }
            if (c ~ /[[:space:];&|<>()]/) break
            w = w c
        }
        word_rest = substr(s, i)
        return w
    }
    # Words of an array body; -1 when it holds an operator.
    function parse_words(s, arr,    n, w) {
        split("", arr); n = 0
        while (1) {
            sub(/^[[:space:]]+/, "", s)
            if (s == "") return n
            w = first_word(s)
            if (w == "") return -1
            arr[++n] = w
            s = word_rest
        }
    }
    function lookup(name, bind) {
        if (name == "pkgname" && bind != "") return bind
        if (name in val) return val[name]
        # makepkg defaults pkgbase to the first pkgname.
        if (name == "pkgbase" && npkg > 0) return pkgs[1]
        return SOH
    }
    function count_of(name, bind) {
        if (name == "pkgname" && bind != "") return 1
        return (name in cnt) ? cnt[name] : 1
    }
    function literal(s) { return s !~ /[][*?\\$`"(){}&]/ && !index(s, sq) }
    # ${...} with literal strip, replace, case and slice operations on one variable.
    function param(inner, bind,    name, op, idx, v, a, rest, m, pat, rep, out, k, p) {
        if (inner ~ /^#[A-Za-z_][A-Za-z0-9_]*$/) {
            v = lookup(substr(inner, 2), bind)
            return index(v, SOH) ? SOH : length(v)
        }
        if (!match(inner, /^[A-Za-z_][A-Za-z0-9_]*/)) return SOH
        name = substr(inner, 1, RLENGTH); op = substr(inner, RLENGTH + 1)
        if (match(op, /^\[[^]]*\]/)) {
            idx = substr(op, 2, RLENGTH - 2); op = substr(op, RLENGTH + 1)
            if (idx == "@" || idx == "*") { if (count_of(name, bind) != 1) return SOH }
            else if (idx != "0") return SOH
        }
        v = lookup(name, bind)
        if (op == "") return v
        if (index(v, SOH)) return SOH
        if (match(op, /^(%%|%|##|#)/)) {
            a = substr(op, 1, RLENGTH); pat = substr(op, RLENGTH + 1)
            if (pat == "" || !literal(pat)) return SOH
            if (index(a, "%")) {
                if (length(v) >= length(pat) && substr(v, length(v) - length(pat) + 1) == pat)
                    v = substr(v, 1, length(v) - length(pat))
            } else if (substr(v, 1, length(pat)) == pat) v = substr(v, length(pat) + 1)
            return v
        }
        if (match(op, /^\/\/?/)) {
            a = RLENGTH; rest = substr(op, a + 1); m = index(rest, "/")
            if (m) { pat = substr(rest, 1, m - 1); rep = substr(rest, m + 1) } else { pat = rest; rep = "" }
            if (pat == "" || pat ~ /^[#%]/ || !literal(pat) || !literal(rep)) return SOH
            out = ""
            while ((k = index(v, pat))) {
                out = out substr(v, 1, k - 1) rep; v = substr(v, k + length(pat))
                if (a == 1) break
            }
            return out v
        }
        if (op == "^^") return toupper(v)
        if (op == ",,") return tolower(v)
        if (op == "^") return toupper(substr(v, 1, 1)) substr(v, 2)
        if (op == ",") return tolower(substr(v, 1, 1)) substr(v, 2)
        if (op ~ /^:[0-9]+(:[0-9]+)?$/) {
            split(substr(op, 2), p, ":")
            return (p[2] == "") ? substr(v, p[1] + 1) : substr(v, p[1] + 1, p[2])
        }
        return SOH
    }
    function app_all(alts, n, s,    k) { for (k = 1; k <= n; k++) alts[k] = alts[k] s; return n }
    function cross(alts, n, parts, np,    k, j, m, tmp) {
        if (n * np > 64) return app_all(alts, n, SOH)
        m = 0
        for (k = 1; k <= n; k++) for (j = 1; j <= np; j++) tmp[++m] = alts[k] parts[j]
        for (k = 1; k <= m; k++) alts[k] = tmp[k]
        return m
    }
    # Expand one word into its brace alternatives. Unresolved expansions become SOH.
    function expand(w, bind, alts, braces,    n, i, j, c, t, q, v, inner, parts, np) {
        split("", alts); alts[1] = ""; n = 1; q = ""
        for (i = 1; i <= length(w); i++) {
            c = substr(w, i, 1)
            if (q == sq) { if (c == sq) q = ""; else n = app_all(alts, n, c); continue }
            if (c == "\\") {
                t = substr(w, ++i, 1)
                if (q == "\"" && t !~ /[$`"\\]/) t = "\\" t
                n = app_all(alts, n, t); continue
            }
            if (c == "\"" && q == "\"") { q = ""; continue }
            if (q == "" && (c == sq || c == "\"")) { q = c; continue }
            if (q == "" && c == "$" && substr(w, i + 1, 1) == sq) {
                for (i += 2; i <= length(w) && substr(w, i, 1) != sq; i++) if (substr(w, i, 1) == "\\") i++
                n = app_all(alts, n, SOH); continue
            }
            if (c == "`") {
                j = index(substr(w, i + 1), "`"); i = j ? i + j : length(w)
                n = app_all(alts, n, SOH); continue
            }
            if (c == "$") {
                t = substr(w, i + 1, 1)
                if (t == "{") { j = skip_group(w, i + 1); v = param(substr(w, i + 2, j - i - 2), bind); i = j }
                else if (t == "(") { i = skip_group(w, i + 1); v = SOH }
                else if (t ~ /[A-Za-z_]/) {
                    match(substr(w, i + 1), /^[A-Za-z_][A-Za-z0-9_]*/)
                    v = lookup(substr(w, i + 1, RLENGTH), bind); i += RLENGTH
                } else if (t ~ /[0-9@*#?$!-]/) { v = SOH; i++ }
                else v = "$"
                n = app_all(alts, n, v); continue
            }
            if (q == "" && c == "{" && braces) {
                j = skip_group(w, i); inner = substr(w, i + 1, j - i - 1)
                if (substr(w, j, 1) == "}" && index(inner, ",") && literal(inner)) {
                    np = split(inner, parts, ",")
                    n = cross(alts, n, parts, np); i = j; continue
                }
            }
            n = app_all(alts, n, c)
        }
        return n
    }
    function assign(name, app, words, m, isarr,    i, k, n, v, alts, vals, nv, old) {
        nv = 0
        for (i = 1; i <= m; i++) {
            n = expand(words[i], "", alts, isarr)
            for (k = 1; k <= n; k++) vals[++nv] = alts[k]
        }
        if (name ~ /^source(_[A-Za-z0-9_]+)?$/) {
            for (k = 1; k <= nv; k++) {
                v = vals[k]
                # A URL is downloaded, never a file of the clone.
                if (index(v, "://")) continue
                # makepkg looks up the download name before "::", else the last path
                # component, in the build directory (as _aur_srcinfo_local_source does).
                if (index(v, "::")) v = substr(v, 1, index(v, "::") - 1)
                else sub(/.*\//, "", v)
                refs[++nref] = v
            }
            return
        }
        if (name == "pkgname") {
            if (!app) {
                old = ""
                for (k = 1; k <= npkg; k++) old = old SUBSEP pkgs[k]
                if (npkg && old != "" ) { npkg = 1; pkgs[1] = SOH; val[name] = SOH; cnt[name] = 1; return }
                npkg = 0
            }
            for (k = 1; k <= nv; k++) pkgs[++npkg] = vals[k]
            val[name] = (npkg ? pkgs[1] : ""); cnt[name] = npkg
            return
        }
        v = (nv ? vals[1] : "")
        # Each install= or changelog= value may be the final one; += extends the value so far.
        if (name == "install" || name == "changelog") {
            if (isarr) for (k = 1; k <= nv; k++) refs[++nref] = vals[k]
            else refs[++nref] = app ? lookup(name, "") v : v
        }
        if (app) {
            if (!isarr) val[name] = lookup(name, "") v
            else if (!(name in val)) val[name] = v
            cnt[name] = (name in cnt ? cnt[name] : 1) + (isarr ? nv : 0)
            return
        }
        # A second, different value may be conditional: keep neither.
        if ((name in val) && val[name] != v) v = SOH
        val[name] = v; cnt[name] = isarr ? nv : 1
    }
    # A top-level command that is not a plain assignment.
    function other(piece,    sk, i, c, q, n, segs, toks, t, first) {
        sk = ""; q = ""
        for (i = 1; i <= length(piece); i++) {
            c = substr(piece, i, 1)
            if (q == sq) { if (c == sq) q = ""; continue }
            if (q == "\"") { if (c == "\\") i++; else if (c == "\"") q = ""; continue }
            if (c == "\\") { i++; sk = sk " "; continue }
            if (c == sq || c == "\"") { q = c; sk = sk " "; continue }
            sk = sk c
        }
        gsub(/\$\{[^}]*\}/, " ", sk); gsub(/\$[A-Za-z_][A-Za-z0-9_]*/, " ", sk); gsub(/\$[^(]/, " ", sk)
        n = split(sk, segs, /[;&|!(){}]+/)
        for (i = 1; i <= n; i++) {
            first = trim(segs[i]); sub(/[[:space:]].*$/, "", first)
            if (first == "eval" || first == "source" || first == ".") { unsafe = 1; return }
        }
        gsub(/[^A-Za-z0-9_.:@+-]/, " ", sk)
        n = split(sk, toks, " ")
        for (i = 1; i <= n; i++) {
            t = toks[i]
            if ((t in defined) || t == "eval" || t == "install" || t == "changelog" || t == "pkgname" || t == "pkgbase" \
                || t ~ /^source(_[A-Za-z0-9_]+)?$/) { unsafe = 1; return }
            if (t in val) { val[t] = SOH; cnt[t] = 1 }
        }
    }
    function top_level(stmt,    n, i, piece, name, app, rest, k, m, words) {
        n = split_cmds(stmt, tpieces)
        for (i = 1; i <= n; i++) {
            piece = strip_keywords(tpieces[i])
            if (piece == "" || piece == "}") continue
            if (!match(piece, /^[A-Za-z_][A-Za-z0-9_]*\+?=/)) { other(piece); continue }
            name = substr(piece, 1, RLENGTH - 1); app = sub(/\+$/, "", name)
            rest = substr(piece, RLENGTH + 1)
            if (rest ~ /^\(/) {
                k = skip_group(rest, 1)
                m = (trim(substr(rest, k + 1)) == "") ? parse_words(substr(rest, 2, k - 2), words) : -1
                if (m < 0) { other(piece); continue }
                assign(name, app, words, m, 1)
            } else {
                split("", words); words[1] = first_word(rest)
                if (trim(word_rest) != "") { other(piece); continue }
                assign(name, app, words, 1, 0)
            }
        }
    }
    # makepkg reads install= and changelog= lines of package functions, with pkgname set to
    # the package.
    function package_body(stmt,    n, i, k, piece, w, len, name, app) {
        n = split_cmds(stmt, ppieces)
        for (i = 1; i <= n; i++) {
            piece = strip_keywords(ppieces[i])
            if (!match(piece, /^(install|changelog)\+?=/) || substr(piece, RLENGTH + 1, 1) == "(") continue
            len = RLENGTH; name = substr(piece, 1, len - 1); app = sub(/\+$/, "", name)
            w = first_word(substr(piece, len + 1))
            if (fn != "package") fn_hook(name, app, w, substr(fn, 9))
            else if (!npkg) fn_hook(name, app, w, SOH)
            else for (k = 1; k <= npkg; k++) fn_hook(name, app, w, pkgs[k])
        }
    }
    # Record one install= or changelog= value of the open package function for one $pkgname
    # binding. += extends the value so far in this function; before any, the value it extends
    # (the global one or empty) is unknown here.
    function fn_hook(name, app, word, bind,    alts, v, key) {
        expand(word, bind, alts, 0); v = alts[1]; key = bind SUBSEP name
        if (app) v = ((key in fval) ? fval[key] : SOH) v
        refs[++nref] = v
        # A second, different value may be conditional: keep neither.
        fval[key] = (!app && (key in fval) && fval[key] != v) ? SOH : v
    }
    function open_fn(name, body, nb) {
        fn = name; pkgfn = (name == "package" || name ~ /^package_./); fdepth = nb
        split("", fval)
        sub(/^[[:space:]]*\{/, "", body)
        if (pkgfn) package_body(body)
        if (fdepth <= 0) fn = ""
    }
    function handle(stmt, nb,    name, rest) {
        if (fn != "") {
            if (pkgfn) package_body(stmt)
            fdepth += nb
            if (fdepth <= 0) fn = ""
            return
        }
        if (pending != "") {
            if (stmt ~ /^[[:space:]]*$/) return
            name = pending; pending = ""
            if (stmt ~ /^[[:space:]]*\{/) open_fn(name, stmt, nb)
            else unsafe = 1
            return
        }
        if (match(stmt, /^[[:space:]]*(function[[:space:]]+)?[A-Za-z_][A-Za-z0-9_.:@+-]*[[:space:]]*\([[:space:]]*\)/) \
            || match(stmt, /^[[:space:]]*function[[:space:]]+[A-Za-z_][A-Za-z0-9_.:@+-]*/)) {
            name = substr(stmt, 1, RLENGTH); rest = substr(stmt, RLENGTH + 1)
            sub(/^[[:space:]]*(function[[:space:]]+)?/, "", name)
            sub(/[[:space:]]*\([[:space:]]*\)$/, "", name)
            defined[name] = 1
            if (rest ~ /^[[:space:]]*$/) pending = name
            else if (rest ~ /^[[:space:]]*\{/) open_fn(name, rest, nb)
            else unsafe = 1
            return
        }
        top_level(stmt)
    }
    function normpath(p,    n, i, d, segs, st, out) {
        if (substr(p, 1, 1) == "/") return SOH
        n = split(p, segs, "/"); d = 0
        for (i = 1; i <= n; i++) {
            if (segs[i] == "" || segs[i] == ".") continue
            if (segs[i] == "..") { if (!d) return SOH; d--; continue }
            st[++d] = segs[i]
        }
        out = ""
        for (i = 1; i <= d; i++) out = out (i > 1 ? "/" : "") st[i]
        return out
    }
    function globmatch(s, p,    n, parts, i, k, pos, limit) {
        n = split(p, parts, SOH)
        if (length(s) < length(parts[1]) + length(parts[n])) return 0
        if (substr(s, 1, length(parts[1])) != parts[1]) return 0
        if (substr(s, length(s) - length(parts[n]) + 1) != parts[n]) return 0
        pos = length(parts[1]) + 1; limit = length(s) - length(parts[n])
        for (i = 2; i < n; i++) {
            if (parts[i] == "") continue
            k = index(substr(s, pos, limit - pos + 1), parts[i])
            if (!k) return 0
            pos += k - 1 + length(parts[i])
        }
        return 1
    }
    function hook_match(name, p,    k) {
        if (!index(p, SOH)) return normpath(p) == name
        # An unresolved part can hide ./ or ../ steps: compare the last path component.
        while ((k = index(p, "/"))) p = substr(p, k + 1)
        return globmatch(name, p)
    }
    BEGIN {
        SOH = sprintf("%c", 1)
        for (i = 2; i < ARGC; i++) { cand[++ncand] = ARGV[i]; delete ARGV[i] }
    }
    {
        if (hd != "") {
            t = $0
            if (hdstrip) sub(/^\t+/, "", t)
            if (t == hd) hd = ""
            next
        }
        scan($0)
        if (newhd != "") { hd = newhd; hdstrip = newstrip; newhd = "" }
        if (insq || indq || par > 0 || cont) next
        stmt = buf; nb = br; buf = ""; br = 0
        handle(stmt, nb)
    }
    END {
        # An unclosed heredoc swallowed the rest of the recipe, which may name any candidate.
        if (buf !~ /^[[:space:]]*$/ || fn != "" || pending != "" || hd != "") unsafe = 1
        for (i = 1; i <= ncand; i++) {
            if (unsafe) { print i; continue }
            for (r = 1; r <= nref; r++) if (hook_match(cand[i], refs[r])) { print i; break }
        }
    }
    ' "$pkgbuild" "$@"
}
