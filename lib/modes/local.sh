#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen local mode-specific logic

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

init_error_trap

if ! declare -F aurgen_write_artifact >/dev/null || ! declare -F aurgen_select_archive_files >/dev/null; then
    _local_archive_dir="${LIB_INSTALL_DIR:-}"
    if [[ -z "$_local_archive_dir" || ! -f "$_local_archive_dir/aur-archive.sh" ]]; then
        _local_archive_dir="$(dirname -- "$(dirname -- "${BASH_SOURCE[0]}")")"
    fi
    # shellcheck source=../aur-archive.sh
    # shellcheck disable=SC1091
    . "$_local_archive_dir/aur-archive.sh" || return 1
    unset _local_archive_dir
fi

_local_write_tarball() (
    set -euo pipefail
    unset CI TAR_OPTIONS
    trap '' ERR
    tar czf "$@"
)

# Check every parent component from the project root so a symlinked directory
# cannot route tar outside the checkout, while leaving leaf symlinks as links.
_local_filter_archive_files() {
    local root="${1%/}" list_file="$2"
    local -a files=() kept=()
    local f="" parent="" dir="" rest="" part="" last_safe_parent=""
    mapfile -t files < "$list_file" || return 1
    for f in "${files[@]}"; do
        if [[ "$f" == */* ]]; then
            parent="${f%/*}"
            if [[ -n "$parent" && "$parent" != "$last_safe_parent" ]]; then
                dir=""
                rest="$parent"
                while true; do
                    if [[ "$rest" == */* ]]; then
                        part="${rest%%/*}"
                        rest="${rest#*/}"
                    else
                        part="$rest"
                        rest=""
                    fi
                    if [[ -n "$part" ]]; then
                        dir="${dir:+$dir/}$part"
                        if [[ -L "$root/$dir" ]]; then
                            printf '%b[ERROR] [local] Refusing to archive "%s": parent directory "%s" is a symlink.%b\n' \
                                "${RED:-}" "$f" "$dir" "${RESET:-}" >&2
                            return 1
                        fi
                    fi
                    [[ -n "$rest" ]] || break
                done
                last_safe_parent="$parent"
            fi
        fi
        if [[ -f "$root/$f" || -L "$root/$f" ]]; then
            kept+=("$f")
        fi
    done
    if (( ${#kept[@]} )); then
        printf '%s\n' "${kept[@]}" >| "$list_file" || return 1
    else
        : >| "$list_file" || return 1
    fi
}

mode_local() {
    log "${SILVER}[local] Build and install from local tarball.${RESET}"
    
    # Extract version and package name for local mode
    extract_pkgbuild_data || exit 1
    
    declare -r TARBALL="${PKGNAME}-${PKGVER}.tar.gz"
    # A maintainer file of the tarball's name survives cleanup; never write over it.
    aurgen_check_release_collisions local "${OUT_DIR:-$AUR_DIR}" "$TARBALL" || exit 1

    # Create tarball for local mode (similar to aur mode but without GPG signing)
    cd "$PROJECT_ROOT" || exit 1
    
    # Use current HEAD for local mode
    GIT_REF="HEAD"
    log "[local] Using HEAD for local tarball creation"
    
    # Set mtime for reproducible builds
    if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
        ARCHIVE_MTIME="--mtime=@$SOURCE_DATE_EPOCH"
        log "[local] Using SOURCE_DATE_EPOCH=\"$SOURCE_DATE_EPOCH\" for tarball mtime."
    else
        COMMIT_EPOCH=$(git show -s --format=%ct "$GIT_REF")
        ARCHIVE_MTIME="--mtime=@$COMMIT_EPOCH"
        log "[local] Using commit date (epoch \"$COMMIT_EPOCH\") of \"$GIT_REF\" for tarball mtime."
    fi
    
    # Archive and signed-tag build() cd into $srcdir/<dir>. A flat tarball leaves that directory missing.
    local source_dir=""
    local cd_line=""
    local -a prefix_args=()
    # A cd into the source root counts (its first component names the version or
    # the package), else build()'s own leading cd "$srcdir/<dir>" of a hand-written
    # template; a prepare() line such as cd "$srcdir/vendor" does not.
    # shellcheck disable=SC2016 # $srcdir is the makepkg variable written by write_source_cd
    cd_line=$(grep -m1 -E '^[[:space:]]*cd[[:space:]]+"\$srcdir/([^"/]*pkgver[^"/]*|\$pkgname|\$\{pkgname\})(/[^"]*)?"' "$PKGBUILD0" || true)
    if [[ -z "$cd_line" ]]; then
        cd_line=$(awk '
            /^build\(\)/ { in_build = 1; next }
            in_build && /^}/ { exit }
            in_build && /^[[:space:]]*(#.*)?$/ { next }
            in_build && /^[[:space:]]*\{[[:space:]]*$/ { next }
            in_build {
                if ($0 ~ /^[[:space:]]*cd[[:space:]]+"\$srcdir\/[^"]+"/) print
                exit
            }
        ' "$PKGBUILD0")
    fi
    if [[ -n "$cd_line" ]]; then
        source_dir=${cd_line#*\"\$srcdir/}
        source_dir=${source_dir%%[\"/]*}
        source_dir=${source_dir//\$\{pkgver\}/$PKGVER}
        source_dir=${source_dir//\$pkgver/$PKGVER}
        source_dir=${source_dir//\$\{pkgname\}/$PKGNAME}
        source_dir=${source_dir//\$pkgname/$PKGNAME}
        # S applies the rewrite to member names only, so symlink targets stay relative.
        prefix_args=(--transform "s,^,$source_dir/,S")
    fi

    local list_file=""
    local tar_status=0
    list_file=$(mktemp) || exit 1
    aurgen_select_archive_files local "$list_file" ls-files --stage -z || {
        rm -f -- "$list_file"
        exit 1
    }
    # Refuse symlinked parent directories and drop tracked files deleted or replaced by a directory.
    _local_filter_archive_files "$PROJECT_ROOT" "$list_file" || {
        rm -f -- "$list_file"
        exit 1
    }
    local out="${OUT_DIR:-$AUR_DIR}"
    local lock_fd="${_AURGEN_LOCK_FD:-}"
    _AURGEN_LOCK_FD=""
    if [[ -z "$lock_fd" ]]; then
        [[ -d "$out" ]] || mkdir -p "$out" || { rm -f -- "$list_file"; exit 1; }
        exec {lock_fd}>>"$out/.aurgen.lock"
        if ! aurgen_lock_output "$lock_fd" "$out/.aurgen.lock"; then
            exec {lock_fd}>&-
            rm -f -- "$list_file"
            err "[local] Another process is already updating PKGBUILD. Aborting."
            exit 1
        fi
    fi
    aurgen_write_artifact "$out/$TARBALL" _local_write_tarball "$ARCHIVE_MTIME" "${prefix_args[@]}" \
        -C "$PROJECT_ROOT" --verbatim-files-from -T "$list_file" || tar_status=$?
    rm -f -- "$list_file"
    if ((tar_status != 0)); then
        exec {lock_fd}>&-
        exit "$tar_status"
    fi
    log "Created $out/$TARBALL using filtered file list and reproducible mtime."
    
    cd "$PROJECT_ROOT" || { exec {lock_fd}>&-; exit 1; }
    
    # Copy PKGBUILD.0 to PKGBUILD and update it for local mode
    cp -f "$PKGBUILD0" "$PKGBUILD" || { exec {lock_fd}>&-; exit 1; }
    
    # Update PKGBUILD to use the local tarball and strip any template validpgpkeys (local tarballs are unsigned)
    update_source_array_in_pkgbuild "$PKGBUILD" "$TARBALL" || { exec {lock_fd}>&-; exit 1; }
    write_validpgpkeys "$PKGBUILD" "" || { exec {lock_fd}>&-; exit 1; }
    log "[local] Updated PKGBUILD to use local tarball: $TARBALL"
    
    # A local tarball is not a VCS source, so SKIP is not a finished checksum.
    update_checksums || { exec {lock_fd}>&-; exit 1; }

    generate_srcinfo || { exec {lock_fd}>&-; exit 1; }
    # shellcheck disable=SC2034 # Read by bin/aurgen failure recovery handler
    _AURGEN_ARTIFACTS_COMMITTED=1
    exec {lock_fd}>&-
    install_pkg "local" || exit $?
}
