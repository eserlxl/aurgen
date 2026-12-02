#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -uo pipefail

if ! command -v makepkg >/dev/null 2>&1; then
    echo "test-deploy-e2e requires a real makepkg to generate .SRCINFO" >&2
    exit 1
fi

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-deploy-e2e.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" GNUPGHOME="$tmp/gnupg"
export TMPDIR="$tmp" XDG_CACHE_HOME="$tmp/cache"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
mkdir -m 700 "$GNUPGHOME"
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LOG AURGEN_ERROR_LOG AURGEN_LIB_DIR AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CHROOT_DIR AURGEN_CONFIG_FILE GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO

fail() {
    echo "$1"
    if [[ -f "$tmp/git.err" ]]; then
        echo "--- git stderr ---"
        cat "$tmp/git.err"
    fi
    if [[ -f "$tmp/deploy.err" ]]; then
        echo "--- deploy stderr ---"
        cat "$tmp/deploy.err"
    fi
    if [[ -f "$tmp/bad.err" ]]; then
        echo "--- bad deploy stderr ---"
        cat "$tmp/bad.err"
    fi
    if [[ -f "$tmp/dry.err" ]]; then
        echo "--- dry-run stderr ---"
        cat "$tmp/dry.err"
    fi
    if [[ -f "$tmp/dry.out" ]]; then
        echo "--- dry-run stdout ---"
        cat "$tmp/dry.out"
    fi
    if [[ -f "$tmp/handdry.err" ]]; then
        echo "--- hand-edit dry-run stderr ---"
        cat "$tmp/handdry.err"
    fi
    if [[ -f "$tmp/handdry.out" ]]; then
        echo "--- hand-edit dry-run stdout ---"
        cat "$tmp/handdry.out"
    fi
    if [[ -f "$tmp/hand.err" ]]; then
        echo "--- hand-edit deploy stderr ---"
        cat "$tmp/hand.err"
    fi
    if [[ -f "$tmp/hand.out" ]]; then
        echo "--- hand-edit deploy stdout ---"
        cat "$tmp/hand.out"
    fi
    if [[ -f "$tmp/deploygit.err" ]]; then
        echo "--- deploy-git stderr ---"
        cat "$tmp/deploygit.err"
    fi
    if [[ -f "$tmp/deploygit.out" ]]; then
        echo "--- deploy-git stdout ---"
        cat "$tmp/deploygit.out"
    fi
    if [[ -f "$tmp/local.err" ]]; then
        echo "--- deploy local stderr ---"
        cat "$tmp/local.err"
    fi
    exit 1
}

# A locally installed makepkg can hide a missing packaging environment in CI.
awk '
    /^  [[:alnum:]_-]+:/ { test_job = ($1 == "test:") }
    test_job && /^    container:/ && $2 == "archlinux:base-devel" { has_makepkg = 1 }
    END { exit !has_makepkg }
' "$ROOT/.github/workflows/test.yml" || fail "Functional CI is missing the Arch base-devel image that supplies makepkg"

stub="$tmp/bin"
mkdir -p "$stub"
printf '#!/bin/bash\nexit 0\n' > "$stub/gh"
printf '#!/bin/bash\nexit 1\n' > "$stub/gpg"
printf '#!/bin/bash\nexit 1\n' > "$stub/curl"
chmod +x "$stub/gh" "$stub/gpg" "$stub/curl"

repo="$tmp/src"
mkdir -p "$repo"
cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$repo/"
cat >> "$repo/aur/aurgen.install.yaml" << EOF

aur_integration:
  aur_repo_dir: $tmp/aur
  auto_push: false
  commit_message: Update to version {version}
  git_user_name: AURGen Test
  git_user_email: test@example.com
  validate_before_push: false
EOF

# A plain .gitattributes without an aurgen block: the real CLI (errexit, pipefail) must add the block and go on.
printf '* text=auto\n' >| "$repo/.gitattributes"
git -C "$repo" init -q -b master
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" config commit.gpgsign false
git -C "$repo" config tag.gpgsign false
git -C "$repo" add -A
git -C "$repo" commit -q -m init
git -C "$repo" tag v9.8.7
git -C "$repo" remote add origin "https://github.com/eserlxl/tmpCleaner.git"

aur_root="$tmp/aur"
git_pkg="$aur_root/linux-tmpcleaner-git"
release_pkg="$aur_root/linux-tmpcleaner"
for dest in "$git_pkg" "$release_pkg"; do
    git init -q -b master "$dest"
    git -C "$dest" config user.email "test@example.com"
    git -C "$dest" config user.name "AURGen Test"
    git -C "$dest" config commit.gpgsign false
done
upstream="$tmp/upstream.git"
git init -q --bare -b master "$upstream" || exit 1
git -C "$git_pkg" remote add origin "$upstream" || exit 1

export PATH="$stub:$PATH"
export XDG_STATE_HOME="$tmp/state"
mkdir -p "$XDG_STATE_HOME"
unset PKGVER
unset PKGREL

if ! (
    cd "$repo" || exit 1
    # A dry run writes aur/dry-run/; deploy needs the real aur/ output.
    "$ROOT/bin/aurgen" -n git
) >"$tmp/git.out" 2>"$tmp/git.err"; then
    fail "aurgen git failed"
fi
if [[ "$(head -1 "$repo/.gitattributes")" != '* text=auto' ]] || ! grep -Fxq '# BEGIN aurgen export-ignore' "$repo/.gitattributes"; then
    fail "aurgen git did not keep the user line and add the export-ignore block" "$repo/.gitattributes"
fi

if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n --dry-run --deploy git
) >"$tmp/deploygit.out" 2>"$tmp/deploygit.err"; then
    fail "aurgen --dry-run --deploy git failed"
fi
if ! grep -F -q "Dry run: nothing was copied" "$tmp/deploygit.out"; then
    fail "deploy dry-run output has no dry-run notice"
fi
if git -C "$git_pkg" rev-parse --verify HEAD >"$tmp/deploygit.head" 2>"$tmp/deploygit.head.err"; then
    fail "--deploy dry-run created a commit"
fi
if (
    # In the scratch repo: a regressed mode check must not act on the caller's checkout.
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n --deploy local
) >"$tmp/local.out" 2>"$tmp/local.err"; then
    fail "--deploy local succeeded"
fi
grep -F -q -- "--deploy is only valid with aur or git" "$tmp/local.err" || fail "--deploy local was not refused by the mode check"

srcinfo="$repo/aur/.SRCINFO"
[[ -f "$srcinfo" ]] || fail "git mode did not write .SRCINFO"
pkgver=$(awk -F ' = ' '/^[[:space:]]*pkgver[[:space:]]*=/ { print $2; exit }' "$srcinfo") || exit 1
pkgrel=$(awk -F ' = ' '/^[[:space:]]*pkgrel[[:space:]]*=/ { print $2; exit }' "$srcinfo") || exit 1
[[ -n "$pkgver" ]] || fail "git mode .SRCINFO has no pkgver"
[[ -n "$pkgrel" ]] || fail "git mode .SRCINFO has no pkgrel"

if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n --dry-run aur-deploy
) >"$tmp/dry.out" 2>"$tmp/dry.err"; then
    fail "aurgen aur-deploy --dry-run failed"
fi
if ! grep -E -q '^(---|\+\+\+) .*PKGBUILD' "$tmp/dry.out"; then
    fail "dry-run output has no PKGBUILD diff header"
fi
if ! grep -F -q "Update to version ${pkgver}-${pkgrel}" "$tmp/dry.out"; then
    fail "dry-run did not print the commit message"
fi
if grep -F -q "Successfully deployed" "$tmp/dry.out"; then
    fail "dry-run reported a successful deploy"
fi
if grep -F -q "has been committed" "$tmp/dry.out"; then
    fail "dry-run reported a commit"
fi
if ! grep -F -q "Dry run" "$tmp/dry.out"; then
    fail "dry-run output has no dry-run notice"
fi
if git -C "$git_pkg" rev-parse --verify HEAD >"$tmp/dry.head" 2>"$tmp/dry.head.err"; then
    fail "dry-run created a commit"
fi
if [[ -n "$(git -C "$git_pkg" status --porcelain --untracked-files=all)" ]]; then
    fail "dry-run changed files in the AUR clone"
fi

if (
    cd "$repo" || exit 1
    GIT_ALLOW_PROTOCOL=none "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/unverified.out" 2>"$tmp/unverified.err"; then
    fail "first deploy accepted an unreachable origin without a cached ref"
fi
grep -Fqi 'cannot verify ancestry' "$tmp/unverified.err" || fail "first deploy did not report the unverified origin"
[[ ! -e "$git_pkg/PKGBUILD" && ! -e "$git_pkg/.SRCINFO" ]] || fail "unverified first deploy copied files"
if git -C "$git_pkg" rev-parse --verify --quiet HEAD >/dev/null; then
    fail "unverified first deploy committed"
fi

if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/deploy.out" 2>"$tmp/deploy.err"; then
    fail "aurgen aur-deploy failed"
fi

msg=$(git -C "$git_pkg" log -1 --format=%s) || fail "no commit in linux-tmpcleaner-git"
# Tag v9.8.7 above; the message must carry that version, not one read from .SRCINFO.
[[ "$msg" == *'9.8.7-1'* ]] || fail "commit message [$msg] does not contain 9.8.7-1"
git -C "$git_pkg" show HEAD:PKGBUILD | grep -qx 'pkgname=linux-tmpcleaner-git' || fail "committed PKGBUILD is not the -git package"

if git -C "$release_pkg" rev-parse --verify HEAD >"$tmp/release.head" 2>"$tmp/release.err"; then
    fail "linux-tmpcleaner received a commit"
fi

# A hand-edited PKGBUILD: dry-run leaves aur/.SRCINFO byte-identical, then
# aur-deploy publishes that pkgrel in the clone and in the commit subject.
cp "$srcinfo" "$tmp/srcinfo.hand" || exit 1
awk 'BEGIN{done=0} /^[[:space:]]*pkgrel[[:space:]]*=/ && !done {print "pkgrel=2"; done=1; next} {print}' \
    "$repo/aur/PKGBUILD" > "$tmp/PKGBUILD.hand" || exit 1
cp "$tmp/PKGBUILD.hand" "$repo/aur/PKGBUILD" || exit 1
grep -qx 'pkgrel=2' "$repo/aur/PKGBUILD" || fail "hand edit did not set pkgrel=2"
# The renamed pkgbase has an empty clone. The pkgname still points to the populated clone.
printf '\npkgbase=linux-tmpcleaner\n' >> "$repo/aur/PKGBUILD"
if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n --dry-run aur-deploy
) >"$tmp/handdry.out" 2>"$tmp/handdry.err"; then
    fail "hand-edit dry-run deploy failed"
fi
cmp -s "$tmp/srcinfo.hand" "$srcinfo" || fail "dry-run deploy changed aur/.SRCINFO"
if grep -F -q "Regenerated .SRCINFO" "$tmp/handdry.out"; then
    fail "hand-edit dry-run regenerated .SRCINFO"
fi
# The preview is what a real run would publish: the regenerated pkgrel, not the stale one.
grep -E -q 'Update to version [^ ]+-2$' "$tmp/handdry.out" || fail "hand-edit dry-run did not preview the regenerated pkgrel"
grep -F -q ".SRCINFO would be regenerated" "$tmp/handdry.out" || fail "hand-edit dry-run did not say .SRCINFO would be regenerated"
grep -Fxq "[aur-integration] Deploying to AUR repository: $release_pkg" "$tmp/handdry.out" || fail "preview selected the wrong clone after a pkgbase rename"
grep -Fxq 'new file: .SRCINFO' "$tmp/handdry.out" || fail "preview did not diff against the empty clone"
grep -Fxq '+pkgbase = linux-tmpcleaner' "$tmp/handdry.out" || fail "preview diff omitted the regenerated pkgbase"
cp "$tmp/PKGBUILD.hand" "$repo/aur/PKGBUILD" || exit 1
# An exported AUR_PREVIEW_SRCINFO (the stale pkgrel=1 copy) must not reach a real deploy.
if ! (
    cd "$repo" || exit 1
    AUR_PREVIEW_SRCINFO="$tmp/srcinfo.hand" "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/hand.out" 2>"$tmp/hand.err"; then
    fail "hand-edit aur-deploy failed"
fi
hand_rel=$(awk -F ' = ' '/^[[:space:]]*pkgrel[[:space:]]*=/ { print $2; exit }' "$git_pkg/.SRCINFO") || exit 1
[[ "$hand_rel" == "2" ]] || fail "clone .SRCINFO pkgrel is [$hand_rel], expected 2"
hand_ver=$(awk -F ' = ' '/^[[:space:]]*pkgver[[:space:]]*=/ { print $2; exit }' "$git_pkg/.SRCINFO") || exit 1
[[ -n "$hand_ver" ]] || fail "clone .SRCINFO has no pkgver after hand-edit deploy"
hand_msg=$(git -C "$git_pkg" log -1 --format=%s) || fail "no commit after hand-edit deploy"
[[ "$hand_msg" == "Update to version ${hand_ver}-${hand_rel}" ]] || fail "commit message [$hand_msg] is not Update to version ${hand_ver}-${hand_rel}"
grep -F -q "Regenerated .SRCINFO" "$tmp/hand.out" || fail "hand-edit deploy did not log .SRCINFO regeneration"

# A .SRCINFO with pkgver removed is stale. aur-deploy rewrites it from the
# PKGBUILD before copying, so that file is not committed and pkgver is not reported missing.
before=$(git -C "$git_pkg" rev-parse HEAD) || exit 1
cp "$srcinfo" "$tmp/srcinfo.good" || exit 1
grep -E -v '^[[:space:]]*pkgver[[:space:]]*=' "$srcinfo" > "$tmp/srcinfo.nopkgver" || exit 1
cp "$tmp/srcinfo.nopkgver" "$srcinfo" || exit 1
if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/bad.out" 2>"$tmp/bad.err"; then
    fail "deploy did not regenerate .SRCINFO from the PKGBUILD"
fi
if grep -F -q ".SRCINFO has no pkgver" "$tmp/bad.err"; then
    fail "stale .SRCINFO was still missing pkgver after regeneration"
fi
after=$(git -C "$git_pkg" rev-parse HEAD) || exit 1
[[ "$before" == "$after" ]] || fail "restoring .SRCINFO from an unchanged PKGBUILD still committed"
cmp -s "$tmp/srcinfo.good" "$srcinfo" || fail "regenerated .SRCINFO does not match the previous PKGBUILD output"
cp "$tmp/srcinfo.good" "$srcinfo" || exit 1

# makepkg cannot read a broken PKGBUILD: deploy stops, commits nothing, and keeps the old .SRCINFO.
cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.good" || exit 1
printf 'pkgname=(\n' >> "$repo/aur/PKGBUILD"
if (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n --dry-run aur-deploy
) >"$tmp/brokendry.out" 2>"$tmp/brokendry.err"; then
    fail "preview with a broken PKGBUILD succeeded"
fi
grep -Fq 'Could not regenerate .SRCINFO' "$tmp/brokendry.err" || fail "broken preview did not report the regeneration failure"
cmp -s "$tmp/srcinfo.good" "$srcinfo" || fail "broken preview changed aur/.SRCINFO"
if grep -Eq 'Dry run: nothing was copied|Successfully deployed' "$tmp/brokendry.out"; then
    fail "broken preview reported success"
fi
if compgen -G "$tmp/aurgen-srcinfo.*" >/dev/null; then
    fail "preview left temporary metadata behind"
fi
if (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/broken.out" 2>"$tmp/broken.err"; then
    fail "deploy with a broken PKGBUILD succeeded"
fi
grep -F -q "Could not regenerate .SRCINFO" "$tmp/broken.err" || fail "broken PKGBUILD did not name the regeneration failure"
cmp -s "$tmp/srcinfo.good" "$srcinfo" || fail "a failed regeneration did not keep the previous .SRCINFO"
[[ "$(git -C "$git_pkg" rev-parse HEAD)" == "$after" ]] || fail "a failed regeneration still committed"
cp "$tmp/PKGBUILD.good" "$repo/aur/PKGBUILD" || exit 1

# A co-maintainer pushes to the AUR from a second clone; ours is now behind.
other="$tmp/other"
{
    git -C "$git_pkg" push -q -u origin master &&
    git clone -q "$upstream" "$other" &&
    git -C "$other" config user.email "co@example.com" &&
    git -C "$other" config user.name "Co Maintainer" &&
    git -C "$other" config commit.gpgsign false &&
    printf 'co-maintainer note\n' > "$other/NOTES" &&
    git -C "$other" add NOTES &&
    git -C "$other" commit -q -m "Co-maintainer update" &&
    git -C "$other" push -q origin master
} 2>"$tmp/upstream.err" || { cat "$tmp/upstream.err"; fail "upstream setup failed"; }
# A changed PKGBUILD: a deploy that copied it would dirty the clone.
printf '# local change\n' >> "$repo/aur/PKGBUILD"
before=$(git -C "$git_pkg" rev-parse HEAD) || exit 1
if (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/behind.out" 2>"$tmp/behind.err"; then
    fail "deploy from a clone behind origin succeeded"
fi
grep -F -q "AUR clone $git_pkg is behind origin; run git -C $git_pkg pull --ff-only, then re-run aurgen git --deploy" "$tmp/behind.err" \
    || { cat "$tmp/behind.err"; fail "behind clone was not refused with the pull hint"; }
after=$(git -C "$git_pkg" rev-parse HEAD) || exit 1
[[ "$before" == "$after" ]] || fail "behind clone still committed"
[[ -z "$(git -C "$git_pkg" status --porcelain --untracked-files=all)" ]] || fail "behind clone worktree was changed"

# Once pulled, the clone deploys on top of origin.
git -C "$git_pkg" pull -q --ff-only 2>"$tmp/pull.err" || { cat "$tmp/pull.err"; fail "pull --ff-only failed"; }
if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/uptodate.out" 2>"$tmp/uptodate.err"; then
    cat "$tmp/uptodate.err"
    fail "deploy from an up-to-date clone failed"
fi
git -C "$git_pkg" merge-base --is-ancestor origin/master HEAD || fail "up-to-date deploy did not build on origin"
git -C "$git_pkg" show HEAD:PKGBUILD | grep -qx '# local change' || fail "up-to-date deploy did not commit the PKGBUILD"
if grep -F -q "Cannot fetch origin" "$tmp/uptodate.out"; then
    fail "up-to-date deploy warned about fetch"
fi

# Offline: the fetch fails, a warning is printed, and the deploy goes on.
git -C "$git_pkg" remote set-url origin "$tmp/missing.git" || exit 1
printf '# offline change\n' >> "$repo/aur/PKGBUILD"
if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/offline.out" 2>"$tmp/offline.err"; then
    cat "$tmp/offline.err"
    fail "deploy with a failing fetch was refused"
fi
grep -F -q "Cannot fetch origin in $git_pkg" "$tmp/offline.out" || { cat "$tmp/offline.out"; fail "failing fetch did not warn"; }
git -C "$git_pkg" show HEAD:PKGBUILD | grep -qx '# offline change' || fail "offline deploy did not commit the PKGBUILD"

# Bring origin back empty. A broken configured upstream must still block deployment.
git init -q --bare -b master "$tmp/missing.git" || exit 1
before=$(git -C "$git_pkg" rev-parse HEAD) || exit 1
git -C "$git_pkg" update-ref refs/remotes/origin/tracked "$before" || exit 1
git -C "$git_pkg" branch --set-upstream-to=origin/tracked >/dev/null || exit 1
missing_oid=$(git -C "$git_pkg" hash-object --stdin <<< 'missing upstream object') || exit 1
printf '# unverified change\n' >> "$repo/aur/PKGBUILD"
for bad_tip in "$missing_oid" 'unreadable ref'; do
    printf '%s\n' "$bad_tip" >| "$git_pkg/.git/refs/remotes/origin/tracked" || exit 1
    if (
        cd "$repo" || exit 1
        "$ROOT/bin/aurgen" -n aur-deploy
    ) >|"$tmp/unverified.out" 2>|"$tmp/unverified.err"; then
        fail "deploy accepted a broken tracking ref containing $bad_tip"
    fi
    grep -Fqi 'cannot verify ancestry' "$tmp/unverified.err" || fail "deploy did not report the broken tracking ref"
    [[ "$(git -C "$git_pkg" rev-parse HEAD)" == "$before" ]] || fail "unverified deploy created a commit"
    git -C "$git_pkg" diff --quiet HEAD -- || fail "unverified deploy changed files in the clone"
done
