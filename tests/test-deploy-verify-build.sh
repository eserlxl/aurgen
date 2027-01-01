#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen --verify-build: aur-deploy and aur/git --deploy build exactly the staged files in a
# scratch directory and namcap-check the packages before the clone changes. A failed build or a
# namcap E: line leaves the clone without a commit. Package builds, makechrootpkg and namcap are
# stubs; the real makepkg only prints .SRCINFO.

set -uo pipefail

if ! command -v makepkg >/dev/null 2>&1; then
    echo "test-deploy-verify-build requires a real makepkg to generate .SRCINFO" >&2
    exit 1
fi

SCRIPT="$(realpath -- "$0")"
ROOT="$(dirname "$(dirname "$SCRIPT")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-verify-build-test.XXXXXX")" || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" GNUPGHOME="$tmp/gnupg"
export XDG_CACHE_HOME="$tmp/cache"
# The verification build's scratch directories land here, where the checks below look for leftovers.
export TMPDIR="$tmp/scratch"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$TMPDIR" || exit 1
mkdir -m 700 "$GNUPGHOME" || exit 1
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_LOG AURGEN_ERROR_LOG PKGVER PKGREL GIT_SSH_COMMAND
unset SRCDEST PKGDEST BUILDDIR

fail() {
    echo "FAIL: $1"
    local name
    for name in "${@:2}"; do
        [[ -f "$tmp/$name.out" ]] && { echo "--- $name stdout ---"; cat "$tmp/$name.out"; }
        [[ -f "$tmp/$name.err" ]] && { echo "--- $name stderr ---"; cat "$tmp/$name.err"; }
    done
    [[ -f "$build_log" ]] && { echo "--- build log ---"; cat "$build_log"; }
    exit 1
}

real_makepkg="$(command -v makepkg)"
stub="$tmp/bin"
build_log="$tmp/build.log"
mkdir -p "$stub" || exit 1
printf '#!/bin/bash\nexit 0\n' > "$stub/gh"
printf '#!/bin/bash\nexit 1\n' > "$stub/gpg"
printf '#!/bin/bash\nexit 1\n' > "$stub/curl"
# Build calls are recorded with the directory they ran in, the files there and the package
# variables; anything else (--printsrcinfo) goes to the real makepkg. Like makepkg, a build
# replaces the $BUILDDIR/<pkgbase>/pkg tree an earlier build left there.
cat > "$stub/makepkg" <<EOF
#!/bin/bash
real_makepkg=$(printf '%q' "$real_makepkg")
EOF
cat >> "$stub/makepkg" <<'EOF'
case "${1:-}" in
    -sf)
        {
            printf 'makepkg %s\n' "$*"
            printf 'cwd=%s\nSRCDEST=%s\nPKGDEST=%s\nBUILDDIR=%s\n' "$PWD" "${SRCDEST:-}" "${PKGDEST:-}" "${BUILDDIR:-}"
            printf 'staged=%s\n' "$(LC_ALL=C ls -A | tr '\n' ' ')"
        } >> "$VB_BUILD_LOG"
        if [[ -n "${BUILDDIR:-}" ]]; then
            rm -rf -- "$BUILDDIR/linux-tmpcleaner-git/pkg"
            mkdir -p -- "$BUILDDIR/linux-tmpcleaner-git/pkg"
        fi
        [[ -z "${VB_EDIT_FILE:-}" ]] || printf 'edited during the build\n' >> "$VB_EDIT_FILE"
        [[ -z "${VB_CHMOD_FILE:-}" ]] || chmod "${VB_CHMOD_MODE:--x}" "$VB_CHMOD_FILE"
        [[ -z "${VB_CHECK_EXEC:-}" ]] || [[ -x "$VB_CHECK_EXEC" ]] || exit 5
        [[ -z "${VB_CHECK_FILE:-}" ]] || [[ -f "$VB_CHECK_FILE" ]] || exit 6
        [[ -z "${VB_CHECK_ABSENT:-}" ]] || [[ ! -e "$VB_CHECK_ABSENT" ]] || exit 7
        [[ "${VB_BUILD_FAIL:-0}" == 1 ]] && exit 4
        : > "${PKGDEST:-$PWD}/verify-demo-1-1-any.pkg.tar.zst"
        exit 0
        ;;
    --packagelist)
        printf '%s/verify-demo-1-1-any.pkg.tar.zst\n' "${PKGDEST:-$PWD}"
        exit 0
        ;;
esac
exec "$real_makepkg" "$@"
EOF
cat > "$stub/makechrootpkg" <<'EOF'
#!/bin/bash
{
    printf 'makechrootpkg %s\n' "$*"
    printf 'cwd=%s\nSRCDEST=%s\nPKGDEST=%s\nBUILDDIR=%s\n' "$PWD" "${SRCDEST:-}" "${PKGDEST:-}" "${BUILDDIR:-}"
    printf 'staged=%s\n' "$(LC_ALL=C ls -A | tr '\n' ' ')"
} >> "$VB_BUILD_LOG"
[[ "${VB_BUILD_FAIL:-0}" == 1 ]] && exit 4
: > "${PKGDEST:-$PWD}/verify-demo-1-1-any.pkg.tar.zst"
EOF
cat > "$stub/namcap" <<'EOF'
#!/bin/bash
printf 'namcap %s\n' "$*" >> "$VB_BUILD_LOG"
if [[ "${VB_NAMCAP_ERROR:-0}" == 1 ]]; then
    printf 'verify-demo E: Dependency glibc detected but not included\n'
fi
printf 'verify-demo W: a warning only\n'
EOF
chmod +x "$stub/gh" "$stub/gpg" "$stub/curl" "$stub/makepkg" "$stub/makechrootpkg" "$stub/namcap"
export VB_BUILD_LOG="$build_log"

repo="$tmp/src"
mkdir -p "$repo"
cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$repo/"
printf 'Shipped beside the PKGBUILD.\n' > "$repo/aur/verify-note.txt"
cat >> "$repo/aur/aurgen.install.yaml" << EOF

aur_integration:
  aur_repo_dir: $tmp/aur
  auto_push: false
  commit_message: Update to version {version}
  git_user_name: AURGen Test
  git_user_email: test@example.com
  validate_before_push: false
  extra_files: [verify-note.txt]
EOF
git -C "$repo" init -q -b master
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" add -A
git -C "$repo" commit -q -m init
git -C "$repo" tag v9.8.7
git -C "$repo" remote add origin "https://github.com/eserlxl/tmpCleaner.git"

pkg="linux-tmpcleaner-git"
clone="$tmp/aur/$pkg"
git init -q -b master "$clone"
git -C "$clone" config user.email "test@example.com"
git -C "$clone" config user.name "AURGen Test"
upstream="$tmp/upstream.git"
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
git -C "$clone" remote add origin "ssh://aur@aur.archlinux.org/$pkg.git" || exit 1
export PATH="$stub:$PATH"

# Usage: run <name> <aurgen args...>; stdout and stderr go to $tmp/<name>.out and .err.
run() {
    local name="$1"
    shift
    (cd "$repo" && "$ROOT/bin/aurgen" -n "$@") >|"$tmp/$name.out" 2>|"$tmp/$name.err"
}

# The value of <key>= in the last build record.
build_field() {
    awk -v key="$1=" 'index($0, key) == 1 { value = substr($0, length(key) + 1) } END { print value }' "$build_log"
}

clone_commits() {
    git -C "$clone" rev-list --count HEAD 2>/dev/null || echo 0
}

# No package archive reaches aur/ or the clone, and no scratch directory is left behind.
expect_no_leftovers() {
    local name="$1" found
    found=$(find "$repo/aur" "$clone" -name '*.pkg.tar*' -print)
    [[ -z "$found" ]] || fail "$name left package files: $found" "$name"
    found=$(find "$TMPDIR" -mindepth 1 -maxdepth 1 -name 'aurgen-verify-build.*' -print)
    [[ -z "$found" ]] || fail "$name left its scratch directory: $found" "$name"
}

# The clone is exactly as before: no commit, nothing staged or copied.
expect_clone_unchanged() {
    local name="$1" before="$2" status
    [[ "$(clone_commits)" == "$before" ]] || fail "$name changed the clone's commit count" "$name"
    status=$(git -C "$clone" status --porcelain --untracked-files=all) || fail "git status failed in the clone"
    [[ -z "$status" ]] || fail "$name left changes in the clone: $status" "$name"
}

run git git || fail "aurgen git failed" git
[[ -f "$repo/aur/PKGBUILD" && -f "$repo/aur/.SRCINFO" ]] || fail "aurgen git wrote no PKGBUILD/.SRCINFO" git
install_name=$(awk -F ' = ' '/^[[:space:]]*install[[:space:]]*=/ { print $2; exit }' "$repo/aur/.SRCINFO")
[[ -n "$install_name" ]] || fail "fixture .SRCINFO names no install scriptlet" git
expected_staged=$(printf '%s\n' .SRCINFO PKGBUILD "$install_name" verify-note.txt | LC_ALL=C sort | tr '\n' ' ')
: > "$build_log"

# Refused before anything runs: other modes, --rollback, --build-only, and action flags.
scratch="$tmp/refused"
mkdir -p "$scratch"
git -C "$scratch" init -q -b main
git -C "$scratch" remote add origin "https://github.com/example/refused-demo.git"
expect_refused() {
    local name="$1" expected="$2"
    shift 2
    if (cd "$scratch" && "$ROOT/bin/aurgen" -n "$@") >|"$tmp/$name.out" 2>|"$tmp/$name.err"; then
        fail "aurgen $* unexpectedly succeeded" "$name"
    fi
    grep -Fq -- "$expected" "$tmp/$name.err" || fail "aurgen $* did not print: $expected" "$name"
    [[ ! -e "$scratch/aur" ]] || fail "refused aurgen $* created aur/" "$name"
    [[ ! -s "$build_log" ]] || fail "refused aurgen $* ran a build" "$name"
}
only_deploy="--verify-build is only valid with aur-deploy, or aur/git with --deploy"
expect_refused refuse-local "$only_deploy" --verify-build local
expect_refused refuse-aur "$only_deploy" --verify-build aur
expect_refused refuse-git "$only_deploy" --verify-build git
expect_refused refuse-status "$only_deploy" --verify-build aur-status
expect_refused refuse-rollback "--verify-build cannot be combined with --rollback" --verify-build aur-deploy --rollback
expect_refused refuse-build-only "--verify-build cannot be combined with --build-only" --verify-build --build-only git
expect_refused refuse-nocheck "--nocheck is only valid with local, or aur/git with --build-only" --nocheck aur-deploy
AURGEN_MAKEPKG_FLAGS="-i" expect_refused refuse-flags "--verify-build refuses AURGEN_MAKEPKG_FLAGS token: -i" --verify-build aur-deploy

# A dry run reports the build and runs none.
run dry --dry-run --verify-build aur-deploy || fail "--dry-run --verify-build aur-deploy failed" dry
grep -Fq -- "--verify-build: a real run would build" "$tmp/dry.out" || fail "dry run did not report the verification build" dry
[[ ! -s "$build_log" ]] || fail "dry run ran a build" dry
expect_clone_unchanged dry 0
expect_no_leftovers dry

# A failed build stops the deploy before the clone changes. A BUILDDIR set for regular builds
# (here through the environment, as makepkg.conf would) keeps the tree of an earlier build.
shared_builddir="$tmp/shared-build"
mkdir -p "$shared_builddir/linux-tmpcleaner-git/pkg/linux-tmpcleaner-git"
: > "$shared_builddir/linux-tmpcleaner-git/pkg/linux-tmpcleaner-git/earlier-build"
if BUILDDIR="$shared_builddir" VB_BUILD_FAIL=1 run build-fail --verify-build aur-deploy; then
    fail "--verify-build aur-deploy succeeded although the build failed" build-fail
fi
grep -Fq -- "did not build or did not pass namcap; the AUR clone was not changed" "$tmp/build-fail.err" \
    || fail "failed build was not reported" build-fail
grep -q '^makepkg -sf' "$build_log" || fail "failed-build run did not call makepkg -sf" build-fail
[[ "$(build_field staged)" == "$expected_staged" ]] || fail "staged files are '$(build_field staged)', expected '$expected_staged'" build-fail
[[ "$(realpath -m -- "$(build_field SRCDEST)")" == "$(realpath -- "$repo/aur")" ]] || fail "SRCDEST is not aur/" build-fail
[[ "$(build_field PKGDEST)" == "$(build_field cwd)" ]] || fail "PKGDEST is not the scratch directory" build-fail
[[ "$(build_field BUILDDIR)" == "$(build_field cwd)/build" ]] \
    || fail "BUILDDIR is '$(build_field BUILDDIR)', not inside the scratch directory" build-fail
[[ -f "$shared_builddir/linux-tmpcleaner-git/pkg/linux-tmpcleaner-git/earlier-build" ]] \
    || fail "the verification build removed the package tree an earlier build left in BUILDDIR" build-fail
case "$(build_field cwd)" in
    "$TMPDIR"/aurgen-verify-build.*) ;;
    *) fail "build ran in $(build_field cwd), not a scratch directory under TMPDIR" build-fail ;;
esac
if grep -q '^namcap' "$build_log"; then
    fail "namcap ran after a failed build" build-fail
fi
expect_clone_unchanged build-fail 0
expect_no_leftovers build-fail
: > "$build_log"

# A namcap E: line stops the deploy too.
if VB_NAMCAP_ERROR=1 run namcap-fail --verify-build aur-deploy; then
    fail "--verify-build aur-deploy succeeded although namcap reported an error" namcap-fail
fi
grep -Fq "[namcap] verify-demo E: Dependency glibc detected" "$tmp/namcap-fail.err" || fail "namcap error was not reported" namcap-fail
grep -Fxq "namcap $(build_field PKGDEST)/verify-demo-1-1-any.pkg.tar.zst" "$build_log" \
    || fail "namcap did not check the package in the scratch directory" namcap-fail
expect_clone_unchanged namcap-fail 0
expect_no_leftovers namcap-fail
: > "$build_log"

# aur/git --deploy runs the same check, here in a chroot with --nocheck, and then commits.
chroot_dir="$tmp/chroot"
mkdir -p "$chroot_dir/root"
AURGEN_CHROOT_DIR="$chroot_dir" run deploy-git --deploy --verify-build --nocheck git \
    || fail "--deploy --verify-build git failed" deploy-git
grep -Fxq "makechrootpkg -c -r $chroot_dir -- --nocheck" "$build_log" || fail "chroot build did not get -c -r and --nocheck" deploy-git
if grep -q '^makepkg -sf' "$build_log"; then
    fail "chroot verification also ran makepkg -sf" deploy-git
fi
[[ "$(build_field staged)" == "$expected_staged" ]] || fail "chroot build staged '$(build_field staged)'" deploy-git
grep -q '^namcap ' "$build_log" || fail "namcap did not run after the chroot build" deploy-git
[[ "$(build_field BUILDDIR)" == "$(build_field cwd)/build" ]] || fail "chroot build BUILDDIR is '$(build_field BUILDDIR)'" deploy-git
[[ "$(clone_commits)" == 1 ]] || fail "--deploy --verify-build git did not commit" deploy-git
committed=$(git -C "$clone" ls-files | LC_ALL=C sort | tr '\n' ' ')
[[ "$committed" == "$expected_staged" ]] || fail "the build staged '$expected_staged' but the deploy committed '$committed'" deploy-git
expect_no_leftovers deploy-git
: > "$build_log"

# --json aur-deploy keeps one JSON line on stdout; --nocheck and AURGEN_MAKEPKG_FLAGS reach makepkg.
printf '# verify change\n' >> "$repo/aur/PKGBUILD"
AURGEN_MAKEPKG_FLAGS="--cleanbuild" run deploy-json --json --verify-build --nocheck aur-deploy \
    || fail "--json --verify-build aur-deploy failed" deploy-json
grep -Fxq "makepkg -sf --nocheck --cleanbuild" "$build_log" || fail "makepkg did not get --nocheck and AURGEN_MAKEPKG_FLAGS" deploy-json
head2=$(git -C "$clone" rev-parse HEAD) || exit 1
[[ "$(clone_commits)" == 2 ]] || fail "--json --verify-build aur-deploy did not commit" deploy-json
python3 - "$tmp/deploy-json.out" "$head2" <<'PY' || fail "--json --verify-build stdout is not one JSON line" deploy-json
import json, sys
text = open(sys.argv[1], encoding="utf-8").read()
lines = text.splitlines()
if len(lines) != 1 or not text.endswith("\n"):
    sys.exit(f"expected exactly one line on stdout, got {text!r}")
doc = json.loads(lines[0])
if doc["committed"] is not True or doc["commit"] != sys.argv[2] or doc["dry_run"] is not False:
    sys.exit(f"unexpected document {doc!r}")
PY
expect_no_leftovers deploy-json
: > "$build_log"

# Without the flag nothing is built, even with AURGEN_VERIFY_BUILD=1 inherited.
printf '# plain change\n' >> "$repo/aur/PKGBUILD"
AURGEN_VERIFY_BUILD=1 run deploy-plain aur-deploy || fail "aur-deploy without --verify-build failed" deploy-plain
[[ ! -s "$build_log" ]] || fail "aur-deploy without --verify-build ran a build" deploy-plain
if grep -Fq -- "--verify-build" "$tmp/deploy-plain.out"; then
    fail "aur-deploy without --verify-build mentioned the verification build" deploy-plain
fi
[[ "$(clone_commits)" == 3 ]] || fail "aur-deploy without --verify-build did not commit" deploy-plain

# A file of the clone edited during the build stops the deploy before it copies anything, and
# the edit stays.
printf 'clone note\n' > "$clone/notes.md"
git -C "$clone" add notes.md && git -C "$clone" commit -qm notes || exit 1
printf '# recheck change\n' >> "$repo/aur/PKGBUILD"
if VB_EDIT_FILE="$clone/notes.md" run deploy-recheck --verify-build aur-deploy; then
    fail "--verify-build aur-deploy committed after the clone changed during the build" deploy-recheck
fi
grep -Fq "has uncommitted changes" "$tmp/deploy-recheck.err" || fail "the change during the build was not reported" deploy-recheck
grep -q '^makepkg -sf' "$build_log" || fail "the recheck run did not build" deploy-recheck
[[ "$(clone_commits)" == 4 ]] || fail "the recheck run changed the clone's commit count" deploy-recheck
[[ "$(<"$clone/notes.md")" == $'clone note\nedited during the build' ]] || fail "the recheck run lost the edit" deploy-recheck
recheck_status=$(git -C "$clone" status --porcelain --untracked-files=all) || exit 1
[[ "$recheck_status" == ' M notes.md' ]] || fail "the recheck run left '$recheck_status' in the clone" deploy-recheck
expect_no_leftovers deploy-recheck
: > "$build_log"
printf 'clone note\n' > "$clone/notes.md"

# A project file edited during the build never reaches the commit unbuilt: the build stub
# appends to the install scriptlet after the deploy copied it into the scratch directory.
install_src="$repo/aur/$install_name"
[[ -f "$install_src" ]] || fail "the install scriptlet is not at $install_src"
printf '# edit change\n' >> "$repo/aur/PKGBUILD"
if VB_EDIT_FILE="$install_src" run deploy-edit --verify-build aur-deploy; then
    fail "--verify-build aur-deploy committed an install scriptlet edited during the build" deploy-edit
fi
grep -Fq "The $install_name git staged in $clone differs from the file --verify-build built" "$tmp/deploy-edit.err" \
    || fail "the edit during the build was not reported" deploy-edit
grep -q '^makepkg -sf' "$build_log" || fail "the edit run did not build" deploy-edit
grep -Fxq 'edited during the build' "$install_src" || fail "the edit run lost the project's edit" deploy-edit
expect_clone_unchanged deploy-edit 4
if grep -Fxq 'edited during the build' <(git -C "$clone" show "HEAD:$install_name"); then
    fail "the edit run published the unbuilt install scriptlet" deploy-edit
fi
expect_no_leftovers deploy-edit
: > "$build_log"

# Built as it now is, the edited scriptlet commits.
run deploy-edited --verify-build aur-deploy || fail "--verify-build aur-deploy of the built edit failed" deploy-edited
[[ "$(clone_commits)" == 5 ]] || fail "--verify-build aur-deploy of the built edit did not commit" deploy-edited
cmp -s -- "$install_src" <(git -C "$clone" show "HEAD:$install_name") \
    || fail "the commit does not hold the install scriptlet that built" deploy-edited
expect_no_leftovers deploy-edited
: > "$build_log"

# Finding 1: toggling +x on a tracked file is visible to --verify-build and committed as 100755;
# changing its mode during the build stops the deploy before committing the untested mode.
chmod +x "$repo/aur/verify-note.txt"
VB_CHECK_EXEC=verify-note.txt run deploy-exec --verify-build aur-deploy \
    || fail "--verify-build aur-deploy did not see +x on tracked verify-note.txt" deploy-exec
[[ "$(git -C "$clone" ls-tree HEAD verify-note.txt)" == 100755* ]] \
    || fail "--verify-build aur-deploy did not commit 100755 for verify-note.txt" deploy-exec
expect_no_leftovers deploy-exec
: > "$build_log"

printf '# mode race\n' >> "$repo/aur/PKGBUILD"
if VB_CHMOD_FILE="$repo/aur/verify-note.txt" VB_CHMOD_MODE=-x run deploy-mode-race --verify-build aur-deploy; then
    fail "--verify-build aur-deploy committed after verify-note.txt lost +x during the build" deploy-mode-race
fi
grep -Fq "The verify-note.txt git staged in $clone differs from the file --verify-build built" "$tmp/deploy-mode-race.err" \
    || fail "mode change during build was not reported" deploy-mode-race
[[ "$(git -C "$clone" ls-tree HEAD verify-note.txt)" == 100755* ]] \
    || fail "refused mode-race deploy changed HEAD's mode" deploy-mode-race
expect_clone_unchanged deploy-mode-race 6
expect_no_leftovers deploy-mode-race
: > "$build_log"

# Now built with -x as it sits, verify-note.txt commits as 100644.
run deploy-noexec --verify-build aur-deploy || fail "--verify-build aur-deploy after chmod -x failed" deploy-noexec
[[ "$(git -C "$clone" ls-tree HEAD verify-note.txt)" == 100644* ]] \
    || fail "--verify-build aur-deploy did not commit 100644 for verify-note.txt" deploy-noexec
expect_no_leftovers deploy-noexec
: > "$build_log"

# Finding 6: --verify-build builds HEAD minus stale files overlaid with stage_files, so a local
# source tracked in the clone (not in aur/ or extra_files) is present and stale hooks are absent.
printf 'patch bytes\n' > "$clone/tracked.patch"
printf 'old hook\n' > "$clone/old-stale.install"
git -C "$clone" add tracked.patch old-stale.install && git -C "$clone" commit -qm "add tracked source and stale hook" || exit 1
printf '# tracked-source verify\n' >> "$repo/aur/PKGBUILD"
VB_CHECK_FILE=tracked.patch VB_CHECK_ABSENT=old-stale.install run deploy-head-tree --verify-build aur-deploy \
    || fail "--verify-build did not materialize tracked.patch from HEAD or kept stale old-stale.install" deploy-head-tree
[[ "$(clone_commits)" == 9 ]] || fail "deploy-head-tree did not commit" deploy-head-tree
git -C "$clone" cat-file -e HEAD:tracked.patch || fail "tracked.patch was lost from HEAD" deploy-head-tree
! git -C "$clone" cat-file -e HEAD:old-stale.install 2>/dev/null || fail "old-stale.install was not removed from HEAD" deploy-head-tree
expect_no_leftovers deploy-head-tree
: > "$build_log"

# A link in the published tree that leaves it must not redirect the build; one inside it is fine.
mkdir -p "$tmp/outside/linux-tmpcleaner-git/pkg" || exit 1
: > "$tmp/outside/linux-tmpcleaner-git/pkg/keep"
ln -s tracked.patch "$clone/inside.patch"
ln -s "$tmp/outside" "$clone/build"
git -C "$clone" add inside.patch build && git -C "$clone" commit -qm "add links" || exit 1
printf '# link change\n' >> "$repo/aur/PKGBUILD"
if run deploy-link --verify-build aur-deploy; then
    fail "--verify-build followed a published link out of its scratch directory" deploy-link
fi
grep -Fq -- "--verify-build: build in the AUR clone is a link that points outside it" "$tmp/deploy-link.err" \
    || fail "the outside link was not named" deploy-link
[[ -f "$tmp/outside/linux-tmpcleaner-git/pkg/keep" && ! -s "$build_log" ]] || fail "the build ran through the link" deploy-link
expect_clone_unchanged deploy-link 10
expect_no_leftovers deploy-link
git -C "$clone" rm -q build && git -C "$clone" commit -qm "remove the outside link" || exit 1
run deploy-inside-link --verify-build aur-deploy || fail "--verify-build refused a link inside the clone" deploy-inside-link
[[ "$(clone_commits)" == 12 ]] || fail "the deploy with an inside link did not commit" deploy-inside-link
expect_no_leftovers deploy-inside-link

echo "test-deploy-verify-build: all checks passed"
