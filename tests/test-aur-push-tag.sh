#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen --push-tag aur: the local release tag reaches the remote (as the same tag object,
# without --force) before gh release create, and never on a dry run or a refused run.

# shellcheck source-path=SCRIPTDIR
set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
if ! tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-push-tag.XXXXXX")" || [[ -z "$tmp" || ! -d "$tmp" ]]; then
    echo "Failed to create temporary directory" >&2
    exit 1
fi
trap 'rm -rf -- "$tmp"' EXIT
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
unset RELEASE AURGEN_LIB_DIR AURGEN_PUSH_TAG AURGEN_PUSH_TAG_CLI AURGEN_CONFIG_FILE GH_USER REPO_NAME DRY_RUN
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache" GNUPGHOME="$tmp/gnupg" TMPDIR="$tmp/tmp"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "$TMPDIR" || exit 1
mkdir -m 700 "$GNUPGHOME" || exit 1
# shellcheck source=test-aur-upload.sh
source "$ROOT/tests/test-aur-upload.sh" || exit 1

fail() {
    printf '%s\n' "$1" >&2
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat -- "$2" >&2
    fi
    exit 1
}

# Succeed when the bare repository $1 holds refs/tags/$2.
remote_has_tag() {
    git -C "$1" rev-parse -q --verify "refs/tags/$2" >/dev/null
}

new_repo() {
    local repo="$1"
    mkdir -p "$repo/bin" || return 1
    git -C "$repo" init -q -b main || return 1
    git -C "$repo" config user.email "t@example.com" || return 1
    git -C "$repo" config user.name "t" || return 1
    printf '#!/bin/sh\necho ok\n' > "$repo/bin/demo" || return 1
    chmod +x "$repo/bin/demo" || return 1
    git -C "$repo" add bin/demo || return 1
    git -C "$repo" commit -q -m init || return 1
}

# --- aur_upload_assets: the release-mode push ----------------------------------------

bare="$tmp/origin.git"
repo="$tmp/repo"
git init -q --bare "$bare" || exit 1
new_repo "$repo" || exit 1
git -C "$repo" remote add origin "$bare" || exit 1
git -C "$repo" tag -a v1.0.0 -m 'release 1.0.0' || exit 1
tag_oid=$(git -C "$repo" rev-parse refs/tags/v1.0.0) || exit 1

stub="$tmp/bin"
mkdir -p "$stub" || exit 1
install_release_gh "$stub/gh-release" || exit 1
# Record what the remote held when gh release create ran, then act as the release model.
cat > "$stub/gh" <<'EOF'
#!/bin/bash
if [[ "${1:-} ${2:-}" == "release create" ]]; then
    git -C "$PUSH_TAG_BARE" cat-file -t "refs/tags/$3" >> "$GH_LOG.remote-at-create" 2>/dev/null \
        || echo missing >> "$GH_LOG.remote-at-create"
fi
exec "${0%/*}/gh-release" "$@"
EOF
printf '#!/bin/bash\n[[ " $* " != *" -w "* ]] || printf "\\n404"\nexit 22\n' > "$stub/curl" || exit 1
chmod +x "$stub/gh" "$stub/curl" || exit 1

export GH_STATE="$tmp/remote" GH_LOG="$tmp/gh.log" PUSH_TAG_BARE="$bare"
asset_dir="$tmp/assets"
mkdir -p "$GH_STATE" "$asset_dir" || exit 1
printf 'archive\n' > "$asset_dir/demo-1.0.0.tar.gz" || exit 1
printf 'signature\n' > "$asset_dir/demo-1.0.0.tar.gz.sig" || exit 1

reset_remote() {
    rm -rf -- "$GH_STATE" "$bare"
    mkdir -p "$GH_STATE" || return 1
    git init -q --bare "$bare" || return 1
    : > "$GH_LOG"
    : > "$GH_LOG.actions"
    : > "$GH_LOG.remote-at-create"
}

# Run aur_upload_assets for v1.0.0 in a child with the push-tag inputs given as env assignments.
run_upload() {
    local recipe="${RECIPE:-:}"
    (
        export PATH="$stub:$PATH"
        export PROJECT_ROOT="$repo" LIB_INSTALL_DIR="$ROOT/lib" GH_USER=example REPO_NAME=demo PKGNAME=demo
        export AUR_DIR="$asset_dir" OUT_DIR="$asset_dir" PKGVER=1.0.0 RELEASE_TAG=v1.0.0
        export TARBALL=demo-1.0.0.tar.gz
        export TARBALL_URL="https://github.com/example/demo/releases/download/v1.0.0/$TARBALL"
        export AURGEN_ERROR_LOG="$tmp/err.log" AURGEN_LOG="$tmp/out.log" color_enabled=0 DEBUG_LEVEL=0
        export asset_exists=0 dry_run=0
        unset ascii_armor
        cd "$repo" || exit 1
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        failing_recipe() { echo "recipe check failed" >&2; return 1; }
        if [[ -z "${REUSE:-}" ]]; then
            aur_upload_assets demo "$recipe"
        else
            # shellcheck disable=SC2034 # Read by _aur_publish_release_assets
            repo_name=demo
            asset_exists() { return 0; }
            aur_verify_published_assets() { [[ "$REUSE" != differs ]]; }
            _aur_publish_release_assets "$recipe"
        fi
    ) > "$tmp/upload.out" 2> "$tmp/upload.err" < /dev/null
}

# 1. --push-tag pushes the annotated tag object before the release is created.
reset_remote || exit 1
AURGEN_PUSH_TAG_CLI=1 run_upload || fail "--push-tag upload failed" "$tmp/upload.err"
remote_has_tag "$bare" v1.0.0 || fail "--push-tag did not push v1.0.0" "$tmp/upload.err"
[[ "$(git -C "$bare" rev-parse refs/tags/v1.0.0)" == "$tag_oid" ]] \
    || fail "--push-tag pushed another object than the local tag" "$tmp/upload.err"
[[ "$(git -C "$bare" cat-file -t refs/tags/v1.0.0)" == tag ]] \
    || fail "--push-tag did not keep the annotated tag object" "$tmp/upload.err"
[[ "$(< "$GH_LOG.remote-at-create")" == tag ]] \
    || fail "gh release create ran before the tag object reached the remote" "$GH_LOG.remote-at-create"
grep -F -q "AURGEN_PUSH_TAG=1: pushing tag v1.0.0 to origin" "$tmp/upload.out" \
    || fail "--push-tag did not log the push" "$tmp/upload.out"

# 2. A failed gh login leaves the remote untouched.
reset_remote || exit 1
if AURGEN_PUSH_TAG_CLI=1 GH_AUTH_FAIL=1 run_upload; then
    fail "--push-tag upload succeeded without gh login" "$tmp/upload.out"
fi
! remote_has_tag "$bare" v1.0.0 || fail "--push-tag pushed although gh is not logged in" "$tmp/upload.err"

# 3. A failed recipe check leaves the remote untouched.
reset_remote || exit 1
if AURGEN_PUSH_TAG_CLI=1 RECIPE=failing_recipe run_upload; then
    fail "--push-tag upload succeeded with a failing recipe check" "$tmp/upload.out"
fi
grep -F -q "recipe check failed" "$tmp/upload.err" || fail "the failing recipe did not run" "$tmp/upload.err"
! remote_has_tag "$bare" v1.0.0 || fail "--push-tag pushed although the recipe check failed" "$tmp/upload.err"
release_write_attempted && fail "a failed recipe check still wrote the release" "$GH_LOG"

# 4. A remote tag on another commit stops the run without --force and without a release.
reset_remote || exit 1
git -C "$repo" commit -q --allow-empty -m other || exit 1
git -C "$repo" push -q "$bare" HEAD:refs/tags/v1.0.0 || exit 1
other_oid=$(git -C "$bare" rev-parse refs/tags/v1.0.0) || exit 1
if AURGEN_PUSH_TAG_CLI=1 run_upload; then
    fail "--push-tag accepted a remote tag on another commit" "$tmp/upload.out"
fi
grep -F -q "Tag v1.0.0 on origin does not match the local commit" "$tmp/upload.err" \
    || fail "--push-tag did not name the mismatched remote tag" "$tmp/upload.err"
[[ "$(git -C "$bare" rev-parse refs/tags/v1.0.0)" == "$other_oid" ]] || fail "--push-tag rewrote the remote tag"
grep -q '^release create ' "$GH_LOG" && fail "a mismatched remote tag still created the release" "$GH_LOG"

# 5. Without --push-tag, release mode never pushes, even with AURGEN_PUSH_TAG=1.
for push_env in "" 1; do
    reset_remote || exit 1
    AURGEN_PUSH_TAG="$push_env" run_upload || fail "default upload failed (AURGEN_PUSH_TAG='$push_env')" "$tmp/upload.err"
    ! remote_has_tag "$bare" v1.0.0 || fail "release upload pushed without --push-tag (AURGEN_PUSH_TAG='$push_env')"
    grep -q '^release create v1.0.0 ' "$GH_LOG" || fail "default upload did not create the release" "$GH_LOG"
done

# 6. Finding 4: without --push-tag, a remote tag on another commit stops upload AND asset reuse;
# when the remote cannot be asked, release mode keeps today's behavior.
reset_remote || exit 1
git -C "$repo" push -q "$bare" HEAD:refs/tags/v1.0.0 || exit 1
mkdir -p "$GH_STATE/v1.0.0/assets" || exit 1
echo false > "$GH_STATE/v1.0.0/draft"
if run_upload; then
    fail "default upload accepted a remote tag on another commit" "$tmp/upload.out"
fi
grep -F -q "Tag v1.0.0 on origin does not match the local commit" "$tmp/upload.err" \
    || fail "default upload did not name the mismatched remote tag" "$tmp/upload.err"
release_write_attempted && fail "default upload wrote assets despite mismatched remote tag" "$GH_LOG"

cp "$asset_dir/demo-1.0.0.tar.gz" "$asset_dir/demo-1.0.0.tar.gz.sig" "$GH_STATE/v1.0.0/assets/" || exit 1
if run_upload; then
    fail "default reuse accepted a remote tag on another commit" "$tmp/upload.out"
fi
grep -F -q "Tag v1.0.0 on origin does not match the local commit" "$tmp/upload.err" \
    || fail "default reuse did not name the mismatched remote tag" "$tmp/upload.err"

# With --push-tag when assets already exist (reused): mismatched tag refuses, missing tag pushes,
# unreachable remote fails with today's message.
if AURGEN_PUSH_TAG_CLI=1 run_upload; then
    fail "--push-tag reuse accepted a remote tag on another commit" "$tmp/upload.out"
fi
grep -F -q "Tag v1.0.0 on origin does not match the local commit" "$tmp/upload.err" \
    || fail "--push-tag reuse did not name the mismatched remote tag" "$tmp/upload.err"

reset_remote || exit 1
mkdir -p "$GH_STATE/v1.0.0/assets" || exit 1
echo false > "$GH_STATE/v1.0.0/draft"
cp "$asset_dir/demo-1.0.0.tar.gz" "$asset_dir/demo-1.0.0.tar.gz.sig" "$GH_STATE/v1.0.0/assets/" || exit 1
# A published pair that differs from the local one, or a failed recipe check, pushes nothing.
if REUSE=differs AURGEN_PUSH_TAG_CLI=1 run_upload; then
    fail "--push-tag reuse accepted a published pair that differs" "$tmp/upload.out"
fi
! remote_has_tag "$bare" v1.0.0 || fail "--push-tag pushed although the published pair differs" "$tmp/upload.err"
if REUSE=1 RECIPE=failing_recipe AURGEN_PUSH_TAG_CLI=1 run_upload; then
    fail "--push-tag reuse succeeded with a failing recipe check" "$tmp/upload.out"
fi
! remote_has_tag "$bare" v1.0.0 || fail "--push-tag reuse pushed although the recipe check failed" "$tmp/upload.err"
REUSE=1 AURGEN_PUSH_TAG_CLI=1 run_upload || fail "--push-tag reuse failed to push a missing remote tag" "$tmp/upload.err"
remote_has_tag "$bare" v1.0.0 || fail "--push-tag reuse did not push missing tag v1.0.0" "$tmp/upload.err"
[[ "$(git -C "$bare" rev-parse refs/tags/v1.0.0)" == "$tag_oid" ]] \
    || fail "--push-tag reuse pushed the wrong tag object"

# Unreachable remote: default release mode keeps today's behavior; --push-tag reports the error.
git -C "$repo" remote set-url origin "$tmp/no-such-remote.git" || exit 1
run_upload || fail "default reuse failed when origin could not be asked" "$tmp/upload.err"
if REUSE=1 AURGEN_PUSH_TAG_CLI=1 run_upload; then
    fail "--push-tag reuse succeeded when origin could not be asked" "$tmp/upload.out"
fi
grep -F -q "Could not check origin for tag v1.0.0" "$tmp/upload.err" \
    || fail "--push-tag reuse did not keep the unreachable-remote message" "$tmp/upload.err"
git -C "$repo" remote set-url origin "$bare" || exit 1

# --- aur_check_push_tag and the release archive -----------------------------------

# Run a lib/modes/aur.sh function in a child for $repo with dry_run=$DRY.
run_lib() {
    (
        export PATH="$stub:$PATH"
        export PROJECT_ROOT="$repo" LIB_INSTALL_DIR="$ROOT/lib" GH_USER=example REPO_NAME=demo PKGNAME=demo
        export AURGEN_ERROR_LOG="$tmp/err.log" AURGEN_LOG="$tmp/out.log" color_enabled=0 DEBUG_LEVEL=0
        export dry_run="${DRY:-0}" PKGVER="${PKGVER:-1.0.0}"
        cd "$repo" || exit 1
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        # shellcheck disable=SC2034 # Read by the functions of lib/modes/aur.sh
        select_gpg_key() { GPG_KEY_ID=TESTKEY; }
        aur_create_tarball() { echo "tarball $1" >> "$tmp/tarball.log"; printf 'x\n' >| "$2"; }
        _aur_sign_tarball() { echo "signed" >> "$tmp/tarball.log"; printf 's\n' >| "$1"; }
        # shellcheck disable=SC2034 # Read by the functions of lib/modes/aur.sh
        out="$asset_dir" repo_name=demo RELEASE_TAG="" RELEASE_COMMIT="" TARBALL_URL=""
        TARBALL="demo-${PKGVER}.tar.gz"
        "$@"
    ) > "$tmp/lib.out" 2> "$tmp/lib.err" < /dev/null
}

# A dry run names the push and leaves the remote alone; a real run stays silent here.
reset_remote || exit 1
DRY=1 run_lib aur_check_push_tag v1.0.0 || fail "dry-run aur_check_push_tag failed" "$tmp/lib.err"
grep -F -q "(dry run) Would push tag v1.0.0 to origin" "$tmp/lib.out" || fail "dry run did not preview the push" "$tmp/lib.out"
! remote_has_tag "$bare" v1.0.0 || fail "a dry run pushed the tag"
DRY=0 run_lib aur_check_push_tag v1.0.0 || fail "aur_check_push_tag failed for a valid local tag" "$tmp/lib.err"
grep -F -q "Would push" "$tmp/lib.out" "$tmp/lib.err" && fail "a real run printed the dry-run preview" "$tmp/lib.out"

# A missing local tag and a tag that does not peel to a commit are refused.
if DRY=1 run_lib aur_check_push_tag v9.9.9; then fail "aur_check_push_tag accepted a missing tag"; fi
grep -F -q -- "--push-tag: no local tag v9.9.9" "$tmp/lib.err" || fail "missing tag was not named" "$tmp/lib.err"
blob_oid=$(git -C "$repo" rev-parse HEAD:bin/demo) || exit 1
git -C "$repo" update-ref refs/tags/v8.0.0 "$blob_oid" || exit 1
if DRY=1 run_lib aur_check_push_tag v8.0.0; then fail "aur_check_push_tag accepted a blob tag"; fi
grep -F -q "Local tag v8.0.0 does not point to a commit" "$tmp/lib.err" || fail "blob tag was not refused" "$tmp/lib.err"
grep -F -q "Would push" "$tmp/lib.out" "$tmp/lib.err" && fail "a refused tag still previewed the push" "$tmp/lib.out"

# Release archive: --push-tag refuses a missing local tag before the tarball or signature.
: > "$tmp/tarball.log"
if AURGEN_PUSH_TAG_CLI=1 PKGVER=2.0.0 run_lib _aur_prepare_release_archive; then
    fail "--push-tag release archive fell back to HEAD" "$tmp/lib.out"
fi
grep -F -q -- "--push-tag: no local tag v2.0.0 or 2.0.0" "$tmp/lib.err" || fail "missing release tag was not named" "$tmp/lib.err"
[[ ! -s "$tmp/tarball.log" ]] || fail "--push-tag made a tarball or signature without a tag" "$tmp/tarball.log"
grep -F -q "using HEAD" "$tmp/lib.out" "$tmp/lib.err" && fail "--push-tag still warned about the HEAD fallback" "$tmp/lib.err"

# Without --push-tag the HEAD fallback stays (an inherited AURGEN_PUSH_TAG=1 does not change it).
: > "$tmp/tarball.log"
AURGEN_PUSH_TAG=1 PKGVER=2.0.0 DRY=1 run_lib _aur_prepare_release_archive || fail "default release archive failed" "$tmp/lib.err"
grep -F -q "No tag found for version 2.0.0, using HEAD" "$tmp/lib.out" "$tmp/lib.err" \
    || fail "default release archive lost the HEAD fallback" "$tmp/lib.err"

# A --push-tag dry run with the local tag previews the push and leaves the remote alone.
reset_remote || exit 1
: > "$tmp/tarball.log"
AURGEN_PUSH_TAG_CLI=1 DRY=1 run_lib _aur_prepare_release_archive || fail "--push-tag dry-run release archive failed" "$tmp/lib.err"
grep -F -q "(dry run) Would push tag v1.0.0 to origin" "$tmp/lib.out" || fail "release dry run did not preview the push" "$tmp/lib.out"
! remote_has_tag "$bare" v1.0.0 || fail "a release dry run pushed the tag"
: > "$GH_LOG"
AURGEN_PUSH_TAG_CLI=1 DRY=0 run_lib _aur_prepare_release_archive || fail "--push-tag release archive failed" "$tmp/lib.err"
grep -F -q "Would push" "$tmp/lib.out" "$tmp/lib.err" && fail "a real release archive printed the dry-run preview" "$tmp/lib.out"
! remote_has_tag "$bare" v1.0.0 || fail "the release archive pushed before gh login and the recipe check"

# A local bare tag keeps its name even when a remote v-prefixed release exists on another
# commit; archiving from HEAD still adopts that remote release.
prepare_and_report() {
    _aur_prepare_release_archive || return 1
    printf 'tag=%s\nurl=%s\n' "$RELEASE_TAG" "$TARBALL_URL"
}
bare_tag_repo="$tmp/bare-tag-repo"
new_repo "$bare_tag_repo" || exit 1
git -C "$bare_tag_repo" tag -a 1.0.0 -m 'release 1.0.0' || exit 1
bare_tag_commit=$(git -C "$bare_tag_repo" rev-parse 'refs/tags/1.0.0^{commit}') || exit 1
for push_cli in 0 1; do
    for dry in 0 1; do
        reset_remote || exit 1
        mkdir -p "$GH_STATE/v1.0.0/assets" || exit 1
        : > "$tmp/tarball.log"
        repo="$bare_tag_repo" AURGEN_PUSH_TAG_CLI="$push_cli" DRY="$dry" run_lib prepare_and_report \
            || fail "bare-tag release archive failed (--push-tag=$push_cli dry=$dry)" "$tmp/lib.err"
        label="(--push-tag=$push_cli dry=$dry)"
        grep -Fxq "tarball $bare_tag_commit" "$tmp/tarball.log" || fail "bare-tag archive did not use tag 1.0.0 $label" "$tmp/tarball.log"
        grep -Fxq "tag=1.0.0" "$tmp/lib.out" || fail "bare tag 1.0.0 switched to the remote v1.0.0 release $label" "$tmp/lib.out"
        grep -Fxq "url=https://github.com/example/demo/releases/download/1.0.0/demo-1.0.0.tar.gz" "$tmp/lib.out" \
            || fail "TARBALL_URL does not name release 1.0.0 $label" "$tmp/lib.out"
        if [[ "$push_cli" == 1 && "$dry" == 1 ]]; then
            grep -F -q "(dry run) Would push tag 1.0.0 to origin" "$tmp/lib.out" \
                || fail "--push-tag dry run did not preview the bare tag" "$tmp/lib.out"
        fi
    done
done
reset_remote || exit 1
mkdir -p "$GH_STATE/v3.0.0/assets" || exit 1
repo="$bare_tag_repo" PKGVER=3.0.0 DRY=0 run_lib prepare_and_report || fail "HEAD release archive failed" "$tmp/lib.err"
grep -Fxq "tag=v3.0.0" "$tmp/lib.out" || fail "a HEAD archive lost the remote v3.0.0 release" "$tmp/lib.out"
grep -Fxq "url=https://github.com/example/demo/releases/download/v3.0.0/demo-3.0.0.tar.gz" "$tmp/lib.out" \
    || fail "TARBALL_URL does not name release v3.0.0" "$tmp/lib.out"

# --- bin/aurgen ----------------------------------------------------------------------

export AURGEN_LOG="$tmp/cli.log" AURGEN_ERROR_LOG="$tmp/cli-error.log"
usage_out="$("$ROOT/bin/aurgen" --usage 2>&1)" || fail "--usage failed"
grep -F -q -- "--push-tag" <<< "$usage_out" || fail "--usage is missing --push-tag"
help_out="$("$ROOT/bin/aurgen" --help 2>&1)" || fail "--help failed"
grep -F -q -- "--push-tag" <<< "$help_out" || fail "--help is missing --push-tag"

for bad_mode in local git aur-init aur-deploy aur-push aur-pull aur-status doctor clean recover test lint golden config; do
    bad_repo="$tmp/refused-$bad_mode"
    mkdir -p "$bad_repo" || exit 1
    git -C "$bad_repo" init -q -b main || exit 1
    git -C "$bad_repo" remote add origin "https://github.com/example/push-tag-demo.git" || exit 1
    if (cd "$bad_repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --push-tag "$bad_mode") </dev/null >|"$tmp/refused.out" 2>|"$tmp/refused.err"; then
        fail "--push-tag was accepted with $bad_mode" "$tmp/refused.out"
    fi
    grep -F -q -- "--push-tag is only valid with aur" "$tmp/refused.err" || fail "--push-tag refusal missing for $bad_mode" "$tmp/refused.err"
    [[ ! -e "$bad_repo/aur" ]] || fail "--push-tag refusal created aur/ for $bad_mode"
done

# End-to-end dry runs: pushes would go to a local bare repository (pushurl), so a dry run
# that pushed by mistake is visible; GIT_ALLOW_PROTOCOL=file blocks any GitHub fetch.
cli_bare="$tmp/cli-origin.git"
cli_repo="$tmp/cli-repo"
git init -q --bare "$cli_bare" || exit 1
new_repo "$cli_repo" || exit 1
git -C "$cli_repo" remote add origin "https://github.com/example/push-tag-demo.git" || exit 1
git -C "$cli_repo" config remote.origin.pushurl "$cli_bare" || exit 1
cli_stub="$tmp/cli-bin"
mkdir -p "$cli_stub" || exit 1
printf '#!/bin/bash\nexit 0\n' > "$cli_stub/makepkg"
printf '#!/bin/bash\nexit 0\n' > "$cli_stub/updpkgsums"
printf '#!/bin/bash\n[[ " $* " != *" -w "* ]] || printf "\\n404"\nexit 22\n' > "$cli_stub/curl"
printf '#!/bin/bash\necho "gh $*" >> "%s"\nexit 1\n' "$tmp/cli-gh.log" > "$cli_stub/gh"
chmod +x "$cli_stub/makepkg" "$cli_stub/updpkgsums" "$cli_stub/curl" "$cli_stub/gh" || exit 1

run_cli() {
    (cd "$cli_repo" && PATH="$cli_stub:$PATH" GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN "$ROOT/bin/aurgen" -n "$@") \
        </dev/null >|"$tmp/cli.out" 2>|"$tmp/cli.err"
}

# No local tag: --push-tag stops; an inherited AURGEN_PUSH_TAG_CLI=1 without the flag does not.
if run_cli --push-tag --dry-run aur; then fail "--push-tag --dry-run aur accepted a missing tag" "$tmp/cli.err"; fi
grep -F -q -- "--push-tag: no local tag v1.0.0 or 1.0.0" "$tmp/cli.err" || fail "CLI did not name the missing tag" "$tmp/cli.err"
AURGEN_PUSH_TAG_CLI=1 run_cli --dry-run aur || fail "an inherited AURGEN_PUSH_TAG_CLI=1 changed a default dry run" "$tmp/cli.err"
grep -F -q "No tag found for version 1.0.0, using HEAD" "$tmp/cli.err" "$tmp/cli.out" "$AURGEN_LOG" \
    || fail "default dry run lost the HEAD fallback" "$tmp/cli.err"
grep -F -q "Would push" "$tmp/cli.err" "$tmp/cli.out" && fail "an inherited AURGEN_PUSH_TAG_CLI=1 enabled --push-tag" "$tmp/cli.err"

git -C "$cli_repo" tag -a v1.0.0 -m 'release 1.0.0' || exit 1
run_cli --push-tag --dry-run aur || fail "--push-tag --dry-run aur failed" "$tmp/cli.err"
grep -F -q "(dry run) Would push tag v1.0.0 to origin" "$tmp/cli.err" "$tmp/cli.out" \
    || fail "--push-tag --dry-run aur did not preview the push" "$tmp/cli.err"
! remote_has_tag "$cli_bare" v1.0.0 || fail "--push-tag --dry-run aur pushed the tag"

# archive previews the push from the same local tag.
printf 'package:\n  source: archive\n' > "$cli_repo/aur/aurgen.install.yaml" || exit 1
run_cli --push-tag --dry-run aur || fail "--push-tag --dry-run aur (archive) failed" "$tmp/cli.err"
grep -F -q "(dry run) Would push tag v1.0.0 to origin" "$tmp/cli.err" "$tmp/cli.out" \
    || fail "archive --push-tag --dry-run did not preview the push" "$tmp/cli.err"
! remote_has_tag "$cli_bare" v1.0.0 || fail "archive --push-tag --dry-run pushed the tag"

echo "test-aur-push-tag: OK"
