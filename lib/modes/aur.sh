#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen aur mode-specific logic

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

init_error_trap

# Archive creation and source selection live in a leaf library.
_aur_archive_dir="${LIB_INSTALL_DIR:-}"
if [[ -z "$_aur_archive_dir" || ! -f "$_aur_archive_dir/aur-archive.sh" ]]; then
    _aur_archive_dir="$(dirname -- "$(dirname -- "${BASH_SOURCE[0]}")")"
fi
# shellcheck source=../aur-archive.sh
# shellcheck disable=SC1091
. "$_aur_archive_dir/aur-archive.sh" || return 1
unset _aur_archive_dir

# Static PKGBUILD and check() verification lives in a leaf library.
_aur_recipe_verify_dir="${LIB_INSTALL_DIR:-}"
if [[ -z "$_aur_recipe_verify_dir" || ! -f "$_aur_recipe_verify_dir/aur-recipe-verify.sh" ]]; then
    _aur_recipe_verify_dir="$(dirname -- "$(dirname -- "${BASH_SOURCE[0]}")")"
fi
# shellcheck source=../aur-recipe-verify.sh
# shellcheck disable=SC1091
. "$_aur_recipe_verify_dir/aur-recipe-verify.sh" || return 1
unset _aur_recipe_verify_dir

# Same epoch and pkgver keep the published pkgrel and add one. A new epoch or pkgver starts at 1.
# Usage: aur_next_pkgrel <old_pkgver> <old_pkgrel> <new_pkgver> [old_epoch] [new_epoch]
aur_next_pkgrel() {
    local old_pkgver="$1"
    local old_pkgrel="$2"
    local new_pkgver="$3"
    local old_epoch="${4:-0}"
    local new_epoch="${5:-0}"
    [[ -n "$old_epoch" ]] || old_epoch=0
    [[ -n "$new_epoch" ]] || new_epoch=0
    # pkgrel may be N or N.M (makepkg minor release). Only the matched integer reaches
    # arithmetic, so no PKGBUILD text is ever evaluated.
    if [[ -n "$old_pkgver" && "$old_epoch" == "$new_epoch" && "$old_pkgver" == "$new_pkgver" && "$old_pkgrel" =~ ^([0-9]+)(\.[0-9]+)?$ ]]; then
        printf '%s\n' "$((10#${BASH_REMATCH[1]} + 1))"
    else
        printf '%s\n' 1
    fi
}

# Read the first top-level epoch= value of a PKGBUILD; prints nothing when absent.
_aur_pkgbuild_epoch() {
    local line
    line=$(awk '/^[[:space:]]*epoch[[:space:]]*=/ { line=$0; sub(/^[^=]*=/, "", line); print line; exit }' "$1") || return 1
    [[ -n "$line" ]] || return 0
    _pkgbuild_trim_ws "$(_pkgbuild_unquote_pair "$(_pkgbuild_strip_comment "$line")")"
}

# makepkg's pkgrel: N or N.M. Anything else could run as code once a PKGBUILD holding it is sourced.
# Usage: _aur_pkgrel_valid <pkgrel>
_aur_pkgrel_valid() {
    local LC_ALL=C
    [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]
}

# Refuse a published version that is not plain text: a co-maintainer writes it, and its pkgrel goes
# into a PKGBUILD that makepkg sources, dry runs included. An empty field is a missing one and
# passes. %q in the C locale keeps the value's control characters off the terminal.
# Usage: _aur_check_published_version <source> <pkgver> <pkgrel> [epoch]
_aur_check_published_version() {
    local LC_ALL=C quoted
    # Characters makepkg allows in a pkgver, without the shell's metacharacters.
    local pkgver_re='^[A-Za-z0-9._+~^@%,=]+$'
    if [[ -n "$2" && ! "$2" =~ $pkgver_re ]]; then
        printf -v quoted '%q' "$2"
        err "[aur] Refusing the published pkgver $quoted from $1: it holds a character a pkgver cannot have; review and correct it there first"
        return 1
    fi
    if [[ -n "$3" ]] && ! _aur_pkgrel_valid "$3"; then
        printf -v quoted '%q' "$3"
        err "[aur] Refusing the published pkgrel $quoted from $1: a pkgrel is a number such as 2 or 2.1; review and correct it there first"
        return 1
    fi
    if [[ -n "${4:-}" && ! "$4" =~ ^[0-9]+$ ]]; then
        printf -v quoted '%q' "$4"
        err "[aur] Refusing the published epoch $quoted from $1: an epoch is a whole number; review and correct it there first"
        return 1
    fi
}

# Set the first pkgrel= line of <pkgbuild> to <pkgrel>, which must be N or N.M.
# Usage: aur_set_pkgrel <pkgbuild> <pkgrel>
aur_set_pkgrel() {
    if ! _aur_pkgrel_valid "$2"; then
        err "[aur] Refusing to write a pkgrel that is not a number to $1"
        return 1
    fi
    awk -v new_pkgrel="$2" 'BEGIN{done=0} /^[[:space:]]*pkgrel[[:space:]]*=/ && !done {print "pkgrel=" new_pkgrel; done=1; next} {print}' "$1" >| "$1.tmp" &&
        mv "$1.tmp" "$1"
}

# The pkgver, pkgrel, and optional epoch an AUR clone publishes, read from its .SRCINFO into
# <pkgver-var>, <pkgrel-var>, and [epoch-var] (empty when the field is missing). Sets nothing and
# returns 1 without that .SRCINFO, or 2, after an error, when _aur_check_published_version refuses
# what it holds.
# Usage: aur_clone_published_version <clone> <pkgver-var> <pkgrel-var> [epoch-var]
aur_clone_published_version() {
    local _acpv_srcinfo="$1/.SRCINFO" _acpv_pkgver _acpv_pkgrel _acpv_epoch=""
    [[ -f "$_acpv_srcinfo" ]] || return 1
    _acpv_pkgver=$(aur_srcinfo_field pkgver "$_acpv_srcinfo") || _acpv_pkgver=""
    _acpv_pkgrel=$(aur_srcinfo_field pkgrel "$_acpv_srcinfo") || _acpv_pkgrel=""
    _acpv_epoch=$(aur_srcinfo_field epoch "$_acpv_srcinfo") || _acpv_epoch=""
    _aur_check_published_version "$_acpv_srcinfo" "$_acpv_pkgver" "$_acpv_pkgrel" "$_acpv_epoch" || return 2
    printf -v "$2" '%s' "$_acpv_pkgver"
    printf -v "$3" '%s' "$_acpv_pkgrel"
    [[ -z "${4:-}" ]] || printf -v "$4" '%s' "$_acpv_epoch"
}

# Hash by content so rotating PKGBUILD to PKGBUILD.prev preserves its digest.
_aur_install_hashes() {
    sha256sum < "$1" && sha256sum < "$2"
}

# 0 when the published PKGBUILD exists and the candidate, with its first pkgrel=
# line set to pkgrel=<old_pkgrel>, is byte-identical to it (dropping
# checksum-array and validpgpkeys lines on a dry run), and any install=
# file matches the saved local hashes or the copy in the AUR clone. Otherwise 1.
aur_pkgbuild_unchanged() {
    local candidate="$1"
    local published="$2"
    local old_pkgrel="$3"
    local install_baseline="${4:-}"
    local install_file="" install_src="" published_install=""
    [[ -f "$candidate" && -f "$published" ]] || return 1
    # shellcheck disable=SC2154 # dry_run is set by the caller; default to 0 if unset
    : "${dry_run:=0}"
    if (( dry_run == 1 )); then
        cmp -s \
            <(LC_ALL=C awk -v sq="'" "$_AWK_PKGBUILD_UNQUOTED"'
                BEGIN { in_skip = 0 }
                in_skip { if (unquoted($0) ~ /\)[[:space:]]*$/) in_skip = 0; next }
                /^[[:space:]]*(validpgpkeys|[a-zA-Z0-9_]+sums(_[a-zA-Z0-9_]+)?)[[:space:]]*=/ {
                    u = unquoted($0)
                    if (u ~ /=[[:space:]]*\(/ && u !~ /\)[[:space:]]*$/) in_skip = 1
                    next
                }
                { print }
            ' "$published") \
            <(LC_ALL=C awk -v new_pkgrel="$old_pkgrel" -v sq="'" "$_AWK_PKGBUILD_UNQUOTED"'
                BEGIN { done = 0; in_skip = 0 }
                in_skip { if (unquoted($0) ~ /\)[[:space:]]*$/) in_skip = 0; next }
                /^[[:space:]]*(validpgpkeys|[a-zA-Z0-9_]+sums(_[a-zA-Z0-9_]+)?)[[:space:]]*=/ {
                    u = unquoted($0)
                    if (u ~ /=[[:space:]]*\(/ && u !~ /\)[[:space:]]*$/) in_skip = 1
                    next
                }
                /^[[:space:]]*pkgrel[[:space:]]*=/ && !done {
                    print "pkgrel=" new_pkgrel
                    done = 1
                    next
                }
                { print }
            ' "$candidate") || return 1
    else
        cmp -s "$published" <(LC_ALL=C awk -v new_pkgrel="$old_pkgrel" 'BEGIN{done=0} /^[[:space:]]*pkgrel[[:space:]]*=/ && !done {print "pkgrel=" new_pkgrel; done=1; next} {print}' "$candidate") || return 1
    fi
    install_file=$(pkgbuild_install_file "$candidate") || return 1
    [[ -n "$install_file" ]] || return 0
    # Same lookup as deploy_to_aur: beside the candidate PKGBUILD, else $AUR_DIR.
    install_src="$(dirname "$candidate")/$install_file"
    if [[ ! -f "$install_src" ]]; then
        # shellcheck disable=SC2154 # AUR_DIR is set by the caller
        install_src="$AUR_DIR/$install_file"
    fi
    [[ -f "$install_src" ]] || return 1
    if [[ -n "$install_baseline" ]]; then
        local hashes
        [[ -f "$install_baseline" ]] || return 1
        hashes=$(_aur_install_hashes "$published" "$install_src") || return 1
        [[ "$hashes" == "$(<"$install_baseline")" ]]
    else
        published_install="$(dirname "$published")/$install_file"
        [[ -f "$published_install" && ! "$published_install" -ef "$install_src" ]] || return 1
        cmp -s "$published_install" "$install_src"
    fi
}

# Record the finished recipe and hook together under the output lock.
aur_save_install_baseline() {
    local dir="$1" install_file hashes baseline="$1/.aurgen-install.sha256"
    install_file=$(pkgbuild_install_file "$dir/PKGBUILD") || return 1
    if [[ -z "$install_file" || ! -f "$dir/$install_file" ]]; then
        rm -f -- "$baseline"
        return
    fi
    hashes=$(_aur_install_hashes "$dir/PKGBUILD" "$dir/$install_file") || return 1
    aurgen_write_artifact "$baseline" tee <<< "$hashes" >/dev/null
}

# Check login before any create or upload so that failure names gh auth login.
aur_require_gh_auth() {
    if ! gh auth status --hostname github.com &>/dev/null; then
        err "[aur] gh is not logged in to github.com; run: gh auth login --hostname github.com"
        exit 1
    fi
}

_aur_create_release() {
    local repo="$1" archive="$2" signature="$3"
    local -a target_opt=()
    local target_commit="${RELEASE_COMMIT:-}"
    if [[ -z "$target_commit" && -n "${PROJECT_ROOT:-}" ]]; then
        target_commit="$(git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/${RELEASE_TAG}^{commit}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}")" || target_commit=""
    fi
    if [[ -n "$target_commit" ]]; then
        target_opt=(--target "$target_commit")
    fi
    # An explicit notes file wins, then the CHANGELOG.md section for this version.
    local -a notes_opt=(--generate-notes)
    local changelog_notes="" changelog_file=""
    if [[ -n "${AURGEN_RELEASE_NOTES_FILE:-}" ]]; then
        notes_opt=(--notes-file "$AURGEN_RELEASE_NOTES_FILE")
    else
        changelog_notes="$(_aur_changelog_notes "${PKGVER:-${RELEASE_TAG#v}}")"
        if [[ -n "${changelog_notes//[[:space:]]/}" ]] && changelog_file="$(mktemp)"; then
            printf '%s\n' "$changelog_notes" >| "$changelog_file"
            notes_opt=(--notes-file "$changelog_file")
            log "[aur] Using the CHANGELOG.md section for ${PKGVER:-${RELEASE_TAG#v}} as release notes."
        fi
    fi
    local create_rc=0
    # With file arguments gh creates a draft, checks every upload, then publishes.
    gh release create "$RELEASE_TAG" "$archive" "$signature" --repo "$repo" "${target_opt[@]}" --title "$RELEASE_TAG" "${notes_opt[@]}" || create_rc=$?
    [[ -z "$changelog_file" ]] || rm -f -- "$changelog_file"
    (( create_rc == 0 )) || { err "[aur] Failed to create GitHub release $RELEASE_TAG with ${archive##*/} and ${signature##*/}."; exit 1; }
}

_aur_release_inventory() {
    GH_HOST=github.com timeout 15 gh release view "$RELEASE_TAG" --repo "$1" --json isDraft,databaseId,assets -q '
        if .isDraft == true then "draft" elif .isDraft == false then
            (["public", .databaseId] | @tsv),
            (.assets[] | [.name, .state, (.apiUrl // "" | split("/") | last)] | @tsv)
        else error("Missing release visibility") end' 2>>"$AURGEN_ERROR_LOG"
}

# Empty means absent. An incomplete or ambiguous match fails the lookup.
_aur_completed_asset_id() {
    awk -F '\t' -v name="$1" '$1 == name {
        if (seen++ || $2 != "uploaded" || $3 !~ /^[1-9][0-9]*$/) exit 1
        print $3
    }' <<< "$2"
}

_aur_current_asset_id() {
    local info
    info=$(_aur_release_inventory "$repo") && [[ -n "$release_id" && "${info%%$'\n'*}" == public$'\t'"$release_id" ]] || return 1
    _aur_completed_asset_id "$1" "$info"
}

# The upload response is the receipt for this request. A later name or content
# match cannot identify its publisher. Save the response before a signal can
# interrupt the shell between gh returning and the next command.
_aur_post_release_asset() {
    local file="$1" receipt="$2" name id content_type=application/pgp-signature
    if [[ -z "$upload_url" ]]; then
        # Without IDs, gh can only add an unoccupied name.
        GH_HOST=github.com gh release upload "$RELEASE_TAG" "$file" --repo "$repo"
        return
    fi
    [[ "$file" != *.tar.gz ]] || content_type=application/gzip
    gh api "$upload_url" --input "$file" -f "name=${file##*/}" -H "Content-Type: $content_type" \
        -q 'if .state == "uploaded" then [.name, .id] | @tsv else error("Incomplete release asset upload") end' >| "$receipt" \
        && IFS=$'\t' read -r name id < "$receipt" && [[ "$name" == "${file##*/}" && "$id" =~ ^[1-9][0-9]*$ ]]
}

_aur_download_release_asset() {
    gh api "$asset_api/$1" -H 'Accept: application/octet-stream'
}

# The IDs, endpoints and backups belong to the upload subshell.
_aur_restore_release_asset() {
    local asset="$1" backup="$backup_dir/$1" id receipt
    id=$(_aur_current_asset_id "$asset") || return 1
    if [[ -n "$id" ]]; then
        if [[ "$id" == "${originals[$asset]:-}" ]]; then return 0; fi
        IFS= read -r receipt < "$backup.receipt" && [[ "$receipt" == "$asset"$'\t'"$id" ]] || return 1
        if ! gh api --method DELETE "$asset_api/$id" --silent; then
            id=$(_aur_current_asset_id "$asset") && [[ -z "$id" ]] || return 1
        fi
    fi
    [[ -f "$backup" ]] || return 0
    _aur_post_release_asset "$backup" "$backup.restored" && return 0
    # A restore can succeed on GitHub even if the client loses its response.
    id=$(_aur_current_asset_id "$asset") && [[ -n "$id" ]] && _aur_download_release_asset "$id" | cmp -s -- "$backup" -
}

_aur_restore_release_assets() {
    local asset keep_backup=0
    trap '' HUP INT TERM
    for asset in "${release_files[@]}"; do
        [[ -f "$backup_dir/$asset.receipt" ]] || continue
        _aur_restore_release_asset "$asset" && continue
        keep_backup=1
        if [[ -f "$backup_dir/$asset" ]]; then
            err "[aur] Manual recovery required for \"$asset\" on $repo release $RELEASE_TAG. Original saved at \"$backup_dir/$asset\"."
        else
            err "[aur] Manual recovery required for \"$asset\" on $repo release $RELEASE_TAG. It was previously absent. Recovery files are in \"$backup_dir\"."
        fi
    done
    if (( ! keep_backup )); then rm -r -- "$backup_dir"; fi
}

_aur_upload_release_files() (
    set -o pipefail
    local repo="$1" asset_dir="$2" asset_states="$3" release_id="$4"
    shift 4
    local backup_dir asset id current_id
    local asset_api="https://api.github.com/repos/$repo/releases/assets" upload_url=""
    local -A originals=()
    local -a release_files=("$@")
    if [[ -n "$release_id" ]]; then
        upload_url="https://uploads.github.com/repos/$repo/releases/$release_id/assets"
    fi
    backup_dir=$(mktemp -d) || { err "[aur] Failed to create release backup directory."; exit 1; }
    trap _aur_restore_release_assets EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    for asset in "${release_files[@]}"; do
        [[ -n "$upload_url" ]] || break
        if ! id=$(_aur_completed_asset_id "$asset" "$asset_states"); then
            err "[aur] Could not confirm a completed upload for \"$asset\". Keeping existing assets."
            exit 1
        fi
        [[ -n "$id" ]] || continue
        originals[$asset]=$id
        if ! _aur_download_release_asset "$id" > "$backup_dir/$asset"; then
            err "[aur] Failed to back up \"$asset\" from $repo release $RELEASE_TAG."
            exit 1
        fi
    done
    for asset in "${release_files[@]}"; do
        id="${originals[$asset]:-}"
        if [[ -n "$id" ]]; then
            if ! current_id=$(_aur_current_asset_id "$asset") || [[ "$current_id" != "$id" ]]; then
                err "[aur] Could not confirm the original ID of \"$asset\" on public release $RELEASE_TAG before replacement."
                exit 1
            fi
        fi
        # An empty receipt records the attempt before the first remote change.
        : > "$backup_dir/$asset.receipt" || exit 1
        if [[ -n "$id" ]]; then
            gh api --method DELETE "$asset_api/$id" --silent || exit 1
        fi
        if ! _aur_post_release_asset "$asset_dir/$asset" "$backup_dir/$asset.receipt"; then
            err "[aur] Failed to upload \"$asset\" to GitHub release \"$RELEASE_TAG\""
            exit 1
        fi
    done
    trap - EXIT
    rm -r -- "$backup_dir"
)

# The optional recipe step runs after selecting the files and before the first upload.
# shellcheck disable=SC2154 # mode_aur supplies the release, artifact paths and upload state
aur_upload_assets() {
    local repo="${GH_USER}/$1" asset_dir="${OUT_DIR:-$AUR_DIR}"
    local prepare_recipe="${2:-:}" upload_cwd="$PWD"
    set_signature_ext
    local sig_file="$TARBALL$SIGNATURE_EXT" release_info="" release_id="" existing_names sig_status=1 upload_choice=n
    local -a files=("$TARBALL" "$sig_file")
    _aur_check_release_remote_tag "$RELEASE_TAG" || return 1
    release_state=existing
    if release_info=$(_aur_release_inventory "$repo"); then
        if [[ "${release_info%%$'\n'*}" == draft ]]; then
            err "[aur] Release $RELEASE_TAG is a draft. Complete and publish it, or remove the draft before retrying."
            exit 1
        fi
        if [[ "${release_info%%$'\n'*}" =~ ^public$'\t'([1-9][0-9]*)$ ]]; then
            release_id="${BASH_REMATCH[1]}"
        elif [[ "$release_info" == *$'\t'* ]]; then
            err "[aur] Could not confirm the identity of release $RELEASE_TAG."
            exit 1
        fi
        existing_names=$(cut -f1 <<< "$release_info")
        asset_exists=0
        if grep -Fxq -- "$TARBALL" <<< "$existing_names"; then asset_exists=1; fi
        if grep -Fxq -- "$sig_file" <<< "$existing_names"; then sig_status=0; fi
    elif (( asset_exists )); then
        # A name or a CDN hit can support reuse, but cannot authorize replacement.
        release_info=""
        sig_status=0
        asset_head_status "${TARBALL_URL}${SIGNATURE_EXT}" || sig_status=$?
        if (( sig_status == 2 )); then
            err "[aur] GitHub could not be reached for ${TARBALL_URL}${SIGNATURE_EXT}."
            exit 1
        fi
    else
        release_state=created
    fi

    if (( asset_exists || sig_status == 0 )); then
        local existing_url="$TARBALL_URL"
        if (( ! asset_exists )); then existing_url+="$SIGNATURE_EXT"; fi
        warn "[aur] Asset already exists at $existing_url."
        if [[ "${AURGEN_OVERWRITE_ASSETS:-0}" == 1 ]]; then
            log "[aur] Overwrite requested (--overwrite-assets / AURGEN_OVERWRITE_ASSETS=1); replacing existing asset without prompting."
            upload_choice=y
        else
            prompt "Asset already exists. Do you want to overwrite it by uploading again? [y/N] " upload_choice n
        fi
        if [[ "$upload_choice" == [Yy] ]]; then
            if [[ -z "$release_info" ]]; then
                err "[aur] Cannot overwrite assets without confirming that release $RELEASE_TAG is public."
                exit 1
            fi
            if [[ -n "$release_id" ]]; then
                log "[aur] Overwriting $TARBALL and $sig_file on GitHub release $RELEASE_TAG..."
            else
                warn "[aur] Release ID unavailable. Only missing assets can be uploaded."
                upload_choice=n
            fi
        elif (( ! asset_exists )); then
            err "[aur] Release $RELEASE_TAG has $sig_file without $TARBALL. Rerun with --overwrite-assets to replace the pair."
            exit 1
        elif (( sig_status == 0 )); then
            # _aur_publish_release_assets pushes the tag once the reused pair and the recipe pass.
            log "[aur] Skipped uploading; using existing asset."
            return 0
        else
            local cmp_dir
            cmp_dir=$(mktemp -d) || { err "[aur] Failed to create temporary directory for asset verification."; exit 1; }
            aur_require_published_tarball_matches "$cmp_dir"
            rm -r -- "$cmp_dir"
            files=("$sig_file")
            log "[aur] Uploading missing $sig_file to GitHub release $RELEASE_TAG..."
        fi
    else
        log "[aur] Uploading $TARBALL and $sig_file to GitHub release $RELEASE_TAG..."
    fi

    aur_require_gh_auth
    "$prepare_recipe" || return 1
    # --push-tag: publish the local tag object before gh release create --target can create
    # a lightweight one. A failed auth or recipe check above leaves the remote untouched.
    if [[ "${AURGEN_PUSH_TAG_CLI:-0}" == 1 ]]; then
        AURGEN_PUSH_TAG=1 aur_require_remote_tag "$RELEASE_TAG" || return 1
    fi
    # Recipe preparation changes directory. Keep relative upload and notes paths valid.
    (
        cd "$upload_cwd" || exit 1
        if [[ "$release_state" == created ]]; then
            _aur_create_release "$repo" "$asset_dir/$TARBALL" "$asset_dir/$sig_file"
        else
            _aur_upload_release_files "$repo" "$asset_dir" "$release_info" "$release_id" "${files[@]}"
        fi
    ) || return 1
    assets_uploaded=1
    sig_only_uploaded=0
    if (( ${#files[@]} == 1 )); then sig_only_uploaded=1; fi
    uploaded_assets=("${files[@]}")
    if [[ "$upload_choice" == [Yy] ]]; then
        log "[aur] Asset(s) overwritten."
    else
        log "[aur] Asset(s) uploaded."
    fi
}

# Reusing an existing release asset without uploading must still verify that the
# published tarball and signature match the local archive before updpkgsums pins
# the local file's checksum into PKGBUILD.
# shellcheck disable=SC2154 # out, TARBALL, TARBALL_URL, SIGNATURE_EXT are set by mode_aur / set_signature_ext
# Download the published tarball and stop unless it equals the local build.
# Usage: aur_require_published_tarball_matches <tmp_dir>
aur_require_published_tarball_matches() {
    local tmp_dir="$1"
    local asset_dir="${out:-${OUT_DIR:-$AUR_DIR}}"
    if ! curl -fsSL --connect-timeout 15 --speed-limit 1024 --speed-time 30 -o "$tmp_dir/$TARBALL" "$TARBALL_URL" 2>>"$AURGEN_ERROR_LOG"; then
        rm -r -- "$tmp_dir"
        err "[aur] GitHub could not be reached for $TARBALL_URL."
        exit 1
    fi
    if ! cmp -s "$tmp_dir/$TARBALL" "$asset_dir/$TARBALL"; then
        rm -r -- "$tmp_dir"
        err "[aur] Published $TARBALL at $TARBALL_URL differs from the local $asset_dir/$TARBALL; rerun with --overwrite-assets / AURGEN_OVERWRITE_ASSETS=1 to replace it."
        exit 1
    fi
}

# aurgen_write_artifact writer: copy <source> into the staged <destination>.
# Usage: _aur_copy_file <destination> <source>
_aur_copy_file() {
    cp -f -- "$2" "$1"
}

aur_verify_published_assets() {
    local asset_dir="${out:-${OUT_DIR:-$AUR_DIR}}"
    set_signature_ext
    local sig_file="${TARBALL}${SIGNATURE_EXT}"
    local sig_url="${TARBALL_URL}${SIGNATURE_EXT}"
    local tmp_dir
    tmp_dir="$(mktemp -d)" || {
        err "[aur] Failed to create temporary directory for asset verification."
        exit 1
    }
    aur_require_published_tarball_matches "$tmp_dir"
    if ! curl -fsSL --connect-timeout 15 --speed-limit 1024 --speed-time 30 -o "$tmp_dir/$sig_file" "$sig_url" 2>>"$AURGEN_ERROR_LOG"; then
        rm -r -- "$tmp_dir"
        err "[aur] GitHub could not be reached for $sig_url."
        exit 1
    fi
    local status_out="" signer=""
    if ! status_out="$(gpg --status-fd 1 --verify "$tmp_dir/$sig_file" "$asset_dir/$TARBALL" 2>>"$AURGEN_ERROR_LOG")"; then
        rm -r -- "$tmp_dir"
        err "[aur] Published $sig_file at $sig_url differs from the local signature for $asset_dir/$TARBALL (GPG verification failed); rerun with --overwrite-assets / AURGEN_OVERWRITE_ASSETS=1 to replace it."
        exit 1
    fi
    # validpgpkeys pins the selected key, so a good signature by another key still breaks makepkg.
    signer="$(awk '/\[GNUPG:\] VALIDSIG / { f = $NF } END { print f }' <<< "$status_out")"
    if [[ -z "$signer" || ( -n "${GPG_KEY_ID:-}" && "${signer^^}" != *"${GPG_KEY_ID^^}" ) ]]; then
        rm -r -- "$tmp_dir"
        err "[aur] Published $sig_file at $sig_url was signed by ${signer:-an unknown key}, not the selected key ${GPG_KEY_ID:-}; rerun with --overwrite-assets / AURGEN_OVERWRITE_ASSETS=1 to replace it."
        exit 1
    fi
    # Users download the published signature, so its bytes are the ones updpkgsums must hash;
    # the local one was made again this run and differs. Replace it atomically, and
    # never over a maintainer file of the same name.
    if ! aurgen_check_release_collisions aur "$asset_dir" "$TARBALL" loaded ||
        ! aurgen_write_artifact "$asset_dir/$sig_file" _aur_copy_file "$tmp_dir/$sig_file"; then
        rm -r -- "$tmp_dir"
        return 1
    fi
    rm -r -- "$tmp_dir"
    log "[aur] Verified published $TARBALL and $sig_file against local release archive."
}

# Print the body of the CHANGELOG.md section for a version: the lines after the first
# heading whose first word is <version> (optionally v-prefixed, in brackets, or a
# "[version](compare-url)" link), up to the next heading of the same or a higher level.
# Lines inside ``` or ~~~ fences are never headings. Prints nothing without such a section.
# Usage: _aur_changelog_notes <version>
_aur_changelog_notes() {
    local version="$1"
    [[ -f "${PROJECT_ROOT:-}/CHANGELOG.md" ]] || return 0
    awk -v ver="$version" '
        /^[[:space:]]*(```|~~~)/ { fence = !fence; if (on) print; next }
        !fence && /^#+[[:space:]]/ {
            match($0, /^#+/)
            level = RLENGTH
            if (on && level <= on_level) exit
            if (!on) {
                title = substr($0, level + 1)
                sub(/^[[:space:]]+/, "", title)
                split(title, words, /[[:space:]]/)
                w = words[1]
                sub(/\]\(.*$/, "]", w)
                gsub(/^\[|\]$/, "", w)
                sub(/^v/, "", w)
                if (w == ver) { on = 1; on_level = level; next }
            }
        }
        on { print }
    ' "$PROJECT_ROOT/CHANGELOG.md" | sed -e '/./,$!d'
}

# Read both IDs from one advertisement. A lightweight tag has only the direct ref.
_aur_read_remote_tag() {
    local remote="$1" ref="$2" refs oid name
    local -n _remote_oid="$3" _remote_commit="$4"
    refs=$(git -C "$PROJECT_ROOT" ls-remote --exit-code --tags "$remote" "$ref" "$ref^{}" 2>>"$AURGEN_ERROR_LOG") || return $?
    _remote_oid="" _remote_commit=""
    while IFS=$'\t' read -r oid name; do
        case "$name" in
            "$ref") _remote_oid="$oid" ;;
            "$ref^{}") _remote_commit="$oid" ;;
        esac
    done <<< "$refs"
    [[ -n "$_remote_oid" ]] || return 2
    : "${_remote_commit:=$_remote_oid}"
}

# Return 0 when a source entry of <pkgbuild> downloads from the repository at <repo-url>,
# 1 when none does, and 2 when <pkgbuild> is unset, unreadable or cannot be parsed.
# Usage: _aur_recipe_names_repo pkgbuild repo-url
_aur_recipe_names_repo() {
    local pkgbuild="$1" repo_id="" entries="" varname entry entry_id
    [[ -n "$pkgbuild" && -f "$pkgbuild" && -r "$pkgbuild" ]] || return 2
    repo_id=$(_aur_normalize_repo_id "$2") || return 2
    entries=$(_aur_pkgbuild_source_entries "$pkgbuild" "${PKGNAME:-}" "${PKGVER:-}" 2>/dev/null) || return 2
    while IFS=$'\t' read -r varname entry; do
        # The leading url line is the homepage, not a source entry.
        [[ -n "$varname" && "$varname" != url ]] || continue
        entry_id=$(_aur_normalize_repo_id "${entry#*::}") || continue
        [[ "$entry_id" == "$repo_id" || "$entry_id" == "$repo_id"/* ]] && return 0
    done <<< "$entries"
    return 1
}

# The repository the release tag is checked on, pushed to and fetched from. The source
# downloads from GH_USER's repository when it overrides the origin owner, so the tag has to
# be there, not only on origin. A PKGBUILD.0 whose source stays elsewhere (a hand-written
# recipe on $url is never regenerated) keeps origin; without a readable PKGBUILD.0 the
# override applies. package.source=release always publishes to and downloads from
# GH_USER's repository, whatever its PKGBUILD.0 holds (a bare local tarball until mode_aur
# rewrites it), so it keeps the override. Sets the git remote argument and the name
# messages show.
# Usage: _aur_tag_remote remote_var name_var
_aur_tag_remote() {
    local -n _tag_remote="$1" _tag_remote_name="$2"
    local override_url="" names_rc=0
    if declare -F aurgen_owner_override_url >/dev/null 2>&1; then
        override_url=$(aurgen_owner_override_url) || return 1
    else
        # Source in a subshell so project-metadata.sh's set -u does not leak into callers.
        override_url=$(
            _meta_dir="${LIB_INSTALL_DIR:-}"
            if [[ -z "$_meta_dir" || ! -f "$_meta_dir/project-metadata.sh" ]]; then
                _meta_dir="$(dirname -- "$(dirname -- "${BASH_SOURCE[0]}")")"
            fi
            # shellcheck source=../project-metadata.sh
            # shellcheck disable=SC1091
            . "$_meta_dir/project-metadata.sh" || exit 1
            aurgen_owner_override_url
        ) || return 1
    fi
    if [[ -n "$override_url" && "${PKG_SOURCE:-release}" != release ]]; then
        _aur_recipe_names_repo "${PKGBUILD0:-}" "$override_url" || names_rc=$?
        (( names_rc != 1 )) || override_url=""
    fi
    _tag_remote=origin _tag_remote_name=origin
    if [[ -n "$override_url" ]]; then
        _tag_remote="$override_url.git"
        _tag_remote_name="$override_url"
    fi
}

# --push-tag needs a local tag that peels to a commit. A dry run names the push a real
# run would make without contacting the remote.
# Usage: aur_check_push_tag <tag>
aur_check_push_tag() {
    local tag="$1" local_oid="" remote="" remote_name=""
    if ! local_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/$tag" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$local_oid" ]]; then
        err "[aur] --push-tag: no local tag ${tag}; tag the release first: git tag -a ${tag} -m '${tag}'"
        return 1
    fi
    if ! git -C "$PROJECT_ROOT" rev-parse -q --verify "${local_oid}^{commit}" >/dev/null 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
        err "[aur] Local tag ${tag} does not point to a commit"
        return 1
    fi
    if (( ${dry_run:-0} )); then
        _aur_tag_remote remote remote_name || return 1
        log "[aur] (dry run) Would push tag ${tag} to ${remote_name}"
    fi
}

# Refuse when the local tag and the remote tag point to different commits.
# Missing remote tags and unreachable remotes keep the existing release-mode behavior.
# Usage: _aur_check_release_remote_tag <tag>
_aur_check_release_remote_tag() {
    local tag="$1" ref="refs/tags/$1" local_oid="" local_commit=""
    local remote="" remote_name="" remote_oid="" remote_commit="" status=0
    local_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "$ref" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || return 0
    [[ -n "$local_oid" ]] || return 0
    if ! local_commit=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "${local_oid}^{commit}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$local_commit" ]]; then
        err "[aur] Local tag ${tag} does not point to a commit"
        return 1
    fi
    _aur_tag_remote remote remote_name || return 1
    _aur_read_remote_tag "$remote" "$ref" remote_oid remote_commit || status=$?
    if (( status == 0 )) && [[ "$remote_commit" != "$local_commit" ]]; then
        err "[aur] Tag ${tag} on ${remote_name} does not match the local commit (remote $remote_commit, local $local_commit)"
        return 1
    fi
}

# Signed tags supply the verified object ID. Archives compare the commit when available.
aur_require_remote_tag() {
    local tag="${1:-$(version_tag_name)}" verified_oid="${2:-}" out_commit_var="${3:-}"
    local ref="refs/tags/$tag" status=0 remote_oid="" remote_commit="" local_oid="" local_commit=""
    local remote="" remote_name=""
    _aur_tag_remote remote remote_name || exit 1
    _aur_read_remote_tag "$remote" "$ref" remote_oid remote_commit || status=$?
    if (( status == 2 )) && local_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "$ref" 2>>"$AURGEN_ERROR_LOG"); then
        if [[ -n "$verified_oid" && "$local_oid" != "$verified_oid" ]]; then
            err "[aur] Local tag ${tag} changed after signature verification"
            exit 1
        fi
        if ! local_commit=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "${local_oid}^{commit}" 2>>"$AURGEN_ERROR_LOG"); then
            err "[aur] Local tag ${tag} does not point to a commit"
            exit 1
        fi
        if [[ "${AURGEN_PUSH_TAG:-0}" == 1 ]]; then
            log "[aur] AURGEN_PUSH_TAG=1: pushing tag ${tag} to ${remote_name}"
            if ! git -C "$PROJECT_ROOT" push "$remote" "$local_oid:$ref"; then
                err "[aur] Failed to push tag ${tag} to ${remote_name}"
                exit 1
            fi
            status=0
            _aur_read_remote_tag "$remote" "$ref" remote_oid remote_commit || status=$?
        fi
    fi
    if (( status == 2 )); then
        err "[aur] Tag ${tag} is not on ${remote_name}; push it first: git push ${remote} ${tag}"
        exit 1
    elif (( status != 0 )); then
        err "[aur] Could not check ${remote_name} for tag ${tag}; see ${AURGEN_ERROR_LOG}"
        exit 1
    fi

    if [[ -n "$verified_oid" ]]; then
        if [[ "$remote_oid" == "$verified_oid" ]]; then
            [[ -z "$out_commit_var" ]] || printf -v "$out_commit_var" '%s' "$remote_commit"
            return 0
        fi
        err "[aur] Tag ${tag} on ${remote_name} does not match the verified local tag object (remote $remote_oid, local $verified_oid)"
        exit 1
    fi
    if [[ -z "$local_commit" ]] && local_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "$ref" 2>>"$AURGEN_ERROR_LOG"); then
        if ! local_commit=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "${local_oid}^{commit}" 2>>"$AURGEN_ERROR_LOG"); then
            err "[aur] Local tag ${tag} does not point to a commit"
            exit 1
        fi
    fi
    if [[ -n "$local_commit" && "$remote_commit" != "$local_commit" ]]; then
        err "[aur] Tag ${tag} on ${remote_name} does not match the local commit (remote $remote_commit, local $local_commit)"
        exit 1
    fi
    [[ -z "$out_commit_var" ]] || printf -v "$out_commit_var" '%s' "$remote_commit"
}

# install= is a filename in $AUR_DIR, same rule as deploy_to_aur.
# shellcheck disable=SC2154 # PKGBUILD is set by the caller
aur_print_copy_steps() {
    local install_file=""
    if [[ -f "${PKGBUILD:-}" ]]; then
        install_file=$(pkgbuild_install_file "$PKGBUILD")
    fi
    if [[ -n "$install_file" ]]; then
        printf 'Then, copy the generated PKGBUILD, .SRCINFO, and %s to your local AUR git repository, commit, and push to update the AUR package.\n' "$install_file"
    else
        printf 'Then, copy the generated PKGBUILD and .SRCINFO to your local AUR git repository, commit, and push to update the AUR package.\n'
    fi
}

# Verify an OpenPGP-signed tag object directly with the configured gpg program and
# automatic key retrieval disabled, avoiding executable wrapper scripts under TMPDIR
# (which fail with EACCES when /tmp or TMPDIR is mounted noexec).
_aur_verify_tag_object_offline() {
    local tag_oid="$1" err_log="$2"
    local work_dir="" tag_file="" payload_file="" sig_file="" cfg_file="" gpg_err_file=""
    work_dir="$(command -p mktemp -d -t aurgen-gpg-verify.XXXXXX 2>>"$err_log")" || return 1
    [[ "$work_dir" == /* ]] || work_dir="$PWD/$work_dir"
    tag_file="$work_dir/tag"
    payload_file="$work_dir/payload"
    sig_file="$work_dir/sig"
    cfg_file="$work_dir/cfg"
    gpg_err_file="$work_dir/gpg.err"

    local rc=0 split_rc=0 cfg_rc=0 min_trust_rc=0 verify_rc=0 parse_rc=0
    local gpg_prog="gpg" cfg_entry="" min_trust_raw="" min_trust=0
    local verify_out="" signer="" sig_offset=""

    if ! git -C "$PROJECT_ROOT" cat-file tag "$tag_oid" >| "$tag_file" 2>>"$err_log"; then
        rc=2
    fi

    if (( rc == 0 )); then
        # Find the byte offset of the last line starting with any signature header git knows,
        # matching git parse_signed_buffer(): git verifies everything from that line through
        # EOF (trailing data after the footer included) with the backend of that header.
        # A final x509 or SSH header is not OpenPGP, so it fails like the online path.
        sig_offset="$(LC_ALL=C awk '
            index($0, "-----BEGIN PGP SIGNATURE-----") == 1 || index($0, "-----BEGIN PGP MESSAGE-----") == 1 {
                found = 1; openpgp = 1; start = offset
            }
            index($0, "-----BEGIN SIGNED MESSAGE-----") == 1 || index($0, "-----BEGIN SSH SIGNATURE-----") == 1 {
                found = 1; openpgp = 0; start = offset
            }
            { offset += length($0) + 1 }
            END {
                if (!found) exit 3
                if (!openpgp) exit 4
                print start
            }
        ' "$tag_file" 2>>"$err_log")" || split_rc=$?
        if (( split_rc == 3 )); then
            rc=2
        elif (( split_rc == 4 )); then
            printf 'error: tag signature is not an OpenPGP signature\n' >>"$err_log"
            rc=1
        elif (( split_rc != 0 )) || [[ ! "$sig_offset" =~ ^[0-9]+$ ]]; then
            rc=1
        # Copy bytes, not lines, so a signature without a final newline reaches gpg unchanged.
        elif ! head -c "$sig_offset" -- "$tag_file" >| "$payload_file" 2>>"$err_log" ||
            ! tail -c "+$((sig_offset + 1))" -- "$tag_file" >| "$sig_file" 2>>"$err_log"; then
            rc=1
        fi
    fi

    if (( rc == 0 )); then
        git -C "$PROJECT_ROOT" config --null --get-regexp '^gpg\.(openpgp\.)?program$' >| "$cfg_file" 2>>"$err_log" || cfg_rc=$?
        if (( cfg_rc == 0 )); then
            while IFS= read -r -d '' cfg_entry; do
                if [[ "$cfg_entry" != *$'\n'* ]]; then
                    printf "error: missing value for '%s'\n" "$cfg_entry" >>"$err_log"
                    rc=1
                    break
                fi
                gpg_prog="${cfg_entry#*$'\n'}"
            done < "$cfg_file"
            if (( rc == 0 )) && [[ -z "$gpg_prog" ]]; then
                printf 'error: empty gpg program configured\n' >>"$err_log"
                rc=1
            fi
        elif (( cfg_rc != 1 )); then
            rc=1
        fi
    fi

    if (( rc == 0 )); then
        min_trust_raw="$(git -C "$PROJECT_ROOT" config --get gpg.minTrustLevel 2>>"$err_log")" || min_trust_rc=$?
        if (( min_trust_rc == 0 )); then
            case "${min_trust_raw,,}" in
                undefined) min_trust=0 ;;
                never) min_trust=1 ;;
                marginal) min_trust=2 ;;
                fully) min_trust=3 ;;
                ultimate) min_trust=4 ;;
                *)
                    printf "error: invalid value for 'gpg.mintrustlevel': '%s'\n" "$min_trust_raw" >>"$err_log"
                    rc=1
                    ;;
            esac
        elif (( min_trust_rc != 1 )); then
            rc=1
        fi
    fi

    if (( rc == 0 )); then
        verify_out="$(
            exec 2>|"$gpg_err_file"
            cd -- "$PROJECT_ROOT" || exit 1
            exec -- "$gpg_prog" \
                --no-auto-key-retrieve \
                --no-auto-key-import \
                --disable-dirmngr \
                --keyid-format=long \
                --status-fd=1 \
                --verify "$sig_file" - < "$payload_file"
        )" || verify_rc=$?
        if (( verify_rc != 0 )); then
            rc=1
        else
            signer="$(LC_ALL=C awk -v min_trust="$min_trust" '
                BEGIN {
                    newsig = 0
                    exclusive = 0
                    status = ""
                    trust = 0
                    signer = ""
                }
                { sub(/\r$/, "") }
                !/^\[GNUPG:\] / { next }
                {
                    tok = $2
                    if (tok == "NEWSIG") {
                        newsig++
                        next
                    }
                    if (tok == "GOODSIG" || tok == "BADSIG" || tok == "ERRSIG" || tok == "EXPSIG" || tok == "EXPKEYSIG" || tok == "REVKEYSIG") {
                        exclusive++
                        if (newsig == 1) status = tok
                        next
                    }
                    if (newsig != 1) next
                    if (tok == "VALIDSIG") {
                        signer = (NF >= 12 ? $12 : $3)
                    } else if (tok == "TRUST_UNDEFINED") {
                        trust = 0
                    } else if (tok == "TRUST_NEVER") {
                        trust = 1
                    } else if (tok == "TRUST_MARGINAL") {
                        trust = 2
                    } else if (tok == "TRUST_FULLY") {
                        trust = 3
                    } else if (tok == "TRUST_ULTIMATE") {
                        trust = 4
                    }
                }
                END {
                    if (newsig != 1 || exclusive != 1) exit 1
                    if (status != "GOODSIG" && status != "EXPKEYSIG") exit 1
                    if (trust < min_trust) exit 1
                    if (signer !~ /^[[:xdigit:]]+$/) exit 1
                    print signer
                }
            ' <<< "$verify_out")" || parse_rc=$?
            if (( parse_rc != 0 )); then
                rc=1
            fi
        fi
        if (( rc != 0 )); then
            [[ -z "$verify_out" ]] || printf '%s\n' "$verify_out" >>"$err_log"
            [[ ! -s "$gpg_err_file" ]] || cat -- "$gpg_err_file" >>"$err_log"
        fi
    fi

    rm -rf -- "$work_dir"
    if (( rc == 0 )); then
        printf '%s\n' "$signer"
    fi
    return "$rc"
}

# Print the verified signer fingerprint for a local tag object.
# Pass --offline to disable GnuPG automatic key retrieval for this invocation.
# Return 2 if the object lacks an OpenPGP tag signature, 1 if verification fails.
aur_verify_tag_object() {
    local offline=0
    while (( $# > 0 )); do
        case "$1" in
            --offline) offline=1; shift ;;
            --) shift; break ;;
            *) break ;;
        esac
    done
    local tag_oid="${1:-}" verify_out="" verify_rc=0
    local err_log="${AURGEN_ERROR_LOG:-/dev/null}"
    [[ -n "$tag_oid" ]] || return 1
    if ! git -C "$PROJECT_ROOT" cat-file tag "$tag_oid" 2>>"$err_log" |
        grep '^-----BEGIN PGP SIGNATURE-----' >/dev/null; then
        return 2
    fi
    if (( offline )); then
        _aur_verify_tag_object_offline "$tag_oid" "$err_log" || return $?
        return 0
    fi
    verify_out="$(git -C "$PROJECT_ROOT" verify-tag --raw "$tag_oid" 2>&1)" || verify_rc=$?
    if (( verify_rc != 0 )); then
        printf '%s\n' "$verify_out" >>"$err_log"
        return 1
    fi
    # VALIDSIG gives the signing fingerprint first and the primary fingerprint in field 12 when present.
    awk '/^\[GNUPG:\] VALIDSIG / { signer = (NF >= 12 ? $12 : $3) }
         END { if (signer !~ /^[[:xdigit:]]+$/) exit 1; print signer }' <<< "$verify_out"
}

_aur_verify_signed_tag() {
    local signed_tag="$1" verify_rc=0
    local -n _vst_signer="$2" _vst_oid="$3"
    if ! _vst_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/${signed_tag}" 2>>"$AURGEN_ERROR_LOG"); then
        err "[aur] signed-tag requires local tag ${signed_tag}"
        return 1
    fi
    _vst_signer="$(aur_verify_tag_object "$_vst_oid")" || verify_rc=$?
    if (( verify_rc != 0 )); then
        case "$verify_rc" in
            2) err "[aur] Tag ${signed_tag} is not a signed tag" ;;
            *) err "[aur] Tag ${signed_tag} signature verification failed" ;;
        esac
        return 1
    fi
    if ! git -C "$PROJECT_ROOT" rev-parse -q --verify "${_vst_oid}^{commit}" >/dev/null 2>>"$AURGEN_ERROR_LOG"; then
        err "[aur] Tag ${signed_tag} does not point to a commit"
        return 1
    fi
}

# One tag for the asset check, the upload, and the source URL. Prefer v$PKGVER when that
# git tag or release exists, so creating a release never adds a second, unprefixed tag.
# A concrete local tag selected for the archive (bare $PKGVER) keeps its own name: a remote
# v$PKGVER release may point at another commit, and its name would publish this archive there.
# Dynamic scope contract with mode_aur: reads PKGVER, PROJECT_ROOT, GH_USER, repo_name; sets RELEASE_TAG.
_aur_resolve_release_tag() {
    local selected_ref="${1:-}"
    RELEASE_TAG="$PKGVER"
    if [[ "$selected_ref" == "v${PKGVER}" ]]; then
        RELEASE_TAG="v${PKGVER}"
    elif [[ -z "$selected_ref" ]] && git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/v${PKGVER}" > /dev/null 2>&1; then
        RELEASE_TAG="v${PKGVER}"
    elif [[ -n "$selected_ref" && "$selected_ref" != HEAD ]]; then
        # The archive came from local tag $selected_ref; never switch to a remote release.
        :
    elif [[ "${dry_run:-0}" == 1 && "${_AURGEN_OFFLINE_DRY_RUN:-0}" == 1 ]]; then
        # Offline dry run (test, golden): the tag comes from local git only.
        :
    elif command -v gh > /dev/null 2>>"$AURGEN_ERROR_LOG" && gh release view "v${PKGVER}" --repo "${GH_USER}/${repo_name}" &>/dev/null; then
        RELEASE_TAG="v${PKGVER}"
    fi
}

_aur_sign_tarball() {
    local signature="$1" tarball="$2" sign_key="$GPG_KEY_ID"
    if [[ -n "${GPG_SIGNING_KEY:-}" && "${_GPG_SIGNING_OWNER:-}" == "$GPG_KEY_ID" ]]; then
        sign_key="$GPG_SIGNING_KEY"
    fi
    # Let GPG overwrite the private file reserved by mktemp.
    local -a gpg_args=(--detach-sign --yes)
    [[ -n "$GPG_ARMOR_OPT" ]] && gpg_args+=("$GPG_ARMOR_OPT")
    gpg "${gpg_args[@]}" -u "$sign_key" --output "$signature" "$tarball" && [[ -s "$signature" ]]
}

# Dynamic scope contract with mode_aur: reads out, repo_name, TARBALL;
# sets RELEASE_COMMIT, RELEASE_TAG and TARBALL_URL in mode_aur.
_aur_prepare_release_archive() {
    # A maintainer file named like the tarball or its signature survives cleanup; never write
    # over it. mode_aur has already loaded aur_integration.extra_files.
    aurgen_check_release_collisions aur "$out" "$TARBALL" loaded || return 1
    cd "$PROJECT_ROOT" || return 1
    select_gpg_key --release || return 1
    local ref_oid="" git_ref_label="HEAD" COMMIT_EPOCH=""
    # shellcheck disable=SC2034 # read by aur_create_tarball via dynamic scope
    local ARCHIVE_MTIME=""
    RELEASE_COMMIT=""
    if ref_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/v${PKGVER}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") && [[ -n "$ref_oid" ]]; then
        git_ref_label="v${PKGVER}"
        log "[aur] Using tag v${PKGVER} for archiving"
    elif ref_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/${PKGVER}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") && [[ -n "$ref_oid" ]]; then
        git_ref_label="${PKGVER}"
        log "[aur] Using tag ${PKGVER} for archiving"
    elif [[ "${AURGEN_PUSH_TAG_CLI:-0}" == 1 ]]; then
        err "[aur] --push-tag: no local tag v${PKGVER} or ${PKGVER}; tag the release first: git tag -a v${PKGVER} -m 'v${PKGVER}'"
        return 1
    else
        warn "[aur] Warning: No tag found for version ${PKGVER}, using HEAD (this may cause checksum mismatches)"
        ref_oid="HEAD"
    fi
    if ! RELEASE_COMMIT=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "${ref_oid}^{commit}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$RELEASE_COMMIT" ]]; then
        err "[aur] Failed to resolve commit for $git_ref_label"
        return 1
    fi
    if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
        ARCHIVE_MTIME="--mtime=@$SOURCE_DATE_EPOCH"
        log "[aur] Using SOURCE_DATE_EPOCH=\"$SOURCE_DATE_EPOCH\" for tarball mtime."
    else
        if ! COMMIT_EPOCH=$(git -C "$PROJECT_ROOT" show -s --format=%ct "$RELEASE_COMMIT" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ ! "$COMMIT_EPOCH" =~ ^-?[0-9]+$ ]]; then
            err "[aur] Failed to read commit date for $git_ref_label"
            return 1
        fi
        # shellcheck disable=SC2034 # read by _aur_write_tarball in lib/aur-archive.sh via dynamic scope
        ARCHIVE_MTIME="--mtime=@$COMMIT_EPOCH"
        log "[aur] Using commit date (epoch \"$COMMIT_EPOCH\") of \"$git_ref_label\" for tarball mtime."
    fi
    # Called from a condition, errexit is off; never sign or upload a tarball that was not made.
    local tarball_path="$out/$TARBALL" source_dir
    source_dir=$(aurgen_source_dir)
    aurgen_check_source_dir aur "${PKGBUILD0:-}" "$source_dir" || return 1
    aur_create_tarball "$RELEASE_COMMIT" "$tarball_path" "$source_dir" || { err "[aur] Failed to create $tarball_path from $git_ref_label"; return 1; }
    log "Created $tarball_path using $git_ref_label with reproducible mtime."
    cd "$PROJECT_ROOT" || return 1

    set_signature_ext
    : "${ascii_armor:=0}"
    log "[aur] Using $( [[ $ascii_armor -eq 1 ]] && printf '%s' 'ASCII-armored signatures (.asc)' || printf '%s' 'binary signatures (.sig)' )"
    local sig_path="$out/$TARBALL$SIGNATURE_EXT"

    : "${dry_run:=0}"
    if (( dry_run )); then
        [[ -f "$sig_path" ]] || aurgen_write_artifact "$sig_path" touch || return 1
        log "[aur] (dry run) Created dummy signature file: $sig_path"
    else
        if ! aurgen_write_artifact "$sig_path" _aur_sign_tarball "$tarball_path"; then
            err "[aur] Failed to create GPG signature: $sig_path"
            return 1
        fi
        log "[aur] Created GPG signature: $sig_path"
    fi

    set_signature_ext
    _aur_resolve_release_tag "$git_ref_label"
    # A real run pushes in aur_upload_assets, after gh auth and the recipe check pass.
    if [[ "${AURGEN_PUSH_TAG_CLI:-0}" == 1 ]] && (( dry_run )); then
        aur_check_push_tag "$RELEASE_TAG" || return 1
    fi
    TARBALL_URL="https://github.com/${GH_USER}/${repo_name}/releases/download/${RELEASE_TAG}/${TARBALL}"
    TARBALL_URL="${TARBALL_URL//\"/}"
}

# Reject an archive tag whose tree contains a selected submodule (mode 160000).
# For a remote-only tag whose commit is absent locally, fetch the tag objects from
# remote (the one aur_require_remote_tag checked, shown as remote_name) into a
# scratch object directory without modifying $PROJECT_ROOT.
# Usage: _aur_check_archive_tree tag target_oid [allow_fetch] [remote] [remote_name]
_aur_check_archive_tree() (
    set -o pipefail
    trap '' ERR
    local tag="$1" target_oid="$2" allow_fetch="${3:-0}" remote="${4:-origin}" remote_name="${5:-${4:-origin}}"
    local scratch="" objdir="" commit_oid="" fetched=0
    scratch=$(mktemp -d) || exit 1
    trap 'rm -rf -- "$scratch"' EXIT

    if ! commit_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify --end-of-options "${target_oid}^{commit}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$commit_oid" ]]; then
        if git -C "$PROJECT_ROOT" cat-file -e --end-of-options "$target_oid" 2>/dev/null; then
            if (( allow_fetch )); then
                err "[aur] Tag ${tag} on ${remote_name} does not point to a commit"
            else
                err "[aur] Local tag ${tag} does not point to a commit"
            fi
            exit 1
        fi
        if (( ! allow_fetch )); then
            err "[aur] Failed to resolve commit for tag ${tag}"
            exit 1
        fi
        objdir=$(git -C "$PROJECT_ROOT" rev-parse --path-format=absolute --git-path objects 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || {
            err "[aur] Could not locate git object directory for $PROJECT_ROOT"
            exit 1
        }
        mkdir -p -- "$scratch/objects/info" || exit 1
        printf '%s\n' "$objdir" >| "$scratch/objects/info/alternates" || exit 1
        if ! GIT_OBJECT_DIRECTORY="$scratch/objects" \
            git -C "$PROJECT_ROOT" -c gc.auto=0 -c fetch.writeCommitGraph=false \
            fetch --no-tags --no-write-fetch-head --no-recurse-submodules -q "$remote" "refs/tags/$tag" \
            >/dev/null 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
            err "[aur] Could not fetch tag ${tag} from ${remote_name} to verify its tree; see ${AURGEN_ERROR_LOG:-/dev/null}"
            exit 1
        fi
        fetched=1
        if ! commit_oid=$(GIT_OBJECT_DIRECTORY="$scratch/objects" \
            git -C "$PROJECT_ROOT" rev-parse -q --verify --end-of-options "${target_oid}^{commit}" \
            2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$commit_oid" ]]; then
            if GIT_OBJECT_DIRECTORY="$scratch/objects" \
                git -C "$PROJECT_ROOT" cat-file -e --end-of-options "$target_oid" 2>/dev/null; then
                err "[aur] Tag ${tag} on ${remote_name} does not point to a commit"
            else
                err "[aur] Tag ${tag} on ${remote_name} changed while verifying its tree"
            fi
            exit 1
        fi
    fi

    if (( fetched )); then
        if ! GIT_OBJECT_DIRECTORY="$scratch/objects" \
            aurgen_select_archive_files aur "$scratch/selected" ls-tree -r -z "$commit_oid"; then
            err "[aur] Tag ${tag} on ${remote_name} cannot be archived as selected"
            exit 1
        fi
    else
        aurgen_select_archive_files aur "$scratch/selected" ls-tree -r -z "$commit_oid" || exit 1
    fi
)

# Dynamic scope contract with mode_aur: reads RELEASE_TAG, dry_run; sets RELEASE_COMMIT.
_aur_prepare_archive_source() {
    local ref="refs/tags/$RELEASE_TAG" local_oid="" local_commit="" checked_commit=""
    local tag_remote="" tag_remote_name="" check_make="${1:-0}"
    if local_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "$ref" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") && [[ -n "$local_oid" ]]; then
        if ! local_commit=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "${local_oid}^{commit}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$local_commit" ]]; then
            err "[aur] Local tag ${RELEASE_TAG} does not point to a commit"
            return 1
        fi
        _aur_check_archive_tree "$RELEASE_TAG" "$local_commit" 0 || return 1
        checked_commit="$local_commit"
        # Check the tag before aur_require_remote_tag can push it.
        if (( check_make )); then
            aur_check_make_targets "$RELEASE_TAG" "$local_commit"
        fi
    fi
    if (( ! ${dry_run:-0} )); then
        aur_require_remote_tag "$RELEASE_TAG" "" RELEASE_COMMIT || return 1
        if [[ -n "$RELEASE_COMMIT" && "$RELEASE_COMMIT" != "$checked_commit" ]]; then
            # Fetch from the repository aur_require_remote_tag read RELEASE_COMMIT from.
            _aur_tag_remote tag_remote tag_remote_name || return 1
            _aur_check_archive_tree "$RELEASE_TAG" "$RELEASE_COMMIT" 1 "$tag_remote" "$tag_remote_name" || return 1
        fi
    fi
    if (( check_make )) && [[ -z "$checked_commit" ]]; then
        aur_check_make_targets "$RELEASE_TAG" "${RELEASE_COMMIT:-}"
    fi
}

# True when <pkgbuild> can be an earlier aur recipe of this package: its pkgname is PKGNAME
# (a git run writes <name>-git) and a source= entry is a remote URL (a local run lists only
# its bare tarball). Another mode's recipe says nothing about the published pkgrel. A
# source= the parser cannot read (a hand edit) is kept, as before this check.
# Usage: _aur_fallback_is_aur_recipe pkgbuild
_aur_fallback_is_aur_recipe() {
    local pkgbuild="$1" name_line name entries varname entry
    name_line=$(awk '/^[[:space:]]*pkgname[[:space:]]*=/ { line=$0; sub(/^[^=]*=/, "", line); print line; exit }' "$pkgbuild")
    name=$(_pkgbuild_trim_ws "$(_pkgbuild_unquote_pair "$(_pkgbuild_strip_comment "$name_line")")")
    [[ -z "${PKGNAME:-}" || "$name" == "$PKGNAME" ]] || return 1
    # Expanded entries: an archive recipe names its URL through $url.
    entries=$(_aur_pkgbuild_source_entries "$pkgbuild" "${PKGNAME:-}" "${PKGVER:-}" 2>/dev/null) || return 0
    while IFS=$'\t' read -r varname entry; do
        # The leading url line is the homepage, not a source entry.
        [[ -n "$varname" && "$varname" != url ]] || continue
        [[ "$entry" == *://* ]] && return 0
    done <<< "$entries"
    return 1
}

# Dynamic scope contract with mode_aur: reads lock_fd, out; sets OLD_EPOCH, OLD_PKGVER, OLD_PKGREL,
# aur_clone, published_pkgbuild and the install baseline for a local fallback.
_aur_resolve_published_version() {
    local pkgrel_source="local fallback" published="" published_version="" aur_name="" rpc_name="" clone_rc=0
    if [[ -f "$LIB_INSTALL_DIR/aur-integration.sh" ]]; then
        # shellcheck disable=SC1091
        . "$LIB_INSTALL_DIR/aur-integration.sh"
        load_aur_integration_config || { exec {lock_fd}>&-; return 1; }
        # cleanup removed .SRCINFO (a rerun can leave it empty), so the deploy's clone comes from
        # the recipe this run publishes, as the strict preflight reads it; the RPC looks up its
        # first pkgname, which differs from the clone's pkgbase in a recipe like pkgbase=foo,
        # pkgname=foo-bin. Metadata a direct caller left in place still names the clone. An
        # offline preview never reads the clone.
        if [[ -f "${PKGBUILD0:-}" ]] && [[ ( ! -e "${SRCINFO:-}" && ! -L "${SRCINFO:-}" ) ||
            ( -f "$SRCINFO" && ! -s "$SRCINFO" ) ]]; then
            local hooks="" hooks_var=""
            if [[ "${dry_run:-0}" == 1 && ! "$AUR_DIR" -ef "$out" && "${PKGBUILD0%/*}" -ef "$AUR_DIR" ]]; then
                hooks_var=hooks
            fi
            if ! aur_recipe_package_base "$PKGBUILD0" aur_name rpc_name "$hooks_var"; then
                [[ "${dry_run:-0}" == 1 && "${_AURGEN_OFFLINE_DRY_RUN:-0}" == 1 ]] || { exec {lock_fd}>&-; return 1; }
                aur_name=$(aur_package_name "${SRCINFO:-}" allow-empty-file) || { exec {lock_fd}>&-; return 1; }
                rpc_name="$aur_name"
            elif [[ -n "$hooks" ]]; then
                (
                    # shellcheck disable=SC2034 # Copy hand-written hooks beside the preview with copy_local_sources_for_makepkg.
                    local -a PKG_LOCAL_SOURCES=()
                    _aur_srcinfo_install_files <(printf '%s\n' "$hooks") PKG_LOCAL_SOURCES &&
                        copy_local_sources_for_makepkg "$out"
                ) || { exec {lock_fd}>&-; return 1; }
            fi
        else
            aur_name=$(aur_package_name "${SRCINFO:-}" allow-empty-file) || { exec {lock_fd}>&-; return 1; }
            rpc_name="$aur_name"
        fi
        aur_clone="$AUR_REPO_DIR/$aur_name"
        if [[ "${dry_run:-0}" == 1 && "${_AURGEN_OFFLINE_DRY_RUN:-0}" == 1 ]]; then
            # The offline children of test and golden never take the published version as the
            # previous one, so a maintainer's AUR clone cannot change their pkgrel.
            if [[ -f "$aur_clone/.SRCINFO" ]]; then
                log "[aur] (dry run, offline) AUR clone $aur_clone skipped for pkgrel."
            fi
        elif aur_clone_published_version "$aur_clone" OLD_PKGVER OLD_PKGREL OLD_EPOCH || clone_rc=$?; (( clone_rc != 1 )); then
            (( clone_rc == 0 )) || { exec {lock_fd}>&-; return 1; }
            pkgrel_source="AUR clone $aur_clone/.SRCINFO"
            published_pkgbuild="$aur_clone/PKGBUILD"
        elif [[ -d "$aur_clone" ]]; then
            pkgrel_source="AUR clone $aur_clone (unpublished)"
        elif [[ "${dry_run:-0}" == 0 ]] && published_version=$(aur_rpc_version "$rpc_name"); then
            pkgrel_source="AUR RPC ($rpc_name)"
            if [[ -n "$published_version" ]]; then
                if [[ "$published_version" == *:* ]]; then
                    OLD_EPOCH="${published_version%%:*}"
                    published_version="${published_version#*:}"
                else
                    OLD_EPOCH=""
                fi
                OLD_PKGVER="${published_version%-*}"
                OLD_PKGREL="${published_version##*-}"
                _aur_check_published_version "the $pkgrel_source" "$OLD_PKGVER" "$OLD_PKGREL" "$OLD_EPOCH" || { exec {lock_fd}>&-; return 1; }
            else
                pkgrel_source="AUR RPC ($rpc_name, unpublished)"
            fi
        fi
    fi
    if [[ "$pkgrel_source" == "local fallback" ]]; then
        # Cleanup moves the last local PKGBUILD to .prev; dry runs leave it in AUR_DIR.
        # The offline children of test and golden skip it: a local or git run leaves the same
        # pkgver with another source there, and both must resolve the same pkgrel.
        published="$PKGBUILD"
        if [[ "${dry_run:-0}" == 1 && "${_AURGEN_OFFLINE_DRY_RUN:-0}" == 1 ]]; then
            :
        elif [[ -s "$AUR_DIR/PKGBUILD" && "$AUR_DIR/PKGBUILD" != "$PKGBUILD" ]]; then
            published="$AUR_DIR/PKGBUILD"
        elif [[ ! -s "$published" && "$out" == "${AUR_DIR:-}" ]]; then
            # Only a real run's cleanup moved a published PKGBUILD to .prev; a dry run's
            # .prev is its own earlier preview and must not bump pkgrel again.
            published="$out/PKGBUILD.prev"
        fi
        if [[ -s "$published" ]] && ! _aur_fallback_is_aur_recipe "$published"; then
            log "[aur] Ignoring $published for pkgrel: a local or git run left it, not an aur run of ${PKGNAME:-this package}."
        elif [[ -s "$published" ]]; then
            local old_pkgver_line old_pkgrel_line
            OLD_EPOCH=$(_aur_pkgbuild_epoch "$published") || OLD_EPOCH=""
            old_pkgver_line=$(awk '/^[[:space:]]*pkgver[[:space:]]*=/ { line=$0; sub(/^[^=]*=/, "", line); print line; exit }' "$published")
            OLD_PKGVER=$(_pkgbuild_trim_ws "$(_pkgbuild_unquote_pair "$(_pkgbuild_strip_comment "$old_pkgver_line")")")
            old_pkgrel_line=$(awk '/^[[:space:]]*pkgrel[[:space:]]*=/ { line=$0; sub(/^[^=]*=/, "", line); print line; exit }' "$published")
            OLD_PKGREL=$(_pkgbuild_trim_ws "$(_pkgbuild_unquote_pair "$(_pkgbuild_strip_comment "$old_pkgrel_line")")")
            # This file's pkgver and epoch are the maintainer's own and only compared; its pkgrel can be written.
            _aur_check_published_version "$published" "" "$OLD_PKGREL" || { exec {lock_fd}>&-; return 1; }
            published_pkgbuild="$published"
            published_install_baseline="${published%/*}/.aurgen-install.sha256"
        fi
        pkgrel_source="local fallback $published (AUR unavailable or dry run)"
    fi
    log "[aur] pkgrel source: $pkgrel_source"
}

# Dynamic scope contract with mode_aur: reads out, repo_name, TARBALL, RELEASE_TAG, TARBALL_URL;
# sets asset_exists and assets_uploaded in mode_aur.
_aur_publish_release_assets() {
    # 0 present, 1 missing, 2 the probe failed. An if would collapse 2 into missing
    # and aur_upload_assets could then create a release or replace its assets. err returns 0, so exit.
    local asset_status=0 sig_only_uploaded=0 offline_probe_skip=0
    local prepare_recipe="${1:-_aur_prepare_release_sources}"
    assets_uploaded=0
    # shellcheck disable=SC2154 # dry_run is set by environment or calling context; default to 0 if unset
    : "${dry_run:=0}"
    if [[ "${dry_run:-0}" == 1 && "${_AURGEN_OFFLINE_DRY_RUN:-0}" == 1 ]]; then
        # Offline dry run (test, golden): no probe, so the asset is neither found nor missing,
        # and release_state keeps mode_aur's "none".
        offline_probe_skip=1
        warn "[aur] (dry run, offline) asset probe skipped for $TARBALL_URL."
    else
        asset_exists "$TARBALL_URL" "$RELEASE_TAG" "$TARBALL" || asset_status=$?
    fi
    if (( asset_status == 2 )); then
        if (( dry_run )); then
            warn "[aur] (dry run) GitHub could not be reached for $TARBALL_URL."
        else
            err "[aur] GitHub could not be reached for $TARBALL_URL."
            exit 1
        fi
    fi
    if (( asset_status == 0 && ! offline_probe_skip )); then
        asset_exists=1
        release_state="existing"
    else
        asset_exists=0
    fi
    if command -v gh > /dev/null 2>>"$AURGEN_ERROR_LOG"; then
        : "${dry_run:=0}"
        if (( dry_run )); then
            if (( offline_probe_skip )); then
                : # The skip warning above is the dry-run report.
            elif (( asset_status != 2 && asset_exists == 1 )); then
                if [[ "${AURGEN_OVERWRITE_ASSETS:-0}" == "1" ]]; then
                    warn "[aur] (dry run) Asset already exists at $TARBALL_URL. Would overwrite and upload $TARBALL and $TARBALL$SIGNATURE_EXT to GitHub release $RELEASE_TAG without prompting."
                else
                    warn "[aur] (dry run) Asset already exists at $TARBALL_URL. Would prompt to overwrite and upload $TARBALL and $TARBALL$SIGNATURE_EXT to GitHub release $RELEASE_TAG."
                fi
            elif (( asset_status != 2 )); then
                warn "[aur] (dry run) Asset is missing. Would upload $TARBALL and $TARBALL$SIGNATURE_EXT to GitHub release $RELEASE_TAG."
            fi
        else
            aur_upload_assets "$repo_name" "$prepare_recipe" || return 1
            if (( asset_exists == 0 || ${assets_uploaded:-0} )); then
                local wait_url="$TARBALL_URL"
                if (( ${sig_only_uploaded:-0} )); then
                    set_signature_ext
                    wait_url="${TARBALL_URL}${SIGNATURE_EXT}"
                fi
                # Wait for CDN propagation only when an asset was actually uploaded.
                : "${no_wait:=0}"
                if (( no_wait )); then
                    printf '[aur] --no-wait flag set: Skipping post-upload wait for asset availability. (CI/advanced mode)\n' >&2
                else
                    printf '[aur] Waiting for GitHub to propagate the uploaded asset (this may take some time due to CDN delay)...\n' >&2
                    local RETRIES=6 i total_wait=0 DELAY
                    local -a DELAYS=(10 20 30 40 50 60)
                    for ((i=1; i<=RETRIES; i++)); do
                        DELAY=${DELAYS[$((i-1))]}
                        if asset_head_status "$wait_url"; then
                            log "[aur] Asset is now available on GitHub (after $i attempt(s))."
                            if (( total_wait > 0 )); then
                                printf '[aur] Total wait time: %s seconds.\n' "$total_wait" >&2
                            fi
                            break
                        else
                            if (( i < RETRIES )); then
                                printf '[aur] Asset not available yet (attempt %s/%s). Waiting %s seconds...\n' "$i" "$RETRIES" "$DELAY" >&2
                                sleep "$DELAY"
                                total_wait=$((total_wait + DELAY))
                            else
                                warn "[aur] Asset still not available after $RETRIES attempts. This is normal if GitHub CDN is slow."
                                if ! have_tty; then
                                    err "[aur] Asset $wait_url is still unavailable in non-interactive mode; verify the release URL or rerun with --no-wait / NO_WAIT=1."
                                    exit 1
                                fi
                                printf '[aur] Please check the asset URL in your browser: %s\n' "$wait_url" >&2
                                printf 'If the asset is available, you can continue. If not, wait a bit longer and refresh the page.\n' >&2
                                prompt "Press Enter to continue when the asset is available (or Ctrl+C to abort)..." _
                            fi
                        fi
                    done
                fi
            fi
        fi
    else
        # gh is optional: it only uploads. An asset uploaded by hand is enough.
        : "${dry_run:=0}"
        if (( ! dry_run )); then
            _aur_check_release_remote_tag "$RELEASE_TAG" || return 1
        fi
        if (( asset_status == 2 || offline_probe_skip )); then
            : # The warning above is the dry-run report. A real run already exited.
        elif (( asset_exists == 1 )); then
            log "[aur] Release asset found at $TARBALL_URL."
        elif (( dry_run )); then
            warn "[aur] (dry run) Release asset not found at $TARBALL_URL and GitHub CLI (gh) is not installed. A real run stops here until $TARBALL and $TARBALL$SIGNATURE_EXT are uploaded."
        else
            "$prepare_recipe" || return 1
            err "[aur] ERROR: Release asset not found at $TARBALL_URL. GitHub CLI (gh) not available for automatic upload."
            local upload_dir
            upload_dir=$(mktemp -d "$out/.aurgen-upload.XXXXXX") || exit 1
            if ! cp -- "$out/$TARBALL" "$out/$TARBALL$SIGNATURE_EXT" "$upload_dir/"; then
                rm -f -- "$upload_dir/$TARBALL" "$upload_dir/$TARBALL$SIGNATURE_EXT"
                rmdir -- "$upload_dir"
                err "[aur] Could not save both files for manual upload."
                exit 1
            fi
            printf 'Please install GitHub CLI (gh) or manually upload %q and %q to the GitHub release page.\n' "$upload_dir/$TARBALL" "$upload_dir/$TARBALL$SIGNATURE_EXT"
            printf 'After uploading both files, re-run %s aur\n' "$(aurgen_next_cmd)"
            exit 1
        fi
    fi
    if (( ! assets_uploaded )); then
        if (( asset_exists && ! dry_run )); then
            aur_verify_published_assets || return 1
        fi
        "$prepare_recipe" || return 1
        # --push-tag with a reused pair: a failed check above leaves the remote untouched.
        if (( asset_exists && ! dry_run )) && [[ "${AURGEN_PUSH_TAG_CLI:-0}" == 1 ]]; then
            AURGEN_PUSH_TAG=1 aur_require_remote_tag "$RELEASE_TAG" || return 1
        fi
    fi
}

# Dynamic scope contract with mode_aur: reads asset_exists, assets_uploaded, RELEASE_TAG, out, TARBALL.
_aur_report_release_result() {
    if (( asset_exists == 0 )); then
        if (( dry_run )); then
            printf '(dry run) No upload was performed.\n'
        elif command -v gh > /dev/null 2>>"$AURGEN_ERROR_LOG"; then
            printf 'Assets have been automatically uploaded to GitHub release %s.\n' "$RELEASE_TAG"
        else
            set_signature_ext
            printf 'Now push the git tag and upload %q and %q to the GitHub release page.\n' "$out/$TARBALL" "$out/$TARBALL$SIGNATURE_EXT"
        fi
    else
        if (( ${assets_uploaded:-0} )); then
            printf 'Uploaded to existing GitHub release %s.\n' "$RELEASE_TAG" >&2
        else
            printf 'Assets already exist on GitHub release %s. No upload was performed.\n' "$RELEASE_TAG" >&2
        fi
    fi
}

_aur_print_json() {
    local pkg="$1" ver="$2" tag="$3" url="$4" rel="$5" dry="$6"
    shift 6
    local -a uploaded=("$@")
    local i dry_json="false"
    (( dry )) && dry_json="true"
    printf '{"package": "%s", "version": "%s", "release_tag": "%s", "tarball_url": "%s", "release": "%s", "uploaded": [' \
        "$(_aurgen_json_escape "$pkg")" \
        "$(_aurgen_json_escape "$ver")" \
        "$(_aurgen_json_escape "$tag")" \
        "$(_aurgen_json_escape "$url")" \
        "$(_aurgen_json_escape "$rel")"
    for (( i = 0; i < ${#uploaded[@]}; i++ )); do
        (( i > 0 )) && printf ', '
        printf '"%s"' "$(_aurgen_json_escape "${uploaded[$i]}")"
    done
    printf '], "dry_run": %s}\n' "$dry_json"
}

_aur_prepare_release_sources() {
    # makepkg must use the pair selected for this release, even with a shared source cache.
    local -x SRCDEST="$out"
    warn_dropped_sources aur "${PKGBUILD0:-}"
    update_source_array_in_pkgbuild "$PKGBUILD" "$TARBALL_URL" "${TARBALL_URL}${SIGNATURE_EXT}" || return 1
    log "[aur] Set tarball URL in source array in PKGBUILD (single authoritative update)."
    if [[ -n "${GPG_KEY_ID:-}" ]]; then
        write_validpgpkeys "$PKGBUILD" "$GPG_KEY_ID" || return 1
    fi
    if ! grep -q '^b2sums=' "$PKGBUILD"; then
        printf "b2sums=('SKIP' 'SKIP')\n" >> "$PKGBUILD" || return 1
        log "[aur] Added missing b2sums=('SKIP' 'SKIP') to PKGBUILD."
    fi
    update_checksums || return 1
    # Only the sources are checked here: the host's architecture and a package already
    # built in PKGDEST must not reject a valid release. --verifysource exits before any
    # build, so --force leaves a cached package untouched.
    if (( ! dry_run )) && ! (cd "$out" && _in_makepkg_env makepkg --verifysource --ignorearch --force); then
        err "[aur] makepkg could not verify the release archive and signature."
        return 1
    fi
}

# Symlink local sources from <src-dir> into <dst-dir> for archive checksum updates.
_aur_stage_archive_local_sources() {
    local out_abs="$1" src_tmp="$2" entries="" varname entry name
    _link_local() {
        local f="$1"
        [[ -n "$f" && "$f" != /* && "$f" != .. && "$f" != ../* && "$f" != */../* && "$f" != */.. ]] || return 0
        [[ -e "$out_abs/$f" && ! -e "$src_tmp/$f" ]] || return 0
        if [[ "$f" == */* ]]; then
            mkdir -p -- "$src_tmp/${f%/*}" || return 1
        fi
        ln -s -- "$out_abs/$f" "$src_tmp/$f" || return 1
    }
    for name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        _link_local "$name" || return 1
    done
    # makepkg refuses a PKGBUILD whose install= file is not beside it.
    for name in "$out_abs/${PKG_INSTALL:-}" "$out_abs"/*.install; do
        [[ ! -f "$name" ]] || _link_local "${name##*/}" || return 1
    done
    # The same holds for changelog= and for an install= file with another ending.
    if grep -Eqv "\.install[\"']?[[:space:]]*(#.*)?\$" < <(grep -E '^[[:space:]]*(install|changelog)=' "$PKGBUILD"); then
        while IFS= read -r name; do
            _link_local "$name" || return 1
        done < <(
            cd -- "$out_abs" 2>/dev/null && _in_makepkg_env makepkg --printsrcinfo -p "${PKGBUILD##*/}" 2>/dev/null |
                sed -nE 's/^[[:space:]]*(install|changelog) = //p'
        )
    fi
    if entries=$(_aur_pkgbuild_source_entries "$PKGBUILD" "${PKGNAME:-}" "${PKGVER:-}" 2>/dev/null); then
        while IFS=$'\t' read -r varname entry; do
            [[ -n "$varname" && "$varname" != url ]] || continue
            [[ "$entry" != *://* && "$entry" != *lp:* ]] || continue
            name="${entry%%::*}"
            _link_local "$name" || return 1
        done <<< "$entries"
    else
        # Fallback for recipes with syntax the static parser does not evaluate.
        while IFS= read -r entry; do
            [[ -n "$entry" && "$entry" != *://* && "$entry" != *lp:* ]] || continue
            name="${entry%%::*}"
            _link_local "$name" || return 1
        done < <(
            cd -- "$out_abs" 2>/dev/null && makepkg --printsrcinfo 2>/dev/null | awk '
                /^[[:space:]]*source(_[a-zA-Z0-9_]+)?[[:space:]]*=/ {
                    sub(/^[^=]*=[[:space:]]*/, "")
                    print
                }
            '
        )
    fi
}

# Download archive sources in an isolated temp directory so neither a shared SRCDEST nor
# stale tarballs left in aur/ can be reused, while symlinking local sources beside PKGBUILD
# and leaving any user files in aur/ untouched.
_aur_update_archive_checksums() {
    if (( ${dry_run:-0} )); then
        update_checksums
        return $?
    fi
    local out_abs="$out"
    [[ "$out_abs" == /* ]] || out_abs="$PWD/$out_abs"
    (
        # Wrap updpkgsums so update_checksums (and any test stub for it) still runs,
        # while the real updpkgsums runs inside a fresh temp dir with an empty SRCDEST.
        # shellcheck disable=SC2329 # Invoked indirectly by update_checksums
        updpkgsums() {
            local src_tmp="" status=0
            src_tmp=$(mktemp -d "${TMPDIR:-/tmp}/aurgen-archive-sums.XXXXXX") || {
                err "[aur] Could not create a temporary directory for archive checksums."
                return 1
            }
            [[ "$src_tmp" == /* ]] || src_tmp="$PWD/$src_tmp"
            (
                trap 'rm -rf -- "$src_tmp"' EXIT
                trap 'exit 129' HUP
                trap 'exit 130' INT
                trap 'exit 143' TERM
                _aur_stage_archive_local_sources "$out_abs" "$src_tmp" || exit 1
                cp -pT -- "$PKGBUILD" "$src_tmp/PKGBUILD" || exit 1
                (cd -- "$src_tmp" && SRCDEST="$src_tmp" command updpkgsums "$@") || exit 1
                cp -T -- "$src_tmp/PKGBUILD" "$PKGBUILD" || exit 1
            ) || status=$?
            rm -rf -- "$src_tmp"
            return "$status"
        }
        update_checksums
    )
}

# mode_aur holds the output lock until the recipe is ready and publication succeeds.
_aur_prepare_recipe() {
    : "${dry_run:=0}"
    if [[ "$source_kind" == "release" ]]; then
        _aur_prepare_release_sources || return 1
    else
        # Refresh a hand-written hook left in the preview directory before comparing it.
        copy_install_for_makepkg "$PKGBUILD" || return 1
        # An archive clears template keys. A signed tag pins its verified signer.
        write_validpgpkeys "$PKGBUILD" "$tag_signer" || return 1
        if (( ! dry_run )) && [[ "$source_kind" != "archive" ]]; then
            aur_require_remote_tag "$RELEASE_TAG" "$verified_tag_oid" || return 1
            # Hash package.local_sources from aur/ without cloning the signed tag.
            pin_local_source_sums "$PKGBUILD" || return 1
        fi
        if [[ "$source_kind" == "archive" ]]; then
            _aur_update_archive_checksums || return 1
        fi
    fi

    # Keep the published pkgrel when only the proposed bump differs.
    if [[ -n "$published_pkgbuild" && -f "$published_pkgbuild" && "${OLD_EPOCH:-0}" == "${NEW_EPOCH:-0}" && "$OLD_PKGVER" == "$PKGVER" && -n "$OLD_PKGREL" ]]; then
        if [[ "${AURGEN_BUMP_PKGREL:-0}" == 1 ]]; then
            log "[aur] AURGEN_BUMP_PKGREL=1: bumping pkgrel although the PKGBUILD may be unchanged"
        elif aur_pkgbuild_unchanged "$PKGBUILD" "$published_pkgbuild" "$OLD_PKGREL" "$published_install_baseline"; then
            aur_set_pkgrel "$PKGBUILD" "$OLD_PKGREL" || return 1
            final_pkgrel="$OLD_PKGREL"
            log "[aur] PKGBUILD unchanged since the published release, keeping pkgrel=$OLD_PKGREL"
        fi
    fi
    generate_srcinfo
}

# --strict aur: refuse, before cleanup and before any tarball, signature or GitHub call, what a
# default run warns about or finds only after the upload: no local tag for PKGVER (the archive
# would fall back to HEAD), a VERSION bump without its tag (the older tag is packaged again), and
# with --deploy an AUR clone the deploy would refuse. bin/aurgen calls it before cleanup, so a
# refusal leaves aur/ (built packages included) as it was. It writes nothing to the AUR clone.
# Reads PKGBUILD0, PROJECT_ROOT, PKGNAME, deploy and dry_run; sets PKGVER.
aur_strict_preflight() {
    local file_ver="" aur_name="" hooks="" local_tag=""
    extract_pkgbuild_data || return 1
    if git -C "$PROJECT_ROOT" show-ref --verify --quiet "refs/tags/v${PKGVER}"; then
        local_tag="v${PKGVER}"
    elif git -C "$PROJECT_ROOT" show-ref --verify --quiet "refs/tags/${PKGVER}"; then
        local_tag="${PKGVER}"
    else
        err "[aur] --strict: no local tag v${PKGVER} or ${PKGVER}; tag the release first: git tag -a v${PKGVER} -m 'v${PKGVER}'"
        return 1
    fi
    if (( ! ${dry_run:-0} )); then
        _aur_check_release_remote_tag "$local_tag" || return 1
    fi
    if [[ -f "$PROJECT_ROOT/VERSION" ]]; then
        file_ver="$(tr -d '[:space:]' < "$PROJECT_ROOT/VERSION")" || return 1
    fi
    if [[ -n "$file_ver" && "$file_ver" != "$PKGVER" ]] &&
        [[ "$file_ver" =~ ^[A-Za-z0-9._+]+$ || "$file_ver" =~ ^[0-9][A-Za-z0-9._+-]*-[A-Za-z0-9._+]+$ ]]; then
        if ! command -v vercmp >/dev/null 2>&1; then
            err "[aur] --strict: vercmp not found; it compares VERSION ($file_ver) with pkgver $PKGVER. Install it with: sudo pacman -S pacman"
            return 1
        fi
        if [[ "$file_ver" == *-* ]] && aurgen_pkgver_newer "${file_ver//-/}" "$PKGVER"; then
            err "[aur] --strict: VERSION says $file_ver, which contains '-' (invalid in makepkg pkgver, so hyphenated tags are skipped and $PKGVER would be packaged); set VERSION to ${file_ver//-/} and tag v${file_ver//-/}, or omit --strict to package $PKGVER"
            return 1
        fi
        if aurgen_pkgver_newer "$file_ver" "$PKGVER"; then
            err "[aur] --strict: VERSION says $file_ver but the latest tag packages $PKGVER; tag the new version first: git tag -a v$file_ver -m 'v$file_ver'"
            return 1
        fi
    fi
    (( ${deploy:-0} )) || return 0
    if [[ ! -f "${LIB_INSTALL_DIR:-}/aur-integration.sh" ]]; then
        err "[aur] --strict --deploy: the AUR integration library is missing; cannot check the AUR clone"
        return 1
    fi
    # shellcheck disable=SC1091
    . "$LIB_INSTALL_DIR/aur-integration.sh" || return 1
    load_aur_integration_config || return 1
    # The deploy names its clone after this run's .SRCINFO, which keeps PKGBUILD.0's pkgbase and
    # pkgname; a previous run's .SRCINFO does not decide it, and cleanup removes it.
    aur_recipe_package_base "$PKGBUILD0" aur_name "" hooks || return 1
    aur_deploy_preflight "$aur_name" "$PKGBUILD0" <(printf '%s\n' "$hooks") || {
        err "[aur] --strict --deploy: the AUR clone is not ready; nothing was built, signed or uploaded"
        return 1
    }
}

mode_aur() {
    local json_fd=""
    if (( ${AURGEN_JSON:-0} )); then
        exec {json_fd}>&1 1>&2
    fi
    log "${SILVER}[aur] Prepare for AUR upload: creates tarball, GPG signature, and PKGBUILD for release.${RESET}"
    local out="${OUT_DIR:-$AUR_DIR}"
    local lock_fd="${_AURGEN_LOCK_FD:-}"
    _AURGEN_LOCK_FD=""
    _aur_release_lock() {
        [[ -n "${lock_fd:-}" ]] || return 0
        exec {lock_fd}>&-
        lock_fd=""
    }
    # Release URLs and gh --repo use the repository, not the Arch package name.
    local repo_name="${REPO_NAME:-$PKGNAME}"
    # A changelog tool's notes replace --generate-notes; check the file before any side effect.
    if [[ -n "${AURGEN_RELEASE_NOTES_FILE:-}" && ( ! -f "$AURGEN_RELEASE_NOTES_FILE" || ! -r "$AURGEN_RELEASE_NOTES_FILE" ) ]]; then
        _aur_release_lock
        err "[aur] AURGEN_RELEASE_NOTES_FILE is not a readable file: $AURGEN_RELEASE_NOTES_FILE"
        return 1
    fi
    # aurgen_init loads the generator for every aur run; direct callers may bring only a template.
    if declare -F pkgbuild0_refuse_placeholder >/dev/null; then
        pkgbuild0_refuse_placeholder aur || { _aur_release_lock; return 1; }
    fi
    if [[ -f "${LIB_INSTALL_DIR:-}/aur-integration.sh" ]]; then
        # shellcheck disable=SC1091
        . "$LIB_INSTALL_DIR/aur-integration.sh"
        load_aur_integration_config || { _aur_release_lock; return 1; }
    fi
    extract_pkgbuild_data || { _aur_release_lock; exit 1; }

    # release publishes a signed asset. archive and signed-tag point at the tag.
    local source_kind="${PKG_SOURCE:-release}" RELEASE_TAG="" tag_signer="" verified_tag_oid=""
    case "$source_kind" in
        release) ;;
        archive|signed-tag)
            RELEASE_TAG="$(version_tag_name)"
            _aur_validate_recipe_source_tag "$PKGBUILD0" "$source_kind" "$RELEASE_TAG" || { _aur_release_lock; return 1; }
            # A real run pushes in aur_require_remote_tag, armed by bin/aurgen's AURGEN_PUSH_TAG=1.
            if [[ "${AURGEN_PUSH_TAG_CLI:-0}" == 1 ]]; then
                aur_check_push_tag "$RELEASE_TAG" || { _aur_release_lock; return 1; }
            fi
            ;;
        *)
            _aur_release_lock
            err "[aur] Unknown package.source: $source_kind"
            exit 1
            ;;
    esac
    # A --build-only --nocheck build never runs check().
    local check_make=1
    if [[ "${build_only:-0}" == 1 && "${nocheck:-0}" == 1 ]]; then
        check_make=0
    elif [[ "$source_kind" != archive ]]; then
        aur_check_make_targets
    fi
    if [[ "$source_kind" == "signed-tag" ]]; then
        _aur_verify_signed_tag "$RELEASE_TAG" tag_signer verified_tag_oid || { _aur_release_lock; return 1; }
    fi

    # Keep the lock inode. Unlinking it lets a second run create a new file and pass flock.
    if [[ -z "$lock_fd" ]]; then
        [[ -d "$out" ]] || mkdir -p "$out" || exit 1
        exec {lock_fd}>>"$out/.aurgen.lock"
        if ! aurgen_lock_output "$lock_fd" "$out/.aurgen.lock"; then
            exec {lock_fd}>&-
            err "[aur] Another process is already updating PKGBUILD. Aborting."
            exit 1
        fi
    fi

    # Dynamic scope contract across _aur_* helpers and aur_upload_assets.
    # shellcheck disable=SC2034
    local RELEASE_COMMIT="" TARBALL_URL="" OLD_EPOCH="" OLD_PKGVER="" OLD_PKGREL="" NEW_EPOCH="" aur_clone="" \
        published_pkgbuild="" published_install_baseline="" asset_exists=0 assets_uploaded=0 release_state="none"
    # shellcheck disable=SC2034
    local -a uploaded_assets=()

    if [[ "$source_kind" == "release" ]]; then
        # shellcheck disable=SC2034 # read by _aur_* helpers and aur_upload_assets via dynamic scope
        local -r TARBALL="${PKGNAME}-${PKGVER}.tar.gz"
        _aur_prepare_release_archive || { _aur_release_lock; return 1; }
    elif [[ "$source_kind" == "archive" ]]; then
        _aur_prepare_archive_source "$check_make" || { _aur_release_lock; return 1; }
    fi

    _aur_resolve_published_version || return 1

    # pkgrel bump and PKGBUILD rewrite run under the active .aurgen.lock.
    local NEW_PKGREL
    cp -f "$PKGBUILD0" "$PKGBUILD" || { exec {lock_fd}>&-; exit 1; }
    log "[aur] PKGBUILD.0 copied to PKGBUILD. (locked)"
    NEW_EPOCH=$(_aur_pkgbuild_epoch "$PKGBUILD") || { exec {lock_fd}>&-; exit 1; }
    NEW_PKGREL=$(aur_next_pkgrel "$OLD_PKGVER" "$OLD_PKGREL" "$PKGVER" "$OLD_EPOCH" "$NEW_EPOCH") || { exec {lock_fd}>&-; exit 1; }
    if [[ -n "$OLD_PKGVER" && -n "$OLD_PKGREL" ]]; then
        if [[ "${OLD_EPOCH:-0}" == "${NEW_EPOCH:-0}" && "$OLD_PKGVER" == "$PKGVER" ]]; then
            log "[aur] pkgver unchanged (${NEW_EPOCH:+${NEW_EPOCH}:}$PKGVER), bumping pkgrel to $NEW_PKGREL. (locked)"
        else
            log "[aur] pkgver changed (${OLD_EPOCH:+${OLD_EPOCH}:}$OLD_PKGVER -> ${NEW_EPOCH:+${NEW_EPOCH}:}$PKGVER), setting pkgrel to 1. (locked)"
        fi
    else
        log "[aur] No published version found, setting pkgrel to 1. (locked)"
    fi
    if ! aur_set_pkgrel "$PKGBUILD" "$NEW_PKGREL"; then
        exec {lock_fd}>&-
        exit 1
    fi

    local final_pkgrel="$NEW_PKGREL"
    if [[ "$source_kind" == "release" ]]; then
        _aur_publish_release_assets _aur_prepare_recipe || { _aur_release_lock; return 1; }
    else
        _aur_prepare_recipe || { _aur_release_lock; return 1; }
    fi
    if (( ! dry_run )); then
        aur_save_install_baseline "$out" || { _aur_release_lock; return 1; }
    fi
    # shellcheck disable=SC2034 # Read by bin/aurgen failure recovery handler
    _AURGEN_ARTIFACTS_COMMITTED=1
    exec {lock_fd}>&-
    log "[aur] Preparation complete."
    if [[ "$source_kind" == "release" ]]; then
        _aur_report_release_result
    else
        log "[aur] package.source=${source_kind}: skipped release tarball and asset upload."
    fi
    aur_print_copy_steps
    if [[ -f "$out/PKGBUILD.prev" && -f "$out/PKGBUILD" ]] && ! cmp -s "$out/PKGBUILD.prev" "$out/PKGBUILD"; then
        log "[aur] Changes since the previous PKGBUILD: diff -u ${out#"$PROJECT_ROOT"/}/PKGBUILD.prev ${out#"$PROJECT_ROOT"/}/PKGBUILD"
    fi
    # install_pkg prints the Next: command, which stays the last line.
    install_pkg "aur" || exit $?
    if (( ${AURGEN_JSON:-0} )); then
        local epoch_line written_epoch="" written_version=""
        epoch_line=$(awk '/^[[:space:]]*epoch[[:space:]]*=/ { line=$0; sub(/^[^=]*=/, "", line); print line; exit }' "$PKGBUILD")
        if [[ -n "$epoch_line" ]]; then
            written_epoch=$(_pkgbuild_trim_ws "$(_pkgbuild_unquote_pair "$(_pkgbuild_strip_comment "$epoch_line")")")
        fi
        written_version="${written_epoch:+${written_epoch}:}${PKGVER}-${final_pkgrel}"
        _aur_print_json "${PKGNAME:-}" "$written_version" "$RELEASE_TAG" "$TARBALL_URL" "$release_state" "${dry_run:-0}" \
            ${uploaded_assets[@]+"${uploaded_assets[@]}"} >&"$json_fd"
        exec 1>&"$json_fd" {json_fd}>&-
    fi
}
