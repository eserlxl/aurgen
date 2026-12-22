#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -euo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-gitignore.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
unset RELEASE AURGEN_LIB_DIR AURGEN_LOG AURGEN_ERROR_LOG

fail() {
    echo "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        echo "--- $2 ---"
        cat "$2"
    fi
    exit 1
}

# .gitattributes export-ignores aur/.gitignore, so an exported source tree skips the one
# row that compares the repository's own file with the managed template. Rows that need a
# template to start from copy managed_ignore, which every tree has.
have_own_ignore=0
if [[ -f "$ROOT/aur/.gitignore" ]]; then
    have_own_ignore=1
else
    printf 'SKIP: aur/.gitignore absent (exported source tree), the comparison of the repository file with the managed template not run\n'
fi

# The managed template written when no package.install is configured.
managed_ignore="$tmp/managed-ignore"
printf '%s\n' '*' '!.gitignore' '!aurgen.install.yaml' '# BEGIN aurgen package.install' \
    '# END aurgen package.install' > "$managed_ignore"

stub="$tmp/bin"
real_git="$(command -v git)"
mkdir -p "$stub" "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"

cat > "$stub/git" <<EOF
#!/bin/bash
if [[ " \$* " == *" ls-remote "* ]]; then
    exit 1
fi
exec "$real_git" "\$@"
EOF
chmod +x "$stub/git"
# PKGBUILD.0 generation asks gh for the repo description; never reach GitHub.
printf '#!/bin/bash\nexit 1\n' > "$stub/gh"
chmod +x "$stub/gh"

prepare_repo() {
    local repo="$1"
    "$real_git" init -q -b main "$repo"
    "$real_git" -C "$repo" remote add origin "https://github.com/example/tmpCleaner.git"
}

# run_init REPO LABEL [VAR=value...]: the assignments override the defaults below.
run_init() {
    local repo="$1"
    local label="$2"
    shift 2
    (
        cd "$repo" || exit 1
        export PATH="$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export AURGEN_ERROR_LOG="$tmp/${label}.errlog"
        export AURGEN_LOG="$tmp/${label}.log"
        export AURGEN_MODE=test
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export DEBUG_LEVEL=0
        export color_enabled=0
        local assignment
        for assignment in "$@"; do
            export "${assignment?}"
        done
        unset PKGNAME
        unset REPO_NAME
        # shellcheck source=../lib/init.sh
        source "$ROOT/lib/init.sh"
        aurgen_init
    ) >"$tmp/${label}.out" 2>"$tmp/${label}.err"
}

fresh="$tmp/fresh"
prepare_repo "$fresh"
run_init "$fresh" fresh || fail "aurgen_init failed on a fresh repo" "$tmp/fresh.err"

ignore="$fresh/aur/.gitignore"
if [[ ! -f "$ignore" ]]; then
    fail "fresh repo: aur/.gitignore was not written" "$tmp/fresh.err"
fi

printf 'pkg\n' > "$fresh/aur/PKGBUILD"
printf 'blob\n' > "$fresh/aur/pkg.tar.gz"

if ! "$real_git" -C "$fresh" check-ignore -q -- aur/pkg.tar.gz; then
    fail "fresh repo: tarball should be ignored" "$ignore"
fi
if ! "$real_git" -C "$fresh" check-ignore -q -- aur/PKGBUILD; then
    fail "fresh repo: generated PKGBUILD should be ignored" "$ignore"
fi
printf 'package:\n' > "$fresh/aur/aurgen.install.yaml"
# check-ignore exits 1 for a path it does not ignore; 128 is a git error, not "tracked".
rc=0
"$real_git" -C "$fresh" check-ignore -q -- aur/aurgen.install.yaml || rc=$?
if (( rc != 1 )); then
    fail "fresh repo: aurgen.install.yaml should be tracked (check-ignore exit $rc)" "$ignore"
fi

# Migrate the config-only default and stage the literal hook alongside the config.
printf '%s\n' '*' '!.gitignore' '!aurgen.install.yaml' > "$ignore"
hook='!hook [ab]*?\post.install'
printf "package:\n  install: '%s'\n" "$hook" > "$fresh/aur/aurgen.install.yaml"
touch "$fresh/aur/$hook" "$fresh/aur/tmpcleaner.install" \
    "$fresh/aur/!hook [ab]extra?\post.install" "$fresh/aur/!hook [ab]*x\post.install"
run_init "$fresh" configured || fail "aurgen_init failed with package.install" "$tmp/configured.err"
"$real_git" -C "$fresh" add -- aur
if ! cmp -s <("$real_git" -C "$fresh" ls-files -z -- aur) \
    <(printf '%s\0' "aur/$hook" aur/.gitignore aur/aurgen.install.yaml); then
    fail "git add should stage only the configured hook, .gitignore and the config" "$ignore"
fi

printf 'package:\n  install: renamed.install\n' > "$fresh/aur/aurgen.install.yaml"
touch "$fresh/aur/renamed.install"
run_init "$fresh" renamed || fail "aurgen_init failed after renaming package.install" "$tmp/renamed.err"
"$real_git" -C "$fresh" add -- aur/renamed.install || fail "renamed hook is ignored" "$ignore"
"$real_git" -C "$fresh" check-ignore --no-index -q -- "aur/$hook" ||
    fail "the previous hook still has an exception" "$ignore"

printf 'package:\n' > "$fresh/aur/aurgen.install.yaml"
run_init "$fresh" removed || fail "aurgen_init failed after removing package.install" "$tmp/removed.err"
cmp -s "$ignore" "$managed_ignore" || fail "removing package.install should restore the default template" "$ignore"
if (( have_own_ignore )); then
    cmp -s "$managed_ignore" "$ROOT/aur/.gitignore" ||
        fail "the repository's own aur/.gitignore differs from the managed template" "$ROOT/aur/.gitignore"
fi

# A file written by an older aurgen (which kept PKGBUILD, .SRCINFO and *.install) is upgraded.
legacy="$tmp/legacy"
prepare_repo "$legacy"
mkdir -p "$legacy/aur"
printf '%s\n' '*' '!.gitignore' '!PKGBUILD' '!.SRCINFO' '!*.install' '!aurgen.install.yaml' > "$legacy/aur/.gitignore"
run_init "$legacy" legacy || fail "aurgen_init failed on the old aur/.gitignore" "$tmp/legacy.err"
printf 'pkg\n' > "$legacy/aur/PKGBUILD"
touch "$legacy/aur/tmpcleaner.install"
if ! "$real_git" -C "$legacy" check-ignore -q -- aur/PKGBUILD ||
    ! "$real_git" -C "$legacy" check-ignore -q -- aur/tmpcleaner.install; then
    fail "old aur/.gitignore was not upgraded" "$legacy/aur/.gitignore"
fi

custom="$tmp/custom"
prepare_repo "$custom"
mkdir -p "$custom/aur"
cp "$managed_ignore" "$custom/aur/.gitignore"
printf '!keep-me\n' >> "$custom/aur/.gitignore"
cp "$custom/aur/.gitignore" "$tmp/custom-rules"
printf 'package:\n  install: custom.install\n' > "$custom/aur/aurgen.install.yaml"
touch "$custom/aur/custom.install"
run_init "$custom" custom || fail "aurgen_init failed when aur/.gitignore already exists" "$tmp/custom.err"
if ! cmp -s "$tmp/custom-rules" "$custom/aur/.gitignore"; then
    fail "existing aur/.gitignore was overwritten" "$custom/aur/.gitignore"
fi

run_cli() {
    local repo="$1" label="$2"
    shift 2
    (cd "$repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n "$@" </dev/null) >"$tmp/$label.out" 2>"$tmp/$label.err"
}

# The editor writes the hook named in $AURGEN_TEST_HOOK into the config it opens.
cat > "$stub/set-hook" <<'EOF'
#!/bin/bash
printf 'package:\n  install: %s\n' "$AURGEN_TEST_HOOK" > "$1"
EOF
chmod +x "$stub/set-hook"

# config edit: the hook configured by the edit itself can be staged right away.
edited="$tmp/edited"
prepare_repo "$edited"
mkdir -p "$edited/aur"
printf 'package:\n' > "$edited/aur/aurgen.install.yaml"
touch "$edited/aur/edited.install"
EDITOR="$stub/set-hook" AURGEN_TEST_HOOK=edited.install run_cli "$edited" edit config edit ||
    fail "config edit failed" "$tmp/edit.err"
"$real_git" -C "$edited" add -- aur/edited.install 2>/dev/null ||
    fail "config edit: the newly configured hook is still ignored" "$edited/aur/.gitignore"

# A read-only ignore file keeps the saved config and exit 0, with a warning.
chmod a-w "$edited/aur/.gitignore"
cp "$edited/aur/.gitignore" "$tmp/edited-rules"
EDITOR="$stub/set-hook" AURGEN_TEST_HOOK=other.install run_cli "$edited" edit-ro config edit ||
    fail "config edit failed on a read-only aur/.gitignore" "$tmp/edit-ro.err"
chmod u+w "$edited/aur/.gitignore"
grep -Fq 'install: other.install' "$edited/aur/aurgen.install.yaml" || fail "read-only ignore file: the edit was lost"
cat "$tmp/edit-ro.out" "$tmp/edit-ro.err" > "$tmp/edit-ro.all"
grep -Fq "Cannot update $edited/aur/.gitignore" "$tmp/edit-ro.all" || fail "read-only ignore file: no warning" "$tmp/edit-ro.err"
cmp -s "$tmp/edited-rules" "$edited/aur/.gitignore" || fail "read-only ignore file changed" "$edited/aur/.gitignore"

# config edit leaves custom rules alone; the custom rules extend the managed template.
cp "$tmp/custom-rules" "$edited/aur/.gitignore"
EDITOR="$stub/set-hook" AURGEN_TEST_HOOK=third.install run_cli "$edited" edit-custom config edit ||
    fail "config edit failed with custom rules" "$tmp/edit-custom.err"
cmp -s "$tmp/custom-rules" "$edited/aur/.gitignore" || fail "config edit overwrote custom rules" "$edited/aur/.gitignore"

# config import: the imported hook can be staged right away.
imported="$tmp/imported"
prepare_repo "$imported"
mkdir -p "$imported/aur"
cat > "$imported/aur/PKGBUILD" <<'EOF'
pkgname=tmpcleaner
pkgver=1.0.0
pkgrel=1
pkgdesc="Temporary file cleaner"
arch=('any')
license=('GPL-3.0-or-later')
install=imported.install
source=()
package() {
    make install DESTDIR="$pkgdir" PREFIX=/usr
}
EOF
touch "$imported/aur/imported.install"
if fixture_bwrap_works; then
    run_cli "$imported" import config import || fail "config import failed" "$tmp/import.err"
    grep -Fq 'imported.install' "$imported/aur/aurgen.install.yaml" ||
        fail "config import did not record package.install" "$imported/aur/aurgen.install.yaml"
    "$real_git" -C "$imported" add -- aur/imported.install 2>/dev/null ||
        fail "config import: the imported hook is still ignored" "$imported/aur/.gitignore"
else
    echo "SKIP: config import row needs bubblewrap (bwrap)"
fi

# config reset: the obsolete exception goes away.
reset="$tmp/reset"
prepare_repo "$reset"
mkdir -p "$reset/aur"
printf 'package:\n  install: old.install\n' > "$reset/aur/aurgen.install.yaml"
touch "$reset/aur/old.install"
run_init "$reset" reset-init || fail "aurgen_init failed before reset" "$tmp/reset-init.err"
"$real_git" -C "$reset" add -- aur
"$real_git" -C "$reset" -c user.name=t -c user.email=t@example.invalid commit -q -m config || fail "could not commit the reset fixture"
run_cli "$reset" reset config reset || fail "config reset failed" "$tmp/reset.err"
"$real_git" -C "$reset" check-ignore --no-index -q -- aur/old.install ||
    fail "config reset: the obsolete hook still has an exception" "$reset/aur/.gitignore"

# An alternate-config preview never writes its hook into the project's ignore file.
preview="$tmp/preview"
prepare_repo "$preview"
mkdir -p "$preview/aur"
printf 'package:\n  install: saved.install\n' > "$preview/aur/aurgen.install.yaml"
printf 'package:\n  install: alt.install\n' > "$preview/alt.yaml"
touch "$preview/aur/saved.install" "$preview/aur/alt.install"
cp "$managed_ignore" "$preview/aur/.gitignore"
cp "$preview/aur/.gitignore" "$tmp/preview-rules"
run_init "$preview" preview-alt AURGEN_MODE=golden AURGEN_CONFIG_FILE="$preview/alt.yaml" ||
    fail "golden preview failed with an alternate config" "$tmp/preview-alt.err"
cmp -s "$tmp/preview-rules" "$preview/aur/.gitignore" ||
    fail "alternate-config preview changed aur/.gitignore" "$preview/aur/.gitignore"

# A first preview seeds a missing file from the saved project config.
rm -f "$preview/aur/.gitignore"
run_init "$preview" preview-seed AURGEN_MODE=golden AURGEN_CONFIG_FILE="$preview/alt.yaml" ||
    fail "golden preview failed without aur/.gitignore" "$tmp/preview-seed.err"
[[ -f "$preview/aur/.gitignore" ]] || fail "first preview did not create aur/.gitignore" "$tmp/preview-seed.err"
rc=0
"$real_git" -C "$preview" check-ignore --no-index -q -- aur/saved.install || rc=$?
(( rc == 1 )) || fail "seeded aur/.gitignore lacks the saved hook (check-ignore exit $rc)" "$preview/aur/.gitignore"
"$real_git" -C "$preview" check-ignore --no-index -q -- aur/alt.install ||
    fail "seeded aur/.gitignore took the preview's hook" "$preview/aur/.gitignore"

# A hand-edited saved hook reaches an existing template during a dry run or golden preview.
for preview_mode in local golden; do
    handed="$tmp/handed-$preview_mode"
    prepare_repo "$handed"
    mkdir -p "$handed/aur"
    cp "$managed_ignore" "$handed/aur/.gitignore"
    printf 'package:\n  install: hand.install\n' > "$handed/aur/aurgen.install.yaml"
    touch "$handed/aur/hand.install"
    run_init "$handed" "handed-$preview_mode" AURGEN_MODE="$preview_mode" dry_run=1 ||
        fail "$preview_mode preview failed with a hand-edited hook" "$tmp/handed-$preview_mode.err"
    "$real_git" -C "$handed" add -- aur/hand.install 2>/dev/null ||
        fail "$preview_mode preview: the hand-edited hook is still ignored" "$handed/aur/.gitignore"
done

# A dry run still migrates a legacy template, using the saved hook.
legacy_dry="$tmp/legacy-dry"
prepare_repo "$legacy_dry"
mkdir -p "$legacy_dry/aur"
printf '%s\n' '*' '!.gitignore' '!PKGBUILD' '!.SRCINFO' '!*.install' '!aurgen.install.yaml' > "$legacy_dry/aur/.gitignore"
printf 'package:\n  install: kept.install\n' > "$legacy_dry/aur/aurgen.install.yaml"
touch "$legacy_dry/aur/kept.install" "$legacy_dry/aur/other.install"
run_init "$legacy_dry" legacy-dry AURGEN_MODE=local dry_run=1 ||
    fail "dry run failed on a legacy aur/.gitignore" "$tmp/legacy-dry.err"
"$real_git" -C "$legacy_dry" check-ignore --no-index -q -- aur/other.install ||
    fail "dry run did not migrate the legacy aur/.gitignore" "$legacy_dry/aur/.gitignore"
"$real_git" -C "$legacy_dry" add -- aur/kept.install 2>/dev/null ||
    fail "dry run migration dropped the saved hook" "$legacy_dry/aur/.gitignore"

# aur/.gitignore ignores PKGBUILD.HEADER. A header committed with `git add -f` reaches
# the PKGBUILD a fresh clone generates, and the managed ignore file stays as written.
kept="$tmp/kept"
mkdir -p "$kept"
printf '#!/bin/bash\necho hi\n' > "$kept/tool"
chmod +x "$kept/tool"
printf '0.1.0\n' > "$kept/VERSION"
"$real_git" init -q -b main "$kept"
"$real_git" -C "$kept" add -A
"$real_git" -C "$kept" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m init
"$real_git" -C "$kept" -c tag.gpgsign=false tag v0.1.0
"$real_git" -C "$kept" remote add origin "https://github.com/example/kept.git"
run_init "$kept" kept-init || fail "aurgen_init failed on the header fixture" "$tmp/kept-init.err"
cmp -s "$managed_ignore" "$kept/aur/.gitignore" || fail "the header fixture did not get the managed aur/.gitignore" "$kept/aur/.gitignore"
printf '%s\n' '# Copyright (C) 2020 Kept Maintainer <kept@example.invalid>' '# SPDX-License-Identifier: MIT' \
    '# Maintainer: Kept Maintainer <kept@example.invalid>' > "$kept/aur/PKGBUILD.HEADER"
cp "$kept/aur/PKGBUILD.HEADER" "$tmp/kept-header"
"$real_git" -C "$kept" check-ignore -q -- aur/PKGBUILD.HEADER ||
    fail "aur/.gitignore no longer ignores PKGBUILD.HEADER; update the guides" "$kept/aur/.gitignore"
"$real_git" -C "$kept" add -- aur/.gitignore
"$real_git" -C "$kept" add -f -- aur/PKGBUILD.HEADER
"$real_git" -C "$kept" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m header
kept_clone="$tmp/kept-clone"
"$real_git" clone -q -- "$kept" "$kept_clone"
"$real_git" -C "$kept_clone" remote set-url origin "https://github.com/example/kept.git"
"$real_git" -C "$kept_clone" config user.name "Other Machine"
"$real_git" -C "$kept_clone" config user.email "other@example.invalid"
aur_stub="$tmp/aur-bin"
mkdir -p "$aur_stub"
printf '#!/bin/bash\nif [[ "${1:-}" == --printsrcinfo ]]; then\n    printf "pkgbase = kept\\n"\nfi\nexit 0\n' > "$aur_stub/makepkg"
for tool in updpkgsums namcap; do
    printf '#!/bin/bash\nexit 0\n' > "$aur_stub/$tool"
done
for tool in curl gpg; do
    printf '#!/bin/bash\nexit 1\n' > "$aur_stub/$tool"
done
chmod +x "$aur_stub"/*
if ! (cd "$kept_clone" && PATH="$aur_stub:$stub:$PATH" GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN AURGEN_NON_INTERACTIVE=1 \
    "$ROOT/bin/aurgen" -n --dry-run aur </dev/null) >"$tmp/kept-dry.out" 2>&1; then
    fail "aur dry run failed in a fresh clone with a committed header" "$tmp/kept-dry.out"
fi
kept_lines=$(wc -l < "$tmp/kept-header")
cmp -s "$tmp/kept-header" <(head -n "$kept_lines" "$kept_clone/aur/dry-run/PKGBUILD") ||
    fail "the fresh clone's PKGBUILD does not start with the committed header" "$kept_clone/aur/dry-run/PKGBUILD"
cmp -s "$tmp/kept-header" "$kept_clone/aur/PKGBUILD.HEADER" ||
    fail "the aur dry run changed the committed header" "$kept_clone/aur/PKGBUILD.HEADER"
cmp -s "$managed_ignore" "$kept_clone/aur/.gitignore" ||
    fail "the force-added header changed the managed aur/.gitignore" "$kept_clone/aur/.gitignore"
kept_status=$("$real_git" -C "$kept_clone" status --porcelain -- aur/.gitignore aur/PKGBUILD.HEADER)
[[ -z "$kept_status" ]] || fail "the fresh clone shows changes to tracked aur files: $kept_status"

# A template generated from install_messages names aur/hooked.install, which aur/.gitignore
# ignores. Each documented way to own the template keeps that hook: force-add it beside the
# template ("track"), or name it in package.install so the managed ignore file re-includes
# it ("configure"). A fresh clone then has the hook byte for byte and the unstamped template
# prepares an aur dry run without being regenerated.
hooked_stub="$tmp/hooked-bin"
mkdir -p "$hooked_stub"
printf '#!/bin/bash\nif [[ "${1:-}" == --printsrcinfo ]]; then\n    printf "pkgbase = hooked\\n"\nfi\nexit 0\n' > "$hooked_stub/makepkg"
chmod +x "$hooked_stub/makepkg"
# hooked_deploy REPO LABEL: an aur dry run with a deploy preview. The preview resolves every
# install= file the recipe names, so a missing hook fails it (a plain aur dry run does not).
hooked_deploy() {
    (cd "$1" && PATH="$hooked_stub:$aur_stub:$stub:$PATH" GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN \
        AURGEN_NON_INTERACTIVE=1 "$ROOT/bin/aurgen" -n --dry-run aur --deploy </dev/null) >"$tmp/$2.out" 2>&1
}
# A custom ignore file never gets the package.install exception, so there the configured hook
# is force-added ("custom-force") or re-included by the project's own rule ("custom-rule").
for own_mode in track configure custom-force custom-rule; do
    hooked="$tmp/hooked-$own_mode"
    mkdir -p "$hooked/aur"
    printf '#!/bin/bash\necho hi\n' > "$hooked/tool"
    chmod +x "$hooked/tool"
    printf '0.1.0\n' > "$hooked/VERSION"
    printf '%s\n' 'package:' '  install_messages:' '    post_install:' "      - 'Run hooked --help first.'" \
        > "$hooked/aur/aurgen.install.yaml"
    "$real_git" init -q -b main "$hooked"
    "$real_git" -C "$hooked" add -A
    "$real_git" -C "$hooked" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m init
    "$real_git" -C "$hooked" -c tag.gpgsign=false tag v0.1.0
    "$real_git" -C "$hooked" remote add origin "https://github.com/example/hooked.git"
    run_init "$hooked" "hooked-$own_mode-gen" AURGEN_MODE=local ||
        fail "aurgen_init failed on the hook fixture" "$tmp/hooked-$own_mode-gen.err"
    [[ -f "$hooked/aur/.PKGBUILD.0.stamp" && -s "$hooked/aur/hooked.install" ]] ||
        fail "$own_mode: install_messages did not generate a stamped template with aur/hooked.install" "$tmp/hooked-$own_mode-gen.err"
    grep -qx "install='hooked.install'" "$hooked/aur/PKGBUILD.0" ||
        fail "$own_mode: the generated template does not name aur/hooked.install" "$hooked/aur/PKGBUILD.0"
    "$real_git" -C "$hooked" check-ignore -q -- aur/hooked.install ||
        fail "$own_mode: aur/.gitignore no longer ignores a generated hook; update the guides" "$hooked/aur/.gitignore"
    rm -f "$hooked/aur/.PKGBUILD.0.stamp"
    if [[ "$own_mode" == custom-* ]]; then
        printf '!keep-me\n' >> "$hooked/aur/.gitignore"
        [[ "$own_mode" != custom-rule ]] || printf '!/hooked.install\n' >> "$hooked/aur/.gitignore"
        cp "$hooked/aur/.gitignore" "$tmp/hooked-$own_mode-rules"
    fi
    if [[ "$own_mode" == track ]]; then
        "$real_git" -C "$hooked" add -- aur
        "$real_git" -C "$hooked" add -f -- aur/PKGBUILD.0 aur/hooked.install
    else
        printf '  install: hooked.install\n' >> "$hooked/aur/aurgen.install.yaml"
        run_init "$hooked" "hooked-$own_mode-config" ||
            fail "aurgen_init failed after naming the hook in package.install" "$tmp/hooked-$own_mode-config.err"
        "$real_git" -C "$hooked" add -- aur
        "$real_git" -C "$hooked" add -f -- aur/PKGBUILD.0
        if [[ "$own_mode" == custom-force ]]; then
            # The documented check reports the hook the custom rules still ignore.
            if "$real_git" -C "$hooked" ls-files --error-unmatch aur/PKGBUILD.0 aur/hooked.install >/dev/null 2>&1; then
                fail "$own_mode: git add aur staged a hook the custom rules ignore; update the guides" "$hooked/aur/.gitignore"
            fi
            "$real_git" -C "$hooked" add -f -- aur/hooked.install
        fi
    fi
    "$real_git" -C "$hooked" ls-files --error-unmatch aur/PKGBUILD.0 aur/hooked.install >/dev/null 2>&1 ||
        fail "$own_mode: the documented steps did not track aur/PKGBUILD.0 and aur/hooked.install"
    "$real_git" -C "$hooked" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m own
    hooked_clone="$tmp/hooked-$own_mode-clone"
    "$real_git" clone -q -- "$hooked" "$hooked_clone"
    "$real_git" -C "$hooked_clone" remote set-url origin "https://github.com/example/hooked.git"
    cmp -s "$hooked/aur/hooked.install" "$hooked_clone/aur/hooked.install" ||
        fail "$own_mode: the fresh clone's aur/hooked.install differs from the committed hook"
    if ! hooked_deploy "$hooked_clone" "hooked-$own_mode-dry"; then
        fail "$own_mode: deploy preview failed in a fresh clone of an owned template with a hook" "$tmp/hooked-$own_mode-dry.out"
    fi
    grep -Fq '[aur-deploy]' "$tmp/hooked-$own_mode-dry.out" ||
        fail "$own_mode: the deploy preview did not run" "$tmp/hooked-$own_mode-dry.out"
    [[ ! -e "$hooked_clone/aur/.PKGBUILD.0.stamp" ]] ||
        fail "$own_mode: the fresh clone regenerated the owned template" "$tmp/hooked-$own_mode-dry.out"
    cmp -s "$hooked/aur/PKGBUILD.0" "$hooked_clone/aur/PKGBUILD.0" ||
        fail "$own_mode: the deploy preview changed the owned template" "$hooked_clone/aur/PKGBUILD.0"
    cmp -s "$hooked/aur/hooked.install" "$hooked_clone/aur/hooked.install" ||
        fail "$own_mode: the deploy preview changed the committed hook" "$hooked_clone/aur/hooked.install"
    hooked_status=$("$real_git" -C "$hooked_clone" status --porcelain -- aur/PKGBUILD.0 aur/hooked.install aur/.gitignore)
    [[ -z "$hooked_status" ]] || fail "$own_mode: the fresh clone shows changes to tracked aur files: $hooked_status"
    if [[ "$own_mode" == custom-* ]]; then
        cmp -s "$tmp/hooked-$own_mode-rules" "$hooked_clone/aur/.gitignore" ||
            fail "$own_mode: the ownership steps changed the custom rules" "$hooked_clone/aur/.gitignore"
    fi
done

# Release archives before package.keep listed doc/ export-ignored the guides, so an exported
# source tree may lack them. The PKGBUILD.HEADER
# section must say the file is git-ignored and how to keep it, and the aur/.gitignore
# listing must match the managed template.
gen_guide="$ROOT/doc/PKGBUILD-GENERATION.md"
if [[ -f "$gen_guide" ]]; then
    header_section=$(awk '/^## /{on = ($0 == "## PKGBUILD.HEADER")} on' "$gen_guide")
    [[ "$header_section" == *'aur/.gitignore'* && "$header_section" == *'git add -f aur/PKGBUILD.HEADER'* ]] ||
        fail "the PKGBUILD.HEADER section does not say aur/.gitignore ignores the file and that git add -f keeps it"
    # The ownership steps the hook rows above follow: force-add the hook with the template,
    # or name it in package.install.
    ignore_section=$(awk '/^##+ /{on = ($0 == "### aur/.gitignore")} on' "$gen_guide")
    [[ "$ignore_section" == *'git add -f aur/PKGBUILD.0 aur/demo.install'* &&
        "$ignore_section" == *'install: demo.install'* ]] ||
        fail "the aur/.gitignore section does not say how to keep the install scriptlet of a committed template"
    # Only a managed ignore file gets the exception; a custom one needs a manual step.
    configure_step=$(grep -F 'install: demo.install' <<<"$ignore_section")
    [[ "$configure_step" == *'In a managed '*'A custom '*'git add -f aur/demo.install'*'!/demo.install'* &&
        "$ignore_section" == *'git ls-files --error-unmatch aur/PKGBUILD.0 aur/demo.install'* ]] ||
        fail "the aur/.gitignore section does not say how to track a configured scriptlet under custom ignore rules"
    listing=$(awk '/^##+ /{on = ($0 == "### aur/.gitignore")} on && /^```/{n++; next} on && n == 1' "$gen_guide")
    [[ "$listing" == "$(<"$managed_ignore")" ]] ||
        fail "the aur/.gitignore listing in doc/PKGBUILD-GENERATION.md differs from the managed template:"$'\n'"$listing"
else
    printf 'SKIP: doc/PKGBUILD-GENERATION.md absent (exported source tree), guide rows not run\n'
fi
aur_guide="$ROOT/doc/AUR.md"
if [[ -f "$aur_guide" ]]; then
    grep -Eq 'force-add it, or name it in .*only in a managed .*git ls-files --error-unmatch' "$aur_guide" ||
        fail "doc/AUR.md does not limit the package.install exception to a managed aur/.gitignore"
else
    printf 'SKIP: doc/AUR.md absent (exported source tree), guide row not run\n'
fi
