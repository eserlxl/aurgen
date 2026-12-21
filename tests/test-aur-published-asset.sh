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
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=tag.gpgsign GIT_CONFIG_VALUE_1=false
tmp="$(mktemp -d)" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
unset RELEASE AURGEN_LIB_DIR AURGEN_CONFIG_FILE GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    AURGEN_NON_INTERACTIVE AURGEN_OVERWRITE_ASSETS DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH UPD_STATUS \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO \
    AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

export HOME="$tmp/home"
export XDG_STATE_HOME="$tmp/state"
export XDG_DATA_HOME="$tmp/data"
export XDG_CONFIG_HOME="$tmp/config"
export GNUPGHOME="$tmp/gnupg"
# A valid temporary path may contain spaces.
export TMPDIR="$tmp/tmp dir"
mkdir -p "$HOME" "$XDG_STATE_HOME" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME" "$TMPDIR"
mkdir -m 700 "$GNUPGHOME"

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

export UPD_LOG="$tmp/updpkgsums.log"
export GPG_LOG="$tmp/gpg.log"
export LOCAL_TARBALL="$tmp/repo/aur/demo-1.0.0.tar.gz"
export CURL_LOG="$tmp/curl.log"
export GH_LOG="$tmp/gh.log"
export GH_STATE="$tmp/gh-state"
export PUBLISHED_TARBALL="$tmp/published-tarball.tar.gz"
export PUBLISHED_SIG="$tmp/published-tarball.tar.gz.sig"
mkdir -p "$GH_STATE"
printf 'fake-sig\n' >| "$PUBLISHED_SIG"

export MAKEPKG_LOG="$tmp/makepkg.log"
# Model the checks real makepkg makes before it verifies sources: the recipe's arch must
# include the host's (x86_64 here) unless --ignorearch, and a package already in PKGDEST
# stops the run unless --force.
cat > "$stub/makepkg" << 'EOF'
#!/bin/bash
[[ " $* " == *' --verifysource '* ]] || exit 0
printf '%s\n' "$*" >> "$MAKEPKG_LOG"
ignorearch=0
force=0
for arg in "$@"; do
    case "$arg" in
        -A|--ignorearch) ignorearch=1 ;;
        -f|--force) force=1 ;;
    esac
done
source ./PKGBUILD || exit 1
carch=x86_64
if (( ! ignorearch )) && [[ " ${arch[*]} " != *" $carch "* && " ${arch[*]} " != *' any '* ]]; then
    echo "==> ERROR: $pkgname is not available for the '$carch' architecture." >&2
    exit 1
fi
pkgarch="$carch"
[[ "${arch[*]}" == any ]] && pkgarch=any
if (( ! force )) && [[ -f "${PKGDEST:-$PWD}/$pkgname-$pkgver-$pkgrel-$pkgarch.pkg.tar.zst" ]]; then
    echo "==> ERROR: A package has already been built. (use -f to overwrite)" >&2
    exit 13
fi
exit "${MAKEPKG_VERIFY_STATUS:-0}"
EOF

cat > "$stub/updpkgsums" << 'EOF'
#!/bin/bash
printf 'updpkgsums %s\n' "$*" >> "$UPD_LOG"
# Record the signature bytes updpkgsums would hash.
for f in ./*.sig ./*.asc; do
    [[ -f "$f" ]] && printf 'hashed-sig %s\n' "$(cat "$f")" >> "$UPD_LOG"
done
[[ "${UPD_STATUS:-0}" == 0 ]] || exit 1
if [[ -f PKGBUILD ]]; then
    sed -i "s/^b2sums=.*/b2sums=('pinned' 'SKIP')/" PKGBUILD
fi
exit 0
EOF

# --verify takes exactly the downloaded signature and then the local release archive.
# Anything else is refused without a status line. Accepted operands are logged, so a
# rejected signature is not mistaken for a bad invocation.
cat > "$stub/gpg" << 'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GPG_LOG"
if [[ "$1" == --detach-sign ]]; then
    while (( $# > 1 )) && [[ "$1" != --output ]]; do shift; done
    [[ "$1" == --output ]] || exit 1
    printf 'local-signature-bytes\n' >| "$2"
    exit
fi
verify=0
operands=()
while (( $# > 0 )); do
    case "$1" in
        --verify) verify=1 ;;
        --status-fd) shift ;;
        -*) ;;
        *) operands+=("$1") ;;
    esac
    shift
done
if (( verify )); then
    if (( ${#operands[@]} != 2 )) ||
        [[ "${operands[0]}" != "$TMPDIR"/*/demo-1.0.0.tar.gz.sig ]] ||
        ! cmp -s "${operands[0]}" "$PUBLISHED_SIG" ||
        [[ ! "${operands[1]}" -ef "$LOCAL_TARBALL" ]]; then
        echo "gpg stub: --verify needs the downloaded signature and the local archive" >&2
        exit 2
    fi
    echo 'verify-operands-ok' >> "$GPG_LOG"
    if [[ "${GPG_STATUS:-0}" == 0 ]]; then
        printf '[GNUPG:] VALIDSIG AAAA 2026-01-01 0 4 0 1 10 00 %s\n' "${GPG_SIGNER:-$GPG_KEY_ID}"
    fi
fi
exit "${GPG_STATUS:-0}"
EOF

cat > "$stub/curl" << 'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$CURL_LOG"
out=""
url=""
head_only=0
while (( $# > 0 )); do
    case "$1" in
        -o|--output)
            out="${2:-}"
            shift 2
            ;;
        -I|--head)
            head_only=1
            shift
            ;;
        -*)
            if [[ "$1" == "--max-time" ]]; then
                shift 2
            else
                shift
            fi
            ;;
        *)
            url="$1"
            shift
            ;;
    esac
done
if (( head_only )); then
    # Print the final HTTP code like curl -w: exit 22 alone no longer proves a 404.
    case "${CURL_HEAD_STATUS:-0}" in
        0) printf '\n200' ;;
        22) printf '\n404' ;;
        *) printf '\n000' ;;
    esac
    exit "${CURL_HEAD_STATUS:-0}"
fi
case "${CURL_FAIL_ON:-}" in
    all)
        exit "${CURL_STATUS:-22}"
        ;;
    tarball)
        if [[ "$url" != *.sig && "$url" != *.asc ]]; then
            exit "${CURL_STATUS:-22}"
        fi
        ;;
    sig)
        if [[ "$url" == *.sig || "$url" == *.asc ]]; then
            exit "${CURL_STATUS:-22}"
        fi
        ;;
esac
if [[ -n "$out" ]]; then
    if [[ "$url" == *.sig || "$url" == *.asc ]]; then
        cp -f "$PUBLISHED_SIG" "$out" || exit 1
    else
        cp -f "$PUBLISHED_TARBALL" "$out" || exit 1
    fi
fi
# A download that was served succeeded; CURL_STATUS only applies to the URLs failed above.
exit 0
EOF

cat > "$stub/gh" << 'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_LOG"
action="${2:-}"
tag="${3:-}"
case "$1 $action" in
    "release view"|"release upload"|"release create")
        args=("$@")
        repo=""
        for (( i=3; i<${#args[@]}; i++ )); do
            if [[ "${args[i]}" == --repo ]]; then
                repo="${args[i+1]:-}"
            fi
        done
        if [[ "$repo" != example/demo ]]; then
            echo "Expected --repo example/demo" >&2
            exit 2
        fi
        ;;
esac
case "$1 $action" in
    "auth status")
        exit 0
        ;;
    "release view")
        if [[ "$*" == *"--json"* ]]; then
            if [[ -f "$GH_STATE/$tag.assets" ]]; then
                if [[ "$*" == *databaseId* ]]; then
                    cat "$GH_STATE/$tag.assets"
                else
                    # A names-only query never sees the release line or the asset IDs.
                    awk -F '\t' '!(NR == 1 && $1 == "public") { print $1 }' "$GH_STATE/$tag.assets"
                fi
                exit 0
            fi
            exit 1
        fi
        if [[ -f "$GH_STATE/$tag.exists" ]]; then
            exit 0
        fi
        exit 1
        ;;
    "release upload"|"release create")
        printf '%s\n' "$tag" >> "$GH_LOG.actions"
        for arg in "${@:4}"; do
            if [[ -f "$arg" ]]; then
                basename "$arg" >> "$GH_LOG.actions"
            fi
        done
        exit 0
        ;;
    "api "*)
        # ID-based asset calls against an inventory of "public<TAB>release id" followed by
        # "name<TAB>state<TAB>asset id" rows.
        endpoint="" method=GET file="" name="" accept="" query=""
        shift
        while (( $# )); do
            case "$1" in
                https://*) endpoint="$1"; shift ;;
                --method) method="$2"; shift 2 ;;
                --input) method=POST; file="$2"; shift 2 ;;
                -f) name="${2#name=}"; shift 2 ;;
                -H) [[ "$2" != "Accept: "* ]] || accept="${2#Accept: }"; shift 2 ;;
                -q) query="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        case "$endpoint" in
            https://uploads.github.com/repos/example/demo/releases/*/assets)
                [[ "$method" == POST && -f "$file" && "${file##*/}" == "$name" ]] || exit 2
                [[ "$name" != "${GH_FAIL_UPLOAD:-}" ]] || exit 1
                release_id="${endpoint%/assets}"
                release_id="${release_id##*/}"
                for inventory in "$GH_STATE"/*.assets; do
                    [[ -f "$inventory" && "$(head -n 1 "$inventory")" == $'public\t'"$release_id" ]] || continue
                    awk -F '\t' -v name="$name" '$1 == name { found = 1 } END { exit found }' "$inventory" || exit 1
                    last=100
                    [[ ! -f "$GH_STATE/last-id" ]] || read -r last < "$GH_STATE/last-id"
                    id=$((last + 1))
                    echo "$id" > "$GH_STATE/last-id"
                    mkdir -p "$GH_STATE/uploaded"
                    cp -f -- "$file" "$GH_STATE/uploaded/$name"
                    printf '%s\tuploaded\t%s\n' "$name" "$id" >> "$inventory"
                    printf 'upload %s\n' "$name" >> "$GH_LOG.actions"
                    # Answer with the asset object, or with the caller's -q projection of it.
                    asset=$(printf '{"id":%s,"name":"%s","state":"uploaded"}' "$id" "$name")
                    if [[ -n "$query" ]]; then jq -r "$query" <<< "$asset"; else printf '%s\n' "$asset"; fi
                    exit
                done
                exit 1
                ;;
            https://api.github.com/repos/example/demo/releases/assets/*)
                id="${endpoint##*/}"
                for inventory in "$GH_STATE"/*.assets; do
                    [[ -f "$inventory" ]] || continue
                    name=$(awk -F '\t' -v id="$id" 'NR > 1 && $3 == id { print $1; exit }' "$inventory")
                    [[ -n "$name" ]] || continue
                    case "$method" in
                        GET)
                            # GitHub serves the asset bytes only for the binary media type.
                            if [[ "$accept" != application/octet-stream ]]; then
                                printf '{"id":%s,"name":"%s","state":"uploaded"}\n' "$id" "$name"
                            elif [[ "$name" == *.sig || "$name" == *.asc ]]; then
                                cat "$PUBLISHED_SIG"
                            else
                                cat "$PUBLISHED_TARBALL"
                            fi
                            ;;
                        DELETE)
                            awk -F '\t' -v id="$id" 'NR == 1 || $3 != id' "$inventory" > "$inventory.new" \
                                && mv -f -- "$inventory.new" "$inventory" || exit 1
                            printf 'delete %s\n' "$id" >> "$GH_LOG.actions"
                            ;;
                        *) exit 2 ;;
                    esac
                    exit
                done
                exit 1
                ;;
        esac
        exit 2
        ;;
esac
exit 1
EOF

chmod +x "$stub/makepkg" "$stub/updpkgsums" "$stub/gpg" "$stub/curl" "$stub/gh"

repo="$tmp/repo"
mkdir -p "$repo/aur"
git -C "$repo" init -q
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
printf 'x\n' > "$repo/payload.txt"
git -C "$repo" add payload.txt
git -C "$repo" commit -q -m init || fail "test repo commit failed"
cat > "$repo/aur/PKGBUILD.0" << 'EOF'
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc='demo'
arch=('x86_64')
url='https://example.com'
license=('GPL-3.0-or-later')
source=("https://example.com/demo-1.0.0.tar.gz")
b2sums=('SKIP')
EOF

mark_release() {
    local tag="$1"
    local assets="$2"
    touch "$GH_STATE/$tag.exists"
    printf '%s\n' "$assets" > "$GH_STATE/$tag.assets"
}

reset_pkgbuild() {
    cp -f "$repo/aur/PKGBUILD.0" "$repo/aur/PKGBUILD"
}

assert_tmpdir_clean() {
    local label="$1"
    local leftover
    leftover="$(find "$TMPDIR" -mindepth 1 -maxdepth 1 2>/dev/null || true)"
    if [[ -n "$leftover" ]]; then
        fail "$label: mktemp dir was not cleaned up: $leftover"
    fi
}

run_aur() {
    : > "$GH_LOG"
    : > "$GH_LOG.actions"
    : > "$UPD_LOG"
    : > "$GPG_LOG"
    : > "$CURL_LOG"
    : > "$tmp/err.log"
    : > "$tmp/out.log"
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
        export ascii_armor="${RUN_ASCII_ARMOR:-0}"
        export PKGNAME=demo
        export GH_USER=example
        export GPG_KEY_ID="${RUN_GPG_KEY_ID-0123456789ABCDEF0123456789ABCDEF01234567}"
        export LIB_INSTALL_DIR="$tmp/nolib"
        mkdir -p "$LIB_INSTALL_DIR"
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        filter_pkgbuild_sources() { cat; }
        mode_aur
    ) >"$tmp/aur.out" 2>"$tmp/aur.err" < /dev/null
}

reset_pkgbuild
# A real release must reject the dry-run key before signing or uploading.
if AURGEN_MODE=test RUN_GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN CURL_HEAD_STATUS=22 run_aur; then
    fail "a real release accepted the dry-run key" "$tmp/aur.out"
fi
grep -Fq 'TEST_KEY_FOR_DRY_RUN' "$tmp/aur.err" || fail "the signing error should name the dry-run key" "$tmp/aur.err"
[[ ! -s "$GPG_LOG" && ! -s "$GH_LOG.actions" ]] || fail "the dry-run key reached signing or upload"
[[ ! -s "$UPD_LOG" ]] || fail "the dry-run key reached updpkgsums"
[[ ! -e "$repo/aur/demo-1.0.0.tar.gz.sig" ]] || fail "a real release created a dummy signature"

# No release yet: the HEAD probe must say the asset is missing, so this run uploads.
if ! CURL_HEAD_STATUS=22 run_aur; then
    fail "initial aur upload run failed" "$tmp/aur.err"
fi
[[ -s "$repo/aur/demo-1.0.0.tar.gz" ]] || fail "initial aur run did not create demo-1.0.0.tar.gz"
[[ -s "$repo/aur/demo-1.0.0.tar.gz.sig" ]] || fail "initial aur run did not create a nonempty signature"
cp -f "$repo/aur/demo-1.0.0.tar.gz" "$tmp/exact-local.tar.gz"

# The gpg stub accepts only the downloaded signature followed by the local archive.
download_dir="$TMPDIR/download"
mkdir -p "$download_dir"
downloaded_sig="$download_dir/demo-1.0.0.tar.gz.sig"
downloaded_tarball="$download_dir/demo-1.0.0.tar.gz"
cp -f "$PUBLISHED_SIG" "$downloaded_sig"
cp -f "$LOCAL_TARBALL" "$downloaded_tarball"
stub_verify() {
    GPG_KEY_ID=0123456789ABCDEF "$stub/gpg" --status-fd 1 --verify "$@" 2>/dev/null
}
reject_verify() {
    local label="$1" verdict
    shift
    if verdict="$(stub_verify "$@")" || [[ -n "$verdict" ]]; then
        fail "the gpg stub accepted $label"
    fi
}
[[ "$(stub_verify "$downloaded_sig" "$LOCAL_TARBALL")" == *VALIDSIG* ]] \
    || fail "the gpg stub rejected the downloaded signature and local archive"
reject_verify "no operands"
reject_verify "a missing archive" "$downloaded_sig"
reject_verify "swapped operands" "$LOCAL_TARBALL" "$downloaded_sig"
reject_verify "the local signature" "$LOCAL_TARBALL.sig" "$LOCAL_TARBALL"
reject_verify "the downloaded archive" "$downloaded_sig" "$downloaded_tarball"
reject_verify "an extra operand" "$downloaded_sig" "$LOCAL_TARBALL" "$downloaded_tarball"
printf 'local-signature-bytes\n' >| "$downloaded_sig"
reject_verify "signature bytes that were not published" "$downloaded_sig" "$LOCAL_TARBALL"
rm -r -- "$download_dir"

# With a signing key, a checksum failure must still stop the release before .SRCINFO.
rm -f "$repo/aur/.SRCINFO"
if UPD_STATUS=1 CURL_HEAD_STATUS=22 run_aur; then
    fail "aur continued after updpkgsums failed" "$tmp/aur.out"
fi
grep -Fxq 'hashed-sig local-signature-bytes' "$UPD_LOG" || fail "updpkgsums did not receive the signed asset" "$UPD_LOG"
grep -Fq 'updpkgsums failed' "$tmp/aur.err" || fail "aur did not report the checksum failure" "$tmp/aur.err"
[[ ! -e "$repo/aur/.SRCINFO" ]] || fail "aur generated .SRCINFO after updpkgsums failed"

# 1. Published tarball differs from local $out/$TARBALL: exit non-zero before updpkgsums,
# print "differs from the local ... rerun with --overwrite-assets", and leave PKGBUILD unwritten.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
mark_release "v1.0.0" $'demo-1.0.0.tar.gz\ndemo-1.0.0.tar.gz.sig'
printf 'different-published-tarball-bytes\n' >| "$PUBLISHED_TARBALL"
reset_pkgbuild
if GPG_STATUS=0 run_aur; then
    fail "aur mode should fail when published tarball differs from local tarball" "$tmp/aur.out"
fi
if [[ -s "$UPD_LOG" ]]; then
    fail "updpkgsums should not run when published tarball differs" "$UPD_LOG"
fi
grep -E -q 'differs from the local .*rerun with --overwrite-assets' "$tmp/aur.err" \
    || fail "tarball mismatch should print 'differs from the local ... rerun with --overwrite-assets'" "$tmp/aur.err"
grep -F -q 'demo-1.0.0.tar.gz' "$tmp/aur.err" \
    || fail "tarball mismatch should name demo-1.0.0.tar.gz" "$tmp/aur.err"
if grep -F -q 'releases/download/' "$repo/aur/PKGBUILD" || grep -F -q "b2sums=('pinned'" "$repo/aur/PKGBUILD"; then
    fail "tarball mismatch should leave PKGBUILD release source and checksums unwritten" "$repo/aur/PKGBUILD"
fi
# Downloads give up on a stall, not after a fixed total time.
grep -F -q -- '--speed-time 30' "$CURL_LOG" || fail "the asset download should use a stall limit" "$CURL_LOG"
assert_tmpdir_clean "tarball mismatch"

# 2. Published tarball has identical bytes and gpg stub exits 0: aur mode continues and updates PKGBUILD.
cp -f "$tmp/exact-local.tar.gz" "$PUBLISHED_TARBALL"
reset_pkgbuild
if ! GPG_STATUS=0 run_aur; then
    fail "aur mode should succeed when published tarball matches and gpg --verify exits 0" "$tmp/aur.err"
fi
grep -Fxq 'verify-operands-ok' "$GPG_LOG" || fail "aur mode should run gpg --verify on the published signature" "$GPG_LOG"
[[ -s "$UPD_LOG" ]] || fail "updpkgsums should run after published assets verify" "$tmp/aur.out"
grep -F -q 'https://github.com/example/demo/releases/download/v1.0.0/demo-1.0.0.tar.gz' "$repo/aur/PKGBUILD" \
    || fail "PKGBUILD should contain the verified release tarball URL" "$repo/aur/PKGBUILD"
grep -F -q "b2sums=('pinned' 'SKIP')" "$repo/aur/PKGBUILD" \
    || fail "PKGBUILD should contain the pinned checksums after verification" "$repo/aur/PKGBUILD"
assert_tmpdir_clean "verified asset reuse"

# Source verification ignores the host architecture. The old call failed on a valid
# foreign-arch recipe because real makepkg checks arch before it verifies sources.
cp -f "$repo/aur/PKGBUILD.0" "$tmp/PKGBUILD.0.orig"
sed -i "s/^arch=.*/arch=('aarch64')/" "$repo/aur/PKGBUILD.0"
reset_pkgbuild
: > "$MAKEPKG_LOG"
if ! GPG_STATUS=0 run_aur; then
    fail "a valid foreign-architecture recipe failed source verification" "$tmp/aur.err"
fi
grep -Fq -- '--verifysource' "$MAKEPKG_LOG" || fail "the foreign-architecture run skipped source verification" "$MAKEPKG_LOG"
cp -f "$tmp/PKGBUILD.0.orig" "$repo/aur/PKGBUILD.0"

# A binary of this release already in PKGDEST does not stop source verification. The old
# call failed because real makepkg refuses an already-built package before verifying.
# reset_pkgbuild leaves pkgrel=1 as the published recipe, so this run builds pkgrel 2.
mkdir -p "$tmp/pkgdest"
printf 'cached-binary-bytes\n' >| "$tmp/pkgdest/demo-1.0.0-2-x86_64.pkg.tar.zst"
cp -f "$tmp/pkgdest/demo-1.0.0-2-x86_64.pkg.tar.zst" "$tmp/cached-binary.orig"
reset_pkgbuild
: > "$MAKEPKG_LOG"
if ! PKGDEST="$tmp/pkgdest" GPG_STATUS=0 run_aur; then
    fail "a release with its binary already in PKGDEST failed source verification" "$tmp/aur.err"
fi
grep -Fxq 'pkgrel=2' "$repo/aur/PKGBUILD" || fail "the cached package does not name this release's pkgrel" "$repo/aur/PKGBUILD"
grep -Fq -- '--verifysource' "$MAKEPKG_LOG" || fail "the cached-package run skipped source verification" "$MAKEPKG_LOG"
cmp -s "$tmp/cached-binary.orig" "$tmp/pkgdest/demo-1.0.0-2-x86_64.pkg.tar.zst" \
    || fail "source verification changed the cached package"

# A bad archive or signature still stops the run before metadata is written.
rm -f "$repo/aur/.SRCINFO"
reset_pkgbuild
if MAKEPKG_VERIFY_STATUS=1 GPG_STATUS=0 run_aur; then
    fail "aur continued after makepkg rejected the release sources" "$tmp/aur.out"
fi
grep -Fq 'could not verify the release archive and signature' "$tmp/aur.err" \
    || fail "a source verification failure was not reported" "$tmp/aur.err"
[[ ! -e "$repo/aur/.SRCINFO" ]] || fail "aur generated .SRCINFO after source verification failed"

# 3. Published tarball matches, but gpg stub exits 1 (old/mismatched signature): stop before updpkgsums and name the signature file.
cp -f "$tmp/exact-local.tar.gz" "$PUBLISHED_TARBALL"
reset_pkgbuild
if GPG_STATUS=1 run_aur; then
    fail "aur mode should fail when gpg --verify rejects the published signature" "$tmp/aur.out"
fi
grep -Fxq 'verify-operands-ok' "$GPG_LOG" || fail "the rejected signature was not checked against the local archive" "$GPG_LOG"
if [[ -s "$UPD_LOG" ]]; then
    fail "updpkgsums should not run when published signature verification fails" "$UPD_LOG"
fi
grep -F -q 'demo-1.0.0.tar.gz.sig' "$tmp/aur.err" \
    || fail "signature mismatch should name demo-1.0.0.tar.gz.sig" "$tmp/aur.err"
grep -F -q -- '--overwrite-assets' "$tmp/aur.err" \
    || fail "signature mismatch should mention --overwrite-assets" "$tmp/aur.err"
if grep -F -q 'releases/download/' "$repo/aur/PKGBUILD" || grep -F -q "b2sums=('pinned'" "$repo/aur/PKGBUILD"; then
    fail "signature mismatch should leave PKGBUILD release source and checksums unwritten" "$repo/aur/PKGBUILD"
fi
assert_tmpdir_clean "signature verification failure"

# 4. Download failure on tarball or signature exits the same way as "GitHub could not be reached" and cleans mktemp dir.
reset_pkgbuild
if CURL_FAIL_ON=tarball CURL_STATUS=22 GPG_STATUS=0 run_aur; then
    fail "aur mode should fail when downloading published tarball fails" "$tmp/aur.out"
fi
[[ ! -s "$UPD_LOG" ]] || fail "updpkgsums should not run when tarball download fails" "$UPD_LOG"
grep -F -q 'GitHub could not be reached for https://github.com/example/demo/releases/download/v1.0.0/demo-1.0.0.tar.gz.' "$tmp/aur.err" \
    || fail "tarball download failure should report GitHub could not be reached" "$tmp/aur.err"
assert_tmpdir_clean "tarball download failure"

reset_pkgbuild
if CURL_FAIL_ON=sig CURL_STATUS=22 GPG_STATUS=0 run_aur; then
    fail "aur mode should fail when downloading published signature fails" "$tmp/aur.out"
fi
[[ ! -s "$UPD_LOG" ]] || fail "updpkgsums should not run when signature download fails" "$UPD_LOG"
grep -F -q 'GitHub could not be reached for https://github.com/example/demo/releases/download/v1.0.0/demo-1.0.0.tar.gz.sig.' "$tmp/aur.err" \
    || fail "signature download failure should report GitHub could not be reached" "$tmp/aur.err"
assert_tmpdir_clean "signature download failure"

# 5. Dry run and --overwrite-assets skip aur_verify_published_assets.
printf 'stale-tarball-bytes\n' >| "$PUBLISHED_TARBALL"
reset_pkgbuild
if ! RUN_DRY=1 RUN_GPG_KEY_ID="" GPG_STATUS=1 run_aur; then
    fail "dry-run should skip published asset download/verification" "$tmp/aur.err"
fi
[[ ! -s "$CURL_LOG" ]] || fail "dry-run should not download published assets with curl" "$CURL_LOG"
[[ ! -s "$GPG_LOG" ]] || fail "dry-run without a signing key called gpg" "$GPG_LOG"

reset_pkgbuild
if ! AURGEN_OVERWRITE_ASSETS=1 GPG_STATUS=1 run_aur; then
    fail "AURGEN_OVERWRITE_ASSETS=1 should upload replacement assets without failing on old published bytes" "$tmp/aur.err"
fi
[[ ! -s "$CURL_LOG" ]] || fail "overwriting assets with no_wait=1 should not download old published assets" "$CURL_LOG"

# A release with the tarball but no signature: the signature goes up only next to a
# published tarball that equals the local build, so a differing tarball stops the run.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
mark_release "v1.0.0" "demo-1.0.0.tar.gz"
printf 'different-published-tarball-bytes\n' >| "$PUBLISHED_TARBALL"
reset_pkgbuild
if CURL_HEAD_STATUS=22 GPG_STATUS=0 run_aur; then
    fail "aur uploaded a signature next to a published tarball that differs" "$tmp/aur.out"
fi
grep -F -q 'differs from the local' "$tmp/aur.err" || fail "a differing published tarball was not reported before the signature upload" "$tmp/aur.err"
[[ ! -s "$GH_LOG.actions" ]] || fail "a signature was uploaded next to a differing published tarball" "$GH_LOG.actions"

# A rerun against a matching release pins the published signature, not the one made locally,
# and the verified signature is the downloaded copy.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
mark_release "v1.0.0" $'demo-1.0.0.tar.gz\ndemo-1.0.0.tar.gz.sig'
cp -f "$tmp/exact-local.tar.gz" "$PUBLISHED_TARBALL"
printf 'published-signature-bytes\n' >| "$PUBLISHED_SIG"
reset_pkgbuild
if ! CURL_HEAD_STATUS=0 GPG_STATUS=0 run_aur; then
    fail "a rerun against a matching release failed" "$tmp/aur.err"
fi
grep -Fxq 'hashed-sig published-signature-bytes' "$UPD_LOG" || fail "updpkgsums did not hash the published signature" "$UPD_LOG"
grep -Fxq 'verify-operands-ok' "$GPG_LOG" || fail "gpg did not verify the downloaded signature" "$GPG_LOG"

# A published signature by another key stops the run before anything is pinned.
reset_pkgbuild
if CURL_HEAD_STATUS=0 GPG_STATUS=0 GPG_SIGNER=0000000000000000000000000000000000000000 run_aur; then
    fail "a published signature by another key was accepted" "$tmp/aur.out"
fi
grep -F -q 'was signed by 0000000000000000000000000000000000000000, not the selected key' "$tmp/aur.err" || fail "a signature by another key was not named" "$tmp/aur.err"
[[ ! -s "$UPD_LOG" ]] || fail "updpkgsums ran after a signature by another key" "$UPD_LOG"

# The advised --overwrite-assets rerun replaces a release whose tarball differs and whose
# signature is missing. The inventory names the release and asset IDs, so the run takes the
# ID-based delete-and-upload path rather than a plain upload of missing names.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
mark_release "v1.0.0" $'public\t42\ndemo-1.0.0.tar.gz\tuploaded\t7'
printf 'different-published-tarball-bytes\n' >| "$PUBLISHED_TARBALL"
reset_pkgbuild
if ! AURGEN_OVERWRITE_ASSETS=1 CURL_HEAD_STATUS=22 GPG_STATUS=0 run_aur; then
    fail "--overwrite-assets did not replace a release with a differing tarball and no signature" "$tmp/aur.err"
fi
if grep -q '^release upload ' "$GH_LOG"; then
    fail "--overwrite-assets used a plain upload instead of replacing assets by ID" "$GH_LOG"
fi
grep -Fxq 'delete 7' "$GH_LOG.actions" || fail "--overwrite-assets did not delete the differing tarball" "$GH_LOG.actions"
grep -Fxq 'upload demo-1.0.0.tar.gz' "$GH_LOG.actions" || fail "--overwrite-assets did not upload the tarball" "$GH_LOG.actions"
grep -Fxq 'upload demo-1.0.0.tar.gz.sig' "$GH_LOG.actions" || fail "--overwrite-assets did not upload the signature" "$GH_LOG.actions"
cmp -s "$repo/aur/demo-1.0.0.tar.gz" "$GH_STATE/uploaded/demo-1.0.0.tar.gz" \
    || fail "--overwrite-assets did not publish the local tarball"
if awk -F '\t' 'NR > 1 && $3 == 7 { found = 1 } END { exit !found }' "$GH_STATE/v1.0.0.assets"; then
    fail "the differing tarball is still listed on the release" "$GH_STATE/v1.0.0.assets"
fi

# When the signature upload fails, the same rerun puts the original tarball bytes back.
rm -rf "$GH_STATE"
mkdir -p "$GH_STATE"
mark_release "v1.0.0" $'public\t42\ndemo-1.0.0.tar.gz\tuploaded\t7\nother.zip\tuploaded\t8'
printf 'original\0published-tarball\n\n' >| "$PUBLISHED_TARBALL"
reset_pkgbuild
if AURGEN_OVERWRITE_ASSETS=1 CURL_HEAD_STATUS=22 GPG_STATUS=0 GH_FAIL_UPLOAD=demo-1.0.0.tar.gz.sig run_aur; then
    fail "--overwrite-assets succeeded although the signature upload failed" "$tmp/aur.out"
fi
grep -Fxq 'delete 7' "$GH_LOG.actions" || fail "the failed overwrite never replaced the original tarball" "$GH_LOG.actions"
cmp -s "$PUBLISHED_TARBALL" "$GH_STATE/uploaded/demo-1.0.0.tar.gz" \
    || fail "a failed overwrite did not restore the original tarball bytes" "$tmp/aur.err"
[[ "$(cut -f1 "$GH_STATE/v1.0.0.assets")" == $'public\nother.zip\ndemo-1.0.0.tar.gz' ]] \
    || fail "a failed overwrite left the wrong release assets" "$GH_STATE/v1.0.0.assets"
grep -Fxq $'other.zip\tuploaded\t8' "$GH_STATE/v1.0.0.assets" \
    || fail "a failed overwrite replaced an unrelated asset" "$GH_STATE/v1.0.0.assets"
assert_tmpdir_clean "failed overwrite recovery"

# doc/AUR.md must describe what aur_upload_assets does when the tarball is published without
# its signature: the overwrite prompt still runs, and a declined overwrite verifies the
# published tarball with cmp before only the missing signature is uploaded.
if [[ -f "$ROOT/doc/AUR.md" ]]; then
    gh_section="$(awk '
        /^### / { in_section = ($0 == "### GitHub CLI Integration"); next }
        in_section
    ' "$ROOT/doc/AUR.md")"
    [[ -n "$gh_section" ]] || fail "doc/AUR.md has no GitHub CLI Integration section"
    grep -F -q -- 'uploaded without asking' <<<"$gh_section" \
        && fail "doc/AUR.md still says a missing signature is uploaded without asking"
    sig_bullet="$(grep -F -- '- When the tarball is on the release but its signature is not' <<<"$gh_section")"
    [[ -n "$sig_bullet" ]] || fail "doc/AUR.md does not describe a release missing only its signature"
    for phrase in '`[y/N]`, default no' '`--overwrite-assets` / `AURGEN_OVERWRITE_ASSETS=1`' \
        'replaces both the tarball and the signature' 'using `cmp`' 'a mismatch stops the run' \
        'only the missing signature is uploaded' '`Uploaded to existing GitHub release <tag>.`'; do
        grep -F -q -- "$phrase" <<<"$sig_bullet" \
            || fail "doc/AUR.md missing-signature bullet does not say: $phrase"
    done
    # The cmp check must come before the signature-only upload.
    [[ "${sig_bullet%%only the missing signature is uploaded*}" == *'using `cmp`'* ]] \
        || fail "doc/AUR.md does not put the cmp check before the signature-only upload"
    grep -F -q -- '- When the release has the signature but not the tarball, the run stops unless overwrite is confirmed' <<<"$gh_section" \
        || fail "doc/AUR.md does not say a signature without its tarball stops unless overwrite is confirmed"
else
    printf 'SKIP: doc/AUR.md absent (trimmed source tree), missing-signature doc row not run\n'
fi
