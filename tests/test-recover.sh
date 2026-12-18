#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# recover puts back the backups an interrupted local, aur or git run left in
# aur/.aurgen-recovery.*, under the output lock, and refuses anything it cannot
# restore safely.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-recover.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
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
# bin/aurgen must load this checkout's library and read only the fixture's settings.
unset RELEASE AURGEN_LIB_DIR AURGEN_CONFIG_FILE DRY_RUN COLOR NO_COLOR CI DEBUG_LEVEL

fail() {
    printf 'FAIL: %s\n' "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat "$2"
    fi
    exit 1
}

# Usage: new_repo <dir> <name>; a committed GitHub project, without aur/.
new_repo() {
    mkdir -p "$1"
    printf '1.0\n' > "$1/VERSION"
    printf 'A demo tool.\n' > "$1/README.md"
    git -C "$1" init -q -b main
    git -C "$1" config user.name "Tester"
    git -C "$1" config user.email "test@example.com"
    git -C "$1" remote add origin "https://github.com/example/$2.git"
    git -C "$1" add -A
    git -C "$1" commit -q -m init
}

# Usage: run_recover <name> <repo> [aurgen args...]; sets rc.
run_recover() {
    local name="$1" dir="$2"
    shift 2
    rc=0
    (cd "$dir" && "$ROOT/bin/aurgen" -n "$@" recover) >|"$tmp/$name.out" 2>|"$tmp/$name.err" || rc=$?
    cat "$tmp/$name.err" >> "$tmp/$name.out"
}

# Every path under <dir> with its type, link target and content hash.
snapshot() {
    (cd "$1" && find . -printf '%y %p -> %l\n' | LC_ALL=C sort &&
        find . -type f -exec sha256sum {} + | LC_ALL=C sort)
}

# 1. No aur/: nothing to do, and nothing is created.
bare="$tmp/bare"
new_repo "$bare" bare
for args in "" "--dry-run"; do
    # shellcheck disable=SC2086 # An empty $args adds no word.
    run_recover bare "$bare" $args
    (( rc == 0 )) || fail "recover $args failed without aur/" "$tmp/bare.out"
    grep -Fq "nothing to recover" "$tmp/bare.out" || fail "recover $args did not say there is nothing to do" "$tmp/bare.out"
    [[ ! -e "$bare/aur" && ! -L "$bare/aur" ]] || fail "recover $args created aur/"
done
[[ -z "$(git -C "$bare" status --porcelain --ignored)" ]] || fail "recover changed a project without aur/"

repo="$tmp/repo"
new_repo "$repo" demo
mkdir -p "$repo/aur"
cat > "$repo/aur/aurgen.install.yaml" <<'EOF'
package:
  name: demo
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: []
EOF
aur="$repo/aur"

# 2. aur/ without a recovery directory: no lock file, no change.
before="$(snapshot "$aur")"
run_recover none "$repo"
(( rc == 0 )) || fail "recover failed with no recovery directory" "$tmp/none.out"
grep -Fq "No interrupted-run backups" "$tmp/none.out" || fail "recover did not report the empty state" "$tmp/none.out"
[[ "$(snapshot "$aur")" == "$before" ]] || fail "recover changed aur/ with nothing to restore"

# An interrupted run: aur/ holds the partial output, the backup the pre-run state.
# Usage: make_interrupted <recovery dir>
make_interrupted() {
    local rec="$1"
    mkdir -p "$rec/prev" "$rec/assets"
    printf 'pkgname=demo\npkgver=1.0\n' > "$rec/PKGBUILD"
    printf 'pkgbase = demo\n' > "$rec/.SRCINFO"
    printf 'pkgname=demo\npkgver=0.9\n' > "$rec/prev/PKGBUILD.prev"
    printf 'pkgbase = demo-0.9\n' > "$rec/prev/.SRCINFO.prev"
    printf 'tarball 1.0\n' > "$rec/assets/demo-1.0.tar.gz"
    printf 'signature 1.0\n' > "$rec/assets/demo-1.0.tar.gz.sig"
    printf 'post_install() { :; }\n' > "$rec/assets/demo.install"
    # cleanup rotated the current files into the .prev slots and removed .SRCINFO.
    rm -f "$aur/.SRCINFO" "$aur/demo-1.0.tar.gz" "$aur/demo-1.0.tar.gz.sig" "$aur/demo.install"
    printf 'pkgname=demo\npkgver=1.0\n' > "$aur/PKGBUILD.prev"
    printf 'pkgbase = demo\n' > "$aur/.SRCINFO.prev"
    printf 'partial\n' > "$aur/PKGBUILD"
    printf 'generated-stamp\n' > "$aur/.PKGBUILD.0.stamp"
}

# Usage: check_restored; the pre-run state is back and the backup is gone.
check_restored() {
    [[ "$(<"$aur/PKGBUILD")" == $'pkgname=demo\npkgver=1.0' ]] || fail "PKGBUILD was not restored"
    [[ "$(<"$aur/.SRCINFO")" == "pkgbase = demo" ]] || fail ".SRCINFO was not restored"
    [[ "$(<"$aur/PKGBUILD.prev")" == $'pkgname=demo\npkgver=0.9' ]] || fail "PKGBUILD.prev was not restored"
    [[ "$(<"$aur/.SRCINFO.prev")" == "pkgbase = demo-0.9" ]] || fail ".SRCINFO.prev was not restored"
    [[ "$(<"$aur/demo-1.0.tar.gz")" == "tarball 1.0" ]] || fail "the release tarball was not restored"
    [[ "$(<"$aur/demo-1.0.tar.gz.sig")" == "signature 1.0" ]] || fail "the signature was not restored"
    [[ "$(<"$aur/demo.install")" == "post_install() { :; }" ]] || fail "the install hook was not restored"
    [[ -f "$aur/.PKGBUILD.0.stamp" && ! -s "$aur/.PKGBUILD.0.stamp" ]] ||
        fail "a restored hook did not empty .PKGBUILD.0.stamp"
    if compgen -G "$aur/.aurgen-recovery.*" >/dev/null; then
        fail "the recovery directory was not removed"
    fi
    if compgen -G "$aur/.PKGBUILD.0.stamp.*" >/dev/null || compgen -G "$aur/.PKGBUILD.??????" >/dev/null ||
        compgen -G "$aur/.SRCINFO.??????" >/dev/null; then
        fail "recover left a staging file in aur/"
    fi
}

rec="$aur/.aurgen-recovery.A1b2C3"
make_interrupted "$rec"

# 3. A dry run lists the plan, creates no lock and changes nothing.
before="$(snapshot "$aur")"
run_recover dry "$repo" --dry-run
(( rc == 0 )) || fail "recover --dry-run failed" "$tmp/dry.out"
for name in PKGBUILD .SRCINFO PKGBUILD.prev .SRCINFO.prev demo-1.0.tar.gz demo-1.0.tar.gz.sig demo.install; do
    grep -Fq "Would restore $aur/$name from $rec/" "$tmp/dry.out" || fail "dry run does not list $name" "$tmp/dry.out"
done
grep -Fq "Would empty $aur/.PKGBUILD.0.stamp" "$tmp/dry.out" || fail "dry run does not name the stamp" "$tmp/dry.out"
[[ ! -e "$aur/.aurgen.lock" ]] || fail "recover --dry-run created aur/.aurgen.lock"
[[ "$(snapshot "$aur")" == "$before" ]] || fail "recover --dry-run changed aur/"
grep -Fq "Would save the current $aur/PKGBUILD (it differs from the backup)" "$tmp/dry.out" ||
    fail "dry run does not say it keeps the differing PKGBUILD" "$tmp/dry.out"

# 3b. Without explicit log destinations a preview still writes nothing: no run.* directory
# in the state home, and an expired one there is not pruned.
state="$tmp/preview-state"
mkdir -p "$state/aurgen/run.OLDRUN01"
touch -d '60 days ago' "$state/aurgen/run.OLDRUN01"
state_before="$(snapshot "$state")"
for target in "$bare" "$repo"; do
    rc=0
    (cd "$target" && env -u AURGEN_LOG -u AURGEN_ERROR_LOG XDG_STATE_HOME="$state" \
        "$ROOT/bin/aurgen" -n --dry-run recover) >|"$tmp/nolog.out" 2>&1 || rc=$?
    (( rc == 0 )) || fail "recover --dry-run without log destinations failed in $target" "$tmp/nolog.out"
    [[ "$(snapshot "$state")" == "$state_before" ]] ||
        fail "recover --dry-run changed the state directory in $target" "$tmp/nolog.out"
    if grep -Fq "Output log at" "$tmp/nolog.out"; then
        fail "recover --dry-run announced a run log in $target" "$tmp/nolog.out"
    fi
done
[[ "$(snapshot "$aur")" == "$before" ]] || fail "recover --dry-run without log destinations changed aur/"

# 4. A run holding the output lock keeps recover out.
: > "$aur/.aurgen.lock"
before="$(snapshot "$aur")"
exec {held_fd}>>"$aur/.aurgen.lock"
flock -n "$held_fd" || fail "could not take the test lock"
run_recover locked "$repo"
locked_rc=$rc
run_recover locked-dry "$repo" --dry-run
exec {held_fd}>&-
(( locked_rc == 1 )) || fail "recover ran while another process held the lock (rc $locked_rc)" "$tmp/locked.out"
grep -Fq "holds $aur/.aurgen.lock" "$tmp/locked.out" || fail "recover did not name the held lock" "$tmp/locked.out"
(( rc == 1 )) || fail "recover --dry-run ran while another process held the lock" "$tmp/locked-dry.out"
[[ "$(snapshot "$aur")" == "$before" ]] || fail "recover changed aur/ while the lock was held"
# A real run leaves the lock file in place (as every locking mode does); the refusals below
# must change nothing else.

# 5. Two recovery directories: refuse and list both, change nothing.
rec2="$aur/.aurgen-recovery.Z9y8X7"
mkdir -p "$rec2/assets"
printf 'other\n' > "$rec2/assets/demo-0.9.tar.gz"
before="$(snapshot "$aur")"
run_recover multi "$repo"
(( rc == 1 )) || fail "recover did not refuse two recovery directories" "$tmp/multi.out"
grep -Fq "Found 2 recovery directories" "$tmp/multi.out" || fail "refusal does not count the directories" "$tmp/multi.out"
for line in "  $rec" "  $rec2" "    assets/demo-0.9.tar.gz" "    prev/PKGBUILD.prev"; do
    grep -Fxq -- "$line" "$tmp/multi.out" || fail "refusal does not list '$line'" "$tmp/multi.out"
done
[[ "$(snapshot "$aur")" == "$before" ]] || fail "recover changed aur/ with two recovery directories"
rm -rf "$rec2"

# 6. A symlink in the backup's recipe files is never followed.
outside="$tmp/outside-secret"
printf 'secret\n' > "$outside"
mv "$rec/.SRCINFO" "$tmp/srcinfo.saved"
ln -s "$outside" "$rec/.SRCINFO"
before="$(snapshot "$aur")"
for args in "" "--dry-run"; do
    # shellcheck disable=SC2086 # An empty $args adds no word.
    run_recover symlink "$repo" $args
    (( rc == 1 )) || fail "recover $args accepted a symlinked .SRCINFO backup" "$tmp/symlink.out"
    grep -Fq "$rec/.SRCINFO is a symlink" "$tmp/symlink.out" || fail "refusal does not name the symlink" "$tmp/symlink.out"
done
[[ "$(snapshot "$aur")" == "$before" ]] || fail "recover changed aur/ beside a symlinked backup"
rm -f "$rec/.SRCINFO"
mv "$tmp/srcinfo.saved" "$rec/.SRCINFO"
mv "$rec/prev/PKGBUILD.prev" "$tmp/prev.saved"
ln -s "$outside" "$rec/prev/PKGBUILD.prev"
run_recover symlink-prev "$repo"
(( rc == 1 )) || fail "recover accepted a symlink in prev/" "$tmp/symlink-prev.out"
[[ "$(<"$aur/PKGBUILD")" == partial ]] || fail "recover restored files beside a symlink in prev/"
rm -f "$rec/prev/PKGBUILD.prev"
mv "$tmp/prev.saved" "$rec/prev/PKGBUILD.prev"
rm -f "$aur/.aurgen.lock"

# 7. A failed restore keeps the backups it could not put back and exits 1.
mkdir -p "$aur/demo-1.0.tar.gz/blocker"
run_recover partial "$repo"
(( rc == 1 )) || fail "recover did not report a failed restore" "$tmp/partial.out"
grep -Fq "Recovery incomplete" "$tmp/partial.out" || fail "partial failure not reported" "$tmp/partial.out"
[[ -f "$rec/assets/demo-1.0.tar.gz" ]] || fail "the backup of a failed restore was removed"
[[ "$(<"$aur/PKGBUILD")" == $'pkgname=demo\npkgver=1.0' ]] || fail "the other files were not restored"
[[ ! -e "$rec/PKGBUILD" ]] || fail "a restored backup stayed in the recovery directory"
rm -rf "$aur/demo-1.0.tar.gz"
# A second run finishes the job: what it already restored is not touched again.
run_recover partial-retry "$repo"
(( rc == 0 )) || fail "recover did not finish after the obstacle was removed" "$tmp/partial-retry.out"
[[ "$(<"$aur/demo-1.0.tar.gz")" == "tarball 1.0" ]] || fail "retry did not restore the tarball"
if compgen -G "$aur/.aurgen-recovery.*" >/dev/null; then
    fail "retry left the recovery directory" "$tmp/partial-retry.out"
fi

# 8. A full restore puts every file back and removes the directory.
rm -f "$aur/.SRCINFO" "$aur/demo.install"
rec="$aur/.aurgen-recovery.Q4w5E6"
make_interrupted "$rec"
run_recover full "$repo"
(( rc == 0 )) || fail "recover failed" "$tmp/full.out"
check_restored
grep -Fq "Restored 7 file(s) and removed $rec" "$tmp/full.out" || fail "recover did not report what it restored" "$tmp/full.out"
[[ -f "$aur/.aurgen.lock" ]] || fail "a real recover should take aur/.aurgen.lock"

# 9. Without a stamp, restoring a hook does not create one.
rm -f "$aur/.PKGBUILD.0.stamp"
rec="$aur/.aurgen-recovery.R7t8Y9"
mkdir -p "$rec/assets"
printf 'post_install() { :; }\n' > "$rec/assets/demo.install"
rm -f "$aur/demo.install"
run_recover nostamp "$repo"
(( rc == 0 )) || fail "recover failed without a stamp" "$tmp/nostamp.out"
[[ -f "$aur/demo.install" ]] || fail "hook not restored without a stamp"
[[ ! -e "$aur/.PKGBUILD.0.stamp" ]] || fail "recover created a missing .PKGBUILD.0.stamp"

# 10. A rerun or manual repair may have put a newer file beside the old backup: recover keeps
# a copy of every destination that differs (a link stays a link) and none of the equal ones.
rm -rf "$aur"/.aurgen-recover-saved.*
rec="$aur/.aurgen-recovery.N3w3R1"
mkdir -p "$rec/prev"
printf 'pkgname=demo\npkgver=1.0\n' > "$rec/PKGBUILD"
printf 'pkgbase = demo\n' > "$rec/.SRCINFO"
printf 'pkgname=demo\npkgver=0.9\n' > "$rec/prev/PKGBUILD.prev"
printf 'pkgname=demo\npkgver=2.0\n' > "$aur/PKGBUILD"
printf 'pkgbase = demo\n' > "$aur/.SRCINFO"
rm -f "$aur/PKGBUILD.prev"
ln -s "$outside" "$aur/PKGBUILD.prev"
run_recover newer "$repo"
(( rc == 0 )) || fail "recover failed beside newer files" "$tmp/newer.out"
[[ "$(<"$aur/PKGBUILD")" == $'pkgname=demo\npkgver=1.0' ]] || fail "PKGBUILD was not restored beside a newer one"
[[ -f "$aur/PKGBUILD.prev" && ! -L "$aur/PKGBUILD.prev" && "$(<"$aur/PKGBUILD.prev")" == $'pkgname=demo\npkgver=0.9' ]] ||
    fail "PKGBUILD.prev was not restored over a link"
[[ "$(<"$outside")" == secret ]] || fail "recover wrote through a linked destination"
saved_dirs=("$aur"/.aurgen-recover-saved.*)
[[ ${#saved_dirs[@]} -eq 1 && -d "${saved_dirs[0]}" ]] || fail "recover did not keep the newer files in one directory" "$tmp/newer.out"
saved_dir="${saved_dirs[0]}"
[[ "$(<"$saved_dir/PKGBUILD")" == $'pkgname=demo\npkgver=2.0' ]] || fail "the newer PKGBUILD was not saved" "$tmp/newer.out"
[[ -L "$saved_dir/PKGBUILD.prev" && "$(readlink "$saved_dir/PKGBUILD.prev")" == "$outside" ]] ||
    fail "the linked PKGBUILD.prev was not saved as a link" "$tmp/newer.out"
[[ ! -e "$saved_dir/.SRCINFO" ]] || fail "an unchanged .SRCINFO was saved"
grep -Fq "Saved 2 file(s) that differed from the backup in $saved_dir" "$tmp/newer.out" ||
    fail "recover did not name the saved files' directory" "$tmp/newer.out"
if compgen -G "$aur/.aurgen-recovery.*" >/dev/null; then
    fail "recover left the recovery directory beside newer files" "$tmp/newer.out"
fi

# 11. A symlinked aur/ is refused.
linked="$tmp/linked"
new_repo "$linked" linked
mkdir -p "$tmp/elsewhere/.aurgen-recovery.L1"
printf 'pkgname=x\n' > "$tmp/elsewhere/.aurgen-recovery.L1/PKGBUILD"
ln -s "$tmp/elsewhere" "$linked/aur"
run_recover linked "$linked"
(( rc == 1 )) || fail "recover accepted a symlinked aur/" "$tmp/linked.out"
grep -Fq "Unsafe published output directory" "$tmp/linked.out" || fail "symlinked aur/ refusal missing" "$tmp/linked.out"
[[ -d "$tmp/elsewhere/.aurgen-recovery.L1" && ! -e "$tmp/elsewhere/PKGBUILD" ]] ||
    fail "recover restored through a symlinked aur/"

printf 'PASS: recover restores interrupted-run backups\n'
