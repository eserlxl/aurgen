#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
# Scratch-repo commits must never sign with the user's key (commit.gpgsign in ~/.gitconfig).
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=tag.gpgsign GIT_CONFIG_VALUE_1=false
export GIT_ALLOW_PROTOCOL=file
tmp="$(mktemp -d)" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
unset RELEASE AURGEN_LIB_DIR AURGEN_LOG AURGEN_ERROR_LOG AURGEN_CONFIG_FILE GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    GPG_LOG GPG_LIST_FPR GPG_SIGN_RESULT CURL_LOG CURL_SERVE_DIR AURGEN_RELEASE_NOTES_FILE \
    AURGEN_NON_INTERACTIVE AURGEN_OVERWRITE_ASSETS DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO PKG_SOURCE ascii_armor FAIL_RECIPE_STEP \
    AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

fail() {
    echo "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        echo "--- $2 ---"
        cat "$2"
    fi
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub"
cat > "$stub/makepkg" << 'EOF'
#!/bin/bash
case "$*" in
    '--printsrcinfo -p PKGBUILD') step=source ;;
    --printsrcinfo) step=metadata ;;
    # Source verification ignores the host architecture and cached packages, so the old bare
    # --verifysource call was wrong: real makepkg rejects a foreign-arch or already-built recipe.
    '--verifysource --ignorearch --force') step=verify ;;
    *) exit 0 ;;
esac
if [[ "${FAIL_RECIPE_STEP:-}" == "$step" ]]; then
    echo "injected $step failure" >> "$GH_LOG"
    exit 1
fi
if [[ "$step" == metadata ]]; then
    source ./PKGBUILD || exit 1
    printf 'pkgbase = %s\n' "$pkgname"
    printf '\tsource = %s\n' "${source[@]}"
    printf '\tvalidpgpkeys = %s\n' "${validpgpkeys[@]}"
    printf '\tb2sums = %s\n' "${b2sums[@]}"
fi
EOF
cat > "$stub/updpkgsums" << 'EOF'
#!/bin/bash
if [[ "${FAIL_RECIPE_STEP:-}" == checksums ]]; then
    echo "injected checksums failure" >> "$GH_LOG"
    exit 1
fi
source ./PKGBUILD || exit 1
sums=()
for url in "${source[@]}"; do
    sum=$(b2sum < "${SRCDEST:-$PWD}/${url##*/}") || exit 1
    sums+=("${sum%% *}")
done
sed -i "s/^b2sums=.*/b2sums=(${sums[*]})/" PKGBUILD
EOF
signing_key=0123456789ABCDEF0123456789ABCDEF01234567
cat > "$stub/gpg" << 'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${GPG_LOG:-/dev/null}"
case "$1" in
    --list-secret-keys)
        [[ -n "${GPG_LIST_FPR:-}" ]] || exit 1
        printf 'sec:u:255:22:%s:1700000000:::u:::scSC:::+:::23::0:\n' "${GPG_LIST_FPR: -16}"
        printf 'fpr:::::::::%s:\n' "$GPG_LIST_FPR"
        ;;
    --detach-sign)
        while (( $# > 1 )) && [[ "$1" != --output ]]; do shift; done
        [[ "$1" == --output ]] || exit 1
        case "${GPG_SIGN_RESULT:-ok}" in
            ok) printf 'signature bytes\n' >| "$2" ;;
            empty) : >| "$2" ;;
            *) exit 1 ;;
        esac
        ;;
    --status-fd)
        [[ "$3" == --verify ]] || exit 1
        printf '[GNUPG:] VALIDSIG A 2026-01-01 0 4 0 1 10 00 %s\n' "$GPG_KEY_ID"
        ;;
    *) exit 1 ;;
esac
EOF
# HEAD probes answer CURL_STATUS and, like curl -w, print the final HTTP code
# (CURL_HTTP_CODE, else 404 for exit 22). Downloads use the public release's stored bytes.
cat > "$stub/curl" << 'EOF'
#!/bin/bash
[[ -n "${CURL_LOG:-}" ]] && printf '%s\n' "$*" >> "$CURL_LOG"
out=""
url=""
write_out=""
while (( $# > 0 )); do
    case "$1" in
        -o|--output) out="${2:-}"; shift 2 ;;
        -w|--write-out) write_out="${2:-}"; shift 2 ;;
        --max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
if [[ -n "$out" ]]; then
    tag_url="${url%/*}"
    release="$GH_STATE/${tag_url##*/}"
    if [[ -n "${CURL_SERVE_DIR:-}" ]]; then
        src="$CURL_SERVE_DIR/${url##*/}"
    else
        [[ -f "$release/draft" && "$(< "$release/draft")" == false ]] || exit 22
        src="$release/assets/${url##*/}"
    fi
    [[ -f "$src" ]] || exit 22
    exec cp -f -- "$src" "$out"
fi
status="${CURL_STATUS:-22}"
if [[ -n "$write_out" ]]; then
    case "$status" in
        0) code="${CURL_HTTP_CODE:-200}" ;;
        22) code="${CURL_HTTP_CODE:-404}" ;;
        *) code=000 ;;
    esac
    printf '\n%s' "$code"
fi
exit "$status"
EOF
chmod +x "$stub/makepkg" "$stub/updpkgsums" "$stub/gpg" "$stub/curl"

cat > "$stub/gh" << 'EOF'
#!/bin/bash
# Keep a copy of a --notes-file, which aur deletes after the release is created.
prev=""
for arg in "$@"; do
    [[ "$prev" == --notes-file && -f "$arg" ]] && cp -f -- "$arg" "${GH_LOG}.notes"
    prev="$arg"
done
if [[ "${GH_FAIL:-0}" == 1 ]]; then
    exit 1
fi
if [[ "$*" == *"--json"* ]]; then
    printf '%s\n' "${GH_ASSET_NAMES:-}"
    exit 0
fi
exit 0
EOF
chmod +x "$stub/gh"

: > "$tmp/err.log"
: > "$tmp/out.log"

check_asset() {
    local names="$1"
    local fail_gh="$2"
    local expect="$3"
    local label="$4"
    local curl_status="${5:-22}"
    local http_code="${6:-}"
    local status
    (
        set +u
        export GH_ASSET_NAMES="$names"
        export GH_FAIL="$fail_gh"
        export CURL_STATUS="$curl_status"
        export CURL_HTTP_CODE="$http_code"
        export PATH="$stub:$PATH"
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_LOG="$tmp/out.log"
        export color_enabled=0
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        asset_exists "https://github.com/example/demo/releases/download/1.0.0/demo-1.0.0.tar.gz" "1.0.0" "demo-1.0.0.tar.gz"
    )
    status=$?
    if [[ "$status" != "$expect" ]]; then
        fail "$label: expected exit $expect, got $status"
    fi
}

check_url() {
    local url="$1"
    local curl_status="$2"
    local expect="$3"
    local label="$4"
    local http_code="${5:-}"
    local status
    (
        set +u
        export CURL_STATUS="$curl_status"
        export CURL_HTTP_CODE="$http_code"
        export PATH="$stub:$PATH"
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_LOG="$tmp/out.log"
        export color_enabled=0
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        asset_exists "$url" "1.0.0" "demo-1.0.0.tar.gz"
    )
    status=$?
    if [[ "$status" != "$expect" ]]; then
        fail "$label: expected exit $expect, got $status"
    fi
}

check_asset "demo-1.0.0.tar.gz" 0 0 "listed asset should count as present"
check_asset "other.zip" 0 1 "a release whose assets omit the tarball should count as missing"
check_asset "" 0 1 "an empty asset list should count as missing"
check_asset "demo-1.0.0.tar.gz" 1 1 "a failed release view with HTTP 404 should count as missing" 22
check_asset "demo-1.0.0.tar.gz" 1 0 "a failed release view with a present HEAD response should count as present" 0
check_asset "demo-1.0.0.tar.gz" 1 2 "a failed release view and a non-HTTP HEAD failure should be unknown" 6
# curl -f exits 22 on every HTTP error, not only 404: a 403 or 503 cannot prove absence.
check_asset "demo-1.0.0.tar.gz" 1 2 "a failed release view with HTTP 403 should be unknown" 22 403
check_asset "demo-1.0.0.tar.gz" 1 2 "a failed release view with HTTP 503 should be unknown" 22 503
check_url "https://example.com/demo-1.0.0.tar.gz" 0 0 "a HEAD request that succeeds should count as present"
check_url "https://example.com/demo-1.0.0.tar.gz" 22 1 "a HEAD request that ends in HTTP 404 should count as missing"
check_url "https://example.com/demo-1.0.0.tar.gz" 22 2 "a HEAD request that ends in HTTP 403 should be unknown" 403
check_url "https://example.com/demo-1.0.0.tar.gz" 22 2 "a HEAD request that ends in HTTP 503 should be unknown" 503
# A curl exit 22 without a readable final status is not a definitive 404.
check_url "https://example.com/demo-1.0.0.tar.gz" 22 2 "a HEAD request with exit 22 and no HTTP code should be unknown" 000
check_url "https://example.com/demo-1.0.0.tar.gz" 6 2 "a HEAD request that fails outside HTTP should be unknown"

repo="$tmp/repo"
mkdir -p "$repo/aur"
git -C "$repo" init -q
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
printf 'x\n' > "$repo/payload.txt"
git -C "$repo" add payload.txt
git -C "$repo" commit -q -m init || fail "test repo commit failed"
printf 'package:\n  name: demo\n  description: demo\n' > "$repo/aur/aurgen.install.yaml"
cat > "$repo/aur/PKGBUILD.0" << 'EOF'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://github.com/upstream/demo'
license=('GPL-3.0-or-later')
source=("https://example.com/demo-1.0.0.tar.gz")
b2sums=('SKIP')
EOF
cp "$repo/aur/PKGBUILD.0" "$repo/aur/PKGBUILD"

export GH_LOG="$tmp/gh.log"
export GH_STATE="$tmp/gh-state"
mkdir -p "$GH_STATE"

# shellcheck source=test-aur-upload.sh
source "$ROOT/tests/test-aur-upload.sh"
install_release_gh "$stub/gh"

mark_release() {
    local tag="$1" assets="$2" name
    mkdir -p "$GH_STATE/$tag/assets"
    echo false > "$GH_STATE/$tag/draft"
    while IFS= read -r name; do
        if [[ -f "$repo/aur/$name" ]]; then
            cp -- "$repo/aur/$name" "$GH_STATE/$tag/assets/$name"
        else
            echo "$name" > "$GH_STATE/$tag/assets/$name"
        fi
    done <<< "$assets"
}

run_aur() {
    : > "$GH_LOG"
    : > "$GH_LOG.actions"
    (
        set +u
        export PATH="${RUN_PATH:-$stub:$PATH}"
        export PROJECT_ROOT="$repo"
        export AUR_DIR="$repo/aur"
        export PKGBUILD0="$repo/aur/PKGBUILD.0"
        export PKGBUILD="$repo/aur/PKGBUILD"
        export SRCINFO="$repo/aur/.SRCINFO"
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_LOG="$tmp/out.log"
        export color_enabled=0
        export dry_run="${RUN_DRY:-0}"
        export no_wait="${RUN_NO_WAIT:-1}"
        export PKGNAME=demo
        export GH_USER=example
        export GPG_KEY_ID="${RUN_GPG_KEY_ID-$signing_key}"
        if [[ -z "$GPG_KEY_ID" ]]; then
            unset GPG_KEY_ID PKG_GPG_KEY
        fi
        export LIB_INSTALL_DIR="$tmp/nolib"
        mkdir -p "$LIB_INSTALL_DIR"
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        filter_pkgbuild_sources() { cat; }
        export FAIL_RECIPE_STEP="${1:-}"
        if [[ "$FAIL_RECIPE_STEP" == key ]]; then
            write_validpgpkeys() { echo "injected key failure" >> "$GH_LOG"; return 1; }
        fi
        if [[ "${PKG_SOURCE:-}" == signed-tag ]]; then
            _aur_verify_signed_tag() { printf -v "$2" '%s' "$signing_key"; }
        fi
        mode_aur
    ) >"$tmp/aur.out" 2>"$tmp/aur.err" < /dev/null
}

source_tag() {
    grep -o 'releases/download/[^/"]*' "$repo/aur/PKGBUILD" | sed 's|releases/download/||' | sort -u
}

checked_tag() {
    awk '/^release view .*--json/ { print $3 }' "$GH_LOG" | sort -u
}

assert_same_tag() {
    local expect="$1"
    local want_upload="$2"
    local label="$3"
    local got_url got_check got_upload
    got_url=$(source_tag)
    got_check=$(checked_tag)
    if [[ "$got_url" != "$expect" ]]; then
        fail "$label: source URL tag should be $expect, got ${got_url:-<none>}" "$repo/aur/PKGBUILD"
    fi
    if [[ "$got_check" != "$expect" ]]; then
        fail "$label: asset check tag should be $expect, got ${got_check:-<none>}" "$GH_LOG"
    fi
    if [[ "$want_upload" == 1 ]]; then
        if [[ ! -s "$GH_LOG.actions" ]]; then
            fail "$label: release without the asset should upload" "$GH_LOG"
        fi
        got_upload=$(grep -v -F '.tar.gz' "$GH_LOG.actions" | sort -u)
        if [[ "$got_upload" != "$expect" ]]; then
            fail "$label: upload tag should be $expect, got ${got_upload:-<none>}" "$GH_LOG.actions"
        fi
        [[ "$(< "$GH_STATE/$expect/draft")" == false ]] || fail "$label: release should be public" "$GH_LOG"
        local asset sum archive=demo-1.0.0.tar.gz
        for asset in "$archive" "$archive${4:-.sig}"; do
            grep -Fxq -- "$asset" "$GH_LOG.actions" || fail "$label: upload should include $asset" "$GH_LOG.actions"
            cmp -s "$repo/aur/$asset" "$GH_STATE/$expect/assets/$asset" || fail "$label: incorrect published $asset" "$GH_LOG"
            grep -Fxq $'\tsource = '"https://github.com/example/demo/releases/download/$expect/$asset" "$repo/aur/.SRCINFO" \
                || fail "$label: metadata omits the URL for $asset" "$repo/aur/.SRCINFO"
            sum=$(b2sum < "$GH_STATE/$expect/assets/$asset")
            grep -Fxq $'\tb2sums = '"${sum%% *}" "$repo/aur/.SRCINFO" || fail "$label: incorrect checksum for $asset" "$repo/aur/.SRCINFO"
        done
        grep -Fxq $'\tvalidpgpkeys = '"$signing_key" "$repo/aur/.SRCINFO" || fail "$label: incorrect signer in metadata" "$repo/aur/.SRCINFO"
    elif [[ -s "$GH_LOG.actions" ]]; then
        fail "$label: existing asset should not upload" "$GH_LOG.actions"
    fi
}

# mode_aur runs in a conditional in the CLI, so each failed write must stop publication explicitly.
for step in source key checksums verify metadata; do
    if run_aur "$step"; then
        fail "$step failure should abort the release" "$tmp/aur.out"
    fi
    grep -Fxq "injected $step failure" "$GH_LOG" || fail "did not reach $step" "$tmp/aur.err"
    if release_write_attempted; then
        fail "$step failure reached GitHub publication" "$GH_LOG"
    fi
done
if PKG_SOURCE=signed-tag RUN_DRY=1 run_aur key; then
    fail "signed-tag key failure should abort metadata generation" "$tmp/aur.out"
fi
grep -Fxq 'injected key failure' "$GH_LOG" || fail "signed-tag did not reach the key rewrite" "$tmp/aur.err"

# v$PKGVER exists, so the plain tag is not used even if it already has the tarball.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
mark_release "v1.0.0" "other.zip"
mark_release "1.0.0" "demo-1.0.0.tar.gz"
if ! SRCDEST="$tmp/other-source-cache" run_aur; then
    fail "v-tag aur run failed" "$tmp/aur.err"
fi
assert_same_tag "v1.0.0" 1 "v-prefixed release without the tarball"

rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
mark_release "1.0.0" "other.zip"
if ! ascii_armor=1 run_aur; then
    fail "plain-tag aur run failed" "$tmp/aur.err"
fi
assert_same_tag "1.0.0" 1 "plain release without the tarball" .asc
if grep -Fxq 'v1.0.0' "$GH_LOG.actions"; then
    fail "plain release should not upload to the v-prefixed tag" "$GH_LOG"
fi

rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
mark_release "v1.0.0" $'demo-1.0.0.tar.gz\ndemo-1.0.0.tar.gz.sig'
if ! run_aur; then
    fail "present-asset aur run failed" "$tmp/aur.err"
fi
assert_same_tag "v1.0.0" 0 "v-prefixed release that already has the tarball and signature"
if grep -F -q 'auth status' "$GH_LOG"; then
    fail "declining overwrite of a complete release should not check gh auth" "$GH_LOG"
fi
if ! grep -F -q 'Skipped uploading; using existing asset.' "$tmp/aur.out"; then
    fail "a present asset should prompt and keep the published file when overwrite is declined" "$tmp/aur.out"
fi
grep -F -q 'No upload was performed.' "$tmp/aur.err" || fail "a declined overwrite should say no upload was performed" "$tmp/aur.err"

# With no_wait=0, declining overwrite on a complete release must skip the CDN wait.
export CURL_LOG="$tmp/curl.log"
: >| "$tmp/curl.log"
if ! RUN_NO_WAIT=0 CURL_STATUS=22 run_aur; then
    fail "declined-overwrite aur run with no_wait=0 failed" "$tmp/aur.err"
fi
if grep -F -q 'Waiting for GitHub to propagate' "$tmp/aur.err" "$tmp/aur.out"; then
    fail "declining overwrite should not wait for GitHub CDN propagation" "$tmp/aur.err"
fi
# The published copies are downloaded once to compare them; nothing polls with HEAD requests.
if grep -q -- '-I' "$tmp/curl.log"; then
    fail "declining overwrite when gh listed both assets should not poll curl" "$tmp/curl.log"
fi

# Signature-only upload with no_wait=0 probes the uploaded signature URL on the CDN.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
mark_release "v1.0.0" "demo-1.0.0.tar.gz"
: >| "$tmp/curl.log"
if ! RUN_NO_WAIT=0 CURL_STATUS=0 run_aur; then
    fail "signature-only upload with no_wait=0 failed" "$tmp/aur.err"
fi
grep -F -q 'demo-1.0.0.tar.gz.sig' "$tmp/curl.log" || fail "signature-only upload should probe the signature URL during CDN wait" "$tmp/curl.log"

# Failed GPG key selection or failed detached signing must abort mode_aur before any GitHub upload.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
if RUN_GPG_KEY_ID="" run_aur; then
    fail "missing GPG signing key should abort mode_aur" "$tmp/aur.err"
fi
if [[ -s "$GH_LOG.actions" ]]; then
    fail "missing GPG signing key should stop before gh create/upload" "$GH_LOG.actions"
fi
for sign_result in fail empty; do
    if GPG_SIGN_RESULT="$sign_result" run_aur; then
        fail "gpg signing result '$sign_result' should abort mode_aur" "$tmp/aur.err"
    fi
    grep -Fq 'Failed to create GPG signature' "$tmp/aur.err" || fail "expected a signing error for '$sign_result'" "$tmp/aur.err"
    [[ ! -s "$GH_LOG.actions" ]] || fail "signing result '$sign_result' reached gh create/upload" "$GH_LOG.actions"
done

# A preset GPG_KEY_ID key id signs with, and pins, the full fingerprint.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
export GPG_LOG="$tmp/gpg-keyid.log"
rm -f "$GPG_LOG"
if ! RUN_GPG_KEY_ID="0x23456789ABCDEF01" GPG_LIST_FPR=ABCDEF0123456789ABCDEF0123456789ABCDEF01 CURL_STATUS=22 GH_AUTH_FAIL=0 run_aur; then
    fail "a preset GPG_KEY_ID key id should resolve and sign" "$tmp/aur.err"
fi
grep -F -q -- '-u ABCDEF0123456789ABCDEF0123456789ABCDEF01 ' "$GPG_LOG" || fail "the key id was not resolved to the fingerprint for signing" "$GPG_LOG"
grep -F -q 'ABCDEF0123456789ABCDEF0123456789ABCDEF01' "$repo/aur/PKGBUILD" || fail "validpgpkeys does not pin the full fingerprint" "$repo/aur/PKGBUILD"
unset GPG_LOG

# stdin is /dev/null inside run_aur, so the overwrite prompt stays at its default.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
mark_release "v1.0.0" "demo-1.0.0.tar.gz"
if ! run_aur; then
    fail "missing-signature aur run failed" "$tmp/aur.err"
fi
if ! grep -Fxq 'demo-1.0.0.tar.gz.sig' "$GH_LOG.actions"; then
    fail "missing signature should be uploaded" "$GH_LOG"
fi
if grep -Fxq 'demo-1.0.0.tar.gz' "$GH_LOG.actions"; then
    fail "existing tarball should not be uploaded" "$GH_LOG"
fi
grep -F -q 'Uploaded to existing GitHub release v1.0.0.' "$tmp/aur.err" || fail "a signature-only upload should be reported in the summary" "$tmp/aur.err"
if grep -F -q 'No upload was performed.' "$tmp/aur.err"; then
    fail "a signature-only upload should not claim no upload was performed" "$tmp/aur.err"
fi

# No release yet, so a real run would create one. Login is checked first.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
if CURL_STATUS=22 GH_AUTH_FAIL=1 run_aur; then
    fail "unauthenticated gh should stop the upload" "$tmp/aur.err"
fi
if ! grep -F -q 'gh auth login --hostname github.com' "$tmp/aur.err"; then
    fail "unauthenticated gh should name gh auth login" "$tmp/aur.err"
fi
if release_write_attempted; then
    fail "unauthenticated gh should not create or upload" "$GH_LOG"
fi
if ! grep -F -q 'auth status --hostname github.com' "$GH_LOG"; then
    fail "unauthenticated gh should check auth status" "$GH_LOG"
fi

rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
if ! CURL_STATUS=22 GH_AUTH_FAIL=0 run_aur; then
    fail "authenticated gh should upload a missing release" "$tmp/aur.err"
fi
if ! grep -F -q 'auth status --hostname github.com' "$GH_LOG"; then
    fail "authenticated gh should check auth status" "$GH_LOG"
fi
if [[ ! -s "$GH_LOG.actions" ]]; then
    fail "authenticated gh should create or upload" "$GH_LOG"
fi
if ! grep -F -q 'Assets have been automatically uploaded to GitHub release' "$tmp/aur.out"; then
    fail "a real upload should say the assets were uploaded" "$tmp/aur.out"
fi
grep -E -q '^release create .*--generate-notes' "$GH_LOG" || fail "a new release without AURGEN_RELEASE_NOTES_FILE should use --generate-notes" "$GH_LOG"

# AURGEN_RELEASE_NOTES_FILE replaces --generate-notes; a missing file stops before gh is used.
printf 'Release notes from a changelog tool\n' > "$tmp/notes.md"
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
if ! (cd "$repo" && CURL_STATUS=22 GH_AUTH_FAIL=0 AURGEN_RELEASE_NOTES_FILE=../notes.md run_aur); then
    fail "a release with AURGEN_RELEASE_NOTES_FILE failed" "$tmp/aur.err"
fi
cmp -s "$tmp/notes.md" "$GH_LOG.notes" || fail "gh release create should get the selected notes file" "$GH_LOG"
if grep -F -q -- '--generate-notes' "$GH_LOG"; then
    fail "--notes-file should replace --generate-notes" "$GH_LOG"
fi
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
if CURL_STATUS=22 GH_AUTH_FAIL=0 AURGEN_RELEASE_NOTES_FILE="$tmp/no-such-notes.md" run_aur; then
    fail "a missing AURGEN_RELEASE_NOTES_FILE should stop aur mode" "$tmp/aur.err"
fi
grep -F -q 'AURGEN_RELEASE_NOTES_FILE is not a readable file' "$tmp/aur.err" || fail "a missing notes file should be named" "$tmp/aur.err"
if [[ -s "$GH_LOG" ]]; then
    fail "a missing notes file should stop before gh is used" "$GH_LOG"
fi

# gh failed and the HEAD probe returned a non-HTTP status. Stop before create or upload.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
probe_status=0
CURL_STATUS=6 run_aur || probe_status=$?
if [[ "$probe_status" -eq 0 ]]; then
    fail "an unreachable asset probe should stop aur" "$tmp/aur.err"
fi
if ! grep -F -q 'GitHub could not be reached' "$tmp/aur.err"; then
    fail "an unreachable asset probe should say GitHub could not be reached" "$tmp/aur.err"
fi
if ! grep -F -q 'https://github.com/example/demo/releases/download/1.0.0/demo-1.0.0.tar.gz' "$tmp/aur.err"; then
    fail "an unreachable asset probe should name the asset URL" "$tmp/aur.err"
fi
if release_write_attempted; then
    fail "an unreachable asset probe should not create or upload" "$GH_LOG"
fi

# The same probe on a dry run warns and still writes the source URL.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
if ! CURL_STATUS=6 RUN_DRY=1 run_aur; then
    fail "a dry run should warn when the asset probe cannot reach GitHub" "$tmp/aur.err"
fi
if ! grep -F -q 'GitHub could not be reached' "$tmp/aur.out" "$tmp/aur.err"; then
    fail "a dry run should name the unreachable asset probe" "$tmp/aur.err"
fi
if ! grep -F -q 'https://github.com/example/demo/releases/download/1.0.0/demo-1.0.0.tar.gz' "$tmp/aur.out" "$tmp/aur.err"; then
    fail "a dry run should name the unreachable asset URL" "$tmp/aur.err"
fi
if grep -F -q 'Asset is missing. Would upload' "$tmp/aur.out" "$tmp/aur.err"; then
    fail "a dry run with an unreachable probe should not report that it would upload" "$tmp/aur.err"
fi
if release_write_attempted; then
    fail "a dry run with an unreachable probe should not create or upload" "$GH_LOG"
fi
if ! grep -q 'releases/download/[^/]*/demo-1.0.0.tar.gz"' "$repo/aur/PKGBUILD"; then
    fail "a dry run with an unreachable probe should still write the source URL" "$repo/aur/PKGBUILD"
fi

# A dry run never uploads, so its summary must not say it did.
for dry_curl in 6 22; do
    rm -rf "$GH_STATE"
    mkdir -p "$GH_STATE"
    if ! CURL_STATUS="$dry_curl" RUN_DRY=1 run_aur; then
        fail "dry run with HEAD status $dry_curl failed" "$tmp/aur.err"
    fi
    if grep -F -q 'automatically uploaded' "$tmp/aur.out" "$tmp/aur.err"; then
        fail "a dry run (HEAD status $dry_curl) claimed an automatic upload" "$tmp/aur.out"
    fi
    if ! grep -F -q '(dry run) No upload was performed.' "$tmp/aur.out"; then
        fail "a dry run (HEAD status $dry_curl) should say no upload was performed" "$tmp/aur.out"
    fi
done

# A failed gh lookup plus a HEAD 403 or 503 used to read as missing and created
# the release. Only a definitive 404 or an asset-list omission authorizes creation.
for denied_code in 403 503; do
    rm -rf "$GH_STATE"
    mkdir -p "$GH_STATE"
    if GH_JSON_FAIL_FROM=1 CURL_STATUS=22 CURL_HTTP_CODE="$denied_code" run_aur; then
        fail "a HEAD $denied_code after a failed gh lookup should stop aur" "$tmp/aur.err"
    fi
    grep -F -q 'GitHub could not be reached' "$tmp/aur.err" || fail "a HEAD $denied_code should be reported as an unknown asset state" "$tmp/aur.err"
    if release_write_attempted; then
        fail "a HEAD $denied_code after a failed gh lookup should not create or upload" "$GH_LOG"
    fi
done

# The tarball is published, but the signature probe cannot reach GitHub.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
mark_release "v1.0.0" "demo-1.0.0.tar.gz"
sig_status=0
GH_JSON_FAIL_FROM=2 CURL_STATUS=6 run_aur || sig_status=$?
if [[ "$sig_status" -eq 0 ]]; then
    fail "an unreachable signature probe should stop aur" "$tmp/aur.err"
fi
if ! grep -F -q 'GitHub could not be reached' "$tmp/aur.err"; then
    fail "an unreachable signature probe should say GitHub could not be reached" "$tmp/aur.err"
fi
if ! grep -F -q 'https://github.com/example/demo/releases/download/v1.0.0/demo-1.0.0.tar.gz.sig' "$tmp/aur.err"; then
    fail "an unreachable signature probe should name the signature URL" "$tmp/aur.err"
fi
if release_write_attempted; then
    fail "an unreachable signature probe should not create or upload" "$GH_LOG"
fi

# The first lookup lists names even on a draft. A cached CDN response cannot
# authorize replacement when the subsequent visibility lookup fails.
mark_release "v1.0.0" $'demo-1.0.0.tar.gz\ndemo-1.0.0.tar.gz.sig'
echo true > "$GH_STATE/v1.0.0/draft"
rm -f -- "$GH_STATE/json.count"
if GH_JSON_FAIL_FROM=2 CURL_STATUS=0 AURGEN_OVERWRITE_ASSETS=1 run_aur; then
    fail "a failed visibility lookup allowed an overwrite" "$GH_LOG"
fi
grep -Fq 'without confirming that release v1.0.0 is public' "$tmp/aur.err" || fail "missing visibility error" "$tmp/aur.err"
if release_write_attempted; then
    fail "an unconfirmed release was modified" "$GH_LOG"
fi

# gh is optional. Without it the asset check falls back to curl: an asset uploaded
# by hand is enough, a dry run only warns, and a real run without the asset stops.
nogh="$tmp/nogh"
mkdir -p "$nogh"
printf '#!/bin/bash\nexit 0\n' > "$nogh/makepkg"
printf '#!/bin/bash\nexit 0\n' > "$nogh/updpkgsums"
cp "$stub/gpg" "$nogh/gpg"
cp "$stub/curl" "$nogh/curl"
chmod +x "$nogh/makepkg" "$nogh/updpkgsums" "$nogh/gpg" "$nogh/curl"
IFS=: read -r -a path_dirs <<< "$PATH"
for dir in "${path_dirs[@]}"; do
    for tool in "$dir"/*; do
        name="${tool##*/}"
        [[ "$name" == gh || -e "$nogh/$name" || ! -x "$tool" ]] && continue
        ln -s "$tool" "$nogh/$name"
    done
done

if ! CURL_STATUS=0 CURL_SERVE_DIR="$repo/aur" RUN_PATH="$nogh" run_aur; then
    fail "an asset uploaded by hand should be enough without gh" "$tmp/aur.err"
fi
if ! grep -q 'releases/download/[^/]*/demo-1.0.0.tar.gz"' "$repo/aur/PKGBUILD"; then
    fail "without gh the source URL should still be written" "$repo/aur/PKGBUILD"
fi
if ! CURL_STATUS=22 RUN_DRY=1 RUN_PATH="$nogh" run_aur; then
    fail "a dry run without gh and without the asset should only warn" "$tmp/aur.err"
fi
if ! grep -q 'A real run stops here' "$tmp/aur.out" "$tmp/aur.err"; then
    fail "the dry run without gh should warn about the missing asset" "$tmp/aur.err"
fi
if CURL_STATUS=22 RUN_PATH="$nogh" run_aur; then
    fail "a real run without gh and without the asset should fail" "$tmp/aur.err"
fi
manual_archives=("$repo"/aur/.aurgen-upload.*/demo-1.0.0.tar.gz)
if [[ ! -s "${manual_archives[0]}" || ! -s "${manual_archives[0]}.sig" ]]; then
    fail "manual upload should retain the generated archive and signature" "$tmp/aur.out"
fi
if ! grep -Fq "${manual_archives[0]}" "$tmp/aur.out"; then
    fail "manual upload should name the retained files" "$tmp/aur.out"
fi
if ! grep -Fxq 'After uploading both files, re-run aurgen aur' "$tmp/aur.out"; then
    fail "manual upload without -c should suggest a bare aurgen aur re-run" "$tmp/aur.out"
fi
# After aurgen -c <file> aur, the re-run hint must keep -c, or it releases the
# default configuration instead.
nogh_config="$tmp/nogh config/install.yaml"
mkdir -p "${nogh_config%/*}"
cp "$repo/aur/aurgen.install.yaml" "$nogh_config"
rm -rf "$repo"/aur/.aurgen-upload.*
if AURGEN_CONFIG_FILE="$nogh_config" CURL_STATUS=22 RUN_PATH="$nogh" run_aur; then
    fail "a real run with -c, without gh and without the asset should fail" "$tmp/aur.err"
fi
printf -v nogh_hint 'After uploading both files, re-run aurgen -c %q aur' "$nogh_config"
if ! grep -Fxq "$nogh_hint" "$tmp/aur.out"; then
    fail "manual upload after -c should suggest a re-run that keeps -c" "$tmp/aur.out"
fi
manual_archives=("$repo"/aur/.aurgen-upload.*/demo-1.0.0.tar.gz)
if [[ ! -s "${manual_archives[0]}" || ! -s "${manual_archives[0]}.sig" ]]; then
    fail "manual upload with -c should retain the generated archive and signature" "$tmp/aur.out"
fi
if CURL_STATUS=6 RUN_PATH="$nogh" run_aur; then
    fail "a real run without gh should stop when GitHub cannot be reached" "$tmp/aur.err"
fi
if ! grep -F -q 'GitHub could not be reached' "$tmp/aur.err"; then
    fail "a real run without gh should say GitHub could not be reached" "$tmp/aur.err"
fi
if ! grep -F -q 'https://github.com/example/demo/releases/download/' "$tmp/aur.err"; then
    fail "a real run without gh should name the asset URL" "$tmp/aur.err"
fi
if ! CURL_STATUS=6 RUN_DRY=1 RUN_PATH="$nogh" run_aur; then
    fail "a dry run without gh should warn when GitHub cannot be reached" "$tmp/aur.err"
fi
if ! grep -F -q 'GitHub could not be reached' "$tmp/aur.out" "$tmp/aur.err"; then
    fail "a dry run without gh should say GitHub could not be reached" "$tmp/aur.err"
fi

# Each post-upload probe gets a deadline, including retries after a timeout.
mkdir -p "$tmp/fastsleep"
printf '#!/bin/bash\nexit 0\n' >| "$tmp/fastsleep/sleep"
chmod +x "$tmp/fastsleep/sleep"

check_cdn_retries() {
    local existing_asset="$1" wait_url="https://github.com/example/demo/releases/download/v1.0.0/$2" curl_status="$3"
    rm -rf "$GH_STATE"
    mark_release "v1.0.0" "$existing_asset"
    : >| "$CURL_LOG"
    if RUN_PATH="$stub:$tmp/fastsleep:$PATH" AURGEN_NON_INTERACTIVE=1 RUN_NO_WAIT=0 CURL_STATUS="$curl_status" run_aur; then
        fail "exhausting CDN retries for $wait_url unexpectedly succeeded" "$tmp/aur.err"
    fi
    awk -v url="$wait_url" '
        /(^| )-I( |$)/ {
            attempts++
            if ($NF == url && /(^| )--max-time [1-9][0-9]*( |$)/) bounded++
        }
        END { exit !(attempts == 6 && bounded == attempts) }
    ' "$CURL_LOG" || fail "expected six bounded HEAD requests for $wait_url" "$CURL_LOG"
    grep -Fq -- "Asset $wait_url is still unavailable in non-interactive mode" "$tmp/aur.err" || fail "CDN exhaustion error missing non-interactive message" "$tmp/aur.err"
    grep -Fq -- '--no-wait' "$tmp/aur.err" || fail "CDN exhaustion error did not mention --no-wait" "$tmp/aur.err"
}

check_cdn_retries "other.zip" "demo-1.0.0.tar.gz" 22
check_cdn_retries "other.zip" "demo-1.0.0.tar.gz" 28
check_cdn_retries "demo-1.0.0.tar.gz" "demo-1.0.0.tar.gz.sig" 28

# Overwrite mode: AURGEN_OVERWRITE_ASSETS=1 and --overwrite-assets replace existing assets unattended (including under --non-interactive) and report accurately on --dry-run.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
mark_release "v1.0.0" $'demo-1.0.0.tar.gz\ndemo-1.0.0.tar.gz.sig'
if ! RUN_DRY=1 run_aur; then
    fail "default dry-run with existing release assets failed" "$tmp/aur.err"
fi
grep -F -q 'Would prompt to overwrite and upload demo-1.0.0.tar.gz and demo-1.0.0.tar.gz.sig to GitHub release v1.0.0.' "$tmp/aur.out" "$tmp/aur.err" \
    || fail "default dry-run should report it would prompt to overwrite" "$tmp/aur.out"
[[ ! -s "$GH_LOG.actions" ]] || fail "default dry-run should not upload assets" "$GH_LOG.actions"

if ! AURGEN_OVERWRITE_ASSETS=1 RUN_DRY=1 run_aur; then
    fail "overwrite dry-run with existing release assets failed" "$tmp/aur.err"
fi
grep -F -q 'Would overwrite and upload demo-1.0.0.tar.gz and demo-1.0.0.tar.gz.sig to GitHub release v1.0.0 without prompting.' "$tmp/aur.out" "$tmp/aur.err" \
    || fail "overwrite dry-run should report it would overwrite and upload without prompting" "$tmp/aur.out"
if grep -F -q 'Would prompt to overwrite' "$tmp/aur.out" "$tmp/aur.err"; then
    fail "overwrite dry-run still reported that it would prompt" "$tmp/aur.out"
fi
[[ ! -s "$GH_LOG.actions" ]] || fail "overwrite dry-run should not upload assets" "$GH_LOG.actions"

if ! AURGEN_OVERWRITE_ASSETS=0 AURGEN_NON_INTERACTIVE=1 run_aur; then
    fail "AURGEN_OVERWRITE_ASSETS=0 run with existing release assets failed" "$tmp/aur.err"
fi
assert_same_tag "v1.0.0" 0 "AURGEN_OVERWRITE_ASSETS=0 keeps existing assets"
grep -F -q 'Skipped uploading; using existing asset.' "$tmp/aur.out" \
    || fail "AURGEN_OVERWRITE_ASSETS=0 should keep existing asset" "$tmp/aur.out"

if ! AURGEN_OVERWRITE_ASSETS=1 AURGEN_NON_INTERACTIVE=1 run_aur; then
    fail "AURGEN_OVERWRITE_ASSETS=1 unattended overwrite run failed" "$tmp/aur.err"
fi
assert_same_tag "v1.0.0" 1 "AURGEN_OVERWRITE_ASSETS=1 unattended overwrite uploads replacement tarball and signature"
grep -F -q 'Overwrite requested (--overwrite-assets / AURGEN_OVERWRITE_ASSETS=1); replacing existing asset without prompting.' "$tmp/aur.out" \
    || fail "AURGEN_OVERWRITE_ASSETS=1 should log explicit overwrite notice" "$tmp/aur.out"
grep -F -q 'Asset(s) overwritten.' "$tmp/aur.out" \
    || fail "AURGEN_OVERWRITE_ASSETS=1 should log asset(s) overwritten" "$tmp/aur.out"
grep -F -q 'Uploaded to existing GitHub release v1.0.0.' "$tmp/aur.err" \
    || fail "AURGEN_OVERWRITE_ASSETS=1 should report upload to existing GitHub release" "$tmp/aur.err"
if grep -F -q 'Skipped uploading; using existing asset.' "$tmp/aur.out" || grep -F -q 'No upload was performed.' "$tmp/aur.err"; then
    fail "AURGEN_OVERWRITE_ASSETS=1 should not report skipped upload" "$tmp/aur.out"
fi

# Overwrite the assets in the explicitly selected owner's fork.
git -C "$repo" remote remove origin >/dev/null 2>&1 || true
git -C "$repo" remote add origin "https://github.com/other-fork/demo.git" || exit 1
: > "$GH_LOG"
: > "$GH_LOG.actions"
: >| "$CURL_LOG"
if ! (
    cd "$repo" || exit 1
    export PATH="$stub:$PATH"
    export HOME="$tmp/cli-home" XDG_STATE_HOME="$tmp/cli-state" XDG_DATA_HOME="$tmp/cli-data" XDG_CONFIG_HOME="$tmp/cli-config"
    mkdir -p "$HOME" "$XDG_STATE_HOME" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME"
    export GH_USER=example GPG_KEY_ID="$signing_key" AURGEN_OVERWRITE_ASSETS=0
    "$ROOT/bin/aurgen" -n --overwrite-assets --non-interactive --no-wait aur
) >"$tmp/cli-ow.out" 2>"$tmp/cli-ow.err" < /dev/null; then
    fail "CLI --overwrite-assets --non-interactive --no-wait aur failed" "$tmp/cli-ow.err"
fi
assert_same_tag "v1.0.0" 1 "CLI --overwrite-assets overrides AURGEN_OVERWRITE_ASSETS=0 and uploads replacement assets"
if grep -Eq -- '(^| )-I( |$)' "$CURL_LOG"; then
    fail "CLI --no-wait should skip post-upload HEAD requests" "$CURL_LOG"
fi
grep -F -q 'Overwrite requested (--overwrite-assets / AURGEN_OVERWRITE_ASSETS=1); replacing existing asset without prompting.' "$tmp/cli-ow.out" \
    || fail "CLI --overwrite-assets did not log overwrite notice" "$tmp/cli-ow.out"
grep -F -q 'Uploaded to existing GitHub release v1.0.0.' "$tmp/cli-ow.err" \
    || fail "CLI --overwrite-assets did not report upload to existing release" "$tmp/cli-ow.err"

# Release creation with a local tag must target the resolved local tag's commit sha.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
tag_commit="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" tag -a v1.0.0 -m "release v1.0.0"
printf 'y\n' >> "$repo/payload.txt"
git -C "$repo" commit -q -am "advance branch tip"
branch_tip="$(git -C "$repo" rev-parse HEAD)"
if ! CURL_STATUS=22 GH_AUTH_FAIL=0 run_aur; then
    fail "release creation with local tag failed" "$tmp/aur.err"
fi
if ! grep -F -q -- "--target $tag_commit" < <(grep -F 'release create' "$GH_LOG"); then
    fail "release create should target the local tag's commit $tag_commit" "$GH_LOG"
fi
if grep -F -q -- "--target $branch_tip" < <(grep -F 'release create' "$GH_LOG"); then
    fail "release create should not target the default branch tip $branch_tip" "$GH_LOG"
fi

# Without --notes-file, the CHANGELOG.md section for the release version becomes the notes;
# without such a section the notes are generated.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
printf '%s\n' '# Changelog' '' '## [1.0.0] - 2026-01-01' '' '- First release' '- Packaged with aurgen' '' '## [0.9.0]' '' '- Beta' >| "$repo/CHANGELOG.md"
rm -f "$GH_LOG.notes"
if ! CURL_STATUS=22 GH_AUTH_FAIL=0 run_aur; then
    fail "a release with a CHANGELOG.md section failed" "$tmp/aur.err"
fi
grep -E -q '^release create .*--notes-file' "$GH_LOG" || fail "the CHANGELOG.md section was not passed as --notes-file" "$GH_LOG"
[[ "$(cat "$GH_LOG.notes")" == $'- First release\n- Packaged with aurgen' ]] || fail "the release notes were not exactly the 1.0.0 section" "$GH_LOG.notes"
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
printf '%s\n' '# Changelog' '' '## [0.9.0]' '' '- Beta' >| "$repo/CHANGELOG.md"
if ! CURL_STATUS=22 GH_AUTH_FAIL=0 run_aur; then
    fail "a release without a matching CHANGELOG.md section failed" "$tmp/aur.err"
fi
grep -E -q '^release create .*--generate-notes' "$GH_LOG" || fail "without a matching section the notes should be generated" "$GH_LOG"
rm -f "$repo/CHANGELOG.md"

# --json aur prints one JSON object on stdout and sends all logs to stderr.
git -C "$repo" remote set-url origin "https://github.com/example/demo.git" || exit 1
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
rm -f "$repo/aur/PKGBUILD" "$repo/aur/PKGBUILD.prev" "$repo/aur/.SRCINFO" "$repo/aur/.SRCINFO.prev"
if ! (
    cd "$repo" || exit 1
    export PATH="$stub:$PATH"
    export HOME="$tmp/cli-home" XDG_STATE_HOME="$tmp/cli-state" XDG_DATA_HOME="$tmp/cli-data" XDG_CONFIG_HOME="$tmp/cli-config"
    mkdir -p "$HOME" "$XDG_STATE_HOME" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME"
    export GPG_KEY_ID="$signing_key" CURL_STATUS=22 GH_AUTH_FAIL=0
    "$ROOT/bin/aurgen" --json --no-wait aur
) >"$tmp/json-created.out" 2>"$tmp/json-created.err" < /dev/null; then
    fail "CLI --json --no-wait aur (new release) failed" "$tmp/json-created.err"
fi
grep -Fxq "url='https://github.com/upstream/demo'" "$repo/aur/PKGBUILD" || fail "release recipe dropped the upstream homepage" "$repo/aur/PKGBUILD"
if grep -F -q 'Preparation complete.' "$tmp/json-created.out" || grep -F -q 'Next:' "$tmp/json-created.out"; then
    fail "--json aur leaked log lines to stdout" "$tmp/json-created.out"
fi
grep -F -q 'Preparation complete.' "$tmp/json-created.err" || fail "--json aur did not write log lines to stderr" "$tmp/json-created.err"
python3 -m json.tool "$tmp/json-created.out" >/dev/null || fail "--json aur (created) stdout rejected by python3 -m json.tool" "$tmp/json-created.out"
python3 - "$tmp/json-created.out" <<'PY' || fail "--json aur (created) payload mismatch" "$tmp/json-created.out"
import json, sys
with open(sys.argv[1]) as fh:
    data = json.load(fh)
assert set(data.keys()) == {"package", "version", "release_tag", "tarball_url", "release", "uploaded", "dry_run"}, data
assert data["package"] == "demo", data
assert data["version"] == "1.0.0-1", data
assert data["release_tag"] == "v1.0.0", data
assert data["tarball_url"] == "https://github.com/example/demo/releases/download/v1.0.0/demo-1.0.0.tar.gz", data
assert data["release"] == "created", data
assert data["uploaded"] == ["demo-1.0.0.tar.gz", "demo-1.0.0.tar.gz.sig"], data
assert data["dry_run"] is False, data
PY

# Rerun against the existing release reports "existing" and an empty uploaded list.
if ! (
    cd "$repo" || exit 1
    export PATH="$stub:$PATH"
    export HOME="$tmp/cli-home" XDG_STATE_HOME="$tmp/cli-state" XDG_DATA_HOME="$tmp/cli-data" XDG_CONFIG_HOME="$tmp/cli-config"
    export GPG_KEY_ID="$signing_key"
    "$ROOT/bin/aurgen" --json --no-wait aur
) >"$tmp/json-existing.out" 2>"$tmp/json-existing.err" < /dev/null; then
    fail "CLI --json --no-wait aur (existing release) failed" "$tmp/json-existing.err"
fi
if grep -F -q 'Preparation complete.' "$tmp/json-existing.out"; then
    fail "--json aur (existing) leaked log lines to stdout" "$tmp/json-existing.out"
fi
python3 -m json.tool "$tmp/json-existing.out" >/dev/null || fail "--json aur (existing) stdout rejected by python3 -m json.tool" "$tmp/json-existing.out"
python3 - "$tmp/json-existing.out" <<'PY' || fail "--json aur (existing) payload mismatch" "$tmp/json-existing.out"
import json, sys
with open(sys.argv[1]) as fh:
    data = json.load(fh)
assert data["package"] == "demo", data
# The rerun's PKGBUILD equals the previous one, so its pkgrel is kept.
assert data["version"] == "1.0.0-1", data
assert data["release_tag"] == "v1.0.0", data
assert data["release"] == "existing", data
assert data["uploaded"] == [], data
assert data["dry_run"] is False, data
PY

# Dry run with --json prints dry_run=true and release="none" when missing.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
if ! (
    cd "$repo" || exit 1
    export PATH="$stub:$PATH"
    export HOME="$tmp/cli-home" XDG_STATE_HOME="$tmp/cli-state" XDG_DATA_HOME="$tmp/cli-data" XDG_CONFIG_HOME="$tmp/cli-config"
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN CURL_STATUS=22
    "$ROOT/bin/aurgen" --json --dry-run aur
) >"$tmp/json-dry.out" 2>"$tmp/json-dry.err" < /dev/null; then
    fail "CLI --json --dry-run aur failed" "$tmp/json-dry.err"
fi
if grep -F -q 'Preparation complete.' "$tmp/json-dry.out"; then
    fail "--json --dry-run aur leaked log lines to stdout" "$tmp/json-dry.out"
fi
python3 - "$tmp/json-dry.out" <<'PY' || fail "--json --dry-run aur payload mismatch" "$tmp/json-dry.out"
import json, sys
with open(sys.argv[1]) as fh:
    data = json.load(fh)
assert data["release"] == "none", data
assert data["uploaded"] == [], data
assert data["dry_run"] is True, data
PY

# Failed aur run under --json prints no JSON on stdout and keeps non-zero exit code.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
if (
    cd "$repo" || exit 1
    export PATH="$stub:$PATH"
    export HOME="$tmp/cli-home" XDG_STATE_HOME="$tmp/cli-state" XDG_DATA_HOME="$tmp/cli-data" XDG_CONFIG_HOME="$tmp/cli-config"
    export GPG_KEY_ID="$signing_key" CURL_STATUS=22 GH_AUTH_FAIL=1
    "$ROOT/bin/aurgen" --json --no-wait aur
) >"$tmp/json-fail.out" 2>"$tmp/json-fail.err" < /dev/null; then
    fail "CLI --json aur with unauthenticated gh unexpectedly succeeded" "$tmp/json-fail.err"
fi
[[ ! -s "$tmp/json-fail.out" ]] || fail "failed --json aur printed output to stdout" "$tmp/json-fail.out"

# --json with local is still refused.
if (
    cd "$repo" || exit 1
    export PATH="$stub:$PATH"
    export HOME="$tmp/cli-home" XDG_STATE_HOME="$tmp/cli-state" XDG_DATA_HOME="$tmp/cli-data" XDG_CONFIG_HOME="$tmp/cli-config"
    "$ROOT/bin/aurgen" --json local
) >"$tmp/json-local.out" 2>"$tmp/json-local.err" < /dev/null; then
    fail "--json local unexpectedly succeeded" "$tmp/json-local.err"
fi
grep -F -q -- '--json is only valid with aur, aur-status, doctor, config detect, config show effective, lint, or test' "$tmp/json-local.err" \
    || fail "--json local did not print expected error message" "$tmp/json-local.err"

# A release-please heading "[1.0.0](url) (date)" matches, and a "# comment" inside a code
# fence does not end the section.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
printf '%s\n' '# Changelog' '' '## [1.0.0](https://github.com/example/demo/compare/v0.9.0...v1.0.0) (2026-01-01)' '' '- New flag:' '```bash' '# enable it' 'demo --foo' '```' '- Other fix' '' '## [0.9.0]' '' '- Beta' >| "$repo/CHANGELOG.md"
rm -f "$GH_LOG.notes"
if ! CURL_STATUS=22 GH_AUTH_FAIL=0 run_aur; then
    fail "a release with a release-please CHANGELOG.md section failed" "$tmp/aur.err"
fi
[[ "$(cat "$GH_LOG.notes")" == $'- New flag:\n```bash\n# enable it\ndemo --foo\n```\n- Other fix' ]] || fail "the release-please section with a code fence was not used whole" "$GH_LOG.notes"
rm -f "$repo/CHANGELOG.md"

