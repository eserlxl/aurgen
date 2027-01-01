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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-aur-status.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" GNUPGHOME="$tmp/gnupg"
export TMPDIR="$tmp" XDG_CACHE_HOME="$tmp/cache" AURGEN_LOG="$tmp/aurgen.log" AURGEN_ERROR_LOG="$tmp/err.log"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
mkdir -m 700 "$GNUPGHOME"
: > "$AURGEN_ERROR_LOG"
# Scratch-repo commits must never sign with the user's key (commit.gpgsign in ~/.gitconfig).
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=tag.gpgsign GIT_CONFIG_VALUE_1=false
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_MODE AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF AURGEN_CONFIG_ACTION \
    DRY_RUN OUT_DIR AUR_DIR PROJECT_ROOT PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO \
    AURGEN_TEST_DESC AURGEN_TEST_GH_DESC \
    PKG_NAME PKG_DESCRIPTION PKG_GPG_KEY PKG_INSTALL PKG_CHECK PKG_SOURCE \
    PKG_DEPENDS PKG_OPTDEPENDS PKG_MAKEDEPENDS PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS \
    AURGEN_DOCTOR_ONLINE SSH_AUTH_SOCK SSH_AGENT_PID

export color_enabled=0
export DEBUG_LEVEL=0

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/aur-integration.sh
source "$ROOT/lib/aur-integration.sh"

log() { :; }

# get_aur_status ends in aur_web_version, which curls the AUR RPC; never reach it.
stub="$tmp/bin"
mkdir -p "$stub"
PATH="$stub:$PATH"

install_curl_stub() {
    printf '%s\n' '#!/bin/bash' "$1" >| "$stub/curl"
    chmod +x "$stub/curl"
}
install_curl_stub 'exit 1'
# aur-status runs gen_pkgbuild0, which asks gh for the repo description: keep it off GitHub.
export GH_ARGV_LOG="$tmp/gh.argv"
: >| "$GH_ARGV_LOG"
cat >| "$stub/gh" << 'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_ARGV_LOG"
exit 1
EOF
chmod +x "$stub/gh"
# OpenSSH ignores the redirected HOME: record any direct ssh call instead of logging in to the AUR.
export SSH_ARGV_LOG="$tmp/ssh.argv"
: >| "$SSH_ARGV_LOG"
cat >| "$stub/ssh" << 'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$SSH_ARGV_LOG"
exit 255
EOF
chmod +x "$stub/ssh"

export AUR_REPO_DIR="$tmp/aur"
repo="$AUR_REPO_DIR/demopkg"
mkdir -p "$repo"
git -C "$repo" init -q -b main
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
printf 'hello\n' > "$repo/PKGBUILD"
git -C "$repo" add PKGBUILD
git -C "$repo" commit -q -m init
printf 'changed\n' > "$repo/PKGBUILD"

if ! get_aur_status demopkg >|"$tmp/status.out"; then
    echo "modified repository status returned non-zero"
    exit 1
fi
if ! grep -F -x -q '   M PKGBUILD' "$tmp/status.out"; then
    echo "modified file line is not indented by two spaces"
    cat "$tmp/status.out"
    exit 1
fi

if get_aur_status missingpkg >|"$tmp/missing.out"; then
    echo "missing repository returned 0"
    exit 1
fi
if ! grep -F -q 'Status: Repository does not exist' "$tmp/missing.out"; then
    echo "missing repository status text changed"
    cat "$tmp/missing.out"
    exit 1
fi
if grep -q '^Version:' "$tmp/status.out"; then
    echo "version line printed without .SRCINFO"
    cat "$tmp/status.out"
    exit 1
fi

write_srcinfo() {
    local path="$1"
    local pkgver="$2"
    local pkgrel="$3"
    printf 'pkgbase = demopkg\n\tpkgver = %s\n\tpkgrel = %s\n' "$pkgver" "$pkgrel" >|"$path"
}

export PROJECT_ROOT="$tmp/project" LIB_INSTALL_DIR="$ROOT/lib"
generated="$PROJECT_ROOT/generated"
export SRCINFO="$generated/.SRCINFO" PKGBUILD="$generated/PKGBUILD" AUR_DIR="$PROJECT_ROOT/aur"
mkdir -p "$generated" "$AUR_DIR"
cp "$repo/PKGBUILD" "$PKGBUILD"
write_srcinfo "$SRCINFO" "1.2.3" "1"
write_srcinfo "$repo/.SRCINFO" "1.2.3" "1"

if ! get_aur_status demopkg >|"$tmp/same.out"; then
    echo "matching versions returned non-zero"
    exit 1
fi
if ! grep -F -q 'Version: AUR 1.2.3-1, generated 1.2.3-1 (up to date)' "$tmp/same.out"; then
    echo "matching versions did not report up to date"
    cat "$tmp/same.out"
    exit 1
fi

printf "pkgname=demopkg\ninstall='demopkg.install'\n" >|"$PKGBUILD"
cp "$PKGBUILD" "$repo/PKGBUILD"
printf 'pkgname = demopkg\n\tinstall = demopkg.install\npkgname = demopkg-extra\n\tinstall = extra.install\n' >> "$SRCINFO"
cp "$SRCINFO" "$repo/.SRCINFO"
printf 'post_install() { :; }\n' >|"$generated/demopkg.install"
cp "$generated/demopkg.install" "$repo/demopkg.install"
cp "$repo/demopkg.install" "$AUR_DIR/extra.install"
cp "$AUR_DIR/extra.install" "$repo/extra.install"

for scriptlet_case in unchanged changed missing-clone missing-source fallback missing-split; do
    scriptlet_rc=0
    scriptlet_want=3
    scriptlet_verdict='deploy pending; install scriptlet differs or is missing'
    case "$scriptlet_case" in
        unchanged)
            scriptlet_want=0
            scriptlet_verdict='up to date'
            ;;
        changed) printf 'post_install() { echo changed; }\n' >|"$generated/demopkg.install" ;;
        missing-clone) rm "$repo/demopkg.install" ;;
        missing-source)
            cp "$generated/demopkg.install" "$repo/demopkg.install"
            rm "$generated/demopkg.install"
            ;;
        fallback)
            cp "$repo/demopkg.install" "$AUR_DIR/demopkg.install"
            scriptlet_want=0
            scriptlet_verdict='up to date'
            ;;
        missing-split) rm "$repo/extra.install" ;;
    esac
    AURGEN_STATUS_DIFF=1 get_aur_status demopkg >|"$tmp/scriptlet-$scriptlet_case.out" || scriptlet_rc=$?
    if [[ "$scriptlet_rc" -ne "$scriptlet_want" ]] \
        || ! grep -F -q "Version: AUR 1.2.3-1, generated 1.2.3-1 ($scriptlet_verdict)" "$tmp/scriptlet-$scriptlet_case.out"; then
        echo "$scriptlet_case scriptlet: exit $scriptlet_rc, expected $scriptlet_want and $scriptlet_verdict"
        cat "$tmp/scriptlet-$scriptlet_case.out"
        exit 1
    fi
done
grep -Fq 'Diff (extra.install): missing in AUR clone' "$tmp/scriptlet-missing-split.out" || {
    echo "--diff missed the split-package install scriptlet"
    exit 1
}
cp "$AUR_DIR/extra.install" "$repo/extra.install"
# A linked .SRCINFO must also be skipped when status reads the clone version.
write_srcinfo "$tmp/external" external-content-marker 1
for path in "$AUR_DIR/extra.install" "$repo/PKGBUILD" "$repo/.SRCINFO" "$repo/extra.install" "$repo/demopkg.install"; do
    mv -- "$path" "$tmp/saved-artifact"
    target="$tmp/external"
    # Comparing through this link would incorrectly report an up-to-date clone.
    [[ "$path" != "$repo/demopkg.install" ]] || target="$AUR_DIR/demopkg.install"
    ln -s -- "$target" "$path"
    status_rc=0
    AURGEN_STATUS_DIFF=1 get_aur_status demopkg >|"$tmp/unsafe.out" 2>&1 || status_rc=$?
    if (( status_rc != 3 )) || ! grep -Fq -- "$path" "$tmp/unsafe.out" || grep -Fq 'external-content-marker' "$tmp/unsafe.out"; then
        echo "status --diff did not safely reject $path"
        exit 1
    fi
    mv -fT -- "$tmp/saved-artifact" "$path"
done
printf 'pkgname=demopkg\n' >|"$PKGBUILD"
cp "$PKGBUILD" "$repo/PKGBUILD"
unset PKGBUILD AUR_DIR PROJECT_ROOT
write_srcinfo "$SRCINFO" "1.2.3" "1"
write_srcinfo "$repo/.SRCINFO" "1.2.3" "1"

printf '\tdepends = bash\n' >> "$SRCINFO"
metadata_rc=0
get_aur_status demopkg >|"$tmp/metadata.out" || metadata_rc=$?
if [[ "$metadata_rc" -ne 3 ]]; then
    echo "differing metadata returned $metadata_rc, expected 3"
    cat "$tmp/metadata.out"
    exit 1
fi
if ! grep -F -q 'Version: AUR 1.2.3-1, generated 1.2.3-1 (deploy pending; only metadata differs)' "$tmp/metadata.out"; then
    echo "differing metadata did not report deploy pending"
    cat "$tmp/metadata.out"
    exit 1
fi

write_srcinfo "$SRCINFO" "1.2.4" "1"
diff_rc=0
get_aur_status demopkg >|"$tmp/diff.out" || diff_rc=$?
if [[ "$diff_rc" -ne 3 ]]; then
    echo "differing versions returned $diff_rc, expected 3"
    cat "$tmp/diff.out"
    exit 1
fi
if ! grep -F -q 'Version: AUR 1.2.3-1, generated 1.2.4-1 (deploy pending)' "$tmp/diff.out"; then
    echo "differing versions did not report deploy pending"
    cat "$tmp/diff.out"
    exit 1
fi

# Later checks call get_aur_status again and expect a match.
write_srcinfo "$SRCINFO" "1.2.3" "1"

# Static recipe references: the candidate indices a PKGBUILD may name, read the way
# makepkg --printsrcinfo reads install= and source*= without running the recipe.
assert_recipe_refs() {
    local label="$1" want="$2" recipe="$3" got
    shift 3
    printf '%s\n' "$recipe" >| "$tmp/refs.PKGBUILD"
    got="$(_aur_recipe_hook_references "$tmp/refs.PKGBUILD" "$@" | tr '\n' ' ')"
    if [[ "$got" != "$want" ]]; then
        echo "recipe references ($label): got '$got', expected '$want'"
        cat "$tmp/refs.PKGBUILD"
        exit 1
    fi
}
assert_recipe_refs literal '1 ' $'pkgname=demopkg\ninstall=old.install' old.install new.install
assert_recipe_refs pkgname '1 ' $'pkgname=demopkg\ninstall="$pkgname.install"' demopkg.install old.install
assert_recipe_refs split '2 3 ' $'pkgname=(a b)\npkgbase=base\npackage_b() {\n  install=$pkgname.install\n}\npackage_a() { install="${pkgbase}.install"; }' \
    a.install b.install base.install x.install
assert_recipe_refs pkgbase-default '1 ' $'pkgname=(a b)\npackage_b() {\n  install=$pkgbase.install\n}' a.install b.install
assert_recipe_refs package-each '1 2 ' $'pkgname=(a)\npkgname+=(b)\npackage() {\n  install=$pkgname.install\n}' a.install b.install c.install
assert_recipe_refs ops '1 ' $'_pkgname=Foo-Bar\npkgname=${_pkgname,,}\ninstall=${pkgname//-/_}.install' foo_bar.install old.install
# makepkg finds a local source under its download name before "::", else its last path
# component, in the build directory.
assert_recipe_refs local-source '1 2 ' $'pkgname=x\nsource=(./old.install sub/new.install)' old.install new.install other.install
assert_recipe_refs source-alias '1 ' $'pkgname=x\nsource=(\'fix.patch::target\')' fix.patch target
assert_recipe_refs source-subdir '1 ' $'pkgname=x\nsource_x86_64=(\'patches/fix.patch\')' fix.patch patches
# += extends the install= or changelog= value so far, at the top level and in package functions.
assert_recipe_refs changelog-append '1 ' $'pkgname=x\nchangelog=notes\nchangelog+=.txt' notes.txt other.txt
assert_recipe_refs install-append '1 ' $'pkgname=demopkg\ninstall=$pkgname\ninstall+=.install' demopkg.install x.install
assert_recipe_refs package-append '1 2 ' $'pkgname=demopkg\npackage() {\n  changelog=notes; changelog+=.txt\n  install=$pkgname\n  install+=.install\n}' \
    notes.txt demopkg.install other.txt
assert_recipe_refs split-append '1 2 ' $'pkgname=(demopkg b)\npackage_demopkg() {\n  install="$pkgname"; install+=.install\n}\npackage_b() {\n  changelog=notes\n  changelog+=".txt"\n}' \
    demopkg.install notes.txt b.install
# A conditional second value leaves the value += extends unknown.
assert_recipe_refs conditional-append '1 2 3 ' $'pkgname=x\nchangelog=a\nif true; then changelog=b; fi\nchangelog+=.txt' a b c.txt other
assert_recipe_refs unresolved-source '1 ' $'pkgname=x\nsource=("$_hook")' old.install
assert_recipe_refs conditional '1 ' $'pkgname=x\nif true; then install=old.install; fi' old.install
assert_recipe_refs top-level-call '1 ' $'pkgname=x\nprepare() { :; }\nprepare' old.install
assert_recipe_refs eval '1 ' $'pkgname=x\neval "install=old.install"' old.install
# Synced recipes keep a definite prediction: URLs, function-local code, the install command.
assert_recipe_refs urls '' $'pkgname=x\nsource=("https://e.com/$pkgname-1.tar.gz"{,.sig} "old.install::https://x/y" fix.patch "${_u}.tar.gz")' old.install
assert_recipe_refs function-scope '' $'pkgname=x\nprepare() {\n  source venv/bin/activate\n  for name in a b; do source+=(old.install); done\n  export -n source\n  [[ $x == !(foo) || $y =~ a|b ]] && eval x\n}' old.install
assert_recipe_refs install-command '' $'pkgname=x\npackage() {\n  install -Dm644 old.install "$pkgdir/x"\n}' old.install
assert_recipe_refs comment '' $'pkgname=x\n# install=old.install\npkgdesc="source install"' old.install
assert_recipe_refs heredoc '' $'pkgname=x\nbuild() {\n  cat <<EOF\n{\nEOF\n}\ninstall=new.install' old.install
# An arithmetic shift is not a heredoc, so the scan still reads the install= after it.
assert_recipe_refs arith-shift '1 ' $'pkgname=x\n_n=$(( 1 << 2 ))\ninstall=old.install' old.install
assert_recipe_refs arith-shift-var '1 ' $'pkgname=x\n_n=$(( _a << _b ))\ninstall=old.install' old.install
assert_recipe_refs arith-shift-assign '1 ' $'pkgname=x\n(( _n <<= _b ))\ninstall=old.install' old.install
assert_recipe_refs arith-shift-nested '' $'pkgname=x\n_n=$(( (_a) << _b ))\ninstall=new.install' old.install
# A heredoc that never closes hides the rest of the recipe: keep every candidate.
assert_recipe_refs heredoc-unclosed '1 ' $'pkgname=x\ncat <<EOF\ninstall=new.install' old.install


assert_web_line() {
    local name="$1"
    local line="$2"
    if ! get_aur_status demopkg >|"$tmp/$name.out"; then
        echo "$name returned non-zero"
        exit 1
    fi
    if ! grep -F -q "$line" "$tmp/$name.out"; then
        echo "$name did not print: $line"
        cat "$tmp/$name.out"
        exit 1
    fi
}

install_curl_stub "printf '%s\n' '{\"resultcount\":1,\"results\":[{\"Version\":\"1.2.3-1\"}]}'"
assert_web_line web-version 'AUR web: 1.2.3-1'

if get_aur_status missingpkg >|"$tmp/missing-web.out"; then
    echo "missing repository with web version returned 0"
    exit 1
fi
if ! grep -F -q 'AUR web: 1.2.3-1' "$tmp/missing-web.out"; then
    echo "missing repository did not print AUR web version"
    cat "$tmp/missing-web.out"
    exit 1
fi

install_curl_stub "printf '%s\n' '{\"resultcount\":0,\"results\":[]}'"
assert_web_line web-empty 'AUR web: not published'

install_curl_stub 'exit 1'
assert_web_line web-fail 'AUR web: unavailable'

# aurgen aur-status: the process exit is 0 for a match or a missing clone, and 3
# when a deploy or an unpushed commit is pending. A tag keeps git describe from
# tripping the error trap during PKGBUILD.0 generation.
proj="$tmp/proj"
cli_clones="$tmp/cli-clones"
mkdir -p "$proj/aur" "$cli_clones" "$tmp/cli-state" "$tmp/cli-data"
git -C "$proj" init -q -b main
git -C "$proj" config user.email "t@example.com"
git -C "$proj" config user.name "t"
git -C "$proj" config commit.gpgsign false
printf 'readme\n' > "$proj/README"
git -C "$proj" add README
git -C "$proj" commit -q -m init
git -C "$proj" tag v1.2.3
git -C "$proj" remote add origin "https://github.com/example/demopkg.git"
printf '%s\n' 'aur_integration:' "  aur_repo_dir: $cli_clones" 'package:' '  name: demopkg' >|"$proj/aur/aurgen.install.yaml"

cli_clone="$cli_clones/demopkg"
mkdir -p "$cli_clone"
git -C "$cli_clone" init -q -b main
git -C "$cli_clone" config user.email "t@example.com"
git -C "$cli_clone" config user.name "t"
git -C "$cli_clone" config commit.gpgsign false
printf 'pkg\n' > "$proj/aur/PKGBUILD"
write_srcinfo "$proj/aur/.SRCINFO" "1.2.3" "1"

assert_aur_status() {
    local name="$1"
    local want="$2"
    local needle="$3"
    local rc=0
    shift 3
    (
        cd "$proj" || exit 1
        env DEBUG_LEVEL=0 \
            PATH="$stub:$PATH" \
            XDG_STATE_HOME="$tmp/cli-state" \
            XDG_DATA_HOME="$tmp/cli-data" \
            "$ROOT/bin/aurgen" aur-status "$@"
    ) >|"$tmp/$name.out" 2>|"$tmp/$name.err" || rc=$?
    if [[ "$rc" -ne "$want" ]]; then
        echo "$name: exit $rc, expected $want"
        cat "$tmp/$name.out"
        cat "$tmp/$name.err"
        exit 1
    fi
    if grep -F -q '[FATAL]' "$tmp/$name.out" "$tmp/$name.err"; then
        echo "$name printed [FATAL]"
        cat "$tmp/$name.out"
        cat "$tmp/$name.err"
        exit 1
    fi
    if ! grep -F -q "$needle" "$tmp/$name.out"; then
        echo "$name did not print: $needle"
        cat "$tmp/$name.out"
        cat "$tmp/$name.err"
        exit 1
    fi
    if ! grep -F -q '=== AUR Integration Configuration ===' "$tmp/$name.out"; then
        echo "$name did not print the configuration block"
        cat "$tmp/$name.out"
        exit 1
    fi
}

assert_aur_status cli-empty 3 'deploy pending'
json_rc=0
(cd "$proj" && "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/empty.json" 2>|"$tmp/empty.err" || json_rc=$?
if (( json_rc != 3 )) || ! jq -e '
    .repo_exists == true and .pending == true and
    .aur_version == null and .generated_version == "1.2.3-1" and
    (.verdict | startswith("deploy pending") and contains("PKGBUILD") and contains(".SRCINFO"))
' "$tmp/empty.json" >/dev/null; then
    echo "empty clone JSON did not report the pending first deployment (exit $json_rc)"
    cat "$tmp/empty.json" "$tmp/empty.err"
    exit 1
fi

mv "$proj/aur/.SRCINFO" "$cli_clone/.SRCINFO"
assert_aur_status cli-missing-srcinfo 3 'missing generated .SRCINFO'
cp "$cli_clone/.SRCINFO" "$proj/aur/.SRCINFO"
mv "$proj/aur/PKGBUILD" "$cli_clone/PKGBUILD"
assert_aur_status cli-missing-recipe 3 'missing generated PKGBUILD'
cp "$cli_clone/PKGBUILD" "$proj/aur/PKGBUILD"

printf 'post_remove() { :; }\n' > "$cli_clone/old.install"
git -C "$cli_clone" add old.install
assert_aur_status cli-stale-hook 3 'stale install scriptlet old.install will be deleted'
# Complete metadata decides alone, so an edit that uses the tracked hook again makes the
# saved .SRCINFO stale: status must not promise the deletion.
printf 'pkgname = demopkg\n' >> "$proj/aur/.SRCINFO"
assert_aur_status cli-stale-hook-complete 3 'stale install scriptlet old.install will be deleted'
printf "pkg\ninstall='old.install'\n" >| "$proj/aur/PKGBUILD"
clone_state_before="$(git -C "$cli_clone" status --porcelain)"
assert_aur_status cli-reused-hook 3 'install scriptlet old.install is not in .SRCINFO, but PKGBUILD may use it'
if grep -F -q 'old.install will be deleted' "$tmp/cli-reused-hook.out" \
    || [[ "$(git -C "$cli_clone" status --porcelain)" != "$clone_state_before" ]]; then
    echo "status promised to delete a hook the edited recipe uses, or changed the clone"
    cat "$tmp/cli-reused-hook.out"
    exit 1
fi
# --diff lists only the deletions the verdict promises: the reused hook stays out, while an
# unrelated stale hook beside it is still listed.
printf 'post_remove() { :; }\n' > "$cli_clone/gone.install"
git -C "$cli_clone" add gone.install
assert_aur_status cli-reused-hook-diff 3 'Diff (gone.install): pending deletion from AUR clone' --diff
if grep -F -q 'Diff (old.install): pending deletion from AUR clone' "$tmp/cli-reused-hook-diff.out"; then
    echo "status --diff listed a hook the edited recipe uses for deletion"
    cat "$tmp/cli-reused-hook-diff.out"
    exit 1
fi
assert_aur_status cli-reused-hook-diff 3 'Diff (old.install): not in .SRCINFO, but PKGBUILD may use it; regenerate .SRCINFO to see whether deploy deletes it' --diff
# A hook name the scanner cannot resolve statically holds back every deletion promise, but
# --diff still lists each candidate deploy may delete instead of dropping it.
printf '%s\n' 'pkgname=demo-git' 'install="${pkgname%-*}.install"' >| "$proj/aur/PKGBUILD"
printf 'install = demo.install\n' >> "$proj/aur/.SRCINFO"
printf 'post_remove() { :; }\n' > "$cli_clone/legacy.install"
git -C "$cli_clone" add legacy.install
assert_aur_status cli-pattern-hook-diff 3 'Diff (legacy.install): not in .SRCINFO, but PKGBUILD may use it; regenerate .SRCINFO to see whether deploy deletes it' --diff
if grep -F -q 'legacy.install will be deleted' "$tmp/cli-pattern-hook-diff.out" \
    || grep -F -q 'Diff (legacy.install): pending deletion from AUR clone' "$tmp/cli-pattern-hook-diff.out"; then
    echo "status promised to delete a hook an unresolved install= may name"
    cat "$tmp/cli-pattern-hook-diff.out"
    exit 1
fi
printf 'pkg\n' >| "$proj/aur/PKGBUILD"
write_srcinfo "$proj/aur/.SRCINFO" "1.2.3" "1"
git -C "$cli_clone" rm -q --cached -- old.install gone.install legacy.install
git -C "$cli_clone" add PKGBUILD .SRCINFO
git -C "$cli_clone" commit -q -m init
assert_aur_status cli-match 0 'Version: AUR 1.2.3-1, generated 1.2.3-1 (up to date)'
# aur-status is read-only: it no longer generates PKGBUILD.0, so it never asks gh for metadata.
if grep -F -q 'repo view' "$GH_ARGV_LOG"; then
    echo "aur-status ran PKGBUILD.0 generation (gh repo view)"
    cat "$GH_ARGV_LOG"
    exit 1
fi

write_srcinfo "$proj/aur/.SRCINFO" "1.2.3" "2"
assert_aur_status cli-pkgrel 3 'Version: AUR 1.2.3-1, generated 1.2.3-2 (deploy pending)'

write_srcinfo "$proj/aur/.SRCINFO" "1.2.3" "1"
cli_upstream="$tmp/cli-upstream.git"
git init -q --bare -b main "$cli_upstream"
# Pushes go only to the AUR: its SSH URL is served from the local bare repository.
cat > "$stub/aur-ssh" <<'EOF'
#!/bin/bash
cmd="${*: -1}"
case "$cmd" in
    "git-receive-pack '/demopkg.git'"|"git-upload-pack '/demopkg.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
esac
exit 1
EOF
chmod +x "$stub/aur-ssh"
unset GIT_SSH_COMMAND
export GIT_SSH="$stub/aur-ssh" GIT_SSH_VARIANT=simple GIT_ALLOW_PROTOCOL=file:ssh AUR_FAKE_REMOTE="$cli_upstream"
git -C "$cli_clone" remote add origin "ssh://aur@aur.archlinux.org/demopkg.git"
# A first deploy to an empty AUR repo: a local commit, no origin/master yet.
assert_aur_status cli-unpushed 3 'Version: AUR 1.2.3-1, generated 1.2.3-1 (up to date)'
if aur_ahead_count "$cli_clone" >|"$tmp/ahead.out"; then
    echo "ahead count succeeded without an upstream ref"
    exit 1
fi
git -C "$cli_clone" push -q -u origin main
git -C "$cli_clone" push -q origin HEAD:master
git -C "$cli_clone" commit -q --allow-empty -m published
git -C "$cli_clone" push -q origin main

# Status counts against the tracking branch; a push goes to origin's master and counts against it.
# The old single count let origin/main hide the published commit that origin/master still lacks.
assert_ahead_paths() (
    local count="$1" publish="$2"
    if [[ "$(aur_ahead_count "$cli_clone")" != "$count" ]]; then
        echo "ahead count did not use origin/main"
        exit 1
    fi
    export AURGEN_ERROR_LOG="$tmp/ahead-err.log"
    # shellcheck source=../lib/colors.sh
    source "$ROOT/lib/colors.sh"
    color_enabled=0 init_colors
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    # shellcheck source=../lib/modes/aur-deploy.sh
    source "$ROOT/lib/modes/aur-deploy.sh"
    export LIB_INSTALL_DIR="$ROOT/lib" AUR_DIR="$proj/aur"
    export SRCINFO="$tmp/deploy/.SRCINFO" PKGBUILD="$tmp/deploy/PKGBUILD"
    mkdir -p "$tmp/deploy"
    cp "$cli_clone/PKGBUILD" "$PKGBUILD"
    cp "$cli_clone/.SRCINFO" "$SRCINFO"
    log() { printf '%s\n' "$*"; }

    dry_run=1 mode_aur_push >|"$tmp/push-count.out"
    if (( publish == 0 )); then
        grep -F -q 'Nothing to push' "$tmp/push-count.out" || exit 1
    else
        grep -F -q "Would push $publish commit(s)" "$tmp/push-count.out" || exit 1
    fi

    push_to_aur() { echo 'push requested'; }
    dry_run=0 deploy_to_aur demopkg >|"$tmp/deploy-count.out"
    if (( publish == 0 )); then
        if grep -F -q 'push requested' "$tmp/deploy-count.out"; then
            echo "deploy retried a push despite being up to date with origin/master"
            exit 1
        fi
    else
        grep -F -q 'push requested' "$tmp/deploy-count.out" || exit 1
    fi
)

# The old expectation (exit 0) pinned a status/push mismatch: aur-push publishes this commit.
assert_aur_status cli-tracking-main 3 'Remote Status: ## main...origin/main'
json_rc=0
(cd "$proj" && env XDG_STATE_HOME="$tmp/cli-state" XDG_DATA_HOME="$tmp/cli-data" PATH="$stub:$PATH" \
    "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/tracking.json" 2>|"$tmp/tracking.err" || json_rc=$?
if (( json_rc != 3 )) || ! jq -e '.pending == true and .ahead_count == 1' "$tmp/tracking.json" >/dev/null; then
    echo "status did not report the commit aur-push would publish (exit $json_rc)"
    cat "$tmp/tracking.json" "$tmp/tracking.err"
    exit 1
fi
assert_ahead_paths 0 1 || exit 1
printf 'ahead\n' >> "$cli_clone/PKGBUILD"
git -C "$cli_clone" add PKGBUILD
git -C "$cli_clone" commit -q -m ahead
git -C "$cli_clone" commit -q --allow-empty -m ahead-again
assert_aur_status cli-ahead 3 'Remote Status: ## main...origin/main [ahead 2]'
assert_ahead_paths 2 3 || exit 1

git -C "$cli_clone" branch --unset-upstream
if [[ "$(aur_ahead_count "$cli_clone")" != 3 ]]; then
    echo "ahead count did not fall back to origin/master"
    exit 1
fi

printf 'pkgbase = noclone\n\tpkgver = 1.0.0\n\tpkgrel = 1\n' >|"$proj/aur/.SRCINFO"
assert_aur_status cli-missing 0 'Status: Repository does not exist'

# --diff shows unified diff against local AUR clone for differing PKGBUILD/.SRCINFO
diff_proj="$tmp/diff-proj"
diff_clones="$tmp/diff-clones"
diff_clone="$diff_clones/diffpkg"
mkdir -p "$diff_proj/aur" "$diff_clone"
git -C "$diff_proj" init -q -b main
git -C "$diff_proj" config user.email "t@example.com"
git -C "$diff_proj" config user.name "t"
git -C "$diff_proj" config commit.gpgsign false
printf 'readme\n' > "$diff_proj/README"
git -C "$diff_proj" add README
git -C "$diff_proj" commit -q -m init
git -C "$diff_proj" tag v1.0.0
git -C "$diff_proj" remote add origin https://github.com/example/diff-proj.git
cat >| "$diff_proj/aur/aurgen.install.yaml" <<EOF
package:
  name: diffpkg
aur_integration:
  aur_repo_dir: $diff_clones
  auto_push: false
EOF
printf 'pkgname=diffpkg\npkgver=1.0.0\npkgrel=1\n' >| "$diff_proj/aur/PKGBUILD"
printf 'pkgbase = diffpkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n' >| "$diff_proj/aur/.SRCINFO"
git -C "$diff_clone" init -q -b main
git -C "$diff_clone" config user.email "t@example.com"
git -C "$diff_clone" config user.name "t"
git -C "$diff_clone" config commit.gpgsign false
printf 'pkgname=diffpkg\npkgver=1.0.0\npkgrel=1\n' >| "$diff_clone/PKGBUILD"
printf 'pkgbase = diffpkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n' >| "$diff_clone/.SRCINFO"
git -C "$diff_clone" add PKGBUILD .SRCINFO
git -C "$diff_clone" commit -q -m init
diff_upstream="$tmp/diff-upstream.git"
git init -q --bare -b main "$diff_upstream"
git -C "$diff_clone" remote add origin "$diff_upstream"
git -C "$diff_clone" push -q -u origin main

diff_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --diff aur-status) >|"$tmp/diff-clean.out" 2>|"$tmp/diff-clean.err" || diff_rc=$?
(( diff_rc == 0 )) || { echo "--diff up-to-date exited $diff_rc"; cat "$tmp/diff-clean.out" "$tmp/diff-clean.err"; exit 1; }
grep -Fq 'Diff (PKGBUILD): identical' "$tmp/diff-clean.out" || { echo "--diff missing identical PKGBUILD line"; cat "$tmp/diff-clean.out"; exit 1; }
grep -Fq 'Diff (.SRCINFO): identical' "$tmp/diff-clean.out" || { echo "--diff missing identical .SRCINFO line"; cat "$tmp/diff-clean.out"; exit 1; }

# --json on up-to-date repo emits pure JSON on stdout (no [INFO] leaks even under RELEASE=0)
json_rc=0
(cd "$diff_proj" && RELEASE=0 PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/json-clean.out" 2>|"$tmp/json-clean.err" || json_rc=$?
(( json_rc == 0 )) || { echo "--json up-to-date exited $json_rc"; cat "$tmp/json-clean.out" "$tmp/json-clean.err"; exit 1; }
python3 - "$tmp/json-clean.out" <<'PY' || { echo "--json clean output invalid"; cat "$tmp/json-clean.out"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["package"] == "diffpkg"
assert d["repo_exists"] is True
assert d["git_clean"] is True
assert d["ahead_count"] == 0
assert d["behind_count"] == 0
assert d["pending"] is False
assert d["verdict"] == "up to date"
assert d["aur_integration"]["auto_push"] is False
assert d["aur_out_of_date"] is None and d["aur_orphaned"] is None
PY

# A flagged, orphaned AUR package reports both facts as --json fields; the text line keeps its notes.
# These web flags are informational: the deployment verdict stays clean and the exit code stays 0.
install_curl_stub "printf '%s\n' '{\"resultcount\":1,\"results\":[{\"Version\":\"1.2.3-1\",\"OutOfDate\":1700000000,\"Maintainer\":null}]}'"
json_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/json-flag.out" 2>|"$tmp/json-flag.err" || json_rc=$?
(( json_rc == 0 )) || { echo "--json flagged package exited $json_rc instead of 0"; cat "$tmp/json-flag.out" "$tmp/json-flag.err"; exit 1; }
python3 - "$tmp/json-flag.out" <<'PY' || { echo "--json out-of-date/orphaned fields wrong"; cat "$tmp/json-flag.out" "$tmp/json-flag.err"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["aur_out_of_date"] == "2023-11-14", d["aur_out_of_date"]
assert d["aur_orphaned"] is True, d["aur_orphaned"]
assert d["aur_web"] == "1.2.3-1 (flagged out of date since 2023-11-14) (orphaned)", d["aur_web"]
assert d["pending"] is False, d["pending"]
assert d["verdict"] == "up to date", d["verdict"]
PY
install_curl_stub "printf '%s\n' '{\"resultcount\":1,\"results\":[{\"Version\":\"1.2.3-1\",\"OutOfDate\":null,\"Maintainer\":\"someone\"}]}'"
json_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/json-kept.out" 2>|"$tmp/json-kept.err" || json_rc=$?
(( json_rc == 0 )) || { echo "--json maintained package exited $json_rc instead of 0"; cat "$tmp/json-kept.out" "$tmp/json-kept.err"; exit 1; }
python3 - "$tmp/json-kept.out" <<'PY' || { echo "--json maintained package fields wrong"; cat "$tmp/json-kept.out" "$tmp/json-kept.err"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["aur_out_of_date"] is None and d["aur_orphaned"] is False, d
assert d["pending"] is False, d["pending"]
assert d["verdict"] == "up to date", d["verdict"]
PY
install_curl_stub 'exit 1'

# Change generated PKGBUILD and .SRCINFO, verify --diff shows diff -u and --json returns exit 3 pending
# Finding 1: a mode-only (+x) change on a tracked file must also report deploy pending (exit 3) and mode diff.
chmod +x "$diff_proj/aur/PKGBUILD"
mode_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --diff aur-status) >|"$tmp/diff-mode.out" 2>|"$tmp/diff-mode.err" || mode_rc=$?
(( mode_rc == 3 )) || { echo "mode-only change exited $mode_rc instead of 3"; cat "$tmp/diff-mode.out" "$tmp/diff-mode.err"; exit 1; }
grep -Fq 'Diff (PKGBUILD): mode differs (100644 -> 100755)' "$tmp/diff-mode.out" || { echo "--diff did not report PKGBUILD mode change"; cat "$tmp/diff-mode.out"; exit 1; }
chmod -x "$diff_proj/aur/PKGBUILD"

printf 'pkgname=diffpkg\npkgver=1.0.0\npkgrel=2\n' >| "$diff_proj/aur/PKGBUILD"
printf 'pkgbase = diffpkg\n\tpkgver = 1.0.0\n\tpkgrel = 2\n' >| "$diff_proj/aur/.SRCINFO"
diff_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --diff aur-status) >|"$tmp/diff-pend.out" 2>|"$tmp/diff-pend.err" || diff_rc=$?
(( diff_rc == 3 )) || { echo "--diff pending exited $diff_rc instead of 3"; cat "$tmp/diff-pend.out" "$tmp/diff-pend.err"; exit 1; }
grep -Fq -- '+pkgrel=2' "$tmp/diff-pend.out" || { echo "--diff did not print unified PKGBUILD diff"; cat "$tmp/diff-pend.out"; exit 1; }
grep -Fq -- '+	pkgrel = 2' "$tmp/diff-pend.out" || { echo "--diff did not print unified .SRCINFO diff"; cat "$tmp/diff-pend.out"; exit 1; }

json_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/json-pend.out" 2>|"$tmp/json-pend.err" || json_rc=$?
(( json_rc == 3 )) || { echo "--json pending exited $json_rc instead of 3"; cat "$tmp/json-pend.out" "$tmp/json-pend.err"; exit 1; }
python3 - "$tmp/json-pend.out" <<'PY' || { echo "--json pending output invalid"; cat "$tmp/json-pend.out"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["package"] == "diffpkg"
assert d["aur_version"] == "1.0.0-1"
assert d["generated_version"] == "1.0.0-2"
assert d["verdict"] == "deploy pending"
assert d["pending"] is True
PY

# Epoch differences at the same pkgver-pkgrel must appear in version strings and verdict (prose + --json)
printf 'pkgname=diffpkg\npkgver=1.0.0\npkgrel=1\nepoch=1\n' >| "$diff_clone/PKGBUILD"
printf 'pkgbase = diffpkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n\tepoch = 1\n' >| "$diff_clone/.SRCINFO"
git -C "$diff_clone" add PKGBUILD .SRCINFO
git -C "$diff_clone" commit -q -m 'epoch 1'
printf 'pkgname=diffpkg\npkgver=1.0.0\npkgrel=1\nepoch=2\n' >| "$diff_proj/aur/PKGBUILD"
printf 'pkgbase = diffpkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n\tepoch = 2\n' >| "$diff_proj/aur/.SRCINFO"
ep_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/epoch-prose.out" 2>|"$tmp/epoch-prose.err" || ep_rc=$?
(( ep_rc == 3 )) || { echo "epoch bump prose exited $ep_rc instead of 3"; cat "$tmp/epoch-prose.out" "$tmp/epoch-prose.err"; exit 1; }
grep -Fq 'Version: AUR 1:1.0.0-1, generated 2:1.0.0-1 (deploy pending)' "$tmp/epoch-prose.out" || { echo "epoch bump prose version mismatch"; cat "$tmp/epoch-prose.out"; exit 1; }
ep_json_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/epoch-json.out" 2>|"$tmp/epoch-json.err" || ep_json_rc=$?
(( ep_json_rc == 3 )) || { echo "epoch bump --json exited $ep_json_rc instead of 3"; cat "$tmp/epoch-json.out" "$tmp/epoch-json.err"; exit 1; }
python3 - "$tmp/epoch-json.out" <<'PY' || { echo "epoch bump --json invalid"; cat "$tmp/epoch-json.out"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["aur_version"] == "1:1.0.0-1"
assert d["generated_version"] == "2:1.0.0-1"
assert d["verdict"] == "deploy pending"
assert d["pending"] is True
PY

# Behind-upstream clone surfaces Behind: line (prose) and behind_count (--json) without changing 0/3 exit codes
git -C "$diff_clone" push -q origin main
printf 'pkgname=diffpkg\npkgver=1.0.0\npkgrel=1\nepoch=1\n' >| "$diff_proj/aur/PKGBUILD"
printf 'pkgbase = diffpkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n\tepoch = 1\n' >| "$diff_proj/aur/.SRCINFO"
peer_clone="$tmp/diff-peer"
git clone -q "$diff_upstream" "$peer_clone"
git -C "$peer_clone" config user.email "p@example.com"
git -C "$peer_clone" config user.name "p"
git -C "$peer_clone" config commit.gpgsign false
git -C "$peer_clone" commit -q --allow-empty -m 'peer 1'
git -C "$peer_clone" commit -q --allow-empty -m 'peer 2'
git -C "$peer_clone" push -q origin main
git -C "$diff_clone" fetch -q origin

if [[ "$(aur_behind_count "$diff_clone")" != 2 ]]; then
    echo "aur_behind_count did not report 2 behind tracking upstream"
    exit 1
fi
bh_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/behind-prose.out" 2>|"$tmp/behind-prose.err" || bh_rc=$?
(( bh_rc == 0 )) || { echo "behind-only prose exited $bh_rc instead of 0"; cat "$tmp/behind-prose.out" "$tmp/behind-prose.err"; exit 1; }
grep -Fq 'Remote Status: ## main...origin/main [behind 2]' "$tmp/behind-prose.out" || { echo "behind prose missing remote behind status"; cat "$tmp/behind-prose.out"; exit 1; }
grep -Fq "Behind: 2 commit(s) behind upstream; run git -C $(printf '%q' "$diff_clone") pull --ff-only" "$tmp/behind-prose.out" || { echo "behind prose missing Behind hint"; cat "$tmp/behind-prose.out"; exit 1; }

bh_json_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/behind-json.out" 2>|"$tmp/behind-json.err" || bh_json_rc=$?
(( bh_json_rc == 0 )) || { echo "behind-only --json exited $bh_json_rc instead of 0"; cat "$tmp/behind-json.out" "$tmp/behind-json.err"; exit 1; }
python3 - "$tmp/behind-json.out" <<'PY' || { echo "behind-only --json invalid"; cat "$tmp/behind-json.out"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ahead_count"] == 0
assert d["behind_count"] == 2
assert d["pending"] is False
assert d["verdict"] == "up to date"
PY

# Diverged clone (1 ahead, 2 behind): both counts reported and exit remains 3
git -C "$diff_clone" commit -q --allow-empty -m 'local ahead'
div_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/div-prose.out" 2>|"$tmp/div-prose.err" || div_rc=$?
(( div_rc == 3 )) || { echo "diverged prose exited $div_rc instead of 3"; cat "$tmp/div-prose.out" "$tmp/div-prose.err"; exit 1; }
grep -Fq "Behind: 2 commit(s) behind upstream and 1 unpushed: the clone has diverged; run aurgen aur-deploy --rollback --package diffpkg, then git -C $(printf '%q' "$diff_clone") pull --ff-only" "$tmp/div-prose.out" || { echo "diverged prose missing the rollback hint"; cat "$tmp/div-prose.out"; exit 1; }
# Under -c the rollback keeps the config, %q-quoted, so it resets this configuration's clone.
hint_cfg="$tmp/hint cfg\\dir/aurgen.install.yaml"
mkdir -p -- "${hint_cfg%/*}" && cp -- "$diff_proj/aur/aurgen.install.yaml" "$hint_cfg" || exit 1
hint_next="aurgen -c $(printf '%q' "$hint_cfg")"
div_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -c "$hint_cfg" aur-status) >|"$tmp/div-cfg.out" 2>|"$tmp/div-cfg.err" || div_rc=$?
(( div_rc == 3 )) || { echo "diverged -c prose exited $div_rc instead of 3"; cat "$tmp/div-cfg.out" "$tmp/div-cfg.err"; exit 1; }
grep -Fq "the clone has diverged; run $hint_next aur-deploy --rollback --package diffpkg, then git -C $(printf '%q' "$diff_clone") pull --ff-only" "$tmp/div-cfg.out" || { echo "diverged -c prose dropped the config from the rollback hint"; cat "$tmp/div-cfg.out"; exit 1; }
# A clone that is neither the configured package nor its -git sibling gets no --package, which
# would refuse it: the rollback keeps picking the clone from aur/.SRCINFO.
other_cfg="$tmp/other-cfg/aurgen.install.yaml"
mkdir -p -- "${other_cfg%/*}" && sed 's/^  name: diffpkg$/  name: otherpkg/' "$diff_proj/aur/aurgen.install.yaml" >|"$other_cfg" || exit 1
grep -Fqx '  name: otherpkg' "$other_cfg" || { echo "test setup: the config did not rename the package"; exit 1; }
div_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -c "$other_cfg" aur-status) >|"$tmp/div-other.out" 2>|"$tmp/div-other.err" || div_rc=$?
(( div_rc == 3 )) || { echo "diverged unrelated-clone prose exited $div_rc instead of 3"; cat "$tmp/div-other.out" "$tmp/div-other.err"; exit 1; }
grep -Fq "the clone has diverged; run aurgen -c $(printf '%q' "$other_cfg") aur-deploy --rollback, then git -C $(printf '%q' "$diff_clone") pull --ff-only" "$tmp/div-other.out" \
    || { echo "diverged prose pinned a clone that is not a sibling of the configured package"; cat "$tmp/div-other.out"; exit 1; }

div_json_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/div-json.out" 2>|"$tmp/div-json.err" || div_json_rc=$?
(( div_json_rc == 3 )) || { echo "diverged --json exited $div_json_rc instead of 3"; cat "$tmp/div-json.out" "$tmp/div-json.err"; exit 1; }
python3 - "$tmp/div-json.out" <<'PY' || { echo "diverged --json invalid"; cat "$tmp/div-json.out"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ahead_count"] == 1
assert d["behind_count"] == 2
assert d["pending"] is True
PY

# Unset upstream falls back to origin/master and errors when no upstream ref exists
git -C "$diff_clone" branch --unset-upstream
git -C "$diff_clone" update-ref refs/remotes/origin/master refs/remotes/origin/main
if [[ "$(aur_behind_count "$diff_clone")" != 2 ]]; then
    echo "aur_behind_count did not fall back to origin/master"
    exit 1
fi
git -C "$diff_clone" update-ref -d refs/remotes/origin/master
if aur_behind_count "$diff_clone" >|"$tmp/behind-noref.out"; then
    echo "aur_behind_count succeeded without an upstream ref"
    exit 1
fi

# Change generated PKGBUILD only (body difference), verify --json returns pending: true and status 3
printf 'pkgname=diffpkg\npkgver=1.0.0\npkgrel=1\n\npackage() { echo NEW; }\n' >| "$diff_proj/aur/PKGBUILD"
printf 'pkgname=diffpkg\npkgver=1.0.0\npkgrel=1\n\npackage() { echo OLD; }\n' >| "$diff_clone/PKGBUILD"
printf 'pkgbase = diffpkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n' >| "$diff_proj/aur/.SRCINFO"
printf 'pkgbase = diffpkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n' >| "$diff_clone/.SRCINFO"
pkg_diff_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/pkg-diff-prose.out" 2>|"$tmp/pkg-diff-prose.err" || pkg_diff_rc=$?
(( pkg_diff_rc == 3 )) || { echo "PKGBUILD-only diff prose exited $pkg_diff_rc instead of 3"; cat "$tmp/pkg-diff-prose.out"; exit 1; }
grep -Fq '(deploy pending; PKGBUILD differs)' "$tmp/pkg-diff-prose.out" || { echo "PKGBUILD-only diff prose missing verdict"; cat "$tmp/pkg-diff-prose.out"; exit 1; }

pkg_diff_json_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/pkg-diff-json.out" 2>|"$tmp/pkg-diff-json.err" || pkg_diff_json_rc=$?
(( pkg_diff_json_rc == 3 )) || { echo "PKGBUILD-only diff --json exited $pkg_diff_json_rc instead of 3"; cat "$tmp/pkg-diff-json.out"; exit 1; }
python3 - "$tmp/pkg-diff-json.out" <<'PY' || { echo "PKGBUILD-only diff --json invalid"; cat "$tmp/pkg-diff-json.out"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["verdict"] == "deploy pending; PKGBUILD differs"
assert d["pending"] is True
PY

# Missing clone under --json exits 0 with repo_exists: false
rm -rf "$diff_clone"
json_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/json-miss.out" 2>|"$tmp/json-miss.err" || json_rc=$?
(( json_rc == 0 )) || { echo "--json missing clone exited $json_rc instead of 0"; cat "$tmp/json-miss.out" "$tmp/json-miss.err"; exit 1; }
python3 - "$tmp/json-miss.out" <<'PY' || { echo "--json missing output invalid"; cat "$tmp/json-miss.out"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["package"] == "diffpkg"
assert d["repo_exists"] is False
assert d["repo_access_error"] is None
assert d["behind_count"] is None
assert d["pending"] is False
PY

# A symlink or a non-clone entry at the clone location is refused, not reported as missing.
mkdir -p "$tmp/diff-clone-elsewhere"
for blocker in symlink file dir broken-git; do
    rm -rf "$diff_clone"
    case "$blocker" in
        symlink) ln -s "$tmp/diff-clone-elsewhere" "$diff_clone"; expected_err='Refusing to use the symlinked AUR clone' ;;
        file) printf 'x\n' >| "$diff_clone"; expected_err='A non-clone entry blocks the AUR clone location' ;;
        dir) mkdir -p "$diff_clone"; expected_err='A non-clone entry blocks the AUR clone location' ;;
        broken-git) mkdir -p "$diff_clone/.git"; expected_err='A non-clone entry blocks the AUR clone location' ;;
    esac
    for json_flag in "" --json; do
        blk_rc=0
        (cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" ${json_flag:+"$json_flag"} aur-status) \
            >|"$tmp/blocked.out" 2>|"$tmp/blocked.err" || blk_rc=$?
        if (( blk_rc != 1 )) || ! grep -F -q "$expected_err" "$tmp/blocked.err" \
            || grep -F -q 'does not exist' "$tmp/blocked.out" || grep -F -q 'repo_exists' "$tmp/blocked.out"; then
            echo "$blocker clone target ${json_flag:-text} aur-status exited $blk_rc instead of 1 with the refusal"
            cat "$tmp/blocked.out" "$tmp/blocked.err"
            exit 1
        fi
    done
done
# The aur-init hint keeps -c, so run as printed it reinitializes the clone location this
# config's aur_repo_dir names, not the default config's; without -c it stays bare.
if ! grep -F -q "move or remove it, or run 'aurgen aur-init' to reinitialize" "$tmp/blocked.err"; then
    echo "aur-status changed the non-clone aur-init hint without -c"
    cat "$tmp/blocked.err"
    exit 1
fi
diff_alt_clones="$tmp/diff-alt-clones"
diff_alt_cfg="$tmp/diff alt cfg.yaml"
mkdir -p "$diff_alt_clones/diffpkg"
cat >| "$diff_alt_cfg" <<EOF
package:
  name: diffpkg
aur_integration:
  aur_repo_dir: $diff_alt_clones
  auto_push: false
EOF
blk_rc=0
(cd "$diff_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -c "$diff_alt_cfg" aur-status) \
    >|"$tmp/blocked-cfg.out" 2>|"$tmp/blocked-cfg.err" || blk_rc=$?
if (( blk_rc != 1 )) \
    || ! grep -F -q "blocks the AUR clone location at $diff_alt_clones/diffpkg; move or remove it, or run 'aurgen -c $(printf '%q' "$diff_alt_cfg") aur-init' to reinitialize" "$tmp/blocked-cfg.err"; then
    echo "aur-status -c exited $blk_rc or dropped the config from the non-clone aur-init hint"
    cat "$tmp/blocked-cfg.out" "$tmp/blocked-cfg.err"
    exit 1
fi
rm -rf "$diff_alt_clones"

# A clone git cannot read (another owner, no permission) is not a collision: aur-status keeps
# the AUR web and GitHub report, names the access problem, and exits 0 as for a missing clone.
owner_bin="$tmp/owner-bin"
mkdir -p "$owner_bin"
real_git=$(command -v git)
cat >| "$owner_bin/git" <<EOF
#!/bin/bash
for arg in "\$@"; do
    [[ "\$arg" == "$diff_clone"* ]] && export GIT_TEST_ASSUME_DIFFERENT_OWNER=1
done
exec "$real_git" "\$@"
EOF
chmod +x "$owner_bin/git"
access_cases=(owner)
(( EUID != 0 )) && access_cases+=(perm)
for access in "${access_cases[@]}"; do
    rm -rf "$diff_clone"
    git init -q -b main "$diff_clone"
    access_path="$stub:$PATH"
    case "$access" in
        owner) access_path="$owner_bin:$access_path"; expected_access='owned by another user' ;;
        perm) chmod 000 "$diff_clone/.git"; expected_access='permission denied on' ;;
    esac
    acc_rc=0
    (cd "$diff_proj" && PATH="$access_path" "$ROOT/bin/aurgen" aur-status) \
        >|"$tmp/access.out" 2>|"$tmp/access.err" || acc_rc=$?
    if (( acc_rc != 0 )) || ! grep -F -q "Status: Repository is not accessible (" "$tmp/access.out" \
        || ! grep -F -q "$expected_access" "$tmp/access.out" || ! grep -F -q 'AUR web: ' "$tmp/access.out" \
        || grep -F -q 'non-clone entry' "$tmp/access.err" || grep -F -q 'does not exist' "$tmp/access.out"; then
        chmod 755 "$diff_clone/.git"
        echo "$access-inaccessible clone text aur-status exited $acc_rc without the remote report"
        cat "$tmp/access.out" "$tmp/access.err"
        exit 1
    fi
    acc_rc=0
    (cd "$diff_proj" && PATH="$access_path" "$ROOT/bin/aurgen" --json aur-status) \
        >|"$tmp/access-json.out" 2>|"$tmp/access-json.err" || acc_rc=$?
    if (( acc_rc != 0 )) || ! python3 - "$tmp/access-json.out" "$expected_access" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["repo_exists"] is False
assert sys.argv[2] in (d["repo_access_error"] or "")
assert d["aur_web"] is not None
assert d["pending"] is False
PY
    then
        chmod 755 "$diff_clone/.git"
        echo "$access-inaccessible clone --json aur-status exited $acc_rc without the remote report"
        cat "$tmp/access-json.out" "$tmp/access-json.err"
        exit 1
    fi
    chmod 755 "$diff_clone/.git"
done
rm -rf "$diff_clone"

# The side-effect checks below prove nothing about a run that stopped early: require the
# mode's report from its first fixture-specific line to its last one. doctor may exit 1, but
# only for packaging tools this host lacks.
# Usage: assert_ro_report <mode> <exit code> <output file> <doctor configuration detail>
assert_ro_report() {
    local mode="$1" rc="$2" out="$3" config_detail="$4" want_rc=0 fails=0 tool_fails=0 line
    local -a needles=()
    case "$mode" in
        aur-status)
            needles=('=== AUR Repository Status: demo ===' 'Status: Repository does not exist'
                '=== AUR Integration Configuration ===' 'Prune Extra Files: false')
            ;;
        doctor)
            fails=$(grep -c '^  \[FAIL\] ' "$out" || true)
            tool_fails=$(grep -c -E '^  \[FAIL\] (makepkg|updpkgsums|jq): +missing \(required for packaging/AUR workflows\)$' "$out" || true)
            if (( fails != tool_fails )); then
                echo "$mode reported a failure other than a missing packaging tool"
                cat "$out"
                exit 1
            fi
            needles=("$config_detail" '=== Signing & AUR Integration ===' "warning(s), $fails failure(s)")
            if (( fails > 0 )); then
                want_rc=1
                needles+=('Result: not ready')
            else
                needles+=('Result: ready')
            fi
            ;;
    esac
    if (( rc != want_rc )); then
        echo "read-only $mode exited $rc, expected $want_rc"
        cat "$out"
        exit 1
    fi
    for line in "${needles[@]}"; do
        if ! grep -F -q -- "$line" "$out"; then
            echo "read-only $mode did not complete its report; missing: $line"
            cat "$out"
            exit 1
        fi
    done
}

# A read-only mode must not source an untrusted aur/PKGBUILD or write packaging files.
for ro_mode in aur-status doctor; do
    ro_repo="$tmp/ro-$ro_mode"
    mkdir -p "$ro_repo/aur"
    printf '#!/bin/sh\necho hi\n' > "$ro_repo/tool"
    printf 'pkgname=demo\npkgver=1.0.0\npkgrel=1\n$(touch %s)\npackage() { :; }\n' "$tmp/ro-$ro_mode.marker" > "$ro_repo/aur/PKGBUILD"
    git -C "$ro_repo" init -q -b main
    git -C "$ro_repo" add -A
    git -C "$ro_repo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
    git -C "$ro_repo" remote add origin "https://github.com/example/demo.git"
    ro_rc=0
    (cd "$ro_repo" && env DEBUG_LEVEL=0 PATH="$stub:$PATH" XDG_STATE_HOME="$tmp/ro-state" XDG_DATA_HOME="$tmp/ro-data" \
        "$ROOT/bin/aurgen" -n "$ro_mode") >"$tmp/ro-$ro_mode.out" 2>&1 || ro_rc=$?
    assert_ro_report "$ro_mode" "$ro_rc" "$tmp/ro-$ro_mode.out" \
        'unimported aur/PKGBUILD found without aur/aurgen.install.yaml'
    if [[ -s "$SSH_ARGV_LOG" ]]; then
        echo "$ro_mode ran ssh on a read-only offline run"
        cat "$SSH_ARGV_LOG"
        exit 1
    fi
    if [[ -e "$tmp/ro-$ro_mode.marker" ]]; then
        echo "$ro_mode sourced the untrusted aur/PKGBUILD"
        exit 1
    fi
    if [[ -e "$ro_repo/aur/aurgen.install.yaml" || -e "$ro_repo/aur/PKGBUILD.0" ]]; then
        echo "$ro_mode wrote packaging files"
        ls "$ro_repo/aur"
        exit 1
    fi
done

# Read-only modes on a repository without aur/ leave none behind.
for ro_mode in aur-status doctor; do
    noaur_repo="$tmp/noaur-$ro_mode"
    mkdir -p "$noaur_repo"
    printf '#!/bin/sh\necho hi\n' > "$noaur_repo/tool"
    git -C "$noaur_repo" init -q -b main
    git -C "$noaur_repo" add -A
    git -C "$noaur_repo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
    git -C "$noaur_repo" remote add origin "https://github.com/example/demo.git"
    ro_rc=0
    (cd "$noaur_repo" && env DEBUG_LEVEL=0 PATH="$stub:$PATH" XDG_STATE_HOME="$tmp/ro-state" XDG_DATA_HOME="$tmp/ro-data" \
        "$ROOT/bin/aurgen" -n "$ro_mode") >"$tmp/noaur-$ro_mode.out" 2>&1 || ro_rc=$?
    assert_ro_report "$ro_mode" "$ro_rc" "$tmp/noaur-$ro_mode.out" \
        "missing ($noaur_repo/aur/aurgen.install.yaml); built-in defaults apply"
    if [[ -s "$SSH_ARGV_LOG" ]]; then
        echo "$ro_mode ran ssh on a read-only offline run"
        cat "$SSH_ARGV_LOG"
        exit 1
    fi
    if [[ -e "$noaur_repo/aur" ]]; then
        echo "$ro_mode created aur/"
        ls -a "$noaur_repo/aur"
        exit 1
    fi
done

# GitHub release and asset publication status in aur-status (prose and --json)
gh_proj="$tmp/gh-proj"
gh_clones="$tmp/gh-clones"
gh_clone="$gh_clones/ghpkg"
mkdir -p "$gh_proj/aur" "$gh_clone"
git -C "$gh_proj" init -q -b main
git -C "$gh_proj" config user.email "t@example.com"
git -C "$gh_proj" config user.name "t"
git -C "$gh_proj" config commit.gpgsign false
printf 'readme\n' > "$gh_proj/README"
git -C "$gh_proj" add README
git -C "$gh_proj" commit -q -m init
git -C "$gh_proj" tag v2.0.0
git -C "$gh_proj" remote add origin https://github.com/example/ghpkg.git
cat >| "$gh_proj/aur/aurgen.install.yaml" <<EOF
package:
  name: ghpkg
aur_integration:
  aur_repo_dir: $gh_clones
  auto_push: false
EOF
printf 'pkgname=ghpkg\npkgver=2.0.0\npkgrel=1\n' >| "$gh_proj/aur/PKGBUILD"
printf 'pkgbase = ghpkg\n\tpkgver = 2.0.0\n\tpkgrel = 1\n' >| "$gh_proj/aur/.SRCINFO"
git -C "$gh_clone" init -q -b main
git -C "$gh_clone" config user.email "t@example.com"
git -C "$gh_clone" config user.name "t"
git -C "$gh_clone" config commit.gpgsign false
cp "$gh_proj/aur/PKGBUILD" "$gh_clone/PKGBUILD"
cp "$gh_proj/aur/.SRCINFO" "$gh_clone/.SRCINFO"
git -C "$gh_clone" add PKGBUILD .SRCINFO
git -C "$gh_clone" commit -q -m init
gh_upstream="$tmp/gh-upstream.git"
git init -q --bare -b main "$gh_upstream"
git -C "$gh_clone" remote add origin "$gh_upstream"
git -C "$gh_clone" push -q -u origin main

install_gh_stub() {
    printf '%s\n' '#!/bin/bash' "$1" >| "$stub/gh"
    chmod +x "$stub/gh"
}

# 1. Offline / failing gh and curl gives unknown without failing aur-status
install_gh_stub 'exit 1'
install_curl_stub 'exit 1'
gh_rc=0
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/gh-unknown.out" 2>|"$tmp/gh-unknown.err" || gh_rc=$?
(( gh_rc == 0 )) || { echo "gh-unknown exited $gh_rc"; cat "$tmp/gh-unknown.out" "$tmp/gh-unknown.err"; exit 1; }
grep -Fq 'GitHub release: v2.0.0 (tarball: unknown, signature: unknown)' "$tmp/gh-unknown.out" || { echo "gh-unknown prose mismatch"; cat "$tmp/gh-unknown.out"; exit 1; }
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/gh-unknown.json" 2>/dev/null
python3 - "$tmp/gh-unknown.json" <<'PY' || { echo "gh-unknown json invalid"; cat "$tmp/gh-unknown.json"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["github_release"] == {"tag": "v2.0.0", "tarball": "unknown", "signature": "unknown"}, d["github_release"]
PY

# 2. gh release view lists both tarball and .sig
install_gh_stub 'printf "%s\n" "ghpkg-2.0.0.tar.gz" "ghpkg-2.0.0.tar.gz.sig"'
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/gh-present.out" 2>/dev/null
grep -Fq 'GitHub release: v2.0.0 (tarball: present, signature: present)' "$tmp/gh-present.out" || { echo "gh-present prose mismatch"; cat "$tmp/gh-present.out"; exit 1; }
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/gh-present.json" 2>/dev/null
python3 - "$tmp/gh-present.json" <<'PY' || { echo "gh-present json invalid"; cat "$tmp/gh-present.json"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["github_release"] == {"tag": "v2.0.0", "tarball": "present", "signature": "present"}, d["github_release"]
PY

# 2b. An HTTPS origin with userinfo is refused at the CLI gate without printing its token,
# while an SSH origin and a credentialed AUR push URL never write tokens under DEBUG_LEVEL=2.
git -C "$gh_proj" remote set-url origin https://user:status-token-987@github.com/example/ghpkg.git
if (cd "$gh_proj" && PATH="$stub:$PATH" DEBUG_LEVEL=2 "$ROOT/bin/aurgen" aur-status) >|"$tmp/gh-cred-refused.out" 2>|"$tmp/gh-cred-refused.err"; then
    echo "gh-trace: aur-status accepted HTTPS userinfo origin"
    exit 1
fi
if grep -Fq status-token-987 "$tmp/gh-cred-refused.out" "$tmp/gh-cred-refused.err"; then
    echo "gh-trace: HTTPS userinfo refusal leaked the origin credential"
    exit 1
fi
grep -Fq 'Use a plain GitHub origin URL such as https://github.com/example/ghpkg.git' "$tmp/gh-cred-refused.err" \
    || { echo "gh-trace: missing plain GitHub origin hint"; cat "$tmp/gh-cred-refused.err"; exit 1; }

git -C "$gh_proj" remote set-url origin ssh://git@github.com/example/ghpkg.git
git -C "$gh_clone" remote set-url --push origin https://user:aur-push-token-654@aur.example.org/ghpkg.git
gh_trace_rc=0
(cd "$gh_proj" && PATH="$stub:$PATH" DEBUG_LEVEL=2 "$ROOT/bin/aurgen" aur-status) >|"$tmp/gh-trace.out" 2>|"$tmp/gh-trace.err" || gh_trace_rc=$?
git -C "$gh_proj" remote set-url origin https://github.com/example/ghpkg.git
git -C "$gh_clone" config --unset-all remote.origin.pushurl
if grep -Fq aur-push-token-654 "$tmp/gh-trace.out" "$tmp/gh-trace.err"; then
    echo "gh-trace: aur-status wrote the AUR clone's push URL credential"
    grep -Fn aur-push-token-654 "$tmp/gh-trace.out" "$tmp/gh-trace.err"
    exit 1
fi
(( gh_trace_rc == 0 )) || { echo "gh-trace exited $gh_trace_rc"; cat "$tmp/gh-trace.out" "$tmp/gh-trace.err"; exit 1; }
grep -Fq 'GitHub release: v2.0.0 (tarball: present, signature: present)' "$tmp/gh-trace.out" || { echo "gh-trace prose mismatch"; cat "$tmp/gh-trace.out"; exit 1; }
grep -Fq '+ ' "$tmp/gh-trace.err" || { echo "gh-trace: DEBUG_LEVEL=2 did not trace"; exit 1; }

# 3. gh release view lists tarball and .asc (missing for .sig default, present with -a)
install_gh_stub 'printf "%s\n" "ghpkg-2.0.0.tar.gz" "ghpkg-2.0.0.tar.gz.asc"'
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/gh-nosig.out" 2>/dev/null
grep -Fq 'GitHub release: v2.0.0 (tarball: present, signature: missing)' "$tmp/gh-nosig.out" || { echo "gh-nosig prose mismatch"; cat "$tmp/gh-nosig.out"; exit 1; }
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -a --json aur-status) >|"$tmp/gh-asc.json" 2>/dev/null
python3 - "$tmp/gh-asc.json" <<'PY' || { echo "gh-asc json invalid"; cat "$tmp/gh-asc.json"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["github_release"] == {"tag": "v2.0.0", "tarball": "present", "signature": "present"}, d["github_release"]
PY

# 4. Bare tag ($pkgver) and curl -I 404 (exit 22) fallback -> missing
git -C "$gh_proj" tag -d v2.0.0 >/dev/null
git -C "$gh_proj" tag 2.0.0
install_gh_stub 'exit 1'
# The stub prints the final HTTP code like curl -w: exit 22 alone no longer proves a 404.
install_curl_stub 'for arg in "$@"; do [[ "$arg" == "-I" ]] && { printf "\n404"; exit 22; }; done; exit 1'
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/gh-missing.out" 2>/dev/null
grep -Fq 'GitHub release: 2.0.0 (tarball: missing, signature: missing)' "$tmp/gh-missing.out" || { echo "gh-missing prose mismatch"; cat "$tmp/gh-missing.out"; exit 1; }
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/gh-missing.json" 2>/dev/null
python3 - "$tmp/gh-missing.json" <<'PY' || { echo "gh-missing json invalid"; cat "$tmp/gh-missing.json"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["github_release"] == {"tag": "2.0.0", "tarball": "missing", "signature": "missing"}, d["github_release"]
PY

# 4b. curl -f also exits 22 on a 403 or 503: those leave the asset unknown, not missing.
for denied_code in 403 503; do
    install_curl_stub "for arg in \"\$@\"; do [[ \"\$arg\" == -I ]] && { printf '\\n$denied_code'; exit 22; }; done; exit 1"
    (cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/gh-denied.out" 2>/dev/null
    grep -Fq 'GitHub release: 2.0.0 (tarball: unknown, signature: unknown)' "$tmp/gh-denied.out" || { echo "gh-denied $denied_code: expected unknown"; cat "$tmp/gh-denied.out"; exit 1; }
done

# 5. package.source archive omits GitHub release: line and sets github_release to null
cat >| "$gh_proj/aur/aurgen.install.yaml" <<EOF
package:
  name: ghpkg
  source: archive
aur_integration:
  aur_repo_dir: $gh_clones
  auto_push: false
EOF
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/gh-archive.out" 2>/dev/null
if grep -Fq 'GitHub release:' "$tmp/gh-archive.out"; then
    echo "gh-archive unexpectedly printed GitHub release:"
    cat "$tmp/gh-archive.out"
    exit 1
fi
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/gh-archive.json" 2>/dev/null
python3 - "$tmp/gh-archive.json" <<'PY' || { echo "gh-archive json invalid"; cat "$tmp/gh-archive.json"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["github_release"] is None, d["github_release"]
PY

# 6. A -git package never has release assets: no probe, no line, github_release null.
cat >| "$gh_proj/aur/aurgen.install.yaml" <<EOF
package:
  name: ghpkg
aur_integration:
  aur_repo_dir: $gh_clones
  auto_push: false
EOF
cp "$gh_proj/aur/.SRCINFO" "$tmp/gh-release.srcinfo"
printf 'pkgbase = ghpkg-git\n\tpkgver = 2.0.0.r3.gabc1234\n\tpkgrel = 1\n\tsource = git+https://github.com/example/ghpkg.git\n' >| "$gh_proj/aur/.SRCINFO"
install_gh_stub "printf '%s\n' \"\$*\" >> \"$tmp/gh-git.log\"; exit 1"
: >| "$tmp/gh-git.log"
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/gh-git.out" 2>/dev/null || true
if grep -Fq 'GitHub release:' "$tmp/gh-git.out" || grep -Fq 'release view' "$tmp/gh-git.log"; then
    echo "gh-git probed or printed a GitHub release for a -git package"
    cat "$tmp/gh-git.out" "$tmp/gh-git.log"
    exit 1
fi
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/gh-git.json" 2>/dev/null || true
python3 - "$tmp/gh-git.json" <<'PY' || { echo "gh-git json invalid"; cat "$tmp/gh-git.json"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["github_release"] is None, d["github_release"]
PY
cp "$tmp/gh-release.srcinfo" "$gh_proj/aur/.SRCINFO"

# 6b. The probe uses the tag the .SRCINFO source URL names (aur mode publishes 2.0.0
# when no v2.0.0 tag exists), not a guessed v2.0.0.
printf 'pkgbase = ghpkg\n\tpkgver = 2.0.0\n\tpkgrel = 1\n\tsource = ghpkg-2.0.0.tar.gz::https://github.com/example/ghpkg/releases/download/rel-2.0.0/ghpkg-2.0.0.tar.gz\n' >| "$gh_proj/aur/.SRCINFO"
install_gh_stub "printf '%s\n' \"\$*\" >> \"$tmp/gh-srctag.log\"; exit 1"
: >| "$tmp/gh-srctag.log"
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/gh-srctag.out" 2>/dev/null || true
grep -Fq 'GitHub release: rel-2.0.0 (' "$tmp/gh-srctag.out" || { echo "gh-srctag: the probe did not use the source URL tag"; cat "$tmp/gh-srctag.out"; exit 1; }
cp "$tmp/gh-release.srcinfo" "$gh_proj/aur/.SRCINFO"

# 6c. Finding 9: when pkgbase differs from pkgname, the probe uses the asset filename from
# .SRCINFO's /releases/download/<tag>/<file> URL rather than pkgbase.
printf 'pkgbase = ghbase\n\tpkgver = 2.0.0\n\tpkgrel = 1\n\tsource = https://github.com/example/ghpkg/releases/download/v2.0.0/ghpkg-2.0.0.tar.gz\n\tsource = https://github.com/example/ghpkg/releases/download/v2.0.0/ghpkg-2.0.0.tar.gz.sig\n\npkgname = ghpkg\n' >| "$gh_proj/aur/.SRCINFO"
install_gh_stub 'printf "%s\n%s\n" "ghpkg-2.0.0.tar.gz" "ghpkg-2.0.0.tar.gz.sig"'
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/gh-pkgbase.json" 2>/dev/null || true
python3 - "$tmp/gh-pkgbase.json" <<'PY' || { echo "gh-pkgbase json invalid"; cat "$tmp/gh-pkgbase.json"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["github_release"] == {"tag": "v2.0.0", "tarball": "present", "signature": "present"}, d["github_release"]
PY
cp "$tmp/gh-release.srcinfo" "$gh_proj/aur/.SRCINFO"

# 7. A gh that hangs is cut off, and the HEAD probe gets a time limit too.
install_gh_stub 'sleep 30; printf "%s\n" "ghpkg-2.0.0.tar.gz"'
# The stub reports a final 404 like curl -w; exit 22 alone is no longer read as missing.
install_curl_stub "printf '%s\n' \"\$*\" >> \"$tmp/curl-args.log\"; printf '\\n404'; exit 22"
: >| "$tmp/curl-args.log"
start_s=$SECONDS
(cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/gh-hang.out" 2>/dev/null || true
(( SECONDS - start_s < 60 )) || { echo "gh-hang: aur-status took $((SECONDS - start_s))s"; exit 1; }
grep -Eq 'GitHub release: v?2\.0\.0 \(tarball: missing, signature: missing\)' "$tmp/gh-hang.out" || { echo "gh-hang: a timed-out gh did not fall back to the HEAD probe"; cat "$tmp/gh-hang.out"; exit 1; }
grep -q -- '--max-time' "$tmp/curl-args.log" || { echo "gh-hang: the HEAD probe has no --max-time"; cat "$tmp/curl-args.log"; exit 1; }
install_curl_stub 'exit 1'
# 8. gh gets no tag that it would read as an option, from the source URL or from pkgver.
install_gh_stub "printf '%s\n' \"\$*\" >> \"$tmp/gh-args.log\"; exit 1"
cp "$gh_proj/aur/.SRCINFO" "$tmp/gh-plain.srcinfo"
git -C "$gh_proj" update-ref refs/tags/--web HEAD
for edit in '' '$a source = https://github.com/example/ghpkg/releases/download/--web/ghpkg-2.0.0.tar.gz' 's/\(pkgver = \).*/\1--web/'; do
    sed "$edit" "$tmp/gh-plain.srcinfo" >| "$gh_proj/aur/.SRCINFO"
    : >| "$tmp/gh-args.log"
    (cd "$gh_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/gh-option.out" 2>/dev/null || true
    grep -q '^GitHub release: ' "$tmp/gh-option.out" || { echo "gh-option: no release line for '$edit'"; cat "$tmp/gh-option.out"; exit 1; }
    [[ -n "$edit" || -s "$tmp/gh-args.log" ]] || { echo "gh-option: gh was not asked for an ordinary tag"; exit 1; }
    if grep -q '^release view -' "$tmp/gh-args.log"; then echo "gh-option: gh got an option"; cat "$tmp/gh-args.log"; exit 1; fi
done
git -C "$gh_proj" update-ref -d refs/tags/--web
mv "$tmp/gh-plain.srcinfo" "$gh_proj/aur/.SRCINFO"
install_gh_stub 'exit 1'

# Newer project version tag not packaged yet: Release line, release_pending JSON field, and exit 3
rel_proj="$tmp/rel-proj"
rel_clones="$tmp/rel-clones"
rel_clone="$rel_clones/relpkg"
mkdir -p "$rel_proj/aur" "$rel_clone"
git -C "$rel_proj" init -q -b main
git -C "$rel_proj" config user.email "t@example.com"
git -C "$rel_proj" config user.name "t"
git -C "$rel_proj" config commit.gpgsign false
printf 'readme\n' > "$rel_proj/README"
git -C "$rel_proj" add README
git -C "$rel_proj" commit -q -m init
git -C "$rel_proj" tag v1.0.0
git -C "$rel_proj" remote add origin https://github.com/example/relpkg.git
cat >| "$rel_proj/aur/aurgen.install.yaml" <<EOF
package:
  name: relpkg
aur_integration:
  aur_repo_dir: $rel_clones
  auto_push: false
EOF
printf 'pkgname=relpkg\npkgver=1.0.0\npkgrel=1\n' >| "$rel_proj/aur/PKGBUILD"
printf 'pkgbase = relpkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n' >| "$rel_proj/aur/.SRCINFO"
git -C "$rel_clone" init -q -b main
git -C "$rel_clone" config user.email "t@example.com"
git -C "$rel_clone" config user.name "t"
git -C "$rel_clone" config commit.gpgsign false
cp "$rel_proj/aur/PKGBUILD" "$rel_clone/PKGBUILD"
cp "$rel_proj/aur/.SRCINFO" "$rel_clone/.SRCINFO"
git -C "$rel_clone" add PKGBUILD .SRCINFO
git -C "$rel_clone" commit -q -m init
rel_upstream="$tmp/rel-upstream.git"
git init -q --bare -b main "$rel_upstream"
git -C "$rel_clone" remote add origin "$rel_upstream"
git -C "$rel_clone" push -q -u origin main

# Tag at packaged version (v1.0.0): no Release line, release_pending is null, exit 0
rel_rc=0
(cd "$rel_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/rel-match.out" 2>|"$tmp/rel-match.err" || rel_rc=$?
(( rel_rc == 0 )) || { echo "rel-match exited $rel_rc instead of 0"; cat "$tmp/rel-match.out" "$tmp/rel-match.err"; exit 1; }
if grep -Fq 'Release:' "$tmp/rel-match.out"; then
    echo "rel-match unexpectedly printed Release: line"
    cat "$tmp/rel-match.out"
    exit 1
fi
rel_json_rc=0
(cd "$rel_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/rel-match.json" 2>|"$tmp/rel-match-json.err" || rel_json_rc=$?
(( rel_json_rc == 0 )) || { echo "rel-match --json exited $rel_json_rc instead of 0"; cat "$tmp/rel-match.json" "$tmp/rel-match-json.err"; exit 1; }
python3 - "$tmp/rel-match.json" <<'PY' || { echo "rel-match --json invalid"; cat "$tmp/rel-match.json"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["release_pending"] is None, d["release_pending"]
assert d["pending"] is False, d["pending"]
assert d["verdict"] == "up to date", d["verdict"]
PY

# Newer tag v1.1.0 while generated and AUR .SRCINFO both say 1.0.0: prints Release line after Version, release_pending is "1.1.0", exit 3
git -C "$rel_proj" tag -a v1.1.0 -m v1.1.0
rel_rc=0
(cd "$rel_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/rel-pend.out" 2>|"$tmp/rel-pend.err" || rel_rc=$?
(( rel_rc == 3 )) || { echo "rel-pend exited $rel_rc instead of 3"; cat "$tmp/rel-pend.out" "$tmp/rel-pend.err"; exit 1; }
grep -Fq 'Release: 1.1.0 is not packaged yet; run aurgen aur' "$tmp/rel-pend.out" || { echo "rel-pend missing Release line"; cat "$tmp/rel-pend.out"; exit 1; }
cp -- "$rel_proj/aur/aurgen.install.yaml" "$hint_cfg" || exit 1
rel_rc=0
(cd "$rel_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -c "$hint_cfg" aur-status) >|"$tmp/rel-cfg.out" 2>|"$tmp/rel-cfg.err" || rel_rc=$?
(( rel_rc == 3 )) || { echo "rel-pend -c exited $rel_rc instead of 3"; cat "$tmp/rel-cfg.out" "$tmp/rel-cfg.err"; exit 1; }
grep -Fxq "Release: 1.1.0 is not packaged yet; run $hint_next aur" "$tmp/rel-cfg.out" || { echo "rel-pend -c dropped the config from the Release line"; cat "$tmp/rel-cfg.out"; exit 1; }
awk '
    /^Version:/ { v = NR }
    /^Release: 1\.1\.0 is not packaged yet; run aurgen aur$/ { r = NR }
    END { exit !(v > 0 && r == v + 1) }
' "$tmp/rel-pend.out" || { echo "rel-pend Release line is not immediately after Version line"; cat "$tmp/rel-pend.out"; exit 1; }
rel_json_rc=0
(cd "$rel_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/rel-pend.json" 2>|"$tmp/rel-pend-json.err" || rel_json_rc=$?
(( rel_json_rc == 3 )) || { echo "rel-pend --json exited $rel_json_rc instead of 3"; cat "$tmp/rel-pend.json" "$tmp/rel-pend-json.err"; exit 1; }
python3 - "$tmp/rel-pend.json" <<'PY' || { echo "rel-pend --json invalid"; cat "$tmp/rel-pend.json"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["release_pending"] == "1.1.0", d["release_pending"]
assert d["pending"] is True, d["pending"]
assert d["verdict"] == "up to date", d["verdict"]
PY

# A -git package never reports Release: or release_pending
rel_git_clone="$rel_clones/relpkg-git"
cp -a "$rel_clone" "$rel_git_clone"
printf 'pkgbase = relpkg-git\n\tpkgver = 1.0.0.r0.gabc1234\n\tpkgrel = 1\n\tsource = git+https://github.com/example/relpkg.git\n' >| "$rel_proj/aur/.SRCINFO"
cp "$rel_proj/aur/.SRCINFO" "$rel_git_clone/.SRCINFO"
git -C "$rel_git_clone" add .SRCINFO
git -C "$rel_git_clone" commit -q -m 'git pkg'
git -C "$rel_git_clone" push -q origin main
rel_git_rc=0
(cd "$rel_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/rel-git.out" 2>|"$tmp/rel-git.err" || rel_git_rc=$?
(( rel_git_rc == 0 )) || { echo "rel-git exited $rel_git_rc instead of 0"; cat "$tmp/rel-git.out" "$tmp/rel-git.err"; exit 1; }
if grep -Fq 'Release:' "$tmp/rel-git.out"; then
    echo "rel-git unexpectedly printed Release: line for -git package"
    cat "$tmp/rel-git.out"
    exit 1
fi
rel_json_rc=0
(cd "$rel_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/rel-git.json" 2>|"$tmp/rel-git-json.err" || rel_json_rc=$?
(( rel_json_rc == 0 )) || { echo "rel-git --json exited $rel_json_rc instead of 0"; cat "$tmp/rel-git.json" "$tmp/rel-git-json.err"; exit 1; }
python3 - "$tmp/rel-git.json" <<'PY' || { echo "rel-git --json invalid"; cat "$tmp/rel-git.json"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["release_pending"] is None, d["release_pending"]
assert d["pending"] is False, d["pending"]
PY

# A signed-tag release package (git+ source with #tag=) still reports an unpackaged tag.
# The -git case above pushed its clone to the same upstream; catch up first.
git -C "$rel_clone" pull -q --ff-only origin main
printf 'pkgbase = relpkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\n\tsource = relpkg::git+https://github.com/example/relpkg.git#tag=v1.0.0?signed\n' >| "$rel_proj/aur/.SRCINFO"
cp "$rel_proj/aur/.SRCINFO" "$rel_clone/.SRCINFO"
git -C "$rel_clone" add .SRCINFO
git -C "$rel_clone" commit -q -m 'signed-tag source'
git -C "$rel_clone" push -q origin main
rel_st_rc=0
(cd "$rel_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/rel-st.out" 2>|"$tmp/rel-st.err" || rel_st_rc=$?
(( rel_st_rc == 3 )) || { echo "rel-signed-tag exited $rel_st_rc instead of 3"; cat "$tmp/rel-st.out" "$tmp/rel-st.err"; exit 1; }
grep -Fq 'Release: 1.1.0 is not packaged yet; run aurgen aur' "$tmp/rel-st.out" || { echo "rel-signed-tag missing Release line"; cat "$tmp/rel-st.out"; exit 1; }

# A tagless project takes pkgver from VERSION: a bumped VERSION is reported, an equal one is not.
ver_proj="$tmp/ver-proj"
cp -a "$rel_proj" "$ver_proj"
git -C "$ver_proj" tag -d v1.0.0 v1.1.0 >/dev/null
printf '1.0.0\n' >| "$ver_proj/VERSION"
ver_rc=0
(cd "$ver_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/ver-eq.out" 2>|"$tmp/ver-eq.err" || ver_rc=$?
(( ver_rc == 0 )) || { echo "ver-eq exited $ver_rc instead of 0"; cat "$tmp/ver-eq.out" "$tmp/ver-eq.err"; exit 1; }
if grep -Fq 'Release:' "$tmp/ver-eq.out"; then echo "ver-eq printed a Release line"; cat "$tmp/ver-eq.out"; exit 1; fi
printf '1.1.0\n' >| "$ver_proj/VERSION"
ver_rc=0
(cd "$ver_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/ver-new.out" 2>|"$tmp/ver-new.err" || ver_rc=$?
(( ver_rc == 3 )) || { echo "ver-new exited $ver_rc instead of 3"; cat "$tmp/ver-new.out" "$tmp/ver-new.err"; exit 1; }
grep -Fq 'Release: 1.1.0 is not packaged yet; run aurgen aur' "$tmp/ver-new.out" || { echo "ver-new missing Release line"; cat "$tmp/ver-new.out"; exit 1; }
for bad_ver in '-h' '--help'; do
    printf -- '%s\n' "$bad_ver" >| "$ver_proj/VERSION"
    bad_ver_rc=0
    (cd "$ver_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/ver-flag.out" 2>|"$tmp/ver-flag.err" || bad_ver_rc=$?
    (( bad_ver_rc == 0 )) || { echo "VERSION='$bad_ver' exited $bad_ver_rc instead of 0"; cat "$tmp/ver-flag.out" "$tmp/ver-flag.err"; exit 1; }
    if grep -Fq 'arithmetic syntax error' "$tmp/ver-flag.err" || grep -Fq 'Release:' "$tmp/ver-flag.out"; then
        echo "VERSION='$bad_ver' caused arithmetic syntax error or bogus Release line"
        cat "$tmp/ver-flag.out" "$tmp/ver-flag.err"
        exit 1
    fi
done
printf '1.1.0\n' >| "$ver_proj/VERSION"


# A leftover index.lock and the anonymous https push URL are reported, without changing the exit code.
git -C "$rel_clone" remote set-url --push origin https://aur.archlinux.org/relpkg.git
: >| "$rel_clone/.git/index.lock"
lock_rc=0
(cd "$ver_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" aur-status) >|"$tmp/lock.out" 2>|"$tmp/lock.err" || lock_rc=$?
grep -Fq "Index lock: $rel_clone/.git/index.lock is left over" "$tmp/lock.out" || { echo "aur-status did not report the index.lock"; cat "$tmp/lock.out"; exit 1; }
grep -Fq 'Push URL: https://aur.archlinux.org/relpkg.git does not accept pushes' "$tmp/lock.out" || { echo "aur-status did not report the https push URL"; cat "$tmp/lock.out"; exit 1; }
lock_json_rc=0
(cd "$ver_proj" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/lock.json" 2>|"$tmp/lock-json.err" || lock_json_rc=$?
(( lock_rc == lock_json_rc )) || { echo "text and --json exit codes differ: $lock_rc vs $lock_json_rc"; exit 1; }
python3 - "$tmp/lock.json" "$rel_clone/.git/index.lock" <<'PY' || { echo "lock --json fields wrong"; cat "$tmp/lock.json"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["index_lock"] == sys.argv[2], d["index_lock"]
assert d["https_push_url"] == "https://aur.archlinux.org/relpkg.git", d["https_push_url"]
assert "git_operation" in d and d["git_operation"] is None, d.get("git_operation", "missing")
PY
# Query and fragment tokens on an https AUR push URL are redacted in text, --json, logs, and DEBUG_LEVEL=2 traces.
git -C "$rel_clone" remote set-url --push origin "https://aur.archlinux.org/relpkg.git?token=query-secret-42#frag-secret-42"
(cd "$ver_proj" && PATH="$stub:$PATH" DEBUG_LEVEL=2 "$ROOT/bin/aurgen" aur-status) >|"$tmp/qpush.out" 2>|"$tmp/qpush.err" || true
(cd "$ver_proj" && PATH="$stub:$PATH" DEBUG_LEVEL=2 "$ROOT/bin/aurgen" --json aur-status) >|"$tmp/qpush.json" 2>|"$tmp/qpush-json.err" || true
grep -Fq 'Push URL: https://aur.archlinux.org/relpkg.git does not accept pushes' "$tmp/qpush.out" || { echo "redacted https push URL missing in prose"; cat "$tmp/qpush.out"; exit 1; }
python3 - "$tmp/qpush.json" <<'PY' || { echo "redacted https_push_url wrong in json"; cat "$tmp/qpush.json"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["https_push_url"] == "https://aur.archlinux.org/relpkg.git", d["https_push_url"]
PY
if grep -rFq -e 'query-secret-42' -e 'frag-secret-42' "$tmp/qpush.out" "$tmp/qpush.err" "$tmp/qpush.json" "$tmp/qpush-json.err" "$XDG_STATE_HOME/aurgen"; then
    echo "aur-status leaked https_push_url query or fragment secret"
    exit 1
fi
rm -f "$rel_clone/.git/index.lock"
git -C "$rel_clone" config --unset remote.origin.pushurl

# The Scheduled Release Check recipe in doc/AUR-INTEGRATION.md must act on every pending state,
# but deploy only what it generated itself. The guide ships in the source archive; the rows are
# skipped only in a tree that lacks it.
sched_guide="$ROOT/doc/AUR-INTEGRATION.md"
if [[ -f "$sched_guide" ]]; then
    sched="$tmp/sched"
    sched_real_git=$(command -v git)
    # The job's checkout is a real clone, so the recipe's update step runs against an upstream.
    git init -q -b main "$sched/up"
    # The project tracks a release.json of its own, which the recipe must never overwrite.
    printf '{"sentinel": "project release metadata"}\n' >| "$sched/up/release.json"
    git -C "$sched/up" add release.json
    git -C "$sched/up" -c user.name=t -c user.email=t@example.invalid commit -q -m one
    git -C "$sched/up" tag v1.0.0
    git clone -q "$sched/up" "$sched/cwd"
    mkdir -p "$sched/bin" "$sched/cwd/aur"
    awk '/^### Scheduled Release Check/ { in_sec = 1; next }
         in_sec && /^### / { exit }
         in_sec && /^```bash$/ { in_block = 1; next }
         in_block && /^```$/ { exit }
         in_block { print }' "$sched_guide" >| "$sched/recipe.sh"
    grep -Fq 'aur-status' "$sched/recipe.sh" || { echo "could not extract the Scheduled Release Check block"; cat "$sched/recipe.sh"; exit 1; }
    awk '/^### Scheduled Release Check/ { in_sec = 1; next } in_sec && /^##/ { exit } in_sec { print }' \
        "$sched_guide" | tr '\n' ' ' >| "$sched/section.txt"
    grep -Fq 'persistent project checkout' "$sched/section.txt" || { echo "Scheduled Release Check does not name the persistent-checkout precondition"; exit 1; }
    grep -Fq 'existing AUR clone' "$sched/section.txt" || { echo "Scheduled Release Check does not name the existing-clone precondition"; exit 1; }
    grep -Fq 'updates the checkout with `git pull --ff-only --force --tags`' "$sched/section.txt" || { echo "Scheduled Release Check does not name the checkout update step"; exit 1; }
    # The update step adds a need the release path itself does not have: git access to the remote.
    grep -Fq 'git read access to the project' "$sched/section.txt" || { echo "Scheduled Release Check does not name the git access the update needs"; exit 1; }
    grep -Fq 'git read access to the project' "$sched/recipe.sh" || { echo "Scheduled Release Check recipe header does not name the git access the update needs"; exit 1; }
    cat >| "$sched/bin/aurgen" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$SCHED_LOG"
case " $* " in
    *" aur-status "*) printf '%s\n' "$SCHED_STATUS_JSON"; exit "$SCHED_STATUS_RC" ;;
    *" aur-deploy "*) exit "${SCHED_DEPLOY_RC:-0}" ;;
    *" aur-push "*) echo "[aur-push] Nothing to push"; exit 0 ;;
    *" config detect "*)
        (( ${SCHED_DETECT_RC:-0} == 0 )) || exit "$SCHED_DETECT_RC"
        [[ -z "${SCHED_DETECT_JSON+set}" ]] || { printf '%s' "$SCHED_DETECT_JSON"; exit 0; }
        printf '{"version": {"value": "%s", "source": "%s"}}\n' \
            "${SCHED_PROJECT_VERSION:-1.1.0}" "${SCHED_VERSION_SOURCE:-tag}"
        exit 0 ;;
    *" config show effective "*)
        (( ${SCHED_EFFECTIVE_RC:-0} == 0 )) || exit "$SCHED_EFFECTIVE_RC"
        jq -nc --arg local "${SCHED_LOCAL_SOURCES:-}" --arg extra "${SCHED_EXTRA_FILES:-}" \
            --arg repo "${SCHED_REPO_DIR:-/clones/one}" --argjson push "${SCHED_AUTO_PUSH:-true}" \
            '{package: {local_sources: ($local | split(" ") | map(select(. != "")))},
              aur_integration: {aur_repo_dir: $repo, auto_push: $push, extra_files: ($extra | split(" ") | map(select(. != "")))}}'
        exit 0 ;;
    *" --dry-run aur "*)
        [[ -z "${SCHED_REAL_AURGEN:-}" ]] || exec "$SCHED_REAL_AURGEN" "$@"
        (( ${SCHED_PREVIEW_RC:-0} == 0 )) || exit "$SCHED_PREVIEW_RC"
        version=${SCHED_AUR_VERSION:-1.1.0-1}
        pkgver=${version#*:}
        mkdir -p aur/dry-run
        printf 'pkgbase = demo\n\tpkgver = %s\n' "${SCHED_PREVIEW_PKGVER:-${pkgver%-*}}" >| aur/dry-run/.SRCINFO
        printf '{"version": "%s"}\n' "$version"
        exit 0 ;;
    *" aur "*)
        (( ${SCHED_AUR_RC:-0} == 0 )) || exit "$SCHED_AUR_RC"
        version=${SCHED_REAL_VERSION:-${SCHED_AUR_VERSION:-1.1.0-1}}
        pkgver=${version#*:}
        printf 'pkgver=1.1.0 # generated by the scheduled job\n' >| aur/PKGBUILD
        { printf 'pkgbase = demo\n\tpkgver = %s\n' "${SCHED_REAL_PKGVER:-${pkgver%-*}}"
          for name in ${SCHED_INSTALL:-}; do printf '\tinstall = %s\n' "$name"; done; } >| aur/.SRCINFO
        printf '{"version": "%s"}\n' "$version"
        exit 0 ;;
esac
exit 99
STUB
    # git is logged apart from aurgen, so modes_called sees only aurgen modes.
    cat >| "$sched/bin/git" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "\$SCHED_GIT_LOG"
[[ "\$1" != pull || -z "\${SCHED_PULL_RC:-}" ]] || exit "\$SCHED_PULL_RC"
exec "$sched_real_git" "\$@"
STUB
    chmod +x "$sched/bin/aurgen" "$sched/bin/git"
    export SCHED_LOG="$sched/calls.log" SCHED_GIT_LOG="$sched/git.log"
    sched_marker="$sched/cwd/aur/.scheduled-release"

    # Usage: run_sched <status rc> <status json> [deploy rc]; sets sched_rc, calls go to $SCHED_LOG
    # and $SCHED_GIT_LOG. SCHED_PULL_RC, SCHED_AUR_RC, SCHED_AUR_VERSION, SCHED_PROJECT_VERSION
    # and SCHED_VERSION_SOURCE set on the call reach the stubs; SCHED_DETECT_RC fails config
    # detect and SCHED_DETECT_JSON, even empty, replaces its output. SCHED_INSTALL names the
    # scriptlets the generated .SRCINFO lists, SCHED_EXTRA_FILES and SCHED_LOCAL_SOURCES the
    # lists config show effective reports, SCHED_REPO_DIR and SCHED_AUTO_PUSH the clone directory
    # and push setting there, and SCHED_EFFECTIVE_RC fails config show effective.
    # SCHED_PULL_RC=0 skips the pull. SCHED_PREVIEW_RC fails the dry run. Its .SRCINFO and the
    # real one take their pkgver from SCHED_AUR_VERSION unless SCHED_PREVIEW_PKGVER or
    # SCHED_REAL_PKGVER is set; SCHED_REAL_VERSION is the version of the real run alone.
    # SCHED_REAL_AURGEN runs the preview with that aurgen, in the checkout SCHED_CWD names.
    run_sched() {
        : >| "$SCHED_LOG"
        : >| "$SCHED_GIT_LOG"
        sched_rc=0
        (cd "${SCHED_CWD:-$sched/cwd}" && SCHED_STATUS_RC="$1" SCHED_STATUS_JSON="$2" SCHED_DEPLOY_RC="${3:-0}" \
            PATH="$sched/bin:$PATH" bash "$sched/recipe.sh") >|"$sched/out" 2>&1 || sched_rc=$?
    }
    # A dry run of aur is listed as preview, so it cannot pass for the real release.
    modes_called() { awk '{ print (/ --dry-run / ? "preview" : $NF) }' "$SCHED_LOG" | tr '\n' ' '; }
    # Usage: expect_sched <label> <exit code> <modes called>
    expect_sched() {
        (( sched_rc == $2 )) || { echo "$1 recipe exited $sched_rc instead of $2"; cat "$sched/out"; exit 1; }
        [[ "$(modes_called)" == "$3" ]] || { echo "$1 recipe calls: $(modes_called)"; cat "$sched/out"; exit 1; }
    }
    generated_json='{"generated_version": "1.1.0-1", "release_pending": null, "verdict": "deploy pending; PKGBUILD differs"}'

    # No generated files (fresh outputs or after aurgen clean): regenerate, then deploy.
    run_sched 3 '{"generated_version": null, "release_pending": null, "verdict": "deploy pending; missing generated PKGBUILD"}'
    expect_sched missing-generated 0 "aur-status detect preview aur effective aur-deploy aur-push "
    grep -Fq -- '--json aur' "$SCHED_LOG" || { echo "recipe dropped --json from aur"; cat "$SCHED_LOG"; exit 1; }
    if grep -Fq -- '--deploy' "$SCHED_LOG"; then echo "recipe combined --deploy with --json"; cat "$SCHED_LOG"; exit 1; fi
    [[ ! -e "$sched_marker" ]] || { echo "recipe kept its deploy marker after a successful deploy"; exit 1; }
    [[ "$(grep -v '^rev-parse ' "$SCHED_GIT_LOG" | tail -n 1)" == "pull --ff-only --force --tags" ]] || { echo "recipe did not update its checkout first"; cat "$SCHED_GIT_LOG"; exit 1; }
    # A failing update (a pull that cannot fast-forward, no access to the remote, an offline run)
    # ends the job before aur-status runs.
    SCHED_PULL_RC=1 run_sched 3 '{"generated_version": null, "release_pending": null, "verdict": "deploy pending"}'
    expect_sched failing-pull 1 ""
    # Commits, a new tag and a moved tag pushed upstream reach the checkout: a plain --tags fetch
    # would refuse the moved tag ("would clobber existing tag") and end every run.
    git -C "$sched/up" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m two
    git -C "$sched/up" tag -f v1.0.0 >/dev/null
    git -C "$sched/up" tag v1.1.0
    run_sched 0 '{"generated_version": null, "release_pending": null, "verdict": null}'
    expect_sched moved-tag 0 "aur-status "
    for ref in HEAD v1.0.0 v1.1.0; do
        [[ "$(git -C "$sched/cwd" rev-parse "$ref^{commit}")" == "$(git -C "$sched/up" rev-parse "$ref^{commit}")" ]] \
            || { echo "recipe did not bring $ref up to date"; cat "$sched/out"; exit 1; }
    done
    # The job's own aurgen aur rewrites the export-ignore block of a tracked .gitattributes; when
    # upstream then commits a different block, the update still fast-forwards (an autostash would
    # leave conflict markers and an unmerged index that stop every later pull), on every run.
    printf '# aurgen block, upstream v1\n' >| "$sched/up/.gitattributes"
    git -C "$sched/up" add .gitattributes
    git -C "$sched/up" -c user.name=t -c user.email=t@example.invalid commit -q -m attrs
    run_sched 0 '{"generated_version": null, "release_pending": null, "verdict": null}'
    expect_sched gitattributes-tracked 0 "aur-status "
    for n in 2 3; do
        printf '# aurgen block, regenerated by the job %s\n' "$n" >| "$sched/cwd/.gitattributes"
        printf '# aurgen block, upstream v%s\n' "$n" >| "$sched/up/.gitattributes"
        git -C "$sched/up" -c user.name=t -c user.email=t@example.invalid commit -q -am "attrs $n"
        run_sched 0 '{"generated_version": null, "release_pending": null, "verdict": null}'
        expect_sched "gitattributes-rewritten-$n" 0 "aur-status "
        [[ "$(git -C "$sched/cwd" rev-parse HEAD)" == "$(git -C "$sched/up" rev-parse HEAD)" ]] \
            || { echo "recipe did not fast-forward over a rewritten .gitattributes"; cat "$sched/out"; exit 1; }
        [[ -z "$(git -C "$sched/cwd" status --porcelain --untracked-files=no)" ]] \
            || { echo "recipe left tracked changes after the update"; git -C "$sched/cwd" status --short; exit 1; }
    done
    # A pending release packaged at another version (a stale pkgver= in a stamp-less PKGBUILD.0)
    # ends the job non-zero on the preview: no release, no marker and no deploy.
    SCHED_AUR_VERSION=1.0.0-1 run_sched 3 '{"generated_version": "1.0.0-1", "release_pending": "1.1.0", "verdict": "deploy pending"}'
    expect_sched stale-pkgver 1 "aur-status preview "
    [[ ! -e "$sched_marker" ]] || { echo "recipe wrote its deploy marker for a stale pkgver"; exit 1; }
    grep -Fq 'not 1.1.0: stale or reassigned pkgver=' "$sched/out" || { echo "recipe did not name the stale pkgver"; cat "$sched/out"; exit 1; }
    # The first pkgver= names the release and the last one the AUR version, so the preview must
    # match on both: neither a reassigned pkgver nor a stale first one reaches a real release.
    pending_json='{"generated_version": "1.0.0-1", "release_pending": "1.1.0", "verdict": "deploy pending"}'
    SCHED_PREVIEW_PKGVER=1.0.5 run_sched 3 "$pending_json"
    expect_sched reassigned-pkgver 1 "aur-status preview "
    grep -Fq 'pkgver 1.0.5 in aur/dry-run/.SRCINFO), not 1.1.0' "$sched/out" || { echo "recipe did not name the reassigned pkgver"; cat "$sched/out"; exit 1; }
    SCHED_AUR_VERSION=1.0.0-1 SCHED_PREVIEW_PKGVER=1.1.0 run_sched 3 "$pending_json"
    expect_sched stale-first-pkgver 1 "aur-status preview "
    SCHED_PREVIEW_RC=5 run_sched 3 "$pending_json"
    expect_sched failing-preview 5 "aur-status preview "
    # A mismatch only the real run shows, in its .SRCINFO or in its JSON, stops the job before the
    # marker and the deploy.
    SCHED_REAL_PKGVER=1.0.5 run_sched 3 "$pending_json"
    expect_sched real-srcinfo-mismatch 1 "aur-status preview aur "
    grep -Fq 'pkgver 1.0.5 in aur/.SRCINFO), not 1.1.0' "$sched/out" || { echo "recipe did not name the generated pkgver"; cat "$sched/out"; exit 1; }
    [[ ! -e "$sched_marker" ]] || { echo "recipe wrote its deploy marker for a mismatched .SRCINFO"; exit 1; }
    SCHED_REAL_VERSION=1.0.5-1 SCHED_REAL_PKGVER=1.1.0 run_sched 3 "$pending_json"
    expect_sched real-json-mismatch 1 "aur-status preview aur "
    [[ ! -e "$sched_marker" ]] || { echo "recipe wrote its deploy marker for a mismatched release version"; exit 1; }
    # An epoch prefix and a pkgrel suffix, fractional or not, are not a version mismatch.
    for version in 2:1.1.0-3 1.1.0-1.1 2:1.1.0-3.2; do
        SCHED_AUR_VERSION=$version run_sched 3 '{"generated_version": "2:1.0.0-1", "release_pending": "1.1.0", "verdict": "deploy pending"}'
        expect_sched "epoch-pkgrel-$version" 0 "aur-status preview aur effective aur-deploy aur-push "
    done
    # The preview by the real aurgen writes the .SRCINFO the recipe reads and leaves aur/ alone.
    # The template's first pkgver= looks right, and a later one can replace it; the makepkg stub
    # evaluates the recipe as --printsrcinfo does.
    sched_real="$sched/real"
    cp -a "$ROOT/tests/fixtures/tmpcleaner" "$sched_real"
    printf 'package:\n  name: tmpcleaner\n  source: release\n' >| "$sched_real/aur/aurgen.install.yaml"
    git init -q -b main "$sched_real"
    git -C "$sched_real" add -A
    git -C "$sched_real" -c user.name=t -c user.email=t@example.invalid commit -q -m init
    git -C "$sched_real" tag v1.1.0
    git -C "$sched_real" remote add origin https://github.com/example/tmpCleaner.git
    cat >| "$sched/bin/makepkg" <<'STUB'
#!/bin/bash
[[ "${1:-}" == --printsrcinfo ]] || exit 0
[[ "${2:-}" == -p ]] || set -- "$1" -p PKGBUILD
. "./$3" && printf 'pkgbase = %s\n\tpkgver = %s\n\npkgname = %s\n' "$pkgname" "$pkgver" "$pkgname"
STUB
    printf '#!/bin/bash\nexit 0\n' >| "$sched/bin/updpkgsums"
    chmod +x "$sched/bin/makepkg" "$sched/bin/updpkgsums"
    for version in 1.0.5 1.1.0; do
        cat >| "$sched_real/aur/PKGBUILD.0" <<PKG
pkgname=tmpcleaner
pkgver=1.1.0
pkgrel=1
pkgdesc='demo'
arch=('any')
url='https://github.com/example/tmpCleaner'
license=('GPL-3.0-or-later')
source=("\$url/releases/download/v\$pkgver/\$pkgname-\$pkgver.tar.gz")
b2sums=('SKIP')
pkgver=$version
package() {
    install -Dm755 /dev/null "\$pkgdir/usr/bin/tmpcleaner"
}
PKG
        cp -- "$sched_real/aur/PKGBUILD.0" "$sched/PKGBUILD.0.expected"
        SCHED_CWD="$sched_real" SCHED_PULL_RC=0 SCHED_REAL_AURGEN="$ROOT/bin/aurgen" run_sched 3 "$pending_json"
        cmp -s "$sched_real/aur/PKGBUILD.0" "$sched/PKGBUILD.0.expected" || { echo "the preview replaced the hand-written PKGBUILD.0"; cat "$sched/out"; exit 1; }
        if [[ "$version" == 1.1.0 ]]; then
            expect_sched real-preview-match 0 "aur-status preview aur effective aur-deploy aur-push "
            continue
        fi
        expect_sched real-preview-reassigned 1 "aur-status preview "
        grep -Fq "packaged 1.1.0 (pkgver $version in aur/dry-run/.SRCINFO), not 1.1.0" "$sched/out" \
            || { echo "recipe did not read the pkgver of the real preview"; cat "$sched/out"; exit 1; }
        [[ ! -e "$sched_real/aur/PKGBUILD" && ! -e "$sched_real/aur/.SRCINFO" ]] || { echo "the preview wrote release files to aur/"; exit 1; }
    done
    # Without generated files aur-status cannot compute release_pending, so the version to package
    # comes from config detect: a stamp-less template still at 1.0.0 under a 1.1.0 tag stops the
    # job before the release, the marker, the deploy and the push.
    missing_json='{"generated_version": null, "release_pending": null, "verdict": "deploy pending; missing generated PKGBUILD"}'
    SCHED_AUR_VERSION=1.0.0-1 run_sched 3 "$missing_json"
    expect_sched missing-generated-stale 1 "aur-status detect preview "
    [[ ! -e "$sched_marker" ]] || { echo "recipe wrote its deploy marker for a stale pkgver without generated files"; exit 1; }
    grep -Fq 'packaged 1.0.0 (pkgver 1.0.0 in aur/dry-run/.SRCINFO), not 1.1.0: stale or reassigned pkgver=' "$sched/out" || { echo "recipe did not name the stale pkgver without generated files"; cat "$sched/out"; exit 1; }
    # A VERSION-file project is checked the same way.
    SCHED_PROJECT_VERSION=1.2.0 SCHED_VERSION_SOURCE=version-file run_sched 3 "$missing_json"
    expect_sched missing-generated-version-file 1 "aur-status detect preview "
    [[ ! -e "$sched_marker" ]] || { echo "recipe wrote its deploy marker for a stale VERSION pkgver"; exit 1; }
    # A matching version with an epoch and a pkgrel is released and deployed.
    SCHED_AUR_VERSION=2:1.1.0-3 run_sched 3 "$missing_json"
    expect_sched missing-generated-epoch-pkgrel 0 "aur-status detect preview aur effective aur-deploy aur-push "
    [[ ! -e "$sched_marker" ]] || { echo "recipe kept its deploy marker after deploying without generated files"; exit 1; }
    # A fallback version (no tag, no VERSION) names no release, as in aur-status: no comparison.
    SCHED_PROJECT_VERSION=1.0.0 SCHED_VERSION_SOURCE=fallback run_sched 3 "$missing_json"
    expect_sched missing-generated-fallback 0 "aur-status detect aur effective aur-deploy aur-push "
    # An empty VERSION file falls back to 1.0.0 and names no release either.
    SCHED_PROJECT_VERSION=1.0.0 SCHED_VERSION_SOURCE=empty-version-file run_sched 3 "$missing_json"
    expect_sched missing-generated-empty-version-file 0 "aur-status detect aur effective aur-deploy aur-push "
    # A detection the recipe cannot trust ends the job before generating, deploying or pushing:
    # a failing config detect, no output, malformed JSON, an extraction jq cannot perform, a
    # missing, null or unknown source, and a tag or VERSION source without a version.
    SCHED_DETECT_RC=2 run_sched 3 "$missing_json"
    expect_sched detect-failing 2 "aur-status detect "
    while IFS='|' read -r label detect_json; do
        SCHED_DETECT_JSON=$detect_json run_sched 3 "$missing_json" </dev/null
        (( sched_rc != 0 )) || { echo "detect-$label recipe exited 0"; cat "$sched/out"; exit 1; }
        [[ "$(modes_called)" == "aur-status detect " ]] || { echo "detect-$label recipe calls: $(modes_called)"; cat "$sched/out"; exit 1; }
        [[ ! -e "$sched_marker" ]] || { echo "detect-$label recipe wrote its deploy marker"; exit 1; }
    done <<'ROWS'
empty|
malformed|{"version": {"value": "1.1.0", "source": "tag"
not-an-object|{"version": "1.1.0"}
missing-source|{"version": {"value": "1.1.0"}}
null-source|{"version": {"value": "1.1.0", "source": null}}
unknown-source|{"version": {"value": "1.1.0", "source": "changelog"}}
empty-tag-version|{"version": {"value": "", "source": "tag"}}
missing-version-file-version|{"version": {"source": "version-file"}}
ROWS
    # A tagged but unpackaged version is released, then deployed.
    run_sched 3 '{"generated_version": "1.0.0-1", "release_pending": "1.1.0", "verdict": "deploy pending"}'
    expect_sched release-pending 0 "aur-status preview aur effective aur-deploy aur-push "
    # The release JSON never lands in the checkout: the project's own release.json stays
    # byte-identical whether generation succeeds or fails, and a failed generation deploys nothing.
    sched_release_json() {
        git -C "$sched/up" show HEAD:release.json >| "$sched/release.json.expected"
        if ! cmp -s "$sched/cwd/release.json" "$sched/release.json.expected" \
            || ! git -C "$sched/cwd" diff --quiet HEAD -- release.json; then
            echo "$1 recipe changed the project's release.json"; cat "$sched/cwd/release.json"; exit 1
        fi
    }
    sched_release_json release-pending
    SCHED_AUR_RC=4 run_sched 3 '{"generated_version": "1.0.0-1", "release_pending": "1.1.0", "verdict": "deploy pending"}'
    expect_sched failing-generation 4 "aur-status preview aur "
    [[ ! -e "$sched_marker" ]] || { echo "recipe wrote its deploy marker after a failing aurgen aur"; exit 1; }
    sched_release_json failing-generation
    # A failing deploy ends the script non-zero and keeps the marker; the next run, which sees
    # release_pending empty and "deploy pending", retries the deploy instead of reporting success.
    run_sched 3 '{"generated_version": "1.0.0-1", "release_pending": "1.1.0", "verdict": "deploy pending"}' 1
    expect_sched failing-deploy 1 "aur-status preview aur effective aur-deploy "
    [[ -e "$sched_marker" ]] || { echo "recipe dropped its deploy marker after a failing aur-deploy"; exit 1; }
    run_sched 3 "$generated_json"
    expect_sched retried-deploy 0 "aur-status effective aur-deploy aur-push "
    [[ ! -e "$sched_marker" ]] || { echo "recipe kept its deploy marker after the retried deploy"; exit 1; }
    # A retry publishes only the release inputs it was generated with: the PKGBUILD, the
    # configuration, the install scriptlets .SRCINFO names, and the extra files and local sources
    # the configuration lists. The project tracks a scriptlet in aur/, an extra file linked from
    # aur/ to another tracked file, a local source, its configuration, and aur/ files that are no
    # deploy inputs (PKGBUILD.HEADER, a README).
    sched_commit() {
        git -C "$sched/up" add -A
        git -C "$sched/up" -c user.name=t -c user.email=t@example.invalid commit -q -m "$1"
    }
    export SCHED_INSTALL=demo.install SCHED_EXTRA_FILES=demo.conf SCHED_LOCAL_SOURCES=demo.patch
    mkdir -p "$sched/up/aur" "$sched/up/etc"
    printf 'post_install() { echo v1; }\n' >| "$sched/up/aur/demo.install"
    printf 'setting=v1\n' >| "$sched/up/etc/demo.conf"
    ln -s ../etc/demo.conf "$sched/up/aur/demo.conf"
    printf 'patch v1\n' >| "$sched/up/aur/demo.patch"
    printf 'package:\n  name: demo\n' >| "$sched/up/aur/aurgen.install.yaml"
    printf '# header v1\n' >| "$sched/up/aur/PKGBUILD.HEADER"
    printf 'readme v1\n' >| "$sched/up/aur/README.md"
    sched_commit 'release inputs v1'
    run_sched 3 "$pending_json" 1
    expect_sched failing-deploy-inputs 1 "aur-status preview aur effective aur-deploy "
    [[ -e "$sched_marker" ]] || { echo "recipe dropped its deploy marker after a failing aur-deploy with tracked inputs"; exit 1; }
    for name in PKGBUILD aurgen.install.yaml demo.install demo.conf demo.patch; do
        grep -Eq "^[0-9a-f]{64}  aur/$name\$" "$sched_marker" || { echo "deploy marker does not hash aur/$name"; cat "$sched_marker"; exit 1; }
    done
    for name in PKGBUILD.HEADER README.md .SRCINFO; do
        if grep -Fq " aur/$name" "$sched_marker"; then
            echo "deploy marker hashes aur/$name, which aur-deploy does not publish"; cat "$sched_marker"; exit 1
        fi
    done
    # The marker names the revision the release was generated from.
    sched_revision=$(git -C "$sched/cwd" rev-parse HEAD)
    grep -Fxq "revision $sched_revision" "$sched_marker" || { echo "deploy marker does not record the checkout revision"; cat "$sched_marker"; exit 1; }
    # Pulled changes to aur/ files that are no deploy inputs leave the retry free to deploy, although
    # the checkout is at another revision by then.
    printf '# header v2\n' >| "$sched/up/aur/PKGBUILD.HEADER"
    printf 'readme v2\n' >| "$sched/up/aur/README.md"
    sched_commit 'header and readme v2'
    run_sched 3 "$generated_json" 1
    expect_sched unrelated-aur-change 1 "aur-status effective aur-deploy "
    [[ "$(git -C "$sched/cwd" rev-parse HEAD)" != "$sched_revision" ]] || { echo "the unrelated change did not advance the checkout"; exit 1; }
    [[ -e "$sched_marker" ]] || { echo "recipe dropped its deploy marker after a failing retry"; exit 1; }
    # An inputs list the job cannot read ends the retry before aur-deploy and keeps the marker.
    SCHED_EFFECTIVE_RC=2 run_sched 3 "$generated_json"
    expect_sched unreadable-inputs 2 "aur-status effective "
    [[ -e "$sched_marker" ]] || { echo "recipe dropped its deploy marker when its inputs list failed"; exit 1; }
    # An upstream scriptlet change pulled before the retry leaves the PKGBUILD as it was: the old
    # marker must not publish it. The job ends non-zero before aur-deploy and keeps the marker.
    printf 'post_install() { echo v2; }\n' >| "$sched/up/aur/demo.install"
    sched_commit 'scriptlet v2'
    for attempt in 1 2; do
        run_sched 3 "$generated_json"
        expect_sched "changed-scriptlet-$attempt" 1 "aur-status effective "
        [[ -e "$sched_marker" ]] || { echo "recipe dropped its deploy marker after refusing a changed scriptlet"; exit 1; }
        grep -Fq 'aur/demo.install' "$sched/out" || { echo "recipe did not name the changed scriptlet"; cat "$sched/out"; exit 1; }
        grep -Fq "generated from revision $sched_revision " "$sched/out" || { echo "recipe did not name the revision of the refused release"; cat "$sched/out"; exit 1; }
    done
    # Back at the generated inputs, the retry deploys without releasing again, also with a marker
    # written before the revision was recorded.
    printf 'post_install() { echo v1; }\n' >| "$sched/up/aur/demo.install"
    sched_commit 'scriptlet v1 again'
    cp -- "$sched_marker" "$sched/marker.revision"
    sed -i '/^revision /d' "$sched_marker"
    run_sched 3 "$generated_json" 1
    expect_sched marker-without-revision 1 "aur-status effective aur-deploy "
    cp -- "$sched/marker.revision" "$sched_marker"
    run_sched 3 "$generated_json"
    expect_sched unchanged-inputs-retry 0 "aur-status effective aur-deploy aur-push "
    [[ ! -e "$sched_marker" ]] || { echo "recipe kept its deploy marker after the unchanged retry"; exit 1; }
    # Every other input is refused the same way (the extra file changed behind its symlink), and a
    # new pending release, generated from the current inputs, replaces the marker and deploys.
    for row in 'extra-file etc/demo.conf aur/demo.conf' 'local-source aur/demo.patch aur/demo.patch' \
        'config aur/aurgen.install.yaml aur/aurgen.install.yaml'; do
        read -r label path shown <<< "$row"
        run_sched 3 "$pending_json" 1
        expect_sched "failing-deploy-$label" 1 "aur-status preview aur effective aur-deploy "
        printf '# %s v2\n' "$label" >> "$sched/up/$path"
        sched_commit "$label v2"
        run_sched 3 "$generated_json"
        expect_sched "changed-$label" 1 "aur-status effective "
        [[ -e "$sched_marker" ]] || { echo "recipe dropped its deploy marker after refusing a changed $label"; exit 1; }
        grep -Fq "$shown" "$sched/out" || { echo "recipe did not name the changed $label"; cat "$sched/out"; exit 1; }
        run_sched 3 "$pending_json"
        expect_sched "regenerated-$label" 0 "aur-status preview aur effective aur-deploy aur-push "
        [[ ! -e "$sched_marker" ]] || { echo "recipe kept its deploy marker after deploying regenerated inputs"; exit 1; }
    done
    # Deploy settings can change while every file in aur/ stays the same (AURGEN_CONFIG_FILE or
    # XDG_DATA_HOME): a retry must not deploy into another clone or with another push setting.
    # Back at the recorded settings it deploys without releasing again.
    for row in 'SCHED_REPO_DIR /clones/two aur_repo_dir' 'SCHED_AUTO_PUSH false auto_push'; do
        read -r name value shown <<< "$row"
        run_sched 3 "$pending_json" 1
        expect_sched "failing-deploy-$shown" 1 "aur-status preview aur effective aur-deploy "
        export "$name=$value"
        run_sched 3 "$generated_json"
        unset "$name"
        expect_sched "changed-$shown" 1 "aur-status effective "
        [[ -e "$sched_marker" ]] || { echo "recipe dropped its deploy marker after refusing a changed $shown"; exit 1; }
        grep -Fq "> aur_integration.$shown " "$sched/out" || { echo "recipe did not name the changed $shown"; cat "$sched/out"; exit 1; }
        run_sched 3 "$generated_json"
        expect_sched "unchanged-$shown-retry" 0 "aur-status effective aur-deploy aur-push "
    done
    # A marker an earlier version of this job left is a copy of the PKGBUILD. While it matches
    # aur/PKGBUILD its inputs cannot be checked: the job stops before deploying, says how to
    # migrate and keeps it; a new pending release replaces it and deploys.
    run_sched 3 "$pending_json" 1
    expect_sched failing-deploy-legacy 1 "aur-status preview aur effective aur-deploy "
    cp -- "$sched/cwd/aur/PKGBUILD" "$sched_marker"
    for attempt in 1 2; do
        run_sched 3 "$generated_json"
        expect_sched "legacy-marker-$attempt" 1 "aur-status "
        cmp -s -- "$sched_marker" "$sched/cwd/aur/PKGBUILD" || { echo "recipe dropped or rewrote a legacy deploy marker"; exit 1; }
        grep -Fq 'PKGBUILD copy from an earlier version' "$sched/out" || { echo "recipe did not explain the legacy deploy marker"; cat "$sched/out"; exit 1; }
        grep -Fq 'aur-deploy by hand' "$sched/out" || { echo "recipe did not give the legacy marker migration"; cat "$sched/out"; exit 1; }
    done
    run_sched 3 "$pending_json"
    expect_sched legacy-marker-regenerated 0 "aur-status preview aur effective aur-deploy aur-push "
    [[ ! -e "$sched_marker" ]] || { echo "recipe kept a legacy deploy marker after a new release"; exit 1; }
    unset SCHED_INSTALL SCHED_EXTRA_FILES SCHED_LOCAL_SOURCES
    # Outputs the job did not generate (aurgen local, or a hand-run aurgen aur or git under
    # review) are not deployed, and the job still exits 0; a push-only state is still pushed.
    printf 'source=(local-tarball.tar.gz) # aurgen local\n' >| "$sched/cwd/aur/PKGBUILD"
    run_sched 3 "$generated_json"
    expect_sched hand-generated 0 "aur-status aur-push "
    # Hand-generated outputs that replaced the job's undeployed ones are not deployed either.
    printf '%s  aur/PKGBUILD\n' "$(printf 'pkgver=1.1.0 # generated by the scheduled job\n' | sha256sum | cut -d' ' -f1)" >| "$sched_marker"
    run_sched 3 "$generated_json"
    expect_sched replaced-outputs 0 "aur-status aur-push "
    [[ ! -e "$sched_marker" ]] || { echo "recipe kept a deploy marker that no longer matches aur/PKGBUILD"; exit 1; }
    # A legacy PKGBUILD-copy marker the hand-generated outputs replaced is dropped the same way.
    printf 'pkgver=1.1.0 # generated by the scheduled job\n' >| "$sched_marker"
    run_sched 3 "$generated_json"
    expect_sched replaced-outputs-legacy 0 "aur-status aur-push "
    [[ ! -e "$sched_marker" ]] || { echo "recipe kept a legacy deploy marker that no longer matches aur/PKGBUILD"; exit 1; }
    # Up to date, or no AUR clone: nothing but aur-status runs.
    run_sched 0 '{"generated_version": null, "release_pending": null, "verdict": null}'
    expect_sched up-to-date 0 "aur-status "
    # Other aur-status exit codes are passed through.
    run_sched 1 '{}'
    expect_sched error 1 "aur-status "
    # The status-output list quotes the diverged Behind: line with the --package option
    # aur-status appends to its rollback for the configured package or its sibling.
    grep -Fq 'the clone has diverged; run aurgen aur-deploy --rollback [--package <name>], then git -C <path> pull --ff-only' "$sched_guide" \
        || { echo "doc/AUR-INTEGRATION.md quotes the diverged Behind: line without [--package <name>]"; exit 1; }
else
    printf 'SKIP: doc/AUR-INTEGRATION.md absent (exported source tree), Scheduled Release Check and guide quote rows not run\n'
fi
