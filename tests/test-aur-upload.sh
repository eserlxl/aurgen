#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Both upload tests use the same on-disk model of a GitHub release.
install_release_gh() {
    cat >| "$1" <<'EOF' || return 1
#!/bin/bash
set -eu
printf '%s\n' "$*" >> "$GH_LOG"
if [[ "$1 $2" == "auth status" ]]; then
    exit "${GH_AUTH_FAIL:-0}"
fi
ensure_id() {
    local file="$1" last=0
    if [[ ! -f "$file" ]]; then
        [[ ! -f "$GH_STATE/last-id" ]] || read -r last < "$GH_STATE/last-id"
        echo "$((last + 1))" > "$GH_STATE/last-id"
        cp -- "$GH_STATE/last-id" "$file"
    fi
    cat "$file"
}
# Answer with the asset object, or with the caller's -q projection of it, as gh api does.
respond_asset() {
    local asset
    asset=$(printf '{"id":%s,"name":"%s","state":"%s"}' "$2" "$1" "$3")
    if [[ -n "$query" ]]; then jq -r "$query" <<< "$asset"; else printf '%s\n' "$asset"; fi
}

action="" endpoint="" method=GET request_name="" accept=""
if [[ "$1" == api ]]; then
    shift
else
    [[ "$1" == release ]] || exit 1
    action="$2" tag="$3"
    release="$GH_STATE/$tag"
    shift 3
fi
repo="" fields="" query="" draft=false clobber=0 pattern="" output=""
files=()
while (( $# )); do
    case "$1" in
        https://*) endpoint="$1"; shift ;;
        --method) method="$2"; shift 2 ;;
        -H) [[ "$2" != "Accept: "* ]] || accept="${2#Accept: }"; shift 2 ;;
        --input) method=POST; files+=("$2"); shift 2 ;;
        -f) request_name="${2#name=}"; shift 2 ;;
        --silent) shift ;;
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
if [[ -n "$endpoint" ]]; then
    case "$endpoint" in
        https://uploads.github.com/repos/example/demo/releases/*/assets)
            [[ "$method" == POST && "${files[0]##*/}" == "$request_name" ]] || exit 2
            release_id="${endpoint%/assets}"
            for release in "$GH_STATE"/*; do
                [[ -f "$release/id" && "$(< "$release/id")" == "${release_id##*/}" ]] || continue
                tag="${release##*/}" action=upload
                break
            done
            ;;
        https://api.github.com/repos/example/demo/releases/assets/*)
            for id_file in "$GH_STATE"/*/*.id; do
                [[ -f "$id_file" && "$(< "$id_file")" == "${endpoint##*/}" ]] || continue
                release="${id_file%/*}"
                name="${id_file##*/}"
                name="${name%.id}"
                case "$method" in
                    DELETE)
                        if [[ -e "$GH_STATE/upload-failed" && "$name" == "${GH_REPLACE_BEFORE_DELETE:-}" ]]; then
                            # A publisher replaces the listed asset with identical bytes at a new ID.
                            rm -- "$id_file"
                            ensure_id "$id_file" > "$GH_STATE/concurrent-id"
                            exit 1
                        fi
                        rm -- "$release/assets/$name" "$id_file"
                        rm -f -- "$release/$name.starter"
                        ;;
                    GET)
                        [[ "$name" != "${GH_FAIL_DOWNLOAD:-}" ]] || exit 1
                        # GitHub serves the asset bytes only for the binary media type.
                        if [[ "$accept" == application/octet-stream ]]; then
                            cat "$release/assets/$name"
                        else
                            respond_asset "$name" "${endpoint##*/}" uploaded
                        fi
                        ;;
                    *) exit 2 ;;
                esac
                exit $?
            done
            exit 1
            ;;
        *) exit 2 ;;
    esac
elif [[ "$repo" != example/demo ]]; then
    echo "Expected --repo example/demo" >&2
    exit 2
fi
case "$action" in
    view)
        if [[ -n "$fields" && -n "${GH_JSON_FAIL_FROM:-}" ]]; then
            count=0
            [[ ! -f "$GH_STATE/json.count" ]] || read -r count < "$GH_STATE/json.count"
            echo "$((count + 1))" > "$GH_STATE/json.count"
            (( count + 1 < GH_JSON_FAIL_FROM )) || exit 1
        fi
        [[ -d "$release/assets" ]] || exit 1
        if [[ "$fields" == *databaseId* ]]; then
            case "$(< "$release/draft")" in
                true) echo draft; exit 0 ;;
                false) printf 'public\t%s\n' "$(ensure_id "$release/id")" ;;
                *) exit 1 ;;
            esac
        elif [[ "$fields" == *isDraft* ]]; then
            cat "$release/draft"
        fi
        if [[ "$fields" == *assets* ]]; then
            for file in "$release/assets/"*; do
                [[ -f "$file" ]] || continue
                name="${file##*/}"
                state=uploaded
                [[ ! -e "$release/$name.starter" ]] || state=starter
                if [[ "$query" == *apiUrl* ]]; then
                    printf '%s\t%s\t%s\n' "$name" "$state" "$(ensure_id "$release/$name.id")"
                elif [[ "$query" == *'@tsv'* ]]; then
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
            if [[ "$name" == "${GH_CONCURRENT_STARTER:-}" ]]; then
                echo 'other publisher' > "$release/assets/$name"
                touch "$release/$name.starter"
                ensure_id "$release/$name.id" > "$GH_STATE/concurrent-id"
            fi
            if [[ -f "$release/assets/$name" ]]; then
                (( clobber )) || exit 1
                rm -f -- "$release/assets/$name" "$release/$name.starter" "$release/$name.id"
            fi
            if [[ "$name" == "${GH_FAIL_UPLOAD:-}" && ! -e "$GH_STATE/upload-failed" ]]; then
                touch "$GH_STATE/upload-failed"
                if [[ "$action" == create ]]; then touch "$release/assets/$name" "$release/$name.starter"; fi
                echo "Upload failed for $name" >&2
                exit 1
            fi
            if [[ -e "$GH_STATE/upload-failed" && "$name" == "${GH_FAIL_RESTORE:-}" ]]; then exit 1; fi
            cp -- "$file" "$release/assets/$name"
            if [[ -e "$GH_STATE/upload-failed" && "$name" == "${GH_LOSE_RESTORE_REPLY:-}" ]]; then exit 1; fi
            if [[ "$method" == POST ]]; then
                state=uploaded
                if [[ "$name" == "${GH_INCOMPLETE_UPLOAD:-}" ]]; then
                    state=starter
                    touch "$release/$name.starter"
                fi
                respond_asset "$name" "$(ensure_id "$release/$name.id")" "$state"
            fi
            if [[ "$name" == "${GH_INTERRUPT_AFTER:-}" && ! -e "$GH_STATE/interrupted" ]]; then
                touch "$GH_STATE/interrupted"
                kill -s "${GH_SIGNAL:-TERM}" "$PPID"
            fi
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
        rm -f -- "$release/${files[0]}.starter" "$release/${files[0]}.id"
        ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$1"
}

release_write_attempted() {
    grep -Eq '^release (upload|create|edit|delete-asset) |^api (.* --input |--method DELETE )' "$GH_LOG"
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

set -uo pipefail

if ! tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-aur-upload.XXXXXX")" || [[ -z "$tmp" || "$tmp" == / || ! -d "$tmp" ]]; then
    echo "Failed to create temporary directory" >&2
    exit 1
fi
trap 'rm -rf -- "$tmp"' EXIT
SCRIPT="$(realpath -- "$0")" || exit 1
ROOT="$(dirname "$(dirname "$SCRIPT")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export TMPDIR="$tmp/tmp" GH_STATE="$tmp/remote" GH_LOG="$tmp/gh.log"
export AUR_DIR="$tmp/local" PROJECT_ROOT="$tmp" RELEASE_TAG=1.0.0 GH_USER=example
export TARBALL=demo-1.0.0.tar.gz
export TARBALL_URL="https://github.com/example/demo/releases/download/$RELEASE_TAG/$TARBALL"
export AURGEN_ERROR_LOG="$tmp/err.log" AURGEN_LOG="$tmp/out.log" color_enabled=0 DEBUG_LEVEL=0
unset ascii_armor
stub="$tmp/bin"
mkdir -p "$stub" "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$TMPDIR" "$AUR_DIR" "$GH_STATE" || exit 1
install_release_gh "$stub/gh" || exit 1
# Report a final 404 like curl -w: a bare exit 22 also covers a 403 or 503, which is not absence.
printf '#!/bin/bash\n[[ " $* " != *" -w "* ]] || printf "\\n404"\nexit 22\n' > "$stub/curl" || exit 1
chmod +x "$stub/curl" || exit 1
sig="$TARBALL.sig"
printf 'new archive\n' > "$AUR_DIR/$TARBALL" || exit 1
printf 'new signature\n' > "$AUR_DIR/$sig" || exit 1
remote="$GH_STATE/$RELEASE_TAG"
assets="$remote/assets"

fail() {
    echo "$1" >&2
    cat "$tmp/upload.err" "$GH_LOG" >&2
    exit 1
}

reset_release() {
    rm -rf -- "$remote"
    rm -f -- "$GH_STATE/upload-failed" "$GH_STATE/json.count" "$GH_STATE/interrupted"
    if [[ "${1:-}" == existing ]]; then
        mkdir -p "$assets"
        echo false > "$remote/draft"
        echo unrelated > "$assets/other.zip"
    fi
}

run_upload() {
    : > "$GH_LOG"
    : > "$GH_LOG.actions"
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

# An early refusal also leaves the original assets, so prove that the local archive went up,
# the local signature <sig-file> hit the injected failure, and only the backup of
# <restored-asset> was uploaded after it.
# Usage: expect_partial_rollback <sig-file> <restored-asset>
expect_partial_rollback() {
    local -a uploads=()
    [[ -e "$GH_STATE/upload-failed" ]] || fail "the overwrite never reached the injected upload failure for $1"
    mapfile -t uploads < <(sed -n 's/^api .* --input \(.*\) -f name=.*/\1/p' "$GH_LOG")
    [[ ${#uploads[@]} -eq 3 && "${uploads[0]}" == "$AUR_DIR/$TARBALL" && "${uploads[1]}" == "$AUR_DIR/$1" \
        && "${uploads[2]}" == "$TMPDIR"/*/"$2" ]] || fail "unexpected upload sequence for the $2 rollback: ${uploads[*]}"
}

# Allocation failure must stop before installing the trap, exporting fixture paths,
# creating directories, writing stubs, or changing permissions.
(
    probe="$tmp/mktemp-fail"
    probe_bin="$probe/bin"
    probe_log="$probe/events.log"
    probe_env="$probe/probe.env"
    probe_out="$probe/child.out"
    probe_err="$probe/child.err"
    mkdir -p "$probe_bin" "$probe/valid-tmp" || exit 1

    bash_bin="$(realpath -- "$BASH")" || exit 1
    real_mktemp="$(command -v mktemp)" || exit 1
    for tool in dirname realpath; do
        tool_path="$(command -v "$tool")" || exit 1
        ln -s "$tool_path" "$probe_bin/$tool" || exit 1
    done

    for tool in mkdir cat chmod rm; do
        cat >| "$probe_bin/$tool" <<EOF
#!/bin/bash
printf '%s %s\n' "$tool" "\$*" >> "\$PROBE_LOG"
exit 99
EOF
        chmod +x "$probe_bin/$tool" || exit 1
    done

    cat >| "$probe_env" <<'EOF'
unset BASH_ENV
_probe_debug() {
    local redirect_re='>(&[^0-9-]|[^&])'
    case "$BASH_COMMAND" in
        trap\ *|export\ *|declare\ *-x*|mkdir\ *|install_release_gh\ *|chmod\ *|cat\ *|rm\ *)
            printf 'blocked: %s\n' "$BASH_COMMAND" >> "$PROBE_LOG"
            exit 99
            ;;
    esac
    if [[ "$BASH_COMMAND" =~ $redirect_re ]]; then
        printf 'blocked-redirect: %s\n' "$BASH_COMMAND" >> "$PROBE_LOG"
        exit 99
    fi
}
set -T
trap _probe_debug DEBUG
EOF

    run_mktemp_probe() {
        local label="$1" probe_tmpdir="$2" status=0
        local -a leftover=()
        : >| "$probe_log"
        env -u SHELLOPTS -u BASHOPTS -u ENV \
            BASH_ENV="$probe_env" \
            PROBE_LOG="$probe_log" \
            REAL_MKTEMP="$real_mktemp" \
            TMPDIR="$probe_tmpdir" \
            PATH="$probe_bin" \
            "$bash_bin" "$SCRIPT" >| "$probe_out" 2>| "$probe_err" < /dev/null || status=$?
        if (( status == 0 )); then
            echo "$label: test-aur-upload unexpectedly succeeded" >&2
            cat "$probe_log" "$probe_err" >&2
            exit 1
        fi
        if (( status == 99 )); then
            echo "$label: test-aur-upload attempted setup after mktemp failure" >&2
            cat "$probe_log" "$probe_err" >&2
            exit 1
        fi
        if [[ "$(< "$probe_log")" != mktemp ]]; then
            echo "$label: unexpected operations logged during mktemp failure" >&2
            cat "$probe_log" "$probe_err" >&2
            exit 1
        fi
        shopt -s nullglob dotglob
        leftover=("$probe/valid-tmp"/*)
        shopt -u nullglob dotglob
        if (( ${#leftover[@]} > 0 )); then
            echo "$label: allocation failure left files in TMPDIR" >&2
            exit 1
        fi
    }

    cat >| "$probe_bin/mktemp" <<'EOF'
#!/bin/bash
printf 'mktemp\n' >> "$PROBE_LOG"
exec "$REAL_MKTEMP" "$@"
EOF
    chmod +x "$probe_bin/mktemp" || exit 1
    run_mktemp_probe "missing TMPDIR" "$probe/no-such-dir"

    cat >| "$probe_bin/mktemp" <<'EOF'
#!/bin/bash
printf 'mktemp\n' >> "$PROBE_LOG"
exit 1
EOF
    chmod +x "$probe_bin/mktemp" || exit 1
    run_mktemp_probe "failing mktemp" "$probe/valid-tmp"

    cat >| "$probe_bin/mktemp" <<'EOF'
#!/bin/bash
printf 'mktemp\n' >> "$PROBE_LOG"
exit 0
EOF
    chmod +x "$probe_bin/mktemp" || exit 1
    run_mktemp_probe "empty mktemp output" "$probe/valid-tmp"
) || exit 1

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
if release_write_attempted; then fail "started replacing assets while the signature was incomplete"; fi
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
if release_write_attempted; then fail "a retry changed an existing draft"; fi

# NUL and trailing newline bytes make the restoration checks below byte-exact.
reset_release existing
printf 'old\0archive\n\n' > "$assets/$TARBALL"
printf 'old\0signature\n\n' > "$assets/$sig"
cp -- "$assets/$TARBALL" "$tmp/original-archive" || exit 1
cp -- "$assets/$sig" "$tmp/original-signature" || exit 1
originals_restored() {
    cmp -s "$tmp/original-archive" "$assets/$TARBALL" && cmp -s "$tmp/original-signature" "$assets/$sig"
}
AURGEN_OVERWRITE_ASSETS=1 GH_FAIL_DOWNLOAD="$sig" expect_upload_failure
if release_write_attempted; then fail "started replacement before both backups were saved"; fi

AURGEN_OVERWRITE_ASSETS=1 GH_JSON_FAIL_FROM=2 expect_upload_failure
if release_write_attempted; then fail "started replacement after losing the public release inventory"; fi

AURGEN_OVERWRITE_ASSETS=1 GH_FAIL_UPLOAD="$sig" expect_upload_failure
originals_restored || fail "failed overwrite did not restore both originals"
[[ "$(< "$assets/other.zip")" == unrelated && "$(< "$remote/draft")" == false ]] || fail "rollback changed an unrelated asset or release visibility"

rm -f -- "$GH_STATE/upload-failed"
AURGEN_OVERWRITE_ASSETS=1 GH_FAIL_UPLOAD="$sig" GH_LOSE_RESTORE_REPLY="$TARBALL" expect_upload_failure
originals_restored || fail "lost response interrupted recovery"
if grep -Fq 'Manual recovery required' "$tmp/upload.err"; then fail "reported an already restored asset after a lost response"; fi

# The API fixture must answer a request without the binary Accept header with metadata.
asset_endpoint="https://api.github.com/repos/example/demo/releases/assets/$(< "$remote/$TARBALL.id")"
"$stub/gh" api "$asset_endpoint" > "$tmp/asset.json" || fail "the asset metadata request failed"
grep -Fq "\"name\":\"$TARBALL\"" "$tmp/asset.json" || fail "a request without the binary Accept header did not return metadata"

# The missing signature must still be absent after a confirmed overwrite fails.
reset_release existing
echo 'old archive' > "$assets/$TARBALL"
AURGEN_OVERWRITE_ASSETS=1 GH_FAIL_UPLOAD="$sig" expect_upload_failure
expect_partial_rollback "$sig" "$TARBALL"
[[ "$(< "$assets/$TARBALL")" == 'old archive' && ! -e "$assets/$sig" ]] || fail "rollback did not restore the original archive-only release"

# The reverse partial pair also needs consent, and rollback must remove the new archive.
reset_release existing
cp -- "$AUR_DIR/$sig" "$AUR_DIR/$TARBALL.asc"
echo 'old armored signature' > "$assets/$TARBALL.asc"
ascii_armor=1 expect_upload_failure
if release_write_attempted; then fail "replaced an existing signature without confirmation"; fi
ascii_armor=1 AURGEN_OVERWRITE_ASSETS=1 GH_FAIL_UPLOAD="$TARBALL.asc" expect_upload_failure
expect_partial_rollback "$TARBALL.asc" "$TARBALL.asc"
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

# gh has acknowledged the archive, but the shell has not started the signature.
for signal in HUP INT TERM; do
    reset_release existing
    echo 'old archive' > "$assets/$TARBALL"
    echo 'old signature' > "$assets/$sig"
    AURGEN_OVERWRITE_ASSETS=1 GH_INTERRUPT_AFTER="$TARBALL" GH_SIGNAL="$signal" expect_upload_failure
    [[ -e "$GH_STATE/interrupted" ]] || fail "$signal did not reach the upload"
    [[ "$(< "$assets/$TARBALL")" == 'old archive' && "$(< "$assets/$sig")" == 'old signature' ]] || fail "$signal left a mixed release pair"
    if grep -Fxq "$sig" "$GH_LOG.actions"; then fail "$signal rewrote the untouched signature"; fi
    if grep -Fq 'Manual recovery required' "$tmp/upload.err"; then fail "$signal failed to recover an acknowledged upload"; fi
done

# After the original is deleted, a different publisher can claim the name before our POST.
reset_release existing
echo 'old archive' > "$assets/$TARBALL"
echo 'old signature' > "$assets/$sig"
AURGEN_OVERWRITE_ASSETS=1 GH_CONCURRENT_STARTER="$sig" expect_upload_failure
[[ "$(< "$assets/$TARBALL")" == 'old archive' ]] || fail "a signature collision prevented archive recovery"
[[ -f "$remote/$sig.starter" && "$(< "$assets/$sig")" == 'other publisher' \
    && "$(< "$remote/$sig.id")" == "$(< "$GH_STATE/concurrent-id")" ]] || fail "recovery changed another publisher's starter asset"
saved_sig=$(sed -n 's/.*Original saved at "\(.*\)"\.$/\1/p' "$tmp/upload.err")
[[ "$saved_sig" == "$TMPDIR"/*/"$sig" && -f "$saved_sig" && "$(< "$saved_sig")" == 'old signature' \
    && "$(< "${saved_sig%/*}/$TARBALL")" == 'old archive' ]] || fail "recovery did not retain and report both backups"

reset_release existing
echo 'old archive' > "$assets/$TARBALL"
AURGEN_OVERWRITE_ASSETS=1 GH_CONCURRENT_STARTER="$sig" expect_upload_failure
[[ -f "$remote/$sig.starter" && "$(< "$assets/$sig")" == 'other publisher' ]] || fail "recovery deleted a previously absent starter by name"
saved_dir=$(sed -n 's/.*Recovery files are in "\(.*\)"\.$/\1/p' "$tmp/upload.err")
[[ "$saved_dir" == "$TMPDIR"/* && "$(< "$saved_dir/$TARBALL")" == 'old archive' ]] || fail "an ambiguous add discarded the archive backup"

# An accepted request can still leave an unfinished asset. Its response is no receipt, so
# recovery restores the acknowledged archive and leaves the signature for the user.
reset_release existing
echo 'old archive' > "$assets/$TARBALL"
echo 'old signature' > "$assets/$sig"
AURGEN_OVERWRITE_ASSETS=1 GH_INCOMPLETE_UPLOAD="$sig" expect_upload_failure
grep -Fq "Failed to upload \"$sig\" to GitHub release" "$tmp/upload.err" || fail "missing incomplete upload error"
[[ "$(< "$assets/$TARBALL")" == 'old archive' ]] || fail "an incomplete signature upload prevented archive recovery"
[[ -f "$remote/$sig.starter" && -f "$remote/$sig.id" ]] || fail "recovery deleted an unacknowledged signature"
saved_sig=$(sed -n 's/.*Original saved at "\(.*\)"\.$/\1/p' "$tmp/upload.err")
[[ "$saved_sig" == "$TMPDIR"/*/"$sig" && "$(< "$saved_sig")" == 'old signature' ]] || fail "an incomplete upload discarded the signature backup"

# Replace the acknowledged archive after recovery reads its ID, just before DELETE.
reset_release existing
echo 'old archive' > "$assets/$TARBALL"
AURGEN_OVERWRITE_ASSETS=1 GH_FAIL_UPLOAD="$sig" GH_REPLACE_BEFORE_DELETE="$TARBALL" expect_upload_failure
cmp -s "$AUR_DIR/$TARBALL" "$assets/$TARBALL" || fail "recovery clobbered a concurrent replacement"
[[ "$(< "$remote/$TARBALL.id")" == "$(< "$GH_STATE/concurrent-id")" ]] || fail "recovery deleted the replacement ID"
grep -Fq "Manual recovery required for \"$TARBALL\"" "$tmp/upload.err" || fail "unreported archive replacement"

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/modes/aur.sh
source "$ROOT/lib/modes/aur.sh"

# The receipt holds the name and ID from the response, and stays empty for an unfinished asset.
reset_release existing
echo 42 > "$remote/id"
receipt="$tmp/receipt"
post_asset() {
    PATH="$stub:$PATH" upload_url="https://uploads.github.com/repos/example/demo/releases/42/assets" \
        _aur_post_release_asset "$1" "$receipt" 2> "$tmp/upload.err"
}
post_asset "$AUR_DIR/$TARBALL" || fail "a completed upload was rejected"
[[ "$(< "$receipt")" == "$TARBALL"$'\t'"$(< "$remote/$TARBALL.id")" ]] || fail "the receipt does not hold the uploaded name and ID"
if GH_INCOMPLETE_UPLOAD="$sig" post_asset "$AUR_DIR/$sig"; then fail "an incomplete upload was accepted"; fi
[[ -f "$remote/$sig.starter" && ! -s "$receipt" ]] || fail "an incomplete upload left a receipt"

# Real curl always writes the final code, so exit 22 with empty output is no proof of a 404.
silent_stub="$tmp/silent-curl"
mkdir -p "$silent_stub" || exit 1
printf '#!/bin/bash\nexit 22\n' > "$silent_stub/curl" || exit 1
chmod +x "$silent_stub/curl" || exit 1
head_status=0
PATH="$silent_stub:$PATH" asset_head_status "https://example.com/$TARBALL" || head_status=$?
(( head_status == 2 )) || fail "exit 22 without an HTTP code counted as $head_status, expected unknown (2)"
head_status=0
PATH="$stub:$PATH" asset_head_status "https://example.com/$TARBALL" || head_status=$?
(( head_status == 1 )) || fail "exit 22 with HTTP 404 counted as $head_status, expected missing (1)"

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
