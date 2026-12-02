#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Both upload tests use the same on-disk model of a GitHub release.
install_release_gh() {
    cat >| "$1" <<'EOF'
#!/bin/bash
set -eu
printf '%s\n' "$*" >> "$GH_LOG"
if [[ "$1 $2" == "auth status" ]]; then
    exit "${GH_AUTH_FAIL:-0}"
fi
[[ "$1" == release ]] || exit 1
action="$2" tag="$3"
release="$GH_STATE/$tag"
shift 3
repo="" fields="" query="" draft=false clobber=0 pattern="" output=""
files=()
while (( $# )); do
    case "$1" in
        --repo) repo="$2"; shift 2 ;;
        --json) fields="$2"; shift 2 ;;
        --draft) draft=true; shift ;;
        --clobber) clobber=1; shift ;;
        --pattern) pattern="$2"; shift 2 ;;
        --output) output="$2"; shift 2 ;;
        --notes-file) cp -- "$2" "$GH_LOG.notes"; shift 2 ;;
        -q) query="$2"; shift 2 ;;
        --title|--target) shift 2 ;;
        --generate-notes|--yes) shift ;;
        -*) exit 2 ;;
        *) files+=("$1"); shift ;;
    esac
done
[[ "$repo" == example/demo ]] || { echo "Expected --repo example/demo" >&2; exit 2; }
case "$action" in
    view)
        if [[ -n "$fields" && -n "${GH_JSON_FAIL_FROM:-}" ]]; then
            count=0
            [[ ! -f "$GH_STATE/json.count" ]] || read -r count < "$GH_STATE/json.count"
            echo "$((count + 1))" > "$GH_STATE/json.count"
            (( count + 1 < GH_JSON_FAIL_FROM )) || exit 1
        fi
        [[ -d "$release/assets" ]] || exit 1
        if [[ "$fields" == *isDraft* ]]; then cat "$release/draft"; fi
        if [[ "$fields" == *assets* ]]; then
            for file in "$release/assets/"*; do
                [[ -f "$file" ]] || continue
                name="${file##*/}"
                state=uploaded
                [[ ! -e "$release/$name.starter" ]] || state=starter
                if [[ "$query" == *'@tsv'* ]]; then
                    printf '%s\t%s\n' "$name" "$state"
                else
                    echo "$name"
                fi
            done
        fi
        ;;
    create|upload)
        if [[ "$action" == create ]]; then
            [[ ! -d "$release" ]] || exit 1
            mkdir -p "$release/assets"
            # gh stages all file arguments in a draft and discards it on failure.
            echo true > "$release/draft"
            if [[ "$draft" == false ]] && (( ${#files[@]} )); then
                trap 'if (( $? )) && [[ "${GH_FAIL_DRAFT_CLEANUP:-0}" == 0 ]]; then rm -r -- "$release"; fi' EXIT
            fi
        fi
        [[ -d "$release/assets" ]] || exit 1
        echo "$tag" >> "$GH_LOG.actions"
        for file in "${files[@]}"; do
            name="${file##*/}"
            echo "$name" >> "$GH_LOG.actions"
            if [[ "$name" == "${GH_CONCURRENT_ASSET:-}" ]]; then cp -- "$file" "$release/assets/$name"; fi
            if [[ -f "$release/assets/$name" ]]; then
                (( clobber )) || exit 1
                rm -f -- "$release/assets/$name" "$release/$name.starter"
            fi
            # A failed clobber can remove the original and leave an incomplete asset.
            if [[ "$name" == "${GH_FAIL_UPLOAD:-}" && ! -e "$GH_STATE/upload-failed" ]]; then
                touch "$GH_STATE/upload-failed" "$release/assets/$name" "$release/$name.starter"
                echo "Upload failed for $name" >&2
                exit 1
            fi
            if [[ -e "$GH_STATE/upload-failed" && "$name" == "${GH_FAIL_RESTORE:-}" ]]; then exit 1; fi
            cp -- "$file" "$release/assets/$name"
            if [[ -e "$GH_STATE/upload-failed" && "$name" == "${GH_LOSE_RESTORE_REPLY:-}" ]]; then exit 1; fi
        done
        if [[ "$action" == create ]]; then echo "$draft" > "$release/draft"; fi
        ;;
    download)
        [[ -f "$release/assets/$pattern" && "$pattern" != "${GH_FAIL_DOWNLOAD:-}" ]] || exit 1
        if [[ "$output" == - ]]; then
            cat "$release/assets/$pattern"
        else
            cp -- "$release/assets/$pattern" "$output"
        fi
        ;;
    delete-asset)
        rm -- "$release/assets/${files[0]}"
        rm -f -- "$release/${files[0]}.starter"
        ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$1"
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-aur-upload.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export TMPDIR="$tmp/tmp" GH_STATE="$tmp/remote" GH_LOG="$tmp/gh.log"
export AUR_DIR="$tmp/local" PROJECT_ROOT="$tmp" RELEASE_TAG=1.0.0 GH_USER=example
export TARBALL=demo-1.0.0.tar.gz
export TARBALL_URL="https://github.com/example/demo/releases/download/$RELEASE_TAG/$TARBALL"
export AURGEN_ERROR_LOG="$tmp/err.log" AURGEN_LOG="$tmp/out.log" color_enabled=0 DEBUG_LEVEL=0
unset OUT_DIR AURGEN_RELEASE_NOTES_FILE AURGEN_OVERWRITE_ASSETS AURGEN_JSON ascii_armor
stub="$tmp/bin"
mkdir -p "$stub" "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$TMPDIR" "$AUR_DIR" "$GH_STATE"
install_release_gh "$stub/gh"
printf '#!/bin/bash\nexit 22\n' > "$stub/curl"
chmod +x "$stub/curl"
sig="$TARBALL.sig"
printf 'new archive\n' > "$AUR_DIR/$TARBALL"
printf 'new signature\n' > "$AUR_DIR/$sig"
remote="$GH_STATE/$RELEASE_TAG"
assets="$remote/assets"

fail() {
    echo "$1" >&2
    cat "$tmp/upload.err" "$GH_LOG" >&2
    exit 1
}

reset_release() {
    rm -rf -- "$remote"
    rm -f -- "$GH_STATE/upload-failed" "$GH_STATE/json.count"
    if [[ "${1:-}" == existing ]]; then
        mkdir -p "$assets"
        echo false > "$remote/draft"
        echo unrelated > "$assets/other.zip"
    fi
}

run_upload() {
    : > "$GH_LOG"
    (
        cd "$tmp" || exit 1
        export PATH="$stub:$PATH"
        export asset_exists=0
        [[ ! -f "$assets/$TARBALL" ]] || asset_exists=1
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        aur_upload_assets demo
    ) > "$tmp/upload.out" 2> "$tmp/upload.err" < /dev/null
}

expect_upload_failure() {
    if run_upload; then fail "upload unexpectedly succeeded"; fi
    if grep -Eq 'Asset\(s\) (uploaded|overwritten)\.|\[FATAL\]' "$tmp/upload.out" "$tmp/upload.err"; then
        fail "failed upload reported success or triggered the ERR trap"
    fi
}

reset_release existing
GH_FAIL_UPLOAD="$TARBALL" expect_upload_failure
grep -Fq "Failed to upload \"$TARBALL\" to GitHub release" "$tmp/upload.err" || fail "missing tarball upload error"
[[ ! -e "$assets/$TARBALL" && ! -e "$assets/$sig" ]] || fail "failed upload left a partial asset"

run_upload || fail "upload to existing release failed"
cmp -s "$AUR_DIR/$TARBALL" "$assets/$TARBALL" || fail "existing release lacks the new archive"
cmp -s "$AUR_DIR/$sig" "$assets/$sig" || fail "existing release lacks the new signature"
grep -Fq 'Asset(s) uploaded.' "$tmp/upload.out" || fail "successful upload omitted the success line"
if grep -Fq 'release create' "$GH_LOG"; then fail "existing release invoked release create"; fi

reset_release existing
GH_CONCURRENT_ASSET="$TARBALL" expect_upload_failure
cmp -s "$AUR_DIR/$TARBALL" "$assets/$TARBALL" || fail "rollback removed another publisher's identical upload"

reset_release existing
echo 'old archive' > "$assets/$TARBALL"
touch "$assets/$sig" "$remote/$sig.starter"
AURGEN_OVERWRITE_ASSETS=1 expect_upload_failure
if grep -Fq -- '--clobber' "$GH_LOG"; then fail "started replacing assets while the signature was incomplete"; fi
[[ "$(< "$assets/$TARBALL")" == 'old archive' && -e "$remote/$sig.starter" ]] || fail "changed assets during an incomplete upload"

reset_release
GH_JSON_FAIL_FROM=2 run_upload || fail "release creation required a second release lookup"
grep -Eq '^release create .*--generate-notes' "$GH_LOG" || fail "release creation omitted generated notes"
[[ "$(< "$remote/draft")" == false ]] || fail "complete draft was not published"
cmp -s "$AUR_DIR/$TARBALL" "$assets/$TARBALL" || fail "published release lacks the new archive"
cmp -s "$AUR_DIR/$sig" "$assets/$sig" || fail "published release lacks the new signature"

for failed in "$TARBALL" "$sig"; do
    reset_release
    GH_FAIL_UPLOAD="$failed" expect_upload_failure
    grep -Fq "Upload failed for $failed" "$tmp/upload.err" || fail "missing upload error for $failed"
    [[ ! -e "$remote" ]] || fail "failed creation left a release for $failed"
done
run_upload || fail "could not retry after the failed draft was discarded"

reset_release
GH_FAIL_UPLOAD="$sig" GH_FAIL_DRAFT_CLEANUP=1 expect_upload_failure
[[ "$(< "$remote/draft")" == true ]] || fail "signature upload failure exposed a partial release"
cmp -s "$AUR_DIR/$TARBALL" "$assets/$TARBALL" || fail "the archive was not staged in the draft"
AURGEN_OVERWRITE_ASSETS=1 expect_upload_failure
if grep -Eq '^release (upload|edit|create) ' "$GH_LOG"; then fail "a retry changed an existing draft"; fi

reset_release existing
echo 'old archive' > "$assets/$TARBALL"
echo 'old signature' > "$assets/$sig"
AURGEN_OVERWRITE_ASSETS=1 GH_FAIL_DOWNLOAD="$sig" expect_upload_failure
if grep -Fq 'release upload' "$GH_LOG"; then fail "started replacement before both backups were saved"; fi

AURGEN_OVERWRITE_ASSETS=1 GH_FAIL_UPLOAD="$sig" expect_upload_failure
[[ "$(< "$assets/$TARBALL")" == 'old archive' && "$(< "$assets/$sig")" == 'old signature' ]] || fail "failed overwrite did not restore both originals"
[[ "$(< "$assets/other.zip")" == unrelated && "$(< "$remote/draft")" == false ]] || fail "rollback changed an unrelated asset or release visibility"

rm -f -- "$GH_STATE/upload-failed"
AURGEN_OVERWRITE_ASSETS=1 GH_FAIL_UPLOAD="$sig" GH_LOSE_RESTORE_REPLY="$TARBALL" expect_upload_failure
[[ "$(< "$assets/$TARBALL")" == 'old archive' && "$(< "$assets/$sig")" == 'old signature' ]] || fail "lost response interrupted recovery"
if grep -Fq 'Manual recovery required' "$tmp/upload.err"; then fail "reported an already restored asset after a lost response"; fi

# The missing signature must still be absent after a confirmed overwrite fails.
reset_release existing
echo 'old archive' > "$assets/$TARBALL"
AURGEN_OVERWRITE_ASSETS=1 GH_FAIL_UPLOAD="$sig" expect_upload_failure
[[ "$(< "$assets/$TARBALL")" == 'old archive' && ! -e "$assets/$sig" ]] || fail "rollback did not restore the original archive-only release"

# The reverse partial pair also needs consent, and rollback must remove the new archive.
reset_release existing
cp -- "$AUR_DIR/$sig" "$AUR_DIR/$TARBALL.asc"
echo 'old armored signature' > "$assets/$TARBALL.asc"
ascii_armor=1 expect_upload_failure
if grep -Fq 'release upload' "$GH_LOG"; then fail "replaced an existing signature without confirmation"; fi
ascii_armor=1 AURGEN_OVERWRITE_ASSETS=1 GH_FAIL_UPLOAD="$TARBALL.asc" expect_upload_failure
[[ ! -e "$assets/$TARBALL" && "$(< "$assets/$TARBALL.asc")" == 'old armored signature' ]] || fail "rollback did not restore the original signature-only release"

reset_release existing
echo 'old archive' > "$assets/$TARBALL"
echo 'old signature' > "$assets/$sig"
AURGEN_OVERWRITE_ASSETS=1 GH_FAIL_UPLOAD="$sig" GH_FAIL_RESTORE="$TARBALL" expect_upload_failure
[[ "$(< "$assets/$sig")" == 'old signature' ]] || fail "an archive restoration failure prevented signature recovery"
grep -Fq "Manual recovery required for \"$TARBALL\"" "$tmp/upload.err" || fail "missing archive recovery diagnostic"
if grep -Fq "Manual recovery required for \"$sig\"" "$tmp/upload.err"; then fail "reported a restored asset as needing recovery"; fi
backups=("$TMPDIR"/*/"$TARBALL")
[[ -f "${backups[0]}" && "$(< "${backups[0]}")" == 'old archive' ]] || fail "original archive was not retained"
grep -Fq "${backups[0]}" "$tmp/upload.err" || fail "missing original archive recovery path"

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/modes/aur.sh
source "$ROOT/lib/modes/aur.sh"

export PKGBUILD="$tmp/PKGBUILD"
printf 'pkgname=demo\ninstall=demo.install\n' >| "$PKGBUILD"
aur_print_copy_steps >| "$tmp/copy.out"
if ! grep -F -q 'PKGBUILD, .SRCINFO, and demo.install' "$tmp/copy.out"; then
    echo "closing text omitted the install file"
    cat "$tmp/copy.out"
    exit 1
fi

printf 'pkgname=demo\n' >| "$PKGBUILD"
aur_print_copy_steps >| "$tmp/copy-plain.out"
if ! grep -F -q 'PKGBUILD and .SRCINFO to your local AUR git repository' "$tmp/copy-plain.out"; then
    echo "closing text without install= changed"
    cat "$tmp/copy-plain.out"
    exit 1
fi
if grep -F -q 'demo.install' "$tmp/copy-plain.out"; then
    echo "closing text named an install file that is not in the PKGBUILD"
    cat "$tmp/copy-plain.out"
    exit 1
fi
