#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Read-only AUR status inspection: AUR RPC, AUR web and GitHub release lookups, the
# AUR_ST_* deployment inspection, and the text, JSON and diff status reports. A leaf
# library sourced by lib/aur-integration.sh; it calls the clone helpers defined there
# at run time and never changes the AUR clone.

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

set -euo pipefail

# Empty output means unpublished; failure means the RPC could not be used.
aur_rpc_version() {
    local pkgname="$1"
    local body count version
    command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
    body=$(curl -fsS --max-time 10 "https://aur.archlinux.org/rpc/v5/info/${pkgname}" 2>/dev/null) || return 1
    count=$(jq -r '.resultcount' <<< "$body" 2>/dev/null) || return 1
    [[ "$count" =~ ^[0-9]+$ ]] || return 1
    [[ "$count" != 0 ]] || return 0
    version=$(jq -er '.results[0].Version | select(type == "string")' <<< "$body" 2>/dev/null) || return 1
    [[ "$version" =~ ^.+-[0-9]+(\.[0-9]+)?$ ]] || return 1
    printf '%s\n' "$version"
}

# Print the RPC Maintainer of a package: empty for JSON null (orphaned).
# Returns 2 when the package is not published, 1 when curl, jq or the RPC is
# unavailable or the reply carries no Maintainer field.
# Usage: aur_rpc_maintainer <pkgname>
aur_rpc_maintainer() {
    local pkgname="$1"
    local body count maintainer
    command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
    body=$(curl -fsS --max-time 10 "https://aur.archlinux.org/rpc/v5/info/${pkgname}" 2>/dev/null) || return 1
    count=$(jq -r '.resultcount' <<< "$body" 2>/dev/null) || return 1
    [[ "$count" =~ ^[0-9]+$ ]] || return 1
    [[ "$count" != 0 ]] || return 2
    # has(): a missing Maintainer is unknown; only JSON null is an orphan.
    maintainer=$(jq -er '.results[0] | if has("Maintainer") then (.Maintainer // "" | strings) else error("no maintainer") end' <<< "$body" 2>/dev/null) || return 1
    printf '%s\n' "$maintainer"
}

# Print the RPC Keywords of a package, one per line.
# Returns 2 when the package is not published, 1 when curl, jq or the RPC is
# unavailable or the reply carries no Keywords array.
# Usage: aur_rpc_keywords <pkgname>
aur_rpc_keywords() {
    local pkgname="$1"
    local body count keywords
    command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
    body=$(curl -fsS --max-time 10 "https://aur.archlinux.org/rpc/v5/info/${pkgname}" 2>/dev/null) || return 1
    count=$(jq -r '.resultcount' <<< "$body" 2>/dev/null) || return 1
    [[ "$count" =~ ^[0-9]+$ ]] || return 1
    [[ "$count" != 0 ]] || return 2
    keywords=$(jq -r '.results[0].Keywords | if type == "array" then .[] | strings else error("no keywords") end' <<< "$body" 2>/dev/null) || return 1
    [[ -z "$keywords" ]] || printf '%s\n' "$keywords"
}

# True when the RPC lists the package and its Keywords set differs from
# AUR_KEYWORDS. An unpublished package or an unavailable RPC is false.
# Usage: aur_keywords_differ <pkgname>
aur_keywords_differ() {
    local remote want have
    local -a words=()
    remote=$(aur_rpc_keywords "$1") || return 1
    read -ra words <<< "${AUR_KEYWORDS:-}"
    want=$(printf '%s\n' "${words[@]}" | LC_ALL=C sort -u)
    have=$(LC_ALL=C sort -u <<< "$remote")
    [[ "$want" != "$have" ]]
}

# Print the AUR RPC version line. A failed fetch must not fail the caller.
# A numeric OutOfDate and a JSON null Maintainer are noted on that line, and
# set AUR_ST_OUT_OF_DATE (the flag date, else empty) and AUR_ST_ORPHANED
# (yes, no, or empty when unknown) for --json.
# Usage: aur_web_version <pkgname> [just-pushed]
aur_web_version() {
    local pkgname="$1"
    local just_pushed="${2:-}"
    AUR_ST_OUT_OF_DATE=""
    AUR_ST_ORPHANED=""
    if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        return 0
    fi
    local web_body web_count web_ver web_note out_of_date flagged_on orphaned
    web_body=$(mktemp) || { echo "AUR web: unavailable"; return 0; }
    if curl -fsS --max-time 10 "https://aur.archlinux.org/rpc/v5/info/${pkgname}" >| "$web_body" 2>/dev/null; then
        web_count=$(jq -r '.resultcount' "$web_body" 2>/dev/null) || web_count=""
        if [[ "$web_count" == "0" ]]; then
            if [[ "$just_pushed" == "just-pushed" ]]; then
                echo "AUR web: not listed yet (the AUR index can lag a few minutes)"
            else
                echo "AUR web: not published"
            fi
        elif [[ "$web_count" =~ ^[0-9]+$ ]]; then
            web_ver=$(jq -r '.results[0].Version' "$web_body" 2>/dev/null) || web_ver=""
            if [[ -n "$web_ver" && "$web_ver" != "null" ]]; then
                web_note=""
                # || true: errtrace would otherwise turn a bad jq or date into a fatal exit.
                out_of_date=$(jq -r '.results[0].OutOfDate | select(type == "number")' "$web_body" 2>/dev/null || true)
                if [[ "$out_of_date" =~ ^[0-9]+$ ]]; then
                    # LC_ALL=C: a Turkish locale must not change the calendar date.
                    flagged_on=$(LC_ALL=C date -u -d "@$out_of_date" +%F 2>/dev/null || true)
                    if [[ -n "$flagged_on" ]]; then
                        web_note+=" (flagged out of date since ${flagged_on})"
                        AUR_ST_OUT_OF_DATE="$flagged_on"
                    fi
                fi
                # has(): a missing Maintainer is not an orphan; only JSON null is.
                orphaned=$(jq -r '.results[0] | if has("Maintainer") and (.Maintainer == null) then "yes" else "no" end' "$web_body" 2>/dev/null || true)
                if [[ "$orphaned" == "yes" ]]; then
                    web_note+=" (orphaned)"
                fi
                [[ "$orphaned" == yes || "$orphaned" == no ]] && AUR_ST_ORPHANED="$orphaned"
                echo "AUR web: ${web_ver}${web_note}"
            else
                echo "AUR web: unavailable"
            fi
        else
            echo "AUR web: unavailable"
        fi
    else
        echo "AUR web: unavailable"
    fi
    rm -f "$web_body"
}

# Fill AUR_ST_AUR_WEB in this shell: a $(...) capture would drop the
# AUR_ST_OUT_OF_DATE and AUR_ST_ORPHANED that aur_web_version sets.
_aur_st_fetch_web() {
    local web_out
    AUR_ST_AUR_WEB=""
    web_out=$(mktemp) || return 0
    aur_web_version "$1" >| "$web_out"
    AUR_ST_AUR_WEB="$(sed 's/^AUR web: //' "$web_out")"
    rm -f "$web_out"
}

# Probe GitHub release tarball and detached signature (.sig/.asc) via asset_exists.
# Never fails aur-status or alters exit codes: offline or failing probes yield "unknown".
_aur_st_fetch_github() {
    local pkgname="$1"
    AUR_ST_GH_RELEASE=""
    AUR_ST_GH_TAG=""
    AUR_ST_GH_TARBALL=""
    AUR_ST_GH_SIGNATURE=""

    local source_kind="${PKG_SOURCE:-release}"
    : "${source_kind:=release}"
    [[ "$source_kind" == "release" ]] || return 0

    [[ -n "${SRCINFO:-}" && -f "$SRCINFO" ]] || return 0
    # A -git package builds from the repository; it never has release assets.
    local pkgbase=""
    pkgbase=$(aur_srcinfo_field pkgbase "$SRCINFO" 2>/dev/null) || pkgbase=""
    if [[ "$pkgbase" == *-git ]] || grep -Eq '^[[:space:]]*source(_[A-Za-z0-9_]+)?[[:space:]]*=.*git\+' "$SRCINFO" 2>/dev/null; then
        return 0
    fi
    local pkgver=""
    pkgver=$(aur_srcinfo_field pkgver "$SRCINFO" 2>/dev/null) || pkgver=""
    [[ -n "$pkgver" ]] || return 0

    local proj_root="${PROJECT_ROOT:-}"
    if [[ -z "$proj_root" && -n "${SRCINFO:-}" ]]; then
        proj_root=$(git -C "$(dirname "$SRCINFO")" rev-parse --show-toplevel 2>/dev/null || true)
    fi
    if [[ -z "$proj_root" ]]; then
        proj_root=$(git rev-parse --show-toplevel 2>/dev/null || true)
    fi
    [[ -n "$proj_root" ]] || return 0

    local origin_url="" gh_owner="" gh_repo=""
    # The raw origin can carry a token; read it untraced and without userinfo.
    origin_url=$(_import_origin_url git -C "$proj_root" || true)
    origin_url="${origin_url%/}"
    if [[ "$origin_url" =~ github\.com[:/]([^/]+)/([^/]+)$ ]]; then
        gh_owner="${GH_USER:-${BASH_REMATCH[1]}}"
        gh_repo="${BASH_REMATCH[2]%.git}"
    fi
    [[ -n "$gh_owner" && -n "$gh_repo" ]] || return 0

    # aur mode writes the release tag into the source URL; probe that one.
    local tag="" src_tag=""
    src_tag=$(sed -n 's|.*/releases/download/\([^/]*\)/.*|\1|p' "$SRCINFO" 2>/dev/null | head -n 1)
    if [[ -n "$src_tag" ]]; then
        tag="$src_tag"
    elif git -C "$proj_root" show-ref --verify --quiet "refs/tags/${pkgver}" 2>/dev/null && \
        ! git -C "$proj_root" show-ref --verify --quiet "refs/tags/v${pkgver}" 2>/dev/null; then
        tag="${pkgver}"
    else
        tag="v${pkgver}"
    fi

    set_signature_ext
    local sig_ext="${SIGNATURE_EXT:-.sig}"
    if (( ${ascii_armor:-0} == 0 )); then
        if grep -Eq '^[[:space:]]*source(_[a-zA-Z0-9_]+)?[[:space:]]*=.*\.asc$' "$SRCINFO" 2>/dev/null; then
            sig_ext=".asc"
        elif grep -Eq '^[[:space:]]*source(_[a-zA-Z0-9_]+)?[[:space:]]*=.*\.sig$' "$SRCINFO" 2>/dev/null; then
            sig_ext=".sig"
        fi
    fi

    local src_tarball=""
    src_tarball=$(awk -v tag="$tag" '
        /^[[:space:]]*source(_[a-zA-Z0-9_]+)?[[:space:]]*=/ {
            val = $0
            sub(/^[^=]*=[[:space:]]*/, "", val)
            sub(/^[^:]*::/, "", val)
            needle = "/releases/download/" tag "/"
            pos = index(val, needle)
            if (pos > 0) {
                file = substr(val, pos + length(needle))
                if (file != "" && index(file, "/") == 0 && file !~ /\.(sig|asc)$/) {
                    print file
                    exit
                }
            }
        }
    ' "$SRCINFO" 2>/dev/null)
    local tarball="${src_tarball:-${PKGNAME:-$pkgname}-${pkgver}.tar.gz}"
    local tarball_url="https://github.com/${gh_owner}/${gh_repo}/releases/download/${tag}/${tarball}"
    local sig_name="${tarball}${sig_ext}"
    local sig_url="${tarball_url}${sig_ext}"

    local AURGEN_LOG="${AURGEN_LOG:-/dev/null}"
    local AURGEN_ERROR_LOG="${AURGEN_ERROR_LOG:-/dev/null}"
    local tarball_rc=0 sig_rc=0
    asset_exists "$tarball_url" "$tag" "$tarball" || tarball_rc=$?
    case "$tarball_rc" in
        0) AUR_ST_GH_TARBALL="present" ;;
        1) AUR_ST_GH_TARBALL="missing" ;;
        *) AUR_ST_GH_TARBALL="unknown" ;;
    esac
    asset_exists "$sig_url" "$tag" "$sig_name" || sig_rc=$?
    case "$sig_rc" in
        0) AUR_ST_GH_SIGNATURE="present" ;;
        1) AUR_ST_GH_SIGNATURE="missing" ;;
        *) AUR_ST_GH_SIGNATURE="unknown" ;;
    esac

    AUR_ST_GH_TAG="$tag"
    AUR_ST_GH_RELEASE="${tag} (tarball: ${AUR_ST_GH_TARBALL}, signature: ${AUR_ST_GH_SIGNATURE})"
}

_aur_same_file_and_mode() {
    cmp -s -- "$1" "$2" || return 1
    [[ ( -x "$1" && -x "$2" ) || ( ! -x "$1" && ! -x "$2" ) ]]
}

_aur_print_file_diff() {
    local label="$1" left="$2" right="$3"
    if ! _aur_safe_clone_artifact "$left"; then
        echo "Diff ($label): refusing to read symlink or non-regular file in AUR clone ($left)"
        return 0
    elif [[ ! -f "$left" && ! -f "$right" ]]; then
        echo "Diff ($label): missing in both AUR clone and generated artifacts"
        return 0
    elif [[ ! -f "$left" ]]; then
        echo "Diff ($label): missing in AUR clone ($left)"
        return 0
    elif [[ ! -f "$right" ]]; then
        echo "Diff ($label): missing generated artifact${right:+ ($right)}"
        return 0
    elif cmp -s -- "$left" "$right"; then
        if [[ -x "$left" && ! -x "$right" ]]; then
            echo "Diff ($label): mode differs (100755 -> 100644)"
        elif [[ ! -x "$left" && -x "$right" ]]; then
            echo "Diff ($label): mode differs (100644 -> 100755)"
        else
            echo "Diff ($label): identical"
        fi
        return 0
    fi
    diff -u -- "$left" "$right" || true
}

_aur_st_version() {
    local srcinfo="$1" epoch pkgver pkgrel
    [[ -f "$srcinfo" ]] || return 1
    pkgver=$(aur_srcinfo_field pkgver "$srcinfo") || return 1
    pkgrel=$(aur_srcinfo_field pkgrel "$srcinfo") || return 1
    epoch=$(aur_srcinfo_field epoch "$srcinfo") || epoch=""
    printf '%s\n' "${epoch:+${epoch}:}${pkgver}-${pkgrel}"
}

# _aur_recipe_hook_references prints one number per line; aurgen_read_records reads NUL records.
_aur_st_recipe_uses() {
    _aur_recipe_hook_references "$@" | tr '\n' '\0'
}

_aur_st_inspect_deployment() {
    local repo="$1" name src dest details="" changed=""
    local missing_hook=0 hook_difference="install scriptlet differs or is missing"
    local -a install_files=() extra_files=() pruned_files=()
    local -A extra_names=() pruned_names=()
    [[ -n "${PKGBUILD:-}" || -n "${SRCINFO:-}" ]] || return 0
    local pkgbuild_src="${PKGBUILD:-$(dirname -- "$SRCINFO")/PKGBUILD}"
    local srcinfo="${SRCINFO:-$(dirname -- "$pkgbuild_src")/.SRCINFO}"
    [[ -f "$pkgbuild_src" || -f "$srcinfo" || -L "$repo/PKGBUILD" || -e "$repo/PKGBUILD" \
        || -L "$repo/.SRCINFO" || -e "$repo/.SRCINFO" ]] || return 0

    AUR_ST_FILES=(PKGBUILD .SRCINFO)
    AUR_ST_SOURCES=([PKGBUILD]="$pkgbuild_src" [.SRCINFO]="$srcinfo")
    [[ -f "$srcinfo" ]] || srcinfo=""
    if _aur_install_sources "$srcinfo" "$pkgbuild_src" install_files AUR_ST_SOURCES allow-missing; then
        AUR_ST_FILES+=("${install_files[@]}")
        # Only the incoming metadata lists every scriptlet or source the clone must keep.
        if [[ -n "$srcinfo" ]]; then
            aurgen_read_records AUR_ST_STALE_FILES aur_stale_install_files "$repo" "${install_files[0]:-}" "$srcinfo" -z \
                || details="cannot determine stale install scriptlets"
            # prune_extra_files: deploy also deletes dropped extra files; listed names are kept.
            if aurgen_read_records pruned_files aur_pruned_extra_files "$repo" "$srcinfo" "${install_files[@]}" "${AUR_ST_STALE_FILES[@]}"; then
                for name in "${pruned_files[@]}"; do
                    pruned_names["$name"]=1
                done
                AUR_ST_STALE_FILES+=("${pruned_files[@]}")
            else
                details+="${details:+, }cannot determine dropped extra files"
            fi
        fi
    else
        details="cannot determine expected install scriptlets"
    fi
    # Deploy commits the configured extra files too; a missing one is reported per name below.
    if _aur_extra_sources extra_files AUR_ST_SOURCES allow-missing; then
        AUR_ST_FILES+=("${extra_files[@]}")
        for name in "${extra_files[@]}"; do
            extra_names["$name"]=1
        done
        _aur_keep_staged_files AUR_ST_STALE_FILES "${extra_files[@]}"
    else
        details+="${details:+, }cannot resolve aur_integration.extra_files"
    fi

    for name in "${AUR_ST_FILES[@]}"; do
        src="${AUR_ST_SOURCES[$name]}"
        dest="$repo/$name"
        if ! _aur_safe_clone_artifact "$dest"; then
            details+="${details:+, }symlink or non-regular file in AUR clone: $name"
            continue
        fi
        if [[ "$name" == .SRCINFO ]]; then
            AUR_ST_AUR_VER=$(_aur_st_version "$dest") || AUR_ST_AUR_VER=""
        fi
        if [[ -n "${extra_names[$name]:-}" ]]; then
            # A version bump does not imply an extra file change, so name it even then.
            [[ -f "$src" && -f "$dest" ]] && _aur_same_file_and_mode "$src" "$dest" && continue
            details+="${details:+, }extra file $(printf '%q' "$name") differs or is missing"
            continue
        fi
        if [[ -f "$src" && -f "$dest" ]]; then
            _aur_same_file_and_mode "$src" "$dest" && continue
            case "$name" in
                PKGBUILD) changed="PKGBUILD differs" ;;
                .SRCINFO) changed="${changed:-only metadata differs}" ;;
                *) changed="$hook_difference" ;;
            esac
        elif [[ "$name" != PKGBUILD && "$name" != .SRCINFO ]]; then
            missing_hook=1
        elif [[ ! -f "$src" ]]; then
            details+="${details:+, }missing generated $name"
        else
            details+="${details:+, }$name missing in AUR clone"
        fi
    done
    if (( missing_hook )); then
        details+="${details:+, }$hook_difference"
    fi
    # Deploy deletes what .SRCINFO omits. Promise that only when the current PKGBUILD cannot
    # name the hook either; otherwise .SRCINFO may predate an edit that uses it.
    local i
    local -a recipe_uses=() confirmed=()
    local -A unconfirmed=()
    if (( ${#AUR_ST_STALE_FILES[@]} )) && [[ -f "$pkgbuild_src" ]]; then
        if ! aurgen_read_records recipe_uses _aur_st_recipe_uses "$pkgbuild_src" "${AUR_ST_STALE_FILES[@]}"; then
            for i in "${!AUR_ST_STALE_FILES[@]}"; do
                recipe_uses+=("$((i + 1))")
            done
        fi
        for i in "${recipe_uses[@]}"; do
            unconfirmed["$i"]=1
        done
        # A matched tracked symlink keeps its whole chain once deploy regenerates .SRCINFO,
        # so every candidate the walk visits is unconfirmed too. Nothing is planned here:
        # the walk reads the index as it is.
        # shellcheck disable=SC2034 # Filled through _aur_tree_file's nameref; only the chain matters here.
        local blob status link
        local -a chain=()
        local -A stale_index=() _aur_planned=()
        for i in "${!AUR_ST_STALE_FILES[@]}"; do
            stale_index["${AUR_ST_STALE_FILES[i]}"]=$((i + 1))
        done
        for i in "${recipe_uses[@]}"; do
            [[ -n "${AUR_ST_STALE_FILES[i - 1]+set}" ]] || continue
            chain=()
            status=0
            _aur_tree_file "$repo" :0 "${AUR_ST_STALE_FILES[i - 1]}" blob chain || status=$?
            if (( status == 2 )); then
                # The clone cannot be read, so no deletion can be promised.
                for link in "${stale_index[@]}"; do
                    unconfirmed["$link"]=1
                done
                break
            fi
            for link in "${chain[@]}"; do
                [[ -z "${stale_index[$link]:-}" ]] || unconfirmed["${stale_index[$link]}"]=1
            done
        done
    fi
    for i in "${!AUR_ST_STALE_FILES[@]}"; do
        name="$(printf '%q' "${AUR_ST_STALE_FILES[i]}")"
        if [[ -n "${pruned_names[${AUR_ST_STALE_FILES[i]}]:-}" ]]; then
            if [[ -n "${unconfirmed[$((i + 1))]:-}" ]]; then
                details+="${details:+, }dropped extra file $name is not in .SRCINFO, but PKGBUILD may use it; regenerate .SRCINFO to see whether deploy deletes it"
            else
                details+="${details:+, }dropped extra file $name will be deleted"
            fi
        elif [[ -n "${unconfirmed[$((i + 1))]:-}" ]]; then
            details+="${details:+, }install scriptlet $name is not in .SRCINFO, but PKGBUILD may use it; regenerate .SRCINFO to see whether deploy deletes it"
        else
            details+="${details:+, }stale install scriptlet $name will be deleted"
        fi
        if [[ -n "${unconfirmed[$((i + 1))]:-}" ]]; then
            AUR_ST_UNCONFIRMED_FILES+=("${AUR_ST_STALE_FILES[i]}")
        else
            confirmed+=("${AUR_ST_STALE_FILES[i]}")
        fi
    done
    # --diff promises deletion only for what the verdict promises; the rest stay listed as
    # candidates that a regenerated .SRCINFO may keep or delete.
    AUR_ST_STALE_FILES=("${confirmed[@]}")

    AUR_ST_GEN_VER=$(_aur_st_version "$srcinfo") || AUR_ST_GEN_VER=""
    if [[ -n "$details" ]]; then
        AUR_ST_VERDICT="deploy pending; $details"
    elif [[ -n "$AUR_ST_GEN_VER" && -n "$AUR_ST_AUR_VER" && "$AUR_ST_GEN_VER" != "$AUR_ST_AUR_VER" ]]; then
        AUR_ST_VERDICT="deploy pending"
    elif [[ -n "$changed" ]]; then
        AUR_ST_VERDICT="deploy pending; $changed"
    else
        if [[ -n "$AUR_ST_GEN_VER" && -n "$AUR_ST_AUR_VER" ]]; then
            AUR_ST_VERDICT="up to date"
        fi
        return 0
    fi
    AUR_ST_RC=3
}

# Print why git cannot read the existing clone at <path> (ownership or permissions).
# Fails when the entry is a confirmed non-clone: a file, or a directory without a usable .git.
_aur_st_clone_access_problem() {
    local path="$1" git_err
    [[ -d "$path" ]] || return 1
    if [[ ! -r "$path" || ! -x "$path" ]]; then
        printf '%s' "permission denied on $path"
        return 0
    fi
    [[ -e "$path/.git" ]] || return 1
    if [[ ! -r "$path/.git" || ( -d "$path/.git" && ! -x "$path/.git" ) ]]; then
        printf '%s' "permission denied on $path/.git"
        return 0
    fi
    git_err=$(LC_ALL=C _aur_clone_git "$path" rev-parse --git-dir 2>&1 >/dev/null) && return 1
    case "$git_err" in
        *"dubious ownership"*)
            printf '%s' "git refuses a clone owned by another user; add it to safe.directory"
            return 0 ;;
        *"ermission denied"*)
            printf '%s' "permission denied inside $path/.git"
            return 0 ;;
    esac
    return 1
}

_aur_st_https_push_url() {
    local url=""
    url="$(aur_https_push_url "$1")" || return 1
    _aur_display_push_url "$url"
}

_aur_inspect_status() {
    local pkgname="$1"
    local aur_repo_path="$AUR_REPO_DIR/$pkgname"
    AUR_ST_REPO_EXISTS=0
    AUR_ST_REPO_ACCESS=""
    AUR_ST_REPO_PATH="$aur_repo_path"
    AUR_ST_GIT_STATUS=""
    AUR_ST_REMOTE_STATUS=""
    AUR_ST_AHEAD_COUNT=""
    AUR_ST_UPSTREAM_AHEAD_COUNT=""
    AUR_ST_BEHIND_COUNT=""
    AUR_ST_AUR_VER=""
    AUR_ST_GEN_VER=""
    AUR_ST_VERDICT=""
    AUR_ST_RELEASE_PENDING=""
    AUR_ST_FILES=()
    declare -gA AUR_ST_SOURCES=()
    AUR_ST_STALE_FILES=()
    AUR_ST_UNCONFIRMED_FILES=()
    AUR_ST_AUR_WEB=""
    AUR_ST_OUT_OF_DATE=""
    AUR_ST_ORPHANED=""
    AUR_ST_GH_RELEASE=""
    AUR_ST_GH_TAG=""
    AUR_ST_GH_TARBALL=""
    AUR_ST_GH_SIGNATURE=""
    AUR_ST_INDEX_LOCK=""
    AUR_ST_GIT_OPERATION=""
    AUR_ST_HTTPS_PUSH_URL=""
    AUR_ST_RC=0

    # A symlink or a non-clone entry is a target that aur-deploy and aur-push refuse, not a
    # missing clone: return 2 so callers do not report "does not exist" with nothing pending.
    if ! _aur_validate_clone_target "$pkgname"; then
        AUR_ST_RC=2
        return 2
    fi
    if ! check_aur_repo_exists "$pkgname"; then
        if [[ -e "$aur_repo_path" || -L "$aur_repo_path" ]]; then
            # A clone git cannot read (another owner, no permission) still gets the remote report.
            AUR_ST_REPO_ACCESS=$(_aur_st_clone_access_problem "$aur_repo_path") || AUR_ST_REPO_ACCESS=""
            if [[ -z "$AUR_ST_REPO_ACCESS" ]]; then
                err "[aur-status] A non-clone entry blocks the AUR clone location at $aur_repo_path; move or remove it, or run '$(aurgen_next_cmd) aur-init' to reinitialize"
                AUR_ST_RC=2
                return 2
            fi
        fi
        AUR_ST_RC=1
        _aur_st_fetch_web "$pkgname"
        _aur_st_fetch_github "$pkgname"
        return 1
    fi

    AUR_ST_REPO_EXISTS=1
    # aur-deploy and aur-push refuse both; they do not change the exit code here.
    AUR_ST_INDEX_LOCK="$(aur_index_lock "$aur_repo_path")" || AUR_ST_INDEX_LOCK=""
    AUR_ST_GIT_OPERATION="$(aur_clone_operation "$aur_repo_path")" || AUR_ST_GIT_OPERATION=""
    AUR_ST_HTTPS_PUSH_URL="$(_aur_untraced _aur_st_https_push_url "$aur_repo_path")" || AUR_ST_HTTPS_PUSH_URL=""
    AUR_ST_GIT_STATUS=$(_aur_clone_git "$aur_repo_path" status --porcelain 2>/dev/null || echo "error")
    AUR_ST_REMOTE_STATUS=$(_aur_clone_git "$aur_repo_path" status --porcelain --branch 2>/dev/null | grep '^##' || echo "error")

    _aur_st_inspect_deployment "$aur_repo_path"
    if [[ -f "${SRCINFO:-}" ]]; then
        local gen_pkgver
        gen_pkgver=$(aur_srcinfo_field pkgver "$SRCINFO") || gen_pkgver=""
        if [[ -n "$gen_pkgver" ]]; then
            local pkgbase=""
            pkgbase=$(aur_srcinfo_field pkgbase "$SRCINFO" 2>/dev/null) || pkgbase=""
            # A signed-tag source is git+ too, but it packages a version tag; only -git is skipped.
            if [[ "$pkgbase" != *-git ]]; then
                local proj_root="${PROJECT_ROOT:-}"
                if [[ -z "$proj_root" ]]; then
                    proj_root=$(git -C "$(dirname "$SRCINFO")" rev-parse --show-toplevel 2>/dev/null || true)
                fi
                if [[ -n "$proj_root" ]] && command -v vercmp >/dev/null 2>&1; then
                    if ! declare -F detect_project_version >/dev/null 2>&1; then
                        # shellcheck source=project-metadata.sh
                        # shellcheck disable=SC1091
                        . "$LIB_INSTALL_DIR/project-metadata.sh"
                    fi
                    local ver_src="" tag_ver=""
                    IFS=$'\t' read -r ver_src tag_ver < <(detect_project_version "$proj_root")
                    # A tagless project takes pkgver from VERSION, so a bumped VERSION is unpackaged too.
                    if [[ ( "$ver_src" == "tag" || "$ver_src" == "version-file" ) && -n "$tag_ver" ]] && aurgen_pkgver_newer "$tag_ver" "$gen_pkgver"; then
                        AUR_ST_RELEASE_PENDING="$tag_ver"
                        AUR_ST_RC=3
                    fi
                fi
            fi
        fi
    fi

    # Commits that are not on origin's master still need a push. Same rule as aur-push, which
    # publishes origin/master..HEAD whatever the branch tracks. Without a fetched origin/master,
    # count against @{u}; a first commit to an empty AUR repo has neither.
    local ahead_count=""
    if ahead_count=$(aur_publish_ahead_count "$aur_repo_path") \
        || ahead_count=$(aur_ahead_count "$aur_repo_path"); then
        AUR_ST_AHEAD_COUNT="$ahead_count"
        if [[ "$ahead_count" =~ ^[0-9]+$ ]] && (( ahead_count > 0 )); then
            AUR_ST_RC=3
        fi
    elif _aur_clone_git "$aur_repo_path" remote get-url origin >/dev/null 2>&1 \
        && _aur_clone_git "$aur_repo_path" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
        AUR_ST_RC=3
    fi

    local behind_count=""
    if behind_count=$(aur_behind_count "$aur_repo_path"); then
        AUR_ST_BEHIND_COUNT="$behind_count"
    fi
    # Divergence compares both directions against the same ref the behind count used.
    AUR_ST_UPSTREAM_AHEAD_COUNT="$(aur_ahead_count "$aur_repo_path")" || AUR_ST_UPSTREAM_AHEAD_COUNT=""

    _aur_st_fetch_web "$pkgname"
    _aur_st_fetch_github "$pkgname"
    return "$AUR_ST_RC"
}

_aur_print_status_json() {
    local pkgname="$1"
    local include_config="${2:-0}"
    local pending="false" repo_exists="false" git_clean="null"
    (( AUR_ST_RC == 3 )) && pending="true"
    (( AUR_ST_REPO_EXISTS == 1 )) && repo_exists="true"

    local modified_json="[]"
    if (( AUR_ST_REPO_EXISTS == 1 )); then
        if [[ "$AUR_ST_GIT_STATUS" == "error" ]]; then
            git_clean="null"
        elif [[ -z "$AUR_ST_GIT_STATUS" ]]; then
            git_clean="true"
        else
            git_clean="false"
            local line items=""
            while IFS= read -r line; do
                [[ -n "$line" ]] || continue
                items+="${items:+, }\"$(_aurgen_json_escape "$line")\""
            done <<< "$AUR_ST_GIT_STATUS"
            modified_json="[$items]"
        fi
    fi

    local remote_json="null" ahead_json="null" behind_json="null" aur_ver_json="null" gen_ver_json="null" verdict_json="null" release_pending_json="null" aur_web_json="null"
    if [[ -n "$AUR_ST_REMOTE_STATUS" && "$AUR_ST_REMOTE_STATUS" != "error" ]]; then
        remote_json="\"$(_aurgen_json_escape "$AUR_ST_REMOTE_STATUS")\""
    fi
    if [[ "$AUR_ST_AHEAD_COUNT" =~ ^[0-9]+$ ]]; then
        ahead_json="$AUR_ST_AHEAD_COUNT"
    fi
    if [[ "$AUR_ST_BEHIND_COUNT" =~ ^[0-9]+$ ]]; then
        behind_json="$AUR_ST_BEHIND_COUNT"
    fi
    [[ -n "$AUR_ST_AUR_VER" ]] && aur_ver_json="\"$(_aurgen_json_escape "$AUR_ST_AUR_VER")\""
    [[ -n "$AUR_ST_GEN_VER" ]] && gen_ver_json="\"$(_aurgen_json_escape "$AUR_ST_GEN_VER")\""
    [[ -n "$AUR_ST_VERDICT" ]] && verdict_json="\"$(_aurgen_json_escape "$AUR_ST_VERDICT")\""
    [[ -n "${AUR_ST_RELEASE_PENDING:-}" ]] && release_pending_json="\"$(_aurgen_json_escape "$AUR_ST_RELEASE_PENDING")\""
    [[ -n "$AUR_ST_AUR_WEB" ]] && aur_web_json="\"$(_aurgen_json_escape "$AUR_ST_AUR_WEB")\""
    local out_of_date_json="null" orphaned_json="null" github_release_json="null"
    [[ "${AUR_ST_OUT_OF_DATE:-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && out_of_date_json="\"$AUR_ST_OUT_OF_DATE\""
    [[ "${AUR_ST_ORPHANED:-}" == yes ]] && orphaned_json="true"
    [[ "${AUR_ST_ORPHANED:-}" == no ]] && orphaned_json="false"
    if [[ -n "${AUR_ST_GH_TAG:-}" ]]; then
        github_release_json=$(printf '{"tag": "%s", "tarball": "%s", "signature": "%s"}' \
            "$(_aurgen_json_escape "$AUR_ST_GH_TAG")" \
            "$(_aurgen_json_escape "$AUR_ST_GH_TARBALL")" \
            "$(_aurgen_json_escape "$AUR_ST_GH_SIGNATURE")")
    fi

    printf '{'
    printf '"package": "%s", ' "$(_aurgen_json_escape "$pkgname")"
    printf '"repo_exists": %s, ' "$repo_exists"
    printf '"repo_path": "%s", ' "$(_aurgen_json_escape "$AUR_ST_REPO_PATH")"
    printf '"repo_access_error": %s, ' "$(_aurgen_json_nullable_string "${AUR_ST_REPO_ACCESS:-}")"
    printf '"git_clean": %s, ' "$git_clean"
    printf '"modified_files": %s, ' "$modified_json"
    printf '"remote_status": %s, ' "$remote_json"
    printf '"ahead_count": %s, ' "$ahead_json"
    printf '"behind_count": %s, ' "$behind_json"
    printf '"aur_version": %s, ' "$aur_ver_json"
    printf '"generated_version": %s, ' "$gen_ver_json"
    printf '"verdict": %s, ' "$verdict_json"
    printf '"release_pending": %s, ' "$release_pending_json"
    printf '"index_lock": %s, ' "$(_aurgen_json_nullable_string "${AUR_ST_INDEX_LOCK:-}")"
    printf '"git_operation": %s, ' "$(_aurgen_json_nullable_string "${AUR_ST_GIT_OPERATION:-}")"
    printf '"https_push_url": %s, ' "$(_aurgen_json_nullable_string "${AUR_ST_HTTPS_PUSH_URL:-}")"
    printf '"pending": %s, ' "$pending"
    printf '"aur_web": %s, ' "$aur_web_json"
    printf '"aur_out_of_date": %s, ' "$out_of_date_json"
    printf '"aur_orphaned": %s, ' "$orphaned_json"
    printf '"github_release": %s' "$github_release_json"
    if (( include_config )); then
        local auto_push="false" validate_push="false" prune_extra="false"
        [[ "${AUR_AUTO_PUSH:-}" == "true" ]] && auto_push="true"
        [[ "${AUR_VALIDATE_BEFORE_PUSH:-}" == "true" ]] && validate_push="true"
        [[ "${AUR_PRUNE_EXTRA_FILES:-}" == "true" ]] && prune_extra="true"
        printf ', "aur_integration": {'
        printf '"aur_repo_dir": "%s", ' "$(_aurgen_json_escape "${AUR_REPO_DIR:-}")"
        printf '"auto_push": %s, ' "$auto_push"
        printf '"validate_before_push": %s, ' "$validate_push"
        printf '"prune_extra_files": %s, ' "$prune_extra"
        printf '"git_user_name": "%s", ' "$(_aurgen_json_escape "${AUR_GIT_USER_NAME:-}")"
        printf '"git_user_email": "%s", ' "$(_aurgen_json_escape "${AUR_GIT_USER_EMAIL:-}")"
        printf '"ssh_key": "%s"' "$(_aurgen_json_escape "${AUR_SSH_KEY:-}")"
        printf '}'
    fi
    printf '}\n'
}

# Get AUR repository status.
# Returns 1 when the clone is missing, 2 when its location is refused (symlink or non-clone
# entry), 3 when a deploy or push is pending, and 0 otherwise.
# Usage: get_aur_status <pkgname>
get_aur_status() {
    local pkgname="$1"
    local status=0
    _aur_inspect_status "$pkgname" || status=$?
    (( status == 2 )) && return 2

    if (( ${AURGEN_JSON:-0} )); then
        _aur_print_status_json "$pkgname" 0
        return "$status"
    fi

    echo "=== AUR Repository Status: $pkgname ==="
    if (( AUR_ST_REPO_EXISTS == 0 )); then
        if [[ -n "${AUR_ST_REPO_ACCESS:-}" ]]; then
            echo "Status: Repository is not accessible ($AUR_ST_REPO_ACCESS)"
        else
            echo "Status: Repository does not exist"
        fi
        echo "Path: $AUR_ST_REPO_PATH"
        if [[ -n "$AUR_ST_AUR_WEB" ]]; then
            echo "AUR web: $AUR_ST_AUR_WEB"
        fi
        if [[ -n "$AUR_ST_GH_RELEASE" ]]; then
            echo "GitHub release: $AUR_ST_GH_RELEASE"
        fi
        return 1
    fi

    echo "Status: Repository exists"
    echo "Path: $AUR_ST_REPO_PATH"

    if [[ "$AUR_ST_GIT_STATUS" == "error" ]]; then
        echo "Git Status: Error accessing repository"
    elif [[ -z "$AUR_ST_GIT_STATUS" ]]; then
        echo "Git Status: Clean working directory"
    else
        echo "Git Status: Modified files:"
        printf '%s\n' "$AUR_ST_GIT_STATUS" | sed 's/^/  /'
    fi

    if [[ "$AUR_ST_REMOTE_STATUS" != "error" ]]; then
        echo "Remote Status: $AUR_ST_REMOTE_STATUS"
    fi
    if [[ "$AUR_ST_BEHIND_COUNT" =~ ^[0-9]+$ ]] && (( AUR_ST_BEHIND_COUNT > 0 )); then
        if [[ "$AUR_ST_UPSTREAM_AHEAD_COUNT" =~ ^[1-9][0-9]*$ ]]; then
            echo "Behind: ${AUR_ST_BEHIND_COUNT} commit(s) behind upstream and ${AUR_ST_UPSTREAM_AHEAD_COUNT} unpushed: the clone has diverged; run $(aurgen_next_cmd) aur-deploy --rollback$(_aur_sibling_package_option "$pkgname"), then git -C $(printf '%q' "$AUR_ST_REPO_PATH") pull --ff-only"
        else
            echo "Behind: ${AUR_ST_BEHIND_COUNT} commit(s) behind upstream; run git -C $(printf '%q' "$AUR_ST_REPO_PATH") pull --ff-only"
        fi
    fi

    if [[ -n "$AUR_ST_VERDICT" ]]; then
        if [[ -n "$AUR_ST_AUR_VER" || -n "$AUR_ST_GEN_VER" ]]; then
            echo "Version: AUR ${AUR_ST_AUR_VER:-unknown}, generated ${AUR_ST_GEN_VER:-unknown} (${AUR_ST_VERDICT})"
        else
            echo "Deployment: $AUR_ST_VERDICT"
        fi
    fi

    if [[ -n "${AUR_ST_INDEX_LOCK:-}" ]]; then
        echo "Index lock: $AUR_ST_INDEX_LOCK is left over from an interrupted git command; if no git process is running there, remove it (aur-deploy and aur-push refuse until then)"
    fi
    if [[ -n "${AUR_ST_GIT_OPERATION:-}" ]]; then
        echo "Operation: $AUR_ST_GIT_OPERATION in progress; $(aur_clone_operation_hint "$AUR_ST_REPO_PATH" "$AUR_ST_GIT_OPERATION")"
    fi
    if [[ -n "${AUR_ST_HTTPS_PUSH_URL:-}" ]]; then
        echo "Push URL: $AUR_ST_HTTPS_PUSH_URL does not accept pushes; run: git -C $(printf '%q' "$AUR_ST_REPO_PATH") remote set-url --push origin ssh://aur@aur.archlinux.org/$(basename "$AUR_ST_REPO_PATH").git"
    fi

    if [[ -n "${AUR_ST_RELEASE_PENDING:-}" ]]; then
        echo "Release: ${AUR_ST_RELEASE_PENDING} is not packaged yet; run $(aurgen_next_cmd) aur"
    fi

    if [[ -n "$AUR_ST_AUR_WEB" ]]; then
        echo "AUR web: $AUR_ST_AUR_WEB"
    fi

    if [[ -n "$AUR_ST_GH_RELEASE" ]]; then
        echo "GitHub release: $AUR_ST_GH_RELEASE"
    fi

    if (( ${AURGEN_STATUS_DIFF:-0} )); then
        echo ""
        echo "=== AUR Clone Diff ==="
        local name
        for name in "${AUR_ST_FILES[@]}"; do
            _aur_print_file_diff "$name" "$AUR_ST_REPO_PATH/$name" "${AUR_ST_SOURCES[$name]}"
        done
        for name in "${AUR_ST_STALE_FILES[@]}"; do
            printf 'Diff (%q): pending deletion from AUR clone\n' "$name"
        done
        for name in "${AUR_ST_UNCONFIRMED_FILES[@]}"; do
            printf 'Diff (%q): not in .SRCINFO, but PKGBUILD may use it; regenerate .SRCINFO to see whether deploy deletes it\n' "$name"
        done
        if [[ -n "$AUR_ST_GIT_STATUS" && "$AUR_ST_GIT_STATUS" != "error" ]]; then
            _aur_clone_git "$AUR_ST_REPO_PATH" diff || true
        fi
    fi

    return "$status"
}
