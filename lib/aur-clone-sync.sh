#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# AUR clone synchronization: the pull that fast-forwards a behind clone to origin's master
# and the rollback that drops unpushed commits and dirty working tree state. A leaf library
# sourced by lib/aur-integration.sh; it calls the clone, lock and SSH helpers defined there
# at run time.

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

set -euo pipefail

# Fast-forward an AUR clone to origin's master, the branch every push publishes. A clone that is
# current or only ahead is left alone and a diverged one is refused. A dry run reads origin's
# master with ls-remote and writes nothing to the clone; on an unborn branch it also fetches the
# commits into a scratch directory, to name the ignored files they would replace. The results are
# left in AUR_PULL_BEFORE and AUR_PULL_AFTER (HEAD before and after; empty on an unborn branch),
# AUR_PULL_COMMITS (the commits the fast-forward takes; empty when a preview cannot count them)
# and AUR_PULL_UPDATED.
# Usage: pull_from_aur <pkgname>
pull_from_aur() {
    AUR_PULL_BEFORE="" AUR_PULL_AFTER="" AUR_PULL_COMMITS=0 AUR_PULL_UPDATED=false
    if (( ${dry_run:-0} )); then
        GIT_NO_LAZY_FETCH=1 _aur_with_pull_lock --read-only _aur_pull_repo "$1"
    else
        _aur_with_pull_lock _aur_pull_repo "$1"
    fi
}

# --pull: fast-forward the AUR clone of <pkgname> before aur or git reads its pkgrel and before
# the deploy checks it against origin. A clone that does not exist yet is skipped, since the deploy
# creates it on first publication. Anything else at that path goes to pull_from_aur, which refuses
# what it cannot fast-forward without changing it. The commands its messages print name the clone
# with --package: aur-pull alone would pick the package aur/.SRCINFO names.
# Usage: aur_pull_if_present <pkgname>
aur_pull_if_present() {
    local pkgname="$1"
    load_aur_integration_config || return 1
    _aur_validate_clone_target "$pkgname" || return 1
    if [[ ! -e "$AUR_REPO_DIR/$pkgname" ]]; then
        log "[aur-pull] No AUR clone at $AUR_REPO_DIR/$pkgname yet; nothing to pull"
        return 0
    fi
    # aur-pull would call this "missing" and name aur-init; the deploy refuses it the same way.
    if ! check_aur_repo_exists "$pkgname"; then
        err "[aur-pull] $AUR_REPO_DIR/$pkgname exists but is not the root of a git clone; move/remove it or run '$(aurgen_next_cmd) aur-init' to reinitialize"
        return 1
    fi
    AURGEN_AUR_PACKAGE="$pkgname" pull_from_aur "$pkgname"
}

# A pull also runs in a writable clone whose parent is read-only, as git pull --ff-only did.
# It takes the shared per-package lock whenever it can create or open it. Otherwise no other
# aurgen mode can lock, and so change, the clone either, and concurrent pulls exclude each
# other through a lock in the clone's own Git directory. With --read-only (a preview) it
# honors whichever of those locks exists and creates none.
# Usage: _aur_with_pull_lock [--read-only] <command> <pkgname> [args...]
_aur_with_pull_lock() {
    local read_only=0
    if [[ "$1" == --read-only ]]; then
        read_only=1
        shift
    fi
    local pkgname="$2"
    _aur_validate_clone_target "$pkgname" || return 1
    local lock_dir="$AUR_REPO_DIR/.aurgen-locks"
    local lock_path="$lock_dir/$pkgname" git_dir=""
    if (( read_only )); then
        if [[ -e "$lock_path" ]]; then
            _aur_with_clone_lock --read-only "$@"
            return $?
        fi
    elif [[ -w "$lock_path" ]] || { [[ ! -e "$lock_path" ]] && mkdir -p -- "$lock_dir" 2>/dev/null && [[ -w "$lock_dir" ]]; }; then
        _aur_with_clone_lock "$@"
        return $?
    fi
    if [[ ! -e "$lock_path" ]]; then
        # The command reports a missing clone without changing anything.
        if ! check_aur_repo_exists "$pkgname"; then
            "$@"
            return $?
        fi
        if ! git_dir=$(_aur_clone_git "$AUR_REPO_DIR/$pkgname" rev-parse --absolute-git-dir 2>/dev/null) || [[ -z "$git_dir" ]]; then
            # A preview leaves the diagnosis of a broken clone to the command.
            if (( read_only )); then
                "$@"
                return $?
            fi
            err "[aur-integration] Cannot find the Git directory of $AUR_REPO_DIR/$pkgname"
            return 1
        fi
        lock_path="$git_dir/aurgen-pull.lock"
        if (( read_only )); then
            # No pull has locked this clone through its Git directory.
            if [[ ! -e "$lock_path" ]]; then
                "$@"
                return $?
            fi
        else
            debug "[aur-integration] $lock_dir is not writable; locking the pull with $lock_path"
        fi
    fi
    local lock_fd rc=0
    # flock takes an exclusive lock through a read-only descriptor too.
    if (( read_only )) || [[ -e "$lock_path" && ! -w "$lock_path" ]]; then
        exec {lock_fd}<"$lock_path" || { err "[aur-integration] Cannot open AUR clone lock $lock_path"; return 1; }
    elif ! exec {lock_fd}>>"$lock_path"; then
        err "[aur-integration] Cannot open AUR clone lock $lock_path"
        return 1
    fi
    if aurgen_lock_output "$lock_fd" "$lock_path"; then
        "$@" || rc=$?
        # Git may have passed the descriptor to a background helper.
        flock -u "$lock_fd"
    else
        err "[aur-integration] AUR clone $AUR_REPO_DIR/$pkgname is locked by another operation. Retry when it finishes."
        rc=1
    fi
    exec {lock_fd}>&-
    return "$rc"
}

# The commands a pull message names keep the -c config and the sibling clone --package
# selected, so the printed command acts on the clone this run inspected.
# Usage: _aur_pull_command <pkgname> <mode words...>
_aur_pull_command() {
    local pkgname="$1"
    shift
    if [[ -n "${AURGEN_AUR_PACKAGE:-}" ]]; then
        printf '%s %s --package %q\n' "$(aurgen_next_cmd)" "$*" "$pkgname"
    else
        printf '%s %s\n' "$(aurgen_next_cmd)" "$*"
    fi
}

# A rollback preview stages no first-run import. When this dry run read its settings from
# the import it staged (no -c and no aur/aurgen.install.yaml yet), the preview names that
# file with -c so it inspects the clone this run did; the real rollback imports the recipe.
# Usage: _aur_pull_preview_command <pkgname> <mode words...>
_aur_pull_preview_command() {
    if [[ -z "${AURGEN_CONFIG_FILE:-}" && -n "${AURGEN_IMPORT_PREVIEW_CONFIG:-}" &&
          -f "$AURGEN_IMPORT_PREVIEW_CONFIG" && ! -f "${AUR_DIR:-}/aurgen.install.yaml" ]]; then
        AURGEN_CONFIG_FILE="$AURGEN_IMPORT_PREVIEW_CONFIG" _aur_pull_command "$@"
    else
        _aur_pull_command "$@"
    fi
}

# A preview cannot fetch the tip origin advertises. A HEAD that the last fetched origin/master
# already contains is only behind, since the AUR refuses non-fast-forward pushes.
# Usage: _aur_preview_unfetched_pull <aur_repo_path> <pkgname> <head-or-empty> <tip>
_aur_preview_unfetched_pull() {
    local repo="$1" pkgname="$2" before="$3" tip="$4" own=""
    AUR_PULL_COMMITS=""
    if [[ -n "$before" ]] && { ! own=$(aur_publish_ahead_count "$repo") || [[ "$own" != 0 ]]; }; then
        err "[aur-pull] (dry run) origin has commits not yet fetched into $repo, and the clone has commits the last fetched origin/master lacks, so the preview cannot tell a fast-forward from a divergence; run $(_aur_pull_command "$pkgname" aur-pull) without --dry-run, which fetches them and refuses a diverged clone without changing it"
        return 1
    fi
    log "[aur-pull] (dry run) Would fetch origin's master ${tip:0:12} and fast-forward $repo to it (its commits are not fetched yet)"
}

# Fetch origin's master into $AUR_PUBLISH_REF and nothing else. The clone's remote.origin.fetch
# rules, tagOpt and fetch.prune/pruneTags settings would otherwise update other mapped refs,
# fetch remote tags, or prune unrelated remote-tracking refs and local tags.
# Usage: _aur_fetch_publish_ref <git command words...>
_aur_fetch_publish_ref() {
    "$@" fetch -q --refmap= --no-tags --no-prune --no-prune-tags origin "+refs/heads/master:$AUR_PUBLISH_REF" \
        2>>"${AURGEN_ERROR_LOG:-/dev/null}"
}

# Git replaces ignored files without a word when it merges into an unborn branch, even with
# --no-overwrite-ignore, so a pull that takes origin's master as the first commit checks them
# itself. For a tip a preview has not fetched, pass the git command words: its commits then go to a
# scratch object directory, and the clone stays as it is.
# Usage: _aur_check_unborn_pull <aur_repo_path> <tip> <label> [_aur_clone_git <aur_repo_path> <git options...>]
_aur_check_unborn_pull() (
    local repo="$1" tip="$2" label="$3" collisions="" scratch="" objects="" clone_objects=""
    shift 3
    if (( $# )); then
        if ! scratch=$(mktemp -d "${TMPDIR:-/tmp}/aurgen-pull-preview.XXXXXX"); then
            err "$label Could not create a scratch directory to check the ignored files in $repo"
            exit 1
        fi
        trap 'rm -rf -- "$scratch"' EXIT
        [[ "$scratch" == /* ]] || scratch="$PWD/$scratch"
        objects="$scratch/objects"
        if ! clone_objects=$(_aur_clone_git "$repo" rev-parse --path-format=absolute --git-path objects 2>>"${AURGEN_ERROR_LOG:-/dev/null}") \
            || ! mkdir -p -- "$objects/info" || ! printf '%s\n' "$clone_objects" >| "$objects/info/alternates" \
            || ! _aur_in_clone_env env GIT_OBJECT_DIRECTORY="$objects" git -C "${@:2}" \
                -c gc.auto=0 -c maintenance.auto=false -c fetch.writeCommitGraph=false \
                fetch -q --refmap= --no-tags --no-prune --no-prune-tags --no-write-fetch-head --no-recurse-submodules \
                origin refs/heads/master >/dev/null 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
            err "$label Cannot fetch master from origin to check the ignored files in $repo"
            exit 1
        fi
    fi
    if ! collisions=$(_aur_rollback_ignored_collisions "$repo" "$tip" "$objects"); then
        err "$label Failed to check ignored files in $repo against origin's master"
        exit 1
    fi
    [[ -n "$collisions" ]] || exit 0
    err "$label Refusing to fast-forward $repo to origin's master: it would overwrite these ignored local files; move them aside and retry:"
    printf '%s\n' "$collisions" | sed 's/^/  /' >&2
    exit 1
)

# A pull queries origin with the AUR SSH key and fast-forwards to what it serves, so the
# effective fetch URL of origin, after insteadOf rewrites, must be the AUR repository of
# <pkgname>. Git fetches from the first remote.origin.url only; later entries are push-only.
# The anonymous https URL counts: the AUR serves fetches over it. Cleartext http does not.
# Usage: _aur_verify_fetch_origin <aur_repo_path> <pkgname> <label>
_aur_verify_fetch_origin() { _aur_untraced _aur_verify_fetch_origin_untraced "$@"; }
_aur_verify_fetch_origin_untraced() {
    local repo="$1" pkgname="$2" label="$3" url="" shown=""
    local fix="point origin at ssh://aur@aur.archlinux.org/${pkgname}.git and drop any url.*.insteadOf rule that rewrites it"
    if ! url=$(_aur_clone_git "$repo" remote get-url origin 2>/dev/null) || [[ -z "$url" ]]; then
        err "$label Cannot read the URL of origin in AUR clone $repo; $fix"
        return 1
    fi
    _aur_push_url_reaches_aur "$url" "$pkgname" https-ok && return 0
    shown=$(_aur_display_push_url "$url")
    err "$label AUR clone $repo fetches from $shown, which is not the AUR repository of $pkgname over https or SSH; $fix"
    return 1
}

# A rollback refreshes origin/master from origin and resets to it once the tracking branch
# matches. A copied or renamed clone can keep another package's origin, whose master a branch
# tracking origin/master matches right after that refresh. So an effective fetch URL of origin
# on the AUR host, after insteadOf rewrites or through an ssh_config alias, must name <pkgname>.
# An origin off the AUR host, such as a local repository, and one whose URL cannot be read are
# left to the fetch and the tracking-branch comparison.
# Usage: _aur_verify_rollback_origin <aur_repo_path> <pkgname>
_aur_verify_rollback_origin() { _aur_untraced _aur_verify_rollback_origin_untraced "$@"; }
_aur_verify_rollback_origin_untraced() {
    local repo="$1" pkgname="$2" url="" shown=""
    if ! url=$(_aur_clone_git "$repo" remote get-url origin 2>/dev/null) || [[ -z "$url" ]]; then
        return 0
    fi
    _aur_push_url_reaches_aur "$url" "" web-ok || return 0
    _aur_push_url_reaches_aur "$url" "$pkgname" web-ok && return 0
    shown=$(_aur_display_push_url "$url")
    err "[aur-integration] AUR clone $repo fetches from $shown, which is not the AUR repository of $pkgname; refusing history rollback to protect local work; point origin at ssh://aur@aur.archlinux.org/${pkgname}.git and drop any url.*.insteadOf rule that rewrites it"
    return 1
}

_aur_pull_repo() {
    local pkgname="$1"
    local aur_repo_path="$AUR_REPO_DIR/$pkgname" label="[aur-pull]"
    local op="" repo_status="" head_status=0 before="" refs="" tip="" counts="" behind="" ahead=0
    (( ${dry_run:-0} )) && label="[aur-pull] (dry run)"
    if ! check_aur_repo_exists "$pkgname"; then
        # aur-init has no --package: it initializes the package aur/.SRCINFO names.
        local init_pkg="" gen_mode=aur
        init_pkg=$(aur_package_name 2>/dev/null) || init_pkg=""
        if [[ "$init_pkg" == "$pkgname" ]]; then
            err "[aur-pull] AUR clone does not exist: $aur_repo_path; run $(aurgen_next_cmd) aur-init first"
        else
            [[ "$pkgname" == *-git ]] && gen_mode=git
            err "[aur-pull] AUR clone does not exist: $aur_repo_path; aur-init initializes the package aur/.SRCINFO names (${init_pkg:-none}), so run $(aurgen_next_cmd) $gen_mode to generate $pkgname first, then $(aurgen_next_cmd) aur-init"
        fi
        return 1
    fi
    aur_clone_unlocked "$aur_repo_path" || return 1
    if op=$(aur_clone_operation "$aur_repo_path"); then
        err "[aur-pull] AUR clone $aur_repo_path has a $op in progress; $(aur_clone_operation_hint "$aur_repo_path" "$op")"
        return 1
    fi
    if ! repo_status=$(GIT_OPTIONAL_LOCKS=0 _aur_clone_git "$aur_repo_path" status --porcelain --untracked-files=no) || [[ -n "$repo_status" ]]; then
        err "[aur-pull] AUR clone $aur_repo_path has uncommitted changes, or git status failed there; commit or discard the changes there before pulling"
        return 1
    fi
    _aur_clone_git "$aur_repo_path" symbolic-ref -q HEAD >/dev/null 2>&1 || head_status=$?
    if (( head_status == 1 )); then
        err "[aur-pull] AUR clone $aur_repo_path has a detached HEAD; check out its branch first: git -C $(printf '%q' "$aur_repo_path") switch master"
        return 1
    elif (( head_status != 0 )); then
        err "[aur-pull] Cannot read HEAD in $aur_repo_path"
        return 1
    fi
    before=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null) || before=""
    # shellcheck disable=SC2034 # result variable read by mode_aur_pull
    AUR_PULL_BEFORE="$before" AUR_PULL_AFTER="$before"

    _aur_verify_fetch_origin "$aur_repo_path" "$pkgname" "$label" || return 1
    local -a git_cmd=(_aur_clone_git "$aur_repo_path")
    aur_apply_ssh_key git_cmd
    if ! refs=$("${git_cmd[@]}" ls-remote --refs -- origin refs/heads/master 2>>"${AURGEN_ERROR_LOG:-/dev/null}"); then
        err "$label Cannot query origin from $aur_repo_path; check its origin URL and the AUR SSH access, then retry"
        return 1
    fi
    # ls-remote patterns can match a suffix of another ref. Use only the exact name.
    tip=$(awk -F '\t' '$2 == "refs/heads/master" { print $1; exit }' <<< "$refs") || return 1
    if [[ -z "$tip" ]]; then
        log "$label origin has no master branch yet; nothing to pull into $aur_repo_path"
        return 0
    fi
    if (( ! ${dry_run:-0} )); then
        if ! _aur_fetch_publish_ref "${git_cmd[@]}"; then
            err "[aur-pull] Cannot fetch master from origin into $aur_repo_path"
            return 1
        fi
        # origin may have moved since ls-remote: fast-forward to what was fetched.
        tip=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet "${AUR_PUBLISH_REF}^{commit}" 2>/dev/null) || tip=""
        if [[ -z "$tip" ]]; then
            err "[aur-pull] Cannot read the fetched origin/master in $aur_repo_path"
            return 1
        fi
    elif ! _aur_clone_git "$aur_repo_path" cat-file -e "${tip}^{commit}" 2>/dev/null; then
        if [[ -z "$before" ]]; then
            _aur_check_unborn_pull "$aur_repo_path" "$tip" "$label" "${git_cmd[@]}" || return 1
        fi
        _aur_preview_unfetched_pull "$aur_repo_path" "$pkgname" "$before" "$tip"
        return $?
    fi

    if [[ -z "$before" ]]; then
        behind=$(_aur_clone_git "$aur_repo_path" rev-list --count "$tip" -- 2>/dev/null) || behind=""
    elif counts=$(_aur_clone_git "$aur_repo_path" rev-list --left-right --count "$tip...HEAD" -- 2>/dev/null); then
        IFS=$'\t' read -r behind ahead <<< "$counts"
    fi
    if [[ ! "$behind" =~ ^[0-9]+$ || ! "$ahead" =~ ^[0-9]+$ ]]; then
        err "$label Cannot compare HEAD with origin's master in $aur_repo_path"
        return 1
    fi
    if (( behind == 0 )); then
        if (( ahead > 0 )); then
            log "$label AUR clone $aur_repo_path is up to date with origin's master and has $ahead unpushed commit(s); run $(_aur_pull_command "$pkgname" aur-push) to publish them"
        else
            log "$label AUR clone $aur_repo_path is up to date with origin's master"
        fi
        return 0
    fi
    if (( ahead > 0 )); then
        # Missing parents in a shallow clone can look like divergence.
        if [[ "$(_aur_clone_git "$aur_repo_path" rev-parse --is-shallow-repository 2>/dev/null)" != false ]]; then
            err "$label Cannot verify ancestry of origin's master with the history in $aur_repo_path. Fetch the missing history from origin and retry."
            return 1
        fi
        err "$label AUR clone $aur_repo_path has diverged from origin (it has $ahead unpushed commit(s) and origin has $behind commit(s) it lacks); preview the reset with $(_aur_pull_preview_command "$pkgname" aur-deploy --rollback --dry-run), then run $(_aur_pull_command "$pkgname" aur-deploy --rollback) to drop the local commits, then re-run $(_aur_pull_command "$pkgname" aur-pull)"
        return 1
    fi
    if [[ -z "$before" ]]; then
        _aur_check_unborn_pull "$aur_repo_path" "$tip" "$label" || return 1
    fi
    # shellcheck disable=SC2034 # result variable read by mode_aur_pull
    AUR_PULL_COMMITS="$behind"
    if (( ${dry_run:-0} )); then
        log "$label Would fast-forward $aur_repo_path by $behind commit(s) to origin's master ${tip:0:12}"
        return 0
    fi
    # An unborn branch takes origin's master as its first commit. Like a deploy, never replace
    # an ignored local file (a patch being prepared) with an incoming one. Git honors
    # --no-overwrite-ignore only on a branch with a commit; _aur_check_unborn_pull covers the other.
    if ! _aur_clone_git "$aur_repo_path" merge --ff-only --no-overwrite-ignore -q "$tip"; then
        err "[aur-pull] Failed to fast-forward $aur_repo_path to origin's master; if Git named local files the incoming commits would overwrite, move them aside and retry"
        return 1
    fi
    AUR_PULL_AFTER=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null) || AUR_PULL_AFTER=""
    if [[ "$AUR_PULL_AFTER" != "$tip" ]]; then
        err "[aur-pull] HEAD of $aur_repo_path is not origin's master after the fast-forward"
        return 1
    fi
    # shellcheck disable=SC2034 # result variable read by mode_aur_pull
    AUR_PULL_UPDATED=true
    log "[aur-pull] Fast-forwarded $aur_repo_path by $behind commit(s) to origin's master ${tip:0:12}"
}

# Safely roll back unpushed local commits and dirty working tree state in the AUR clone.
# Usage: rollback_aur_repo <pkgname>
rollback_aur_repo() {
    if (( ${dry_run:-0} )); then
        GIT_NO_LAZY_FETCH=1 _aur_with_clone_lock --read-only _aur_rollback_repo "$1"
    else
        _aur_with_clone_lock _aur_rollback_repo "$1"
    fi
}

# A rollback's git clean keeps ignored files, but its reset (to origin's tip or to HEAD) overwrites
# any ignored file the target commit tracks, holds as a directory, or nests under one of its files.
# Ignored files are listed one by one (traditional mode with -uall), so an ignored directory of build
# output collides only through a file the target also tracks, never through other files beside it.
# A pull into an unborn branch overwrites the same files and uses this check too; its preview names
# the scratch object directory that holds the commit.
# Usage: _aur_rollback_ignored_collisions <clone> <commit> [object-dir]; prints one colliding path per line.
_aur_rollback_ignored_collisions() {
    local aur_repo_path="$1" tip="$2" objects="${3:-}" entry meta path parent
    local -a tree_entries=() ignored_entries=() tree_git=(_aur_clone_git "$aur_repo_path")
    local -A tracked=()
    if [[ -n "$objects" ]]; then
        tree_git=(_aur_in_clone_env env GIT_OBJECT_DIRECTORY="$objects" git -C "$aur_repo_path")
    fi
    mapfile -d '' -t tree_entries < <("${tree_git[@]}" ls-tree -r -t -z --full-tree "$tip" 2>/dev/null)
    wait "$!" || return 1
    for entry in "${tree_entries[@]}"; do
        meta="${entry%%$'\t'*}"
        meta="${meta#* }"
        tracked["${entry#*$'\t'}"]="${meta%% *}"
    done
    mapfile -d '' -t ignored_entries < <(
        GIT_OPTIONAL_LOCKS=0 _aur_clone_git "$aur_repo_path" status --porcelain --ignored=traditional -uall -z 2>/dev/null
    )
    wait "$!" || return 1
    for entry in "${ignored_entries[@]}"; do
        [[ "$entry" == '!! '* ]] || continue
        path="${entry:3}"
        path="${path%/}"
        if [[ -n "${tracked[$path]+set}" ]]; then
            printf '%s\n' "${entry:3}"
            continue
        fi
        parent="$path"
        while [[ "$parent" == */* ]]; do
            parent="${parent%/*}"
            if [[ -n "${tracked[$parent]+set}" && "${tracked[$parent]}" != tree ]]; then
                printf '%s\n' "${entry:3}"
                break
            fi
        done
    done
}

_aur_rollback_repo() (
    local pkgname="$1"
    local aur_repo_path="$AUR_REPO_DIR/$pkgname"
    if ! aur_is_clone_root "$aur_repo_path"; then
        err "[aur-integration] AUR repository does not exist: $aur_repo_path"
        return 1
    fi
    aur_clone_unlocked "$aur_repo_path" || return 1

    local upstream="" upstream_short=""
    if ! upstream=$(_aur_clone_git "$aur_repo_path" rev-parse --symbolic-full-name '@{u}' 2>/dev/null) \
        || [[ -z "$upstream" ]] \
        || ! _aur_clone_git "$aur_repo_path" rev-parse --verify --quiet "${upstream}^{commit}" >/dev/null 2>&1; then
        err "[aur-integration] No valid upstream tracking branch (@{u}) in $aur_repo_path; refusing history rollback to protect pushed commits. If master was already pushed, set the upstream with: git -C $(printf '%q' "$aur_repo_path") branch --set-upstream-to=origin/master"
        return 1
    fi
    upstream_short=$(_aur_clone_git "$aur_repo_path" rev-parse --abbrev-ref '@{u}' 2>/dev/null) || upstream_short="$upstream"

    # Pushes go to origin's master: reset only to its current tip, which the tracking branch must match.
    local tip="" upstream_commit="" remotes="" refs="" range=""
    if ! remotes=$(_aur_clone_git "$aur_repo_path" remote 2>/dev/null); then
        err "[aur-integration] Cannot list the remotes of $aur_repo_path; refusing history rollback to protect pushed commits"
        return 1
    fi
    if [[ -z "$remotes" ]]; then
        # Nothing can have been pushed from a clone without remotes: its tracking branch is the reference.
        tip=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet "${upstream}^{commit}" 2>/dev/null) || tip=""
        upstream_commit="$tip"
    else
        # Checked before origin is queried or fetched, in a preview as in a real rollback.
        _aur_verify_rollback_origin "$aur_repo_path" "$pkgname" || return 1
        local -a git_cmd=(_aur_clone_git "$aur_repo_path")
        aur_apply_ssh_key git_cmd
        if (( ${dry_run:-0} )); then
            # A preview writes no refs; the real rollback refreshes the destination ref first.
            if refs=$("${git_cmd[@]}" ls-remote --refs -- origin refs/heads/master 2>>"${AURGEN_ERROR_LOG:-/dev/null}"); then
                tip=$(awk -F '\t' '$2 == "refs/heads/master" { print $1 }' <<< "$refs")
            fi
            if [[ "$upstream" == "$AUR_PUBLISH_REF" ]]; then
                if [[ -n "$tip" ]] && ! _aur_clone_git "$aur_repo_path" cat-file -e "${tip}^{commit}" 2>/dev/null; then
                    # The preview cannot fetch the new tip: count against the cached ref as before.
                    warn "[aur-integration] origin has commits not yet fetched into $aur_repo_path; previewing against the cached $upstream_short"
                    tip=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet "${upstream}^{commit}" 2>/dev/null) || tip=""
                fi
                upstream_commit="$tip"
            fi
        elif _aur_fetch_publish_ref "${git_cmd[@]}"; then
            tip=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet "${AUR_PUBLISH_REF}^{commit}" 2>/dev/null) || tip=""
        fi
        if [[ -n "$tip" && -z "$upstream_commit" ]]; then
            upstream_commit=$(_aur_clone_git "$aur_repo_path" rev-parse --verify --quiet "${upstream}^{commit}" 2>/dev/null) || upstream_commit=""
        fi
    fi

    local ahead_count="" git_status=""
    if [[ -z "$tip" ]]; then
        # Without the destination, only a cleanup that keeps every commit is safe.
        if [[ "$(_aur_clone_git "$aur_repo_path" rev-list --count "${upstream}..HEAD" -- 2>/dev/null)" != 0 ]]; then
            err "[aur-integration] Cannot read master from origin in $aur_repo_path; refusing history rollback to protect pushed commits"
            return 1
        fi
        warn "[aur-integration] Cannot read master from origin in $aur_repo_path; only uncommitted changes can be rolled back"
        range="HEAD..HEAD"
    elif [[ "$upstream_commit" != "$tip" ]]; then
        err "[aur-integration] Upstream tracking branch $upstream_short in $aur_repo_path does not match origin's master; refusing history rollback to protect pushed commits"
        return 1
    else
        range="${tip}..HEAD"
    fi
    if ! ahead_count=$(_aur_clone_git "$aur_repo_path" rev-list --count "$range" -- 2>/dev/null) || [[ ! "$ahead_count" =~ ^[0-9]+$ ]]; then
        err "[aur-integration] Failed to determine unpushed commit count against $upstream_short in $aur_repo_path"
        return 1
    fi
    if ! git_status=$(GIT_OPTIONAL_LOCKS=0 _aur_clone_git "$aur_repo_path" status --porcelain 2>/dev/null); then
        err "[aur-integration] Failed to inspect working tree status in $aur_repo_path"
        return 1
    fi

    if (( ahead_count == 0 )) && [[ -z "$git_status" ]]; then
        log "[aur-integration] AUR repository $aur_repo_path is clean and up to date with $upstream_short; nothing to roll back"
        return 0
    fi

    # Unpushed commits reset to origin's tip; a dirty-only rollback, offline cleanup included, resets
    # to HEAD. Either reset overwrites an ignored file its target tracks, such as a local copy kept
    # after a staged deletion, so both are checked before a preview or a real run goes on.
    local reset_target="HEAD" reset_label="HEAD"
    if (( ahead_count > 0 )); then
        reset_target="$tip"
        reset_label="$upstream_short"
    fi
    local collisions=""
    if ! collisions=$(_aur_rollback_ignored_collisions "$aur_repo_path" "$reset_target"); then
        err "[aur-integration] Failed to check ignored files in $aur_repo_path against $reset_label"
        return 1
    fi
    if [[ -n "$collisions" ]]; then
        err "[aur-integration] Refusing to reset $aur_repo_path to $reset_label: it would overwrite these ignored local files; move them aside and retry:"
        printf '%s\n' "$collisions" | sed 's/^/  /' >&2
        return 1
    fi

    : "${dry_run:=0}"
    if (( dry_run )); then
        if (( ahead_count > 0 )); then
            log "[aur-integration] (dry run) Would reset $ahead_count unpushed commit(s) to $upstream_short in $aur_repo_path"
        fi
        if [[ -n "$git_status" ]]; then
            log "[aur-integration] (dry run) Would discard uncommitted changes and untracked files in $aur_repo_path:"
            printf '%s\n' "$git_status" | sed 's/^/  /'
        fi
        return 0
    fi

    # The clean after the reset keeps what the restored ignore rules ignore. Files ignored before the
    # reset stay too: a reset that restores an earlier .gitignore must not expose them to the clean.
    # Each is excluded as an anchored pattern with its glob characters escaped, so it matches only itself.
    local -a keep_ignored=()
    if [[ -n "$git_status" ]]; then
        local -a ignored_paths=()
        local path literal char i
        mapfile -d '' -t ignored_paths < <(
            GIT_OPTIONAL_LOCKS=0 _aur_clone_git "$aur_repo_path" ls-files -z --others --ignored --exclude-standard --directory 2>/dev/null
        )
        if ! wait "$!"; then
            err "[aur-integration] Failed to list ignored files in $aur_repo_path"
            return 1
        fi
        for path in "${ignored_paths[@]}"; do
            path="${path%/}"
            literal=""
            for (( i = 0; i < ${#path}; i++ )); do
                char="${path:i:1}"
                [[ "$char" == [\\*?[\ ] ]] && literal+="\\"
                literal+="$char"
            done
            keep_ignored+=(-e "/$literal")
        done
    fi

    if (( ahead_count > 0 )); then
        log "[aur-integration] Resetting $ahead_count unpushed commit(s) to $upstream_short in $aur_repo_path"
        if ! _aur_clone_git "$aur_repo_path" reset --hard "$reset_target" >>"$AURGEN_ERROR_LOG" 2>&1; then
            err "[aur-integration] Failed to reset $aur_repo_path to $upstream_short"
            return 1
        fi
    elif [[ -n "$git_status" ]]; then
        log "[aur-integration] Discarding uncommitted working tree changes in $aur_repo_path"
        if ! _aur_clone_git "$aur_repo_path" reset --hard "$reset_target" >>"$AURGEN_ERROR_LOG" 2>&1; then
            err "[aur-integration] Failed to reset working tree in $aur_repo_path"
            return 1
        fi
    fi

    if [[ -n "$git_status" ]]; then
        if ! _aur_clone_git "$aur_repo_path" clean -fd "${keep_ignored[@]}" >>"$AURGEN_ERROR_LOG" 2>&1; then
            err "[aur-integration] Failed to remove untracked files in $aur_repo_path"
            return 1
        fi
    fi

    log "[aur-integration] Rolled back local AUR clone state: $aur_repo_path"
    return 0
)
