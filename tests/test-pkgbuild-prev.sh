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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-pkgbuild-prev.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home"
export XDG_CONFIG_HOME="$tmp/config"
export XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
export GNUPGHOME="$tmp/gnupg"
export AURGEN_LOG="$tmp/aurgen.log"
export AURGEN_ERROR_LOG="$tmp/aurgen-error.log"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
mkdir -m 700 "$GNUPGHOME"

stub="$tmp/bin"
mkdir -p "$stub"
printf '#!/bin/bash\nexit 1\n' > "$stub/gh"
chmod +x "$stub/gh"
export PATH="$stub:$PATH"

unset RELEASE AURGEN_LIB_DIR

export PROJECT_ROOT="$tmp"
export LIB_INSTALL_DIR="$ROOT/lib"
export AUR_DIR="$PROJECT_ROOT/aur"
export TEST_DIR="$tmp/test"
export GOLDEN_DIR="$tmp/golden"
export PKGNAME=example
export AURGEN_MODE=test
export DEBUG_LEVEL=0
export color_enabled=0
export GREEN=""
export RESET=""
mkdir -p "$AUR_DIR" "$TEST_DIR" "$GOLDEN_DIR"

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/modes/clean.sh
source "$ROOT/lib/modes/clean.sh"

printf 'old pkgbuild\n' > "$AUR_DIR/PKGBUILD"
printf 'stale prev\n' > "$AUR_DIR/PKGBUILD.prev"
printf 'old srcinfo\n' > "$AUR_DIR/.SRCINFO"

# Direct callers of clean must validate both roots even without running aurgen_init.
ln -s . "$AUR_DIR/dry-run"
mkdir "$tmp/aur-backup"
printf 'external recipe\n' > "$tmp/aur-backup/PKGBUILD"
for out in "$AUR_DIR/dry-run/." "$tmp/aur-backup"; do
    if (OUT_DIR="$out" cleanup) >/dev/null 2>&1; then
        echo "cleanup accepted unsafe output directory $out"
        exit 1
    fi
done
if (mode_clean) >/dev/null 2>&1; then
    echo "mode_clean accepted a scratch directory linked to the published directory"
    exit 1
fi
if [[ -e "$AUR_DIR/.aurgen.lock" ]] || ! cmp -s "$AUR_DIR/PKGBUILD" <(printf 'old pkgbuild\n') ||
    ! cmp -s "$AUR_DIR/PKGBUILD.prev" <(printf 'stale prev\n') || ! cmp -s "$AUR_DIR/.SRCINFO" <(printf 'old srcinfo\n'); then
    echo "clean locked or modified the published directory before rejecting the linked scratch directory"
    exit 1
fi
if ! cmp -s "$tmp/aur-backup/PKGBUILD" <(printf 'external recipe\n'); then
    echo "cleanup changed a recipe outside the published directory"
    exit 1
fi
rm -- "$AUR_DIR/dry-run"

cleanup

if [[ -f "$AUR_DIR/PKGBUILD" ]]; then
    echo "cleanup left PKGBUILD in place"
    exit 1
fi
if [[ ! -f "$AUR_DIR/PKGBUILD.prev" ]]; then
    echo "cleanup did not write PKGBUILD.prev"
    exit 1
fi
if ! cmp -s "$AUR_DIR/PKGBUILD.prev" <(printf 'old pkgbuild\n'); then
    echo "PKGBUILD.prev does not hold the replaced PKGBUILD"
    exit 1
fi
if [[ -f "$AUR_DIR/.SRCINFO" ]]; then
    echo "cleanup left .SRCINFO in place"
    exit 1
fi
if ! cmp -s "$AUR_DIR/.SRCINFO.prev" <(printf 'old srcinfo\n'); then
    echo ".SRCINFO.prev does not hold the replaced .SRCINFO"
    exit 1
fi

printf 'second pkgbuild\n' > "$AUR_DIR/PKGBUILD"
export AURGEN_KEEP_PREV=1
cleanup
unset AURGEN_KEEP_PREV

if [[ -f "$AUR_DIR/PKGBUILD" ]]; then
    echo "keep-prev cleanup left PKGBUILD in place"
    exit 1
fi
if ! cmp -s "$AUR_DIR/PKGBUILD.prev" <(printf 'old pkgbuild\n'); then
    echo "AURGEN_KEEP_PREV=1 changed PKGBUILD.prev"
    exit 1
fi

# Snapshot rotation must replace symlinks, hard links, and dangling symlinks via fresh siblings.
for link_kind in symlink hardlink; do
    ext_pkg="$tmp/ext-clean-pkg-$link_kind"
    ext_src="$tmp/ext-clean-src-$link_kind"
    printf 'external pkg target %s\n' "$link_kind" >| "$ext_pkg"
    printf 'external src target %s\n' "$link_kind" >| "$ext_src"
    printf 'rotated pkgbuild %s\n' "$link_kind" >| "$AUR_DIR/PKGBUILD"
    printf 'rotated srcinfo %s\n' "$link_kind" >| "$AUR_DIR/.SRCINFO"
    rm -f -- "$AUR_DIR/PKGBUILD.prev" "$AUR_DIR/.SRCINFO.prev"
    if [[ "$link_kind" == symlink ]]; then
        ln -s -- "$ext_pkg" "$AUR_DIR/PKGBUILD.prev"
        ln -s -- "$ext_src" "$AUR_DIR/.SRCINFO.prev"
    else
        ln -- "$ext_pkg" "$AUR_DIR/PKGBUILD.prev"
        ln -- "$ext_src" "$AUR_DIR/.SRCINFO.prev"
    fi
    cleanup || { echo "cleanup failed on $link_kind snapshots"; exit 1; }
    if ! cmp -s "$ext_pkg" <(printf 'external pkg target %s\n' "$link_kind") ||
        ! cmp -s "$ext_src" <(printf 'external src target %s\n' "$link_kind"); then
        echo "cleanup wrote through $link_kind snapshot target"
        exit 1
    fi
    if [[ -e "$AUR_DIR/PKGBUILD" || -e "$AUR_DIR/.SRCINFO" ]]; then
        echo "cleanup left originals behind after $link_kind rotation"
        exit 1
    fi
    if [[ -L "$AUR_DIR/PKGBUILD.prev" || -L "$AUR_DIR/.SRCINFO.prev" ]] ||
        [[ "$(stat -c %h "$AUR_DIR/PKGBUILD.prev")" != 1 || "$(stat -c %h "$AUR_DIR/.SRCINFO.prev")" != 1 ]] ||
        ! cmp -s "$AUR_DIR/PKGBUILD.prev" <(printf 'rotated pkgbuild %s\n' "$link_kind") ||
        ! cmp -s "$AUR_DIR/.SRCINFO.prev" <(printf 'rotated srcinfo %s\n' "$link_kind"); then
        echo "cleanup did not replace $link_kind snapshots with detached copies"
        exit 1
    fi
    if compgen -G "$AUR_DIR/.PKGBUILD.prev.*" >/dev/null || compgen -G "$AUR_DIR/.SRCINFO.prev.*" >/dev/null; then
        echo "cleanup left temporary snapshot sibling behind"
        exit 1
    fi
done

printf 'dangling pkgbuild\n' >| "$AUR_DIR/PKGBUILD"
printf 'dangling srcinfo\n' >| "$AUR_DIR/.SRCINFO"
rm -f -- "$AUR_DIR/PKGBUILD.prev" "$AUR_DIR/.SRCINFO.prev"
ln -s -- "$tmp/dangling-pkg-target" "$AUR_DIR/PKGBUILD.prev"
ln -s -- "$tmp/dangling-src-target" "$AUR_DIR/.SRCINFO.prev"
cleanup || { echo "cleanup failed on dangling snapshot symlinks"; exit 1; }
if [[ -e "$tmp/dangling-pkg-target" || -e "$tmp/dangling-src-target" ]]; then
    echo "cleanup created targets through dangling snapshot symlinks"
    exit 1
fi
if [[ -L "$AUR_DIR/PKGBUILD.prev" || -L "$AUR_DIR/.SRCINFO.prev" ]] ||
    ! cmp -s "$AUR_DIR/PKGBUILD.prev" <(printf 'dangling pkgbuild\n') ||
    ! cmp -s "$AUR_DIR/.SRCINFO.prev" <(printf 'dangling srcinfo\n'); then
    echo "cleanup did not replace dangling snapshot symlinks with regular files"
    exit 1
fi

# Rotation must stop before removing originals if saving either snapshot fails.
for blocked_prev in PKGBUILD.prev .SRCINFO.prev; do
    rm -rf -- "$AUR_DIR/PKGBUILD" "$AUR_DIR/.SRCINFO" "$AUR_DIR/PKGBUILD.prev" "$AUR_DIR/.SRCINFO.prev"
    printf 'keep pkgbuild\n' >| "$AUR_DIR/PKGBUILD"
    printf 'keep srcinfo\n' >| "$AUR_DIR/.SRCINFO"
    mkdir -- "$AUR_DIR/$blocked_prev"
    if ( cleanup ) >/dev/null 2>&1; then
        echo "cleanup succeeded when $blocked_prev could not be replaced"
        exit 1
    fi
    if ! cmp -s "$AUR_DIR/PKGBUILD" <(printf 'keep pkgbuild\n') ||
        ! cmp -s "$AUR_DIR/.SRCINFO" <(printf 'keep srcinfo\n'); then
        echo "cleanup removed originals after $blocked_prev snapshot failure"
        exit 1
    fi
    if [[ -e "$AUR_DIR/$blocked_prev/PKGBUILD" || -e "$AUR_DIR/$blocked_prev/.SRCINFO" ]]; then
        echo "cleanup copied into directory $blocked_prev instead of failing"
        exit 1
    fi
    if compgen -G "$AUR_DIR/.PKGBUILD.prev.*" >/dev/null || compgen -G "$AUR_DIR/.SRCINFO.prev.*" >/dev/null; then
        echo "cleanup left temporary sibling after $blocked_prev failure"
        exit 1
    fi
done
rm -rf -- "$AUR_DIR/PKGBUILD" "$AUR_DIR/.SRCINFO" "$AUR_DIR/PKGBUILD.prev" "$AUR_DIR/.SRCINFO.prev"

# mode_clean and bin/aurgen call cleanup inside an '|| exit 1' list, where errexit is off:
# every removal that fails must still fail cleanup, so packaging and clean stop there.
for blocked in PKGBUILD PKGBUILD.git .SRCINFO example-1.0-1-any.pkg.tar.zst \
    dry-run:a-stale.install; do
    blocked_out="$AUR_DIR"
    case "$blocked" in
        dry-run:*) blocked_out="$AUR_DIR/dry-run" ;;
    esac
    blocked_name="${blocked#*:}"
    mkdir -p -- "$blocked_out/$blocked_name"
    # A later scriptlet that does go must not hide the earlier failure.
    [[ "$blocked" != dry-run:* ]] || : >| "$blocked_out/z.install"
    blocked_status=0
    ( set -e; OUT_DIR="$blocked_out" cleanup || exit 1 ) >/dev/null 2>&1 || blocked_status=$?
    if (( blocked_status == 0 )); then
        echo "cleanup succeeded when $blocked_out/$blocked_name could not be removed ($blocked)"
        exit 1
    fi
    rm -rf -- "${blocked_out:?}/$blocked_name" "$blocked_out/z.install"
done
rmdir -- "$AUR_DIR/dry-run"
rm -f -- "$AUR_DIR/PKGBUILD.prev" "$AUR_DIR/.SRCINFO.prev"

# cleanup settles which release files go before it touches anything: with a candidate
# tarball and an invalid or unreadable aur_integration.extra_files it refuses and leaves
# the recipe, its .prev snapshots and legacy test reports as they were, also under
# AURGEN_KEEP_PREV=1 and in the dry-run directory, where no recovery directory backs them up.
guarded_names=(PKGBUILD PKGBUILD.git .SRCINFO PKGBUILD.prev .SRCINFO.prev)
mkdir -p -- "$AUR_DIR/dry-run"
for bad_kind in invalid unreadable; do
    # root reads a mode-000 file, so the unreadable case cannot fail there.
    [[ "$bad_kind" == unreadable && "$(id -u)" == 0 ]] && continue
    for bad_case in direct keep-prev dry-run; do
        bad_out="$AUR_DIR"
        [[ "$bad_case" == dry-run ]] && bad_out="$AUR_DIR/dry-run"
        if [[ "$bad_kind" == invalid ]]; then
            printf 'aur_integration:\n  extra_files: [../escape.tar.gz]\n' >| "$AUR_DIR/aurgen.install.yaml"
        else
            printf 'aur_integration:\n  extra_files: [notes.txt]\n' >| "$AUR_DIR/aurgen.install.yaml"
            chmod 000 "$AUR_DIR/aurgen.install.yaml"
        fi
        for name in "${guarded_names[@]}"; do
            printf 'guarded %s\n' "$name" >| "$bad_out/$name"
        done
        printf 'earlier tarball\n' >| "$bad_out/example-0.0.1.tar.gz"
        printf 'legacy report\n' >| "$TEST_DIR/test-aur-1.log"
        if (
            # bin/aurgen loads the YAML helpers that parsing aur_integration relies on.
            # shellcheck source=../lib/config.sh
            . "$ROOT/lib/config.sh" || exit 0
            [[ "$bad_case" != keep-prev ]] || export AURGEN_KEEP_PREV=1
            [[ "$bad_case" != dry-run ]] || export OUT_DIR="$bad_out"
            cleanup
        ) >"$tmp/bad-cleanup.out" 2>&1 ||
            ! grep -Fq 'Could not read aur_integration.extra_files' "$tmp/bad-cleanup.out"; then
            echo "cleanup ($bad_case) did not refuse $bad_kind aur_integration.extra_files"
            cat "$tmp/bad-cleanup.out"
            exit 1
        fi
        chmod 644 "$AUR_DIR/aurgen.install.yaml"
        for name in "${guarded_names[@]}"; do
            if [[ -L "$bad_out/$name" ]] || ! cmp -s "$bad_out/$name" <(printf 'guarded %s\n' "$name"); then
                echo "cleanup ($bad_case) changed $bad_out/$name before refusing $bad_kind aur_integration.extra_files"
                cat "$tmp/bad-cleanup.out"
                exit 1
            fi
        done
        if ! cmp -s "$bad_out/example-0.0.1.tar.gz" <(printf 'earlier tarball\n') ||
            ! cmp -s "$TEST_DIR/test-aur-1.log" <(printf 'legacy report\n'); then
            echo "cleanup ($bad_case) removed a release file or legacy report before refusing $bad_kind aur_integration.extra_files"
            exit 1
        fi
        rm -f -- "${guarded_names[@]/#/$bad_out/}" "$bad_out/example-0.0.1.tar.gz"
    done
done
rm -f -- "$AUR_DIR/aurgen.install.yaml" "$TEST_DIR/test-aur-1.log"
rmdir -- "$AUR_DIR/dry-run"

mkdir -p "$AUR_DIR/dry-run"
printf 'source scriptlet\n' >| "$AUR_DIR/x.install"
printf 'stale scriptlet\n' >| "$AUR_DIR/dry-run/x.install"
OUT_DIR="$AUR_DIR/dry-run" cleanup
if [[ -e "$AUR_DIR/dry-run/x.install" ]]; then
    echo "cleanup left the dry-run scriptlet behind"
    exit 1
fi
if ! cmp -s "$AUR_DIR/x.install" <(printf 'source scriptlet\n'); then
    echo "cleanup changed the source scriptlet"
    exit 1
fi
printf 'template pkgbuild0\n' > "$AUR_DIR/PKGBUILD.0"
printf 'template yaml\n' > "$AUR_DIR/aurgen.install.yaml"
printf 'stale scriptlet\n' >| "$AUR_DIR/dry-run/x.install"
printf 'dry pkgbuild\n' > "$AUR_DIR/dry-run/PKGBUILD"
printf 'dry srcinfo\n' > "$AUR_DIR/dry-run/.SRCINFO"
printf 'dry pkgbuild0\n' > "$AUR_DIR/dry-run/PKGBUILD.0"
printf 'dry pkgbuild0 bak\n' > "$AUR_DIR/dry-run/PKGBUILD.0.bak"
printf 'dry stamp\n' > "$AUR_DIR/dry-run/.PKGBUILD.0.stamp"
printf 'dry header\n' > "$AUR_DIR/dry-run/PKGBUILD.HEADER"
printf 'dry yaml\n' > "$AUR_DIR/dry-run/aurgen.install.yaml"
printf 'dry example\n' > "$AUR_DIR/dry-run/aurgen.install.yaml.example"
: > "$AUR_DIR/dry-run/example-1.0.0.tar.gz"
: > "$AUR_DIR/dry-run/example-1.0.0.tar.gz.sig"
# An idle dry-run lock goes with the rest, so aur/dry-run disappears.
: > "$AUR_DIR/dry-run/.aurgen.lock"
# Exercise the ownership records through the normal makepkg build path.
build_dirs() (
    local -x OUT_DIR="$1" PKGVER="$2"
    shift 2
    local -a sources=("$@")
    cd "$OUT_DIR" || exit 1
    makepkg() {
        case "$1" in
            -sf) mkdir -p -- "${sources[@]}" && : >| build.pkg.tar.zst ;;
            --packagelist) printf '%s\n' "$PWD/build.pkg.tar.zst" ;;
            *) return 1 ;;
        esac
    }
    namcap() { :; }
    dry_run=0 build_only=1 AURGEN_CHROOT_DIR='' AURGEN_MAKEPKG_FLAGS='' install_pkg local >/dev/null
)
kept_dirs=("$AUR_DIR/example-notes/example-1.0" "$AUR_DIR/example-1.0-notes"
    "$AUR_DIR/.aurgen-recovery.saved/example-1.0" "$AUR_DIR/example-2026.notes")
mkdir -p -- "${kept_dirs[@]}" || exit 1
printf 'project notes\n' > "$AUR_DIR/example-2026.notes/notes"
build_dirs "$AUR_DIR" 2026.notes example-2026.notes src/example-2026.notes || exit 1
build_dirs "$AUR_DIR" 1.0 example-1.0/sub/example-1.0 src/example-1.0/vendor || exit 1
build_dirs "$AUR_DIR" 1.1rc2 example-1.1rc2 src/example-1.1rc2 || exit 1
build_dirs "$AUR_DIR" 2.0 example-2.0/.aurgen-recovery.saved || exit 1
PKGNAME=example-addon build_dirs "$AUR_DIR" 1.0 example-addon-1.0 || exit 1
build_dirs "$AUR_DIR/dry-run" 1.0 example-1.0 || exit 1
mv -- "$AUR_DIR/example-1.1rc2" "$tmp/old-build" || exit 1
mkdir -- "$AUR_DIR/example-1.1rc2" || exit 1
kept_dirs+=("$AUR_DIR/example-1.1rc2" "$AUR_DIR/example-2.0/.aurgen-recovery.saved" "$AUR_DIR/example-addon-1.0")

bare="$AUR_DIR/src/example-1.0/vendor/local mirror"
git init -q --bare "$bare" || exit 1
blob=$(git -C "$bare" hash-object -w --stdin <<< 'retained object') || exit 1
git -C "$bare" update-ref refs/tags/saved "$blob" || exit 1
mkdir -p "$AUR_DIR/lint/sub" || exit 1
printf 'report\n' > "$AUR_DIR/lint/sub/tool.shellcheck.txt"
printf 'project notes\n' > "$AUR_DIR/lint/notes"

# bin/aurgen runs modes under errexit.
# errexit is ignored inside an if condition, so take the status first.
( set -e; mode_clean ) >/dev/null
clean_status=$?
if (( clean_status != 0 )); then
    echo "mode_clean failed under errexit"
    exit 1
fi
if [[ -e "$AUR_DIR/example-1.0" || -e "$AUR_DIR/src/example-1.1rc2" || -e "$AUR_DIR/src/example-2026.notes" ]]; then
    echo "mode_clean left a build directory behind"
    exit 1
fi
for dir in "${kept_dirs[@]}"; do
    [[ -d "$dir" ]] || { echo "mode_clean removed $dir"; exit 1; }
done
if ! cmp -s "$AUR_DIR/example-2026.notes/notes" <(printf 'project notes\n') ||
    [[ "$(git -C "$bare" rev-parse --verify refs/tags/saved)" != "$blob" ]] ||
    ! git -C "$bare" cat-file -e "$blob"; then
    echo "mode_clean damaged project notes or the nested bare repository"
    exit 1
fi
if [[ -e "$AUR_DIR/lint/sub" ]] || ! cmp -s "$AUR_DIR/lint/notes" <(printf 'project notes\n'); then
    echo "mode_clean failed to remove only the generated lint reports"
    exit 1
fi

if [[ -e "$AUR_DIR/dry-run" ]]; then
    echo "mode_clean left the dry-run output behind"
    exit 1
fi
if ! cmp -s "$AUR_DIR/x.install" <(printf 'source scriptlet\n'); then
    echo "mode_clean changed the source scriptlet"
    exit 1
fi

# A dry-run lock some run still holds must stay, or the next dry run flocks a new inode.
mkdir -p "$AUR_DIR/dry-run"
: > "$AUR_DIR/dry-run/.aurgen.lock"
: > "$AUR_DIR/dry-run/PKGBUILD"
: > "$AUR_DIR/PKGBUILD"
# Hold the lock on this shell's own open file: mode_clean's flock -n opens the file
# again and must fail, exactly as with a running dry run, and nothing is left running.
exec {held_fd}>>"$AUR_DIR/dry-run/.aurgen.lock"
flock -n "$held_fd" || { echo "could not take the dry-run lock for the test"; exit 1; }
clean_rc=0
( set -e; mode_clean ) >| "$tmp/clean-held.out" 2>&1 || clean_rc=$?
kept=0
[[ -e "$AUR_DIR/dry-run/.aurgen.lock" ]] && kept=1
exec {held_fd}>&-
if (( clean_rc == 0 )); then
    echo "mode_clean succeeded while a dry run held its lock"
    cat "$tmp/clean-held.out"
    exit 1
fi
if (( ! kept )) || ! [[ -f "$AUR_DIR/dry-run/PKGBUILD" && -f "$AUR_DIR/PKGBUILD" ]] || ! grep -F -q 'A dry run holds' "$tmp/clean-held.out"; then
    echo "mode_clean unlinked a dry-run lock another run holds, or did not say it kept it"
    cat "$tmp/clean-held.out"
    exit 1
fi
if ! cmp -s "$AUR_DIR/PKGBUILD.0" <(printf 'template pkgbuild0\n') || ! cmp -s "$AUR_DIR/aurgen.install.yaml" <(printf 'template yaml\n'); then
    echo "mode_clean modified aur/ templates"
    exit 1
fi

if [[ -e "$AUR_DIR/PKGBUILD.prev" || -e "$AUR_DIR/.SRCINFO.prev" ]]; then
    echo "mode_clean left .prev files behind"
    exit 1
fi

# Older previews can leave an empty release directory without a build record.
preview="$AUR_DIR/dry-run"
mkdir -p "$preview/example-0.8" "$preview/example-0.9" "$preview/example-2026.notes" "$AUR_DIR/example-0.8" || exit 1
printf 'preview notes\n' > "$preview/example-0.9/notes"
build_dirs "$preview" 0.7 example-0.7 || exit 1
mv -- "$preview/example-0.7" "$tmp/old-preview" || exit 1
mkdir -- "$preview/example-0.7" || exit 1
(mode_clean) >/dev/null || exit 1
if [[ -e "$preview/example-0.8" ]]; then
    echo "mode_clean left the empty legacy preview behind"
    exit 1
fi
if [[ ! -d "$preview/example-0.7" || ! -d "$preview/example-2026.notes" || ! -d "$AUR_DIR/example-0.8" ]] ||
    ! cmp -s "$preview/example-0.9/notes" <(printf 'preview notes\n'); then
    echo "mode_clean removed unrelated directories or notes while pruning the preview"
    exit 1
fi

# Before any import, aur/PKGBUILD is a hand-written recipe: clean keeps it and its snapshots.
mv -- "$AUR_DIR/aurgen.install.yaml" "$tmp/template.yaml" || exit 1
mv -- "$AUR_DIR/PKGBUILD.0" "$tmp/template.pkgbuild0" || exit 1
printf 'hand pkgbuild\n' >| "$AUR_DIR/PKGBUILD"
printf 'hand srcinfo\n' >| "$AUR_DIR/.SRCINFO"
printf 'hand pkgbuild prev\n' >| "$AUR_DIR/PKGBUILD.prev"
printf 'hand srcinfo prev\n' >| "$AUR_DIR/.SRCINFO.prev"
: >| "$AUR_DIR/example-1.0.0.tar.gz"
: >| "$AUR_DIR/PKGBUILD.git"
mkdir -p "$AUR_DIR/dry-run" || exit 1
printf 'dry pkgbuild\n' >| "$AUR_DIR/dry-run/PKGBUILD"
( set -e; mode_clean ) >| "$tmp/clean-unimported.out" 2>&1 || { echo "mode_clean failed before any import"; cat "$tmp/clean-unimported.out"; exit 1; }
if ! cmp -s "$AUR_DIR/PKGBUILD" <(printf 'hand pkgbuild\n') || ! cmp -s "$AUR_DIR/.SRCINFO" <(printf 'hand srcinfo\n') ||
    ! cmp -s "$AUR_DIR/PKGBUILD.prev" <(printf 'hand pkgbuild prev\n') ||
    ! cmp -s "$AUR_DIR/.SRCINFO.prev" <(printf 'hand srcinfo prev\n'); then
    echo "mode_clean changed an unimported hand-written recipe or its snapshots"
    exit 1
fi
if ! grep -Fq "'aurgen config import'" "$tmp/clean-unimported.out"; then
    echo "mode_clean did not name aurgen config import for an unimported recipe"
    cat "$tmp/clean-unimported.out"
    exit 1
fi
if [[ -e "$AUR_DIR/example-1.0.0.tar.gz" || ! -e "$AUR_DIR/PKGBUILD.git" || -e "$AUR_DIR/dry-run/PKGBUILD" ]]; then
    echo "mode_clean kept generated output beside an unimported recipe"
    exit 1
fi

mv "$AUR_DIR/PKGBUILD" "$AUR_DIR/PKGBUILD.git"
ln -s PKGBUILD.git "$AUR_DIR/PKGBUILD"
mv "$AUR_DIR/.SRCINFO" "$AUR_DIR/example-1.0.tar.gz"
ln -s example-1.0.tar.gz "$AUR_DIR/metadata.pkg.tar.zst"
ln -s metadata.pkg.tar.zst "$AUR_DIR/.SRCINFO"
( set -e; mode_clean ) >| "$tmp/clean-links.out" 2>&1 || { cat "$tmp/clean-links.out"; exit 1; }
cmp -s "$AUR_DIR/PKGBUILD" <(printf 'hand pkgbuild\n') || { echo "clean broke the recipe link"; exit 1; }
cmp -s "$AUR_DIR/.SRCINFO" <(printf 'hand srcinfo\n') || { echo "clean broke the metadata chain"; exit 1; }
rm "$AUR_DIR/PKGBUILD" "$AUR_DIR/.SRCINFO" "$AUR_DIR/metadata.pkg.tar.zst"
mv "$AUR_DIR/PKGBUILD.git" "$AUR_DIR/PKGBUILD"
mv "$AUR_DIR/example-1.0.tar.gz" "$AUR_DIR/.SRCINFO"

# Generation with an alternate config (aurgen -c ci/aurgen.install.yaml aur)
# leaves aur/PKGBUILD.0 but no aur/aurgen.install.yaml: a bare clean still
# removes PKGBUILD, .SRCINFO and their snapshots as generated output.
mv -- "$tmp/template.pkgbuild0" "$AUR_DIR/PKGBUILD.0" || exit 1
( set -e; mode_clean ) >| "$tmp/clean-alt-config.out" 2>&1 || { echo "mode_clean failed after an alternate-config run"; cat "$tmp/clean-alt-config.out"; exit 1; }
for f in PKGBUILD .SRCINFO PKGBUILD.prev .SRCINFO.prev; do
    [[ ! -e "$AUR_DIR/$f" ]] || { echo "mode_clean left $f behind after an alternate-config run"; exit 1; }
done
if grep -Fq 'config import' "$tmp/clean-alt-config.out"; then
    echo "mode_clean named config import for aurgen's own alternate-config output"
    exit 1
fi
if ! cmp -s "$AUR_DIR/PKGBUILD.0" <(printf 'template pkgbuild0\n'); then
    echo "mode_clean changed PKGBUILD.0 after an alternate-config run"
    exit 1
fi

# A config without a package: section (aurgen config generate) or an alternate
# -c config has not imported an untracked hand-written recipe: clean keeps it.
mv -- "$AUR_DIR/PKGBUILD.0" "$tmp/template.pkgbuild0" || exit 1
mv -- "$tmp/template.yaml" "$AUR_DIR/aurgen.install.yaml" || exit 1
printf 'aur_integration:\n  auto_push: false\n' >| "$tmp/alt-config.yaml"
for config_kind in default alternate; do
    printf 'hand pkgbuild\n' >| "$AUR_DIR/PKGBUILD"
    printf 'hand srcinfo\n' >| "$AUR_DIR/.SRCINFO"
    printf 'hand pkgbuild prev\n' >| "$AUR_DIR/PKGBUILD.prev"
    printf 'hand srcinfo prev\n' >| "$AUR_DIR/.SRCINFO.prev"
    if [[ "$config_kind" == alternate ]]; then
        export AURGEN_CONFIG_FILE="$tmp/alt-config.yaml"
    fi
    ( set -e; mode_clean ) >| "$tmp/clean-unimported-$config_kind.out" 2>&1 ||
        { echo "mode_clean failed with a $config_kind config without package:"; cat "$tmp/clean-unimported-$config_kind.out"; exit 1; }
    unset AURGEN_CONFIG_FILE
    if ! cmp -s "$AUR_DIR/PKGBUILD" <(printf 'hand pkgbuild\n') || ! cmp -s "$AUR_DIR/.SRCINFO" <(printf 'hand srcinfo\n') ||
        ! cmp -s "$AUR_DIR/PKGBUILD.prev" <(printf 'hand pkgbuild prev\n') ||
        ! cmp -s "$AUR_DIR/.SRCINFO.prev" <(printf 'hand srcinfo prev\n'); then
        echo "mode_clean changed an untracked hand-written recipe beside a $config_kind config without package:"
        exit 1
    fi
    if ! grep -Fq "'aurgen config import'" "$tmp/clean-unimported-$config_kind.out"; then
        echo "mode_clean did not name aurgen config import beside a $config_kind config without package:"
        cat "$tmp/clean-unimported-$config_kind.out"
        exit 1
    fi
done

# Once the config has a package: section, the same files are generated output
# and go, also without PKGBUILD.0.
printf 'gen pkgbuild\n' >| "$AUR_DIR/PKGBUILD"
printf 'gen srcinfo\n' >| "$AUR_DIR/.SRCINFO"
printf 'gen pkgbuild prev\n' >| "$AUR_DIR/PKGBUILD.prev"
printf 'gen srcinfo prev\n' >| "$AUR_DIR/.SRCINFO.prev"
printf 'package:\n  name: example\n' >| "$AUR_DIR/aurgen.install.yaml"
( set -e; mode_clean ) >| "$tmp/clean-imported.out" 2>&1 || { echo "mode_clean failed with a config"; cat "$tmp/clean-imported.out"; exit 1; }
for f in PKGBUILD .SRCINFO PKGBUILD.prev .SRCINFO.prev; do
    [[ ! -e "$AUR_DIR/$f" ]] || { echo "mode_clean left $f behind with a config"; exit 1; }
done
for f in PKGBUILD .SRCINFO PKGBUILD.prev .SRCINFO.prev; do
    grep -qs '^gen ' "$AUR_DIR/${f#.}.saved"* || { echo "clean lost the original $f"; exit 1; }
done
if grep -Fq 'config import' "$tmp/clean-imported.out"; then
    echo "mode_clean named config import although a config exists"
    exit 1
fi
mv -- "$tmp/template.pkgbuild0" "$AUR_DIR/PKGBUILD.0" || exit 1

# PKGBUILD.0 and its stamp are git-ignored: a fresh clone of a project that
# tracks its generated recipe lacks them. Git can restore an unchanged tracked
# PKGBUILD, so clean deletes it as documented; a local edit makes it user data.
track_origin="$tmp/track-origin"
mkdir -p "$track_origin/aur" || exit 1
printf '# aurgen configuration\n' >| "$track_origin/aur/aurgen.install.yaml"
printf 'pkgname=track-demo\n' >| "$track_origin/aur/PKGBUILD"
printf 'pkgbase = track-demo\n' >| "$track_origin/aur/.SRCINFO"
git -C "$track_origin" init -q -b main || exit 1
git -C "$track_origin" add -A || exit 1
git -C "$track_origin" -c user.name=Tester -c user.email=test@example.com -c commit.gpgsign=false commit -q -m init || exit 1
track_clone="$tmp/track-clone"
git clone -q --local "$track_origin" "$track_clone" || exit 1
git -C "$track_clone" remote set-url origin "https://github.com/example/track-demo.git" || exit 1
(cd "$track_clone" && "$ROOT/bin/aurgen" clean </dev/null) >| "$tmp/clean-tracked.out" 2>&1 ||
    { echo "aurgen clean failed in a fresh clone"; cat "$tmp/clean-tracked.out"; exit 1; }
if [[ -e "$track_clone/aur/PKGBUILD" || -e "$track_clone/aur/.SRCINFO" ]] || grep -Fq 'config import' "$tmp/clean-tracked.out"; then
    echo "aurgen clean kept a tracked, unchanged generated recipe in a fresh clone"
    cat "$tmp/clean-tracked.out"
    exit 1
fi
printf 'pkgname=track-demo-edited\n' >| "$track_clone/aur/PKGBUILD"
(cd "$track_clone" && "$ROOT/bin/aurgen" clean </dev/null) >| "$tmp/clean-edited.out" 2>&1 ||
    { echo "aurgen clean failed on an edited tracked recipe"; cat "$tmp/clean-edited.out"; exit 1; }
if ! cmp -s "$track_clone/aur/PKGBUILD" <(printf 'pkgname=track-demo-edited\n') ||
    ! grep -Fq "'aurgen config import'" "$tmp/clean-edited.out"; then
    echo "aurgen clean deleted a tracked recipe whose edit Git cannot restore"
    cat "$tmp/clean-edited.out"
    exit 1
fi
# A tracked, unchanged PKGBUILD does not vouch for a locally edited .SRCINFO.
printf 'pkgname=track-demo\n' >| "$track_clone/aur/PKGBUILD"
printf 'pkgbase = track-demo-edited\n' >| "$track_clone/aur/.SRCINFO"
(cd "$track_clone" && "$ROOT/bin/aurgen" clean </dev/null) >| "$tmp/clean-edited-srcinfo.out" 2>&1 ||
    { echo "aurgen clean failed on an edited tracked .SRCINFO"; cat "$tmp/clean-edited-srcinfo.out"; exit 1; }
if ! cmp -s "$track_clone/aur/PKGBUILD" <(printf 'pkgname=track-demo\n') ||
    ! cmp -s "$track_clone/aur/.SRCINFO" <(printf 'pkgbase = track-demo-edited\n'); then
    echo "aurgen clean deleted a recipe whose edited .SRCINFO Git cannot restore"
    cat "$tmp/clean-edited-srcinfo.out"
    exit 1
fi
# assume-unchanged and skip-worktree hide a local edit from git diff: clean
# must keep the recipe and its snapshots, and leave the index flag alone.
for hide_flag in assume-unchanged skip-worktree; do
    for hidden in PKGBUILD .SRCINFO; do
        printf 'pkgname=track-demo\n' >| "$track_clone/aur/PKGBUILD"
        printf 'pkgbase = track-demo\n' >| "$track_clone/aur/.SRCINFO"
        printf 'pkgname=track-demo-prev\n' >| "$track_clone/aur/PKGBUILD.prev"
        printf 'pkgbase = track-demo-prev\n' >| "$track_clone/aur/.SRCINFO.prev"
        git -C "$track_clone" update-index "--$hide_flag" -- "aur/$hidden" || exit 1
        hidden_tag="$(git -C "$track_clone" ls-files -v -- "aur/$hidden")" || exit 1
        [[ "$hidden_tag" != "H aur/$hidden" ]] || { echo "update-index --$hide_flag set no flag on $hidden"; exit 1; }
        printf 'hidden edit\n' >| "$track_clone/aur/$hidden"
        git -C "$track_clone" diff --quiet HEAD -- "aur/$hidden" ||
            { echo "--$hide_flag did not hide the $hidden edit from git diff"; exit 1; }
        (cd "$track_clone" && "$ROOT/bin/aurgen" clean </dev/null) >| "$tmp/clean-hidden.out" 2>&1 ||
            { echo "aurgen clean failed on a $hide_flag $hidden"; cat "$tmp/clean-hidden.out"; exit 1; }
        if [[ "$hidden" == PKGBUILD ]]; then
            want_pkgbuild='hidden edit\n' want_srcinfo='pkgbase = track-demo\n'
        else
            want_pkgbuild='pkgname=track-demo\n' want_srcinfo='hidden edit\n'
        fi
        # shellcheck disable=SC2059 # the expected contents are printf formats
        if ! cmp -s "$track_clone/aur/PKGBUILD" <(printf "$want_pkgbuild") ||
            ! cmp -s "$track_clone/aur/.SRCINFO" <(printf "$want_srcinfo") ||
            ! cmp -s "$track_clone/aur/PKGBUILD.prev" <(printf 'pkgname=track-demo-prev\n') ||
            ! cmp -s "$track_clone/aur/.SRCINFO.prev" <(printf 'pkgbase = track-demo-prev\n') ||
            ! grep -Fq "'aurgen config import'" "$tmp/clean-hidden.out"; then
            echo "aurgen clean deleted a recipe whose $hidden edit --$hide_flag hides from Git"
            cat "$tmp/clean-hidden.out"
            exit 1
        fi
        [[ "$(git -C "$track_clone" ls-files -v -- "aur/$hidden")" == "$hidden_tag" ]] ||
            { echo "aurgen clean changed the --$hide_flag flag on $hidden"; exit 1; }
        git -C "$track_clone" update-index "--no-$hide_flag" -- "aur/$hidden" || exit 1
    done
done

# A clean filter that strips local annotations hides them from git diff while
# the entry stays an ordinary H one: clean must keep the recipe and its
# snapshots. Byte-identical committed files beside the same filter still go.
git -C "$track_clone" config filter.strip-local.clean "sed '/^# local/d'" || exit 1
mkdir -p -- "$track_clone/.git/info" || exit 1
printf 'PKGBUILD filter=strip-local\n.SRCINFO filter=strip-local\n' >| "$track_clone/.git/info/attributes" || exit 1
for hidden in PKGBUILD .SRCINFO; do
    printf 'pkgname=track-demo\n' >| "$track_clone/aur/PKGBUILD"
    printf 'pkgbase = track-demo\n' >| "$track_clone/aur/.SRCINFO"
    printf 'pkgname=track-demo-prev\n' >| "$track_clone/aur/PKGBUILD.prev"
    printf 'pkgbase = track-demo-prev\n' >| "$track_clone/aur/.SRCINFO.prev"
    printf '# local annotation\n' >> "$track_clone/aur/$hidden"
    [[ "$(git -C "$track_clone" ls-files -v -- "aur/$hidden")" == "H aur/$hidden" ]] ||
        { echo "the filtered $hidden is not an ordinary H entry"; exit 1; }
    git -C "$track_clone" diff --quiet HEAD -- "aur/$hidden" ||
        { echo "the clean filter did not hide the $hidden annotation from git diff"; exit 1; }
    (cd "$track_clone" && "$ROOT/bin/aurgen" clean </dev/null) >| "$tmp/clean-filtered.out" 2>&1 ||
        { echo "aurgen clean failed on a filtered $hidden"; cat "$tmp/clean-filtered.out"; exit 1; }
    if [[ "$hidden" == PKGBUILD ]]; then
        want_pkgbuild='pkgname=track-demo\n# local annotation\n' want_srcinfo='pkgbase = track-demo\n'
    else
        want_pkgbuild='pkgname=track-demo\n' want_srcinfo='pkgbase = track-demo\n# local annotation\n'
    fi
    # shellcheck disable=SC2059 # the expected contents are printf formats
    if ! cmp -s "$track_clone/aur/PKGBUILD" <(printf "$want_pkgbuild") ||
        ! cmp -s "$track_clone/aur/.SRCINFO" <(printf "$want_srcinfo") ||
        ! cmp -s "$track_clone/aur/PKGBUILD.prev" <(printf 'pkgname=track-demo-prev\n') ||
        ! cmp -s "$track_clone/aur/.SRCINFO.prev" <(printf 'pkgbase = track-demo-prev\n') ||
        ! grep -Fq "'aurgen config import'" "$tmp/clean-filtered.out"; then
        echo "aurgen clean deleted a recipe whose $hidden annotation a clean filter hides from Git"
        cat "$tmp/clean-filtered.out"
        exit 1
    fi
done
printf 'pkgname=track-demo\n' >| "$track_clone/aur/PKGBUILD"
printf 'pkgbase = track-demo\n' >| "$track_clone/aur/.SRCINFO"
(cd "$track_clone" && "$ROOT/bin/aurgen" clean </dev/null) >| "$tmp/clean-filtered.out" 2>&1 ||
    { echo "aurgen clean failed on a filtered, unchanged recipe"; cat "$tmp/clean-filtered.out"; exit 1; }
if [[ -e "$track_clone/aur/PKGBUILD" || -e "$track_clone/aur/.SRCINFO" ]] || grep -Fq 'config import' "$tmp/clean-filtered.out"; then
    echo "aurgen clean kept a byte-identical tracked recipe beside a clean filter"
    cat "$tmp/clean-filtered.out"
    exit 1
fi
rm -f -- "$track_clone/.git/info/attributes" || exit 1
git -C "$track_clone" config --unset filter.strip-local.clean || exit 1

# In a Git work tree, git diff HEAD succeeds for an untracked file: only the
# ls-files check stops clean from treating an untracked recipe, or an untracked
# .SRCINFO beside a tracked unchanged PKGBUILD, as restorable.
for tracked_kind in config recipe; do
    part_origin="$tmp/part-origin-$tracked_kind"
    mkdir -p "$part_origin/aur" || exit 1
    printf '# aurgen configuration\n' >| "$part_origin/aur/aurgen.install.yaml"
    if [[ "$tracked_kind" == recipe ]]; then
        printf 'pkgname=part-demo\n' >| "$part_origin/aur/PKGBUILD"
    fi
    git -C "$part_origin" init -q -b main || exit 1
    git -C "$part_origin" add -A || exit 1
    git -C "$part_origin" -c user.name=Tester -c user.email=test@example.com -c commit.gpgsign=false commit -q -m init || exit 1
    part_clone="$tmp/part-clone-$tracked_kind"
    git clone -q --local "$part_origin" "$part_clone" || exit 1
    git -C "$part_clone" remote set-url origin "https://github.com/example/part-demo.git" || exit 1
    printf 'pkgname=part-demo\n' >| "$part_clone/aur/PKGBUILD"
    printf 'pkgbase = part-demo\n' >| "$part_clone/aur/.SRCINFO"
    printf 'pkgname=part-demo-prev\n' >| "$part_clone/aur/PKGBUILD.prev"
    printf 'pkgbase = part-demo-prev\n' >| "$part_clone/aur/.SRCINFO.prev"
    (cd "$part_clone" && "$ROOT/bin/aurgen" clean </dev/null) >| "$tmp/clean-part-$tracked_kind.out" 2>&1 ||
        { echo "aurgen clean failed with an untracked recipe file ($tracked_kind tracked)"; cat "$tmp/clean-part-$tracked_kind.out"; exit 1; }
    if ! cmp -s "$part_clone/aur/PKGBUILD" <(printf 'pkgname=part-demo\n') ||
        ! cmp -s "$part_clone/aur/.SRCINFO" <(printf 'pkgbase = part-demo\n') ||
        ! cmp -s "$part_clone/aur/PKGBUILD.prev" <(printf 'pkgname=part-demo-prev\n') ||
        ! cmp -s "$part_clone/aur/.SRCINFO.prev" <(printf 'pkgbase = part-demo-prev\n') ||
        ! grep -Fq "'aurgen config import'" "$tmp/clean-part-$tracked_kind.out"; then
        echo "aurgen clean deleted a recipe Git cannot restore ($tracked_kind tracked, rest untracked)"
        cat "$tmp/clean-part-$tracked_kind.out"
        exit 1
    fi
done

# A pre-migration project commits its hand-written recipe and has no config:
# the next run imports it, so clean keeps it even when Git could restore it,
# along with an untracked .SRCINFO and the .prev copies Git cannot restore.
legacy_origin="$tmp/legacy-origin"
mkdir -p "$legacy_origin/aur" || exit 1
printf 'pkgname=legacy-demo\n' >| "$legacy_origin/aur/PKGBUILD"
git -C "$legacy_origin" init -q -b main || exit 1
git -C "$legacy_origin" add -A || exit 1
git -C "$legacy_origin" -c user.name=Tester -c user.email=test@example.com -c commit.gpgsign=false commit -q -m init || exit 1
legacy_clone="$tmp/legacy-clone"
git clone -q --local "$legacy_origin" "$legacy_clone" || exit 1
git -C "$legacy_clone" remote set-url origin "https://github.com/example/legacy-demo.git" || exit 1
printf 'pkgbase = legacy-demo\n' >| "$legacy_clone/aur/.SRCINFO"
printf 'pkgname=legacy-demo-prev\n' >| "$legacy_clone/aur/PKGBUILD.prev"
printf 'pkgbase = legacy-demo-prev\n' >| "$legacy_clone/aur/.SRCINFO.prev"
mkdir -p "$legacy_clone/aur/dry-run" || exit 1
printf 'preview\n' >| "$legacy_clone/aur/dry-run/PKGBUILD"
(cd "$legacy_clone" && "$ROOT/bin/aurgen" clean </dev/null) >| "$tmp/clean-legacy.out" 2>&1 ||
    { echo "aurgen clean failed in a pre-migration clone"; cat "$tmp/clean-legacy.out"; exit 1; }
if ! cmp -s "$legacy_clone/aur/PKGBUILD" <(printf 'pkgname=legacy-demo\n') ||
    ! cmp -s "$legacy_clone/aur/.SRCINFO" <(printf 'pkgbase = legacy-demo\n') ||
    ! cmp -s "$legacy_clone/aur/PKGBUILD.prev" <(printf 'pkgname=legacy-demo-prev\n') ||
    ! cmp -s "$legacy_clone/aur/.SRCINFO.prev" <(printf 'pkgbase = legacy-demo-prev\n'); then
    echo "aurgen clean changed a committed, unchanged hand-written recipe with no config"
    cat "$tmp/clean-legacy.out"
    exit 1
fi
if [[ -e "$legacy_clone/aur/dry-run" ]] || ! grep -Fq "'aurgen config import'" "$tmp/clean-legacy.out"; then
    echo "aurgen clean did not clear the preview or name config import in a pre-migration clone"
    cat "$tmp/clean-legacy.out"
    exit 1
fi

# Mid-generation failure in bin/aurgen restores prior PKGBUILD/.SRCINFO, cleans partial files
# when none existed, and keeps new artifacts once generate_srcinfo succeeds.
rec_repo="$tmp/rec-repo"
mkdir -p "$rec_repo/bin" "$rec_repo/aur"
printf '#!/bin/bash\necho ok\n' >| "$rec_repo/bin/demo"
chmod +x "$rec_repo/bin/demo"
printf 'package:\n  name: rec-demo\n  description: recovery test\n  license: GPL-3.0-or-later\n  check: false\n' >| "$rec_repo/aur/aurgen.install.yaml"
git -C "$rec_repo" init -q -b main
git -C "$rec_repo" config user.name "Tester"
git -C "$rec_repo" config user.email "test@example.com"
git -C "$rec_repo" config commit.gpgsign false
git -C "$rec_repo" remote add origin "https://github.com/example/rec-demo.git"
git -C "$rec_repo" add -A
git -C "$rec_repo" commit -q -m init

rec_stub="$tmp/rec-bin"
mkdir -p "$rec_stub"
# Run a competing CLI at the exact point where the first one consumes its output.
probe_clean() (
    # The competing CLI starts in the project. Git inside makepkg cannot search above aur/.
    cd "$OUT_DIR/.." || exit 1
    local rc=0
    AURGEN_LOG=/dev/null AURGEN_ERROR_LOG=/dev/null "$AURGEN_BIN" clean >|"$CLEAN_PROBE" 2>&1 || rc=$?
    if (( rc != 1 )); then
        printf 'clean exited %s\n' "$rc" >|"$CLEAN_PROBE"
    fi
)
export -f probe_clean
assert_clean_blocked() {
    if ! grep -Fq "An aur run holds $rec_repo/aur/.aurgen.lock" "$tmp/$1.clean"; then
        echo "concurrent clean was not blocked during $1"
        exit 1
    fi
}
cat >| "$rec_stub/updpkgsums" << 'EOF'
#!/bin/bash
if [[ -n "${STUB_RELINK_PREV:-}" ]]; then
    IFS=':' read -r _kind _pkg_target _src_target <<< "$STUB_RELINK_PREV"
    rm -f -- PKGBUILD.prev .SRCINFO.prev
    if [[ "$_kind" == symlink ]]; then
        ln -s -- "$_pkg_target" PKGBUILD.prev
        ln -s -- "$_src_target" .SRCINFO.prev
    else
        ln -- "$_pkg_target" PKGBUILD.prev
        ln -- "$_src_target" .SRCINFO.prev
    fi
fi
exit "${STUB_UPDPKGSUMS_RC:-1}"
EOF
cat >| "$rec_stub/makepkg" << 'EOF'
#!/bin/bash
if [[ "$*" == *"--printsrcinfo"* ]]; then
    printf 'pkgbase = rec-demo\n\tpkgver = 0.1.0\n\tpkgrel = 1\n\npkgname = rec-demo\n'
    exit 0
fi
if [[ -n "${CLEAN_PROBE:-}" ]]; then probe_clean; fi
exit "${STUB_MAKEPKG_BUILD_RC:-0}"
EOF
printf '#!/bin/bash\nexit 0\n' >| "$rec_stub/curl"
chmod +x "$rec_stub/updpkgsums" "$rec_stub/makepkg" "$rec_stub/curl"

printf '# previous good pkgbuild\n' >| "$rec_repo/aur/PKGBUILD"
printf '# previous good srcinfo\n' >| "$rec_repo/aur/.SRCINFO"
printf '# older prev\n' >| "$rec_repo/aur/PKGBUILD.prev"
printf 'earlier release tarball\n' >| "$rec_repo/aur/rec-demo-0.0.9.tar.gz"
printf 'earlier release signature\n' >| "$rec_repo/aur/rec-demo-0.0.9.tar.gz.sig"
# The run builds this same version again, so its own tarball shares this path.
printf 'earlier same-version tarball\n' >| "$rec_repo/aur/rec-demo-1.0.0.tar.gz"
cat >| "$rec_stub/mv" <<'EOF'
#!/bin/bash
if [[ ${*: -1} == */assets/ && ${*: -2:1} == *.sig ]]; then exit 1; fi
exec /usr/bin/mv "$@"
EOF
chmod +x "$rec_stub/mv"
if (cd "$rec_repo" && PATH="$rec_stub:$PATH" "$ROOT/bin/aurgen" local </dev/null) >|"$tmp/snapshot.out" 2>&1; then
    echo "snapshot unexpectedly succeeded"
    exit 1
fi
cmp -s "$rec_repo/aur/rec-demo-0.0.9.tar.gz" <(printf 'earlier release tarball\n') || { echo "snapshot failure lost earlier tarball"; exit 1; }
rm "$rec_stub/mv"
cat >| "$rec_stub/cp" <<'EOF'
#!/bin/bash
if [[ ${*: -2:1} == */.aurgen-recovery.*/PKGBUILD ]]; then
    probe_clean
    exit 1
fi
exec /usr/bin/cp "$@"
EOF
chmod +x "$rec_stub/cp"
if (cd "$rec_repo" && CLEAN_PROBE="$tmp/restoration.clean" PATH="$rec_stub:$PATH" "$ROOT/bin/aurgen" local </dev/null) >|"$tmp/restoration.out" 2>&1; then
    echo "generation unexpectedly succeeded"
    exit 1
fi
assert_clean_blocked restoration
shopt -s nullglob
recovery_copies=("$rec_repo"/aur/.aurgen-recovery.*/PKGBUILD)
shopt -u nullglob
if [[ ${#recovery_copies[@]} != 1 ]] || ! grep -Fq "${recovery_copies[0]%/*}" "$tmp/restoration.out"; then
    echo "restore failure did not keep and name the backup"
    exit 1
fi
rm "$rec_stub/cp"
mv "${recovery_copies[0]}" "$rec_repo/aur/PKGBUILD"
rm -r "${recovery_copies[0]%/*}"
if (cd "$rec_repo" && STUB_UPDPKGSUMS_RC=1 PATH="$rec_stub:$PATH" "$ROOT/bin/aurgen" local </dev/null) >|"$tmp/rec-a.out" 2>|"$tmp/rec-a.err"; then
    echo "local mode unexpectedly succeeded when updpkgsums failed"
    exit 1
fi
if ! grep -Fq "restored previous PKGBUILD/.SRCINFO state" "$tmp/rec-a.err" "$tmp/rec-a.out"; then
    echo "missing restore warning on mid-generation failure"
    cat "$tmp/rec-a.err"
    exit 1
fi
if ! cmp -s "$rec_repo/aur/PKGBUILD" <(printf '# previous good pkgbuild\n'); then
    echo "aur/PKGBUILD was not restored after mid-generation failure"
    cat "$rec_repo/aur/PKGBUILD"
    exit 1
fi
if ! cmp -s "$rec_repo/aur/.SRCINFO" <(printf '# previous good srcinfo\n'); then
    echo "aur/.SRCINFO was not restored after mid-generation failure"
    cat "$rec_repo/aur/.SRCINFO"
    exit 1
fi
# The failed run also leaves the older rollback copy and the earlier release files as they were.
cmp -s "$rec_repo/aur/PKGBUILD.prev" <(printf '# older prev\n') || { echo "a failed run replaced PKGBUILD.prev"; cat "$rec_repo/aur/PKGBUILD.prev"; exit 1; }
[[ ! -e "$rec_repo/aur/.SRCINFO.prev" ]] || { echo "a failed run left a new .SRCINFO.prev"; exit 1; }
cmp -s "$rec_repo/aur/rec-demo-0.0.9.tar.gz" <(printf 'earlier release tarball\n') || { echo "a failed run deleted the earlier release tarball"; exit 1; }
cmp -s "$rec_repo/aur/rec-demo-0.0.9.tar.gz.sig" <(printf 'earlier release signature\n') || { echo "a failed run deleted the earlier release signature"; exit 1; }
if compgen -G "$rec_repo/aur/.aurgen-recovery.*" >/dev/null; then echo "a failed run left its recovery directory"; exit 1; fi
cmp -s "$rec_repo/aur/rec-demo-1.0.0.tar.gz" <(printf 'earlier same-version tarball\n') || { echo "a failed run deleted the earlier tarball of the same version"; ls -la "$rec_repo/aur"; exit 1; }
rm -f "$rec_repo/aur/rec-demo-0.0.9.tar.gz" "$rec_repo/aur/rec-demo-0.0.9.tar.gz.sig" "$rec_repo/aur/rec-demo-1.0.0.tar.gz"

rm -f "$rec_repo/aur/PKGBUILD" "$rec_repo/aur/.SRCINFO" "$rec_repo/aur/PKGBUILD.prev" "$rec_repo/aur/.SRCINFO.prev"
if (cd "$rec_repo" && STUB_UPDPKGSUMS_RC=1 PATH="$rec_stub:$PATH" "$ROOT/bin/aurgen" local </dev/null) >|"$tmp/rec-b.out" 2>|"$tmp/rec-b.err"; then
    echo "local mode unexpectedly succeeded without prior artifacts"
    exit 1
fi
if ! grep -Fq "removed partial generated files" "$tmp/rec-b.err" "$tmp/rec-b.out"; then
    echo "missing partial cleanup warning when no prior artifacts existed"
    cat "$tmp/rec-b.err"
    exit 1
fi
if [[ -e "$rec_repo/aur/PKGBUILD" || -e "$rec_repo/aur/.SRCINFO" ]]; then
    echo "partial PKGBUILD or .SRCINFO remained after mid-generation failure"
    exit 1
fi

printf '# stale pkgbuild\n' >| "$rec_repo/aur/PKGBUILD"
printf '# stale srcinfo\n' >| "$rec_repo/aur/.SRCINFO"
if (cd "$rec_repo" && CLEAN_PROBE="$tmp/build.clean" STUB_UPDPKGSUMS_RC=0 STUB_MAKEPKG_BUILD_RC=1 PATH="$rec_stub:$PATH" "$ROOT/bin/aurgen" local </dev/null) >|"$tmp/rec-c.out" 2>|"$tmp/rec-c.err"; then
    echo "local mode unexpectedly succeeded when makepkg install failed"
    exit 1
fi
assert_clean_blocked build
if grep -Fq "restored previous PKGBUILD/.SRCINFO state" "$tmp/rec-c.err" "$tmp/rec-c.out"; then
    echo "post-srcinfo build failure incorrectly reverted generated files"
    cat "$tmp/rec-c.err"
    exit 1
fi
if cmp -s "$rec_repo/aur/PKGBUILD" <(printf '# stale pkgbuild\n') || [[ ! -s "$rec_repo/aur/.SRCINFO" ]] || cmp -s "$rec_repo/aur/.SRCINFO" <(printf '# stale srcinfo\n'); then
    echo "post-srcinfo build failure failed to preserve newly generated PKGBUILD and .SRCINFO"
    exit 1
fi

# Linked .prev snapshots must keep their external targets untouched through generation and forced rollback.
for link_kind in symlink hardlink; do
    ext_gen_pkg="$tmp/ext-gen-pkg-$link_kind"
    ext_gen_src="$tmp/ext-gen-src-$link_kind"
    printf 'external gen pkg %s\n' "$link_kind" >| "$ext_gen_pkg"
    printf 'external gen src %s\n' "$link_kind" >| "$ext_gen_src"
    printf '# published recipe %s\n' "$link_kind" >| "$rec_repo/aur/PKGBUILD"
    printf '# published metadata %s\n' "$link_kind" >| "$rec_repo/aur/.SRCINFO"
    rm -f -- "$rec_repo/aur/PKGBUILD.prev" "$rec_repo/aur/.SRCINFO.prev"
    if [[ "$link_kind" == symlink ]]; then
        ln -s -- "$ext_gen_pkg" "$rec_repo/aur/PKGBUILD.prev"
        ln -s -- "$ext_gen_src" "$rec_repo/aur/.SRCINFO.prev"
    else
        ln -- "$ext_gen_pkg" "$rec_repo/aur/PKGBUILD.prev"
        ln -- "$ext_gen_src" "$rec_repo/aur/.SRCINFO.prev"
    fi
    if ! (cd "$rec_repo" && PATH="$rec_stub:$PATH" "$ROOT/bin/aurgen" git </dev/null) >|"$tmp/gen-link-$link_kind.out" 2>&1; then
        echo "git generation failed with $link_kind .prev snapshots"
        cat "$tmp/gen-link-$link_kind.out"
        exit 1
    fi
    if ! cmp -s "$ext_gen_pkg" <(printf 'external gen pkg %s\n' "$link_kind") ||
        ! cmp -s "$ext_gen_src" <(printf 'external gen src %s\n' "$link_kind"); then
        echo "git generation overwrote external target of $link_kind .prev snapshot"
        exit 1
    fi
    if [[ -L "$rec_repo/aur/PKGBUILD.prev" || -L "$rec_repo/aur/.SRCINFO.prev" ]] ||
        [[ "$(stat -c %h "$rec_repo/aur/PKGBUILD.prev")" != 1 || "$(stat -c %h "$rec_repo/aur/.SRCINFO.prev")" != 1 ]] ||
        ! cmp -s "$rec_repo/aur/PKGBUILD.prev" <(printf '# published recipe %s\n' "$link_kind") ||
        ! cmp -s "$rec_repo/aur/.SRCINFO.prev" <(printf '# published metadata %s\n' "$link_kind"); then
        echo "git generation did not rotate $link_kind snapshots to detached files"
        exit 1
    fi

    ext_pre_pkg="$tmp/ext-pre-pkg-$link_kind"
    ext_pre_src="$tmp/ext-pre-src-$link_kind"
    ext_rb_pkg="$tmp/ext-rb-pkg-$link_kind"
    ext_rb_src="$tmp/ext-rb-src-$link_kind"
    printf '# restored prev recipe %s\n' "$link_kind" >| "$ext_pre_pkg"
    printf '# restored prev metadata %s\n' "$link_kind" >| "$ext_pre_src"
    printf '# rollback external pkg %s\n' "$link_kind" >| "$ext_rb_pkg"
    printf '# rollback external src %s\n' "$link_kind" >| "$ext_rb_src"
    printf '# live recipe %s\n' "$link_kind" >| "$rec_repo/aur/PKGBUILD"
    printf '# live metadata %s\n' "$link_kind" >| "$rec_repo/aur/.SRCINFO"
    rm -f -- "$rec_repo/aur/PKGBUILD.prev" "$rec_repo/aur/.SRCINFO.prev"
    if [[ "$link_kind" == symlink ]]; then
        ln -s -- "$ext_pre_pkg" "$rec_repo/aur/PKGBUILD.prev"
        ln -s -- "$ext_pre_src" "$rec_repo/aur/.SRCINFO.prev"
    else
        ln -- "$ext_pre_pkg" "$rec_repo/aur/PKGBUILD.prev"
        ln -- "$ext_pre_src" "$rec_repo/aur/.SRCINFO.prev"
    fi
    if (cd "$rec_repo" && STUB_UPDPKGSUMS_RC=1 STUB_RELINK_PREV="$link_kind:$ext_rb_pkg:$ext_rb_src" PATH="$rec_stub:$PATH" \
        "$ROOT/bin/aurgen" local </dev/null) >|"$tmp/rb-link-$link_kind.out" 2>&1; then
        echo "local mode unexpectedly succeeded during $link_kind rollback test"
        exit 1
    fi
    if ! cmp -s "$ext_pre_pkg" <(printf '# restored prev recipe %s\n' "$link_kind") ||
        ! cmp -s "$ext_pre_src" <(printf '# restored prev metadata %s\n' "$link_kind") ||
        ! cmp -s "$ext_rb_pkg" <(printf '# rollback external pkg %s\n' "$link_kind") ||
        ! cmp -s "$ext_rb_src" <(printf '# rollback external src %s\n' "$link_kind"); then
        echo "forced rollback overwrote external target of $link_kind .prev snapshot"
        exit 1
    fi
    if ! cmp -s "$rec_repo/aur/PKGBUILD" <(printf '# live recipe %s\n' "$link_kind") ||
        ! cmp -s "$rec_repo/aur/.SRCINFO" <(printf '# live metadata %s\n' "$link_kind"); then
        echo "forced rollback lost live PKGBUILD or .SRCINFO during $link_kind test"
        exit 1
    fi
    if [[ -L "$rec_repo/aur/PKGBUILD.prev" || -L "$rec_repo/aur/.SRCINFO.prev" ]] ||
        [[ "$(stat -c %h "$rec_repo/aur/PKGBUILD.prev")" != 1 || "$(stat -c %h "$rec_repo/aur/.SRCINFO.prev")" != 1 ]] ||
        ! cmp -s "$rec_repo/aur/PKGBUILD.prev" <(printf '# restored prev recipe %s\n' "$link_kind") ||
        ! cmp -s "$rec_repo/aur/.SRCINFO.prev" <(printf '# restored prev metadata %s\n' "$link_kind"); then
        echo "forced rollback did not restore expected $link_kind snapshots"
        exit 1
    fi
    if compgen -G "$rec_repo/aur/.aurgen-recovery.*" >/dev/null ||
        compgen -G "$rec_repo/aur/.PKGBUILD.prev.*" >/dev/null ||
        compgen -G "$rec_repo/aur/.SRCINFO.prev.*" >/dev/null; then
        echo "forced rollback left recovery or temporary snapshot siblings behind"
        exit 1
    fi
done

# Both deploy entry points must still hold the output lock when copying to the clone.
export STUB_CLONE="$tmp/clones/rec-demo"
GIT_ALLOW_PROTOCOL='file' git clone -q --local "$rec_repo" "$STUB_CLONE" || exit 1
printf 'aur_integration:\n  aur_repo_dir: %s\n  auto_push: false\n  git_user_name: Tester\n  git_user_email: test@example.com\n' "$tmp/clones" >> "$rec_repo/aur/aurgen.install.yaml"
export STUB_HELPER_FIFO="$tmp/deploy-helper"
mkfifo "$STUB_HELPER_FIFO" || exit 1
exec {helper_input}<>"$STUB_HELPER_FIFO"
trap 'printf "\n" >&"$helper_input"; rm -rf "$tmp"' EXIT
cat >| "$rec_stub/cp" <<'EOF'
#!/bin/bash
if [[ ${*: -1} == "$STUB_CLONE/PKGBUILD" ]]; then
    probe_clean
    # A helper from the combined deploy keeps its descriptors during the next CLI run.
    if [[ "$AURGEN_MODE" == git ]]; then
        IFS= read -r -t 30 _ <"$STUB_HELPER_FIFO" &
    fi
fi
exec /usr/bin/cp "$@"
EOF
chmod +x "$rec_stub/cp"
check_deploy_lock() {
    if ! (cd "$rec_repo" && CLEAN_PROBE="$tmp/$1.clean" GIT_ALLOW_PROTOCOL=file PATH="$rec_stub:$PATH" \
        "$ROOT/bin/aurgen" "$@" </dev/null) >|"$tmp/deploy.out" 2>&1; then
        cat "$tmp/deploy.out"
        exit 1
    fi
    assert_clean_blocked "$1"
}
check_deploy_lock git --deploy
check_deploy_lock aur-deploy
rm "$rec_stub/cp"

# A second aurgen run while aur/.aurgen.lock is held must abort before moving
# release tarballs/signatures into a recovery directory or deleting PKGBUILD/.SRCINFO.
printf '#!/bin/bash\nexit 0\n' >| "$rec_stub/gpg"
printf '#!/bin/bash\nexit 0\n' >| "$rec_stub/jq"
chmod +x "$rec_stub/gpg" "$rec_stub/jq"
printf '# held lock pkgbuild\n' >| "$rec_repo/aur/PKGBUILD"
printf '# held lock srcinfo\n' >| "$rec_repo/aur/.SRCINFO"
printf 'held lock tarball\n' >| "$rec_repo/aur/rec-demo-1.0.0.tar.gz"
printf 'held lock signature\n' >| "$rec_repo/aur/rec-demo-1.0.0.tar.gz.sig"
printf 'invalid template\n' >| "$rec_repo/aur/PKGBUILD.0"
exec {cli_lock_fd}>>"$rec_repo/aur/.aurgen.lock"
flock -n "$cli_lock_fd" || { echo "could not take aur/.aurgen.lock for CLI contention test"; exit 1; }
# The trap of a run that cleaned up first restores copies, so content alone would match:
# the same inodes prove nothing was deleted and recreated.
held_inodes="$(stat -c %i "$rec_repo/aur/PKGBUILD" "$rec_repo/aur/.SRCINFO")"
for contended_mode in aur local golden aur-deploy; do
    contended_rc=0
    (cd "$rec_repo" && PATH="$rec_stub:$PATH" "$ROOT/bin/aurgen" "$contended_mode" </dev/null) >|"$tmp/contended-$contended_mode.out" 2>|"$tmp/contended-$contended_mode.err" || contended_rc=$?
    if (( contended_rc != 1 )); then
        exec {cli_lock_fd}>&-
        echo "bin/aurgen $contended_mode with held lock exited $contended_rc (expected 1)"
        cat "$tmp/contended-$contended_mode.err"
        exit 1
    fi
    if ! grep -Fq "Another process is already updating PKGBUILD. Aborting." "$tmp/contended-$contended_mode.err"; then
        exec {cli_lock_fd}>&-
        echo "bin/aurgen $contended_mode with held lock did not print lock error on stderr"
        cat "$tmp/contended-$contended_mode.err"
        exit 1
    fi
    cmp -s "$rec_repo/aur/PKGBUILD" <(printf '# held lock pkgbuild\n') || { exec {cli_lock_fd}>&-; echo "bin/aurgen $contended_mode modified aur/PKGBUILD while lock was held"; exit 1; }
    cmp -s "$rec_repo/aur/.SRCINFO" <(printf '# held lock srcinfo\n') || { exec {cli_lock_fd}>&-; echo "bin/aurgen $contended_mode modified aur/.SRCINFO while lock was held"; exit 1; }
    cmp -s "$rec_repo/aur/rec-demo-1.0.0.tar.gz" <(printf 'held lock tarball\n') || { exec {cli_lock_fd}>&-; echo "bin/aurgen $contended_mode touched tarball while lock was held"; exit 1; }
    cmp -s "$rec_repo/aur/rec-demo-1.0.0.tar.gz.sig" <(printf 'held lock signature\n') || { exec {cli_lock_fd}>&-; echo "bin/aurgen $contended_mode touched signature while lock was held"; exit 1; }
    [[ "$(stat -c %i "$rec_repo/aur/PKGBUILD" "$rec_repo/aur/.SRCINFO")" == "$held_inodes" ]] || { exec {cli_lock_fd}>&-; echo "bin/aurgen $contended_mode deleted and recreated aur/PKGBUILD or aur/.SRCINFO while the lock was held"; exit 1; }
    cmp -s "$rec_repo/aur/PKGBUILD.0" <(printf 'invalid template\n') || { echo "contended run rewrote the template"; exit 1; }
    if compgen -G "$rec_repo/aur/.aurgen-recovery.*" >/dev/null; then
        exec {cli_lock_fd}>&-
        echo "bin/aurgen $contended_mode left an .aurgen-recovery.* directory while lock was held"
        exit 1
    fi
done

# Simulate the cleanup window with an unpushed commit and an edit in the release clone.
GIT_ALLOW_PROTOCOL='file' git clone -q --local "$STUB_CLONE" "$STUB_CLONE-git" || exit 1
release_head=$(git -C "$STUB_CLONE" rev-parse HEAD) || exit 1
if [[ ! "$(git -C "$STUB_CLONE" rev-list --count '@{u}..HEAD')" =~ ^[1-9][0-9]*$ ]]; then
    echo "Expected an unpushed deploy in the release clone"
    exit 1
fi
printf 'pending release edit\n' >> "$STUB_CLONE/PKGBUILD"
printf 'pending git edit\n' >> "$STUB_CLONE-git/PKGBUILD"
rm -- "$rec_repo/aur/.SRCINFO"
rollback() (
    cd "$rec_repo" || exit 1
    GIT_ALLOW_PROTOCOL=file PATH="$rec_stub:$PATH" "$ROOT/bin/aurgen" aur-deploy --rollback </dev/null
)
if rollback >|"$tmp/rollback.out" 2>&1 || ! grep -Fq 'Another process is already updating PKGBUILD' "$tmp/rollback.out"; then
    echo "Rollback did not report contention while .SRCINFO was absent"
    cat "$tmp/rollback.out"
    exit 1
fi
printf 'pkgbase = rec-demo-git\n' >| "$rec_repo/aur/.SRCINFO"
exec {cli_lock_fd}>&-
rollback >|"$tmp/rollback.out" 2>&1 || { cat "$tmp/rollback.out"; exit 1; }
if [[ "$(git -C "$STUB_CLONE" rev-parse HEAD)" != "$release_head" ]] || ! grep -Fxq 'pending release edit' "$STUB_CLONE/PKGBUILD"; then
    echo "Rollback discarded pending work in the release clone"
    exit 1
fi
git -C "$STUB_CLONE-git" diff --quiet HEAD -- PKGBUILD || { echo "Rollback left the -git clone's pending edit"; exit 1; }

# Simulate clean replacing the lock path after the contender opened its fd.
cat >| "$rec_stub/flock" <<'STUB'
#!/bin/bash
mv -- aur/.aurgen.lock aur/.aurgen.lock.old
: > aur/.aurgen.lock
exec /usr/bin/flock "$@"
STUB
chmod +x "$rec_stub/flock"
if (cd "$rec_repo" && PATH="$rec_stub:$PATH" "$ROOT/bin/aurgen" golden </dev/null) >|"$tmp/rotated.out" 2>|"$tmp/rotated.err"; then
    echo "golden accepted a detached output lock"
    exit 1
fi
if ! grep -Fq "Another process is already updating PKGBUILD" "$tmp/rotated.err"; then
    echo "golden did not reject the detached output lock"
    exit 1
fi

# A recognized legacy ignore file in a checkout must survive the CLI's initialization.
git init -q "$rec_repo/aur" || exit 1
printf '%s\n' '*' '!.gitignore' '!aurgen.install.yaml' >| "$rec_repo/aur/.gitignore"
if (cd "$rec_repo" && "$ROOT/bin/aurgen" clean </dev/null) >|"$tmp/nested-clean.out" 2>&1; then
    echo "clean accepted a checkout as the output directory"
    exit 1
fi
if ! grep -Fq "Git repository at '$rec_repo/aur'" "$tmp/nested-clean.out" ||
    ! cmp -s "$rec_repo/aur/.gitignore" <(printf '%s\n' '*' '!.gitignore' '!aurgen.install.yaml'); then
    echo "clean failed to reject the checkout before initializing its .gitignore"
    exit 1
fi
