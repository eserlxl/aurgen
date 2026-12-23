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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-first-run-import.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" GNUPGHOME="$tmp/gnupg"
export XDG_CACHE_HOME="$tmp/cache" AURGEN_LOG="$tmp/aurgen.log" AURGEN_ERROR_LOG="$tmp/aurgen-error.log"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" || exit 1
mkdir -m 700 "$GNUPGHOME" || exit 1
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

fail() {
    echo "$1"
    if [[ -f "$tmp/git.err" ]]; then
        echo "--- git stderr ---"
        cat "$tmp/git.err"
    fi
    if [[ -f "$tmp/git.out" ]]; then
        echo "--- git stdout ---"
        cat "$tmp/git.out"
    fi
    if [[ -n "${2:-}" && -f "$2" ]]; then
        echo "--- $2 ---"
        cat "$2"
    fi
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub" || exit 1
printf '#!/bin/bash\nexit 0\n' > "$stub/gh" || exit 1
printf '#!/bin/bash\nexit 0\n' > "$stub/makepkg" || exit 1
chmod +x "$stub/gh" "$stub/makepkg" || exit 1

repo="$tmp/src"
mkdir -p "$repo" || exit 1
cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$repo/" || exit 1
rm -f "$repo/aur/aurgen.install.yaml" || exit 1
cp "$ROOT/tests/fixtures/tmpcleaner/hand/PKGBUILD" "$repo/aur/PKGBUILD" || exit 1
# A project before migration keeps its hand-written install file next to the PKGBUILD.
cp "$ROOT/tests/fixtures/tmpcleaner/hand/tmpcleaner.install" "$repo/aur/" || exit 1

git -C "$repo" init -q -b master || exit 1
git -C "$repo" config user.email "t@example.com" || exit 1
git -C "$repo" config user.name "t" || exit 1
git -C "$repo" config commit.gpgsign false || exit 1
git -C "$repo" remote add origin "https://github.com/eserlxl/tmpCleaner.git" || exit 1
git -C "$repo" add -A || exit 1
git -C "$repo" commit -q -m init || exit 1

export PATH="$stub:$PATH"
export XDG_STATE_HOME="$tmp/state"
mkdir -p "$XDG_STATE_HOME" || exit 1

run_preview() (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n --dry-run git
) >|"$tmp/git.out" 2>|"$tmp/git.err"

# A sandbox startup error must reach the first-run caller before any recipe code runs.
mkdir -p "$tmp/unavailable" || exit 1
printf '#!/bin/bash\necho "bwrap startup failed" >&2\nexit 1\n' > "$tmp/unavailable/bwrap" || exit 1
chmod +x "$tmp/unavailable/bwrap" || exit 1
printf '%s\n' 'echo "PKGBUILD was sourced" >&2' >> "$repo/aur/PKGBUILD" || exit 1
if PATH="$tmp/unavailable:$PATH" run_preview; then
    fail "automatic import succeeded after bwrap failed"
fi
grep -Fq 'bwrap startup failed' "$tmp/git.err" || fail "missing sandbox startup error"
if grep -Fq 'PKGBUILD was sourced' "$tmp/git.err"; then
    fail "automatic import sourced the PKGBUILD after bwrap failed"
fi
[[ ! -e "$repo/aur/aurgen.install.yaml" && ! -e "$repo/aur/dry-run/aurgen.install.yaml" ]] || fail "sandbox startup failure created a config"

# Without bwrap on PATH the preview names the package to install instead.
mkdir -p "$tmp/no-bwrap-bin" || exit 1
IFS=: read -ra path_dirs <<< "$PATH"
for dir in "${path_dirs[@]}"; do
    for tool in "$dir"/*; do
        name="${tool##*/}"
        [[ "$name" != bwrap && -f "$tool" && -x "$tool" && ! -e "$tmp/no-bwrap-bin/$name" ]] || continue
        ln -s "$tool" "$tmp/no-bwrap-bin/$name" || exit 1
    done
done
if PATH="$tmp/no-bwrap-bin" run_preview; then
    fail "automatic import succeeded without bwrap"
fi
grep -Fq '[config] Importing a PKGBUILD needs bubblewrap (sudo pacman -S bubblewrap)' "$tmp/git.err" ||
    fail "missing bubblewrap requirement message"
grep -Fq "Could not import $repo/aur/PKGBUILD" "$tmp/git.err" || fail "missing import error without bwrap"
# config generate alone leaves the recipe untracked, and the overwrite guard then refuses it.
grep -Fq "or move it out of $repo/aur, or stage it and, when present, $repo/aur/.SRCINFO with 'git add -f', commit them to Git and leave both unmodified, before writing aur/aurgen.install.yaml with 'aurgen config generate'" "$tmp/git.err" ||
    fail "import error offers config generate without force-adding and committing the recipe and its .SRCINFO or moving it"
if grep -Fq "fix the PKGBUILD, or write aur/aurgen.install.yaml with 'aurgen config generate'" "$tmp/git.err"; then
    fail "import error still offers config generate as a way out on its own"
fi
if grep -Fq 'PKGBUILD was sourced' "$tmp/git.err"; then
    fail "automatic import sourced the PKGBUILD without bwrap"
fi
[[ ! -e "$repo/aur/aurgen.install.yaml" && ! -e "$repo/aur/dry-run/aurgen.install.yaml" ]] || fail "import without bwrap created a config"

expect_import_failure() {
    cat >| "$repo/aur/PKGBUILD" || exit 1
    cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.unimportable" || exit 1
    if run_preview; then
        fail "aurgen git accepted an unimportable PKGBUILD"
    fi
    grep -Fq "Could not import $repo/aur/PKGBUILD" "$tmp/git.err" || fail "missing import error"
    [[ ! -e "$repo/aur/aurgen.install.yaml" ]] || fail "failed import wrote aurgen.install.yaml"
    [[ ! -e "$repo/aur/dry-run/aurgen.install.yaml" ]] || fail "failed dry-run import left aur/dry-run/aurgen.install.yaml"
    cmp -s "$tmp/PKGBUILD.unimportable" "$repo/aur/PKGBUILD" || fail "failed import changed the hand-written PKGBUILD"
}

# Rows that import the recipe need the real bubblewrap sandbox.
sandbox=1
if ! fixture_bwrap_works; then
    sandbox=0
    echo "SKIP: first-run PKGBUILD import checks need bubblewrap (bwrap)"
fi
if (( sandbox )); then
    expect_import_failure <<'EOF'
pkgname=hand-written-package
pkgdesc='A hand-written package with custom install steps'
package() {
    install -Dm755 custom.sh "$pkgdir/usr/bin/custom"
}
EOF

    expect_import_failure <<'EOF'
pkgname=(hand-cli hand-docs)
package_hand-cli() { make install; }
package_hand-docs() { make install-docs; }
EOF
    for name in hand-cli hand-docs; do
        grep -Fq "$name" "$tmp/git.err" || fail "automatic import did not report split package $name"
    done

    # A validation failure must leave the first import available for retry.
    expect_import_failure < <(cat "$ROOT/tests/fixtures/tmpcleaner/hand/PKGBUILD"; printf '\nepoch=0\n')
    grep -Fq "Invalid package.epoch '0'" "$tmp/git.err" || fail "missing imported epoch validation error"

    # The usual AUR spellings, a relative first cd and DESTDIR="$pkgdir/", import on the first run.
    cat >| "$repo/aur/PKGBUILD" <<'EOF' || exit 1
pkgname=linux-tmpcleaner
pkgver=1.0.0
pkgrel=1
pkgdesc='relative source cd'
arch=('any')
license=('MIT')
prepare() {
  cd "$pkgname-$pkgver"
  touch prepared
}
package() {
  cd "$pkgname-$pkgver"
  make DESTDIR="$pkgdir/" PREFIX=/usr install
}
EOF
    run_preview || fail "the first run refused a relative source-root cd"
    grep -Fxq "pkgdesc='relative source cd'" "$repo/aur/dry-run/PKGBUILD.0" ||
        fail "the first run did not import the relative-cd recipe" "$repo/aur/dry-run/PKGBUILD.0"
    rm -rf -- "$repo/aur/dry-run" || exit 1

    cp "$ROOT/tests/fixtures/tmpcleaner/hand/PKGBUILD" "$repo/aur/PKGBUILD" || exit 1

    run_preview || fail "aurgen git failed"

    pkg="$repo/aur/dry-run/PKGBUILD.0"
    [[ -f "$pkg" ]] || fail "PKGBUILD.0 was not written to aur/dry-run"
    [[ ! -e "$repo/aur/PKGBUILD.0" ]] || fail "dry-run wrote aur/PKGBUILD.0"
    [[ ! -e "$repo/aur/aurgen.install.yaml" ]] || fail "dry-run wrote aur/aurgen.install.yaml"
    [[ -f "$repo/aur/dry-run/aurgen.install.yaml" ]] || fail "dry-run did not write aur/dry-run/aurgen.install.yaml"
    grep -qx 'pkgname=linux-tmpcleaner' "$pkg" || fail "pkgname should be linux-tmpcleaner" "$pkg"
    grep -qx "pkgdesc='Systemd timer that deletes old /tmp entries while protecting files in use'" "$pkg" || fail "pkgdesc should keep the hand-written text" "$pkg"
    grep -qx "conflicts=('tmpcleaner')" "$pkg" || fail "conflicts should keep tmpcleaner" "$pkg"
    grep -qx "backup=('etc/tmpcleaner/tmpcleaner.conf')" "$pkg" || fail "backup should keep the hand-written path" "$pkg"
    grep -qx "install='tmpcleaner.install'" "$pkg" || fail "install should keep tmpcleaner.install" "$pkg"

    sed -i -e "s/^pkgdesc=.*/pkgdesc='Updated cleaner description'/" \
        -e 's/^  make test$/  make test VERBOSE=1/' "$repo/aur/PKGBUILD" || exit 1
    run_preview || fail "dry-run failed after editing the hand-written PKGBUILD"
    preview="$repo/aur/dry-run/PKGBUILD"
    grep -Fxq "pkgdesc='Updated cleaner description'" "$preview" || fail "preview missed the edited description" "$preview"
    grep -Fxq '    make test VERBOSE=1' "$preview" || fail "preview missed the edited check command" "$preview"

    # An edit to the staged import survives the next dry run, which uses it
    # even though the recipe is still there and has changed since.
    staged="$repo/aur/dry-run/aurgen.install.yaml"
    cp "$staged" "$tmp/untouched-import.yaml" || exit 1
    cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.unedited" || exit 1
    sed -i 's/Updated cleaner description/Maintainer description/' "$staged" || exit 1
    ! cmp -s "$tmp/untouched-import.yaml" "$staged" || fail "the staged import was not edited" "$staged"
    cp "$staged" "$tmp/edited-import.yaml" || exit 1
    sed -i "s/^pkgdesc=.*/pkgdesc='Recipe description'/" "$repo/aur/PKGBUILD" || exit 1
    run_preview || fail "a dry run beside an edited import failed"
    cmp -s "$tmp/edited-import.yaml" "$staged" || fail "a dry run overwrote the edited import" "$staged"
    grep -Fxq "pkgdesc='Maintainer description'" "$preview" || fail "a dry run ignored the edited import" "$preview"
    cp "$tmp/PKGBUILD.unedited" "$repo/aur/PKGBUILD" || exit 1
    cp "$tmp/untouched-import.yaml" "$staged" || exit 1

    # The import preview the real writer just staged must be recognised and
    # dropped by a later dry run once the recipe has left aur/, as the real
    # run would then generate the default config and package name.
    mv -- "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.moved" || exit 1
    run_preview || fail "a dry run after the recipe left aur/ failed"
    grep -qx 'pkgname=tmpcleaner' "$pkg" || fail "a dry run adopted the import preview a real dry run staged" "$pkg"
    if [[ -e "$staged" ]]; then
        IFS= read -r first_line < "$staged" || first_line=
        [[ "$first_line" != '# aurgen import preview, removed once the recipe is gone; sha256 '* ]] ||
            fail "a dry run kept the tagged import preview" "$staged"
        if grep -Fq linux-tmpcleaner "$staged"; then
            fail "a dry run kept the imported package name in aur/dry-run/aurgen.install.yaml" "$staged"
        fi
    fi
    [[ ! -e "$repo/aur/aurgen.install.yaml" ]] || fail "a dry run after the recipe left aur/ wrote aur/aurgen.install.yaml"
    mv -- "$tmp/PKGBUILD.moved" "$repo/aur/PKGBUILD" || exit 1

    printf '\nepoch=0\n' >> "$repo/aur/PKGBUILD" || exit 1
    if run_preview; then
        fail "dry-run accepted an invalid edit after a successful import"
    fi
    grep -Fq "Invalid package.epoch '0'" "$tmp/git.err" || fail "preview did not report the invalid edit"
    [[ ! -e "$repo/aur/aurgen.install.yaml" ]] || fail "re-import wrote aur/aurgen.install.yaml"

    # clean skips the first-run import, so it must keep the recipe that import would capture.
    printf 'hand srcinfo\n' >| "$repo/aur/.SRCINFO" || exit 1
    cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.hand" || exit 1
    cp "$repo/aur/.SRCINFO" "$tmp/SRCINFO.hand" || exit 1
    [[ -f "$repo/aur/dry-run/aurgen.install.yaml" ]] || fail "the preview left no dry-run output for clean to remove"
    (cd "$repo" && "$ROOT/bin/aurgen" clean) >|"$tmp/git.out" 2>|"$tmp/git.err" || fail "aurgen clean failed before any import"
    cmp -s "$tmp/PKGBUILD.hand" "$repo/aur/PKGBUILD" || fail "aurgen clean changed the unimported PKGBUILD"
    cmp -s "$tmp/SRCINFO.hand" "$repo/aur/.SRCINFO" || fail "aurgen clean changed the unimported .SRCINFO"
    grep -Fq "'aurgen config import'" "$tmp/git.out" || fail "aurgen clean did not name aurgen config import"
    [[ ! -e "$repo/aur/aurgen.install.yaml" ]] || fail "aurgen clean imported the hand-written PKGBUILD"
    [[ ! -e "$repo/aur/dry-run/aurgen.install.yaml" ]] || fail "aurgen clean kept the dry-run output"
    rm -f -- "$repo/aur/.SRCINFO" || exit 1
fi

# PKGBUILD.0 or its stamp marks aur/PKGBUILD as aurgen's own output: a build
# run with no config must use the defaults, never import that output.
cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.before-marker" || exit 1
printf '%s\n' 'echo "PKGBUILD was sourced" >&2' >> "$repo/aur/PKGBUILD" || exit 1
for marker in PKGBUILD.0 .PKGBUILD.0.stamp; do
    rm -rf -- "$repo/aur/dry-run" || exit 1
    printf 'generated marker\n' >| "$repo/aur/$marker" || exit 1
    run_preview || true
    if grep -Fq 'PKGBUILD was sourced' "$tmp/git.err" ||
        grep -Eq "(Imported|Could not import) $repo/aur/PKGBUILD" "$tmp/git.out" "$tmp/git.err"; then
        fail "a build run imported aur/PKGBUILD beside aur/$marker"
    fi
    [[ ! -e "$repo/aur/aurgen.install.yaml" ]] || fail "a build run beside aur/$marker wrote aur/aurgen.install.yaml"
    # The negatives above also hold for a run that dies before the import
    # gate: the default recipe in the preview proves the run got past it.
    grep -qx 'pkgname=tmpcleaner' "$repo/aur/dry-run/PKGBUILD.0" 2>/dev/null ||
        fail "a build run beside aur/$marker did not generate the default recipe" "$repo/aur/dry-run/PKGBUILD.0"
    rm -f -- "$repo/aur/$marker" || exit 1
done
cp "$tmp/PKGBUILD.before-marker" "$repo/aur/PKGBUILD" || exit 1

# A dry run that imports nothing must not adopt an import an earlier dry run
# staged: once the recipe has left aur/, the real run generates the default
# config and the repository's package name.
stale="$tmp/stale"
mkdir -p "$stale" || exit 1
cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$stale/" || exit 1
rm -rf -- "$stale/hand" || exit 1
rm -f -- "$stale/aur/aurgen.install.yaml" || exit 1
git -C "$stale" init -q -b master || exit 1
git -C "$stale" config user.email "t@example.com" || exit 1
git -C "$stale" config user.name "t" || exit 1
git -C "$stale" config commit.gpgsign false || exit 1
git -C "$stale" remote add origin "https://github.com/eserlxl/tmpCleaner.git" || exit 1
git -C "$stale" add -A || exit 1
git -C "$stale" commit -q -m init || exit 1
# Write <body> as the import preview an earlier dry run staged: the tag line
# and the SHA-256 of the YAML below it, as lib/init.sh writes them.
plant_import_preview() {
    local body="$1" sum
    rm -rf -- "$stale/aur/dry-run" || exit 1
    mkdir -p "$stale/aur/dry-run" || exit 1
    sum=$(printf '%s\n' "$body" | sha256sum) || exit 1
    printf '%s %s\n%s\n' '# aurgen import preview, removed once the recipe is gone; sha256' "${sum%% *}" "$body" \
        >| "$stale/aur/dry-run/aurgen.install.yaml" || exit 1
}
run_stale_preview() {
    (cd "$stale" && "$ROOT/bin/aurgen" -n --dry-run git) >|"$tmp/git.out" 2>|"$tmp/git.err"
}
plant_import_preview $'package:\n  name: stale-import'
run_stale_preview || fail "a dry run beside a leftover import preview failed"
grep -qx 'pkgname=tmpcleaner' "$stale/aur/dry-run/PKGBUILD.0" 2>/dev/null ||
    fail "a dry run adopted a leftover import preview" "$stale/aur/dry-run/PKGBUILD.0"
if grep -rFq stale-import "$stale/aur/dry-run"; then
    fail "a dry run kept the leftover import preview in aur/dry-run"
fi
[[ ! -e "$stale/aur/aurgen.install.yaml" ]] || fail "a dry run beside a leftover import preview wrote aur/aurgen.install.yaml"

# A preview the maintainer edited after it was staged no longer matches its
# tag: it is their config now, kept and honoured.
plant_import_preview $'package:\n  name: stale-import'
sed -i 's/stale-import/edited-preview/' "$stale/aur/dry-run/aurgen.install.yaml" || exit 1
cp "$stale/aur/dry-run/aurgen.install.yaml" "$tmp/edited-preview.yaml" || exit 1
run_stale_preview || fail "a dry run beside an edited import preview failed"
grep -qx 'pkgname=edited-preview' "$stale/aur/dry-run/PKGBUILD.0" 2>/dev/null ||
    fail "a dry run dropped an import preview the maintainer edited" "$stale/aur/dry-run/PKGBUILD.0"
cmp -s "$tmp/edited-preview.yaml" "$stale/aur/dry-run/aurgen.install.yaml" ||
    fail "a dry run changed an import preview the maintainer edited" "$stale/aur/dry-run/aurgen.install.yaml"

# The default config the first dry run generates, with package: added by
# hand as its hint suggests, carries no tag: later dry runs keep and honour it.
rm -rf -- "$stale/aur/dry-run" || exit 1
run_stale_preview || fail "a first dry run without any config failed"
[[ -f "$stale/aur/dry-run/aurgen.install.yaml" ]] || fail "a first dry run wrote no default config to aur/dry-run"
printf '%s\n' 'package:' '  name: hand-edited' >> "$stale/aur/dry-run/aurgen.install.yaml" || exit 1
cp "$stale/aur/dry-run/aurgen.install.yaml" "$tmp/hand-edited.yaml" || exit 1
run_stale_preview || fail "a dry run beside a hand-edited default config failed"
grep -qx 'pkgname=hand-edited' "$stale/aur/dry-run/PKGBUILD.0" 2>/dev/null ||
    fail "a dry run dropped the hand-edited default config in aur/dry-run" "$stale/aur/dry-run/PKGBUILD.0"
cmp -s "$tmp/hand-edited.yaml" "$stale/aur/dry-run/aurgen.install.yaml" ||
    fail "a dry run changed the hand-edited default config in aur/dry-run" "$stale/aur/dry-run/aurgen.install.yaml"

# The same holds while the hand-written recipe is still in aur/, in the build
# modes and in the AUR modes that stage the import themselves. Nothing is
# imported, so the recipe never runs and these rows need no bubblewrap.
cp "$ROOT/tests/fixtures/tmpcleaner/hand/PKGBUILD" "$stale/aur/PKGBUILD" || exit 1
expect_kept_config() {
    local label="$1" mode
    cp "$stale/aur/dry-run/aurgen.install.yaml" "$tmp/kept.yaml" || exit 1
    for mode in git aur-init; do
        (cd "$stale" && PATH="$tmp/unavailable:$PATH" "$ROOT/bin/aurgen" -n --dry-run "$mode") >|"$tmp/git.out" 2>|"$tmp/git.err" ||
            fail "aurgen --dry-run $mode beside a recipe and $label failed"
        cmp -s "$tmp/kept.yaml" "$stale/aur/dry-run/aurgen.install.yaml" ||
            fail "aurgen --dry-run $mode changed $label" "$stale/aur/dry-run/aurgen.install.yaml"
        [[ "$(cat "$tmp/git.out" "$tmp/git.err" | grep -Fc "Using the edited $stale/aur/dry-run/aurgen.install.yaml")" == 1 ]] ||
            fail "aurgen --dry-run $mode did not say once that it uses $label"
        [[ ! -e "$stale/aur/aurgen.install.yaml" ]] || fail "aurgen --dry-run $mode wrote aur/aurgen.install.yaml"
    done
    grep -Fq "/kept-edit.git into " "$tmp/git.out" || fail "the aur-init preview ignored $label"
    grep -qx 'pkgname=kept-edit' "$stale/aur/dry-run/PKGBUILD.0" 2>/dev/null ||
        fail "the git preview ignored $label" "$stale/aur/dry-run/PKGBUILD.0"
}
plant_import_preview $'package:\n  name: stale-import'
sed -i 's/stale-import/kept-edit/' "$stale/aur/dry-run/aurgen.install.yaml" || exit 1
expect_kept_config "an edited import preview"
sed 's/hand-edited/kept-edit/' "$tmp/hand-edited.yaml" >| "$stale/aur/dry-run/aurgen.install.yaml" || exit 1
expect_kept_config "an edited default config"

# An untouched default config is nobody's edit: a recipe added after it was
# generated is still imported, which the broken sandbox makes visible.
rm -rf -- "$stale/aur/dry-run" || exit 1
mv -- "$stale/aur/PKGBUILD" "$tmp/PKGBUILD.later" || exit 1
run_stale_preview || fail "a dry run without a recipe failed"
[[ -f "$stale/aur/dry-run/aurgen.install.yaml" ]] || fail "a dry run without a recipe wrote no default config"
mv -- "$tmp/PKGBUILD.later" "$stale/aur/PKGBUILD" || exit 1
if PATH="$tmp/unavailable:$PATH" run_stale_preview; then
    fail "a dry run took an untouched default config for a maintainer's edit"
fi
grep -Fq "Could not import $stale/aur/PKGBUILD" "$tmp/git.err" || fail "a dry run did not import a recipe added after the default config"

if (( sandbox )); then
    # A first-run import gives the recipe the public origin and only the tracked
    # files, so a credential reaches neither the imported YAML nor the output.
    git -C "$repo" remote set-url origin "https://user:first-run-token-456@github.com/eserlxl/tmpCleaner.git" || exit 1
    printf 'first-run-token-456\n' > "$repo/credentials.txt" || exit 1
    rm -rf "$repo/aur/dry-run" || exit 1
    {
        cat "$ROOT/tests/fixtures/tmpcleaner/hand/PKGBUILD"
        cat <<'EOF'
url=$(git config --get remote.origin.url)
[[ "$url" == https://github.com/eserlxl/tmpCleaner.git ]] || { echo "origin URL differs: $url" >&2; exit 1; }
url=${url%.git}
[[ ! -e "$(git rev-parse --show-toplevel)/credentials.txt" ]] || { echo "an untracked file is visible" >&2; exit 1; }
EOF
    } >| "$repo/aur/PKGBUILD" || exit 1
    DEBUG_LEVEL=1 run_preview || fail "first-run import failed with a credential in the origin"
    [[ -f "$repo/aur/dry-run/aurgen.install.yaml" ]] || fail "first-run import did not write aur/dry-run/aurgen.install.yaml"
    if grep -rFq first-run-token-456 "$repo/aur/dry-run" "$tmp/git.out" "$tmp/git.err"; then
        fail "first-run import wrote the origin credential"
    fi
fi

# A config without package: (config generate, or a -c file) skips the first-run
# import. A real build must then refuse instead of moving an untracked
# hand-written recipe to the single .prev slot, which the next run overwrites.
make_guard_repo() {
    local dir="$1"
    mkdir -p "$dir" || exit 1
    cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$dir/" || exit 1
    rm -rf -- "$dir/aur" "$dir/hand" || exit 1
    git -C "$dir" init -q -b master || exit 1
    git -C "$dir" config user.email "t@example.com" || exit 1
    git -C "$dir" config user.name "t" || exit 1
    git -C "$dir" config commit.gpgsign false || exit 1
    git -C "$dir" remote add origin "https://github.com/eserlxl/tmpCleaner.git" || exit 1
    git -C "$dir" add -A || exit 1
    git -C "$dir" commit -q -m init || exit 1
    (cd "$dir" && "$ROOT/bin/aurgen" -n config generate) >|"$tmp/git.out" 2>|"$tmp/git.err" ||
        fail "aurgen config generate failed"
    [[ -f "$dir/aur/aurgen.install.yaml" ]] || fail "config generate wrote no config"
    if grep -Eq '^package:' "$dir/aur/aurgen.install.yaml"; then
        fail "config generate wrote a package: section" "$dir/aur/aurgen.install.yaml"
    fi
    cp "$ROOT/tests/fixtures/tmpcleaner/hand/PKGBUILD" "$dir/aur/PKGBUILD" || exit 1
    printf 'hand srcinfo\n' >| "$dir/aur/.SRCINFO" || exit 1
}

# A real local run builds, lists, checks and installs one stub package.
cat >| "$stub/makepkg" <<'EOF' || exit 1
#!/bin/bash
case " $* " in
    *" --packagelist "*) printf '%s\n' "$PWD/stub-1.0.0-1-any.pkg.tar.zst" ;;
    *" -sf "*) : >| "$PWD/stub-1.0.0-1-any.pkg.tar.zst" ;;
esac
exit 0
EOF
printf '#!/bin/bash\nexit 0\n' > "$stub/updpkgsums" || exit 1
printf '#!/bin/bash\nexit 0\n' > "$stub/namcap" || exit 1
chmod +x "$stub/makepkg" "$stub/updpkgsums" "$stub/namcap" || exit 1
guard="$tmp/guard"
make_guard_repo "$guard"
# The hand-written recipe names its scriptlet with install=, kept beside it.
cp "$ROOT/tests/fixtures/tmpcleaner/hand/tmpcleaner.install" "$guard/aur/" || exit 1
mkdir -p "$guard/alt" || exit 1
cp "$guard/aur/aurgen.install.yaml" "$guard/alt/alt.yaml" || exit 1
cp "$guard/aur/PKGBUILD" "$tmp/guard.PKGBUILD" || exit 1
cp "$guard/aur/.SRCINFO" "$tmp/guard.SRCINFO" || exit 1

expect_guard_refusal() {
    local label="$1" f
    shift
    if (cd "$guard" && "$ROOT/bin/aurgen" -n "$@" local) >|"$tmp/git.out" 2>|"$tmp/git.err"; then
        fail "aurgen local ($label) overwrote an unimported hand-written PKGBUILD"
    fi
    grep -Fq "config import' to adopt the recipe" "$tmp/git.err" ||
        fail "aurgen local ($label) did not name aurgen config import"
    grep -Fq "aur/.SRCINFO with 'git add -f', commit them" "$tmp/git.err" ||
        fail "aurgen local ($label) did not name the force-add the ignored recipe needs"
    cmp -s "$tmp/guard.PKGBUILD" "$guard/aur/PKGBUILD" || fail "aurgen local ($label) changed the hand-written PKGBUILD"
    cmp -s "$tmp/guard.SRCINFO" "$guard/aur/.SRCINFO" || fail "aurgen local ($label) changed the hand-written .SRCINFO"
    cmp -s "$ROOT/tests/fixtures/tmpcleaner/hand/tmpcleaner.install" "$guard/aur/tmpcleaner.install" ||
        fail "aurgen local ($label) moved the hand-written install file"
    for f in PKGBUILD.0 .PKGBUILD.0.stamp PKGBUILD.prev .SRCINFO.prev; do
        [[ ! -e "$guard/aur/$f" ]] || fail "aurgen local ($label) wrote aur/$f"
    done
}
expect_guard_refusal "generated config"
grep -Fq "Run 'aurgen config import'" "$tmp/git.err" || fail "the refusal named the wrong import command"
expect_guard_refusal "-c config" -c alt/alt.yaml
grep -Fq "Run 'aurgen -c $guard/alt/alt.yaml config import'" "$tmp/git.err" || fail "the refusal dropped the -c config"

# Follow the commit route the hints advise, step by step: committing only the
# PKGBUILD leaves the .SRCINFO beside it unrecoverable, so the guard still
# refuses and must name it; committing what the refusal names passes.
advised="$tmp/advised"
mkdir -p "$advised" || exit 1
cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$advised/" || exit 1
rm -rf -- "$advised/aur" "$advised/hand" || exit 1
git -C "$advised" init -q -b master || exit 1
git -C "$advised" config user.email "t@example.com" || exit 1
git -C "$advised" config user.name "t" || exit 1
git -C "$advised" config commit.gpgsign false || exit 1
git -C "$advised" remote add origin "https://github.com/eserlxl/tmpCleaner.git" || exit 1
git -C "$advised" add -A || exit 1
git -C "$advised" commit -q -m init || exit 1
mkdir -p "$advised/aur" || exit 1
cp "$ROOT/tests/fixtures/tmpcleaner/hand/PKGBUILD" "$advised/aur/PKGBUILD" || exit 1
printf 'hand srcinfo\n' >| "$advised/aur/.SRCINFO" || exit 1
cp "$advised/aur/PKGBUILD" "$tmp/advised.PKGBUILD" || exit 1
git -C "$advised" add -f aur/PKGBUILD || exit 1
git -C "$advised" commit -q -m "hand recipe" || exit 1
(cd "$advised" && "$ROOT/bin/aurgen" -n config generate) >|"$tmp/git.out" 2>|"$tmp/git.err" ||
    fail "aurgen config generate failed beside a committed hand-written PKGBUILD"
if (cd "$advised" && "$ROOT/bin/aurgen" -n local) >|"$tmp/git.out" 2>|"$tmp/git.err"; then
    fail "aurgen local overwrote a recipe whose .SRCINFO Git cannot restore"
fi
grep -Fq "or stage $advised/aur/PKGBUILD and, when present, $advised/aur/.SRCINFO with 'git add -f', commit them to Git and leave both unmodified" "$tmp/git.err" ||
    fail "the refusal did not name the .SRCINFO the guard requires, or the force-add it needs"
# config generate wrote an aur/.gitignore that ignores all but itself and the
# config, so a plain git add refuses the files the refusal names.
[[ -f "$advised/aur/.gitignore" ]] || fail "config generate wrote no aur/.gitignore"
if git -C "$advised" add aur/.SRCINFO 2>/dev/null; then
    fail "a plain git add staged the ignored aur/.SRCINFO, so the hint's -f goes untested"
fi
cmp -s "$tmp/advised.PKGBUILD" "$advised/aur/PKGBUILD" || fail "the refusal changed the committed PKGBUILD"
[[ ! -e "$advised/aur/PKGBUILD.0" ]] || fail "the refusal wrote aur/PKGBUILD.0"
git -C "$advised" add -f aur/PKGBUILD aur/.SRCINFO || exit 1
git -C "$advised" commit -q -m "hand srcinfo" || exit 1
(cd "$advised" && "$ROOT/bin/aurgen" -n local) >|"$tmp/git.out" 2>|"$tmp/git.err" ||
    fail "aurgen local refused after committing the files the refusal names"
[[ -f "$advised/aur/PKGBUILD.0" ]] || fail "aurgen local did not generate after the advised commit"

if (( sandbox )); then
    # After config import the hand-written recipe builds.
    (cd "$guard" && "$ROOT/bin/aurgen" -n config import) >|"$tmp/git.out" 2>|"$tmp/git.err" ||
        fail "aurgen config import failed"
    (cd "$guard" && "$ROOT/bin/aurgen" -n local) >|"$tmp/git.out" 2>|"$tmp/git.err" ||
        fail "aurgen local failed after config import"
    grep -qx 'pkgname=linux-tmpcleaner' "$guard/aur/PKGBUILD" ||
        fail "aurgen local after config import did not use the imported recipe" "$guard/aur/PKGBUILD"
fi

# A fresh clone that tracks its unchanged generated recipe builds as before.
tracked="$tmp/tracked"
make_guard_repo "$tracked"
git -C "$tracked" add -f aur/PKGBUILD aur/.SRCINFO aur/aurgen.install.yaml || exit 1
git -C "$tracked" commit -q -m recipe || exit 1
(cd "$tracked" && "$ROOT/bin/aurgen" -n local) >|"$tmp/git.out" 2>|"$tmp/git.err" ||
    fail "aurgen local refused a recipe Git can restore"
[[ -f "$tracked/aur/PKGBUILD.0" ]] || fail "aurgen local did not generate beside a tracked recipe"
grep -qx 'pkgname=tmpcleaner' "$tracked/aur/PKGBUILD" ||
    fail "aurgen local beside a tracked recipe did not use the config" "$tracked/aur/PKGBUILD"

# assume-unchanged and skip-worktree hide a local edit from git diff, so a
# tracked recipe carrying either flag is not restorable: generation refuses
# and leaves both the edited file and the index flag as they were.
for hide_flag in assume-unchanged skip-worktree; do
    for hidden in PKGBUILD .SRCINFO; do
        hidden_repo="$tmp/hidden-$hide_flag$hidden"
        make_guard_repo "$hidden_repo"
        git -C "$hidden_repo" add -f aur/PKGBUILD aur/.SRCINFO aur/aurgen.install.yaml || exit 1
        git -C "$hidden_repo" commit -q -m recipe || exit 1
        git -C "$hidden_repo" update-index "--$hide_flag" -- "aur/$hidden" || exit 1
        hidden_tag="$(git -C "$hidden_repo" ls-files -v -- "aur/$hidden")" || exit 1
        [[ "$hidden_tag" != "H aur/$hidden" ]] || fail "update-index --$hide_flag set no flag on $hidden"
        printf 'hidden edit\n' >| "$hidden_repo/aur/$hidden" || exit 1
        git -C "$hidden_repo" diff --quiet HEAD -- "aur/$hidden" ||
            fail "--$hide_flag did not hide the $hidden edit from git diff"
        if (cd "$hidden_repo" && "$ROOT/bin/aurgen" -n local) >|"$tmp/git.out" 2>|"$tmp/git.err"; then
            fail "aurgen local overwrote a $hidden whose edit --$hide_flag hides from Git"
        fi
        grep -Fq "config import" "$tmp/git.err" || fail "the --$hide_flag refusal did not name config import"
        grep -qx 'hidden edit' "$hidden_repo/aur/$hidden" ||
            fail "the --$hide_flag refusal changed the edited $hidden" "$hidden_repo/aur/$hidden"
        [[ ! -e "$hidden_repo/aur/PKGBUILD.0" ]] || fail "the --$hide_flag refusal wrote aur/PKGBUILD.0"
        [[ "$(git -C "$hidden_repo" ls-files -v -- "aur/$hidden")" == "$hidden_tag" ]] ||
            fail "aurgen local changed the --$hide_flag flag on $hidden"
    done
done

# A clean filter that strips local annotations hides them from git diff while
# the entry stays an ordinary H one: generation refuses to replace the recipe.
# Byte-identical committed files beside the same filter still generate.
for hidden in PKGBUILD .SRCINFO; do
    filtered="$tmp/filtered$hidden"
    make_guard_repo "$filtered"
    git -C "$filtered" add -f aur/PKGBUILD aur/.SRCINFO aur/aurgen.install.yaml || exit 1
    git -C "$filtered" commit -q -m recipe || exit 1
    git -C "$filtered" config filter.strip-local.clean "sed '/^# local/d'" || exit 1
    mkdir -p -- "$filtered/.git/info" || exit 1
    printf 'PKGBUILD filter=strip-local\n.SRCINFO filter=strip-local\n' >| "$filtered/.git/info/attributes" || exit 1
    cp -- "$filtered/aur/$hidden" "$tmp/filtered.want" || exit 1
    printf '# local annotation\n' >> "$tmp/filtered.want" || exit 1
    cp -- "$tmp/filtered.want" "$filtered/aur/$hidden" || exit 1
    [[ "$(git -C "$filtered" ls-files -v -- "aur/$hidden")" == "H aur/$hidden" ]] ||
        fail "the filtered $hidden is not an ordinary H entry"
    git -C "$filtered" diff --quiet HEAD -- "aur/$hidden" ||
        fail "the clean filter did not hide the $hidden annotation from git diff"
    if (cd "$filtered" && "$ROOT/bin/aurgen" -n local) >|"$tmp/git.out" 2>|"$tmp/git.err"; then
        fail "aurgen local overwrote a $hidden whose annotation a clean filter hides from Git"
    fi
    grep -Fq "config import" "$tmp/git.err" || fail "the clean-filter refusal did not name config import"
    cmp -s "$tmp/filtered.want" "$filtered/aur/$hidden" ||
        fail "the clean-filter refusal changed the annotated $hidden" "$filtered/aur/$hidden"
    [[ ! -e "$filtered/aur/PKGBUILD.0" ]] || fail "the clean-filter refusal wrote aur/PKGBUILD.0"
done
git -C "$filtered" show "HEAD:aur/$hidden" >| "$filtered/aur/$hidden" || exit 1
(cd "$filtered" && "$ROOT/bin/aurgen" -n local) >|"$tmp/git.out" 2>|"$tmp/git.err" ||
    fail "aurgen local refused a byte-identical recipe beside a clean filter"
[[ -f "$filtered/aur/PKGBUILD.0" ]] || fail "aurgen local did not generate beside a filtered, unchanged recipe"

if (( sandbox )); then
    # aur-init takes its clone name from the first-run import (linux-tmpcleaner),
    # not from the repository name (tmpcleaner), in the preview as in the real run.
    # XDG_DATA_HOME lies outside $HOME/.local/share, so a preview that ignores the
    # staged import's aur_repo_dir names a clone directory the real run never uses.
    make_aurinit_repo() {
        mkdir -p "$1" || exit 1
        cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$1/" || exit 1
        rm -f "$1/aur/aurgen.install.yaml" "$1/aur/.SRCINFO" || exit 1
        cp "$ROOT/tests/fixtures/tmpcleaner/hand/PKGBUILD" "$1/aur/PKGBUILD" || exit 1
        cp "$ROOT/tests/fixtures/tmpcleaner/hand/tmpcleaner.install" "$1/aur/" || exit 1
        git -C "$1" init -q -b master || exit 1
        git -C "$1" config user.email "t@example.com" || exit 1
        git -C "$1" config user.name "t" || exit 1
        git -C "$1" config commit.gpgsign false || exit 1
        git -C "$1" remote add origin "https://github.com/eserlxl/tmpCleaner.git" || exit 1
        git -C "$1" add -A || exit 1
        git -C "$1" commit -q -m init || exit 1
    }
    aurinit="$tmp/aurinit"
    make_aurinit_repo "$aurinit"
    imported_clone="$HOME/.local/share/aurgen/aur/linux-tmpcleaner"

    # A clone records its URL and creates an empty repository; ssh never reaches the AUR.
    clone_bin="$tmp/clone-bin"
    mkdir -p "$clone_bin" || exit 1
    REAL_GIT="$(command -v git)" || exit 1
    export REAL_GIT GIT_CLONE_LOG="$tmp/clone-url"
    printf '%s\n' '#!/bin/bash' \
        'if [[ "${1:-}" == clone ]]; then' \
        '    printf "%s\n" "${@: -2:1}" >> "$GIT_CLONE_LOG"' \
        '    exec "$REAL_GIT" init -q "${@: -1}"' \
        'fi' \
        'exec "$REAL_GIT" "$@"' > "$clone_bin/git" || exit 1
    printf '%s\n' '#!/bin/bash' 'echo "ssh: connect to host aur.archlinux.org: Network is unreachable" >&2' 'exit 255' \
        > "$clone_bin/ssh" || exit 1
    chmod +x "$clone_bin/git" "$clone_bin/ssh" || exit 1

    (cd "$aurinit" && PATH="$clone_bin:$PATH" "$ROOT/bin/aurgen" -n --dry-run aur-init) >|"$tmp/git.out" 2>|"$tmp/git.err" ||
        fail "aurgen --dry-run aur-init failed on an unimported hand-written PKGBUILD"
    grep -Fq "would clone https://aur.archlinux.org/linux-tmpcleaner.git into $imported_clone" "$tmp/git.out" ||
        fail "the aur-init preview did not name the imported package's clone"
    ! grep -Fq "AUR configuration file not found" "$tmp/git.out" "$tmp/git.err" ||
        fail "the aur-init preview did not read the staged import's AUR settings"
    [[ ! -e "$GIT_CLONE_LOG" ]] || fail "the aur-init preview cloned"
    [[ ! -e "$aurinit/aur/aurgen.install.yaml" ]] || fail "the aur-init preview wrote aur/aurgen.install.yaml"
    [[ -f "$aurinit/aur/dry-run/aurgen.install.yaml" ]] || fail "the aur-init preview did not stage the import in aur/dry-run"

    (cd "$aurinit" && PATH="$clone_bin:$PATH" "$ROOT/bin/aurgen" -n aur-init) >|"$tmp/git.out" 2>|"$tmp/git.err" ||
        fail "aurgen aur-init failed on an unimported hand-written PKGBUILD"
    [[ "$(<"$GIT_CLONE_LOG")" == "https://aur.archlinux.org/linux-tmpcleaner.git" ]] ||
        fail "aur-init did not clone the imported package's repository" "$GIT_CLONE_LOG"
    # The imported config names aur_repo_dir: ~/.local/share/aurgen/aur.
    [[ -d "$imported_clone" ]] || fail "aur-init left no linux-tmpcleaner clone"
    [[ -f "$aurinit/aur/aurgen.install.yaml" ]] || fail "aur-init did not write aur/aurgen.install.yaml"

    # aur-push previews the clone the real run's import names, under its aur_repo_dir.
    aurpush="$tmp/aurpush"
    make_aurinit_repo "$aurpush"
    (cd "$aurpush" && PATH="$clone_bin:$PATH" "$ROOT/bin/aurgen" -n --dry-run aur-push) >|"$tmp/git.out" 2>|"$tmp/git.err" ||
        fail "aurgen --dry-run aur-push failed on an unimported hand-written PKGBUILD"
    grep -Fq "[aur-push] Nothing to push" "$tmp/git.out" ||
        fail "the aur-push preview did not inspect the imported package's clone"
    [[ ! -e "$aurpush/aur/aurgen.install.yaml" ]] || fail "the aur-push preview wrote aur/aurgen.install.yaml"
    [[ -f "$aurpush/aur/dry-run/aurgen.install.yaml" ]] || fail "the aur-push preview did not stage the import in aur/dry-run"

    # aur-deploy previews read the settings the real run's import would write.
    aurdeploy="$tmp/aurdeploy"
    make_aurinit_repo "$aurdeploy"
    (cd "$aurdeploy" && PATH="$clone_bin:$PATH" "$ROOT/bin/aurgen" -n --dry-run aur-deploy) >|"$tmp/git.out" 2>|"$tmp/git.err"
    [[ ! -e "$aurdeploy/aur/aurgen.install.yaml" ]] || fail "the aur-deploy preview wrote aur/aurgen.install.yaml"
    [[ -f "$aurdeploy/aur/dry-run/aurgen.install.yaml" ]] || fail "the aur-deploy preview did not stage the import in aur/dry-run"
fi

# A package:-only config has no copy rules. A preview that reads the staged
# config must generate the package() the real run generates from the written
# one, without the eight default copy rules or their copy_tree() helper.
# Usage: make_cmake_repo <dir>
make_cmake_repo() {
    mkdir -p "$1/aur" || exit 1
    printf '%s\n' 'cmake_minimum_required(VERSION 3.10)' 'project(tmpcleaner C)' \
        'add_executable(tmpcleaner main.c)' 'install(TARGETS tmpcleaner DESTINATION bin)' > "$1/CMakeLists.txt" || exit 1
    printf '%s\n' 'int main(void) { return 0; }' > "$1/main.c" || exit 1
    git -C "$1" init -q -b master || exit 1
    git -C "$1" config user.email "t@example.com" || exit 1
    git -C "$1" config user.name "t" || exit 1
    git -C "$1" config commit.gpgsign false || exit 1
    git -C "$1" remote add origin "https://github.com/eserlxl/tmpCleaner.git" || exit 1
    git -C "$1" add -A || exit 1
    git -C "$1" commit -q -m init || exit 1
}
package_fn() { sed -n '/^package() {$/,/^}$/p' "$1"; }
# Usage: expect_cmake_previews <dir> <pkgname> <copy rules: 0|1> <setup command...>
# Runs the setup before each preview, then checks both previews against the
# package() in <dir>/aur/PKGBUILD.0 that a later real run must write. With
# copy rules 0 the staged config has none, so no copy_tree() may appear.
expect_cmake_previews() {
    local dir="$1" name="$2" copy_rules="$3" mode
    shift 3
    for mode in git aur; do
        "$@" || exit 1
        (cd "$dir" && "$ROOT/bin/aurgen" -n --dry-run "$mode") >|"$tmp/git.out" 2>|"$tmp/git.err" ||
            fail "aurgen --dry-run $mode failed on a CMake project"
        [[ ! -e "$dir/aur/aurgen.install.yaml" ]] || fail "the $mode preview wrote aur/aurgen.install.yaml"
        grep -qx "pkgname=$name" "$dir/aur/dry-run/PKGBUILD.0" ||
            fail "the $mode preview did not read the staged config" "$dir/aur/dry-run/PKGBUILD.0"
        if (( ! copy_rules )) && grep -Fq copy_tree "$dir/aur/dry-run/PKGBUILD.0"; then
            fail "the $mode preview restored the default copy rules for a package:-only config" "$dir/aur/dry-run/PKGBUILD.0"
        fi
        package_fn "$dir/aur/dry-run/PKGBUILD.0" >| "$tmp/cmake-$mode.package" || exit 1
        [[ -s "$tmp/cmake-$mode.package" ]] || fail "the $mode preview has no package()" "$dir/aur/dry-run/PKGBUILD.0"
    done
}
# Usage: expect_cmake_real_run <dir> <copy rules: 0|1>
expect_cmake_real_run() {
    local dir="$1" copy_rules="$2" mode
    (cd "$dir" && "$ROOT/bin/aurgen" -n git) >|"$tmp/git.out" 2>|"$tmp/git.err" ||
        fail "aurgen git failed on a CMake project"
    [[ -f "$dir/aur/aurgen.install.yaml" ]] || fail "aurgen git left no aur/aurgen.install.yaml"
    if (( ! copy_rules )) && grep -Fq copy_tree "$dir/aur/PKGBUILD.0"; then
        fail "the real run generated copy rules for a package:-only config" "$dir/aur/PKGBUILD.0"
    fi
    package_fn "$dir/aur/PKGBUILD.0" >| "$tmp/cmake-real.package" || exit 1
    for mode in git aur; do
        cmp -s "$tmp/cmake-real.package" "$tmp/cmake-$mode.package" ||
            fail "the $mode preview's package() differs from the real run's" "$tmp/cmake-$mode.package"
    done
}

# A package:-only config a maintainer left in aur/dry-run carries no import
# tag, so the preview adopts it; the real run reads the same file from aur/.
cmkprev="$tmp/cmake-preview"
make_cmake_repo "$cmkprev"
printf '%s\n' 'package:' '  name: cmake-preview' >| "$tmp/cmake-preview.yaml" || exit 1
stage_cmake_preview() {
    rm -rf -- "$cmkprev/aur/dry-run" && mkdir -p "$cmkprev/aur/dry-run" &&
        cp "$tmp/cmake-preview.yaml" "$cmkprev/aur/dry-run/aurgen.install.yaml"
}
expect_cmake_previews "$cmkprev" cmake-preview 0 stage_cmake_preview
rm -rf -- "$cmkprev/aur/dry-run" || exit 1
cp "$tmp/cmake-preview.yaml" "$cmkprev/aur/aurgen.install.yaml" || exit 1
expect_cmake_real_run "$cmkprev" 0

if (( sandbox )); then
    # The first-run import of an unimported hand-written recipe appends its
    # package: section to the default template, eight copy rules included.
    # The preview stages that config under aur/dry-run and must still match
    # the package() of the real run, which writes it to aur/.
    # The recipe's check() is dropped: its make test would fail the aur
    # preview, since this CMake repo has no Makefile.
    cmkhand="$tmp/cmake-hand"
    mkdir -p "$cmkhand/aur" || exit 1
    sed '/^check() {$/,/^}$/d' "$ROOT/tests/fixtures/tmpcleaner/hand/PKGBUILD" >| "$cmkhand/aur/PKGBUILD" || exit 1
    ! grep -q 'make test' "$cmkhand/aur/PKGBUILD" || fail "the CMake recipe still runs make test" "$cmkhand/aur/PKGBUILD"
    cp "$ROOT/tests/fixtures/tmpcleaner/hand/tmpcleaner.install" "$cmkhand/aur/" || exit 1
    make_cmake_repo "$cmkhand"
    clear_cmake_hand_preview() { rm -rf -- "$cmkhand/aur/dry-run"; }
    expect_cmake_previews "$cmkhand" linux-tmpcleaner 1 clear_cmake_hand_preview
    expect_cmake_real_run "$cmkhand" 1
fi
