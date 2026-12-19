#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aur_integration.prune_extra_files: with the key true, a file dropped from
# aur_integration.extra_files or package.local_sources is reported by aur-status, previewed
# by --dry-run aur-deploy and removed by aur-deploy; dotfiles, files .SRCINFO still names and
# flagged index entries are never pruned, top-level submodules (gitlinks) and the ignored
# files inside them survive, and a failed commit rolls the removal back. With the
# key unset or false, dropped files stay in the clone. A non-boolean value is refused.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-aur-prune-extra.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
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
srcinfo_with() {
    local name
    printf 'pkgbase = demopkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n\tarch = any\n'
    for name in "$@"; do
        printf '\tsource = %s\n' "$name"
    done
    for name in "$@"; do
        printf '\tsha256sums = SKIP\n'
    done
    printf '\npkgname = demopkg\n'
}
srcinfo_with fix.patch > "$tmp/patch.srcinfo"
srcinfo_with fix.patch notes.txt > "$tmp/notes.srcinfo"
cp "$tmp/patch.srcinfo" "$repo/aur/.SRCINFO"
printf -- '--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n' > "$repo/aur/fix.patch"
printf 'release notes\n' > "$repo/aur/notes.txt"
printf 'backport\n' > "$repo/aur/local.patch"
git init -q --bare -b master "$upstream"
git init -q -b master "$clone"
git -C "$clone" config user.email "t@example.com"
git -C "$clone" config user.name "t"
git -C "$clone" remote add origin "ssh://aur@aur.archlinux.org/demopkg.git"
export GIT_SSH="$stub/aur-ssh" GIT_SSH_VARIANT=simple AUR_FAKE_REMOTE="$upstream"
export GIT_ALLOW_PROTOCOL=file:ssh GIT_TERMINAL_PROMPT=0

# Usage: write_config [aur_integration line ...]; a "package: " prefix goes under package:.
write_config() {
    local line
    printf 'package:\n  name: demopkg\n' > "$repo/aur/aurgen.install.yaml"
    for line in "$@"; do
        [[ "$line" == 'package: '* ]] && printf '  %s\n' "${line#package: }" >> "$repo/aur/aurgen.install.yaml"
    done
    printf 'aur_integration:\n  validate_before_push: false\n' >> "$repo/aur/aurgen.install.yaml"
    for line in "$@"; do
        [[ "$line" == 'package: '* ]] || printf '  %s\n' "$line" >> "$repo/aur/aurgen.install.yaml"
    done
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

# Usage: expect_status <name> <rc> [aur-status args...]
expect_status() {
    local name="$1" want="$2" status_rc=0
    shift 2
    run "$name" aur-status "$@" || status_rc=$?
    [[ "$status_rc" == "$want" ]] || fail "aur-status $* exited $status_rc, expected $want" "$name"
}

# A non-boolean value is refused by config validate and by aur-deploy.
write_config 'extra_files: [fix.patch]' 'prune_extra_files: maybe'
if run bad-validate config validate; then
    fail "config validate accepted prune_extra_files: maybe" bad-validate
fi
grep -Fq 'Invalid configuration value for prune_extra_files: expected true or false' "$tmp/bad-validate.out" "$tmp/bad-validate.err" \
    || fail "config validate did not name prune_extra_files" bad-validate
export FAKE_SRCINFO="$tmp/patch.srcinfo"
if run bad-deploy aur-deploy; then
    fail "aur-deploy accepted prune_extra_files: maybe" bad-deploy
fi
[[ "$(head_of "$clone")" == none ]] || fail "a refused deploy committed to the clone" bad-deploy

# Publish fix.patch, notes.txt and local.patch, plus dotfiles the clone tracks on its own.
printf '*.tar.gz\n' > "$clone/.gitignore"
printf '[demopkg]\nsource = "github"\n' > "$clone/.nvchecker.toml"
git -C "$clone" add .gitignore .nvchecker.toml
git -C "$clone" commit -q -m 'Add dotfiles'
write_config 'extra_files: [fix.patch, notes.txt]' 'package: local_sources: [local.patch]'
run first aur-deploy || fail "the first aur-deploy failed" first
name_for_fail=first expect_tree PKGBUILD .SRCINFO .gitignore .nvchecker.toml fix.patch notes.txt local.patch
expect_status first-status 0

# Unset or false: the dropped notes.txt and local.patch stay, and nothing reports them.
for key in '' 'prune_extra_files: false' 'prune_extra_files: FALSE'; do
    tag="off${key:+-${key##* }}"
    write_config 'extra_files: [fix.patch]' ${key:+"$key"}
    expect_status "$tag-status" 0
    grep -Eq 'notes\.txt|local\.patch' "$tmp/$tag-status.out" && fail "aur-status ($tag) reported a dropped extra file" "$tag-status"
    run "$tag-dry" --dry-run aur-deploy || fail "--dry-run aur-deploy ($tag) failed" "$tag-dry"
    grep -q '^deleted file: ' "$tmp/$tag-dry.out" && fail "--dry-run aur-deploy ($tag) previewed a deletion" "$tag-dry"
    run "$tag-deploy" aur-deploy || fail "aur-deploy ($tag) failed" "$tag-deploy"
    name_for_fail="$tag-deploy" expect_tree PKGBUILD .SRCINFO .gitignore .nvchecker.toml fix.patch notes.txt local.patch
done
run eff-off --json config show effective || fail "--json config show effective failed" eff-off
python3 - "$tmp/eff-off.out" <<'PY' || fail "--json config show effective did not report prune_extra_files false" eff-off
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["aur_integration"]["prune_extra_files"] is False, doc["aur_integration"]
PY

# true: aur-status and --dry-run report both dropped files; nothing in the clone moves.
write_config 'extra_files: [fix.patch]' 'prune_extra_files: true'
run eff-on --json config show effective || fail "--json config show effective failed" eff-on
python3 - "$tmp/eff-on.out" <<'PY' || fail "--json config show effective did not report prune_extra_files true" eff-on
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["aur_integration"]["prune_extra_files"] is True, doc["aur_integration"]
PY
run eff-on-text config show effective || fail "config show effective failed" eff-on-text
grep -Fxq '  prune_extra_files: true' "$tmp/eff-on-text.out" || fail "config show effective did not show prune_extra_files" eff-on-text

# A tracked top-level submodule is never pruned: git rm would remove its checkout and the
# ignored local files inside it, which a rollback cannot restore.
subsrc="$tmp/subsrc"
git init -q -b master "$subsrc"
printf '*.local\n' > "$subsrc/.gitignore"
printf 'vendored\n' > "$subsrc/README"
git -C "$subsrc" add .gitignore README
git -C "$subsrc" -c user.email=t@example.com -c user.name=t commit -q -m 'Add vendored tree'
git -C "$clone" submodule add -q "$subsrc" vendor >/dev/null 2>&1 || fail "could not add the vendor submodule"
git -C "$clone" commit -q -m 'Add vendor submodule'
printf 'local secret\n' > "$clone/vendor/secret.local"
[[ "$(git -C "$clone" ls-files -s vendor | cut -d' ' -f1)" == 160000 ]] || fail "vendor is not a gitlink in the clone"
[[ -z "$(git -C "$clone" status --porcelain)" ]] || fail "the vendor submodule left the clone dirty"
# Usage: expect_vendor <name>; the submodule checkout and its ignored file are intact.
expect_vendor() {
    [[ -f "$clone/vendor/README" && -f "$clone/vendor/secret.local" ]] \
        || fail "$1 removed the vendor submodule checkout or its ignored file" "$1"
    [[ "$(git -C "$clone" ls-files -s vendor | cut -d' ' -f1)" == 160000 ]] || fail "$1 dropped the vendor gitlink" "$1"
    grep -Fq 'vendor' "$tmp/$1.out" && fail "$1 reported the vendor submodule" "$1"
    return 0
}

head_before=$(head_of "$clone")
expect_status on-status 3
expect_vendor on-status
grep -Fq 'dropped extra file notes.txt will be deleted' "$tmp/on-status.out" \
    || fail "aur-status did not report the dropped notes.txt" on-status
grep -Fq 'dropped extra file local.patch will be deleted' "$tmp/on-status.out" \
    || fail "aur-status did not report the dropped local.patch" on-status
grep -Fxq 'Prune Extra Files: true' "$tmp/on-status.out" || fail "aur-status did not show the prune setting" on-status
grep -Eq '\.gitignore|\.nvchecker\.toml|fix\.patch' <<< "$(grep 'deploy pending' "$tmp/on-status.out")" \
    && fail "aur-status reported a kept file as pending deletion" on-status
status_rc=0
run on-json --json aur-status || status_rc=$?
[[ "$status_rc" == 3 ]] || fail "--json aur-status with prune_extra_files exited $status_rc, expected 3" on-json
python3 - "$tmp/on-json.out" <<'PY' || fail "--json aur-status did not report prune_extra_files true" on-json
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["aur_integration"]["prune_extra_files"] is True, doc.get("aur_integration")
PY
expect_status on-diff 3 --diff
grep -Fxq 'Diff (notes.txt): pending deletion from AUR clone' "$tmp/on-diff.out" \
    || fail "aur-status --diff did not list notes.txt for deletion" on-diff

# A changelog= the PKGBUILD gained before .SRCINFO was regenerated keeps the file: deploy
# regenerates the metadata, so aur-status must not promise the deletion. Both a top-level
# assignment and a split-package override count.
cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.orig"
printf 'pkgname=demopkg\npkgver=1.0.0\npkgrel=1\narch=(any)\nchangelog=notes.txt\nsource=()\npackage() { :; }\n' \
    > "$repo/aur/PKGBUILD"
printf 'pkgname=(demopkg demopkg-doc)\npkgver=1.0.0\npkgrel=1\narch=(any)\nsource=()\npackage_demopkg() { :; }\npackage_demopkg-doc() {\n    changelog=notes.txt\n}\n' \
    > "$tmp/split.PKGBUILD"
for tag in top split; do
    [[ "$tag" == split ]] && cp "$tmp/split.PKGBUILD" "$repo/aur/PKGBUILD"
    for args in '' --diff; do
        expect_status "chg-$tag${args:+-diff}" 3 ${args:+"$args"}
        out="$tmp/chg-$tag${args:+-diff}.out"
        grep -Fq 'dropped extra file notes.txt is not in .SRCINFO, but PKGBUILD may use it' "$out" \
            || fail "aur-status ($tag changelog=) did not hold back the notes.txt deletion" "chg-$tag${args:+-diff}"
        grep -Fq 'notes.txt will be deleted' "$out" \
            && fail "aur-status ($tag changelog=) promised to delete notes.txt" "chg-$tag${args:+-diff}"
        grep -Fq 'dropped extra file local.patch will be deleted' "$out" \
            || fail "aur-status ($tag changelog=) stopped reporting the dropped local.patch" "chg-$tag${args:+-diff}"
        [[ -n "$args" ]] || continue
        grep -Fxq 'Diff (notes.txt): pending deletion from AUR clone' "$out" \
            && fail "aur-status --diff ($tag changelog=) listed notes.txt for deletion" "chg-$tag-diff"
        grep -Fxq 'Diff (notes.txt): not in .SRCINFO, but PKGBUILD may use it; regenerate .SRCINFO to see whether deploy deletes it' "$out" \
            || fail "aur-status --diff ($tag changelog=) stopped listing notes.txt as a deletion candidate" "chg-$tag-diff"
        grep -Fxq 'Diff (local.patch): pending deletion from AUR clone' "$out" \
            || fail "aur-status --diff ($tag changelog=) stopped listing local.patch for deletion" "chg-$tag-diff"
    done
done
cp "$tmp/PKGBUILD.orig" "$repo/aur/PKGBUILD"

run on-dry --dry-run aur-deploy || fail "--dry-run aur-deploy with prune_extra_files failed" on-dry
[[ "$(grep '^deleted file: ' "$tmp/on-dry.out" | sort)" == $'deleted file: local.patch\ndeleted file: notes.txt' ]] \
    || fail "--dry-run aur-deploy did not preview exactly notes.txt and local.patch" on-dry
[[ "$(head_of "$clone")" == "$head_before" ]] || fail "--dry-run aur-deploy committed" on-dry
[[ -f "$clone/notes.txt" && -f "$clone/local.patch" ]] || fail "--dry-run aur-deploy removed a file" on-dry
[[ -z "$(git -C "$clone" status --porcelain)" ]] || fail "--dry-run aur-deploy left the clone dirty" on-dry
expect_vendor on-dry

# A file .SRCINFO still names as a local source is never pruned.
export FAKE_SRCINFO="$tmp/notes.srcinfo"
cp "$tmp/notes.srcinfo" "$repo/aur/.SRCINFO"
run ref-dry --dry-run aur-deploy || fail "--dry-run aur-deploy with notes.txt still in .SRCINFO failed" ref-dry
[[ "$(grep '^deleted file: ' "$tmp/ref-dry.out")" == 'deleted file: local.patch' ]] \
    || fail "--dry-run aur-deploy previewed pruning a file .SRCINFO still names" ref-dry
expect_status ref-status 3
grep -Fq 'notes.txt' "$tmp/ref-status.out" && fail "aur-status reported notes.txt while .SRCINFO names it" ref-status
export FAKE_SRCINFO="$tmp/patch.srcinfo"
cp "$tmp/patch.srcinfo" "$repo/aur/.SRCINFO"

# An assume-unchanged entry is refused before anything changes.
git -C "$clone" update-index --assume-unchanged notes.txt
if run flag aur-deploy; then
    fail "aur-deploy pruned an assume-unchanged file" flag
fi
grep -Fq "Refusing to change $clone/notes.txt: check its assume-unchanged or skip-worktree flag" "$tmp/flag.out" "$tmp/flag.err" \
    || fail "aur-deploy did not name the flagged notes.txt" flag
[[ "$(head_of "$clone")" == "$head_before" && -f "$clone/notes.txt" ]] || fail "a refused prune changed the clone" flag
git -C "$clone" update-index --no-assume-unchanged notes.txt

# A failed commit restores the pruned files.
printf '#!/bin/sh\nexit 1\n' > "$clone/.git/hooks/pre-commit"
chmod +x "$clone/.git/hooks/pre-commit"
if run hook aur-deploy; then
    fail "aur-deploy with a failing pre-commit hook succeeded" hook
fi
grep -Fq 'Failed to commit changes' "$tmp/hook.out" "$tmp/hook.err" || fail "aur-deploy did not report the commit failure" hook
[[ "$(head_of "$clone")" == "$head_before" ]] || fail "a failed commit moved HEAD" hook
[[ -z "$(git -C "$clone" status --porcelain)" ]] || fail "a failed commit left the clone dirty" hook
[[ -f "$clone/notes.txt" && -f "$clone/local.patch" ]] || fail "a failed commit did not restore the pruned files" hook
expect_vendor hook
rm -f "$clone/.git/hooks/pre-commit"

# The deploy removes both, keeps the dotfiles, and a stale *.install is deleted once.
printf 'post_upgrade() { :; }\n' > "$clone/old.install"
git -C "$clone" add old.install
git -C "$clone" commit -q -m 'Add old.install'
run old-dry --dry-run aur-deploy || fail "--dry-run aur-deploy with a stale old.install failed" old-dry
[[ "$(grep -Fxc 'deleted file: old.install' "$tmp/old-dry.out")" == 1 ]] \
    || fail "--dry-run aur-deploy did not list old.install for deletion exactly once" old-dry
run prune aur-deploy || fail "aur-deploy with prune_extra_files failed" prune
name_for_fail=prune expect_tree PKGBUILD .SRCINFO .gitignore .gitmodules .nvchecker.toml fix.patch vendor
[[ ! -e "$clone/notes.txt" && ! -e "$clone/local.patch" ]] || fail "aur-deploy left a pruned file in the work tree" prune
expect_vendor prune
expect_status prune-status 0
expect_vendor prune-status

# A tracked symlink .SRCINFO names keeps every file of its chain, as the local-source check
# follows it in the index, also through a subdirectory link (alias.patch -> sub/fwd ->
# ../real.patch); an unreferenced symlink and a dropped regular file are still pruned.
mkdir -p "$clone/sub"
printf 'real\n' > "$clone/real.patch"
printf 'changes\n' > "$clone/CHANGELOG.md"
printf 'dropped\n' > "$clone/drop.txt"
ln -s sub/fwd "$clone/alias.patch"
ln -s ../real.patch "$clone/sub/fwd"
ln -s CHANGELOG.md "$clone/NEWS"
ln -s real.patch "$clone/orphan.link"
git -C "$clone" add real.patch CHANGELOG.md drop.txt alias.patch sub/fwd NEWS orphan.link
git -C "$clone" commit -q -m 'Add symlinked sources'
srcinfo_with fix.patch alias.patch | sed 's/^\tarch = any$/&\n\tchangelog = NEWS/' > "$tmp/link.srcinfo"
export FAKE_SRCINFO="$tmp/link.srcinfo"
cp "$tmp/link.srcinfo" "$repo/aur/.SRCINFO"
expect_status link-status 3
grep -Fq 'dropped extra file drop.txt will be deleted' "$tmp/link-status.out" \
    || fail "aur-status did not report the dropped drop.txt" link-status
grep -Fq 'dropped extra file orphan.link will be deleted' "$tmp/link-status.out" \
    || fail "aur-status did not report the unreferenced orphan.link" link-status
grep -Eq '(real\.patch|CHANGELOG\.md|alias\.patch|NEWS) will be deleted' "$tmp/link-status.out" \
    && fail "aur-status promised to delete a file a .SRCINFO symlink chain keeps" link-status

# A PKGBUILD edited before .SRCINFO was regenerated may name a tracked symlink: deploy
# regenerates the metadata and keeps the whole chain, so aur-status holds back the link and
# every candidate it reaches (alias.patch -> sub/fwd -> real.patch, NEWS -> CHANGELOG.md),
# while the unrelated drop.txt and orphan.link are still promised.
export FAKE_SRCINFO="$tmp/patch.srcinfo"
cp "$tmp/patch.srcinfo" "$repo/aur/.SRCINFO"
printf 'pkgname=demopkg\npkgver=1.0.0\npkgrel=1\narch=(any)\nchangelog=NEWS\nsource=()\nsource+=(alias.patch)\npackage() { :; }\n' \
    > "$repo/aur/PKGBUILD"
head_before=$(head_of "$clone")
for args in '' --diff; do
    tag="chain-edit${args:+-diff}"
    expect_status "$tag" 3 ${args:+"$args"}
    for name in alias.patch real.patch NEWS CHANGELOG.md; do
        grep -Fq "dropped extra file $name is not in .SRCINFO, but PKGBUILD may use it" "$tmp/$tag.out" \
            || fail "aur-status ${args:-} did not hold back $name, which an edited PKGBUILD keeps through a symlink" "$tag"
    done
    grep -Eq '(alias\.patch|real\.patch|NEWS|CHANGELOG\.md) will be deleted' "$tmp/$tag.out" \
        && fail "aur-status ${args:-} promised to delete a file an edited PKGBUILD keeps through a symlink" "$tag"
    for name in drop.txt orphan.link; do
        grep -Fq "dropped extra file $name will be deleted" "$tmp/$tag.out" \
            || fail "aur-status ${args:-} stopped promising to delete the unrelated $name" "$tag"
    done
    [[ -n "$args" ]] || continue
    for name in alias.patch real.patch NEWS CHANGELOG.md; do
        grep -Fxq "Diff ($name): pending deletion from AUR clone" "$tmp/$tag.out" \
            && fail "aur-status --diff listed $name for deletion" "$tag"
        grep -Fxq "Diff ($name): not in .SRCINFO, but PKGBUILD may use it; regenerate .SRCINFO to see whether deploy deletes it" "$tmp/$tag.out" \
            || fail "aur-status --diff did not list $name as a deletion candidate" "$tag"
    done
    grep -Fxq 'Diff (drop.txt): pending deletion from AUR clone' "$tmp/$tag.out" \
        || fail "aur-status --diff stopped listing drop.txt for deletion" "$tag"
done
[[ "$(head_of "$clone")" == "$head_before" && -z "$(git -C "$clone" status --porcelain)" ]] \
    || fail "aur-status changed the clone" chain-edit
cp "$tmp/PKGBUILD.orig" "$repo/aur/PKGBUILD"
export FAKE_SRCINFO="$tmp/link.srcinfo"
cp "$tmp/link.srcinfo" "$repo/aur/.SRCINFO"
run link-dry --dry-run aur-deploy || fail "--dry-run aur-deploy with symlinked sources failed" link-dry
[[ "$(grep '^deleted file: ' "$tmp/link-dry.out" | sort)" == $'deleted file: drop.txt\ndeleted file: orphan.link' ]] \
    || fail "--dry-run aur-deploy did not preview exactly drop.txt and orphan.link" link-dry
run link-deploy aur-deploy || fail "aur-deploy with symlinked sources failed" link-deploy
name_for_fail=link-deploy expect_tree PKGBUILD .SRCINFO .gitignore .gitmodules .nvchecker.toml fix.patch vendor \
    alias.patch sub real.patch NEWS CHANGELOG.md
[[ "$(git -C "$upstream" ls-tree master sub/fwd NEWS alias.patch | cut -d' ' -f1)" == $'120000\n120000\n120000' ]] \
    || fail "the pushed tree lost a symlink of the kept chains" link-deploy

# A pkgbase-only .SRCINFO omits the package sections, whose changelog= or install= may
# keep files (here the changelog NEWS chain): nothing is promised or pruned, and the
# deploy refuses before it commits.
srcinfo_with fix.patch alias.patch | sed '/^pkgname = /d' > "$tmp/base.srcinfo"
grep -q 'pkgname' "$tmp/base.srcinfo" && fail "the pkgbase-only fixture still declares a pkgname"
export FAKE_SRCINFO="$tmp/base.srcinfo"
cp "$tmp/base.srcinfo" "$repo/aur/.SRCINFO"
head_before=$(head_of "$clone")
run base-status aur-status
grep -Fq 'cannot determine dropped extra files' "$tmp/base-status.out" \
    || fail "aur-status did not report that a pkgbase-only .SRCINFO hides the dropped files" base-status
grep -Eq '(NEWS|CHANGELOG\.md) will be deleted' "$tmp/base-status.out" \
    && fail "aur-status promised to delete a file an omitted pkgname section may keep" base-status
# The saved aur/.SRCINFO is the last deployed one; the refused regeneration must not replace it.
cp "$tmp/link.srcinfo" "$repo/aur/.SRCINFO"
if run base-deploy aur-deploy; then
    fail "aur-deploy pruned with a pkgbase-only .SRCINFO" base-deploy
fi
grep -Fq '.SRCINFO declares no pkgname' "$tmp/base-deploy.out" "$tmp/base-deploy.err" \
    || fail "aur-deploy did not name the missing pkgname" base-deploy
cmp -s "$tmp/link.srcinfo" "$repo/aur/.SRCINFO" \
    || fail "a refused pkgbase-only deploy replaced aur/.SRCINFO with the metadata it refused" base-deploy
compgen -G "$repo/aur/.SRCINFO.*" >/dev/null && fail "a refused pkgbase-only deploy left a temporary .SRCINFO behind" base-deploy
[[ "$(head_of "$clone")" == "$head_before" ]] || fail "a refused pkgbase-only deploy committed" base-deploy
[[ -z "$(git -C "$clone" status --porcelain)" && -L "$clone/NEWS" && -f "$clone/CHANGELOG.md" ]] \
    || fail "a refused pkgbase-only deploy changed the clone" base-deploy
export FAKE_SRCINFO="$tmp/link.srcinfo"
cp "$tmp/link.srcinfo" "$repo/aur/.SRCINFO"

# Stale *.install files are removed whatever prune_extra_files says, so the same rules hold
# there: a top-level submodule named vendor.install survives with its ignored file, and a
# tracked symlink .SRCINFO names keeps its .install target (changelog HISTORY ->
# shared.install, source src.patch -> real.install, install alias.install -> hook.install).
# An unreferenced scriptlet and an unreferenced symlink are still deleted, once each.
git -C "$clone" submodule add -q "$subsrc" vendor.install >/dev/null 2>&1 || fail "could not add the vendor.install submodule"
printf 'shared\n' > "$clone/shared.install"
printf 'real\n' > "$clone/real.install"
ln -s shared.install "$clone/HISTORY"
ln -s real.install "$clone/src.patch"
git -C "$clone" add shared.install real.install HISTORY src.patch
git -C "$clone" commit -q -m 'Add an install-named submodule and symlinked install targets'
printf 'local secret\n' > "$clone/vendor.install/secret.local"
[[ "$(git -C "$clone" ls-files -s vendor.install | cut -d' ' -f1)" == 160000 ]] || fail "vendor.install is not a gitlink in the clone"
# Usage: expect_vendor_install <name>; the submodule checkout and its ignored file are intact.
expect_vendor_install() {
    [[ -f "$clone/vendor.install/README" && -f "$clone/vendor.install/secret.local" ]] \
        || fail "$1 removed the vendor.install submodule checkout or its ignored file" "$1"
    [[ "$(git -C "$clone" ls-files -s vendor.install | cut -d' ' -f1)" == 160000 ]] || fail "$1 dropped the vendor.install gitlink" "$1"
    grep -Fq 'vendor.install' "$tmp/$1.out" && fail "$1 reported the vendor.install submodule" "$1"
    return 0
}
# Usage: expect_kept_install <name> <kept-stems>; no kept .install file (stems as an ERE
# alternation) is promised for deletion.
expect_kept_install() {
    grep -Fq 'cannot determine' "$tmp/$1.out" && fail "$1 could not determine the stale files" "$1"
    grep -Eq "($2)\\.install (will be deleted|is not in \\.SRCINFO)|Diff \\(($2)\\.install\\)" "$tmp/$1.out" \
        && fail "$1 promised to delete an .install file .SRCINFO keeps" "$1"
    expect_vendor_install "$1"
}
srcinfo_with fix.patch alias.patch src.patch | sed 's/^\tarch = any$/&\n\tchangelog = NEWS/' > "$tmp/inst.srcinfo"
printf '\tchangelog = HISTORY\n' >> "$tmp/inst.srcinfo"
{ cat "$tmp/inst.srcinfo"; printf '\npkgname = demopkg-hook\n\tinstall = alias.install\n'; } > "$tmp/inst-hook.srcinfo"
export FAKE_SRCINFO="$tmp/inst.srcinfo"
cp "$tmp/inst.srcinfo" "$repo/aur/.SRCINFO"
for key in 'prune_extra_files: false' 'prune_extra_files: true'; do
    tag="inst-${key##* }"
    write_config 'extra_files: [fix.patch]' "$key"
    if [[ ! -e "$clone/hook.install" ]]; then
        printf 'hook\n' > "$clone/hook.install"
        ln -s hook.install "$clone/alias.install"
        git -C "$clone" add hook.install alias.install
        git -C "$clone" commit -q -m 'Add a hook scriptlet and its alias'
    fi
    # install = alias.install keeps hook.install through the symlink (aur-status only:
    # deploy stages every install= hook as a regular file and refuses a symlink there).
    # The Version line is the clone verdict get_aur_status prints; only a completed report has it.
    cp "$tmp/inst-hook.srcinfo" "$repo/aur/.SRCINFO"
    for args in '' --diff; do
        expect_status "$tag-hook${args:+-diff}" 3 ${args:+"$args"}
        grep -Fxq 'Version: AUR 1.0.0-1, generated 1.0.0-1 (deploy pending; symlink or non-regular file in AUR clone: alias.install)' \
            "$tmp/$tag-hook${args:+-diff}.out" \
            || fail "aur-status ($tag-hook${args:+-diff}) did not report the alias.install symlink as its only pending change" "$tag-hook${args:+-diff}"
        expect_kept_install "$tag-hook${args:+-diff}" 'vendor|shared|real|hook'
    done
    cp "$tmp/inst.srcinfo" "$repo/aur/.SRCINFO"
    for args in '' --diff; do
        expect_status "$tag-status${args:+-diff}" 3 ${args:+"$args"}
        grep -Fq 'Version: AUR 1.0.0-1, generated 1.0.0-1 (deploy pending; ' "$tmp/$tag-status${args:+-diff}.out" \
            || fail "aur-status ($tag-status${args:+-diff}) did not report a pending deploy" "$tag-status${args:+-diff}"
        expect_kept_install "$tag-status${args:+-diff}" 'vendor|shared|real'
    done
    grep -Fq 'stale install scriptlet hook.install will be deleted' "$tmp/$tag-status.out" \
        || fail "aur-status ($tag) did not report the unused hook.install" "$tag-status"
    grep -Fq 'stale install scriptlet alias.install will be deleted' "$tmp/$tag-status.out" \
        || fail "aur-status ($tag) did not report the unreferenced alias.install symlink" "$tag-status"
    run "$tag-dry" --dry-run aur-deploy || fail "--dry-run aur-deploy ($tag) failed" "$tag-dry"
    [[ "$(grep '^deleted file: ' "$tmp/$tag-dry.out" | sort)" == $'deleted file: alias.install\ndeleted file: hook.install' ]] \
        || fail "--dry-run aur-deploy ($tag) did not preview exactly alias.install and hook.install, once each" "$tag-dry"
    expect_vendor_install "$tag-dry"
    run "$tag-deploy" aur-deploy || fail "aur-deploy ($tag) failed" "$tag-deploy"
    name_for_fail="$tag-deploy" expect_tree PKGBUILD .SRCINFO .gitignore .gitmodules .nvchecker.toml fix.patch vendor \
        alias.patch sub real.patch NEWS CHANGELOG.md vendor.install shared.install real.install HISTORY src.patch
    expect_vendor_install "$tag-deploy"
done

# A pkgbase-only .SRCINFO whose local source reaches an .install file through a symlink
# is refused as one that names the hook directly, also with prune_extra_files: false.
write_config 'extra_files: [fix.patch]' 'prune_extra_files: false'
srcinfo_with fix.patch src.patch | sed '/^pkgname = /d' > "$tmp/inst-base.srcinfo"
export FAKE_SRCINFO="$tmp/inst-base.srcinfo"
cp "$tmp/inst-base.srcinfo" "$repo/aur/.SRCINFO"
head_before=$(head_of "$clone")
if run inst-base aur-deploy; then
    fail "aur-deploy accepted a pkgbase-only .SRCINFO that keeps real.install through src.patch" inst-base
fi
grep -Fq '.SRCINFO names src.patch, but declares no pkgname' "$tmp/inst-base.out" "$tmp/inst-base.err" \
    || fail "aur-deploy did not name src.patch and the missing pkgname" inst-base
[[ "$(head_of "$clone")" == "$head_before" && -f "$clone/real.install" ]] || fail "a refused pkgbase-only deploy changed the clone" inst-base
export FAKE_SRCINFO="$tmp/inst.srcinfo"
cp "$tmp/inst.srcinfo" "$repo/aur/.SRCINFO"

# A path through a tracked directory symlink resolves as makepkg's checkout resolves it,
# component by component: source dir.patch -> patches/fix.patch with patches -> v2/inner,
# changelog docs/CHANGES with docs -> share/docs, and changelog uplink/../up.log with
# uplink -> v2/inner, whose .. leaves the link target (v2/up.log; a lexical .. would look
# for a root up.log and never visit uplink). The directory links stay out of the deletion
# lists, deploy and aur-push accept the recipe, and an unreferenced directory link is
# still pruned.
mkdir -p "$clone/v2/inner" "$clone/share/docs"
printf 'fix\n' > "$clone/v2/inner/fix.patch"
printf 'up\n' > "$clone/v2/up.log"
printf 'changes\n' > "$clone/share/docs/CHANGES"
ln -s v2/inner "$clone/patches"
ln -s patches/fix.patch "$clone/dir.patch"
ln -s share/docs "$clone/docs"
ln -s v2/inner "$clone/uplink"
ln -s v2 "$clone/orphan.dir"
git -C "$clone" add v2 share patches dir.patch docs uplink orphan.dir
git -C "$clone" commit -q -m 'Add symlinked directories'
[[ ! -e "$clone/up.log" && ! -e "$clone/share/CHANGELOG.md" ]] || fail "the fixture holds a file the .. cases must not find"
{
    srcinfo_with fix.patch alias.patch src.patch dir.patch | sed 's/^\tarch = any$/&\n\tchangelog = NEWS/'
    printf '\tchangelog = HISTORY\n\npkgname = demopkg-docs\n\tchangelog = docs/CHANGES\n'
    printf '\npkgname = demopkg-up\n\tchangelog = uplink/../up.log\n'
} > "$tmp/dir.srcinfo"
export FAKE_SRCINFO="$tmp/dir.srcinfo"
cp "$tmp/dir.srcinfo" "$repo/aur/.SRCINFO"
write_config 'extra_files: [fix.patch]' 'prune_extra_files: true'
for args in '' --diff; do
    expect_status "dir-status${args:+-diff}" 3 ${args:+"$args"}
    grep -Eq '(patches|docs|dir\.patch|uplink|v2|share)( will be deleted|\): pending deletion)' "$tmp/dir-status${args:+-diff}.out" \
        && fail "aur-status promised to delete a link a directory-symlink path keeps" "dir-status${args:+-diff}"
done
grep -Fq 'dropped extra file orphan.dir will be deleted' "$tmp/dir-status.out" \
    || fail "aur-status did not report the unreferenced orphan.dir link" dir-status
run dir-dry --dry-run aur-deploy || fail "--dry-run aur-deploy with directory-symlink paths failed" dir-dry
[[ "$(grep '^deleted file: ' "$tmp/dir-dry.out")" == 'deleted file: orphan.dir' ]] \
    || fail "--dry-run aur-deploy did not preview exactly orphan.dir" dir-dry
run dir-deploy aur-deploy || fail "aur-deploy with directory-symlink paths failed" dir-deploy
name_for_fail=dir-deploy expect_tree PKGBUILD .SRCINFO .gitignore .gitmodules .nvchecker.toml fix.patch vendor \
    alias.patch sub real.patch NEWS CHANGELOG.md vendor.install shared.install real.install HISTORY src.patch \
    v2 share patches dir.patch docs uplink
[[ "$(git -C "$upstream" ls-tree master patches docs dir.patch uplink | cut -d' ' -f1)" == $'120000\n120000\n120000\n120000' ]] \
    || fail "the pushed tree lost a directory link" dir-deploy
# aur-push checks the commit it publishes, where the walk reads tree entries.
run dir-push --dry-run aur-push || fail "--dry-run aur-push with directory-symlink paths failed" dir-push
# A .. after a link leaves its target (docs/../CHANGELOG.md is share/CHANGELOG.md, absent,
# though a lexical .. finds the root CHANGELOG.md); a path climbing above the root, ending
# at a directory, or naming a file as a directory is refused too.
for bad in 'docs/../CHANGELOG.md' 'patches/../../../up.log' 'docs' 'patches/fix.patch/'; do
    sed "s|^\tchangelog = uplink/\.\./up\.log\$|\tchangelog = $bad|" "$tmp/dir.srcinfo" > "$tmp/bad.srcinfo"
    grep -Fxq "	changelog = $bad" "$tmp/bad.srcinfo" || fail "the bad fixture does not name $bad"
    export FAKE_SRCINFO="$tmp/bad.srcinfo"
    cp "$tmp/bad.srcinfo" "$repo/aur/.SRCINFO"
    head_before=$(head_of "$clone")
    if run dir-bad aur-deploy; then
        fail "aur-deploy accepted changelog = $bad" dir-bad
    fi
    grep -Fq ".SRCINFO names $bad, a local file the AUR build cannot fetch" "$tmp/dir-bad.out" "$tmp/dir-bad.err" \
        || fail "aur-deploy did not name changelog = $bad" dir-bad
    [[ "$(head_of "$clone")" == "$head_before" ]] || fail "a refused deploy of changelog = $bad committed" dir-bad
done
export FAKE_SRCINFO="$tmp/dir.srcinfo"
cp "$tmp/dir.srcinfo" "$repo/aur/.SRCINFO"

if [[ -f "$ROOT/doc/AUR.md" ]]; then
    grep -Fq -- '- **`prune_extra_files`**' "$ROOT/doc/AUR.md" || fail "doc/AUR.md does not name prune_extra_files"
else
    printf 'SKIP: doc/AUR.md absent (trimmed source tree), prune_extra_files doc row not run\n'
fi

# A failing mktemp stops this file before it builds a fixture path from an empty tmp:
# the mkdir probe logs any call, which would otherwise create $tmp/bin as /bin and write
# the command stubs there. The probes are functions, so they also run when the temp
# mount is noexec.
if ! fixture_mktemp_probe_child; then
    if fixture_probe_failing_mktemp "$ROOT/tests/test-aur-prune-extra.sh" "$tmp/probe.log" >"$tmp/probe.out" 2>&1; then
        fail "test-aur-prune-extra.sh succeeded although mktemp failed" probe
    fi
    grep -q '^mktemp ' "$tmp/probe.log" || fail "the failing mktemp probe never ran" probe
    if grep -q '^mkdir ' "$tmp/probe.log"; then
        cat "$tmp/probe.log"
        fail "test-aur-prune-extra.sh created directories after mktemp failed" probe
    fi
fi

echo "PASS: aur_integration.prune_extra_files status, dry run, deploy, refusals and rollback"
