#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
tmp="$(mktemp -d)" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

stub="$tmp/bin"
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
mkdir -p "$stub" "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
cat > "$stub/makepkg" << 'EOF'
#!/bin/bash
printf '%s\n' 'pkgbase = demopkg' 'pkgver = 1.0.0'
EOF
printf '#!/bin/sh\nexit 0\n' > "$stub/namcap"
chmod +x "$stub/makepkg" "$stub/namcap"

export PATH="$stub:$PATH"
export color_enabled=0
export AURGEN_ERROR_LOG="$tmp/err.log"
: > "$AURGEN_ERROR_LOG"

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/aur-integration.sh
source "$ROOT/lib/aur-integration.sh"

log() { :; }

export AUR_REPO_DIR="$tmp/aur"
repo="$AUR_REPO_DIR/demopkg"
mkdir -p "$repo"
printf 'pkgname=demopkg\n' > "$repo/PKGBUILD"
printf '%s\n' 'pkgbase = demopkg' 'pkgver = 1.0.0' > "$repo/.SRCINFO"

if ! validate_aur_repo demopkg; then
    echo "matching .SRCINFO was rejected"
    exit 1
fi

# A clone whose metadata publishes another package base is not the requested AUR package.
cp -R -- "$repo" "$AUR_REPO_DIR/otherpkg"
if validate_aur_repo otherpkg >|"$tmp/out" 2>|"$tmp/err" \
    || ! grep -F -q "[aur-integration] .SRCINFO publishes package base demopkg, not the AUR package otherpkg" "$tmp/err"; then
    echo "a .SRCINFO for another package base was accepted"
    cat "$tmp/err"
    exit 1
fi
rm -rf -- "$AUR_REPO_DIR/otherpkg"

# namcap's errors stop the push; its warnings do not. A function is the stub, so the
# host's namcap never decides these cases.
namcap() { printf 'PKGBUILD (demopkg) E: Missing makedepends\n'; return 1; }
if validate_aur_repo demopkg >|"$tmp/out" 2>|"$tmp/err"; then
    echo "a namcap error was accepted"
    exit 1
fi
grep -F -q "namcap reported errors" "$tmp/err" || { echo "a namcap error was not reported"; cat "$tmp/err"; exit 1; }
namcap() { printf 'PKGBUILD (demopkg) W: Reference to x86_64 should be changed\n'; }
if ! validate_aur_repo demopkg >|"$tmp/out" 2>|"$tmp/err"; then
    echo "a namcap warning stopped validation"
    cat "$tmp/err"
    exit 1
fi
unset -f namcap

printf 'pkgname=(\n' >| "$repo/PKGBUILD"
if validate_aur_repo demopkg >|"$tmp/out" 2>|"$tmp/err"; then
    echo "malformed PKGBUILD was accepted"
    exit 1
fi
if ! grep -F -q "[aur-integration] PKGBUILD syntax validation failed" "$tmp/err"; then
    echo "malformed PKGBUILD did not report syntax validation failure"
    cat "$tmp/err"
    exit 1
fi
printf 'pkgname=demopkg\n' >| "$repo/PKGBUILD"

printf '%s\n' 'pkgbase = demopkg' 'pkgver = 9.9.9' > "$repo/.SRCINFO"
if validate_aur_repo demopkg >"$tmp/out" 2>"$tmp/err"; then
    echo "stale .SRCINFO was accepted"
    exit 1
fi
if ! grep -F -q "[aur-integration] .SRCINFO is out of date; run (cd $(printf '%q' "$repo") && makepkg --printsrcinfo >| .SRCINFO)" "$tmp/err"; then
    echo "stale .SRCINFO did not report it was out of date"
    cat "$tmp/err"
    exit 1
fi

# aur_srcinfo_checksums_pinned must reject SKIP on both generic and architecture-specific
# HTTP/HTTPS/FTP downloads while allowing pinned hashes, detached signatures, and git+ VCS URLs.
cat >| "$tmp/arch-skip.srcinfo" <<'EOF'
pkgbase = demopkg
	pkgver = 1.0.0
	source_x86_64 = https://example.com/demopkg-1.0.0-x86_64.tar.gz
	source_x86_64 = https://example.com/demopkg-1.0.0-x86_64.tar.gz.sig
	b2sums_x86_64 = SKIP
	b2sums_x86_64 = SKIP

pkgname = demopkg
EOF
if aur_srcinfo_checksums_pinned "$tmp/arch-skip.srcinfo" 2>"$tmp/arch-skip.err"; then
    echo "unpinned source_x86_64 download with b2sums_x86_64 = SKIP was accepted"
    exit 1
fi
if ! grep -F -q "b2sums_x86_64 is SKIP for downloaded source https://example.com/demopkg-1.0.0-x86_64.tar.gz" "$tmp/arch-skip.err"; then
    echo "b2sums_x86_64 error message did not name the offending key and source"
    cat "$tmp/arch-skip.err"
    exit 1
fi

cat >| "$tmp/arch-pinned.srcinfo" <<'EOF'
pkgbase = demopkg
	pkgver = 1.0.0
	source = git+https://github.com/example/demopkg.git
	b2sums = SKIP
	source_x86_64 = https://example.com/demopkg-1.0.0-x86_64.tar.gz
	source_x86_64 = demopkg-1.0.0-x86_64.tar.gz.asc::https://example.com/demopkg-1.0.0-x86_64.tar.gz.asc
	b2sums_x86_64 = 0123456789abcdef0123456789abcdef
	b2sums_x86_64 = SKIP
	source_aarch64 = https://example.com/demopkg-1.0.0-aarch64.tar.gz
	sha256sums_aarch64 = fedcba9876543210fedcba9876543210

pkgname = demopkg
EOF
if ! aur_srcinfo_checksums_pinned "$tmp/arch-pinned.srcinfo" 2>"$tmp/arch-pinned.err"; then
    echo "valid pinned multi-arch + VCS + signature .SRCINFO was rejected"
    cat "$tmp/arch-pinned.err"
    exit 1
fi

cat >| "$tmp/aarch64-skip.srcinfo" <<'EOF'
pkgbase = demopkg
	pkgver = 1.0.0
	source_x86_64 = https://example.com/demopkg-1.0.0-x86_64.tar.gz
	sha256sums_x86_64 = 0123456789abcdef
	source_aarch64 = ftp://example.com/demopkg-1.0.0-aarch64.tar.gz
	sha256sums_aarch64 = SKIP

pkgname = demopkg
EOF
if aur_srcinfo_checksums_pinned "$tmp/aarch64-skip.srcinfo" 2>"$tmp/aarch64.err"; then
    echo "unpinned ftp source_aarch64 with sha256sums_aarch64 = SKIP was accepted"
    exit 1
fi
if ! grep -F -q "sha256sums_aarch64 is SKIP for downloaded source ftp://example.com/demopkg-1.0.0-aarch64.tar.gz" "$tmp/aarch64.err"; then
    echo "sha256sums_aarch64 refusal did not name the key and source"
    cat "$tmp/aarch64.err"
    exit 1
fi

# rsync:// and scp:// downloads also require pinned checksums (except detached signatures).
for proto in rsync scp; do
    cat >| "$tmp/$proto-skip.srcinfo" <<EOF
pkgbase = demopkg
	pkgver = 1.0.0
	source = demopkg-1.0.0.tar.gz::${proto}://example.com/pub/demopkg-1.0.0.tar.gz
	b2sums = SKIP

pkgname = demopkg
EOF
    if aur_srcinfo_checksums_pinned "$tmp/$proto-skip.srcinfo" 2>"$tmp/$proto.err"; then
        echo "unpinned $proto download with b2sums = SKIP was accepted"
        exit 1
    fi
    if ! grep -F -q "b2sums is SKIP for downloaded source demopkg-1.0.0.tar.gz::${proto}://example.com/pub/demopkg-1.0.0.tar.gz" "$tmp/$proto.err"; then
        echo "$proto refusal did not name the key and source"
        cat "$tmp/$proto.err"
        exit 1
    fi
    cat >| "$tmp/$proto-sig.srcinfo" <<EOF
pkgbase = demopkg
	pkgver = 1.0.0
	source = ${proto}://example.com/pub/demopkg-1.0.0.tar.gz
	source = ${proto}://example.com/pub/demopkg-1.0.0.tar.gz.sig
	b2sums = 0123456789abcdef0123456789abcdef
	b2sums = SKIP

pkgname = demopkg
EOF
    if ! aur_srcinfo_checksums_pinned "$tmp/$proto-sig.srcinfo" 2>"$tmp/$proto-sig.err"; then
        echo "pinned $proto download with SKIP signature was rejected"
        cat "$tmp/$proto-sig.err"
        exit 1
    fi
done

# Turkish LC_ALL must still match source_i686 and b2sums_i686 = SKIP in .SRCINFO.
tr_loc="$(LC_ALL=C grep -im1 '^tr_TR\.utf-\?8$' < <(locale -a 2>/dev/null) || true)"
if [[ -n "$tr_loc" ]]; then
    cat > "$tmp/i686-skip.srcinfo" <<'EOF'
pkgbase = demopkg
	pkgver = 1.0.0
	pkgrel = 1
	source_i686 = https://example.com/demopkg-1.0.0-i686.tar.gz
	b2sums_i686 = SKIP

pkgname = demopkg
EOF
    if LC_ALL=tr_TR.UTF-8 aur_srcinfo_checksums_pinned "$tmp/i686-skip.srcinfo" 2>"$tmp/i686.err"; then
        echo "Turkish LC_ALL accepted unpinned source_i686 with b2sums_i686 = SKIP"
        exit 1
    fi
    if ! LC_ALL=C grep -F -q "b2sums_i686 is SKIP for downloaded source https://example.com/demopkg-1.0.0-i686.tar.gz" "$tmp/i686.err"; then
        echo "b2sums_i686 refusal did not name the key and source under Turkish LC_ALL"
        cat "$tmp/i686.err"
        exit 1
    fi
else
    printf 'SKIP: tr_TR.UTF-8 unavailable, Turkish-locale source_i686 and b2sums_i686 rows not run\n'
fi

# aur_validate_local_sources compares each pinned local source with the bytes the published
# tree holds at its path, position by position within its architecture group. An aliased
# name, an in-tree link, an intentional local SKIP, a signature and a VCS entry stay accepted.
sums_repo="$tmp/sums-clone"
git init -q "$sums_repo"
git -C "$sums_repo" config user.email t@example.com
git -C "$sums_repo" config user.name t
printf 'fix\n' > "$sums_repo/fix.patch"
printf 'aliased\n' > "$sums_repo/alias.patch"
printf 'arch\n' > "$sums_repo/arch.patch"
printf 'notes\n' > "$sums_repo/notes.txt"
printf 'sig\n' > "$sums_repo/notes.txt.sig"
ln -s fix.patch "$sums_repo/link.patch"
git -C "$sums_repo" add -A
git -C "$sums_repo" commit -q -m init
sha() { local s; s=$(sha256sum < "$1") && printf '%s\n' "${s%% *}"; }
b2() { local s; s=$(b2sum < "$1") && printf '%s\n' "${s%% *}"; }
fix_sha=$(sha "$sums_repo/fix.patch") alias_sha=$(sha "$sums_repo/alias.patch") arch_sha=$(sha "$sums_repo/arch.patch")
fix_b2=$(b2 "$sums_repo/fix.patch")
# Usage: sums_srcinfo <fix.patch sha256> <arch.patch sha256> <fix.patch b2>
sums_srcinfo() {
    cat <<EOF
pkgbase = demopkg
	pkgver = 1.0.0
	source = https://example.com/demopkg-1.0.0.tar.gz
	source = fix.patch
	source = alias.patch::upstream-name.patch
	source = link.patch
	source = notes.txt
	source = notes.txt.sig
	source = git+https://example.com/demopkg.git
	sha256sums = 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
	sha256sums = $1
	sha256sums = ${alias_sha^^}
	sha256sums = $fix_sha
	sha256sums = SKIP
	sha256sums = SKIP
	sha256sums = SKIP
	b2sums = SKIP
	b2sums = $3
	b2sums = SKIP
	b2sums = SKIP
	b2sums = SKIP
	b2sums = SKIP
	b2sums = SKIP
	source_x86_64 = arch.patch
	sha256sums_x86_64 = $2

pkgname = demopkg
	source = fix.patch
EOF
}
if ! sums_srcinfo "$fix_sha" "$arch_sha" "$fix_b2" | aur_validate_local_sources "$sums_repo" HEAD 0 2>"$tmp/sums.err"; then
    echo "local sources matching their pinned checksums were rejected"
    cat "$tmp/sums.err"
    exit 1
fi
# Usage: expect_sum_mismatch <case> <message> <tree> <validate args...>; .SRCINFO on stdin.
expect_sum_mismatch() {
    local case="$1" message="$2"
    shift 2
    if aur_validate_local_sources "$@" 2>"$tmp/sums.err"; then
        echo "$case was accepted"
        exit 1
    fi
    if ! grep -F -q "$message" "$tmp/sums.err"; then
        echo "$case did not name the mismatched local source"
        cat "$tmp/sums.err"
        exit 1
    fi
}
expect_sum_mismatch "a wrong sha256sums_x86_64 entry" "Local source arch.patch does not match its sha256sums_x86_64 entry" \
    "$sums_repo" HEAD 0 < <(sums_srcinfo "$fix_sha" "$fix_sha" "$fix_b2")
expect_sum_mismatch "a wrong b2sums entry beside a matching sha256sums entry" "Local source fix.patch does not match its b2sums entry" \
    "$sums_repo" HEAD 0 < <(sums_srcinfo "$fix_sha" "$arch_sha" "$(b2 "$sums_repo/alias.patch")")
expect_sum_mismatch "a short second checksum array" "b2sums and source differ in size" \
    "$sums_repo" HEAD 0 < <(sums_srcinfo "$fix_sha" "$arch_sha" "$fix_b2" | sed '/b2sums = SKIP/d')
expect_sum_mismatch "a tracked file at the checkout path" "VCS checkout notes.txt conflicts" \
    "$sums_repo" HEAD 0 <<< $'source = git+https://example.com/notes.txt.git#branch=release/1\nsha256sums = SKIP'
expect_sum_mismatch "a planned file at the checkout alias" "VCS checkout launcher conflicts" \
    "$sums_repo" :0 0 launcher "$sums_repo/notes.txt" <<< $'source = launcher::git+https://example.com/demo.git\nb2sums = SKIP'
# A committed edit no longer matches the digests pinned for the earlier bytes.
printf 'fix, edited\n' > "$sums_repo/fix.patch"
git -C "$sums_repo" commit -q -a -m edit
expect_sum_mismatch "an edited committed patch" "Local source fix.patch does not match its" \
    "$sums_repo" HEAD 0 < <(sums_srcinfo "$fix_sha" "$arch_sha" "$fix_b2")
# Deploy checks the file it will copy over the index entry, not the index blob.
printf 'fix\n' > "$tmp/staged-fix.patch"
if ! sums_srcinfo "$fix_sha" "$arch_sha" "$fix_b2" \
    | aur_validate_local_sources "$sums_repo" :0 0 fix.patch "$tmp/staged-fix.patch" 2>"$tmp/sums.err"; then
    echo "a staged local source matching its pinned checksums was rejected"
    cat "$tmp/sums.err"
    exit 1
fi
printf 'fix, staged edit\n' > "$tmp/staged-fix.patch"
git -C "$sums_repo" reset -q --hard HEAD~1
expect_sum_mismatch "a staged patch edited after generation" "Local source fix.patch does not match its" \
    "$sums_repo" :0 0 fix.patch "$tmp/staged-fix.patch" < <(sums_srcinfo "$fix_sha" "$arch_sha" "$fix_b2")

# makepkg uses a file of the build directory named like a download instead of fetching it, so
# a tracked copy left behind by a patch moved to an HTTPS source must match the pinned sums.
# An absent name, a VCS source and a SKIP entry are left alone, all without network access.
dl_repo="$tmp/dl-clone"
git init -q "$dl_repo"
git -C "$dl_repo" config user.email t@example.com
git -C "$dl_repo" config user.name t
printf 'fix, bundled\n' > "$dl_repo/fix.patch"
printf 'arch, bundled\n' > "$dl_repo/arch.patch"
printf 'plain\n' > "$dl_repo/plain.patch"
printf 'tracked notes\n' > "$dl_repo/notes"
printf 'sig\n' > "$dl_repo/fix.patch.sig"
git -C "$dl_repo" add -A
git -C "$dl_repo" commit -q -m init
printf 'fix, upstream\n' > "$tmp/dl-fix.patch"
printf 'arch, upstream\n' > "$tmp/dl-arch.patch"
dl_fix_sha=$(sha "$tmp/dl-fix.patch") dl_arch_sha=$(sha "$tmp/dl-arch.patch") dl_plain_sha=$(sha "$dl_repo/plain.patch")
# Usage: dl_srcinfo <fix.patch sha256> <arch.patch sha256>
dl_srcinfo() {
    cat <<EOF
pkgbase = demopkg
	pkgver = 1.0.0
	source = demopkg-1.0.0.tar.gz::https://example.com/archive/v1.0.0.tar.gz
	source = fix.patch::https://example.com/fix-v2.patch
	source = https://example.com/dl/plain.patch
	source = upstream::git+https://example.com/notes
	source = https://example.com/dl/fix.patch.sig
	sha256sums = 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
	sha256sums = $1
	sha256sums = $dl_plain_sha
	sha256sums = 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
	sha256sums = SKIP
	source_x86_64 = arch.patch::https://example.com/arch-v2.patch
	sha256sums_x86_64 = $2

pkgname = demopkg
EOF
}
expect_sum_mismatch "a tracked stale copy shadowing an aliased download" "File fix.patch in the AUR commit does not match the sha256sums entry" \
    "$dl_repo" HEAD 0 < <(dl_srcinfo "$dl_fix_sha" "$(sha "$dl_repo/arch.patch")")
expect_sum_mismatch "a staged stale copy shadowing an aliased download" "File fix.patch in the AUR commit does not match the sha256sums entry" \
    "$dl_repo" :0 0 < <(dl_srcinfo "$dl_fix_sha" "$(sha "$dl_repo/arch.patch")")
expect_sum_mismatch "a tracked stale copy shadowing an x86_64 download" "File arch.patch in the AUR commit does not match the sha256sums_x86_64 entry" \
    "$dl_repo" HEAD 0 < <(dl_srcinfo "$(sha "$dl_repo/fix.patch")" "$dl_arch_sha")
# Deploy removing the stale copies, or copying the downloaded bytes over them, passes.
if ! dl_srcinfo "$dl_fix_sha" "$dl_arch_sha" \
    | aur_validate_local_sources "$dl_repo" :0 2 fix.patch arch.patch 2>"$tmp/dl.err"; then
    echo "downloads whose shadowing copies the deploy removes were rejected"
    cat "$tmp/dl.err"
    exit 1
fi
if ! dl_srcinfo "$dl_fix_sha" "$dl_arch_sha" \
    | aur_validate_local_sources "$dl_repo" :0 0 fix.patch "$tmp/dl-fix.patch" arch.patch "$tmp/dl-arch.patch" 2>"$tmp/dl.err"; then
    echo "downloads shadowed by staged copies of their pinned bytes were rejected"
    cat "$tmp/dl.err"
    exit 1
fi
expect_sum_mismatch "a staged edit of the copy shadowing a download" "File fix.patch in the AUR commit does not match the sha256sums entry" \
    "$dl_repo" :0 0 fix.patch "$dl_repo/plain.patch" arch.patch "$tmp/dl-arch.patch" < <(dl_srcinfo "$dl_fix_sha" "$dl_arch_sha")
# A published commit holding the downloaded bytes, or no copy at all, passes.
cp "$tmp/dl-fix.patch" "$dl_repo/fix.patch"
git -C "$dl_repo" rm -q arch.patch
git -C "$dl_repo" commit -q -a -m 'Match the downloads'
if ! dl_srcinfo "$dl_fix_sha" "$dl_arch_sha" | aur_validate_local_sources "$dl_repo" HEAD 0 2>"$tmp/dl.err"; then
    echo "a commit holding a matching copy of one download and none of the other was rejected"
    cat "$tmp/dl.err"
    exit 1
fi
# A dry-run deploy checks a clone it has not created yet: nothing there shadows a download.
if ! dl_srcinfo "$dl_fix_sha" "$dl_arch_sha" | aur_validate_local_sources "$tmp/dl-absent" :0 0 2>"$tmp/dl.err"; then
    echo "downloads were rejected for an AUR clone that does not exist yet"
    cat "$tmp/dl.err"
    exit 1
fi
if printf 'pkgbase = demopkg\n\tsource = fix.patch\n' | aur_validate_local_sources "$tmp/dl-absent" :0 0 2>/dev/null; then
    echo "a local source missing from an AUR clone that does not exist yet was accepted"
    exit 1
fi

# validate_aur_repo must also reject missing pkgbase/pkgname, unpinned download SKIP sums,
# and missing or syntactically invalid install= scripts while keeping git-less dirs valid.
(
    val_stub="$tmp/val-stub"
    mkdir -p "$val_stub"
    PATH="$val_stub:$PATH"
    vrepo="$tmp/aur/valpkg"
    mkdir -p "$vrepo"

    cat > "$val_stub/makepkg" << 'EOF'
#!/bin/bash
cat "$MOCK_SRCINFO"
EOF
    chmod +x "$val_stub/makepkg"

    printf 'pkgname=valpkg\n' > "$vrepo/PKGBUILD"
    printf 'pkgver = 1.0.0\n' > "$vrepo/.SRCINFO"
    export MOCK_SRCINFO="$vrepo/.SRCINFO"
    if validate_aur_repo valpkg >"$tmp/val.out" 2>"$tmp/val.err"; then
        echo "validate_aur_repo accepted .SRCINFO missing pkgbase and pkgname"
        exit 1
    fi
    if ! grep -F -q "[aur-integration] .SRCINFO is missing pkgbase/pkgname" "$tmp/val.err"; then
        echo "validate_aur_repo did not report missing pkgbase/pkgname"
        cat "$tmp/val.err"
        exit 1
    fi

    cat > "$vrepo/.SRCINFO" << 'EOF'
pkgbase = valpkg
	pkgver = 1.0.0
	source = https://example.com/valpkg-1.0.0.tar.gz
	b2sums = SKIP

pkgname = valpkg
EOF
    if validate_aur_repo valpkg >"$tmp/val.out" 2>"$tmp/val.err"; then
        echo "validate_aur_repo accepted unpinned SKIP checksum"
        exit 1
    fi
    if ! grep -F -q "b2sums is SKIP for downloaded source https://example.com/valpkg-1.0.0.tar.gz" "$tmp/val.err"; then
        echo "validate_aur_repo did not report unpinned SKIP checksum"
        cat "$tmp/val.err"
        exit 1
    fi

    for fields in '' $'sha256sums = abc\nsource = fix.patch' $'sha256sums = abc\nsource_x86_64 = fix.patch'; do
        printf '%s\n' 'pkgbase = valpkg' 'source = https://example.com/data' "$fields" 'pkgname = valpkg' >| "$vrepo/.SRCINFO"
        if validate_aur_repo valpkg >|"$tmp/val.out" 2>|"$tmp/val.err"; then
            echo "validate_aur_repo accepted incomplete checksums: $fields"
            exit 1
        fi
    done

    cat > "$vrepo/PKGBUILD" << 'EOF'
pkgbase=valpkg
pkgname=(valpkg valpkg-tools)
pkgver=1.0.0
pkgrel=1
install="${pkgbase}.install"
package_valpkg() { :; }
package_valpkg-tools() {
    install=tools.install
}
EOF
    cat > "$vrepo/.SRCINFO" << 'EOF'
pkgbase = valpkg
	pkgver = 1.0.0
	pkgrel = 1
	install = valpkg.install

pkgname = valpkg

pkgname = valpkg-tools
	install = tools.install
EOF
    if validate_aur_repo valpkg >"$tmp/val.out" 2>"$tmp/val.err"; then
        echo "validate_aur_repo accepted missing install= script"
        exit 1
    fi
    if ! grep -F -q "[aur-integration] install= file not found in AUR repository: valpkg.install" "$tmp/val.err"; then
        echo "validate_aur_repo did not report missing install= script"
        cat "$tmp/val.err"
        exit 1
    fi

    printf 'post_install() { :; }\n' > "$vrepo/valpkg.install"
    printf 'post_install() {\n' > "$vrepo/tools.install"
    if validate_aur_repo valpkg >"$tmp/val.out" 2>"$tmp/val.err"; then
        echo "validate_aur_repo accepted broken install= script syntax"
        exit 1
    fi
    if ! grep -F -q "[aur-integration] install= script syntax validation failed: tools.install" "$tmp/val.err"; then
        echo "validate_aur_repo did not report invalid install= script syntax"
        cat "$tmp/val.err"
        exit 1
    fi

    printf 'post_install() {\n    :\n}\n' > "$vrepo/tools.install"
    if ! validate_aur_repo valpkg >"$tmp/val.out" 2>"$tmp/val.err"; then
        echo "validate_aur_repo rejected valid package with install= script"
        cat "$tmp/val.err"
        exit 1
    fi

    sed -i 's|tools\.install|../tools.install|' "$vrepo/PKGBUILD" "$vrepo/.SRCINFO"
    if validate_aur_repo valpkg >"$tmp/val.out" 2>"$tmp/val.err" \
        || ! grep -Fq 'Invalid install= path in .SRCINFO: ../tools.install' "$tmp/val.err"; then
        echo "validate_aur_repo failed to reject an unsafe split-package install path"
        cat "$tmp/val.err"
        exit 1
    fi
) || exit 1

# A standalone push checks the declarations and the patch in HEAD, even with optional validation off.
(
    clone="$AUR_REPO_DIR/pushpkg"
    origin="$tmp/pushpkg.git"
    git init -q --bare -b master "$origin" || exit 1
    git init -q -b master "$clone" || exit 1
    # A push must go to the AUR, so the AUR URL is served from the local bare repository.
    cat > "$stub/aur-ssh" <<'EOF'
#!/bin/bash
cmd="${*: -1}"
case "$cmd" in
    "git-receive-pack '/pushpkg.git'"|"git-upload-pack '/pushpkg.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
esac
exit 1
EOF
    chmod +x "$stub/aur-ssh" || exit 1
    unset GIT_SSH_COMMAND
    export GIT_SSH="$stub/aur-ssh" GIT_SSH_VARIANT=simple GIT_ALLOW_PROTOCOL=file:ssh AUR_FAKE_REMOTE="$origin"
    git -C "$clone" remote add origin "ssh://aur@aur.archlinux.org/pushpkg.git" || exit 1
    git -C "$clone" config user.name tester || exit 1
    git -C "$clone" config user.email tester@example.com || exit 1
    git -C "$clone" config commit.gpgsign false || exit 1
    printf 'pkgname=pushpkg\nsource_x86_64=(fix.patch)\n' > "$clone/PKGBUILD"
    printf 'pkgbase = pushpkg\n\tsource_x86_64 = fix.patch\n\tsha256sums_x86_64 = SKIP\npkgname = pushpkg\n' > "$clone/.SRCINFO"
    printf 'patch\n' > "$clone/fix.patch"
    git -C "$clone" add PKGBUILD .SRCINFO fix.patch || exit 1
    git -C "$clone" commit -qm 'Include patch' || exit 1

    export AUR_VALIDATE_BEFORE_PUSH=false
    dry_run=0 push_to_aur pushpkg reason >/dev/null || exit 1
    published=$(git -C "$origin" rev-parse master) || exit 1
    [[ "$published" == "$(git -C "$clone" rev-parse HEAD)" ]] || exit 1

    git -C "$clone" rm -q --cached -- fix.patch || exit 1
    git -C "$clone" commit -qm 'Remove patch' || exit 1
    # Leave the patch on disk and hide the declaration only in the working copy.
    git -C "$clone" update-index --assume-unchanged -- .SRCINFO || exit 1
    printf 'pkgbase = pushpkg\n' >| "$clone/.SRCINFO"
    for dry_run in 1 0; do
        if push_to_aur pushpkg reason >|"$tmp/push.out" 2>|"$tmp/push.err" \
            || ! grep -Fq '.SRCINFO names fix.patch,' "$tmp/push.err"; then
            echo "push did not reject a patch missing from HEAD (dry_run=$dry_run)"
            cat "$tmp/push.err"
            exit 1
        fi
    done
    [[ "$(git -C "$origin" rev-parse master)" == "$published" ]] || exit 1

    # Usage: expect_refused <label> <error text>
    expect_refused() {
        local before
        before=$(git -C "$origin" rev-parse master) || exit 1
        for dry_run in 1 0; do
            if push_to_aur pushpkg reason >|"$tmp/push.out" 2>|"$tmp/push.err" \
                || ! grep -Fq -- "$2" "$tmp/push.err"; then
                echo "push did not refuse $1 (dry_run=$dry_run)"
                cat "$tmp/push.err"
                exit 1
            fi
        done
        [[ "$(git -C "$origin" rev-parse master)" == "$before" ]] || { echo "refusing $1 changed origin"; exit 1; }
    }
    commit_files() {
        local message="$1"
        shift
        git -C "$clone" add -- "$@" || exit 1
        git -C "$clone" commit -qm "$message" || exit 1
    }
    git -C "$clone" update-index --no-assume-unchanged -- .SRCINFO || exit 1
    printf 'pkgbase = pushpkg\n\tsource_x86_64 = fix.patch\n\tsha256sums_x86_64 = SKIP\npkgname = pushpkg\n' >| "$clone/.SRCINFO"

    # A committed link is a blob too, but makepkg needs its target: a dangling or
    # out-of-tree link leaves the AUR build without the file.
    rm -f -- "$clone/fix.patch"
    ln -s gone.patch "$clone/fix.patch" || exit 1
    commit_files 'Dangling patch link' fix.patch
    expect_refused 'a dangling source link' '.SRCINFO names fix.patch,'
    printf 'outside\n' > "$AUR_REPO_DIR/outside.patch"
    ln -sfn ../outside.patch "$clone/fix.patch" || exit 1
    commit_files 'Out-of-tree patch link' fix.patch
    expect_refused 'a source link out of the clone' '.SRCINFO names fix.patch,'
    # A newline in the target would split the tree lookup; makepkg cannot follow such a link.
    for target in $'PKGBUILD\nx' $'PKGBUILD\n'; do
        ln -sfn "$target" "$clone/fix.patch" || exit 1
        commit_files 'Patch link with a newline' fix.patch
        expect_refused 'a source link whose target has a newline' '.SRCINFO names fix.patch,'
    done
    # A link to a tracked regular file in the clone is what makepkg reads.
    printf 'patch\n' > "$clone/real.patch"
    ln -sfn real.patch "$clone/fix.patch" || exit 1
    commit_files 'In-tree patch link' fix.patch real.patch
    if ! dry_run=0 push_to_aur pushpkg reason >|"$tmp/push.out" 2>|"$tmp/push.err" \
        || [[ "$(git -C "$origin" rev-parse master)" != "$(git -C "$clone" rev-parse HEAD)" ]]; then
        echo "push refused a source linked to a tracked file"
        cat "$tmp/push.err"
        exit 1
    fi

    # makepkg looks a local source up by its download alias, never by the path after "::".
    printf 'pkgbase = pushpkg\n\tsource_x86_64 = alias.patch::real.patch\n\tsha256sums_x86_64 = SKIP\npkgname = pushpkg\n' >| "$clone/.SRCINFO"
    commit_files 'Aliased patch' .SRCINFO
    expect_refused 'a missing source alias' '.SRCINFO names alias.patch,'

    # The AUR reads the .SRCINFO blob: a link would hide the declarations of its target.
    printf 'pkgbase = pushpkg\npkgname = pushpkg\n' > "$clone/meta.txt"
    rm -f -- "$clone/.SRCINFO"
    ln -s meta.txt "$clone/.SRCINFO" || exit 1
    commit_files 'Linked metadata' .SRCINFO meta.txt
    expect_refused 'a linked .SRCINFO' '.SRCINFO in HEAD of'
    rm -f -- "$clone/.SRCINFO"

    # Without pkgbase, the pkgname line names the package base the HEAD metadata publishes.
    printf 'pkgname = other\n' > "$clone/.SRCINFO"
    commit_files 'Metadata for another package' .SRCINFO
    expect_refused 'a HEAD .SRCINFO naming only another pkgname' \
        "[aur-integration] .SRCINFO in HEAD of $clone publishes package base other, not the AUR package pushpkg"

    # Unpinned downloaded sources in HEAD:.SRCINFO are refused by push_to_aur (dry-run and real)
    # even when AUR_VALIDATE_BEFORE_PUSH=false, and by dry-run deploy_to_aur.
    for dl_url in "https://example.com/pushpkg-1.0.0.tar.gz" "rsync://example.com/pushpkg-1.0.0.tar.gz" "scp://example.com/pushpkg-1.0.0.tar.gz"; do
        cat >| "$clone/.SRCINFO" <<EOF
pkgbase = pushpkg
	pkgver = 1.0.0
	pkgrel = 1
	source = $dl_url
	b2sums = SKIP

pkgname = pushpkg
EOF
        commit_files "Unpinned $dl_url" .SRCINFO
        expect_refused "an unpinned $dl_url in HEAD:.SRCINFO" \
            "[aur-integration] b2sums is SKIP for downloaded source $dl_url"
        if PKGBUILD="$clone/PKGBUILD" dry_run=1 deploy_to_aur pushpkg "$clone/.SRCINFO" >|"$tmp/dry-dep.out" 2>|"$tmp/dry-dep.err" \
            || ! grep -Fq "[aur-integration] b2sums is SKIP for downloaded source $dl_url" "$tmp/dry-dep.err"; then
            echo "dry-run deploy_to_aur accepted unpinned $dl_url"
            cat "$tmp/dry-dep.err"
            exit 1
        fi
    done
    rm -f -- "$clone/.SRCINFO"

    # A split package's hook must be in the commit, not only in the checkout.
    printf 'pkgbase = pushpkg\n\tsource_x86_64 = real.patch\n\tsha256sums_x86_64 = SKIP\npkgname = pushpkg\n\npkgname = pushpkg-tools\n\tinstall = tools.install\n' > "$clone/.SRCINFO"
    printf 'post_install() { :; }\n' > "$clone/tools.install"
    commit_files 'Split hook' .SRCINFO
    expect_refused 'an untracked split hook' '.SRCINFO names tools.install,'
    # Optional validation reads the hook from the commit too.
    mkdir -p "$tmp/push-stub" || exit 1
    printf '#!/bin/sh\ncat .SRCINFO\n' > "$tmp/push-stub/makepkg"
    chmod +x "$tmp/push-stub/makepkg" || exit 1
    if PATH="$tmp/push-stub:$PATH" validate_aur_repo pushpkg "$(git -C "$clone" rev-parse HEAD)" >|"$tmp/push.out" 2>|"$tmp/push.err" \
        || ! grep -Fq 'install= file not found in AUR repository: tools.install' "$tmp/push.err"; then
        echo "validation accepted a split hook missing from the pushed commit"
        cat "$tmp/push.err"
        exit 1
    fi
    commit_files 'Track split hook' tools.install
    if ! PATH="$tmp/push-stub:$PATH" validate_aur_repo pushpkg "$(git -C "$clone" rev-parse HEAD)" >|"$tmp/push.out" 2>|"$tmp/push.err"; then
        echo "validation refused a split hook tracked in the pushed commit"
        cat "$tmp/push.err"
        exit 1
    fi

    # Validation reads the checkout, so it must hold the recipe the pushed commit carries.
    namcap() { :; }
    # Usage: expect_validation_refused <label> <error text>
    expect_validation_refused() {
        local before
        before=$(git -C "$origin" rev-parse master) || exit 1
        if PATH="$tmp/push-stub:$PATH" AUR_VALIDATE_BEFORE_PUSH=true dry_run=0 push_to_aur pushpkg reason >|"$tmp/push.out" 2>|"$tmp/push.err" \
            || ! grep -Fq -- "$2" "$tmp/push.err"; then
            echo "validated push did not refuse $1"
            cat "$tmp/push.err"
            exit 1
        fi
        [[ "$(git -C "$origin" rev-parse master)" == "$before" ]] || { echo "refusing $1 changed origin"; exit 1; }
    }
    good_pkgbuild=$(<"$clone/PKGBUILD") || exit 1
    printf 'pkgname=pushpkg\nbroken() {\n' >| "$clone/PKGBUILD"
    commit_files 'Broken recipe' PKGBUILD
    git -C "$clone" update-index --assume-unchanged -- PKGBUILD || exit 1
    printf '%s\n' "$good_pkgbuild" >| "$clone/PKGBUILD"
    expect_validation_refused 'an invalid PKGBUILD hidden by an assume-unchanged checkout copy' \
        "PKGBUILD in $clone does not match a regular file in commit"
    git -C "$clone" update-index --no-assume-unchanged -- PKGBUILD || exit 1
    commit_files 'Repair recipe' PKGBUILD
    git -C "$clone" rm -q --cached -- PKGBUILD || exit 1
    git -C "$clone" commit -qm 'Untrack recipe' || exit 1
    [[ -f "$clone/PKGBUILD" ]] || exit 1
    expect_validation_refused 'a PKGBUILD missing from the commit but present untracked' \
        "PKGBUILD in $clone does not match a regular file in commit"
    commit_files 'Track recipe' PKGBUILD

    # A commit made after validation must not be what the push publishes.
    validated=$(git -C "$clone" rev-parse HEAD) || exit 1
    eval "$(declare -f validate_aur_repo | sed '1s/^validate_aur_repo /_aur_real_validate_aur_repo /')"
    if ! (
        AUR_VALIDATE_BEFORE_PUSH=true
        PATH="$tmp/push-stub:$PATH"
        validate_aur_repo() {
            _aur_real_validate_aur_repo "$@" || return 1
            printf '# later\n' >> "$clone/PKGBUILD"
            git -C "$clone" commit -qam 'Later commit' >/dev/null
        }
        dry_run=0 push_to_aur pushpkg reason
    ) >|"$tmp/push.out" 2>|"$tmp/push.err"; then
        echo "push failed when HEAD moved during validation"
        cat "$tmp/push.err"
        exit 1
    fi
    if [[ "$(git -C "$origin" rev-parse master)" != "$validated" || "$(git -C "$clone" rev-parse HEAD)" == "$validated" ]]; then
        echo "push published a commit made after validation"
        exit 1
    fi
) || exit 1
