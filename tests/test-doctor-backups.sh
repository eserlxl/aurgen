#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# doctor reports aur/.aurgen-recovery.* and .aur-init-backup.* directories that an
# interrupted run left behind, without creating aur/ or a lock file.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-doctor-backups.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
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
unset RELEASE AURGEN_LIB_DIR AURGEN_CONFIG_FILE AURGEN_JSON AURGEN_DOCTOR_ONLINE AURGEN_CONFIG_ACTION \
    AUR_REPO_DIR AUR_DIR OUT_DIR GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN ALLOW_DIRTY COLOR NO_COLOR CI DEBUG_LEVEL

fail() {
    printf '%s\n' "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat "$2"
    fi
    exit 1
}

base_bin="$tmp/base-bin"
mkdir -p "$base_bin"
for tool in bash git getopt awk tr sed grep find basename dirname realpath mkdir rm cp mv cat chmod env cut sort tail head flock; do
    tool_path="$(command -v "$tool" || true)"
    [[ -n "$tool_path" ]] || fail "required host helper missing: $tool"
    ln -sf "$tool_path" "$base_bin/$tool"
done
for fake in curl jq makepkg updpkgsums gh shellcheck namcap bwrap; do
    printf '#!/bin/bash\nexit 0\n' > "$base_bin/$fake"
    chmod +x "$base_bin/$fake"
done
cat > "$base_bin/gpg" <<'EOF'
#!/bin/bash
if [[ "$*" == *"--list-secret-keys"* ]]; then
    printf 'sec:u:4096:1:%s:1700000000:::u:::scESC:\n' 0123456789ABCDEF01234567
    printf 'fpr:::::::::%s:\n' 0123456789ABCDEF0123456789ABCDEF01234567
    printf 'uid:u::::1700000000::0::Tester <test@example.com>::::::::::\n'
fi
exit 0
EOF
chmod +x "$base_bin/gpg"

repo="$tmp/repo"
mkdir -p "$repo/bin" "$repo/aur"
printf '#!/bin/bash\necho ok\n' > "$repo/bin/demo"
chmod +x "$repo/bin/demo"
printf '1.0\n' > "$repo/VERSION"
printf 'A demo tool.\n' > "$repo/README.md"
printf 'SPDX-License-Identifier: MIT\n' > "$repo/LICENSE"
cat > "$repo/aur/aurgen.install.yaml" <<'EOF'
package:
  name: demo
  gpg_key: 0123456789ABCDEF0123456789ABCDEF01234567
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: []
EOF
git -C "$repo" init -q -b main
git -C "$repo" config user.name "Tester"
git -C "$repo" config user.email "test@example.com"
git -C "$repo" remote add origin "https://github.com/example/demo.git"
git -C "$repo" add -A
git -C "$repo" commit -q -m init

aur_root="$XDG_DATA_HOME/aurgen/aur"
mkdir -p "$aur_root/demo"
git -C "$aur_root/demo" init -q
git -C "$aur_root/demo" remote add origin "ssh://aur@aur.archlinux.org/demo.git"

# Usage: run_doctor <name> [extra aurgen args...]; sets doctor_rc.
run_doctor() {
    local name="$1"
    shift
    doctor_rc=0
    (cd "$repo" && PATH="$base_bin" "$ROOT/bin/aurgen" "$@" doctor) >|"$tmp/$name.out" 2>|"$tmp/$name.err" || doctor_rc=$?
}

# 1. A clean fixture prints no Leftover backups line.
run_doctor clean -n
(( doctor_rc == 0 )) || fail "doctor failed on the clean fixture" "$tmp/clean.out"
if grep -Fq "Leftover backups" "$tmp/clean.out"; then
    fail "clean fixture reported leftover backups" "$tmp/clean.out"
fi
clean_next="$(grep '^Next: ' "$tmp/clean.out")" || fail "clean fixture has no Next: line" "$tmp/clean.out"

# 2. A manual-upload directory alone changes nothing.
mkdir -p "$repo/aur/.aurgen-upload.Z"
printf 'archive\n' > "$repo/aur/.aurgen-upload.Z/demo-1.0.tar.gz"
run_doctor upload -n
(( doctor_rc == 0 )) || fail "doctor failed with only an upload directory" "$tmp/upload.out"
cmp -s "$tmp/clean.out" "$tmp/upload.out" || fail "an .aurgen-upload.* directory changed doctor output" "$tmp/upload.out"

# 3. A recovery directory and an aur-init backup each give one warning.
recovery="$repo/aur/.aurgen-recovery.X"
mkdir -p "$recovery/prev" "$recovery/assets"
printf 'pkgname=demo\n' > "$recovery/PKGBUILD"
printf 'pkgname=demo\n' > "$recovery/prev/PKGBUILD.prev"
printf 'archive\n' > "$recovery/assets/demo-1.0.tar.gz"
printf 'sig\n' > "$recovery/assets/demo-1.0.tar.gz.sig"
init_backup="$aur_root/.aur-init-backup.Y"
mkdir -p "$init_backup/demo/.git"
# A symlinked lookalike is not a backup doctor should describe.
ln -s "$recovery" "$repo/aur/.aurgen-recovery.link"
ln -s "$init_backup" "$aur_root/.aur-init-backup.link"

run_doctor leftover -n
(( doctor_rc == 0 )) || fail "leftover backups changed doctor's exit status" "$tmp/leftover.out"
[[ "$(grep -c '\[WARN\] Leftover backups:' "$tmp/leftover.out")" == 2 ]] || fail "expected two Leftover backups warnings" "$tmp/leftover.out"
grep -F '[WARN] Leftover backups:' "$tmp/leftover.out" | grep -F "$recovery holds PKGBUILD, prev/ (PKGBUILD.prev), assets/ (demo-1.0.tar.gz demo-1.0.tar.gz.sig)" >/dev/null ||
    fail "recovery warning does not name the path and its files" "$tmp/leftover.out"
grep -F '[WARN] Leftover backups:' "$tmp/leftover.out" | grep -F "$init_backup holds the old AUR clone demo" >/dev/null ||
    fail "aur-init warning does not name the backup and its clone" "$tmp/leftover.out"
grep -Fq "then remove $recovery" "$tmp/leftover.out" || fail "missing recovery hint" "$tmp/leftover.out"
grep -Fq "then remove $init_backup" "$tmp/leftover.out" || fail "missing aur-init backup hint" "$tmp/leftover.out"
if grep -Fq ".link" "$tmp/leftover.out"; then
    fail "doctor reported a symlinked backup" "$tmp/leftover.out"
fi
grep -Fxq "$clean_next" "$tmp/leftover.out" || fail "Next: line changed" "$tmp/leftover.out"
grep -Fq "Result: ready with warnings." "$tmp/leftover.out" || fail "leftover backups should be warnings" "$tmp/leftover.out"
[[ ! -e "$repo/aur/.aurgen.lock" ]] || fail "doctor created aur/.aurgen.lock"

run_doctor leftover-json --json
(( doctor_rc == 0 )) || fail "--json doctor failed with leftover backups" "$tmp/leftover-json.out"
json_rows="$(grep -o '"level": "WARN", "label": "Leftover backups", "detail": "[^"]*", "hints": \["Compare[^"]*then remove [^"]*"\]' "$tmp/leftover-json.out")"
[[ "$(wc -l <<< "$json_rows")" == 2 ]] || fail "--json should list two Leftover backups checks with hints" "$tmp/leftover-json.out"
grep -Fq "$recovery" <<< "$json_rows" || fail "--json misses the recovery directory" "$tmp/leftover-json.out"
grep -Fq "$init_backup" <<< "$json_rows" || fail "--json misses the aur-init backup" "$tmp/leftover-json.out"

# 4. While a run holds aur/.aurgen.lock, its recovery directory is in use, not left over.
exec {held_fd}>>"$repo/aur/.aurgen.lock"
flock -n "$held_fd" || fail "could not take the test lock"
run_doctor locked -n
exec {held_fd}>&-
(( doctor_rc == 0 )) || fail "doctor failed while a run held the lock" "$tmp/locked.out"
grep -F '[INFO] Leftover backups:' "$tmp/locked.out" | grep -F "$recovery is in use" >/dev/null ||
    fail "an active run's recovery directory should be INFO" "$tmp/locked.out"
[[ "$(grep -c '\[WARN\] Leftover backups:' "$tmp/locked.out")" == 1 ]] || fail "the aur-init backup should still warn under a held lock" "$tmp/locked.out"
# An unheld lock left on disk does not hide the warning.
run_doctor unlocked -n
[[ "$(grep -c '\[WARN\] Leftover backups:' "$tmp/unlocked.out")" == 2 ]] || fail "an unheld lock hid a leftover backup" "$tmp/unlocked.out"
rm -f "$repo/aur/.aurgen.lock"

# 5. doctor reports an aur-init backup without creating a missing aur/.
bare="$tmp/bare"
mkdir -p "$bare"
git -C "$bare" init -q -b main
git -C "$bare" remote add origin "https://github.com/example/bare.git"
(cd "$bare" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/bare.out" 2>|"$tmp/bare.err" || true
grep -F '[WARN] Leftover backups:' "$tmp/bare.out" | grep -F "$init_backup" >/dev/null ||
    fail "aur-init backup not reported in a project without aur/" "$tmp/bare.out"
[[ ! -e "$bare/aur" ]] || fail "doctor created aur/ in a project without one"

printf 'PASS: doctor leftover backups\n'
