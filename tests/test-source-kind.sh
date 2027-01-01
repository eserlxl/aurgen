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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-source-kind.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
# aur mode reads pkgrel from the AUR clone dir; never the user's real one.
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config"
export XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state"
export GNUPGHOME="$tmp/gnupg" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
mkdir -m 700 "$GNUPGHOME"
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_LOG AURGEN_ERROR_LOG AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CHROOT_DIR AURGEN_CONFIG_FILE GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO \
    AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

stub="$tmp/bin"
mkdir -p "$stub"
printf '#!/bin/bash\nexit 0\n' > "$stub/makepkg"
# curl -f exits 22 on any HTTP error, so only the final code it writes out (-w) marks a 404.
# A bare exit 22 used to stand for 404, but a 403 or 503 exits 22 too.
printf '#!/bin/bash\n[[ " $* " != *" -w "* ]] || printf "\\n404"\nexit 22\n' > "$stub/curl"
chmod +x "$stub/makepkg" "$stub/curl"

cat > "$stub/gh" << 'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 $2" in
    "release upload"|"release create") exit 0 ;;
    "release view") exit 1 ;;
esac
exit 0
EOF

cat > "$stub/gpg" << 'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GPG_LOG"
if [[ "$*" == *--list-secret-keys* ]]; then
    exit 1
fi
# git ignores GOODSIG unless a status line precedes it. The last VALIDSIG field is the signer.
if [[ "$*" == *--verify* ]]; then
    # git writes the signed payload to stdin; leaving it unread makes git's write fail
    # with EPIPE now and then, and verify-tag then reports a bad signature.
    cat >/dev/null
    subkey=FEDCBA9876543210FEDCBA9876543210FEDCBA98
    printf '%s\n' \
        '[GNUPG:] NEWSIG' \
        "[GNUPG:] GOODSIG ${subkey:24} Test <t@example.com>" \
        "[GNUPG:] VALIDSIG ${subkey} 1700000000 1700000000 0 4 0 22 10 00 ${TAG_SIGNER}" \
        '[GNUPG:] TRUST_ULTIMATE 0 pgp'
    exit 0
fi
args=("$@")
i=0
while (( i < ${#args[@]} )); do
    if [[ "${args[$i]}" == "--output" ]]; then
        printf 'sig\n' > "${args[$((i + 1))]}"
    fi
    i=$((i + 1))
done
exit 0
EOF

cat > "$stub/updpkgsums" << 'EOF'
#!/bin/bash
printf 'called\n' >> "$UPD_LOG"
[[ -f PKGBUILD ]] || exit 1
if [[ -n "${UPD_ARCHIVE_BYTES:-}" ]]; then
    # Like makepkg: reuse a source already in SRCDEST, else download it there.
    source ./PKGBUILD || exit 1
    file="${SRCDEST:-$PWD}/${source[0]%%::*}"
    [[ -f "$file" ]] || printf '%s\n' "$UPD_ARCHIVE_BYTES" > "$file" || exit 1
    sum=$(b2sum < "$file") || exit 1
    sed -i "s/^b2sums=.*/b2sums=('${sum%% *}')/" PKGBUILD
    exit 0
fi
sed -i "s/^b2sums=.*/b2sums=('deadbeef')/" PKGBUILD
exit 0
EOF
chmod +x "$stub/gh" "$stub/gpg" "$stub/updpkgsums"

export GH_LOG="$tmp/gh.log"
export GPG_LOG="$tmp/gpg.log"
export UPD_LOG="$tmp/upd.log"
: > "$GH_LOG"
: > "$GPG_LOG"
: > "$UPD_LOG"
: > "$tmp/err.log"
: > "$tmp/out.log"

KEY='0123456789ABCDEF0123456789ABCDEF01234567'
export TAG_SIGNER='89ABCDEF0123456789ABCDEF0123456789ABCDEF'

fail() {
    echo "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        echo "--- $2 ---"
        cat "$2"
    fi
    if [[ -f "$tmp/run.err" ]]; then
        echo "--- run.err ---"
        cat "$tmp/run.err"
    fi
    exit 1
}

func_body() {
    local file="$1"
    local name="$2"
    awk -v fn="$name" '
        $0 ~ "^" fn "\\(\\) \\{" { capture = 1 }
        capture { print }
        capture && /^}/ { exit }
    ' "$file"
}

new_repo() {
    local name="$1"
    local repo="$tmp/$name"
    local origin="$tmp/remotes/$name/testuser/testpkg.git"
    mkdir -p "$repo/aur"
    git init -q --bare "$origin"
    git -C "$repo" init -q
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" config commit.gpgsign false
    git -C "$repo" config tag.gpgsign false
    git -C "$repo" remote add origin "$origin"
    printf 'all:\n\t@true\ncheck:\n\t@true\n' > "$repo/Makefile"
    printf 'demo package\n' > "$repo/README.md"
    git -C "$repo" add Makefile README.md
    git -C "$repo" commit -q -m init
    printf '%s\n' "$repo"
}

# kind is release, archive, signed-tag, or empty (omit package.source).
write_config() {
    local repo="$1"
    local kind="$2"
    if [[ -n "$kind" ]]; then
        printf 'package:\n  source: %s\n' "$kind" > "$repo/aur/aurgen.install.yaml"
    else
        printf 'package:\n  name: testpkg\n' > "$repo/aur/aurgen.install.yaml"
    fi
}

light_tag() {
    local repo="$1"
    git -C "$repo" tag -a v1.0.0 -m 'unsigned'
}

signed_tag() {
    local repo="$1"
    local tag="${2:-v1.0.0}"
    local commit tagfile tagsha
    commit="$(git -C "$repo" rev-parse HEAD)"
    tagfile="$tmp/tagobj"
    cat > "$tagfile" << EOF
object ${commit}
type commit
tag ${tag}
tagger Test <t@example.com> 1700000000 +0000

${3:-$tag}

-----BEGIN PGP SIGNATURE-----

ZmFrZQ==
-----END PGP SIGNATURE-----
EOF
    tagsha="$(git -C "$repo" hash-object -t tag -w "$tagfile")"
    git -C "$repo" update-ref "refs/tags/${tag}" "$tagsha"
}

run_aur() {
    local repo="$1"
    local key="${2-$KEY}"
    : > "$GH_LOG"
    : > "$GPG_LOG"
    : > "$UPD_LOG"
    (
        export PATH="$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$repo"
        export AUR_DIR="$repo/aur"
        export PKGBUILD0="$repo/aur/PKGBUILD.0"
        export PKGBUILD="$repo/aur/PKGBUILD"
        export SRCINFO="$repo/aur/.SRCINFO"
        export PKGNAME=testpkg
        cd "$repo" || exit 1
        export REPO_NAME=testpkg
        export GH_USER=testuser
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_LOG="$tmp/out.log"
        export AURGEN_MODE=aur
        if [[ -n "$key" ]]; then
            export GPG_KEY_ID="$key"
        else
            unset GPG_KEY_ID PKG_GPG_KEY
        fi
        export color_enabled=0
        export dry_run=0
        export no_wait=1
        export ascii_armor=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config || exit 1
        gen_pkgbuild0 || exit 1
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        mode_aur
    ) >"$tmp/run.out" 2>"$tmp/run.err"
}

# Unknown package.source is rejected before a PKGBUILD is written.
(
    export AUR_DIR="$tmp/bad"
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export color_enabled=0
    mkdir -p "$AUR_DIR"
    printf 'package:\n  source: tarball\n' > "$AUR_DIR/aurgen.install.yaml"
    # shellcheck source=../lib/colors.sh
    source "$ROOT/lib/colors.sh"
    init_colors
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    load_aurgen_config
) >"$tmp/bad.out" 2>"$tmp/bad.err"
status=$?
if (( status == 0 )); then
    fail "package.source tarball should be rejected" "$tmp/bad.err"
fi
if ! grep -q "package.source must be release, archive, or signed-tag" "$tmp/bad.err"; then
    fail "unknown package.source should name the allowed values" "$tmp/bad.err"
fi

# Default (no package.source) is the release asset, including its upload.
repo="$(new_repo default)"
write_config "$repo" ""
light_tag "$repo"
run_aur "$repo"
status=$?
if (( status != 0 )); then
    fail "default source should behave as release, got $status" "$repo/aur/PKGBUILD"
fi
pkg="$repo/aur/PKGBUILD"
if ! grep -F -x -q 'source=("https://github.com/testuser/testpkg/releases/download/v1.0.0/testpkg-1.0.0.tar.gz" "https://github.com/testuser/testpkg/releases/download/v1.0.0/testpkg-1.0.0.tar.gz.sig")' "$pkg"; then
    fail "default source should be the release asset and its signature" "$pkg"
fi
if ! grep -F -x -q "b2sums=('deadbeef')" "$pkg"; then
    fail "default source should take the updpkgsums checksum" "$pkg"
fi
if ! grep -F -x -q "validpgpkeys=('$KEY')" "$pkg"; then
    fail "default source should keep the signing fingerprint" "$pkg"
fi
for fn in build package; do
    grep -F -q 'cd "$srcdir/$pkgname-$pkgver"' <<<"$(func_body "$pkg" "$fn")" ||
        fail "release $fn() should cd into the versioned source directory" "$pkg"
done
if ! grep -q 'release create' "$GH_LOG"; then
    fail "default source should upload the release asset" "$GH_LOG"
fi
if ! grep -q called "$UPD_LOG"; then
    fail "default source should run updpkgsums" "$UPD_LOG"
fi
if [[ ! -f "$repo/aur/testpkg-1.0.0.tar.gz" ]]; then
    fail "default source should build the release tarball"
fi

# Explicit release is the same path.
repo="$(new_repo release)"
write_config "$repo" release
light_tag "$repo"
run_aur "$repo"
status=$?
if (( status != 0 )); then
    fail "source: release failed, got $status" "$repo/aur/PKGBUILD"
fi
pkg="$repo/aur/PKGBUILD"
if ! grep -F -x -q 'source=("https://github.com/testuser/testpkg/releases/download/v1.0.0/testpkg-1.0.0.tar.gz" "https://github.com/testuser/testpkg/releases/download/v1.0.0/testpkg-1.0.0.tar.gz.sig")' "$pkg"; then
    fail "source: release should be the release asset and its signature" "$pkg"
fi
if ! grep -F -x -q "validpgpkeys=('$KEY')" "$pkg"; then
    fail "source: release should keep the signing fingerprint" "$pkg"
fi
if ! grep -F -x -q "b2sums=('deadbeef')" "$pkg"; then
    fail "source: release should take the updpkgsums checksum" "$pkg"
fi
# The annotated tag's commit time, not text parsed from the tag header.
want_mtime="$(git -C "$repo" show -s --format=%ct 'v1.0.0^{commit}')"
got_mtime="$(python3 -I -c 'import sys, tarfile; print(int(tarfile.open(sys.argv[1]).getmembers()[0].mtime))' "$repo/aur/testpkg-1.0.0.tar.gz")"
if [[ "$got_mtime" != "$want_mtime" ]]; then
    fail "release tarball mtime should be the tag commit time: got $got_mtime, want $want_mtime"
fi

# Release generation still needs a secret signing key.
run_aur "$repo" ""
status=$?
if (( status == 0 )); then
    fail "release generation should fail without a secret key"
fi
if ! grep -q 'No usable GPG signing key found' "$tmp/run.err"; then
    fail "release should report the missing signing key" "$tmp/run.err"
fi
if ! grep -q -- '--list-secret-keys' "$GPG_LOG"; then
    fail "release should look for a secret signing key" "$GPG_LOG"
fi

# Archive: tag tarball, real checksum, cd into <repo>-<pkgver>, no asset upload.
repo="$(new_repo archive)"
write_config "$repo" archive
light_tag "$repo"
git -C "$repo" push -q origin refs/tags/v1.0.0 || fail "could not publish the archive tag"
run_aur "$repo"
status=$?
if (( status != 0 )); then
    fail "source: archive failed, got $status" "$repo/aur/PKGBUILD"
fi
pkg="$repo/aur/PKGBUILD"
if ! grep -F -x -q 'source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")' "$pkg"; then
    fail "archive source line mismatch" "$pkg"
fi
if ! grep -F -x -q "b2sums=('deadbeef')" "$pkg"; then
    fail "archive should take the updpkgsums checksum" "$pkg"
fi
if grep -q '^validpgpkeys=' "$pkg"; then
    fail "archive has no signature, so validpgpkeys should be absent" "$pkg"
fi
if ! grep -q called "$UPD_LOG"; then
    fail "archive should run updpkgsums" "$UPD_LOG"
fi
if grep -q 'release upload\|release create' "$GH_LOG"; then
    fail "archive should not upload a release asset" "$GH_LOG"
fi
if [[ -e "$repo/aur/testpkg-1.0.0.tar.gz" ]]; then
    fail "archive should not build a release tarball"
fi
if [[ -s "$GPG_LOG" ]]; then
    fail "archive should not call gpg" "$GPG_LOG"
fi
for fn in build check package; do
    body="$(func_body "$pkg" "$fn")"
    if ! grep -F -q 'cd "$srcdir/testpkg-$pkgver"' <<<"$body"; then
        fail "archive ${fn}() should cd into the tag archive directory" "$pkg"
    fi
done
if ! bash -n "$pkg"; then
    fail "archive PKGBUILD failed bash -n" "$pkg"
fi
cp "$repo/aur/PKGBUILD.0" "$tmp/archive-prefixed"
git -C "$repo" tag 1.0.0
run_aur "$repo" || fail "archive with both tags failed"
cmp -s "$tmp/archive-prefixed" "$repo/aur/PKGBUILD.0" || fail "bare tag changed v-prefixed archive template"
# A caller's shared SRCDEST can hold a stale archive of the same name (a moved tag, an
# earlier release build); the published checksum must come from the downloaded tag archive.
cache="$tmp/shared-source-cache"
mkdir -p "$cache"
printf 'stale cached archive\n' > "$cache/testpkg-1.0.0.tar.gz"
cp "$cache/testpkg-1.0.0.tar.gz" "$tmp/cached-archive"
SRCDEST="$cache" UPD_ARCHIVE_BYTES='current tag archive' run_aur "$repo" || fail "archive with a shared SRCDEST failed"
want=$(printf 'current tag archive\n' | b2sum)
if ! grep -F -x -q "b2sums=('${want%% *}')" "$repo/aur/PKGBUILD"; then
    fail "archive hashed the cached SRCDEST file instead of the tag archive" "$repo/aur/PKGBUILD"
fi
cmp -s "$tmp/cached-archive" "$cache/testpkg-1.0.0.tar.gz" || fail "archive modified the caller's SRCDEST file"
[[ "$(ls -A "$cache")" == testpkg-1.0.0.tar.gz ]] || fail "archive wrote into the caller's SRCDEST"
[[ -f "$repo/aur/testpkg-1.0.0.tar.gz" ]] || fail "archive left no downloaded source in the output directory"
rm -f "$repo/aur/testpkg-1.0.0.tar.gz"
printf "validpgpkeys=('%s')\n" "$KEY" >> "$repo/aur/PKGBUILD.0"
(
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$repo" AUR_DIR="$repo/aur"
    export PKGBUILD0="$repo/aur/PKGBUILD.0" PKGBUILD="$repo/aur/PKGBUILD" SRCINFO="$repo/aur/.SRCINFO"
    export PKGNAME=testpkg REPO_NAME=testpkg GH_USER=testuser PKG_SOURCE=archive
    export AURGEN_ERROR_LOG="$tmp/err.log" AURGEN_LOG="$tmp/out.log"
    export color_enabled=0 dry_run=0 no_wait=1 ascii_armor=0
    cd "$repo" || exit 1
    # shellcheck source=../lib/colors.sh
    source "$ROOT/lib/colors.sh"
    init_colors
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/modes/aur.sh
    source "$ROOT/lib/modes/aur.sh"
    mode_aur
) >"$tmp/run.out" 2>"$tmp/run.err" || fail "archive mode_aur with pre-existing validpgpkeys in PKGBUILD.0 failed"
if grep -q '^validpgpkeys=' "$repo/aur/PKGBUILD"; then
    fail "archive mode should strip validpgpkeys inherited from PKGBUILD.0" "$repo/aur/PKGBUILD"
fi

# Signed-tag generation only needs the verified tag signer, not a secret key.
repo="$(new_repo signed-no-secret)"
write_config "$repo" signed-tag
signed_tag "$repo"
AURGEN_PUSH_TAG=1 run_aur "$repo" ""
status=$?
if (( status != 0 )); then
    fail "signed-tag should generate without a secret key, got $status"
fi
if grep -q '^validpgpkeys=' "$repo/aur/PKGBUILD.0"; then
    fail "signed-tag template should leave validpgpkeys to aur mode" "$repo/aur/PKGBUILD.0"
fi
if ! grep -F -x -q "validpgpkeys=('$TAG_SIGNER')" "$repo/aur/PKGBUILD"; then
    fail "signed-tag should insert the verified signer without a template key" "$repo/aur/PKGBUILD"
fi
if grep -q -- '--list-secret-keys' "$GPG_LOG"; then
    fail "signed-tag should not look for a secret signing key" "$GPG_LOG"
fi

# Signed tag: a preset key must not replace the verified signer.
repo="$(new_repo signed)"
write_config "$repo" signed-tag
signed_tag "$repo"
git -C "$repo" push -q origin refs/tags/v1.0.0 || fail "could not publish the signed tag"
run_aur "$repo"
status=$?
if (( status != 0 )); then
    fail "source: signed-tag failed, got $status" "$repo/aur/PKGBUILD"
fi
pkg="$repo/aur/PKGBUILD"
if grep -q '^validpgpkeys=' "$repo/aur/PKGBUILD.0"; then
    fail "signed-tag template should omit a preset signing key" "$repo/aur/PKGBUILD.0"
fi
if ! grep -F -x -q 'source=("$pkgname::git+$url.git#tag=v$pkgver?signed")' "$pkg"; then
    fail "signed-tag source line mismatch" "$pkg"
fi
if ! grep -F -x -q "b2sums=('SKIP')" "$pkg"; then
    fail "signed-tag should keep b2sums SKIP" "$pkg"
fi
if ! grep -F -x -q "validpgpkeys=('$TAG_SIGNER')" "$pkg"; then
    fail "signed-tag validpgpkeys should be the verified signer fingerprint" "$pkg"
fi
if ! grep -F -x -q "makedepends=('git')" "$pkg"; then
    fail "signed-tag should makedepend on git" "$pkg"
fi
if [[ -s "$UPD_LOG" ]]; then
    fail "signed-tag should not run updpkgsums" "$UPD_LOG"
fi
if grep -q 'release upload\|release create' "$GH_LOG"; then
    fail "signed-tag should not upload a release asset" "$GH_LOG"
fi
if [[ -e "$repo/aur/testpkg-1.0.0.tar.gz" ]]; then
    fail "signed-tag should not build a release tarball"
fi
if grep -q -- '--detach-sign' "$GPG_LOG"; then
    fail "signed-tag should not detach-sign a tarball" "$GPG_LOG"
fi
for fn in build check package; do
    body="$(func_body "$pkg" "$fn")"
    if ! grep -F -q 'cd "$srcdir/$pkgname"' <<<"$body"; then
        fail "signed-tag ${fn}() should cd into \$srcdir/\$pkgname" "$pkg"
    fi
done
if ! bash -n "$pkg"; then
    fail "signed-tag PKGBUILD failed bash -n" "$pkg"
fi
cp "$repo/aur/PKGBUILD.0" "$tmp/signed-prefixed"
git -C "$repo" tag 1.0.0
run_aur "$repo" || fail "signed-tag with both tags failed"
cmp -s "$tmp/signed-prefixed" "$repo/aur/PKGBUILD.0" || fail "bare tag changed v-prefixed signed-tag template"

# Only the annotation changes. Both tags still peel to the same commit.
signed_tag "$repo" v1.0.0 replacement
if run_aur "$repo"; then
    fail "signed-tag accepted a replacement local tag on the published commit"
fi
grep -F -q 'Tag v1.0.0 on origin does not match the verified local tag object' "$tmp/run.err" || fail "signed-tag did not report the object mismatch"
write_config "$repo" archive
run_aur "$repo" || fail "archive rejected a replacement annotation on the published commit"

# Bare tags keep makepkg variables and use the same tag for signature verification.
for kind in archive signed-tag; do
    repo="$(new_repo "$kind-bare")"
    write_config "$repo" "$kind"
    if [[ "$kind" == archive ]]; then
        git -C "$repo" tag -a 1.2.3 -m unsigned
        # shellcheck disable=SC2016 # makepkg variables must remain literal
        expected='source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/$pkgver.tar.gz")'
    else
        signed_tag "$repo" 1.2.3
        # shellcheck disable=SC2016 # makepkg variables must remain literal
        expected='source=("$pkgname::git+$url.git#tag=$pkgver?signed")'
    fi
    git -C "$repo" push -q origin refs/tags/1.2.3 || fail "could not publish the bare version tag"
    run_aur "$repo" || fail "$kind with bare tag failed"
    pkg="$repo/aur/PKGBUILD"
    grep -F -x -q "$expected" "$pkg" || fail "$kind bare source line mismatch" "$pkg"
    if [[ "$(grep -F -c 'Using bare version tag 1.2.3' "$tmp/run.out")" != 1 ]]; then
        fail "$kind should print one bare-tag notice" "$tmp/run.out"
    fi
    if [[ "$kind" == signed-tag ]]; then
        grep -F -x -q "validpgpkeys=('$TAG_SIGNER')" "$pkg" || fail "bare signed-tag signer mismatch" "$pkg"
    fi
done

# An unsigned annotated tag is not a signed tag.
repo="$(new_repo unsigned)"
write_config "$repo" signed-tag
light_tag "$repo"
run_aur "$repo"
status=$?
if (( status == 0 )); then
    fail "unsigned tag should fail signed-tag" "$repo/aur/PKGBUILD"
fi
if ! grep -q 'not a signed tag' "$tmp/run.err"; then
    fail "unsigned tag should report that the tag is not signed" "$tmp/run.err"
fi
if [[ -e "$repo/aur/testpkg-1.0.0.tar.gz" ]]; then
    fail "unsigned tag should not build a release tarball"
fi
if grep -q 'release upload\|release create' "$GH_LOG"; then
    fail "unsigned tag should not upload a release asset" "$GH_LOG"
fi

# A missing vX.Y.Z tag fails before any upload.
repo="$(new_repo missing)"
write_config "$repo" signed-tag
run_aur "$repo"
status=$?
if (( status == 0 )); then
    fail "missing tag should fail signed-tag" "$repo/aur/PKGBUILD"
fi
if ! grep -q 'requires local tag v1.0.0' "$tmp/run.err"; then
    fail "missing tag should name v1.0.0" "$tmp/run.err"
fi

run_mode_aur_only() {
    local repo="$1"
    local kind="$2"
    local key="${3-$KEY}"
    : > "$GH_LOG"
    : > "$GPG_LOG"
    : > "$UPD_LOG"
    (
        export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$repo" AUR_DIR="$repo/aur"
        export PKGBUILD0="$repo/aur/PKGBUILD.0" PKGBUILD="$repo/aur/PKGBUILD" SRCINFO="$repo/aur/.SRCINFO"
        export PKGNAME=testpkg REPO_NAME=testpkg GH_USER=testuser PKG_SOURCE="$kind"
        export AURGEN_ERROR_LOG="$tmp/err.log" AURGEN_LOG="$tmp/out.log"
        export color_enabled=0 dry_run=0 no_wait=1 ascii_armor=0
        if [[ -n "$key" ]]; then
            export GPG_KEY_ID="$key"
        else
            unset GPG_KEY_ID PKG_GPG_KEY
        fi
        cd "$repo" || exit 1
        # shellcheck source=../lib/colors.sh
        source "$ROOT/lib/colors.sh"
        init_colors
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        mode_aur
    ) >"$tmp/run.out" 2>"$tmp/run.err"
}

# Bare and prefixed tags pointing to different commits: cached or hand-written recipes
# naming the bare tag must stop before verification or publication, while fresh
# generation binds the rendered source, signature check, and remote check to v1.0.0.
for kind in archive signed-tag; do
    repo="$(new_repo "$kind-diverge")"
    write_config "$repo" "$kind"
    git -C "$repo" tag -a 1.0.0 -m 'bare on commit 1'
    (
        export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$repo" AUR_DIR="$repo/aur"
        export PKGBUILD0="$repo/aur/PKGBUILD.0" PKGNAME=testpkg REPO_NAME=testpkg GH_USER=testuser
        export AURGEN_ERROR_LOG="$tmp/err.log" AURGEN_LOG="$tmp/out.log" AURGEN_MODE=aur
        export color_enabled=0 dry_run=0
        cd "$repo" || exit 1
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config || exit 1
        gen_pkgbuild0
    ) >"$tmp/gen.out" 2>"$tmp/gen.err" || fail "$kind bare template setup failed" "$tmp/gen.err"

    printf 'second commit\n' >> "$repo/README.md"
    git -C "$repo" add README.md
    git -C "$repo" commit -q -m 'second commit'
    if [[ "$kind" == archive ]]; then
        git -C "$repo" tag -a v1.0.0 -m 'prefixed on commit 2'
        # shellcheck disable=SC2016 # makepkg variables must remain literal
        expected='source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")'
    else
        signed_tag "$repo" v1.0.0 'prefixed on commit 2'
        # shellcheck disable=SC2016 # makepkg variables must remain literal
        expected='source=("$pkgname::git+$url.git#tag=v$pkgver?signed")'
    fi
    git -C "$repo" push -q origin refs/tags/v1.0.0 || fail "could not push v1.0.0 for $kind-diverge"

    rm -f "$repo/aur/PKGBUILD"
    if run_mode_aur_only "$repo" "$kind"; then
        fail "$kind accepted cached bare-tag PKGBUILD.0 while verifying v1.0.0" "$repo/aur/PKGBUILD"
    fi
    grep -F -q 'fetches tag 1.0.0, which disagrees with release tag v1.0.0' "$tmp/run.err" \
        || fail "$kind did not report the bare vs prefixed tag mismatch" "$tmp/run.err"
    [[ ! -e "$repo/aur/PKGBUILD" ]] || fail "$kind wrote PKGBUILD after refusing disagreeing source"
    [[ ! -s "$UPD_LOG" ]] || fail "$kind ran updpkgsums after refusing disagreeing source" "$UPD_LOG"
    [[ ! -s "$GPG_LOG" ]] || fail "$kind ran gpg after refusing disagreeing source" "$GPG_LOG"

    # Hand-written literal bare tag must be refused the same way.
    if [[ "$kind" == archive ]]; then
        sed -i 's|^source=.*|source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/1.0.0.tar.gz")|' "$repo/aur/PKGBUILD.0"
    else
        sed -i 's|^source=.*|source=("$pkgname::git+$url.git#tag=1.0.0?signed")|' "$repo/aur/PKGBUILD.0"
    fi
    if run_mode_aur_only "$repo" "$kind"; then
        fail "$kind accepted hand-written literal bare-tag PKGBUILD.0 while verifying v1.0.0" "$repo/aur/PKGBUILD"
    fi
    grep -F -q 'fetches tag 1.0.0, which disagrees with release tag v1.0.0' "$tmp/run.err" \
        || fail "$kind did not report the literal bare-tag mismatch" "$tmp/run.err"

    # Fresh generation aligns the emitted source with the verified v1.0.0 tag.
    run_aur "$repo" || fail "$kind fresh run with divergent bare and prefixed tags failed"
    grep -F -x -q "$expected" "$repo/aur/PKGBUILD" \
        || fail "$kind fresh run did not emit source for verified v1.0.0" "$repo/aur/PKGBUILD"

    # Reverse mismatch: recipe fetches v1.0.0 while only bare 1.0.0 exists locally.
    git -C "$repo" tag -d v1.0.0 >/dev/null || fail "could not delete local v1.0.0"
    if run_mode_aur_only "$repo" "$kind"; then
        fail "$kind accepted v-prefixed PKGBUILD.0 when only bare 1.0.0 exists" "$repo/aur/PKGBUILD"
    fi
    grep -F -q 'fetches tag v1.0.0, which disagrees with release tag 1.0.0' "$tmp/run.err" \
        || fail "$kind did not report v-prefixed vs bare tag mismatch" "$tmp/run.err"
done

# End-to-end bin/aurgen aur with a stale cached .PKGBUILD.0.stamp: adding v1.0.0 on
# an ancestor commit leaves git describe on HEAD at 1.0.0, so aurgen_init reuses the
# bare-tag template and mode_aur must refuse it before publication.
for kind in archive signed-tag; do
    repo="$(new_repo "$kind-stale-stamp")"
    origin="$tmp/remotes/$kind-stale-stamp/testuser/testpkg.git"
    git -C "$repo" remote set-url origin "https://github.com/testuser/testpkg.git"
    git -C "$repo" config "url.$origin.insteadOf" "https://github.com/testuser/testpkg.git"
    write_config "$repo" "$kind"
    printf 'second commit\n' >> "$repo/README.md"
    git -C "$repo" add README.md
    git -C "$repo" commit -q -m 'second commit'
    if [[ "$kind" == archive ]]; then
        git -C "$repo" tag -a 1.0.0 -m 'bare on HEAD'
    else
        signed_tag "$repo" 1.0.0 'bare on HEAD'
    fi
    git -C "$repo" push -q origin refs/tags/1.0.0 || fail "could not push 1.0.0 for $kind-stale-stamp"
    (
        cd "$repo" || exit 1
        PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n aur </dev/null
    ) >"$tmp/run.out" 2>"$tmp/run.err" || fail "initial bin/aurgen aur failed for $kind-stale-stamp"
    cp "$repo/aur/PKGBUILD" "$tmp/published-$kind"

    # Tag the parent commit as v1.0.0 so git describe on HEAD still returns 1.0.0.
    parent_commit="$(git -C "$repo" rev-parse HEAD~1)"
    if [[ "$kind" == archive ]]; then
        git -C "$repo" tag -a v1.0.0 "$parent_commit" -m 'prefixed on parent'
    else
        tagfile="$tmp/parent-tagobj"
        cat > "$tagfile" << EOF
object ${parent_commit}
type commit
tag v1.0.0
tagger Test <t@example.com> 1700000000 +0000

prefixed on parent

-----BEGIN PGP SIGNATURE-----

ZmFrZQ==
-----END PGP SIGNATURE-----
EOF
        tagsha="$(git -C "$repo" hash-object -t tag -w "$tagfile")"
        git -C "$repo" update-ref refs/tags/v1.0.0 "$tagsha"
    fi
    git -C "$repo" push -q origin refs/tags/v1.0.0 || fail "could not push v1.0.0 for $kind-stale-stamp"

    if (
        cd "$repo" || exit 1
        PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n aur </dev/null
    ) >"$tmp/run.out" 2>"$tmp/run.err"; then
        fail "bin/aurgen aur published $kind with stale bare-tag PKGBUILD.0 while verifying v1.0.0" "$repo/aur/PKGBUILD"
    fi
    grep -F -q 'fetches tag 1.0.0, which disagrees with release tag v1.0.0' "$tmp/run.err" \
        || fail "bin/aurgen aur ($kind) missed source-tag mismatch error" "$tmp/run.err"
    cmp -s "$tmp/published-$kind" "$repo/aur/PKGBUILD" \
        || fail "failed bin/aurgen aur ($kind) modified the previously published PKGBUILD"
done

# Hand-written recipes that omit ?signed, use the wrong source kind, or drop the git
# tag source must be refused; a multi-line archive source with a local patch is accepted.
repo="$(new_repo hand-checks)"
write_config "$repo" signed-tag
signed_tag "$repo" v1.0.0
git -C "$repo" push -q origin refs/tags/v1.0.0 || fail "could not push v1.0.0 for hand-checks"
run_aur "$repo" || fail "hand-checks baseline signed-tag failed"

cp "$repo/aur/PKGBUILD.0" "$tmp/hand-signed-ok"
sed -i 's|\?signed||' "$repo/aur/PKGBUILD.0"
if run_mode_aur_only "$repo" signed-tag; then
    fail "signed-tag accepted a git tag source without ?signed" "$repo/aur/PKGBUILD"
fi
grep -F -q 'must fetch signed git tag v1.0.0' "$tmp/run.err" || fail "missing unsigned-source error" "$tmp/run.err"

sed -i 's|^source=.*|source=("https://example.com/testpkg-1.0.0.tar.gz")|' "$repo/aur/PKGBUILD.0"
if run_mode_aur_only "$repo" signed-tag; then
    fail "signed-tag accepted a plain HTTP tarball on a real run" "$repo/aur/PKGBUILD"
fi
grep -F -q 'has no signed git tag source for tag v1.0.0' "$tmp/run.err" || fail "missing plain-HTTP refusal" "$tmp/run.err"

cp "$tmp/hand-signed-ok" "$repo/aur/PKGBUILD.0"
if run_mode_aur_only "$repo" archive; then
    fail "archive accepted a git+ signed-tag source" "$repo/aur/PKGBUILD"
fi
grep -F -q 'uses a git VCS URL in archive mode' "$tmp/run.err" || fail "missing git-in-archive refusal" "$tmp/run.err"

awk '
    /^source=/ {
        print "source=( # upstream archive (v-prefixed)"
        print "    \"$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz\""
        print "    '\''fix.patch'\''"
        print ")"
        next
    }
    { print }
' "$tmp/hand-signed-ok" >| "$repo/aur/PKGBUILD.0"
if run_mode_aur_only "$repo" signed-tag; then
    fail "signed-tag accepted an archive tag URL" "$repo/aur/PKGBUILD"
fi
grep -F -q 'uses an archive URL in signed-tag mode' "$tmp/run.err" || fail "missing archive-in-signed-tag refusal" "$tmp/run.err"
run_mode_aur_only "$repo" archive || fail "archive rejected a valid multi-line source with companion patch"

# A signed tag object pointing to a blob must be rejected and never pushed to origin.
repo="$(new_repo signed-blob)"
write_config "$repo" signed-tag
blob_oid="$(git -C "$repo" rev-parse HEAD:README.md)"
blob_tag="$tmp/signed-blob-tag"
cat > "$blob_tag" << EOF
object ${blob_oid}
type blob
tag v1.0.0
tagger Test <t@example.com> 1700000000 +0000

v1.0.0

-----BEGIN PGP SIGNATURE-----

ZmFrZQ==
-----END PGP SIGNATURE-----
EOF
blob_tag_oid="$(git -C "$repo" hash-object -t tag -w "$blob_tag")"
git -C "$repo" update-ref refs/tags/v1.0.0 "$blob_tag_oid"
if AURGEN_PUSH_TAG=1 run_aur "$repo"; then
    fail "signed-tag accepted a tag object pointing to a blob" "$repo/aur/PKGBUILD"
fi
grep -F -q 'Tag v1.0.0 does not point to a commit' "$tmp/run.err" || fail "missing non-commit signed-tag error" "$tmp/run.err"
if git -C "$tmp/remotes/signed-blob/testuser/testpkg.git" rev-parse -q --verify refs/tags/v1.0.0 >/dev/null; then
    fail "signed blob tag reached origin"
fi

# An archive tag pointing to a blob must never be pushed to origin during aur mode.
repo="$(new_repo archive-blob)"
write_config "$repo" archive
printf '1.0.0\n' > "$repo/VERSION"
blob_oid="$(git -C "$repo" rev-parse HEAD:README.md)"
git -C "$repo" update-ref refs/tags/v1.0.0 "$blob_oid"
if AURGEN_PUSH_TAG=1 run_aur "$repo"; then
    fail "archive accepted a tag pointing to a blob" "$repo/aur/PKGBUILD"
fi
grep -F -q 'Local tag v1.0.0 does not point to a commit' "$tmp/run.err" || fail "missing non-commit archive-tag error" "$tmp/run.err"
if git -C "$tmp/remotes/archive-blob/testuser/testpkg.git" rev-parse -q --verify refs/tags/v1.0.0 >/dev/null; then
    fail "archive blob tag reached origin"
fi

# Restored hand-written PKGBUILD.0 forms:
# 1) Query-before-fragment signed-tag URL (?signed#tag=v$pkgver, man 5 PKGBUILD).
repo="$(new_repo hand-compat)"
write_config "$repo" signed-tag
signed_tag "$repo" v1.0.0
git -C "$repo" push -q origin refs/tags/v1.0.0 || fail "could not push v1.0.0 for hand-compat"
run_aur "$repo" || fail "hand-compat baseline signed-tag failed"
cp "$repo/aur/PKGBUILD.0" "$tmp/hand-compat-base"

sed -i 's|#tag=v\$pkgver?signed|?signed#tag=v$pkgver|' "$repo/aur/PKGBUILD.0"
run_mode_aur_only "$repo" signed-tag || fail "signed-tag rejected query-before-fragment ?signed#tag=v\$pkgver"
sed -i 's|?signed#tag=v\$pkgver|?signed#tag=$pkgver|' "$repo/aur/PKGBUILD.0"
if run_mode_aur_only "$repo" signed-tag; then
    fail "signed-tag accepted mismatched bare tag in ?signed#tag=\$pkgver" "$repo/aur/PKGBUILD"
fi
grep -F -q 'fetches tag 1.0.0, which disagrees with release tag v1.0.0' "$tmp/run.err" \
    || fail "missing tag mismatch error for ?signed#tag=\$pkgver" "$tmp/run.err"

# 2) Companion third-party submodules, archives, and release downloads alongside the project's source.
awk '
    /^source=/ {
        print "source=("
        print "    \"git+https://github.com/other/submod.git\""
        print "    \"$pkgname::git+$url.git?signed#tag=v$pkgver\""
        print "    \"helper-2.0.tar.gz::https://github.com/other/helper/archive/refs/tags/v2.0.0.tar.gz\""
        print "    \"https://github.com/other/tool/releases/download/v3.0.0/tool.tar.gz\""
        print ")"
        next
    }
    { print }
' "$tmp/hand-compat-base" >| "$repo/aur/PKGBUILD.0"
run_mode_aur_only "$repo" signed-tag || fail "signed-tag rejected companion third-party submodule/archive/release sources"

# Dropping the project's signed-tag source must still reject a submodule-only recipe.
awk '
    /^source=/ {
        print "source=(\"git+https://github.com/other/submod.git\")"
        next
    }
    { print }
' "$tmp/hand-compat-base" >| "$repo/aur/PKGBUILD.0"
if run_mode_aur_only "$repo" signed-tag; then
    fail "signed-tag accepted third-party submodule without project signed-tag source" "$repo/aur/PKGBUILD"
fi

# A mismatched tag on the project's own repository must still fail even with a matching third-party source.
awk '
    /^source=/ {
        print "source=("
        print "    \"helper::git+https://github.com/other/helper.git#tag=v$pkgver?signed\""
        print "    \"$pkgname::git+$url.git#tag=$pkgver?signed\""
        print ")"
        next
    }
    { print }
' "$tmp/hand-compat-base" >| "$repo/aur/PKGBUILD.0"
if run_mode_aur_only "$repo" signed-tag; then
    fail "signed-tag accepted mismatched project tag alongside matching third-party source" "$repo/aur/PKGBUILD"
fi
grep -F -q 'fetches tag 1.0.0, which disagrees with release tag v1.0.0' "$tmp/run.err" \
    || fail "missing project tag mismatch error alongside third-party source" "$tmp/run.err"

awk '
    /^source=/ {
        print "source=("
        print "    \"https://github.com/other/tool/releases/download/v3.0.0/tool.tar.gz\""
        print "    \"helper-2.0.tar.gz::https://github.com/other/helper/archive/refs/tags/v2.0.0.tar.gz\""
        print "    \"git+https://github.com/other/submod.git\""
        print "    \"$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz\""
        print ")"
        next
    }
    { print }
' "$tmp/hand-compat-base" >| "$repo/aur/PKGBUILD.0"
run_mode_aur_only "$repo" archive || fail "archive rejected companion third-party release/archive/submodule sources"

# The project's own release asset or another ref's archive is a companion source too,
# whatever the order, but only beside a project source for the expected tag.
write_source_recipe() {
    {
        printf '%s\n' 'pkgname=testpkg' 'pkgver=1.0.0' 'pkgrel=1' "pkgdesc='demo package'" "arch=('any')" \
            "url='https://github.com/testuser/testpkg'" "license=('GPL-3.0-or-later')" 'source=('
        printf '    "%s"\n' "$@"
        printf '%s\n' ')' "b2sums=('SKIP')" '' 'package() { :; }'
    } >| "$repo/aur/PKGBUILD.0"
}
# shellcheck disable=SC2016 # makepkg variables must remain literal
{
    tag_archive='$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz'
    tag_signed='$pkgname::git+$url.git#tag=v$pkgver?signed'
    vendor_asset='$url/releases/download/v$pkgver/$pkgname-vendor-$pkgver.tar.xz'
    other_archive='data.tar.gz::$url/archive/refs/tags/data-3.tar.gz'
    unresolved_archive='data.tar.gz::$url/archive/refs/tags/$_unset_tag.tar.gz'
    third_party='helper.tar.gz::https://github.com/other/helper/archive/refs/tags/v$pkgver.tar.gz'
}
for format in tar.gz zip; do
    codeload="snapshot::https://codeload.github.com/testuser/testpkg/$format/refs/tags"
    write_source_recipe "$third_party" "$codeload/v0.9.0"
    if run_mode_aur_only "$repo" archive; then
        fail "archive accepted the project's old codeload $format beside a matching third-party tag"
    fi
    grep -Fq 'fetches tag v0.9.0, which disagrees with release tag v1.0.0' "$tmp/run.err" ||
        fail "missing codeload $format mismatch" "$tmp/run.err"
    write_source_recipe "$codeload/v1.0.0" "$other_archive"
    run_mode_aur_only "$repo" archive || fail "archive refused the project's codeload $format" "$tmp/run.err"
done
write_source_recipe 'https://example.com/snapshot.tar.gz'
if run_mode_aur_only "$repo" archive; then
    fail "archive accepted a download without a verifiable tag"
fi
for companion in "$vendor_asset" "$other_archive"; do
    write_source_recipe "$tag_archive" "$companion"
    run_mode_aur_only "$repo" archive \
        || fail "archive rejected project companion after the tag archive: $companion" "$tmp/run.err"
    write_source_recipe "$companion" "$tag_archive"
    run_mode_aur_only "$repo" archive \
        || fail "archive rejected project companion before the tag archive: $companion" "$tmp/run.err"
    write_source_recipe "$tag_signed" "$companion"
    run_mode_aur_only "$repo" signed-tag \
        || fail "signed-tag rejected project companion: $companion" "$tmp/run.err"

    # Neither the companion alone nor beside a third-party archive at the same tag is enough.
    write_source_recipe "$companion"
    if run_mode_aur_only "$repo" archive; then
        fail "archive accepted a recipe without the expected tag: $companion" "$repo/aur/PKGBUILD"
    fi
    write_source_recipe "$third_party" "$companion"
    if run_mode_aur_only "$repo" archive; then
        fail "archive accepted a third-party tag in place of the project's: $companion" "$repo/aur/PKGBUILD"
    fi
done
write_source_recipe "$vendor_asset"
if run_mode_aur_only "$repo" archive; then
    fail "archive accepted only the project's release asset" "$repo/aur/PKGBUILD"
fi
grep -F -q 'uses a release download URL in archive mode' "$tmp/run.err" \
    || fail "missing release-asset-only refusal" "$tmp/run.err"

# A wrong entry for the expected tag, or one whose tag is unknown, stays fatal.
write_source_recipe "$tag_signed" "$tag_archive"
if run_mode_aur_only "$repo" signed-tag; then
    fail "signed-tag accepted the expected tag's archive beside the signed tag" "$repo/aur/PKGBUILD"
fi
grep -F -q 'uses an archive URL in signed-tag mode' "$tmp/run.err" \
    || fail "missing archive refusal beside the signed tag" "$tmp/run.err"
write_source_recipe "$tag_archive" "$unresolved_archive"
if run_mode_aur_only "$repo" archive; then
    fail "archive accepted an unresolved project tag beside the tag archive" "$repo/aur/PKGBUILD"
fi
grep -F -q 'contains an unresolved variable; expected tag v1.0.0' "$tmp/run.err" \
    || fail "missing unresolved-tag refusal beside the tag archive" "$tmp/run.err"

# 3) Standard AUR scalar variables (_pkgname, _repo, pkgbase, _tag), parameter expansions
# (${pkgname#python-}, ${url%/}), and unresolved variables in the repo-path prefix only.
cat >| "$repo/aur/PKGBUILD.0" <<'EOF'
pkgname=python-testpkg
pkgver=1.0.0
pkgrel=1
pkgdesc='demo package'
arch=('any')
_pkgname=${pkgname#python-}
_repo=$_pkgname
_tag="v$pkgver"
url="https://github.com/testuser/$_repo/"
license=('GPL-3.0-or-later')
source=("$pkgname-$pkgver.tar.gz::${url%/}/archive/refs/tags/$_tag.tar.gz")
b2sums=('SKIP')

package() { :; }
EOF
run_mode_aur_only "$repo" archive || fail "archive rejected standard AUR variables and \${pkgname#python-}/\${url%/}"

sed -i 's|_tag="v\$pkgver"|_tag="$pkgver"|' "$repo/aur/PKGBUILD.0"
if run_mode_aur_only "$repo" archive; then
    fail "archive accepted mismatched bare _tag variable" "$repo/aur/PKGBUILD"
fi
grep -F -q 'fetches tag 1.0.0, which disagrees with release tag v1.0.0' "$tmp/run.err" \
    || fail "missing mismatch error for bare _tag variable" "$tmp/run.err"

# Scalar += appends extend the tracked _tag, and reassignments the parser cannot
# fully read (command substitution, compound or multiline values) invalidate it.
write_tag_recipe() {
    {
        printf '%s\n' 'pkgname=testpkg' 'pkgver=1.0.0' 'pkgrel=1' "pkgdesc='demo package'" "arch=('any')" \
            "url='https://github.com/testuser/testpkg'" "license=('GPL-3.0-or-later')"
        printf '%s\n' "$@"
        printf '%s\n' 'source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/$_tag.tar.gz")' \
            "b2sums=('SKIP')" '' 'package() { :; }'
    } >| "$repo/aur/PKGBUILD.0"
}
write_tag_recipe '_tag="v1.0"' '_tag+=".0"'
run_mode_aur_only "$repo" archive || fail "archive rejected += appended _tag matching the release tag"

write_tag_recipe '_tag="v1.0.0"' '_tag+="-rc1"'
if run_mode_aur_only "$repo" archive; then
    fail "archive accepted += appended mismatched _tag" "$repo/aur/PKGBUILD"
fi
grep -F -q 'fetches tag v1.0.0-rc1, which disagrees with release tag v1.0.0' "$tmp/run.err" \
    || fail "missing mismatch error for += appended _tag" "$tmp/run.err"

for tag_case in '_tag=v1.0.0$(echo -rc1)' '_tag=v1.0.0; _tag=v2.0.0' $'_tag="v1.0.0\n-rc1"'; do
    write_tag_recipe '_tag="v$pkgver"' "$tag_case"
    if run_mode_aur_only "$repo" archive; then
        fail "archive accepted stale _tag after unparsed reassignment: $tag_case" "$repo/aur/PKGBUILD"
    fi
    grep -F -q 'unresolved variable' "$tmp/run.err" \
        || fail "missing unresolved-variable error after unparsed reassignment: $tag_case" "$tmp/run.err"
done

cat >| "$repo/aur/PKGBUILD.0" <<'EOF'
pkgbase=testpkg
pkgname=('testpkg' 'testpkg-docs')
pkgver=1.0.0
pkgrel=1
pkgdesc='demo package'
arch=('any')
url="https://github.com/testuser/$pkgbase"
license=('GPL-3.0-or-later')
source=("$pkgbase-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")
b2sums=('SKIP')

package_testpkg() { :; }
EOF
run_mode_aur_only "$repo" archive || fail "archive rejected split package using pkgbase"

# Split-package functions whose names carry Arch package-name punctuation (-, ., +, @)
# are skipped as function bodies: their url= override and source= assignment must not
# leak into the top-level recipe, while a top-level tag mismatch is still refused.
write_split_recipe() {
    local header="$1" sub="$2" tag="$3"
    {
        printf '%s\n' 'pkgbase=testpkg' "pkgname=('testpkg' 'testpkg${sub}docs')" 'pkgver=1.0.0' 'pkgrel=1' \
            "pkgdesc='demo package'" "arch=('any')" 'url="https://github.com/testuser/$pkgbase"' \
            "license=('GPL-3.0-or-later')" \
            "source=(\"\$pkgbase-\$pkgver.tar.gz::\$url/archive/refs/tags/$tag.tar.gz\")" \
            "b2sums=('SKIP')" '' 'package_testpkg() { :; }' ''
        printf '%s {\n' "$header"
        printf '%s\n' "    url='https://docs.example.org/testpkg'" \
            "    source=('https://docs.example.org/testpkg-docs-\$pkgver.tar.gz')" '    :' '}'
    } >| "$repo/aur/PKGBUILD.0"
}
for split_case in '-|package_testpkg-docs()' '.|package_testpkg.docs()' '+|package_testpkg+docs()' \
    '@|package_testpkg@docs()' '-|function package_testpkg-docs' '-|function package_testpkg-docs()'; do
    split_sub="${split_case%%|*}"
    split_header="${split_case#*|}"
    write_split_recipe "$split_header" "$split_sub" 'v$pkgver'
    run_mode_aur_only "$repo" archive \
        || fail "archive rejected split package with punctuated function: $split_header" "$tmp/run.err"
    write_split_recipe "$split_header" "$split_sub" '$pkgver'
    if run_mode_aur_only "$repo" archive; then
        fail "archive accepted top-level tag mismatch beside punctuated function: $split_header" "$repo/aur/PKGBUILD"
    fi
    grep -F -q 'fetches tag 1.0.0, which disagrees with release tag v1.0.0' "$tmp/run.err" \
        || fail "missing mismatch error beside punctuated function: $split_header" "$tmp/run.err"
done

# Unresolved variable in the repo path is allowed when the tag segment is resolved;
# an unresolved variable in the tag segment itself is still refused.
cat >| "$repo/aur/PKGBUILD.0" <<'EOF'
pkgname=testpkg
pkgver=1.0.0
pkgrel=1
pkgdesc='demo package'
arch=('any')
url="https://github.com/testuser/$_external_repo"
license=('GPL-3.0-or-later')
source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")
b2sums=('SKIP')

package() { :; }
EOF
run_mode_aur_only "$repo" archive || fail "archive rejected unresolved variable in repo-path prefix with resolved tag"

sed -i 's|^source=.*|source=("$pkgname::git+$url.git#tag=v$pkgver?signed")|' "$repo/aur/PKGBUILD.0"
run_mode_aur_only "$repo" signed-tag || fail "signed-tag rejected unresolved variable in repo-path prefix with resolved tag"

sed -i 's|#tag=v\$pkgver?signed|#tag=$_unset_tag?signed|' "$repo/aur/PKGBUILD.0"
if run_mode_aur_only "$repo" signed-tag; then
    fail "signed-tag accepted unresolved variable in tag segment" "$repo/aur/PKGBUILD"
fi
grep -F -q 'contains an unresolved variable; expected signed tag v1.0.0' "$tmp/run.err" \
    || fail "missing unresolved-tag error in signed-tag mode" "$tmp/run.err"

# 4) GitHub two-segment archive URL ($url/archive/v$pkgver/$pkgname-$pkgver.tar.gz).
awk '
    /^source=/ {
        print "source=(\"$url/archive/v$pkgver/$pkgname-$pkgver.tar.gz\")"
        next
    }
    { print }
' "$tmp/hand-compat-base" >| "$repo/aur/PKGBUILD.0"
run_mode_aur_only "$repo" archive || fail "archive rejected GitHub two-segment archive URL"

sed -i 's|/archive/v\$pkgver/|/archive/$pkgver/|' "$repo/aur/PKGBUILD.0"
if run_mode_aur_only "$repo" archive; then
    fail "archive accepted mismatched bare tag in two-segment archive URL" "$repo/aur/PKGBUILD"
fi
grep -F -q 'fetches tag 1.0.0, which disagrees with release tag v1.0.0' "$tmp/run.err" \
    || fail "missing mismatch error for bare two-segment archive URL" "$tmp/run.err"

sed -i 's|/archive/\$pkgver/.*|/archive/refs/heads/main.tar.gz")|' "$repo/aur/PKGBUILD.0"
if run_mode_aur_only "$repo" archive; then
    fail "archive accepted branch archive refs/heads/main.tar.gz" "$repo/aur/PKGBUILD"
fi

# 5) Tagless repo dry-run (--dry-run aur, golden, test) accepts hand-written bare-tag archive
# PKGBUILD.0 before any version tag exists locally, while rejecting wrong tags and real runs.
repo="$(new_repo tagless-bare-dryrun)"
origin="$tmp/remotes/tagless-bare-dryrun/testuser/testpkg.git"
git -C "$repo" remote set-url origin "https://github.com/testuser/testpkg.git"
git -C "$repo" config "url.$origin.insteadOf" "https://github.com/testuser/testpkg.git"
write_config "$repo" archive
printf '1.0.0\n' > "$repo/VERSION"
cat >| "$repo/aur/PKGBUILD.0" <<'EOF'
pkgname=testpkg
pkgver=1.0.0
pkgrel=1
pkgdesc='demo package'
arch=('any')
url='https://github.com/testuser/testpkg'
license=('GPL-3.0-or-later')
source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/$pkgver.tar.gz")
b2sums=('SKIP')

package() { :; }
EOF
test_stub="$tmp/test-bin"
mkdir -p "$test_stub"
printf '#!/bin/bash\nexit 0\n' > "$test_stub/namcap"
chmod +x "$test_stub/namcap"
(
    cd "$repo" || exit 1
    PATH="$test_stub:$stub:$PATH" "$ROOT/bin/aurgen" --dry-run aur </dev/null
) >"$tmp/run.out" 2>"$tmp/run.err" || fail "tagless --dry-run aur rejected hand-written bare-tag archive"
(
    cd "$repo" || exit 1
    PATH="$test_stub:$stub:$PATH" "$ROOT/bin/aurgen" golden </dev/null
) >"$tmp/run.out" 2>"$tmp/run.err" || fail "tagless aurgen golden rejected hand-written bare-tag archive"
(
    cd "$repo" || exit 1
    PATH="$test_stub:$stub:$PATH" "$ROOT/bin/aurgen" test </dev/null
) >"$tmp/run.out" 2>"$tmp/run.err" || fail "tagless aurgen test rejected hand-written bare-tag archive"

# Real (non-dry-run) aur mode in a tagless repo still rejects bare $pkgver against v1.0.0.
if run_mode_aur_only "$repo" archive; then
    fail "real archive run in tagless repo accepted bare tag against v1.0.0" "$repo/aur/PKGBUILD"
fi
grep -F -q 'fetches tag 1.0.0, which disagrees with release tag v1.0.0' "$tmp/run.err" \
    || fail "missing mismatch error on real archive run in tagless repo" "$tmp/run.err"

# A wrong version tag is still rejected on a tagless dry run.
cp "$repo/aur/PKGBUILD.0" "$tmp/tagless-bare-pkgbuild0"
sed -i 's|/tags/\$pkgver\.tar\.gz|/tags/v0.9.0.tar.gz|' "$repo/aur/PKGBUILD.0"
if (
    cd "$repo" || exit 1
    PATH="$test_stub:$stub:$PATH" "$ROOT/bin/aurgen" --dry-run aur </dev/null
) >"$tmp/run.out" 2>"$tmp/run.err"; then
    fail "tagless --dry-run aur accepted unrelated tag v0.9.0" "$repo/aur/dry-run/PKGBUILD"
fi
grep -F -q 'fetches tag v0.9.0, which disagrees with release tag v1.0.0' "$tmp/run.err" \
    || fail "missing mismatch error for v0.9.0 on tagless dry run" "$tmp/run.err"

# Once local tag v1.0.0 exists, even --dry-run aur rejects bare $pkgver.
cp "$tmp/tagless-bare-pkgbuild0" "$repo/aur/PKGBUILD.0"
git -C "$repo" tag -a v1.0.0 -m 'prefixed tag'
if (
    cd "$repo" || exit 1
    PATH="$test_stub:$stub:$PATH" "$ROOT/bin/aurgen" --dry-run aur </dev/null
) >"$tmp/run.out" 2>"$tmp/run.err"; then
    fail "--dry-run aur accepted bare tag when local v1.0.0 tag exists" "$repo/aur/dry-run/PKGBUILD"
fi
grep -F -q 'fetches tag 1.0.0, which disagrees with release tag v1.0.0' "$tmp/run.err" \
    || fail "missing mismatch error when local v1.0.0 exists on dry run" "$tmp/run.err"

# An archive with its signature, "<url>"{,.sig}, is checked by the archive.
for text in 'v$pkgver' '$pkgver'; do
    sed "s|^source=.*|source=(\"\$url/archive/refs/tags/$text.tar.gz\"{,.sig})|; s|^b2sums=.*|b2sums=('SKIP' 'SKIP')|" \
        "$tmp/tagless-bare-pkgbuild0" >| "$repo/aur/PKGBUILD.0"
    rc=0
    (cd "$repo" && PATH="$test_stub:$stub:$PATH" "$ROOT/bin/aurgen" --dry-run aur </dev/null) >"$tmp/run.out" 2>"$tmp/run.err" || rc=$?
    [[ "$rc" == 0 ]] || [[ "$text" == '$pkgver' ]] || fail "--dry-run aur refused an archive with its signature" "$tmp/run.err"
done
grep -F -q 'fetches tag 1.0.0, which disagrees with release tag v1.0.0' "$tmp/run.err" ||
    fail "--dry-run aur accepted an archive of another tag with its signature" "$tmp/run.err"

# 6) Archive mode rejects a selected submodule present only in the tag before
# checksumming, tag push, or deployment, and permits it when vendor/lib/ is excluded.
repo="$(new_repo archive-submodule)"
origin="$tmp/remotes/archive-submodule/testuser/testpkg.git"
git -C "$repo" remote set-url origin "https://github.com/testuser/testpkg.git"
git -C "$repo" config "url.$origin.insteadOf" "https://github.com/testuser/testpkg.git"
write_config "$repo" archive
sub_oid="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" update-index --add --cacheinfo "160000,${sub_oid},vendor/lib"
git -C "$repo" commit -q -m 'tag with submodule'
git -C "$repo" tag -a v1.0.0 -m 'v1.0.0'
git -C "$repo" update-index --force-remove -- vendor/lib
printf 'without submodule\n' >> "$repo/README.md"
git -C "$repo" add README.md
git -C "$repo" commit -q -m 'remove submodule on HEAD'

if AURGEN_PUSH_TAG=1 run_aur "$repo"; then
    fail "archive mode accepted a selected submodule present only in the local tag" "$repo/aur/PKGBUILD"
fi
grep -Fxq -- '[aur] Cannot archive selected submodule "vendor/lib".' "$tmp/run.err" \
    || fail "archive submodule refusal should name vendor/lib" "$tmp/run.err"
[[ ! -s "$UPD_LOG" ]] || fail "archive submodule refusal ran updpkgsums" "$UPD_LOG"
[[ ! -e "$repo/aur/PKGBUILD" && ! -e "$repo/aur/.SRCINFO" ]] \
    || fail "archive submodule refusal wrote PKGBUILD or .SRCINFO"
if git -C "$origin" rev-parse -q --verify refs/tags/v1.0.0 >/dev/null; then
    fail "archive submodule refusal pushed the rejected tag to origin"
fi

git -C "$repo" push -q origin refs/tags/v1.0.0 || fail "could not push v1.0.0 for archive-submodule"
: > "$UPD_LOG"
if (
    cd "$repo" || exit 1
    PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n aur --deploy </dev/null
) >"$tmp/run.out" 2>"$tmp/run.err"; then
    fail "bin/aurgen aur --deploy accepted a tag with a selected submodule" "$repo/aur/PKGBUILD"
fi
grep -Fxq -- '[aur] Cannot archive selected submodule "vendor/lib".' "$tmp/run.err" \
    || fail "bin/aurgen aur --deploy refusal should name vendor/lib" "$tmp/run.err"
[[ ! -s "$UPD_LOG" ]] || fail "bin/aurgen aur --deploy ran updpkgsums after submodule refusal" "$UPD_LOG"
[[ ! -e "$repo/aur/PKGBUILD" && ! -e "$repo/aur/.SRCINFO" ]] \
    || fail "bin/aurgen aur --deploy left PKGBUILD or .SRCINFO after submodule refusal"
if grep -Fq '[aur-deploy]' "$tmp/run.out" "$tmp/run.err"; then
    fail "bin/aurgen aur --deploy entered deployment after submodule refusal" "$tmp/run.err"
fi

printf '  exclude:\n    - vendor/lib/\n' >> "$repo/aur/aurgen.install.yaml"
run_aur "$repo" || fail "archive mode rejected tag after excluding vendor/lib/" "$tmp/run.err"
grep -q called "$UPD_LOG" || fail "archive mode did not run updpkgsums after excluding vendor/lib/" "$UPD_LOG"
grep -F -x -q "b2sums=('deadbeef')" "$repo/aur/PKGBUILD" \
    || fail "archive mode did not write checksum after excluding vendor/lib/" "$repo/aur/PKGBUILD"

printf '  keep:\n    - vendor/lib/\n' >> "$repo/aur/aurgen.install.yaml"
rm -f "$repo/aur/PKGBUILD" "$repo/aur/.SRCINFO"
if run_aur "$repo"; then
    fail "archive mode allowed a submodule re-selected by keep: [vendor/lib/]" "$repo/aur/PKGBUILD"
fi
grep -Fxq -- '[aur] Cannot archive selected submodule "vendor/lib".' "$tmp/run.err" \
    || fail "keep-selected archive submodule refusal should name vendor/lib" "$tmp/run.err"
[[ ! -s "$UPD_LOG" ]] || fail "keep-selected archive submodule refusal ran updpkgsums" "$UPD_LOG"

repo="$(new_repo archive-remote-make)"
write_config "$repo" archive
printf 'all:\n\t@true\n' > "$repo/Makefile"
git -C "$repo" commit -qam release
git -C "$tmp/remotes/archive-remote-make/testuser/testpkg.git" fetch -q "$repo" HEAD:refs/tags/v1.0.0 || exit 1
printf 'check:\n\t@true\n' >> "$repo/Makefile"
git -C "$repo" commit -qam development
printf '  check: make check\n' >> "$repo/aur/aurgen.install.yaml"
if run_aur "$repo" || ! grep -Fq "Makefile at v1.0.0 has no 'check' target" "$tmp/run.err"; then
    fail "archive used HEAD instead of the available remote release commit" "$tmp/run.err"
fi

# 7) Remote-only tag on origin (tag ref and tagged commit absent locally): archive
# mode fetches the tree into scratch storage, rejects a selected submodule before
# checksumming or deployment, permits excluding vendor/lib/, and leaves local git clean.
repo="$(new_repo archive-remote-submodule)"
origin="$tmp/remotes/archive-remote-submodule/testuser/testpkg.git"
git -C "$repo" remote set-url origin "https://github.com/testuser/testpkg.git"
git -C "$repo" config "url.$origin.insteadOf" "https://github.com/testuser/testpkg.git"
printf '1.0.0\n' > "$repo/VERSION"
git -C "$repo" add VERSION
git -C "$repo" commit -q -m 'add VERSION'
git -C "$repo" push -q origin HEAD:refs/heads/main || fail "could not push main for archive-remote-submodule"

remote_pusher="$tmp/remote-pusher"
git clone -q -b main "$origin" "$remote_pusher" || fail "could not clone remote-pusher"
git -C "$remote_pusher" config user.email "t@example.com"
git -C "$remote_pusher" config user.name "t"
git -C "$remote_pusher" config commit.gpgsign false
git -C "$remote_pusher" config tag.gpgsign false
sub_oid="$(git -C "$remote_pusher" rev-parse HEAD)"
git -C "$remote_pusher" update-index --add --cacheinfo "160000,${sub_oid},vendor/lib"
git -C "$remote_pusher" commit -q -m 'remote tagged commit with submodule'
git -C "$remote_pusher" tag -a v1.0.0 -m 'remote v1.0.0'
git -C "$remote_pusher" push -q origin refs/tags/v1.0.0 || fail "could not push remote-only v1.0.0"
remote_commit="$(git -C "$remote_pusher" rev-parse 'refs/tags/v1.0.0^{commit}')"

if git -C "$repo" show-ref --verify --quiet refs/tags/v1.0.0; then
    fail "setup error: v1.0.0 should not exist locally"
fi
if git -C "$repo" cat-file -e "$remote_commit" 2>/dev/null; then
    fail "setup error: remote tagged commit should be absent from local object store"
fi

write_config "$repo" archive
: > "$UPD_LOG"
if (
    cd "$repo" || exit 1
    PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n aur --deploy </dev/null
) >"$tmp/run.out" 2>"$tmp/run.err"; then
    fail "archive mode accepted a remote-only tag with a selected submodule" "$repo/aur/PKGBUILD"
fi
grep -Fxq -- '[aur] Cannot archive selected submodule "vendor/lib".' "$tmp/run.err" \
    || fail "remote-only archive submodule refusal should name vendor/lib" "$tmp/run.err"
[[ ! -s "$UPD_LOG" ]] || fail "remote-only archive submodule refusal ran updpkgsums" "$UPD_LOG"
[[ ! -e "$repo/aur/PKGBUILD" && ! -e "$repo/aur/.SRCINFO" ]] \
    || fail "remote-only archive submodule refusal left PKGBUILD or .SRCINFO"
if grep -Fq '[aur-deploy]' "$tmp/run.out" "$tmp/run.err"; then
    fail "remote-only archive submodule refusal entered deployment" "$tmp/run.err"
fi
if git -C "$repo" show-ref --verify --quiet refs/tags/v1.0.0; then
    fail "remote-only tag inspection created local tag v1.0.0"
fi
if git -C "$repo" cat-file -e "$remote_commit" 2>/dev/null; then
    fail "remote-only tag inspection mutated local git object store"
fi
[[ ! -e "$repo/.git/FETCH_HEAD" ]] || fail "remote-only tag inspection wrote FETCH_HEAD"

printf '  exclude:\n    - vendor/lib/\n' >> "$repo/aur/aurgen.install.yaml"
printf '  check: make absent\n' >> "$repo/aur/aurgen.install.yaml"
run_aur "$repo" || fail "archive mode rejected remote-only tag after excluding vendor/lib/" "$tmp/run.err"
grep -Fq 'Cannot verify check() Make targets at v1.0.0' "$tmp/run.out" ||
    fail "missing warning about the unavailable release tree" "$tmp/run.out"
grep -q called "$UPD_LOG" || fail "archive mode did not run updpkgsums for excluded remote-only tag" "$UPD_LOG"
grep -F -x -q "b2sums=('deadbeef')" "$repo/aur/PKGBUILD" \
    || fail "archive mode did not write checksum for excluded remote-only tag" "$repo/aur/PKGBUILD"
if git -C "$repo" show-ref --verify --quiet refs/tags/v1.0.0; then
    fail "permitted remote-only tag created local tag v1.0.0"
fi
[[ ! -e "$repo/.git/FETCH_HEAD" ]] || fail "permitted remote-only tag wrote FETCH_HEAD"

# A remote-only tag pointing to a blob (non-commit) must also be rejected before checksumming.
remote_blob="$(printf 'remote-blob\n' | git -C "$origin" hash-object -w --stdin)"
git -C "$origin" update-ref refs/tags/v1.0.0 "$remote_blob"
rm -f "$repo/aur/PKGBUILD" "$repo/aur/.SRCINFO"
if run_aur "$repo"; then
    fail "archive mode accepted a remote-only blob tag" "$repo/aur/PKGBUILD"
fi
grep -Fq 'Tag v1.0.0 on origin does not point to a commit' "$tmp/run.err" \
    || fail "remote-only blob tag should report non-commit error" "$tmp/run.err"
[[ ! -s "$UPD_LOG" ]] || fail "remote-only blob tag ran updpkgsums" "$UPD_LOG"
