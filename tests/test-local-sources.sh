#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# package.local_sources: each listed file in aur/ is appended to source= after the upstream
# source, with a pinned b2sum (SKIP under --dry-run), in local, aur (release, archive,
# signed-tag) and git modes; deploy and --verify-build stage it without extra_files, aur-status
# reports an edit, doctor refuses a missing or escaping file, config validate refuses bad names,
# and clean drops only the dry-run copy. Maintainer files named like release tarballs or built
# packages survive every run's cleanup. Without the key the generated recipes are unchanged.

set -uo pipefail

if ! command -v makepkg >/dev/null 2>&1; then
    echo "test-local-sources requires a real makepkg to generate .SRCINFO" >&2
    exit 1
fi

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-local-sources.XXXXXX")" || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache" GNUPGHOME="$tmp/gnupg"
export TMPDIR="$tmp/scratch"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$TMPDIR" || exit 1
mkdir -m 700 "$GNUPGHOME" || exit 1
unset GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_SSH_COMMAND RELEASE AURGEN_LIB_DIR AURGEN_LOG AURGEN_ERROR_LOG PKGVER PKGREL
unset SRCDEST PKGDEST BUILDDIR

fail() {
    echo "FAIL: $1"
    local name
    for name in "${@:2}"; do
        [[ -f "$tmp/$name.out" ]] && { echo "--- $name stdout ---"; cat "$tmp/$name.out"; }
        [[ -f "$tmp/$name.err" ]] && { echo "--- $name stderr ---"; cat "$tmp/$name.err"; }
        [[ -f "$name" ]] && { echo "--- $name ---"; cat "$name"; }
    done
    exit 1
}

b2() {
    local sum
    sum=$(b2sum < "$1") || exit 1
    printf '%s\n' "${sum%% *}"
}

# --- Stubs -------------------------------------------------------------------------------
real_makepkg="$(command -v makepkg)"
stub="$tmp/bin"
mkdir -p "$stub" || exit 1
# curl -f exits 22 on any HTTP error; only the code written by -w marks a 404.
printf '#!/bin/bash\n[[ " $* " != *" -w "* ]] || printf "\\n404"\nexit 22\n' > "$stub/curl"
cat > "$stub/gh" <<'EOF'
#!/bin/bash
case "$1 $2" in
    "release view") exit 1 ;;
esac
exit 0
EOF
cat > "$stub/gpg" <<'EOF'
#!/bin/bash
if [[ "$*" == *--list-secret-keys* ]]; then
    exit 1
fi
if [[ "$*" == *--verify* ]]; then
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
for (( i = 0; i < ${#args[@]}; i++ )); do
    [[ "${args[$i]}" == --output ]] && printf 'sig\n' > "${args[$((i + 1))]}"
done
exit 0
EOF
# Like updpkgsums: hash every source= entry, local files from ./ and downloads from SRCDEST
# (written there first when missing, as a download would).
cat > "$stub/updpkgsums" <<'EOF'
#!/bin/bash
printf 'called\n' >> "$UPD_LOG"
[[ -f PKGBUILD ]] || exit 1
source ./PKGBUILD || exit 1
# makepkg checks install= and changelog= before it hashes anything.
[[ -z "${install:-}" || -f "$install" ]] || { echo "install file ($install) does not exist" >&2; exit 1; }
[[ -z "${changelog:-}" || -f "$changelog" ]] || { echo "changelog file ($changelog) does not exist" >&2; exit 1; }
sums=()
for entry in "${source[@]}"; do
    name="${entry%%::*}"
    if [[ "$entry" != *::* && "$entry" == *://* ]]; then
        name="${entry##*/}"
    fi
    if [[ -f "./$name" ]]; then
        file="./$name"
    else
        file="${SRCDEST:-$PWD}/$name"
        [[ -f "$file" ]] || printf 'download %s\n' "$entry" > "$file" || exit 1
    fi
    sum=$(b2sum < "$file") || exit 1
    sums+=("'${sum%% *}'")
done
sed -i "s/^b2sums=.*/b2sums=(${sums[*]})/" PKGBUILD
EOF
# Package builds are recorded with the files staged beside the PKGBUILD; --printsrcinfo goes
# to the real makepkg. --verifysource succeeds without a download.
cat > "$stub/makepkg" <<EOF
#!/bin/bash
real_makepkg=$(printf '%q' "$real_makepkg")
EOF
cat >> "$stub/makepkg" <<'EOF'
case "${1:-}" in
    -sf*|-s|-si*)
        {
            printf 'makepkg %s\n' "$*"
            printf 'cwd=%s\n' "$PWD"
            printf 'staged=%s\n' "$(LC_ALL=C ls -A | tr '\n' ' ')"
        } >> "$BUILD_LOG"
        : > "${PKGDEST:-$PWD}/stub-pkg-1-1-any.pkg.tar.zst"
        exit 0
        ;;
    --packagelist)
        printf '%s/stub-pkg-1-1-any.pkg.tar.zst\n' "${PKGDEST:-$PWD}"
        exit 0
        ;;
    --verifysource|-i) exit 0 ;;
esac
exec "$real_makepkg" "$@"
EOF
printf '#!/bin/bash\nexit 0\n' > "$stub/namcap"
chmod +x "$stub/curl" "$stub/gh" "$stub/gpg" "$stub/updpkgsums" "$stub/makepkg" "$stub/namcap"
export PATH="$stub:$PATH"
export UPD_LOG="$tmp/upd.log" BUILD_LOG="$tmp/build.log"
export TAG_SIGNER='89ABCDEF0123456789ABCDEF0123456789ABCDEF'
KEY='0123456789ABCDEF0123456789ABCDEF01234567'
: > "$UPD_LOG"
: > "$BUILD_LOG"

PATCH_BODY=$'--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-demo package\n+patched package\n'

# --- Part 1: aur mode source kinds (library entry points, as tests/test-source-kind.sh) ---

new_repo() {
    local name="$1"
    local repo="$tmp/$name"
    local origin="$tmp/remotes/$name/testuser/testpkg.git"
    mkdir -p "$repo/aur"
    git init -q --bare "$origin"
    git -C "$repo" init -q
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" remote add origin "$origin"
    printf 'all:\n\t@true\ncheck:\n\t@true\n' > "$repo/Makefile"
    printf 'demo package\n' > "$repo/README.md"
    git -C "$repo" add Makefile README.md
    git -C "$repo" commit -q -m init
    printf '%s' "$PATCH_BODY" > "$repo/aur/fix.patch"
    printf '%s\n' "$repo"
}

# Usage: write_kind_config <repo> <kind> [local_sources line]
write_kind_config() {
    printf 'package:\n  name: testpkg\n  source: %s\n' "$2" > "$1/aur/aurgen.install.yaml"
    [[ -z "${3:-}" ]] || printf '  %s\n' "$3" >> "$1/aur/aurgen.install.yaml"
}

signed_tag() {
    local repo="$1" commit tagfile tagsha
    commit="$(git -C "$repo" rev-parse HEAD)"
    tagfile="$tmp/tagobj"
    cat > "$tagfile" << EOF
object ${commit}
type commit
tag v1.0.0
tagger Test <t@example.com> 1700000000 +0000

v1.0.0

-----BEGIN PGP SIGNATURE-----

ZmFrZQ==
-----END PGP SIGNATURE-----
EOF
    tagsha="$(git -C "$repo" hash-object -t tag -w "$tagfile")"
    git -C "$repo" update-ref refs/tags/v1.0.0 "$tagsha"
}

# Usage: run_aur <repo> <dry 0|1>; output in $tmp/aur.out and $tmp/aur.err.
run_aur() {
    local repo="$1" dry="$2"
    : > "$UPD_LOG"
    (
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$repo"
        export AUR_DIR="$repo/aur"
        if (( dry )); then
            export OUT_DIR="$repo/aur/dry-run"
            mkdir -p "$OUT_DIR"
            export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        else
            export OUT_DIR="$repo/aur"
            export GPG_KEY_ID="$KEY"
        fi
        export PKGBUILD0="$OUT_DIR/PKGBUILD.0"
        export PKGBUILD="$OUT_DIR/PKGBUILD"
        export SRCINFO="$OUT_DIR/.SRCINFO"
        export PKGNAME=testpkg REPO_NAME=testpkg GH_USER=testuser
        export AURGEN_ERROR_LOG="$tmp/aur-error.log" AURGEN_LOG="$tmp/aur-out.log"
        export AURGEN_MODE=aur color_enabled=0 dry_run="$dry" no_wait=1 ascii_armor=0
        export _AURGEN_OFFLINE_DRY_RUN="$dry"
        cd "$repo" || exit 1
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config || exit 1
        gen_pkgbuild0 || exit 1
        [[ -z "${TEMPLATE_LINE:-}" ]] || printf '%s\n' "$TEMPLATE_LINE" >> "$PKGBUILD0"
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        mode_aur
    ) >"$tmp/aur.out" 2>"$tmp/aur.err"
}

expect_line() {
    grep -F -x -q -- "$2" "$1" || fail "$3: expected line '$2'" "$1" aur
}

release_url='https://github.com/testuser/testpkg/releases/download/v1.0.0/testpkg-1.0.0.tar.gz'
for kind in release archive signed-tag; do
    repo="$(new_repo "kind-$kind")"
    patch_sum=$(b2 "$repo/aur/fix.patch")
    write_kind_config "$repo" "$kind" 'local_sources: [fix.patch]'
    if [[ "$kind" == signed-tag ]]; then
        signed_tag "$repo"
    else
        git -C "$repo" tag -a v1.0.0 -m v1.0.0
    fi
    [[ "$kind" == release ]] || git -C "$repo" push -q origin refs/tags/v1.0.0 || fail "could not publish the $kind tag"

    # Dry run: SKIP for every source entry; aur/ keeps no recipe and its fix.patch.
    run_aur "$repo" 1 || fail "$kind --dry-run with local_sources failed" aur
    pkg="$repo/aur/dry-run/PKGBUILD"
    case "$kind" in
        release)
            expect_line "$pkg" "source=(\"$release_url\" \"$release_url.sig\" 'fix.patch')" "$kind dry run"
            expect_line "$pkg" 'b2sums=("SKIP" "SKIP" "SKIP")' "$kind dry run"
            ;;
        archive)
            expect_line "$pkg" "source=(\"\$pkgname-\$pkgver.tar.gz::\$url/archive/refs/tags/v\$pkgver.tar.gz\" 'fix.patch')" "$kind dry run"
            expect_line "$pkg" 'b2sums=("SKIP" "SKIP")' "$kind dry run"
            ;;
        signed-tag)
            expect_line "$pkg" "source=(\"\$pkgname::git+\$url.git#tag=v\$pkgver?signed\" 'fix.patch')" "$kind dry run"
            expect_line "$pkg" "b2sums=('SKIP' 'SKIP')" "$kind dry run"
            ;;
    esac
    cmp -s "$repo/aur/fix.patch" "$repo/aur/dry-run/fix.patch" || fail "$kind dry run did not copy fix.patch beside its PKGBUILD" aur
    [[ "$(cat "$repo/aur/fix.patch")"$'\n' == "$PATCH_BODY" ]] || fail "$kind dry run changed aur/fix.patch"
    [[ ! -e "$repo/aur/PKGBUILD" ]] || fail "$kind dry run wrote aur/PKGBUILD" "$repo/aur/PKGBUILD"
    [[ ! -s "$UPD_LOG" ]] || fail "$kind dry run ran updpkgsums" "$UPD_LOG"

    # Real run: the local file's hash is pinned.
    run_aur "$repo" 0 || fail "$kind with local_sources failed" aur
    pkg="$repo/aur/PKGBUILD"
    case "$kind" in
        release)
            expect_line "$pkg" "source=(\"$release_url\" \"$release_url.sig\" 'fix.patch')" "$kind"
            grep -Eq "^b2sums=\('[0-9a-f]{128}' '[0-9a-f]{128}' '$patch_sum'\)$" "$pkg" \
                || fail "$kind did not pin the fix.patch b2sum" "$pkg"
            ;;
        archive)
            expect_line "$pkg" "source=(\"\$pkgname-\$pkgver.tar.gz::\$url/archive/refs/tags/v\$pkgver.tar.gz\" 'fix.patch')" "$kind"
            grep -Eq "^b2sums=\('[0-9a-f]{128}' '$patch_sum'\)$" "$pkg" || fail "$kind did not pin the fix.patch b2sum" "$pkg"
            ;;
        signed-tag)
            expect_line "$pkg" "source=(\"\$pkgname::git+\$url.git#tag=v\$pkgver?signed\" 'fix.patch')" "$kind"
            expect_line "$pkg" "b2sums=('SKIP' '$patch_sum')" "$kind"
            [[ ! -s "$UPD_LOG" ]] || fail "signed-tag ran updpkgsums (it clones the tag)" "$UPD_LOG"
            ;;
    esac
    [[ "$(grep -c '^b2sums=' "$pkg")" == 1 ]] || fail "$kind wrote more than one b2sums= line" "$pkg"

    # Without the key (absent or empty) the recipe keeps its single-source form.
    for variant in absent empty; do
        if [[ "$variant" == absent ]]; then
            write_kind_config "$repo" "$kind"
        else
            write_kind_config "$repo" "$kind" 'local_sources: []'
        fi
        rm -f "$repo/aur/PKGBUILD" "$repo/aur/.SRCINFO"
        run_aur "$repo" 0 || fail "$kind without local_sources ($variant) failed" aur
        cp "$repo/aur/PKGBUILD.0" "$tmp/PKGBUILD.0.$variant"
        cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.$variant"
        grep -Fq fix.patch "$repo/aur/PKGBUILD" && fail "$kind without local_sources ($variant) listed fix.patch" "$repo/aur/PKGBUILD"
    done
    cmp -s "$tmp/PKGBUILD.0.absent" "$tmp/PKGBUILD.0.empty" || fail "$kind: local_sources: [] changed PKGBUILD.0"
    cmp -s "$tmp/PKGBUILD.absent" "$tmp/PKGBUILD.empty" || fail "$kind: local_sources: [] changed PKGBUILD"
    expect_line "$tmp/PKGBUILD.0.absent" "b2sums=('SKIP')" "$kind PKGBUILD.0 without local_sources"
    case "$kind" in
        release)
            expect_line "$tmp/PKGBUILD.0.absent" 'source=("$pkgname-$pkgver.tar.gz")' "release PKGBUILD.0 without local_sources"
            expect_line "$tmp/PKGBUILD.absent" "source=(\"$release_url\" \"$release_url.sig\")" "release without local_sources"
            ;;
        signed-tag)
            expect_line "$tmp/PKGBUILD.absent" "b2sums=('SKIP')" "signed-tag without local_sources"
            ;;
    esac
done

repo="$(new_repo signed-launcher)"
signed_tag "$repo"
write_kind_config "$repo" signed-tag 'local_sources: [testpkg]'
printf 'launcher\n' > "$repo/aur/testpkg"
run_aur "$repo" 1 || fail "signed-tag failed beside a same-name launcher" aur
pkg="$repo/aur/dry-run/PKGBUILD"
expect_line "$pkg" "source=(\"\$pkgname-src::git+\$url.git#tag=v\$pkgver?signed\" 'testpkg')" "signed-tag launcher"
expect_line "$pkg" '    cd "$srcdir/$pkgname-src"' "signed-tag checkout directory"

# A stale archive tarball left in aur/ under a remote source's filename must not be reused by
# package.source=archive, while local sources beside the recipe still hash from aur/ and the
# user's file in aur/ stays untouched.
repo="$(new_repo stale-archive)"
git -C "$repo" tag -a v1.0.0 -m v1.0.0
git -C "$repo" push -q origin refs/tags/v1.0.0
write_kind_config "$repo" archive $'local_sources: [fix.patch]\n  install: hook.install'
printf 'post_install() { :; }\n' > "$repo/aur/hook.install"
printf 'stale-v0-bytes\n' > "$repo/aur/testpkg-1.0.0.tar.gz"
stale_sum=$(b2sum < "$repo/aur/testpkg-1.0.0.tar.gz" | cut -d' ' -f1)
run_aur "$repo" 0 || fail "archive with stale tarball in aur/ failed" aur
pkg="$repo/aur/PKGBUILD"
grep -Fq "$stale_sum" "$pkg" && fail "archive reused stale aur/testpkg-1.0.0.tar.gz instead of downloading fresh" "$pkg"
grep -Eq "^b2sums=\('[0-9a-f]{128}' '$patch_sum'\)$" "$pkg" \
    || fail "archive did not pin downloaded archive and local fix.patch b2sums" "$pkg"
[[ "$(cat "$repo/aur/testpkg-1.0.0.tar.gz")" == "stale-v0-bytes" ]] \
    || fail "archive deleted or overwrote the user's aur/testpkg-1.0.0.tar.gz"
# A hand-written template may name a changelog, which makepkg also needs beside the recipe.
printf '1.0.0 first release\n' > "$repo/aur/ChangeLog"
TEMPLATE_LINE='changelog=ChangeLog' run_aur "$repo" 0 || fail "archive with changelog= failed" aur
grep -Eq "^b2sums=\('[0-9a-f]{128}' '$patch_sum'\)$" "$pkg" || fail "archive with changelog= did not pin its b2sums" "$pkg"

# A missing or escaping local source stops generation before PKGBUILD.0 is left behind.
repo="$(new_repo refuse)"
git -C "$repo" tag -a v1.0.0 -m v1.0.0
git -C "$repo" push -q origin refs/tags/v1.0.0
write_kind_config "$repo" archive 'local_sources: [missing.patch]'
run_aur "$repo" 0 && fail "a missing local source was accepted" aur
grep -Fq "local source not found: $repo/aur/missing.patch (listed in package.local_sources)" "$tmp/aur.err" \
    || fail "a missing local source was not named" aur
[[ ! -e "$repo/aur/PKGBUILD.0" ]] || fail "a missing local source left PKGBUILD.0" "$repo/aur/PKGBUILD.0"
printf 'outside\n' > "$tmp/outside.patch"
ln -s "$tmp/outside.patch" "$repo/aur/link.patch"
write_kind_config "$repo" archive 'local_sources: [link.patch]'
run_aur "$repo" 0 && fail "a local source outside the project was accepted" aur
grep -Fq "package.local_sources entry must resolve to a regular file within the project: $repo/aur/link.patch" "$tmp/aur.err" \
    || fail "a local source outside the project was not refused" aur

# A release whose tarball or signature name is a local source or extra file stops before
# it writes either, real run or dry run, and the maintainer file keeps its bytes.
repo="$(new_repo collide)"
git -C "$repo" tag -a v1.0.0 -m v1.0.0
for collide in 'testpkg-1.0.0.tar.gz local_sources' 'testpkg-1.0.0.tar.gz.sig extra_files' \
    'testpkg-1.0.0.tar.gz.asc local_sources' 'testpkg-1.0.0.tar.gz extra_files'; do
    read -r name key <<<"$collide"
    for dry in 0 1; do
        printf 'maintainer %s\n' "$name" > "$repo/aur/$name"
        maintainer_sum=$(b2 "$repo/aur/$name")
        if [[ "$key" == local_sources ]]; then
            write_kind_config "$repo" release "local_sources: [$name]"
        else
            write_kind_config "$repo" release
            printf 'aur_integration:\n  extra_files: [%s]\n' "$name" >> "$repo/aur/aurgen.install.yaml"
        fi
        run_aur "$repo" "$dry" && fail "aur (dry=$dry) accepted a $key entry named like the release file $name" aur
        grep -Fq "$name is listed in $(
            [[ "$key" == local_sources ]] && printf package.local_sources || printf aur_integration.extra_files
        )" "$tmp/aur.err" || fail "aur (dry=$dry) did not name the colliding $key entry $name" aur
        [[ "$(b2 "$repo/aur/$name")" == "$maintainer_sum" ]] || fail "aur (dry=$dry) overwrote aur/$name" aur
        for f in testpkg-1.0.0.tar.gz testpkg-1.0.0.tar.gz.sig testpkg-1.0.0.tar.gz.asc; do
            [[ "$f" == "$name" || ! -e "$repo/aur/$f" ]] || fail "aur (dry=$dry) wrote aur/$f despite the collision" aur
            [[ ! -e "$repo/aur/dry-run/$f" ]] || fail "aur (dry=$dry) wrote aur/dry-run/$f despite the collision" aur
        done
        [[ ! -e "$repo/aur/PKGBUILD" ]] || fail "aur (dry=$dry) wrote aur/PKGBUILD despite the collision" aur
        rm -f -- "$repo/aur/$name"
    done
done

# --- Part 2: the CLI on a fixture project (local, git, deploy, status, doctor, clean) ------

repo="$tmp/src"
mkdir -p "$repo"
cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$repo/"
printf 'Shipped beside the PKGBUILD.\n' > "$repo/aur/note.txt"
cp "$repo/aur/aurgen.install.yaml" "$tmp/base.yaml"
cat > "$tmp/aur.yaml" <<EOF

aur_integration:
  aur_repo_dir: $tmp/aur
  auto_push: true
  commit_message: Update to version {version}
  git_user_name: AURGen Test
  git_user_email: test@example.com
  validate_before_push: false
EOF
# Usage: write_config [package line ...]
write_config() {
    local line
    cp "$tmp/base.yaml" "$repo/aur/aurgen.install.yaml"
    for line in "$@"; do
        printf '  %s\n' "$line" >> "$repo/aur/aurgen.install.yaml"
    done
    cat "$tmp/aur.yaml" >> "$repo/aur/aurgen.install.yaml"
}
write_config 'local_sources: [note.txt]'
git -C "$repo" init -q -b master
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" add -A
git -C "$repo" commit -q -m init
git -C "$repo" tag v9.8.7
git -C "$repo" remote add origin "https://github.com/eserlxl/tmpCleaner.git"
note_sum=$(b2 "$repo/aur/note.txt")

pkg_git="linux-tmpcleaner-git"
clone="$tmp/aur/$pkg_git"
upstream="$tmp/upstream.git"
mkdir -p "$tmp/aur"
git init -q -b master "$clone"
git -C "$clone" config user.email "test@example.com"
git -C "$clone" config user.name "AURGen Test"
git init -q --bare -b master "$upstream" || exit 1
cat > "$stub/aur-ssh" <<'EOF'
#!/bin/bash
cmd="${*: -1}"
case "$cmd" in
    "git-receive-pack '/linux-tmpcleaner-git.git'"|"git-upload-pack '/linux-tmpcleaner-git.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
esac
exit 1
EOF
chmod +x "$stub/aur-ssh"
export GIT_SSH="$stub/aur-ssh" GIT_SSH_VARIANT=simple GIT_ALLOW_PROTOCOL=file:ssh AUR_FAKE_REMOTE="$upstream"
git -C "$clone" remote add origin "ssh://aur@aur.archlinux.org/$pkg_git.git" || exit 1

# Usage: run <name> <aurgen args...>; stdout and stderr go to $tmp/<name>.out and .err.
run() {
    local name="$1"
    shift
    (cd "$repo" && "$ROOT/bin/aurgen" -n "$@") >|"$tmp/$name.out" 2>|"$tmp/$name.err"
}

# config validate refuses names that are not flat files in aur/; duplicates collapse.
for entry in 'sub/note.txt' 'PKGBUILD' '.hidden' '../note.txt'; do
    write_config "local_sources: [$entry]"
    run bad-name config validate && fail "config validate accepted local_sources entry $entry" bad-name
    grep -Fq "Invalid package.local_sources entry: $entry " "$tmp/bad-name.out" "$tmp/bad-name.err" \
        || fail "config validate did not name the bad local_sources entry $entry" bad-name
done
write_config 'local_sources:' '  - note.txt' '  - note.txt'
run good-name config validate || fail "config validate refused local_sources: [note.txt]" good-name
run eff-json --json config show effective || fail "--json config show effective failed" eff-json
python3 -I - "$tmp/eff-json.out" <<'PY' || fail "--json config show effective did not report local_sources" eff-json
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["package"]["local_sources"] == ["note.txt"], doc["package"]
PY
run eff-text config show effective || fail "config show effective failed" eff-text
if ! grep -Fxq 'local_sources:' "$tmp/eff-text.out" || ! grep -Fxq '  - note.txt' "$tmp/eff-text.out"; then
    fail "config show effective did not list local_sources" eff-text
fi
write_config 'local_sources: [note.txt]'

# local --dry-run: SKIP per entry, a copy beside the dry-run PKGBUILD, aur/ untouched.
run local-dry --dry-run local || fail "local --dry-run with local_sources failed" local-dry
pkg="$repo/aur/dry-run/PKGBUILD"
expect_line "$pkg" "source=(\"linux-tmpcleaner-9.8.7.tar.gz\" 'note.txt')" "local --dry-run"
expect_line "$pkg" 'b2sums=("SKIP" "SKIP")' "local --dry-run"
cmp -s "$repo/aur/note.txt" "$repo/aur/dry-run/note.txt" || fail "local --dry-run did not copy note.txt" local-dry
[[ ! -e "$repo/aur/PKGBUILD" ]] || fail "local --dry-run wrote aur/PKGBUILD" local-dry
grep -Fq 'note.txt' "$repo/aur/dry-run/.SRCINFO" || fail "local --dry-run .SRCINFO does not list note.txt" "$repo/aur/dry-run/.SRCINFO"

# local --build-only: the hash is pinned and makepkg sees note.txt beside the PKGBUILD.
: > "$BUILD_LOG"
run local-build --build-only local || fail "local --build-only with local_sources failed" local-build
pkg="$repo/aur/PKGBUILD"
expect_line "$pkg" "source=(\"linux-tmpcleaner-9.8.7.tar.gz\" 'note.txt')" "local --build-only"
grep -Eq "^b2sums=\('[0-9a-f]{128}' '$note_sum'\)$" "$pkg" || fail "local did not pin the note.txt b2sum" "$pkg"
grep -q '^staged=.* note.txt ' "$BUILD_LOG" || fail "local build did not see note.txt beside the PKGBUILD" "$BUILD_LOG"

# git --dry-run: SKIP per entry.
run git-dry --dry-run git || fail "git --dry-run with local_sources failed" git-dry
pkg="$repo/aur/dry-run/PKGBUILD"
grep -Eq "^source=\(\"git\+https://github.com/eserlxl/tmpCleaner.git(#branch=[^\"]*)?\" 'note.txt'\)$" "$pkg" \
    || fail "git --dry-run source= does not list note.txt" "$pkg"
expect_line "$pkg" 'b2sums=("SKIP" "SKIP")' "git --dry-run"
cmp -s "$repo/aur/note.txt" "$repo/aur/dry-run/note.txt" || fail "git --dry-run did not copy note.txt" git-dry

# aurgen writes source= of a hand-written template anew. An entry that the new array lacks is named
# in every mode; the upstream source, its signature and the listed files are not.
(
    cp -a "$repo" "$tmp/hand-written"
    repo="$tmp/hand-written"
    rm -rf -- "$repo/aur/dry-run" "$repo/aur/.PKGBUILD.0.stamp"
    printf 'u demo\n' > "$repo/aur/linux-tmpcleaner.sysusers"
    cat >| "$repo/aur/PKGBUILD.0" <<'PKG'
pkgname=linux-tmpcleaner
pkgver=9.8.7
pkgrel=1
pkgdesc='Temporary file cleaner'
arch=('any')
url='https://github.com/eserlxl/tmpCleaner'
license=('GPL-3.0-or-later')
depends=('bash')
source=("$url/releases/download/v$pkgver/$pkgname-$pkgver.tar.gz"{,.sig}
        $pkgname.sysusers
        "https://example.com/words.txt" 'note.txt')
b2sums=('SKIP' 'SKIP' 'SKIP' 'SKIP' 'SKIP')
package() {
    cd "$srcdir/$pkgname-$pkgver"
    install -Dm644 "$srcdir/$pkgname.sysusers" "$pkgdir/usr/lib/sysusers.d/$pkgname.conf"
}
PKG
    for listed in 'note.txt' 'note.txt, linux-tmpcleaner.sysusers'; do
        write_config "local_sources: [$listed]"
        sed -i 's/^  source: archive$/  source: release/' "$repo/aur/aurgen.install.yaml"
        want='linux-tmpcleaner.sysusers, https://example.com/words.txt'
        [[ "$listed" == note.txt ]] || want='https://example.com/words.txt'
        for mode in local git aur; do
            run "hand-$mode" --dry-run "$mode" || fail "$mode --dry-run failed with a hand-written template" "hand-$mode"
            got="$(sed -n "s/^\[$mode\] aurgen writes source= of .*, without: \(.*\)\. List a file in .* under package.local_sources to keep it\.\$/\1/p" "$tmp/hand-$mode.out")"
            [[ "$got" == "$want" ]] || fail "$mode with local_sources [$listed] names the lost entries [$got], expected [$want]" "hand-$mode"
        done
    done
) || exit 1
! grep -Fq 'aurgen writes source=' "$tmp"/{local-dry,local-build,git-dry}.out || fail "a generated template got the warning about lost entries" local-dry git-dry

# git --deploy --verify-build: pinned offline, staged, built and committed without extra_files.
: > "$BUILD_LOG"
run git-deploy --deploy --verify-build git || fail "git --deploy --verify-build with local_sources failed" git-deploy
pkg="$repo/aur/PKGBUILD"
grep -Eq "^source=\(\"git\+https://github.com/eserlxl/tmpCleaner.git(#branch=[^\"]*)?\" 'note.txt'\)$" "$pkg" \
    || fail "git source= does not list note.txt" "$pkg"
expect_line "$pkg" "b2sums=('SKIP' '$note_sum')" "git"
grep -q '^staged=.* note.txt ' "$BUILD_LOG" || fail "--verify-build did not stage note.txt" "$BUILD_LOG"
git -C "$clone" cat-file -e HEAD:note.txt 2>/dev/null || fail "the deploy did not commit note.txt" git-deploy
[[ "$(git -C "$clone" show HEAD:note.txt)" == "$(cat "$repo/aur/note.txt")" ]] || fail "the committed note.txt differs" git-deploy

status_rc=0
run status-clean aur-status || status_rc=$?
[[ "$status_rc" == 0 ]] || fail "aur-status after the deploy exited $status_rc, expected 0" status-clean
printf 'Edited beside the PKGBUILD.\n' > "$repo/aur/note.txt"
status_rc=0
run status-edit aur-status || status_rc=$?
[[ "$status_rc" == 3 ]] || fail "aur-status with an edited local source exited $status_rc, expected 3" status-edit
if ! grep -Fq 'deploy pending' "$tmp/status-edit.out" || ! grep -Fq 'note.txt differs or is missing' "$tmp/status-edit.out"; then
    fail "aur-status did not report the edited local source as deploy pending" status-edit
fi

# A default aur-deploy regenerates .SRCINFO from the unchanged PKGBUILD, so the edited
# note.txt no longer matches its pinned b2sum: the deploy names it before copying or pushing.
clone_head=$(git -C "$clone" rev-parse HEAD)
upstream_head=$(git -C "$upstream" rev-parse master)
run deploy-edited aur-deploy && fail "aur-deploy published a local source that no longer matches its b2sum" deploy-edited
grep -Fq 'Local source note.txt does not match its b2sums entry' "$tmp/deploy-edited.err" \
    || fail "aur-deploy did not name the mismatched local source" deploy-edited
[[ "$(git -C "$clone" rev-parse HEAD)" == "$clone_head" && "$(git -C "$upstream" rev-parse master)" == "$upstream_head" ]] \
    || fail "aur-deploy committed or pushed a mismatched local source" deploy-edited
[[ -z "$(git -C "$clone" status --porcelain)" ]] || fail "aur-deploy copied files before refusing the mismatched local source" deploy-edited
# Regenerating the checksums pins the edited bytes and lets the deploy through.
run git-redeploy --deploy git || fail "git --deploy after regenerating the note.txt b2sum failed" git-redeploy
expect_line "$repo/aur/PKGBUILD" "b2sums=('SKIP' '$(b2 "$repo/aur/note.txt")')" "git redeploy"
[[ "$(git -C "$clone" show HEAD:note.txt)" == 'Edited beside the PKGBUILD.' ]] || fail "the redeploy did not commit the edited note.txt" git-redeploy
[[ "$(git -C "$upstream" rev-parse master)" == "$(git -C "$clone" rev-parse HEAD)" ]] || fail "the redeploy did not push" git-redeploy
# A standalone push checks the committed blob: a hand-made commit that edits only note.txt is refused.
printf 'Edited in the clone only.\n' > "$clone/note.txt"
git -C "$clone" commit -q -a -m 'Edit note.txt without its checksum'
upstream_head=$(git -C "$upstream" rev-parse master)
run push-edited aur-push && fail "aur-push published a committed local source that no longer matches its b2sum" push-edited
grep -Fq 'Local source note.txt does not match its b2sums entry' "$tmp/push-edited.err" \
    || fail "aur-push did not name the mismatched committed local source" push-edited
[[ "$(git -C "$upstream" rev-parse master)" == "$upstream_head" ]] || fail "aur-push pushed a mismatched local source" push-edited
git -C "$clone" reset -q --hard "$upstream_head"

# doctor refuses a missing and an escaping local source.
run doctor-ok doctor
grep -Eq 'PASS.*AUR extra files.*note\.txt' "$tmp/doctor-ok.out" || fail "doctor did not pass the local source" doctor-ok
write_config 'local_sources: [note.txt, missing.txt]'
run doctor-missing doctor && fail "doctor passed a missing local source" doctor-missing
grep -Fq "extra file not found: $repo/aur/missing.txt (listed in package.local_sources)" "$tmp/doctor-missing.out" \
    || fail "doctor did not name the missing local source" doctor-missing
ln -s "$tmp/outside.patch" "$repo/aur/link.txt"
write_config 'local_sources: [link.txt]'
run doctor-link doctor && fail "doctor passed a local source outside the project" doctor-link
grep -Fq "extra file must resolve to a regular file within the project: $repo/aur/link.txt" "$tmp/doctor-link.out" \
    || fail "doctor did not refuse the escaping local source" doctor-link
rm -f "$repo/aur/link.txt"
write_config 'local_sources: [note.txt]'

# clean removes the dry-run copy and keeps aur/note.txt.
run clean clean || fail "clean failed" clean
[[ ! -e "$repo/aur/dry-run/note.txt" ]] || fail "clean kept aur/dry-run/note.txt" clean
[[ -f "$repo/aur/note.txt" ]] || fail "clean removed aur/note.txt" clean

# A local source or extra file named like a release tarball (<pkgname>-*.tar.gz) is maintainer
# data: clean and a real run keep it, while an earlier generated release tarball still goes.
data_name=linux-tmpcleaner-data.tar.gz extra_name=linux-tmpcleaner-extra.tar.gz
printf 'local source data\n' > "$repo/aur/$data_name"
printf 'extra file data\n' > "$repo/aur/$extra_name"
data_sum=$(b2 "$repo/aur/$data_name")
extra_sum=$(b2 "$repo/aur/$extra_name")
write_config "local_sources: [$data_name]"
printf '  extra_files: [%s]\n' "$extra_name" >> "$repo/aur/aurgen.install.yaml"
stale_release() {
    printf 'old release\n' > "$repo/aur/linux-tmpcleaner-9.8.6.tar.gz"
    printf 'sig\n' > "$repo/aur/linux-tmpcleaner-9.8.6.tar.gz.sig"
}
check_kept() {
    [[ -f "$repo/aur/$data_name" && "$(b2 "$repo/aur/$data_name")" == "$data_sum" ]] \
        || fail "$1 removed or changed the local source aur/$data_name" "$2"
    [[ -f "$repo/aur/$extra_name" && "$(b2 "$repo/aur/$extra_name")" == "$extra_sum" ]] \
        || fail "$1 removed or changed the extra file aur/$extra_name" "$2"
    [[ ! -e "$repo/aur/linux-tmpcleaner-9.8.6.tar.gz" && ! -e "$repo/aur/linux-tmpcleaner-9.8.6.tar.gz.sig" ]] \
        || fail "$1 kept the earlier generated release tarball" "$2"
}
stale_release
run clean-tarball clean || fail "clean with tarball-named local sources failed" clean-tarball
check_kept clean clean-tarball
stale_release
: > "$BUILD_LOG"
run local-tarball --build-only local || fail "local with a tarball-named local source failed" local-tarball
check_kept local local-tarball
pkg="$repo/aur/PKGBUILD"
expect_line "$pkg" "source=(\"linux-tmpcleaner-9.8.7.tar.gz\" '$data_name')" "local with a tarball-named local source"
grep -Eq "^b2sums=\('[0-9a-f]{128}' '$data_sum'\)$" "$pkg" || fail "local did not pin the $data_name b2sum" "$pkg"
grep -q "^staged=.* $data_name " "$BUILD_LOG" || fail "local build did not see $data_name beside the PKGBUILD" "$BUILD_LOG"
[[ -f "$repo/aur/linux-tmpcleaner-9.8.7.tar.gz" ]] || fail "local did not write its release tarball" local-tarball

# Maintainer files stay in aur/ whichever config a run selects: with -c naming an alternate
# config that omits them, clean and a real run still keep the names the default
# aur/aurgen.install.yaml lists, and still remove the generated release tarballs.
pkg_named=linux-tmpcleaner-data.pkg.tar.gz
printf 'package-named local source\n' > "$repo/aur/$pkg_named"
pkg_named_sum=$(b2 "$repo/aur/$pkg_named")
write_config "local_sources: [$data_name, $pkg_named]"
printf '  extra_files: [%s]\n' "$extra_name" >> "$repo/aur/aurgen.install.yaml"
cat "$tmp/base.yaml" "$tmp/aur.yaml" > "$tmp/alt.yaml"
# Usage: check_alt_kept <case> <aurgen args...>
check_alt_kept() {
    local case="$1"
    shift
    stale_release
    printf 'built package\n' > "$repo/aur/linux-tmpcleaner-9.8.6-1-any.pkg.tar.zst"
    run "$case" -c "$tmp/alt.yaml" "$@" || fail "-c <alt> $* failed" "$case"
    check_kept "-c <alt> $*" "$case"
    [[ -f "$repo/aur/$pkg_named" && "$(b2 "$repo/aur/$pkg_named")" == "$pkg_named_sum" ]] \
        || fail "-c <alt> $* removed or changed the package-named local source aur/$pkg_named" "$case"
    [[ ! -e "$repo/aur/linux-tmpcleaner-9.8.6-1-any.pkg.tar.zst" ]] \
        || fail "-c <alt> $* kept the earlier built package" "$case"
}
check_alt_kept clean-alt clean
check_alt_kept local-alt --build-only local
# Only those two lists of the default config are read: a part of it the selected config
# replaces, such as an unfinished copy rule a full load refuses, does not block the run.
write_config "local_sources:" "  - $data_name" "  - $pkg_named"
printf '  extra_files: [%s]\n' "$extra_name" >> "$repo/aur/aurgen.install.yaml"
printf 'unfinished:\n  source: docs\n' >> "$repo/aur/aurgen.install.yaml"
check_alt_kept clean-alt-partial clean
check_alt_kept local-alt-partial --build-only local
# An unreadable maintainer list in the default config fails closed: with release files
# present, clean refuses before it removes anything, the recipe included.
printf 'aur_integration:\n  extra_files: [../escape.tar.gz]\n' >> "$repo/aur/aurgen.install.yaml"
stale_release
pkgbuild_sum=$(b2 "$repo/aur/PKGBUILD")
run clean-alt-bad -c "$tmp/alt.yaml" clean && fail "clean -c <alt> ran with an unreadable default config" clean-alt-bad
grep -Fq "Could not read the maintainer files in $repo/aur/aurgen.install.yaml" "$tmp/clean-alt-bad.err" \
    || fail "clean -c <alt> did not name the unreadable default config" clean-alt-bad
[[ -f "$repo/aur/$data_name" && -f "$repo/aur/$extra_name" && -f "$repo/aur/$pkg_named" ]] \
    || fail "clean -c <alt> removed maintainer files despite an unreadable default config" clean-alt-bad
[[ -f "$repo/aur/PKGBUILD" && "$(b2 "$repo/aur/PKGBUILD")" == "$pkgbuild_sum" && -f "$repo/aur/.SRCINFO" ]] \
    || fail "clean -c <alt> removed the recipe before refusing" clean-alt-bad
[[ -f "$repo/aur/linux-tmpcleaner-9.8.6.tar.gz" ]] || fail "clean -c <alt> removed release files before refusing" clean-alt-bad
rm -f -- "$repo/aur/$pkg_named" "$repo/aur/linux-tmpcleaner-9.8.6.tar.gz" "$repo/aur/linux-tmpcleaner-9.8.6.tar.gz.sig"
write_config "local_sources: [$data_name]"
printf '  extra_files: [%s]\n' "$extra_name" >> "$repo/aur/aurgen.install.yaml"

# local and git read only aur_integration.extra_files: a bad deploy-only setting blocks
# neither, with or without release files to clean up, while config validate still refuses
# it. A bad extra_files value refuses the cleanup once a release file is there to remove,
# and with nothing to remove the maintainer lists are not read at all.
clear_outputs() {
    rm -f -- "$repo/aur/linux-tmpcleaner-9.8.6.tar.gz" "$repo/aur/linux-tmpcleaner-9.8.6.tar.gz.sig" \
        "$repo/aur/linux-tmpcleaner-9.8.7.tar.gz" "$repo/aur/linux-tmpcleaner-9.8.7.tar.gz.sig" "$repo/aur/"*.pkg.tar.*
    rm -rf -- "$repo/aur/dry-run"
}
# The maintainer files are named like release tarballs, so an empty aur/ holds neither.
# Usage: run_without_release_files <case> <extra_files value> <aur_integration line> <aurgen args...>
run_without_release_files() {
    local case="$1" extra="$2" line="$3" rc
    shift 3
    clear_outputs
    mkdir -p "$tmp/held" || exit 1
    mv -- "$repo/aur/$data_name" "$repo/aur/$extra_name" "$tmp/held/" || exit 1
    write_config
    printf '  extra_files: [%s]\n  %s\n' "$extra" "$line" >> "$repo/aur/aurgen.install.yaml"
    run "$case" "$@"
    rc=$?
    mv -- "$tmp/held/$data_name" "$tmp/held/$extra_name" "$repo/aur/" || exit 1
    clear_outputs
    return "$rc"
}
for bad in 'auto_push: maybe' 'ssh_key: ~other/.ssh/aur' 'keywords: [bad;word]'; do
    for args in '--build-only local' '--dry-run local' 'git' '--dry-run git'; do
        read -ra argv <<<"$args"
        run_without_release_files bad-deploy-empty "$extra_name" "$bad" "${argv[@]}" \
            || fail "$args with aur_integration $bad and no release files failed" bad-deploy-empty
        write_config "local_sources: [$data_name]"
        printf '  extra_files: [%s]\n  %s\n' "$extra_name" "$bad" >> "$repo/aur/aurgen.install.yaml"
        stale_release
        if [[ "$args" == --dry-run* ]]; then
            # A dry run cleans aur/dry-run, so its stale release goes there.
            mkdir -p "$repo/aur/dry-run" || exit 1
            printf 'old release\n' > "$repo/aur/dry-run/linux-tmpcleaner-9.8.6.tar.gz"
        fi
        run bad-deploy-stale "${argv[@]}" || fail "$args with aur_integration $bad beside a stale release failed" bad-deploy-stale
        if [[ "$args" == --dry-run* ]]; then
            [[ ! -e "$repo/aur/dry-run/linux-tmpcleaner-9.8.6.tar.gz" ]] \
                || fail "$args with aur_integration $bad kept the stale dry-run release" bad-deploy-stale
        else
            check_kept "$args with aur_integration $bad" bad-deploy-stale
        fi
        [[ -f "$repo/aur/$data_name" && "$(b2 "$repo/aur/$data_name")" == "$data_sum" ]] \
            || fail "$args with aur_integration $bad changed the local source aur/$data_name" bad-deploy-stale
        [[ -f "$repo/aur/$extra_name" && "$(b2 "$repo/aur/$extra_name")" == "$extra_sum" ]] \
            || fail "$args with aur_integration $bad changed the extra file aur/$extra_name" bad-deploy-stale
        clear_outputs
    done
    run bad-deploy-validate config validate && fail "config validate accepted aur_integration $bad" bad-deploy-validate
done
run_without_release_files bad-extra-empty ../escape.tar.gz 'auto_push: true' --build-only git \
    || fail "git with a bad extra_files value and no release files failed" bad-extra-empty
write_config "local_sources: [$data_name]"
printf '  extra_files: [../escape.tar.gz]\n' >> "$repo/aur/aurgen.install.yaml"
for args in '--build-only local' '--build-only git'; do
    read -ra argv <<<"$args"
    stale_release
    run bad-extra-stale "${argv[@]}" && fail "$args removed release files with a bad extra_files value" bad-extra-stale
    grep -Fq 'Invalid configuration value for extra_files: ../escape.tar.gz' "$tmp/bad-extra-stale.err" \
        || fail "$args did not name the bad extra_files value" bad-extra-stale
    [[ -f "$repo/aur/linux-tmpcleaner-9.8.6.tar.gz" && -f "$repo/aur/$extra_name" ]] \
        || fail "$args removed files despite a bad extra_files value" bad-extra-stale
    clear_outputs
done
write_config "local_sources: [$data_name]"
printf '  extra_files: [%s]\n' "$extra_name" >> "$repo/aur/aurgen.install.yaml"

# A local source or extra file named exactly like this release's tarball or its signature
# would be overwritten, and cleanup and recovery both keep it, so local and aur refuse the
# run before writing anything: the maintainer file and the previous recipe stay as they were.
release_tarball=linux-tmpcleaner-9.8.7.tar.gz
pkgbuild_sum=$(b2 "$repo/aur/PKGBUILD")
srcinfo_sum=$(b2 "$repo/aur/.SRCINFO")
# Usage: check_collision <case> <name> <key> <aurgen args...>
check_collision() {
    local case="$1" name="$2" key="$3" maintainer_sum
    shift 3
    rm -f -- "$repo/aur/$release_tarball" "$repo/aur/$release_tarball.sig" "$repo/aur/$release_tarball.asc"
    printf 'maintainer file %s\n' "$name" > "$repo/aur/$name"
    maintainer_sum=$(b2 "$repo/aur/$name")
    if [[ "$key" == local_sources ]]; then
        write_config "local_sources: [$name]"
    else
        write_config
        printf '  extra_files: [%s]\n' "$name" >> "$repo/aur/aurgen.install.yaml"
    fi
    run "$case" "$@" && fail "$* accepted a $key entry named like the release file $name" "$case"
    grep -Fq "$name is listed in " "$tmp/$case.err" \
        || fail "$* did not name the colliding $key entry $name" "$case"
    [[ -f "$repo/aur/$name" && "$(b2 "$repo/aur/$name")" == "$maintainer_sum" ]] \
        || fail "$* overwrote the maintainer file aur/$name" "$case"
    [[ -f "$repo/aur/PKGBUILD" && "$(b2 "$repo/aur/PKGBUILD")" == "$pkgbuild_sum" ]] \
        || fail "$* did not restore aur/PKGBUILD" "$case"
    [[ -f "$repo/aur/.SRCINFO" && "$(b2 "$repo/aur/.SRCINFO")" == "$srcinfo_sum" ]] \
        || fail "$* did not restore aur/.SRCINFO" "$case"
    rm -f -- "$repo/aur/$name"
}
check_collision local-collide "$release_tarball" local_sources --build-only local
check_collision local-collide-dry "$release_tarball" local_sources --dry-run local
check_collision local-collide-extra "$release_tarball.sig" extra_files --build-only local
check_collision local-collide-asc "$release_tarball.asc" local_sources --build-only local
write_config

# A local source or extra file named like a built package (*.pkg.tar.*), and a package-named
# file that a local source symlink resolves to, are maintainer data too: no run's cleanup
# backs them up, so each mode keeps them while an earlier built package and its .sig go.
pkg_data=demo-data.pkg.tar.gz pkg_extra=fixture.pkg.tar.zst pkg_target=linked.pkg.tar.zst
built=linux-tmpcleaner-9.8.6-1-any.pkg.tar.zst
for name in "$pkg_data" "$pkg_extra" "$pkg_target"; do
    printf 'maintainer file %s\n' "$name" > "$repo/aur/$name"
done
ln -s "$pkg_target" "$repo/aur/linked.txt"
pkg_data_sum=$(b2 "$repo/aur/$pkg_data")
pkg_extra_sum=$(b2 "$repo/aur/$pkg_extra")
pkg_target_sum=$(b2 "$repo/aur/$pkg_target")
write_config "local_sources: [$pkg_data, linked.txt]"
printf '  extra_files: [%s]\n' "$pkg_extra" >> "$repo/aur/aurgen.install.yaml"
# Usage: check_packages_kept <case> <must-pass 0|1> <aurgen args...>
check_packages_kept() {
    local case="$1" must_pass="$2"
    shift 2
    printf 'built package\n' > "$repo/aur/$built"
    printf 'sig\n' > "$repo/aur/$built.sig"
    if ! run "$case" "$@"; then
        (( must_pass )) && fail "$* with package-named maintainer files failed" "$case"
        grep -Fq "Running in \"${*: -1}\" mode" "$tmp/$case.out" || fail "$* stopped before its cleanup" "$case"
    fi
    [[ -f "$repo/aur/$pkg_data" && "$(b2 "$repo/aur/$pkg_data")" == "$pkg_data_sum" ]] \
        || fail "$* removed or changed the local source aur/$pkg_data" "$case"
    [[ -f "$repo/aur/$pkg_extra" && "$(b2 "$repo/aur/$pkg_extra")" == "$pkg_extra_sum" ]] \
        || fail "$* removed or changed the extra file aur/$pkg_extra" "$case"
    [[ -L "$repo/aur/linked.txt" && -f "$repo/aur/$pkg_target" && "$(b2 "$repo/aur/$pkg_target")" == "$pkg_target_sum" ]] \
        || fail "$* removed or changed the local source symlink target aur/$pkg_target" "$case"
    [[ ! -e "$repo/aur/$built" && ! -e "$repo/aur/$built.sig" ]] \
        || fail "$* kept the earlier built package $built" "$case"
}
check_packages_kept clean-packages 1 clean
check_packages_kept local-packages 1 --build-only local
# Offline, aur stops at the origin tag check, after the cleanup every mode runs first.
check_packages_kept aur-packages 0 --build-only aur
check_packages_kept git-packages 1 --build-only git
rm -f -- "$repo/aur/$pkg_data" "$repo/aur/$pkg_extra" "$repo/aur/$pkg_target" "$repo/aur/linked.txt"
write_config

# A configured symlink can resolve to a release-named file in aur/, directly or through an
# intermediate release-named link: clean and a real run keep the link, every hop and the
# target, while an earlier generated release tarball still goes. A symlink cycle does not hang.
vendor=linux-tmpcleaner-vendor.tar.gz hop=linux-tmpcleaner-hop.tar.gz ext_vendor=linux-tmpcleaner-extvendor.tar.gz
printf 'vendored source\n' > "$repo/aur/$vendor"
printf 'vendored extra\n' > "$repo/aur/$ext_vendor"
vendor_sum=$(b2 "$repo/aur/$vendor")
ext_vendor_sum=$(b2 "$repo/aur/$ext_vendor")
ln -s "$vendor" "$repo/aur/$hop"
ln -s "$hop" "$repo/aur/current.tar.gz"
ln -s "../aur/$ext_vendor" "$repo/aur/extra-current.tar.gz"
ln -s linux-tmpcleaner-loop-b.tar.gz "$repo/aur/linux-tmpcleaner-loop-a.tar.gz"
ln -s linux-tmpcleaner-loop-a.tar.gz "$repo/aur/linux-tmpcleaner-loop-b.tar.gz"
# Usage: check_chain_kept <case> <aurgen args...>
check_chain_kept() {
    local case="$1"
    shift
    stale_release
    run "$case" "$@" || fail "$* with a configured symlink chain failed" "$case"
    [[ -L "$repo/aur/current.tar.gz" && -L "$repo/aur/$hop" && -f "$repo/aur/$vendor" ]] \
        || fail "$* removed the local source symlink, its hop $hop or its target $vendor" "$case"
    [[ "$(b2 "$repo/aur/current.tar.gz")" == "$vendor_sum" ]] \
        || fail "$* changed the local source symlink target $vendor" "$case"
    [[ -L "$repo/aur/extra-current.tar.gz" && "$(b2 "$repo/aur/$ext_vendor")" == "$ext_vendor_sum" ]] \
        || fail "$* removed or changed the extra file symlink target $ext_vendor" "$case"
    [[ ! -e "$repo/aur/linux-tmpcleaner-9.8.6.tar.gz" && ! -e "$repo/aur/linux-tmpcleaner-9.8.6.tar.gz.sig" ]] \
        || fail "$* kept the earlier generated release tarball beside a symlink chain" "$case"
}
write_config 'local_sources: [current.tar.gz]'
printf '  extra_files: [extra-current.tar.gz]\n' >> "$repo/aur/aurgen.install.yaml"
check_chain_kept clean-chain clean
check_chain_kept local-chain --build-only local
# A cycle among configured names ends the walk; clean neither hangs nor fails on it.
write_config 'local_sources: [current.tar.gz]'
printf '  extra_files: [extra-current.tar.gz, linux-tmpcleaner-loop-a.tar.gz]\n' >> "$repo/aur/aurgen.install.yaml"
timeout 60 bash -c 'cd "$1" && "$2/bin/aurgen" -n clean' _ "$repo" "$ROOT" >|"$tmp/clean-loop.out" 2>|"$tmp/clean-loop.err" \
    || fail "clean with a configured symlink cycle failed or hung" clean-loop
rm -f -- "$repo/aur/$vendor" "$repo/aur/$ext_vendor" "$repo/aur/$hop" "$repo/aur/current.tar.gz" \
    "$repo/aur/extra-current.tar.gz" "$repo/aur/linux-tmpcleaner-loop-a.tar.gz" "$repo/aur/linux-tmpcleaner-loop-b.tar.gz"
write_config

# A release never writes over a file cleanup keeps: the versioned tarball a configured
# current.tar.gz reaches through a link, a release-named intermediate link, or a release
# name only the default config lists under -c. local refuses before writing, the file stays
# byte-for-byte, and an isolated dry-run preview is not blocked by aur/'s maintainer files.
latest=linux-tmpcleaner-latest.tar.gz
# Usage: check_kept_collision <case> <message> <kept file> <aurgen args...>
check_kept_collision() {
    local case="$1" message="$2" kept="$3" kept_sum kept_type=f
    shift 3
    [[ -L "$repo/aur/$kept" ]] && kept_type=L
    kept_sum=$(b2 "$repo/aur/$kept")
    run "$case" "$@" && fail "$* wrote over the maintainer file aur/$kept" "$case"
    grep -Fq "$message" "$tmp/$case.err" || fail "$* did not explain the collision with aur/$kept" "$case"
    [[ -e "$repo/aur/$kept" && "$(b2 "$repo/aur/$kept")" == "$kept_sum" ]] \
        || fail "$* removed or changed the maintainer file aur/$kept" "$case"
    if [[ "$kept_type" == L ]]; then
        [[ -L "$repo/aur/$kept" ]] || fail "$* replaced the maintainer link aur/$kept" "$case"
    else
        [[ -f "$repo/aur/$kept" && ! -L "$repo/aur/$kept" ]] || fail "$* replaced the maintainer file aur/$kept" "$case"
    fi
}
printf 'maintainer copy of the current release\n' > "$repo/aur/$release_tarball"
ln -s "$release_tarball" "$repo/aur/$latest"
ln -s "$latest" "$repo/aur/current.tar.gz"
write_config 'local_sources: [current.tar.gz]'
check_kept_collision local-chain-target "$release_tarball is a file the maintainer symlink" \
    "$release_tarball" --build-only local
rm -f -- "$repo/aur/$release_tarball" "$repo/aur/$latest" "$repo/aur/current.tar.gz"
printf 'vendored source\n' > "$repo/aur/$vendor"
ln -s "$vendor" "$repo/aur/$release_tarball.asc"
ln -s "$release_tarball.asc" "$repo/aur/current.tar.gz"
check_kept_collision local-chain-hop "$release_tarball.asc is a file the maintainer symlink" \
    "$release_tarball.asc" --build-only local
[[ "$(b2 "$repo/aur/current.tar.gz")" == "$vendor_sum" ]] || fail "local changed the target behind aur/$release_tarball.asc" local-chain-hop
rm -f -- "$repo/aur/$vendor" "$repo/aur/$release_tarball.asc" "$repo/aur/current.tar.gz"
printf 'maintainer signature\n' > "$repo/aur/$release_tarball.sig"
write_config
printf '  extra_files: [%s]\n' "$release_tarball.sig" >> "$repo/aur/aurgen.install.yaml"
check_kept_collision local-default-only "$release_tarball.sig is listed in aur_integration.extra_files of $repo/aur/aurgen.install.yaml" \
    "$release_tarball.sig" -c "$tmp/alt.yaml" --build-only local
run local-default-dry -c "$tmp/alt.yaml" --dry-run local \
    || fail "-c <alt> --dry-run local refused over a maintainer file outside aur/dry-run" local-default-dry
[[ -f "$repo/aur/dry-run/$release_tarball" ]] || fail "-c <alt> --dry-run local did not write its preview tarball" local-default-dry
rm -f -- "$repo/aur/$release_tarball.sig"
rm -rf -- "$repo/aur/dry-run"
write_config
run local-noncollide -c "$tmp/alt.yaml" --build-only local || fail "-c <alt> local without a collision failed" local-noncollide
[[ -f "$repo/aur/$release_tarball" ]] || fail "-c <alt> local without a collision did not write its tarball" local-noncollide
write_config

echo "PASS: package.local_sources in source=, checksums, deploy, status, doctor, config and clean"
