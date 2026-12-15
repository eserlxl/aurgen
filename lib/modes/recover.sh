#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen recover mode: put back the backups an interrupted local, aur or git run
# left in aur/.aurgen-recovery.* (the work its EXIT handler did not get to finish).

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

init_error_trap

# Fill _RECOVER_DIRS with the non-symlink recovery directories in aur/.
# With 'warn', also name the symlinks that are skipped.
_recover_scan() {
    local report="${1:-}" dir
    _RECOVER_DIRS=()
    for dir in "$AUR_DIR"/.aurgen-recovery.*; do
        if [[ -L "$dir" ]]; then
            [[ "$report" != warn ]] || warn "[recover] Skipping $dir: it is a symlink, not a directory aurgen created."
            continue
        fi
        [[ -d "$dir" ]] && _RECOVER_DIRS+=("$dir")
    done
    return 0
}

# Print every non-directory entry below <dir> on stderr, one indented relative path per line.
_recover_list_contents() {
    local dir="$1" entry count=0
    while IFS= read -r -d '' entry; do
        printf '    %s\n' "$entry" >&2
        count=$((count + 1))
    done < <(find "$dir" -mindepth 1 ! -type d -printf '%P\0' | LC_ALL=C sort -z)
    (( count )) || printf '    (empty)\n' >&2
}

# A run only ever copies regular files into PKGBUILD, .SRCINFO and prev/. A symlink
# there would make the restore copy a file from outside the backup into aur/.
_recover_check_entries() {
    local dir="$1" entry bad=0
    for entry in "$dir/PKGBUILD" "$dir/.SRCINFO" "$dir/prev" "$dir/assets"; do
        if [[ -L "$entry" ]]; then
            err "[recover] $entry is a symlink; aurgen never stores one there."
            bad=1
        fi
    done
    if [[ -d "$dir/prev" && ! -L "$dir/prev" ]]; then
        for entry in "$dir/prev/"* "$dir/prev/".[!.]* "$dir/prev/"..?*; do
            if [[ -L "$entry" ]]; then
                err "[recover] $entry is a symlink; aurgen never stores one there."
                bad=1
            fi
        done
    fi
    if (( bad )); then
        err "[recover] Inspect $dir by hand; nothing was restored."
        return 1
    fi
}

# True when <dest> holds something other than the backup <src>: a rerun or a manual repair
# may have put a newer file there since the interrupted run.
_recover_dest_differs() {
    local src="$1" dest="$2"
    [[ -e "$dest" || -L "$dest" ]] || return 1
    ! [[ -f "$dest" && ! -L "$dest" ]] || ! cmp -s -- "$src" "$dest"
}

# Copy <dest> (a link stays a link) into the saved-files directory before recover replaces
# it, creating that directory on first use. Sets _RECOVER_SAVED_DIR.
_recover_save_dest() {
    local dest="$1"
    if [[ -z "$_RECOVER_SAVED_DIR" ]]; then
        _RECOVER_SAVED_DIR=$(mktemp -d -- "$AUR_DIR/.aurgen-recover-saved.XXXXXX") || {
            _RECOVER_SAVED_DIR=""
            return 1
        }
    fi
    cp -pPT -- "$dest" "$_RECOVER_SAVED_DIR/${dest##*/}"
}

mode_recover() {
    local lock_path="$AUR_DIR/.aurgen.lock" lock_fd="" dir="" entry="" name=""
    local stamp="$AUR_DIR/.PKGBUILD.0.stamp" hook_restored=0 stamp_failed=0 failed=0 restored=0 i
    local saved=0 _RECOVER_SAVED_DIR=""
    local -a srcs=() dests=() kinds=() leftovers=() _RECOVER_DIRS=()

    if [[ ! -e "$AUR_DIR" && ! -L "$AUR_DIR" ]]; then
        log "[recover] No $AUR_DIR directory; nothing to recover."
        return 0
    fi
    aurgen_validate_output_dirs || return 1
    _recover_scan
    if (( ! ${#_RECOVER_DIRS[@]} )); then
        log "[recover] No interrupted-run backups in $AUR_DIR; nothing to recover."
        return 0
    fi

    # A local, aur, git or aur-deploy run holds this lock for as long as its recovery
    # directory is in use. A dry run never creates the lock file.
    if (( ${dry_run:-0} )); then
        if [[ -e "$lock_path" ]]; then
            exec {lock_fd}<"$lock_path" || return 1
        fi
    else
        exec {lock_fd}>>"$lock_path" || return 1
    fi
    if [[ -n "$lock_fd" ]] && ! aurgen_lock_output "$lock_fd" "$lock_path"; then
        err "[recover] Another aurgen run holds $lock_path; its backups are still in use. Wait for it to finish, then run '$(aurgen_next_cmd) recover' again."
        return 1
    fi

    # Rescan under the lock: a run that held it a moment ago may have removed its directory.
    _recover_scan warn
    if (( ! ${#_RECOVER_DIRS[@]} )); then
        log "[recover] No interrupted-run backups in $AUR_DIR; nothing to recover."
        return 0
    fi
    if (( ${#_RECOVER_DIRS[@]} > 1 )); then
        err "[recover] Found ${#_RECOVER_DIRS[@]} recovery directories; aurgen cannot tell which run's files are the right ones to restore:"
        for dir in "${_RECOVER_DIRS[@]}"; do
            printf '  %s\n' "$dir" >&2
            _recover_list_contents "$dir"
        done
        err "[recover] Keep the one to restore (move the others out of $AUR_DIR), then run '$(aurgen_next_cmd) recover' again."
        return 1
    fi
    dir="${_RECOVER_DIRS[0]}"
    _recover_check_entries "$dir" || return 1

    # The plan: copy the recipe files back, then move the release assets and hooks back.
    for name in PKGBUILD .SRCINFO prev/PKGBUILD.prev prev/.SRCINFO.prev; do
        [[ -f "$dir/$name" ]] || continue
        srcs+=("$dir/$name")
        dests+=("$AUR_DIR/${name#prev/}")
        kinds+=(copy)
    done
    if [[ -d "$dir/assets" ]]; then
        for entry in "$dir/assets/"* "$dir/assets/".[!.]* "$dir/assets/"..?*; do
            [[ -f "$entry" || -L "$entry" ]] || continue
            srcs+=("$entry")
            dests+=("$AUR_DIR/${entry##*/}")
            kinds+=(move)
            [[ "$entry" != *.install ]] || hook_restored=1
        done
    fi

    log "[recover] Backups of an interrupted run: $dir"
    if (( ${dry_run:-0} )); then
        for i in "${!srcs[@]}"; do
            if _recover_dest_differs "${srcs[$i]}" "${dests[$i]}"; then
                log "[recover] Would save the current ${dests[$i]} (it differs from the backup) in a new $AUR_DIR/.aurgen-recover-saved.* directory"
            fi
            log "[recover] Would restore ${dests[$i]} from ${srcs[$i]}"
        done
        if (( hook_restored )) && [[ -e "$stamp" || -L "$stamp" ]]; then
            log "[recover] Would empty $stamp so the next run regenerates PKGBUILD.0 for the restored hook"
        fi
        (( ${#srcs[@]} )) || log "[recover] It holds no file to restore."
        log "[recover] Would remove $dir once every file is restored"
        log "Next: $(aurgen_next_cmd) recover"
        return 0
    fi

    # An empty stamp forces regeneration; doing it first is harmless if a move then fails.
    if (( hook_restored )) && [[ -e "$stamp" || -L "$stamp" ]]; then
        local staged=""
        if staged=$(mktemp -- "$AUR_DIR/.PKGBUILD.0.stamp.XXXXXX") && mv -fT -- "$staged" "$stamp"; then
            log "[recover] Emptied $stamp so the next run regenerates PKGBUILD.0"
        else
            [[ -z "$staged" ]] || rm -f -- "$staged"
            err "[recover] Could not empty $stamp; the install hooks stay in $dir."
            stamp_failed=1
            failed=1
        fi
    fi
    for i in "${!srcs[@]}"; do
        if [[ "${kinds[$i]}" == move && "${srcs[$i]}" == *.install ]] && (( stamp_failed )); then
            continue
        fi
        # Never replace a file that differs from the backup without keeping a copy of it.
        if _recover_dest_differs "${srcs[$i]}" "${dests[$i]}"; then
            if ! _recover_save_dest "${dests[$i]}"; then
                err "[recover] Could not save the current ${dests[$i]}; it stays, and so does its backup ${srcs[$i]}."
                failed=1
                continue
            fi
            saved=$((saved + 1))
        fi
        if [[ "${kinds[$i]}" == move ]]; then
            if ! mv -fT -- "${srcs[$i]}" "${dests[$i]}"; then
                err "[recover] Could not restore ${dests[$i]} from ${srcs[$i]}"
                failed=1
                continue
            fi
        else
            if ! _aurgen_replace_file_from "${srcs[$i]}" "${dests[$i]}"; then
                err "[recover] Could not restore ${dests[$i]} from ${srcs[$i]}"
                failed=1
                continue
            fi
            # Drop the copy so a later recover retries only what is still missing.
            rm -f -- "${srcs[$i]}" || failed=1
        fi
        log "[recover] Restored ${dests[$i]}"
        restored=$((restored + 1))
    done

    # A save that failed on its first file leaves the new directory empty.
    if [[ -n "$_RECOVER_SAVED_DIR" ]] && (( ! saved )); then
        rmdir -- "$_RECOVER_SAVED_DIR" 2>/dev/null || true
    elif (( saved )); then
        warn "[recover] Saved $saved file(s) that differed from the backup in $_RECOVER_SAVED_DIR. Compare them with $AUR_DIR, keep the newer ones, then remove that directory."
    fi

    # Anything still in the directory was not restored; never delete it unseen.
    while IFS= read -r -d '' entry; do
        leftovers+=("$entry")
    done < <(find "$dir" -mindepth 1 ! -type d -printf '%P\0' | LC_ALL=C sort -z)
    if (( failed || ${#leftovers[@]} )); then
        if (( ${#leftovers[@]} )); then
            err "[recover] These backups were not restored and remain in $dir:"
            printf '    %s\n' "${leftovers[@]}" >&2
        fi
        err "[recover] Recovery incomplete ($restored file(s) restored). Fix the cause, then run '$(aurgen_next_cmd) recover' again."
        return 1
    fi
    if [[ -d "$dir/prev" ]]; then rmdir -- "$dir/prev" || failed=1; fi
    if [[ -d "$dir/assets" ]]; then rmdir -- "$dir/assets" || failed=1; fi
    if (( failed )) || ! rmdir -- "$dir"; then
        err "[recover] Restored $restored file(s), but could not remove $dir."
        return 1
    fi
    log "${GREEN:-}[recover] Restored $restored file(s) and removed $dir.${RESET:-}"
}
