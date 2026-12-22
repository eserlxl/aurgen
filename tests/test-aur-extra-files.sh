#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aur_integration.extra_files: aur-deploy commits each listed file in aur/ beside PKGBUILD and
# .SRCINFO, so a local source= entry passes; --dry-run previews it, aur-status reports a changed
# one, and bad names or a missing file are refused. Without the key the committed set is unchanged.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-aur-extra-files.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
unset GIT_SSH_COMMAND GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_LOG AURGEN_ERROR_LOG PKGVER PKGREL

fail() {
    echo "FAIL: $1"
    local name
    for name in "${@:2}"; do
        [[ -f "$tmp/$name.out" ]] && { echo "--- $name stdout ---"; cat "$tmp/$name.out"; }
        [[ -f "$tmp/$name.err" ]] && { echo "--- $name stderr ---"; cat "$tmp/$name.err"; }
    done
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub"
# ssh: resolve -G for the push-destination check and serve the AUR URL from the bare remote.
cat > "$stub/ssh" <<'EOF'
#!/bin/bash
if [[ "$1" == -G ]]; then
    host="${*: -1}"
    printf 'user %s\nhostname %s\n' "${host%@*}" "${host#*@}"
    exit 0
fi
cmd="${*: -1}"
case "$cmd" in
    "git-receive-pack '/demopkg.git'"|"git-upload-pack '/demopkg.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
esac
exit 1
EOF
cp "$stub/ssh" "$stub/aur-ssh"
# makepkg --printsrcinfo prints the fixture .SRCINFO the test selects.
cat > "$stub/makepkg" <<'EOF'
#!/bin/bash
[[ "$*" == --printsrcinfo ]] || exit 1
cat -- "$FAKE_SRCINFO"
EOF
printf '#!/bin/bash\nexit 22\n' > "$stub/curl"
printf '#!/bin/bash\nexit 1\n' > "$stub/gh"
chmod +x "$stub/ssh" "$stub/aur-ssh" "$stub/makepkg" "$stub/curl" "$stub/gh"
export PATH="$stub:$PATH"

repo="$tmp/repo"
upstream="$tmp/upstream.git"
clone="$XDG_DATA_HOME/aurgen/aur/demopkg"
mkdir -p "$repo/aur" "$(dirname "$clone")"
git init -q -b main "$repo"
git -C "$repo" remote add origin "https://github.com/example/demopkg.git"
printf 'pkgname=demopkg\npkgver=1.0.0\npkgrel=1\narch=(any)\nsource=()\npackage() { :; }\n' > "$repo/aur/PKGBUILD"
printf 'pkgbase = demopkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n\tarch = any\n\npkgname = demopkg\n' > "$tmp/plain.srcinfo"
printf 'pkgbase = demopkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n\tarch = any\n\tsource = fix.patch\n\tsha256sums = SKIP\n\npkgname = demopkg\n' > "$tmp/patch.srcinfo"
cp "$tmp/plain.srcinfo" "$repo/aur/.SRCINFO"
printf -- '--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n' > "$repo/aur/fix.patch"
git init -q --bare -b master "$upstream"
git init -q -b master "$clone"
git -C "$clone" config user.email "t@example.com"
git -C "$clone" config user.name "t"
git -C "$clone" remote add origin "ssh://aur@aur.archlinux.org/demopkg.git"
export GIT_SSH="$stub/aur-ssh" GIT_SSH_VARIANT=simple AUR_FAKE_REMOTE="$upstream"
export GIT_ALLOW_PROTOCOL=file:ssh GIT_TERMINAL_PROMPT=0

# Usage: write_config [aur_integration line]
write_config() {
    printf 'package:\n  name: demopkg\naur_integration:\n  validate_before_push: false\n' > "$repo/aur/aurgen.install.yaml"
    [[ -z "${1:-}" ]] || printf '  %s\n' "$1" >> "$repo/aur/aurgen.install.yaml"
}

# Usage: run <name> <aurgen args...>; stdout and stderr go to $tmp/<name>.out and .err.
run() {
    local name="$1"
    shift
    (cd "$repo" && "$ROOT/bin/aurgen" -n "$@") >|"$tmp/$name.out" 2>|"$tmp/$name.err"
}

head_of() {
    git -C "$1" rev-parse -q --verify "${2:-HEAD}" 2>/dev/null || printf 'none\n'
}

# Usage: expect_tree <names...>; the pushed AUR tree holds exactly these files.
expect_tree() {
    local actual expected
    actual=$(git -C "$upstream" ls-tree --name-only master | sort)
    expected=$(printf '%s\n' "$@" | sort)
    [[ "$actual" == "$expected" ]] || fail "pushed tree is [$(tr '\n' ' ' <<< "$actual")], expected [$(tr '\n' ' ' <<< "$expected")]" "${name_for_fail:-}"
}

# Without the key a local source= entry is refused, as before.
export FAKE_SRCINFO="$tmp/patch.srcinfo"
write_config
if run nokey-patch aur-deploy; then
    fail "aur-deploy without extra_files accepted source = fix.patch" nokey-patch
fi
grep -Fq '.SRCINFO names fix.patch, a local file the AUR build cannot fetch' "$tmp/nokey-patch.err" "$tmp/nokey-patch.out" \
    || fail "aur-deploy without extra_files did not name the unfetchable local source" nokey-patch
[[ "$(head_of "$clone")" == none ]] || fail "a refused deploy committed to the clone" nokey-patch

# Without the key the committed tree holds only PKGBUILD and .SRCINFO.
export FAKE_SRCINFO="$tmp/plain.srcinfo"
run nokey aur-deploy || fail "aur-deploy without extra_files failed" nokey
name_for_fail=nokey expect_tree PKGBUILD .SRCINFO
grep -Fq 'Copied PKGBUILD and .SRCINFO to AUR repository' "$tmp/nokey.out" "$tmp/nokey.err" \
    || fail "aur-deploy without extra_files changed its copy message" nokey
first_head=$(head_of "$clone")

# Bad names stop the run before the clone is touched.
for entry in 'extra_files: [sub/fix.patch]|sub/fix.patch' 'extra_files: PKGBUILD|PKGBUILD' \
    'extra_files: [.hidden]|.hidden' 'extra_files: ../fix.patch|../fix.patch'; do
    write_config "${entry%%|*}"
    if run bad-name aur-deploy; then
        fail "aur-deploy accepted ${entry%%|*}" bad-name
    fi
    grep -Fq "Invalid configuration value for extra_files: ${entry#*|} " "$tmp/bad-name.out" "$tmp/bad-name.err" \
        || fail "aur-deploy did not name the bad extra_files entry ${entry#*|}" bad-name
    [[ "$(head_of "$clone")" == "$first_head" ]] || fail "a bad extra_files name changed the clone" bad-name
done

# A missing file stops a dry run and a real deploy before anything is copied.
export FAKE_SRCINFO="$tmp/patch.srcinfo"
write_config 'extra_files: [fix.patch, missing.patch]'
for mode in dry real; do
    args=(aur-deploy)
    [[ "$mode" == dry ]] && args=(--dry-run aur-deploy)
    if run "missing-$mode" "${args[@]}"; then
        fail "aur-deploy ($mode) accepted a missing extra file" "missing-$mode"
    fi
    grep -Fq "extra file not found: $repo/aur/missing.patch" "$tmp/missing-$mode.out" "$tmp/missing-$mode.err" \
        || fail "aur-deploy ($mode) did not name the missing extra file" "missing-$mode"
    [[ ! -e "$clone/fix.patch" ]] || fail "aur-deploy ($mode) copied an extra file before refusing" "missing-$mode"
    [[ "$(head_of "$clone")" == "$first_head" ]] || fail "aur-deploy ($mode) with a missing extra file changed the clone" "missing-$mode"
    git -C "$clone" diff --quiet HEAD || fail "aur-deploy ($mode) with a missing extra file left the clone dirty" "missing-$mode"
done

# A symlink leaving the project is refused like an install file.
printf 'outside\n' > "$tmp/outside.patch"
ln -s "$tmp/outside.patch" "$repo/aur/link.patch"
write_config 'extra_files: [link.patch]'
if run link aur-deploy; then
    fail "aur-deploy accepted an extra file outside the project" link
fi
grep -Fq "extra file must resolve to a regular file within the project: $repo/aur/link.patch" "$tmp/link.out" "$tmp/link.err" \
    || fail "aur-deploy did not refuse the extra file outside the project" link
rm -f "$repo/aur/link.patch"

# --dry-run shows the new file and changes nothing.
write_config 'extra_files: [fix.patch]'
run dry --dry-run aur-deploy || fail "--dry-run aur-deploy with extra_files failed" dry
grep -Fxq 'new file: fix.patch' "$tmp/dry.out" || fail "--dry-run aur-deploy did not print new file: fix.patch" dry
grep -Fxq '++new' "$tmp/dry.out" || fail "--dry-run aur-deploy did not diff fix.patch" dry
[[ ! -e "$clone/fix.patch" ]] || fail "--dry-run aur-deploy copied fix.patch" dry
[[ "$(head_of "$clone")" == "$first_head" ]] || fail "--dry-run aur-deploy committed" dry

# The deploy commits and pushes fix.patch, so source = fix.patch passes.
run deploy aur-deploy || fail "aur-deploy with extra_files failed" deploy
grep -Fq 'a local file the AUR build cannot fetch' "$tmp/deploy.out" "$tmp/deploy.err" && fail "aur-deploy still refused source = fix.patch" deploy
name_for_fail=deploy expect_tree PKGBUILD .SRCINFO fix.patch
[[ "$(git -C "$upstream" show master:fix.patch)" == "$(cat "$repo/aur/fix.patch")" ]] || fail "the pushed fix.patch differs from aur/fix.patch" deploy
grep -Fq 'Copied PKGBUILD, .SRCINFO and fix.patch to AUR repository' "$tmp/deploy.out" "$tmp/deploy.err" \
    || fail "aur-deploy did not name fix.patch in its copy message" deploy

run status-clean aur-status || fail "aur-status after the deploy is not clean (exit $?)" status-clean
grep -Fq 'extra file' "$tmp/status-clean.out" && fail "aur-status reported a deployed extra file" status-clean

# An edited extra file is a pending deploy, in text and in --diff.
printf -- '--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+newer\n' > "$repo/aur/fix.patch"
status_rc=0
run status-edit aur-status || status_rc=$?
[[ "$status_rc" == 3 ]] || fail "aur-status with an edited extra file exited $status_rc, expected 3" status-edit
grep -Fq 'deploy pending; extra file fix.patch differs or is missing' "$tmp/status-edit.out" \
    || fail "aur-status did not name the edited extra file" status-edit
status_rc=0
run status-diff aur-status --diff || status_rc=$?
[[ "$status_rc" == 3 ]] || fail "aur-status --diff with an edited extra file exited $status_rc, expected 3" status-diff
grep -Fxq '++newer' "$tmp/status-diff.out" || fail "aur-status --diff did not show the extra file change" status-diff

# A missing extra file is pending as well.
mv "$repo/aur/fix.patch" "$tmp/fix.patch.saved"
status_rc=0
run status-missing aur-status || status_rc=$?
[[ "$status_rc" == 3 ]] || fail "aur-status with a missing extra file exited $status_rc, expected 3" status-missing
grep -Fq 'extra file fix.patch differs or is missing' "$tmp/status-missing.out" \
    || fail "aur-status did not name the missing extra file" status-missing
mv "$tmp/fix.patch.saved" "$repo/aur/fix.patch"

# An extra file named *.install that .SRCINFO does not name as install= is published, not a
# stale scriptlet: status keeps it, a second deploy neither previews nor stages its deletion.
printf 'post_install() { :; }\n' > "$repo/aur/notes.install"
write_config 'extra_files: [fix.patch, notes.install]'
run notes-deploy aur-deploy || fail "aur-deploy with extra file notes.install failed" notes-deploy
name_for_fail=notes-deploy expect_tree PKGBUILD .SRCINFO fix.patch notes.install

status_rc=0
run notes-status aur-status || status_rc=$?
[[ "$status_rc" == 0 ]] || fail "aur-status with a published notes.install exited $status_rc, expected 0" notes-status
grep -Fq 'notes.install' "$tmp/notes-status.out" && fail "aur-status reported the published notes.install" notes-status

# An unlisted tracked old.install in the same clone is still stale.
printf 'post_upgrade() { :; }\n' > "$clone/old.install"
if ! { git -C "$clone" add old.install && git -C "$clone" commit -q -m 'Add old.install' \
    && git -C "$clone" push -q origin master; } 2>"$tmp/old-push.err"; then
    fail "could not publish old.install to the AUR remote" old-push
fi
status_rc=0
run notes-stale aur-status || status_rc=$?
[[ "$status_rc" == 3 ]] || fail "aur-status with a stale old.install exited $status_rc, expected 3" notes-stale
grep -Fq 'stale install scriptlet old.install will be deleted' "$tmp/notes-stale.out" \
    || fail "aur-status did not report the stale old.install" notes-stale
grep -Fq 'notes.install' "$tmp/notes-stale.out" && fail "aur-status reported the published notes.install beside old.install" notes-stale

run notes-dry --dry-run aur-deploy || fail "--dry-run aur-deploy with a stale old.install failed" notes-dry
[[ "$(grep '^deleted file: ' "$tmp/notes-dry.out")" == 'deleted file: old.install' ]] \
    || fail "--dry-run aur-deploy did not list only old.install for deletion" notes-dry

run notes-redeploy aur-deploy || fail "a second aur-deploy with extra file notes.install failed" notes-redeploy
git -C "$clone" cat-file -e HEAD:notes.install 2>/dev/null || fail "a second aur-deploy removed notes.install from the clone" notes-redeploy
git -C "$clone" cat-file -e HEAD:old.install 2>/dev/null && fail "a second aur-deploy kept the stale old.install" notes-redeploy
name_for_fail=notes-redeploy expect_tree PKGBUILD .SRCINFO fix.patch notes.install
rm -f "$repo/aur/notes.install"
write_config 'extra_files: [fix.patch]'

# An extra file that names the active install= scriptlet is staged once, as the scriptlet: one
# preview, one copy, and status reports a change to it as the scriptlet, not as an extra file.
cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.saved"
printf 'pkgname=demopkg\npkgver=1.0.0\npkgrel=1\narch=(any)\ninstall=demopkg.install\nsource=(fix.patch)\nsha256sums=(SKIP)\npackage() { :; }\n' > "$repo/aur/PKGBUILD"
printf 'pkgbase = demopkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n\tarch = any\n\tinstall = demopkg.install\n\tsource = fix.patch\n\tsha256sums = SKIP\n\npkgname = demopkg\n' > "$tmp/hook.srcinfo"
export FAKE_SRCINFO="$tmp/hook.srcinfo"
printf 'post_install() { echo hook; }\n' > "$repo/aur/demopkg.install"
write_config 'extra_files: [demopkg.install, fix.patch]'

run hook-dry --dry-run aur-deploy || fail "--dry-run aur-deploy with the scriptlet in extra_files failed" hook-dry
[[ "$(grep -Fxc 'new file: demopkg.install' "$tmp/hook-dry.out")" == 1 ]] \
    || fail "--dry-run aur-deploy did not print new file: demopkg.install exactly once" hook-dry

run hook-deploy aur-deploy || fail "aur-deploy with the scriptlet in extra_files failed" hook-deploy
copied=$(grep -h '^.*Copied PKGBUILD' "$tmp/hook-deploy.out" "$tmp/hook-deploy.err")
[[ "$(grep -o 'demopkg\.install' <<< "$copied" | wc -l)" == 1 ]] \
    || fail "aur-deploy did not name demopkg.install exactly once in its copy message: $copied" hook-deploy
name_for_fail=hook-deploy expect_tree PKGBUILD .SRCINFO demopkg.install fix.patch

status_rc=0
run hook-status aur-status || status_rc=$?
[[ "$status_rc" == 0 ]] || fail "aur-status after deploying the scriptlet listed in extra_files exited $status_rc, expected 0" hook-status

printf 'post_install() { echo changed; }\n' > "$repo/aur/demopkg.install"
status_rc=0
run hook-edit aur-status || status_rc=$?
[[ "$status_rc" == 3 ]] || fail "aur-status with an edited scriptlet listed in extra_files exited $status_rc, expected 3" hook-edit
grep -Fq 'install scriptlet differs or is missing' "$tmp/hook-edit.out" \
    || fail "aur-status did not report the edited scriptlet as the install scriptlet" hook-edit
grep -Fq 'extra file demopkg.install' "$tmp/hook-edit.out" \
    && fail "aur-status reported the scriptlet listed in extra_files as an extra file" hook-edit
mv "$tmp/PKGBUILD.saved" "$repo/aur/PKGBUILD"
rm -f "$repo/aur/demopkg.install"
export FAKE_SRCINFO="$tmp/patch.srcinfo"
write_config 'extra_files: [fix.patch]'

# A binary extra file is previewed by name, not failed as a diff error: new, changed, unchanged.
# Usage: binary_dry <name>; runs --dry-run aur-deploy and checks the clone is left as it was.
binary_dry() {
    local before status_before
    before=$(head_of "$clone")
    status_before=$(git -C "$clone" status --porcelain --ignored)
    run "$1" --dry-run aur-deploy || fail "--dry-run aur-deploy with a binary extra file failed" "$1"
    grep -Fq 'diff failed' "$tmp/$1.err" "$tmp/$1.out" && fail "--dry-run aur-deploy reported diff failed for a binary file" "$1"
    [[ "$(head_of "$clone")" == "$before" ]] || fail "--dry-run aur-deploy with a binary extra file committed" "$1"
    [[ "$(git -C "$clone" status --porcelain --ignored)" == "$status_before" ]] \
        || fail "--dry-run aur-deploy with a binary extra file changed the clone worktree" "$1"
}
printf 'icon\0v1\n' > "$repo/aur/icon.bin"
write_config 'extra_files: [fix.patch, icon.bin]'
binary_dry bin-new
grep -Fxq 'new file: icon.bin' "$tmp/bin-new.out" || fail "--dry-run aur-deploy did not print new file: icon.bin" bin-new
grep -Fxq 'binary file icon.bin differs' "$tmp/bin-new.out" || fail "--dry-run aur-deploy did not report the new binary icon.bin" bin-new
[[ ! -e "$clone/icon.bin" ]] || fail "--dry-run aur-deploy copied icon.bin" bin-new

printf 'icon\0v0\n' > "$clone/icon.bin"
if ! { git -C "$clone" add icon.bin && git -C "$clone" commit -q -m 'Add icon.bin' \
    && git -C "$clone" push -q origin master; } 2>"$tmp/icon-push.err"; then
    fail "could not publish icon.bin to the AUR remote" icon-push
fi
binary_dry bin-changed
grep -Fxq 'binary file icon.bin differs' "$tmp/bin-changed.out" || fail "--dry-run aur-deploy did not report the changed binary icon.bin" bin-changed
grep -Fq 'new file: icon.bin' "$tmp/bin-changed.out" && fail "--dry-run aur-deploy called the tracked icon.bin new" bin-changed
cmp -s "$clone/icon.bin" <(printf 'icon\0v0\n') || fail "--dry-run aur-deploy changed the clone's icon.bin" bin-changed

cp "$clone/icon.bin" "$repo/aur/icon.bin"
binary_dry bin-same
grep -Fq 'icon.bin' "$tmp/bin-same.out" && fail "--dry-run aur-deploy previewed an unchanged binary icon.bin" bin-same
rm -f "$repo/aur/icon.bin"
write_config 'extra_files: [fix.patch]'

# A patch moved to an HTTPS source under its old name leaves the bundled copy tracked in the
# clone, and makepkg would use that copy instead of downloading. Deploy and push refuse it while
# its bytes differ from the pinned sum; the downloaded bytes, or no copy at all, pass offline.
printf 'fix, upstream\n' > "$tmp/fix-v2.patch"
dl_sha=$(sha256sum < "$tmp/fix-v2.patch") || fail "could not hash the download fixture"
printf 'pkgbase = demopkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n\tarch = any\n\tsource = fix.patch::https://example.com/fix-v2.patch\n\tsha256sums = %s\n\npkgname = demopkg\n' \
    "${dl_sha%% *}" > "$tmp/download.srcinfo"
export FAKE_SRCINFO="$tmp/download.srcinfo"
shadow_msg='File fix.patch in the AUR commit does not match the sha256sums entry'
git -C "$clone" cat-file -e HEAD:fix.patch 2>/dev/null || fail "the clone has no bundled fix.patch to shadow the download"
cmp -s "$clone/fix.patch" "$tmp/fix-v2.patch" && fail "the bundled fix.patch already holds the downloaded bytes"
write_config
before=$(head_of "$clone")
if run shadow-deploy aur-deploy; then
    fail "aur-deploy accepted a stale fix.patch shadowing its download" shadow-deploy
fi
grep -Fq "$shadow_msg" "$tmp/shadow-deploy.out" "$tmp/shadow-deploy.err" \
    || fail "aur-deploy did not name the stale fix.patch shadowing its download" shadow-deploy
[[ "$(head_of "$clone")" == "$before" ]] || fail "a refused shadowed download changed the clone" shadow-deploy
git -C "$clone" diff --quiet HEAD || fail "a refused shadowed download left the clone dirty" shadow-deploy

cp "$tmp/fix-v2.patch" "$repo/aur/fix.patch"
write_config 'extra_files: [fix.patch]'
run shadow-match aur-deploy || fail "aur-deploy refused a copy holding the downloaded bytes" shadow-match
[[ "$(git -C "$upstream" show master:fix.patch)" == "$(cat "$tmp/fix-v2.patch")" ]] \
    || fail "aur-deploy did not publish the matching fix.patch" shadow-match

# aur-push checks the commit it publishes the same way.
printf 'fix, stale\n' > "$clone/fix.patch"
git -C "$clone" commit -q -a -m 'Restore a stale fix.patch' || fail "could not commit the stale fix.patch in the clone"
pushed=$(head_of "$upstream" master)
if run shadow-push aur-push; then
    fail "aur-push accepted a stale fix.patch shadowing its download" shadow-push
fi
grep -Fq "$shadow_msg" "$tmp/shadow-push.out" "$tmp/shadow-push.err" \
    || fail "aur-push did not name the stale fix.patch shadowing its download" shadow-push
[[ "$(head_of "$upstream" master)" == "$pushed" ]] || fail "aur-push published a stale fix.patch shadowing its download" shadow-push
git -C "$clone" rm -q fix.patch || fail "could not remove fix.patch from the clone"
git -C "$clone" commit -q -m 'Drop the bundled fix.patch' || fail "could not commit the fix.patch removal in the clone"
run shadow-push-gone aur-push || fail "aur-push refused a commit without a copy shadowing the download" shadow-push-gone
git -C "$upstream" cat-file -e master:fix.patch 2>/dev/null && fail "aur-push did not publish the fix.patch removal" shadow-push-gone
export FAKE_SRCINFO="$tmp/patch.srcinfo"

# A clone whose .gitignore ignores all but its known files still takes a new extra file, and
# nothing else those rules ignore.
printf '*\n!.gitignore\n!PKGBUILD\n!.SRCINFO\n' > "$clone/.gitignore"
if ! { git -C "$clone" add .gitignore && git -C "$clone" commit -q -m 'Ignore unknown files' \
    && git -C "$clone" push -q origin master; } 2>"$tmp/ignore-push.err"; then
    fail "could not publish .gitignore to the AUR remote" ignore-push
fi
printf 'local\n' > "$clone/local.log"
printf 'ignored by the clone\n' > "$repo/aur/ignored.patch"
write_config 'extra_files: [fix.patch, ignored.patch]'
run ignored-deploy aur-deploy || fail "aur-deploy refused a new extra file the clone's .gitignore ignores" ignored-deploy
[[ "$(git -C "$upstream" show master:ignored.patch)" == 'ignored by the clone' ]] \
    || fail "aur-deploy did not publish the ignored extra file" ignored-deploy
git -C "$upstream" cat-file -e master:local.log 2>/dev/null \
    && fail "aur-deploy published an ignored file it did not select" ignored-deploy
[[ -z "$(git -C "$clone" status --porcelain)" ]] || fail "aur-deploy of an ignored extra file left the clone dirty" ignored-deploy
rm -f "$clone/local.log" "$repo/aur/ignored.patch"

# Effective configuration reports the list in both forms.
write_config 'extra_files: fix.patch, LICENSE fix.patch'
run eff-json --json config show effective || fail "--json config show effective failed" eff-json
python3 - "$tmp/eff-json.out" <<'PY' || fail "--json config show effective did not report extra_files" eff-json
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["aur_integration"]["extra_files"] == ["fix.patch", "LICENSE"], doc["aur_integration"]
PY
run eff-text config show effective || fail "config show effective failed" eff-text
if ! grep -Fxq '  extra_files:' "$tmp/eff-text.out" || ! grep -Fxq '    - LICENSE' "$tmp/eff-text.out"; then
    fail "config show effective did not list extra_files" eff-text
fi
write_config
run eff-none --json config show effective || fail "--json config show effective without extra_files failed" eff-none
python3 - "$tmp/eff-none.out" <<'PY' || fail "--json config show effective without the key is not an empty list" eff-none
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["aur_integration"]["extra_files"] == [], doc["aur_integration"]
PY

# The guides document the key and the doctor check. A trimmed source tree may lack a guide.
# Print the lines from the first line equal to $2 up to the first later line matching regex $3.
_doc_block() {
    awk -v start="$2" -v stop="$3" '
        !in_block && $0 == start { in_block = 1; print; next }
        in_block && $0 ~ stop { exit }
        in_block { print }
    ' "$1"
}
if [[ -f "$ROOT/doc/AUR.md" ]]; then
    block="$(_doc_block "$ROOT/doc/AUR.md" 'aur_integration:' '^```')"
    grep -Eq '^ *# extra_files: ' <<<"$block" \
        || fail "doc/AUR.md aur_integration example does not show extra_files"
    block="$(_doc_block "$ROOT/doc/AUR.md" '**Key AUR Integration Settings:**' '^$')"
    grep -Fq -- '- **`extra_files`**' <<<"$block" \
        || fail "doc/AUR.md AUR integration key list does not name extra_files"
else
    printf 'SKIP: doc/AUR.md absent (trimmed source tree), extra_files doc rows not run\n'
fi
if [[ -f "$ROOT/doc/USAGE.md" ]]; then
    block="$(_doc_block "$ROOT/doc/USAGE.md" '#### `doctor`' '^#### ')"
    grep -Fq -- '`AUR extra files`' <<<"$block" \
        || fail "doc/USAGE.md doctor section does not name the AUR extra files check"
    # A dropped extra file stays by default, but a dropped root *.install file is still
    # removed as a stale install scriptlet with prune_extra_files: false.
    block="$(_doc_block "$ROOT/doc/USAGE.md" '#### `aur-deploy`' '^#### ')"
    grep -Fq -- 'a name dropped from the list stays in the clone unless' <<<"$block" \
        || fail "doc/USAGE.md aur-deploy section does not say a dropped extra file stays by default"
    grep -Eq -- '`\*\.install` file .*still deleted .*even when `prune_extra_files` is `false`' <<<"$block" \
        || fail "doc/USAGE.md aur-deploy section does not say a dropped *.install file is still deleted"
else
    printf 'SKIP: doc/USAGE.md absent (trimmed source tree), doctor and aur-deploy extra files doc rows not run\n'
fi
if [[ -f "$ROOT/doc/AUR-INTEGRATION.md" ]]; then
    block="$(_doc_block "$ROOT/doc/AUR-INTEGRATION.md" '### Extra files' '^##')"
    grep -Fq -- '`aurgen doctor`' <<<"$block" \
        || fail "doc/AUR-INTEGRATION.md Extra files section does not mention aurgen doctor"
    grep -Fq -- 'By default a name dropped from the list is not deleted from the clone' <<<"$block" \
        || fail "doc/AUR-INTEGRATION.md Extra files section does not say a dropped extra file stays by default"
    grep -Eq -- '`\*\.install` file .*still deleted .*even when `prune_extra_files` is `false`' <<<"$block" \
        || fail "doc/AUR-INTEGRATION.md Extra files section does not say a dropped *.install file is still deleted"
else
    printf 'SKIP: doc/AUR-INTEGRATION.md absent (trimmed source tree), Extra files doc rows not run\n'
fi

echo "PASS: aur_integration.extra_files deploy, dry run, status and refusals"
