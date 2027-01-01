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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-doctor.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
ks_pid=""
cleanup() {
    if [[ -n "$ks_pid" ]]; then
        kill "$ks_pid" 2>/dev/null || true
        wait "$ks_pid" 2>/dev/null || true
    fi
    local gpg_dir
    for gpg_dir in "$tmp/gnupg-signer" "$tmp/gnupg-verifier" "$tmp/gnupg-noexec-unk"; do
        [[ -d "$gpg_dir" ]] && gpgconf --homedir "$gpg_dir" --kill all >/dev/null 2>&1 || true
    done
    rm -rf "$tmp"
}
trap cleanup EXIT
# Git's setup trace names physical directories, while TMPDIR may hold a symlink or a
# redundant slash. Keep tmp unchanged until the path resolves, so cleanup can remove it.
physical_tmp="$(realpath -e -- "$tmp")" && [[ -n "$physical_tmp" && -d "$physical_tmp" ]] \
    || { echo "could not resolve the scratch directory $tmp" >&2; exit 1; }
tmp="$physical_tmp"

export HOME="$tmp/home"
export XDG_CONFIG_HOME="$tmp/config"
export XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
export GNUPGHOME="$tmp/gnupg"
export AURGEN_LOG="$tmp/aurgen.log"
export AURGEN_ERROR_LOG="$tmp/aurgen-error.log"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
mkdir -m 700 "$GNUPGHOME"
unset GIT_CONFIG GIT_CONFIG_SYSTEM GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CHROOT_DIR AURGEN_CONFIG_FILE AURGEN_MAKEPKG_FLAGS AURGEN_NOCHECK AURGEN_JSON AURGEN_STATUS_DIFF AURGEN_CONFIG_ACTION AURGEN_DOCTOR_ONLINE \
    GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT ALLOW_DIRTY SOURCE_DATE_EPOCH nocheck build_only COLOR NO_COLOR CI DEBUG_LEVEL \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO \
    AURGEN_TEST_DESC AURGEN_TEST_GH_DESC \
    PKG_NAME PKG_DESCRIPTION PKG_GPG_KEY PKG_INSTALL PKG_CHECK PKG_SOURCE \
    PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS \
    PKG_DEPENDS PKG_OPTDEPENDS PKG_MAKEDEPENDS PKG_CONFLICTS PKG_PROVIDES \
    PKG_BACKUP PKG_ARCH PKG_LICENSE PKG_INSTALL_VARS PKG_POST_PACKAGE PKG_KEEP \
    PROJECT_ROOT

fail() {
    printf '%s\n' "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat "$2"
    fi
    exit 1
}

origin_credential=synthetic-origin-token
assert_origin_redacted() {
    if grep -Fq -- "$origin_credential" "$@"; then
        fail "doctor exposed the origin credential in $*"
    fi
}

# 1. Library execution guard
if bash "$ROOT/lib/modes/doctor.sh" >|"$tmp/guard.out" 2>|"$tmp/guard.err"; then
    fail "direct execution of lib/modes/doctor.sh should fail"
fi
grep -Fq 'must be sourced, not executed' "$tmp/guard.err" || fail "missing guard message" "$tmp/guard.err"

# Controlled PATH with minimal base tools + stubs (works on Arch and minimal CI).
base_bin="$tmp/base-bin"
mkdir -p "$base_bin"
for tool in bash git getopt awk tr sed grep find basename dirname realpath mkdir rm cp mv cat chmod env cut sort tail head perl; do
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
if [[ "$1" == --detach-sign ]]; then
    while (( $# > 1 )) && [[ "$1" != --output ]]; do shift; done
    [[ "$1" == --output ]] || exit 1
    printf 'signature bytes\n' >| "$2"
    exit
fi
if [[ "$*" == *--verify* && -n "${DOCTOR_TAG_STATUS:-}" ]]; then
    cat >/dev/null
    fpr=0123456789ABCDEF0123456789ABCDEF01234567
    printf '[GNUPG:] NEWSIG\n'
    if [[ "$DOCTOR_TAG_STATUS" != VALIDSIG ]]; then
        printf '[GNUPG:] %s %s\n' "$DOCTOR_TAG_STATUS" "${fpr: -16}"
        exit 1
    fi
    printf '[GNUPG:] GOODSIG %s Tester\n' "${fpr: -16}"
    printf '[GNUPG:] VALIDSIG %s 2025-01-01 1735689600 0 4 0 1 10 00 %s\n' "$fpr" "$fpr"
    exit 0
fi
if [[ "$*" == *"--list-secret-keys"* ]]; then
    if [[ -n "${DOCTOR_TEST_GPG_FPR:-}" ]]; then
        printf 'sec:u:4096:1:%s:1700000000:::u:::scESC:\n' "${DOCTOR_TEST_GPG_FPR: -16}"
        printf 'fpr:::::::::%s:\n' "$DOCTOR_TEST_GPG_FPR"
        printf 'uid:u::::1700000000::0::Tester <test@example.com>::::::::::\n'
    fi
    exit 0
fi
exit 0
EOF
chmod +x "$base_bin/gpg"

# --usage and option rejections
usage_out="$("$ROOT/bin/aurgen" --usage 2>&1)" || fail "--usage failed"
grep -Fq "doctor" <<< "$usage_out" || fail "--usage does not list doctor" "$usage_out"
# Each refusal runs from a scratch repository, never the caller's directory, and must
# print its own text: doctor exits non-zero by itself in an unready directory.
declare -A bad_flag_refusal=(
    [--build-only]="--build-only is only valid with local, aur or git"
    [--diff]="--diff is only valid with aur-status"
    [--deploy]="--deploy is only valid with aur or git"
    [--nocheck]="--nocheck is only valid with local, or aur/git with --build-only"
)
for bad_flag in --build-only --diff --deploy --nocheck; do
    bad_flag_repo="$tmp/bad-flag-repo$bad_flag"
    mkdir -p "$bad_flag_repo"
    git -C "$bad_flag_repo" init -q -b main
    git -C "$bad_flag_repo" remote add origin "https://github.com/example/bad-flag-demo.git"
    if (cd "$bad_flag_repo" && PATH="$base_bin:$PATH" "$ROOT/bin/aurgen" "$bad_flag" doctor) </dev/null >|"$tmp/bad-$bad_flag.out" 2>|"$tmp/bad-$bad_flag.err"; then
        fail "$bad_flag doctor unexpectedly succeeded" "$tmp/bad-$bad_flag.out"
    fi
    grep -Fq -- "${bad_flag_refusal[$bad_flag]}" "$tmp/bad-$bad_flag.err" \
        || fail "$bad_flag doctor refusal missing" "$tmp/bad-$bad_flag.err"
    [[ ! -e "$bad_flag_repo/aur" ]] || fail "$bad_flag doctor refusal created aur/"
done

# 2. Clean ready repository (exits 0, creates nothing in aur/)
ready_repo="$tmp/ready-repo"
mkdir -p "$ready_repo/bin" "$ready_repo/aur"
printf '#!/bin/bash\necho ok\n' > "$ready_repo/bin/demo"
chmod +x "$ready_repo/bin/demo"
printf '1.2.3\n' > "$ready_repo/VERSION"
printf 'A clean demo tool.\n' > "$ready_repo/README.md"
printf 'SPDX-License-Identifier: MIT\n' > "$ready_repo/LICENSE"
cat > "$ready_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  name: ready-demo
  gpg_key: 0123456789ABCDEF0123456789ABCDEF01234567
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: []
EOF
git -C "$ready_repo" init -q -b main
git -C "$ready_repo" config user.name "Tester"
git -C "$ready_repo" config user.email "test@example.com"
git -C "$ready_repo" config commit.gpgsign false
git -C "$ready_repo" remote add origin "https://$origin_credential@github.com/example/ready-demo.git"
git -C "$ready_repo" add -A
git -C "$ready_repo" commit -q -m init

mkdir -p "$XDG_DATA_HOME/aurgen/aur/ready-demo"
git -C "$XDG_DATA_HOME/aurgen/aur/ready-demo" init -q
git -C "$XDG_DATA_HOME/aurgen/aur/ready-demo" remote add origin "ssh://aur@aur.archlinux.org/ready-demo.git"
export DOCTOR_TEST_GPG_FPR="0123456789ABCDEF0123456789ABCDEF01234567"

if ! (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ready.out" 2>|"$tmp/ready.err"; then
    fail "doctor failed on ready repo" "$tmp/ready.out"
fi
assert_origin_redacted "$tmp/ready.out" "$tmp/ready.err"
grep -Eq '\[PASS\] GitHub origin:[[:space:]]+https://github\.com/example/ready-demo\.git$' "$tmp/ready.out" || fail "missing GitHub origin URL" "$tmp/ready.out"
grep -Fq "[PASS] Configuration:" "$tmp/ready.out" || fail "missing Configuration PASS" "$tmp/ready.out"
grep -Fq "[PASS] Version:" "$tmp/ready.out" || fail "missing Version PASS" "$tmp/ready.out"
grep -Fq "[PASS] License:" "$tmp/ready.out" || fail "missing License PASS" "$tmp/ready.out"
grep -Fq "[PASS] GPG signing:" "$tmp/ready.out" || fail "missing GPG signing PASS" "$tmp/ready.out"
grep -Fq "[PASS] AUR clone:" "$tmp/ready.out" || fail "missing AUR clone PASS" "$tmp/ready.out"
grep -Fq "Result: ready." "$tmp/ready.out" || fail "missing ready result" "$tmp/ready.out"
grep -Fxq "Next: aurgen -d local" "$tmp/ready.out" || fail "a configured ready repo should point at aurgen -d local" "$tmp/ready.out"
[[ ! -e "$ready_repo/aur/.gitignore" && ! -e "$ready_repo/aur/PKGBUILD.0" && ! -e "$ready_repo/aur/aurgen.install.yaml.example" ]] || fail "doctor mutated ready_repo/aur/"
[[ -z "$(git -C "$ready_repo" status --porcelain)" ]] || fail "doctor dirtied ready_repo"

(cd "$ready_repo" && unset AURGEN_LOG AURGEN_ERROR_LOG &&
    XDG_STATE_HOME="$tmp/unused-state" PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/no-state.out" 2>&1 ||
    fail "doctor needed a log directory" "$tmp/no-state.out"
[[ ! -e "$tmp/unused-state" ]] || fail "doctor created a log directory"

# Missing and stale generated templates use the current package.check in memory.
ct="$tmp/config-target"
cp -a "$ready_repo" "$ct"
printf 'all:\n\t@true\n' > "$ct/Makefile"
git -C "$ct" add Makefile
git -C "$ct" commit -q -m makefile
# A signed-tag checkout is named after the package, not after the GitHub repository.
printf 'package:\n  name: other-name\n  source: signed-tag\n  check: make test\n' > "$ct/aur/aurgen.install.yaml"
if (cd "$ct" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/signed-target.out" 2>&1 ||
    ! grep -Eq '\[FAIL\].*Check target:.*make test' "$tmp/signed-target.out"; then
    fail "doctor missed package.check of a signed-tag package" "$tmp/signed-target.out"
fi
printf 'package:\n  source: archive\n  check: make test\n' > "$ct/aur/aurgen.install.yaml"
if (cd "$ct" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/missing.out" 2>&1 ||
    ! grep -Eq '\[FAIL\].*Check target:.*make test' "$tmp/missing.out"; then
    fail "doctor missed package.check before generation" "$tmp/missing.out"
fi
[[ ! -e "$ct/aur/PKGBUILD.0" && ! -e "$ct/aur/.PKGBUILD.0.stamp" ]] || fail "doctor generated a template"
printf 'check() {\n  cd "$srcdir/$pkgname-$pkgver"\n  make test\n}\n' > "$ct/aur/PKGBUILD.0"
: > "$ct/aur/.PKGBUILD.0.stamp"
sed -i 's/check: make test/check: false/' "$ct/aur/aurgen.install.yaml"
(cd "$ct" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/stale.out" 2>&1 ||
    fail "doctor checked a stale target after check: false" "$tmp/stale.out"
grep -q 'make test' "$ct/aur/PKGBUILD.0" && [[ ! -s "$ct/aur/.PKGBUILD.0.stamp" ]] || fail "doctor refreshed the template"

# Git's setup trace records the working directories doctor actually inspected.
unrelated="$XDG_DATA_HOME/aurgen/unrelated"
git init -q "$unrelated" || fail "could not create unrelated repository"
ln -s ../unrelated "$XDG_DATA_HOME/aurgen/aur/clone-alias"
# The control proves a Git command there is recorded under the path the loop looks for.
GIT_TRACE_SETUP="$tmp/unrelated.trace" git -C "$unrelated" status >/dev/null || fail "could not trace the unrelated repository"
grep -Fq "$unrelated" "$tmp/unrelated.trace" || fail "the setup trace names the unrelated repository by another path" "$tmp/unrelated.trace"
for name in ../unrelated clone-alias; do
    printf 'package:\n  name: %s\n' "$name" >| "$tmp/clone-name.yaml"
    : >| "$tmp/clone.trace"
    if (cd "$ready_repo" && PATH="$base_bin" GIT_TRACE_SETUP="$tmp/clone.trace" "$ROOT/bin/aurgen" -n -c "$tmp/clone-name.yaml" doctor) >|"$tmp/clone-name.out" 2>|"$tmp/clone-name.err"; then
        fail "doctor accepted clone name $name" "$tmp/clone-name.out"
    fi
    if [[ "$name" == ../unrelated ]]; then
        grep -Eq 'AUR clone:[[:space:]]+skipped \(invalid package name\)' "$tmp/clone-name.out" || fail "doctor did not skip the traversal name" "$tmp/clone-name.out"
    else
        grep -Eq '\[FAIL\][[:space:]]+AUR clone:.*symlink' "$tmp/clone-name.out" || fail "doctor did not report the clone symlink" "$tmp/clone-name.out"
    fi
    grep -Fq "$ready_repo" "$tmp/clone.trace" || fail "the setup trace did not record doctor's Git commands" "$tmp/clone.trace"
    if grep -Fq "$unrelated" "$tmp/clone.trace"; then
        fail "doctor inspected the unrelated repository through $name" "$tmp/clone.trace"
    fi
done

# 3. Fresh empty repo without aur/, VERSION, LICENSE, README, GPG key (exits 0 with warnings, creates no aur/)
fresh_repo="$tmp/fresh-repo"
mkdir -p "$fresh_repo"
git -C "$fresh_repo" init -q -b main
git -C "$fresh_repo" config user.name "Tester"
git -C "$fresh_repo" config user.email "test@example.com"
git -C "$fresh_repo" config commit.gpgsign false
git -C "$fresh_repo" remote add origin "https://github.com/example/fresh-demo.git"
unset DOCTOR_TEST_GPG_FPR

if ! (cd "$fresh_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/fresh.out" 2>|"$tmp/fresh.err"; then
    fail "doctor should exit 0 with warnings only" "$tmp/fresh.out"
fi
grep -Fq "[WARN] Configuration:" "$tmp/fresh.out" || fail "missing config WARN on fresh repo" "$tmp/fresh.out"
grep -Fq "aurgen config generate" "$tmp/fresh.out" || fail "missing config generate hint" "$tmp/fresh.out"
grep -Fq "Run 'aurgen config init'" "$tmp/fresh.out" || fail "a fresh repo should be pointed at aurgen config init" "$tmp/fresh.out"
grep -Fxq "Next: aurgen config init" "$tmp/fresh.out" || fail "a fresh repo should name aurgen config init as the next command" "$tmp/fresh.out"
mkdir -p "$fresh_repo/aur" && printf 'pkgname=fresh-demo\n' > "$fresh_repo/aur/PKGBUILD"
(cd "$fresh_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" --json doctor) >|"$tmp/fresh-import.json" 2>|"$tmp/fresh-import.err" || true
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["next"] == "aurgen config import", d["next"]' "$tmp/fresh-import.json" || fail "an aur/PKGBUILD without config should name aurgen config import as next in --json" "$tmp/fresh-import.json"
rm -rf "$fresh_repo/aur"
# aur/PKGBUILD next to a config without package: (config generate) still needs config import.
mkdir -p "$fresh_repo/aur" && printf 'pkgname=fresh-demo\n' > "$fresh_repo/aur/PKGBUILD"
printf 'aur_integration:\n  auto_push: false\n' > "$fresh_repo/aur/aurgen.install.yaml"
(cd "$fresh_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/fresh-unimported.out" 2>|"$tmp/fresh-unimported.err" || true
grep -Fxq "Next: aurgen config import" "$tmp/fresh-unimported.out" || fail "an unimported aur/PKGBUILD should name aurgen config import as next" "$tmp/fresh-unimported.out"
rm -rf "$fresh_repo/aur"
# aurgen's own output: a build run writes the default config (package: commented out)
# and leaves PKGBUILD.0 and its stamp beside the generated aur/PKGBUILD. That recipe
# needs no import; importing it would pin a -git name into package:.
for marker in PKGBUILD.0 .PKGBUILD.0.stamp; do
    (cd "$fresh_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n config generate) >|"$tmp/fresh-gen.out" 2>&1 || fail "config generate failed" "$tmp/fresh-gen.out"
    grep -Eq '^package:' "$fresh_repo/aur/aurgen.install.yaml" && fail "the default config should keep package: commented out" "$fresh_repo/aur/aurgen.install.yaml"
    printf 'pkgname=fresh-demo-git\n' > "$fresh_repo/aur/PKGBUILD"
    : > "$fresh_repo/aur/$marker"
    (cd "$fresh_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/fresh-generated.out" 2>|"$tmp/fresh-generated.err" || true
    grep -Fxq "Next: aurgen -d local" "$tmp/fresh-generated.out" || fail "a generated aur/PKGBUILD ($marker) should name aurgen -d local as next" "$tmp/fresh-generated.out"
    rm -rf "$fresh_repo/aur"
done
# Generated with another -c config: no default config file, but PKGBUILD.0 or its
# stamp marks aur/PKGBUILD as aurgen's output, so the Configuration check must not
# call it unimported or suggest config import.
for marker in PKGBUILD.0 .PKGBUILD.0.stamp; do
    mkdir -p "$fresh_repo/aur" && printf 'pkgname=fresh-demo-git\n' > "$fresh_repo/aur/PKGBUILD"
    : > "$fresh_repo/aur/$marker"
    (cd "$fresh_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/fresh-altcfg.out" 2>|"$tmp/fresh-altcfg.err" || true
    grep -Fq "unimported aur/PKGBUILD" "$tmp/fresh-altcfg.out" && fail "a generated aur/PKGBUILD ($marker) without a config should not be reported as unimported" "$tmp/fresh-altcfg.out"
    grep -Fq "config import" "$tmp/fresh-altcfg.out" && fail "a generated aur/PKGBUILD ($marker) without a config should not get a config import hint" "$tmp/fresh-altcfg.out"
    grep -Eq '\[INFO\] Configuration: +generated default' "$tmp/fresh-altcfg.out" || fail "a generated aur/PKGBUILD ($marker) without a config should be reported as the generated default" "$tmp/fresh-altcfg.out"
    grep -Fxq "Next: aurgen -d local" "$tmp/fresh-altcfg.out" || fail "a generated aur/PKGBUILD ($marker) without a config should name aurgen -d local as next" "$tmp/fresh-altcfg.out"
    rm -rf "$fresh_repo/aur"
done
grep -Fq "[WARN] Version:" "$tmp/fresh.out" || fail "missing version WARN" "$tmp/fresh.out"
grep -Fq "[WARN] License:" "$tmp/fresh.out" || fail "missing license WARN" "$tmp/fresh.out"
grep -Fq "[WARN] GPG signing:" "$tmp/fresh.out" || fail "missing GPG signing WARN" "$tmp/fresh.out"
grep -Fq "Result: ready with warnings." "$tmp/fresh.out" || fail "missing ready-with-warnings result" "$tmp/fresh.out"
[[ ! -e "$fresh_repo/aur" ]] || fail "doctor created aur/ directory"

# 4. Unimported hand-written aur/PKGBUILD triggers migration warning without auto-importing
import_repo="$tmp/import-repo"
mkdir -p "$import_repo/aur"
printf 'pkgname=hand\npkgver=1.0.0\npkgrel=1\n' > "$import_repo/aur/PKGBUILD"
cp "$import_repo/aur/PKGBUILD" "$tmp/PKGBUILD.before"
git -C "$import_repo" init -q -b main
git -C "$import_repo" remote add origin "https://github.com/example/hand.git"

if ! (cd "$import_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/import.out" 2>|"$tmp/import.err"; then
    fail "doctor failed on unimported PKGBUILD repo" "$tmp/import.out"
fi
grep -Fq "unimported aur/PKGBUILD" "$tmp/import.out" || fail "missing unimported PKGBUILD warning" "$tmp/import.out"
grep -Fq "aurgen config import" "$tmp/import.out" || fail "missing config import hint" "$tmp/import.out"
[[ ! -e "$import_repo/aur/aurgen.install.yaml" ]] || fail "doctor auto-imported config"
cmp -s "$tmp/PKGBUILD.before" "$import_repo/aur/PKGBUILD" || fail "doctor modified aur/PKGBUILD"

# 5. Missing required tool (updpkgsums) exits 1 with pacman hint
no_upd_bin="$tmp/no-upd-bin"
cp -a "$base_bin" "$no_upd_bin"
rm -f "$no_upd_bin/updpkgsums"
if (cd "$ready_repo" && PATH="$no_upd_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/noupd.out" 2>|"$tmp/noupd.err"; then
    fail "doctor should fail when updpkgsums is missing" "$tmp/noupd.out"
fi
grep -Fq "[FAIL] updpkgsums:" "$tmp/noupd.out" || fail "missing updpkgsums FAIL" "$tmp/noupd.out"
grep -Fq "sudo pacman -S pacman-contrib" "$tmp/noupd.out" || fail "missing pacman-contrib hint" "$tmp/noupd.out"

# 5b. Missing bubblewrap stays optional but names PKGBUILD import among its uses
no_bwrap_bin="$tmp/no-bwrap-bin"
cp -a "$base_bin" "$no_bwrap_bin"
rm -f "$no_bwrap_bin/bwrap"
(cd "$ready_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$no_bwrap_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/nobwrap.out" 2>|"$tmp/nobwrap.err" ||
    fail "doctor failed when only the optional bwrap is missing" "$tmp/nobwrap.out"
grep -E '\[INFO\][[:space:]]+bwrap:.*PKGBUILD import.*sudo pacman -S bubblewrap' "$tmp/nobwrap.out" >/dev/null ||
    fail "doctor did not name PKGBUILD import as a bwrap use" "$tmp/nobwrap.out"

# 6. Non-git directory, missing origin, and non-GitHub origin all exit 1 without mutating
non_git="$tmp/non-git"
mkdir -p "$non_git"
if (cd "$non_git" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/nongit.out" 2>|"$tmp/nongit.err"; then
    fail "doctor should exit 1 outside a git repo" "$tmp/nongit.out"
fi
grep -Fq "[FAIL] Git repository:" "$tmp/nongit.out" || fail "missing non-git FAIL" "$tmp/nongit.out"

no_origin="$tmp/no-origin"
mkdir -p "$no_origin"
git -C "$no_origin" init -q -b main
if (cd "$no_origin" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/noorigin.out" 2>|"$tmp/noorigin.err"; then
    fail "doctor should exit 1 without origin" "$tmp/noorigin.out"
fi
grep -Fq "[FAIL] GitHub origin:" "$tmp/noorigin.out" || fail "missing no-origin FAIL" "$tmp/noorigin.out"

gitlab_repo="$tmp/gitlab-repo"
mkdir -p "$gitlab_repo"
git -C "$gitlab_repo" init -q -b main
git -C "$gitlab_repo" remote add origin "$origin_credential@gitlab.com:demo.git#${origin_credential}-fragment"
if (cd "$gitlab_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/gitlab.out" 2>|"$tmp/gitlab.err"; then
    fail "doctor should exit 1 for non-GitHub origin" "$tmp/gitlab.out"
fi
assert_origin_redacted "$tmp/gitlab.out" "$tmp/gitlab.err"
grep -Fq "non-GitHub URL: gitlab.com:demo.git" "$tmp/gitlab.out" || fail "missing non-GitHub FAIL detail" "$tmp/gitlab.out"

# Helper addresses may be nested URLs or private transport-specific arguments.
check_helper_origin() {
    git -C "$gitlab_repo" remote set-url origin "$1"
    if (cd "$gitlab_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" --json doctor) >|"$tmp/helper.json" 2>|"$tmp/helper.err"; then
        fail "doctor accepted a remote helper origin"
    fi
    assert_origin_redacted "$tmp/helper.json" "$tmp/helper.err"
    python3 - "$tmp/helper.json" "$2" "$3" <<'PY' || fail "incorrect doctor details for remote helper"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    details = {check["label"]: check["detail"] for check in json.load(fh)["checks"]}
assert details["GitHub origin"] == "non-GitHub URL: " + sys.argv[2]
assert details["Package name"] == sys.argv[3]
PY
}
check_helper_origin "hg::https://${origin_credential}-user:${origin_credential}-pass@gitlab.com/group/demo.git?token=${origin_credential}-query" \
    'hg::https://gitlab.com/group/demo.git' demo
check_helper_origin "custom::private/${origin_credential}-helper" '<redacted>' gitlab-repo
[[ ! -e "$gitlab_repo/aur" ]] || fail "doctor created aur/ on non-GitHub failure"

# GitHub's ssh.github.com host is a GitHub origin for doctor too.
ssh_repo="$tmp/ssh-repo"
mkdir -p "$ssh_repo"
git -C "$ssh_repo" init -q -b main
git -C "$ssh_repo" remote add origin "git@ssh.github.com:example/demo.git"
(cd "$ssh_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ssh.out" 2>|"$tmp/ssh.err" || true
if grep -Fq "[FAIL] GitHub origin:" "$tmp/ssh.out"; then
    fail "doctor refused an ssh.github.com origin" "$tmp/ssh.out"
fi
grep -Eq '\[PASS\][[:space:]]+GitHub origin:.*ssh\.github\.com' "$tmp/ssh.out" || fail "doctor did not accept the ssh.github.com origin" "$tmp/ssh.out"
git -C "$ssh_repo" remote set-url origin "ssh://git@github.com/example/demo.git"
(cd "$ssh_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ssh-uri.out" 2>|"$tmp/ssh-uri.err" || true
grep -Eq '\[PASS\][[:space:]]+GitHub origin:[[:space:]]+ssh://github\.com/example/demo\.git$' "$tmp/ssh-uri.out" || fail "doctor refused ssh://git@github.com origin" "$tmp/ssh-uri.out"

# An invalid GitHub owner fails unless a valid GH_USER overrides it.
git -C "$ssh_repo" remote set-url origin "https://github.com/bad_owner/demo.git"
if (cd "$ssh_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/bad-owner.out" 2>|"$tmp/bad-owner.err"; then
    fail "doctor accepted invalid GitHub owner bad_owner" "$tmp/bad-owner.out"
fi
grep -Eq "\[FAIL\][[:space:]]+GitHub origin:[[:space:]]+invalid GitHub owner 'bad_owner'" "$tmp/bad-owner.out" \
    || fail "doctor did not report invalid GitHub owner" "$tmp/bad-owner.out"
(cd "$ssh_repo" && GH_USER=good-owner PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/override-owner.out" 2>|"$tmp/override-owner.err" || true
grep -Eq '\[PASS\][[:space:]]+GitHub origin:' "$tmp/override-owner.out" \
    || fail "doctor did not honor valid GH_USER over invalid origin owner" "$tmp/override-owner.out"

# 7. Invalid config, missing -c config, missing install scriptlet, and unmatched gpg_key fail cleanly
bad_cfg="$tmp/bad-cfg.yaml"
printf 'package:\n  unknown_key: bogus\n' > "$bad_cfg"
if (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$bad_cfg" doctor) >|"$tmp/badcfg.out" 2>|"$tmp/badcfg.err"; then
    fail "doctor should exit 1 for invalid config" "$tmp/badcfg.out"
fi
grep -Fq "[FAIL] Configuration:" "$tmp/badcfg.out" || fail "missing invalid config FAIL" "$tmp/badcfg.out"
# The validate hint keeps -c: a bare 'aurgen config validate' checks the default file.
grep -Fq "Run 'aurgen -c $(printf '%q' "$bad_cfg") config validate' for details" "$tmp/badcfg.out" \
    || fail "doctor -c dropped the config from the config validate hint" "$tmp/badcfg.out"

# With debug logging on, the hint is still the error line, not the loader's [DEBUG] line.
epoch_cfg="$tmp/epoch-cfg.yaml"
printf 'package:\n  epoch: 0\n' > "$epoch_cfg"
(cd "$ready_repo" && PATH="$base_bin" DEBUG_LEVEL=1 "$ROOT/bin/aurgen" -n -c "$epoch_cfg" doctor) >|"$tmp/dbgcfg.out" 2>|"$tmp/dbgcfg.err" || true
grep -Fq "Invalid package.epoch '0'" "$tmp/dbgcfg.out" || fail "doctor hint did not name the epoch error under DEBUG_LEVEL=1" "$tmp/dbgcfg.out"
# Parser messages carry no [ERROR] prefix; the hint must still be that message.
(cd "$ready_repo" && PATH="$base_bin" DEBUG_LEVEL=1 "$ROOT/bin/aurgen" -n -c "$bad_cfg" doctor) >|"$tmp/dbgkey.out" 2>|"$tmp/dbgkey.err" || true
grep -Fq "unknown_key" "$tmp/dbgkey.out" || fail "doctor hint did not name the unknown key under DEBUG_LEVEL=1" "$tmp/dbgkey.out"

if (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$tmp/does-not-exist.yaml" doctor) >|"$tmp/misscfg.out" 2>|"$tmp/misscfg.err"; then
    fail "doctor should exit 1 for missing -c config" "$tmp/misscfg.out"
fi
grep -Fq "file not found:" "$tmp/misscfg.out" || fail "missing -c not found FAIL" "$tmp/misscfg.out"

bad_inst="$tmp/bad-inst.yaml"
printf 'package:\n  install: missing.install\n  source: archive\n' > "$bad_inst"
if (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$bad_inst" doctor) >|"$tmp/badinst.out" 2>|"$tmp/badinst.err"; then
    fail "doctor should exit 1 for missing install scriptlet" "$tmp/badinst.out"
fi
grep -Fq "[FAIL] Install scriptlet:" "$tmp/badinst.out" || fail "missing install scriptlet FAIL" "$tmp/badinst.out"

gen_inst="$tmp/gen-inst.yaml"
cat > "$gen_inst" <<'EOF'
package:
  name: ready-demo
  gpg_key: 0123456789ABCDEF0123456789ABCDEF01234567
  install: custom.install
  install_messages:
    post_install:
      - "Configured post-install message"
EOF
if ! (cd "$ready_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$gen_inst" doctor) >|"$tmp/geninst.out" 2>|"$tmp/geninst.err"; then
    fail "doctor rejected a missing package.install that will be generated from install_messages" "$tmp/geninst.out"
fi
grep -Fq "aur/custom.install is missing; aurgen generates ready-demo.install" "$tmp/geninst.out" \
    || fail "doctor did not name the scriptlet aurgen generates" "$tmp/geninst.out"
# A run keeps a valid hand-written PKGBUILD.0, so nothing generates the missing scriptlet.
[[ ! -e "$ready_repo/aur/PKGBUILD.0" && ! -e "$ready_repo/aur/.PKGBUILD.0.stamp" ]] || fail "the ready project already has a template"
cat > "$ready_repo/aur/PKGBUILD.0" <<'EOF'
pkgname=ready-demo
pkgver=1.0.0
pkgrel=1
pkgdesc='Hand-written template'
arch=('any')
url="https://github.com/example/ready-demo"
license=('MIT')
source=()
package() { :; }
EOF
if (cd "$ready_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$gen_inst" doctor) >|"$tmp/handinst.out" 2>|"$tmp/handinst.err"; then
    fail "doctor accepted a missing package.install beside a hand-written PKGBUILD.0" "$tmp/handinst.out"
fi
grep -Eq '\[FAIL\] Install scriptlet: +file not found:' "$tmp/handinst.out" \
    || fail "doctor promised a scriptlet that a hand-written PKGBUILD.0 prevents" "$tmp/handinst.out"
rm -f -- "$ready_repo/aur/PKGBUILD.0"

# aur-deploy resolves the scriptlet and refuses one outside the project, so doctor must too.
# A regular scriptlet and a symlink to a file inside the project still pass.
printf 'post_install() { :; }\n' > "$tmp/outside.install"
printf 'post_install() { :; }\n' > "$ready_repo/aur/regular.install"
printf 'post_install() { :; }\n' > "$ready_repo/in-project.install"
ln -s -- "$tmp/outside.install" "$ready_repo/aur/outside.install"
ln -s -- ../in-project.install "$ready_repo/aur/inside.install"
for inst_name in regular inside outside; do
    printf 'package:\n  install: %s.install\n  source: archive\n' "$inst_name" >| "$tmp/inst-$inst_name.yaml"
    inst_rc=0
    (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$tmp/inst-$inst_name.yaml" doctor) \
        >|"$tmp/inst-$inst_name.out" 2>|"$tmp/inst-$inst_name.err" || inst_rc=$?
    if [[ "$inst_name" == outside ]]; then
        (( inst_rc != 0 )) || fail "doctor should exit 1 for an install scriptlet outside the project" "$tmp/inst-$inst_name.out"
        grep -Fq "[FAIL] Install scriptlet:" "$tmp/inst-$inst_name.out" \
            || fail "doctor did not refuse an install scriptlet linked outside the project" "$tmp/inst-$inst_name.out"
        grep -Fq "install file must resolve to a regular file within the project: $ready_repo/aur/outside.install" \
            "$tmp/inst-$inst_name.out" || fail "doctor did not report deploy's refusal of the outside scriptlet" "$tmp/inst-$inst_name.out"
    else
        grep -Fq "[PASS] Install scriptlet:" "$tmp/inst-$inst_name.out" \
            || fail "doctor did not pass the in-project $inst_name install scriptlet" "$tmp/inst-$inst_name.out"
    fi
done
[[ -L "$ready_repo/aur/outside.install" && -f "$tmp/outside.install" ]] || fail "doctor changed the outside install scriptlet link"
rm -f -- "$ready_repo/aur/regular.install" "$ready_repo/aur/outside.install" "$ready_repo/aur/inside.install" \
    "$ready_repo/in-project.install" "$tmp/outside.install"

# aur-deploy refuses an extra file it cannot resolve, so doctor must not call the project ready.
if grep -Fq "AUR extra files" "$tmp/ready.out"; then
    fail "doctor reported AUR extra files without aur_integration.extra_files" "$tmp/ready.out"
fi
extra_cfg="$tmp/extra-cfg.yaml"
printf 'package:\n  name: ready-demo\n  source: archive\naur_integration:\n  extra_files: [fix.patch, missing.patch]\n' > "$extra_cfg"
printf 'patch\n' > "$ready_repo/aur/fix.patch"
extra_rc=0
(cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$extra_cfg" doctor) >|"$tmp/extra.out" 2>|"$tmp/extra.err" || extra_rc=$?
(( extra_rc == 1 )) || fail "doctor should exit 1 for a missing extra file (rc=$extra_rc)" "$tmp/extra.out"
grep -Eq '\[FAIL\][[:space:]]+AUR extra files:.*missing\.patch' "$tmp/extra.out" || fail "missing AUR extra files FAIL naming missing.patch" "$tmp/extra.out"
[[ ! -e "$ready_repo/aur/missing.patch" ]] || fail "doctor created a missing extra file"
extra_json_rc=0
(cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -c "$extra_cfg" --json doctor) >|"$tmp/extra.json" 2>|"$tmp/extra-json.err" || extra_json_rc=$?
(( extra_json_rc == 1 )) || fail "--json doctor should exit 1 for a missing extra file (rc=$extra_json_rc)" "$tmp/extra.json"
python3 - "$tmp/extra.json" <<'PY' || fail "--json doctor did not report the missing extra file" "$tmp/extra.json"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d["ready"] is False, d
assert d["next"] is None, d
checks = [c for c in d["checks"] if c["label"] == "AUR extra files"]
assert len(checks) == 1, checks
assert checks[0]["level"] == "FAIL", checks
assert "missing.patch" in checks[0]["detail"], checks
PY
# An extra file that resolves outside the project is refused by deploy as well.
printf 'outside\n' > "$tmp/outside.patch"
ln -s "$tmp/outside.patch" "$ready_repo/aur/missing.patch"
(cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$extra_cfg" doctor) >|"$tmp/extra-link.out" 2>|"$tmp/extra-link.err" && fail "doctor should exit 1 for an extra file outside the project" "$tmp/extra-link.out"
grep -Eq '\[FAIL\][[:space:]]+AUR extra files:.*within the project.*missing\.patch' "$tmp/extra-link.out" || fail "missing AUR extra files FAIL for an outside symlink" "$tmp/extra-link.out"
rm -f "$ready_repo/aur/missing.patch"
printf 'patch\n' > "$ready_repo/aur/missing.patch"
if ! (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$extra_cfg" doctor) >|"$tmp/extra-ok.out" 2>|"$tmp/extra-ok.err"; then
    fail "doctor should pass once every extra file exists" "$tmp/extra-ok.out"
fi
grep -Eq '\[PASS\][[:space:]]+AUR extra files:[[:space:]]+fix\.patch missing\.patch$' "$tmp/extra-ok.out" || fail "missing AUR extra files PASS listing the names" "$tmp/extra-ok.out"
rm -f "$ready_repo/aur/missing.patch"
# A config doctor already reports as invalid gets no second failure for its extra files.
printf 'package:\n  unknown_key: bogus\naur_integration:\n  extra_files: [missing.patch]\n' > "$tmp/extra-badcfg.yaml"
(cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$tmp/extra-badcfg.yaml" doctor) >|"$tmp/extra-badcfg.out" 2>|"$tmp/extra-badcfg.err" || true
grep -Fq "[FAIL] Configuration:" "$tmp/extra-badcfg.out" || fail "missing invalid config FAIL" "$tmp/extra-badcfg.out"
if grep -Fq "AUR extra files" "$tmp/extra-badcfg.out"; then
    fail "doctor reported extra files for an invalid config" "$tmp/extra-badcfg.out"
fi
# Deploy stops at the first unresolvable file; doctor must name every one before the release.
extra_multi_cfg="$tmp/extra-multi.yaml"
printf 'package:\n  name: ready-demo\n  source: archive\naur_integration:\n  extra_files: [a.patch, b.patch, fix.patch]\n' > "$extra_multi_cfg"
extra_multi_rc=0
(cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$extra_multi_cfg" doctor) >|"$tmp/extra-multi.out" 2>|"$tmp/extra-multi.err" || extra_multi_rc=$?
(( extra_multi_rc == 1 )) || fail "doctor should exit 1 for two missing extra files (rc=$extra_multi_rc)" "$tmp/extra-multi.out"
grep -Eq '\[FAIL\][[:space:]]+AUR extra files:.*/a\.patch' "$tmp/extra-multi.out" || fail "missing AUR extra files FAIL naming a.patch" "$tmp/extra-multi.out"
grep -Eq '\[FAIL\][[:space:]]+AUR extra files:.*/b\.patch' "$tmp/extra-multi.out" || fail "missing AUR extra files FAIL naming b.patch" "$tmp/extra-multi.out"
extra_multi_fails="$(grep -Ec '\[FAIL\][[:space:]]+AUR extra files:' "$tmp/extra-multi.out")" || true
[[ "$extra_multi_fails" == 2 ]] || fail "expected two AUR extra files FAIL lines, got $extra_multi_fails" "$tmp/extra-multi.out"
(cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -c "$extra_multi_cfg" --json doctor) >|"$tmp/extra-multi.json" 2>|"$tmp/extra-multi-json.err" && fail "--json doctor should exit 1 for two missing extra files" "$tmp/extra-multi.json"
python3 - "$tmp/extra-multi.json" <<'PY' || fail "--json doctor did not report both missing extra files" "$tmp/extra-multi.json"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d["ready"] is False, d
checks = [c for c in d["checks"] if c["label"] == "AUR extra files"]
assert [c["level"] for c in checks] == ["FAIL", "FAIL"], checks
assert "/a.patch" in checks[0]["detail"] and "/b.patch" in checks[1]["detail"], checks
PY
printf 'patch\n' > "$ready_repo/aur/a.patch"
printf 'patch\n' > "$ready_repo/aur/b.patch"
if ! (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$extra_multi_cfg" doctor) >|"$tmp/extra-multi-ok.out" 2>|"$tmp/extra-multi-ok.err"; then
    fail "doctor should pass once all three extra files exist" "$tmp/extra-multi-ok.out"
fi
grep -Eq '\[PASS\][[:space:]]+AUR extra files:[[:space:]]+a\.patch b\.patch fix\.patch$' "$tmp/extra-multi-ok.out" || fail "missing AUR extra files PASS listing all three names" "$tmp/extra-multi-ok.out"
rm -f "$ready_repo/aur/a.patch" "$ready_repo/aur/b.patch"
rm -f "$ready_repo/aur/fix.patch" "$tmp/outside.patch"

bad_gpg="$tmp/bad-gpg.yaml"
printf 'package:\n  gpg_key: FFFFFFFFFFFFFFFF\n' > "$bad_gpg"
if (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$bad_gpg" doctor) >|"$tmp/badgpg.out" 2>|"$tmp/badgpg.err"; then
    fail "doctor should exit 1 for unmatched package.gpg_key" "$tmp/badgpg.out"
fi
grep -Fq "[FAIL] GPG signing:" "$tmp/badgpg.out" || fail "missing package.gpg_key FAIL" "$tmp/badgpg.out"

# 8. Minimal config without explicit copy sections omits inactive include/ directory
min_cfg_repo="$tmp/min-cfg-repo"
mkdir -p "$min_cfg_repo/bin" "$min_cfg_repo/include" "$min_cfg_repo/aur"
printf '#!/bin/bash\necho ok\n' > "$min_cfg_repo/bin/min"
printf '/* header */\n' > "$min_cfg_repo/include/min.h"
printf 'package:\n  name: min-demo\n' > "$min_cfg_repo/aur/aurgen.install.yaml"
git -C "$min_cfg_repo" init -q -b main
git -C "$min_cfg_repo" config user.name "Tester"
git -C "$min_cfg_repo" config user.email "test@example.com"
git -C "$min_cfg_repo" config commit.gpgsign false
git -C "$min_cfg_repo" remote add origin "https://github.com/example/min-demo.git"
git -C "$min_cfg_repo" add -A
git -C "$min_cfg_repo" commit -q -m init

export DOCTOR_TEST_GPG_FPR="0123456789ABCDEF0123456789ABCDEF01234567"
if ! (cd "$min_cfg_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/mincfg.out" 2>|"$tmp/mincfg.err"; then
    fail "doctor failed on minimal config repo" "$tmp/mincfg.out"
fi
unset DOCTOR_TEST_GPG_FPR
grep -Eq '\[INFO\][[:space:]]+Copy directories:[[:space:]]+none configured$' "$tmp/mincfg.out" || fail "doctor should report none configured when config has zero copy sections" "$tmp/mincfg.out"
if grep -Eq 'Copy directories:[[:space:]]+present:.*(bin|include)' "$tmp/mincfg.out"; then
    fail "doctor reported unconfigured directories on a zero-copy config" "$tmp/mincfg.out"
fi

# Explicit copy rule limits Copy directories strictly to configured sections and omits unconfigured include/
cat > "$min_cfg_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  name: min-demo
executables:
  source: bin
  destination: usr/bin
  permissions: executable
EOF
(cd "$min_cfg_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor >"$tmp/expcfg.out" 2>"$tmp/expcfg.err") || fail "doctor failed on explicit copy config" "$tmp/expcfg.err"
grep -Eq '\[INFO\][[:space:]]+Copy directories:[[:space:]]+present: bin; absent: none$' "$tmp/expcfg.out" || fail "doctor did not report exact configured copy directory" "$tmp/expcfg.out"

# Invalid config and missing explicit -c skip Copy directories instead of guessing defaults
printf 'bad_section:\n  source: bin\n' > "$min_cfg_repo/aur/aurgen.install.yaml"
if (cd "$min_cfg_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor >"$tmp/badcfg.out" 2>"$tmp/badcfg.err"); then
    fail "doctor should exit non-zero on invalid config"
fi
grep -Fq 'skipped (invalid configuration)' "$tmp/badcfg.out" || fail "doctor fell back to phantom copy directories on invalid config" "$tmp/badcfg.out"
grep -Fq "Run 'aurgen config validate' for details" "$tmp/badcfg.out" \
    || fail "doctor changed the config validate hint without -c" "$tmp/badcfg.out"

if (cd "$min_cfg_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c does-not-exist.yaml doctor >"$tmp/missc.out" 2>"$tmp/missc.err"); then
    fail "doctor should exit non-zero on missing explicit -c config"
fi
grep -Fq 'skipped (configuration file not found)' "$tmp/missc.out" || fail "doctor fell back to phantom copy directories on missing -c config" "$tmp/missc.out"

cat > "$min_cfg_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  name: min-demo
EOF
chmod 000 "$min_cfg_repo/aur/aurgen.install.yaml"
if [[ ! -r "$min_cfg_repo/aur/aurgen.install.yaml" ]]; then
    if (cd "$min_cfg_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor >"$tmp/unreadcfg.out" 2>"$tmp/unreadcfg.err"); then
        chmod 644 "$min_cfg_repo/aur/aurgen.install.yaml"
        fail "doctor should exit non-zero on unreadable config"
    fi
    grep -Eq '\[FAIL\][[:space:]]+Configuration:[[:space:]]+invalid' "$tmp/unreadcfg.out" || {
        chmod 644 "$min_cfg_repo/aur/aurgen.install.yaml"
        fail "doctor did not fail on unreadable config" "$tmp/unreadcfg.out"
    }
    grep -Fq 'not readable' "$tmp/unreadcfg.out" || {
        chmod 644 "$min_cfg_repo/aur/aurgen.install.yaml"
        fail "doctor hint omitted unreadable config reason" "$tmp/unreadcfg.out"
    }
    grep -Fq 'skipped (invalid configuration)' "$tmp/unreadcfg.out" || {
        chmod 644 "$min_cfg_repo/aur/aurgen.install.yaml"
        fail "doctor fell back to copy directories on unreadable config" "$tmp/unreadcfg.out"
    }
fi
chmod 644 "$min_cfg_repo/aur/aurgen.install.yaml"

# 5. AUR clone diagnostics (dirty, unpushed, broken .git, non-git collision) & incomplete aur/PKGBUILD
export DOCTOR_TEST_GPG_FPR="0123456789ABCDEF0123456789ABCDEF01234567"
ready_clone="$XDG_DATA_HOME/aurgen/aur/ready-demo"
aur_upstream="$tmp/aur-upstream.git"
git init --bare -q "$aur_upstream"
git -C "$ready_clone" config user.name "Tester"
git -C "$ready_clone" config user.email "test@example.com"
git -C "$ready_clone" branch -M master
git -C "$ready_clone" remote set-url origin "$aur_upstream"
# Fetch from the local bare repository, but push where aur-push requires: the AUR repository.
git -C "$ready_clone" config remote.origin.pushurl "ssh://aur@aur.archlinux.org/ready-demo.git"
printf 'pkgname=ready-demo\n' > "$ready_clone/PKGBUILD"
git -C "$ready_clone" add PKGBUILD
git -C "$ready_clone" commit -q -m "initial aur"
git -C "$ready_clone" push -q "$aur_upstream" master
git -C "$ready_clone" fetch -q origin
git -C "$ready_clone" branch -q --set-upstream-to=origin/master

# Ahead of upstream (clean clone with unpushed commit)
printf 'pkgname=ready-demo\npkgrel=2\n' > "$ready_clone/PKGBUILD"
git -C "$ready_clone" commit -q -am "local deploy commit"
if ! (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ahead.out" 2>|"$tmp/ahead.err"; then
    fail "doctor should succeed on clean clone with unpushed commits" "$tmp/ahead.out"
fi
grep -Eq '\[INFO\][[:space:]]+AUR clone:.*1 unpushed commit\(s\)' "$tmp/ahead.out" || fail "doctor missing unpushed commit count" "$tmp/ahead.out"
grep -Fq "aurgen aur-push" "$tmp/ahead.out" || fail "doctor missing aur-push hint for unpushed commits" "$tmp/ahead.out"
grep -Fq "aurgen aur-deploy --rollback" "$tmp/ahead.out" || fail "doctor missing --rollback hint for unpushed commits" "$tmp/ahead.out"
# Under -c the hints keep the config, %q-quoted, so the rollback run as printed resets this
# configuration's clone; without -c they stay bare.
grep -Fq "Run 'aurgen aur-push --package ready-demo' to publish or 'aurgen aur-deploy --rollback --package ready-demo' to revert" "$tmp/ahead.out" \
    || fail "doctor changed the unpushed-commit hint without -c" "$tmp/ahead.out"
hint_cfg="$tmp/hint cfg\\dir/aurgen.install.yaml"
mkdir -p -- "${hint_cfg%/*}" || exit 1
cp -- "$ready_repo/aur/aurgen.install.yaml" "$hint_cfg" || fail "could not copy the -c config"
hint_next="aurgen -c $(printf '%q' "$hint_cfg")"
(cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$hint_cfg" doctor) >|"$tmp/ahead-cfg.out" 2>|"$tmp/ahead-cfg.err" || true
grep -Fq "Run '$hint_next aur-push --package ready-demo' to publish or '$hint_next aur-deploy --rollback --package ready-demo' to revert" "$tmp/ahead-cfg.out" \
    || fail "doctor -c dropped the config from the unpushed-commit hint" "$tmp/ahead-cfg.out"
if grep -Fq "[FAIL] AUR push URL:" "$tmp/ahead.out"; then
    fail "doctor refused a clone pushing to its AUR repository" "$tmp/ahead.out"
fi

# aur-push publishes origin/master..HEAD, so a branch tracking another ref still has a pending commit.
git -C "$ready_clone" push -q "$aur_upstream" HEAD:refs/heads/main
git -C "$ready_clone" fetch -q origin
git -C "$ready_clone" branch -q --set-upstream-to=origin/main
[[ "$(git -C "$ready_clone" rev-list --count '@{u}..HEAD')" == 0 ]] || fail "test setup: the branch should match its upstream"
if ! (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ahead-main.out" 2>|"$tmp/ahead-main.err"; then
    fail "doctor should succeed on a clone tracking origin/main" "$tmp/ahead-main.out"
fi
grep -Eq '\[INFO\][[:space:]]+AUR clone:.*1 unpushed commit\(s\)' "$tmp/ahead-main.out" || fail "doctor did not count commits over origin/master for a branch tracking origin/main" "$tmp/ahead-main.out"
git -C "$ready_clone" branch -q --set-upstream-to=origin/master

# A first commit to an empty AUR repository has no origin/master and no upstream; aur-push still publishes HEAD.
git -C "$ready_clone" update-ref -d refs/remotes/origin/master
if git -C "$ready_clone" rev-parse --verify --quiet '@{u}' >/dev/null 2>&1; then
    fail "test setup: the upstream should be missing"
fi
if ! (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ahead-first.out" 2>|"$tmp/ahead-first.err"; then
    fail "doctor should succeed on a first commit to an empty AUR repository" "$tmp/ahead-first.out"
fi
grep -Eq '\[INFO\][[:space:]]+AUR clone:.*\(2 unpushed commit\(s\)\)' "$tmp/ahead-first.out" || fail "doctor did not count both local commits without origin/master as pending" "$tmp/ahead-first.out"
# A single root commit on a branch without upstream is one pending commit.
first_root="$(git -C "$ready_clone" commit-tree "HEAD^{tree}" -m "first aur")"
git -C "$ready_clone" update-ref refs/heads/first-push "$first_root"
git -C "$ready_clone" symbolic-ref HEAD refs/heads/first-push
if ! (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ahead-root.out" 2>|"$tmp/ahead-root.err"; then
    fail "doctor should succeed on a single first commit to an empty AUR repository" "$tmp/ahead-root.out"
fi
grep -Eq '\[INFO\][[:space:]]+AUR clone:.*\(1 unpushed commit\(s\)\)' "$tmp/ahead-root.out" || fail "doctor did not count a single first commit as one pending commit" "$tmp/ahead-root.out"
git -C "$ready_clone" symbolic-ref HEAD refs/heads/master
git -C "$ready_clone" update-ref -d refs/heads/first-push
git -C "$ready_clone" fetch -q origin
git -C "$ready_clone" branch -q --set-upstream-to=origin/master

# A push URL that is not the package's AUR repository makes the clone not ready, as aur-push refuses it.
git -C "$ready_clone" config remote.origin.pushurl "https://${origin_credential}@example.com/ready-demo.git"
dest_rc=0
(cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/dest.out" 2>|"$tmp/dest.err" || dest_rc=$?
(( dest_rc != 0 )) || fail "doctor passed a clone pushing to a non-AUR URL" "$tmp/dest.out"
assert_origin_redacted "$tmp/dest.out" "$tmp/dest.err"
grep -Eq '\[FAIL\][[:space:]]+AUR push URL:.*pushes to https://example\.com/ready-demo\.git, which is not the AUR repository of ready-demo$' "$tmp/dest.out" || fail "doctor did not report the non-AUR push URL" "$tmp/dest.out"
grep -Fq "remote set-url --push origin ssh://aur@aur.archlinux.org/ready-demo.git" "$tmp/dest.out" || fail "doctor omitted the set-url hint for a non-AUR push URL" "$tmp/dest.out"
grep -Fq "Result: not ready" "$tmp/dest.out" || fail "doctor reported a non-AUR push URL as ready" "$tmp/dest.out"
# One correct URL does not hide another that is not the AUR repository.
git -C "$ready_clone" config --add remote.origin.pushurl "ssh://aur@aur.archlinux.org/ready-demo.git"
dest_rc=0
(cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/dest2.out" 2>|"$tmp/dest2.err" || dest_rc=$?
(( dest_rc != 0 )) || fail "doctor passed a clone with one non-AUR push URL among several" "$tmp/dest2.out"
git -C "$ready_clone" config --unset-all remote.origin.pushurl
git -C "$ready_clone" config remote.origin.pushurl "ssh://aur@aur.archlinux.org/ready-demo.git"

# A leftover index.lock and the anonymous https push URL make the clone not ready.
: >| "$ready_clone/.git/index.lock"
git -C "$ready_clone" config remote.origin.pushurl "https://aur.archlinux.org/ready-demo.git?token=${origin_credential}-query"
lock_rc=0
(cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/lock.out" 2>|"$tmp/lock.err" || lock_rc=$?
(( lock_rc != 0 )) || fail "doctor passed a clone with an index.lock and an https push URL" "$tmp/lock.out"
assert_origin_redacted "$tmp/lock.out" "$tmp/lock.err"
grep -Eq '\[FAIL\][[:space:]]+AUR clone lock:.*index\.lock is left over' "$tmp/lock.out" || fail "doctor did not report the index.lock" "$tmp/lock.out"
grep -Eq '\[FAIL\][[:space:]]+AUR push URL:[[:space:]]+https://aur\.archlinux\.org/ready-demo\.git' "$tmp/lock.out" || fail "doctor did not report the https push URL" "$tmp/lock.out"
rm -f "$ready_clone/.git/index.lock"
git -C "$ready_clone" config remote.origin.pushurl "ssh://aur@aur.archlinux.org/ready-demo.git"

# Dirty working tree in AUR clone (+ incomplete aur/PKGBUILD without .SRCINFO)
printf '# dirty\n' >> "$ready_clone/PKGBUILD"
printf 'pkgname=ready-demo\n' > "$ready_repo/aur/PKGBUILD"
if ! (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/dirty.out" 2>|"$tmp/dirty.err"; then
    fail "doctor should exit 0 on dirty clone warning without failures" "$tmp/dirty.out"
fi
grep -Eq '\[WARN\][[:space:]]+AUR clone:[[:space:]]+working tree has uncommitted changes' "$tmp/dirty.out" || fail "doctor missing dirty AUR clone warning" "$tmp/dirty.out"
grep -Fq "1 unpushed commit(s)" "$tmp/dirty.out" || fail "doctor dirty clone warning omitted unpushed commit count" "$tmp/dirty.out"
grep -Fq "aurgen aur-deploy --rollback" "$tmp/dirty.out" || fail "doctor missing --rollback hint for dirty clone" "$tmp/dirty.out"
grep -Fq "Inspect or reset unpushed clone state with 'aurgen aur-deploy --rollback --package ready-demo'" "$tmp/dirty.out" \
    || fail "doctor changed the dirty clone hint without -c" "$tmp/dirty.out"
(cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$hint_cfg" doctor) >|"$tmp/dirty-cfg.out" 2>|"$tmp/dirty-cfg.err" || true
grep -Fq "Inspect or reset unpushed clone state with '$hint_next aur-deploy --rollback --package ready-demo'" "$tmp/dirty-cfg.out" \
    || fail "doctor -c dropped the config from the dirty clone hint" "$tmp/dirty-cfg.out"
grep -Eq '\[WARN\][[:space:]]+AUR artifacts:[[:space:]]+aur/PKGBUILD exists without aur/\.SRCINFO' "$tmp/dirty.out" || fail "doctor missing orphaned aur/PKGBUILD warning" "$tmp/dirty.out"
# The regenerate hint keeps -c in all three commands: a bare one regenerates from the default config.
grep -Fq "Run 'aurgen local', 'aurgen aur', or 'aurgen git' to regenerate complete packaging artifacts" "$tmp/dirty.out" \
    || fail "doctor changed the incomplete-artifacts hint without -c" "$tmp/dirty.out"
grep -Fq "Run '$hint_next local', '$hint_next aur', or '$hint_next git' to regenerate complete packaging artifacts" "$tmp/dirty-cfg.out" \
    || fail "doctor -c dropped the config from the incomplete-artifacts hint" "$tmp/dirty-cfg.out"
grep -Fq "# dirty" "$ready_clone/PKGBUILD" || fail "doctor mutated dirty AUR clone"
rm -f "$ready_repo/aur/PKGBUILD"
if grep -Fq "AUR clone operation:" "$tmp/dirty.out"; then
    fail "doctor reported an operation on a clone without one" "$tmp/dirty.out"
fi

# A conflicted merge is reported with git's own --abort or --continue.
git -C "$ready_clone" checkout -q -- PKGBUILD
git -C "$ready_clone" checkout -q -b side
printf '# side\n' >> "$ready_clone/PKGBUILD"
git -C "$ready_clone" commit -q -am side
git -C "$ready_clone" checkout -q master
printf '# master\n' >> "$ready_clone/PKGBUILD"
git -C "$ready_clone" commit -q -am master
if git -C "$ready_clone" merge -q side >/dev/null 2>&1; then fail "test setup: the merge should conflict"; fi
if ! (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/merge.out" 2>|"$tmp/merge.err"; then
    fail "doctor should exit 0 on a clone with a merge in progress" "$tmp/merge.out"
fi
grep -Eq "\[WARN\][[:space:]]+AUR clone operation:[[:space:]]+merge in progress at $ready_clone\$" "$tmp/merge.out" || fail "doctor did not report the merge in progress" "$tmp/merge.out"
grep -Fq "git -C $ready_clone merge --abort" "$tmp/merge.out" || fail "doctor did not hint merge --abort" "$tmp/merge.out"
# On the branch, the rollback's reset still clears the merge with the unpushed commits.
grep -Fq "aurgen aur-deploy --rollback" "$tmp/merge.out" || fail "doctor dropped the rollback hint for a merge on the branch" "$tmp/merge.out"
git -C "$ready_clone" merge --abort

# A stopped rebase detaches HEAD, so the rollback cannot finish it: only git's own hint is shown.
if git -C "$ready_clone" rebase -q side >/dev/null 2>&1; then fail "test setup: the rebase should stop"; fi
if ! (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/rebase.out" 2>|"$tmp/rebase.err"; then
    fail "doctor should exit 0 on a clone with a rebase in progress" "$tmp/rebase.out"
fi
grep -Eq "\[WARN\][[:space:]]+AUR clone operation:[[:space:]]+rebase in progress at $ready_clone\$" "$tmp/rebase.out" || fail "doctor did not report the rebase in progress" "$tmp/rebase.out"
grep -Fq "git -C $ready_clone rebase --abort" "$tmp/rebase.out" || fail "doctor did not hint rebase --abort" "$tmp/rebase.out"
if grep -Fq "aurgen aur-deploy --rollback" "$tmp/rebase.out"; then
    fail "doctor hinted a rollback for a rebase in progress" "$tmp/rebase.out"
fi
git -C "$ready_clone" rebase --abort

# A broken .git directory inside another checkout
rm -rf "$ready_clone"
git init -q "${ready_clone%/*}"
mkdir -p "$ready_clone/.git"
printf 'ref: refs/heads/master\n' > "$ready_clone/.git/HEAD"
if (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/broken.out" 2>|"$tmp/broken.err"; then
    fail "doctor should fail on broken .git clone directory" "$tmp/broken.out"
fi
grep -Eq '\[FAIL\][[:space:]]+AUR clone:[[:space:]]+broken git repository' "$tmp/broken.out" || fail "doctor missing broken git repository FAIL" "$tmp/broken.out"
grep -Fq "aurgen aur-init" "$tmp/broken.out" || fail "doctor missing aur-init hint for broken clone" "$tmp/broken.out"

# A plain subdirectory of the enclosing checkout
rm -rf "$ready_clone"
mkdir -p "$ready_clone"
printf 'stray\n' > "$ready_clone/notes.txt"
if (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/collide.out" 2>|"$tmp/collide.err"; then
    fail "doctor should fail on colliding non-git AUR path" "$tmp/collide.out"
fi
grep -Eq '\[FAIL\][[:space:]]+AUR clone:[[:space:]]+non-git path blocks clone location:' "$tmp/collide.out" || fail "doctor missing non-git collision FAIL" "$tmp/collide.out"
grep -Fq "aurgen aur-init" "$tmp/collide.out" || fail "doctor missing aur-init hint for collision" "$tmp/collide.out"
[[ -f "$ready_clone/notes.txt" ]] || fail "doctor deleted colliding path contents"

# Every clone-location hint keeps -c: a bare 'aurgen aur-init' would load the default
# config and initialize its clone, not the one this config's aur_repo_dir names.
alt_clones="$tmp/alt-clones"
alt_cfg="$tmp/alt cfg/aurgen.install.yaml"
alt_clone="$alt_clones/ready-demo"
mkdir -p -- "${alt_cfg%/*}" "$alt_clones" || exit 1
{ cat -- "$ready_repo/aur/aurgen.install.yaml"; printf 'aur_integration:\n  aur_repo_dir: %s\n' "$alt_clones"; } >| "$alt_cfg" \
    || fail "could not write the -c config with its own aur_repo_dir"
alt_next="aurgen -c $(printf '%q' "$alt_cfg")"
# Usage: doctor_clone_hint <name> <expected line> [-c config]; runs doctor, the output must hold the line.
doctor_clone_hint() {
    local name="$1" expected="$2"
    shift 2
    (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n "$@" doctor) >|"$tmp/$name.out" 2>|"$tmp/$name.err" || true
    grep -Fq -- "$expected" "$tmp/$name.out" || fail "doctor $* printed the wrong aur-init hint ($name)" "$tmp/$name.out"
}
doctor_clone_hint alt-missing "not initialized ($alt_clone); run '$alt_next aur-init' before '$alt_next aur-deploy'" -c "$alt_cfg"
ln -s -- "$tmp" "$alt_clone"
doctor_clone_hint alt-symlink "Run '$alt_next aur-init' to replace the symlink with a clone" -c "$alt_cfg"
grep -Fq "symlink blocks the clone location at $alt_clone" "$tmp/alt-symlink.out" \
    || fail "doctor -c did not check the clone its aur_repo_dir names" "$tmp/alt-symlink.out"
rm -f -- "$alt_clone"
mkdir -p -- "$alt_clone"
doctor_clone_hint alt-collide "Move or remove $alt_clone, then run '$alt_next aur-init'" -c "$alt_cfg"
mkdir -p -- "$alt_clone/.git"
printf 'ref: refs/heads/master\n' >| "$alt_clone/.git/HEAD"
doctor_clone_hint alt-broken "Reinitialize or inspect $alt_clone with '$alt_next aur-init'" -c "$alt_cfg"
rm -rf -- "$alt_clones"
# Without -c the same hints stay bare.
doctor_clone_hint collide-bare "Move or remove $ready_clone, then run 'aurgen aur-init'"
rm -rf -- "$ready_clone"
doctor_clone_hint missing-bare "not initialized ($ready_clone); run 'aurgen aur-init' before 'aurgen aur-deploy'"
ln -s -- "$tmp" "$ready_clone"
doctor_clone_hint symlink-bare "Run 'aurgen aur-init' to replace the symlink with a clone"
rm -f -- "$ready_clone"
mkdir -p -- "$ready_clone/.git"
printf 'ref: refs/heads/master\n' >| "$ready_clone/.git/HEAD"
doctor_clone_hint broken-bare "Reinitialize or inspect $ready_clone with 'aurgen aur-init'"

# .SRCINFO pkgbase (-git package) selects the matching linked AUR worktree
rm -rf "$ready_clone"
git_clone="$XDG_DATA_HOME/aurgen/aur/ready-demo-git"
git clone -q -b master "$aur_upstream" "$tmp/aur-main"
git -C "$tmp/aur-main" worktree add -q --track -b ready-demo-git "$git_clone" origin/master
git -C "$tmp/aur-main" config remote.origin.pushurl "ssh://aur@aur.archlinux.org/ready-demo-git.git"
git -C "$git_clone" config user.name "Tester"
git -C "$git_clone" config user.email "test@example.com"
printf 'pkgname=ready-demo-git\npkgrel=2\n' > "$git_clone/PKGBUILD"
git -C "$git_clone" commit -q -am "local git deploy commit"
printf 'pkgbase = ready-demo-git\n\tpkgname = ready-demo-git\n' > "$ready_repo/aur/.SRCINFO"
if ! (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/git-ahead.out" 2>|"$tmp/git-ahead.err"; then
    fail "doctor should succeed on clean -git clone with unpushed commits" "$tmp/git-ahead.out"
fi
grep -Fq "ready-demo-git (1 unpushed commit(s))" "$tmp/git-ahead.out" || fail "doctor did not resolve -git clone via aur/.SRCINFO" "$tmp/git-ahead.out"
grep -Fq "aurgen aur-deploy --rollback" "$tmp/git-ahead.out" || fail "doctor missing --rollback hint for -git clone" "$tmp/git-ahead.out"
# aur/.SRCINFO names the sibling, so the hints pin it: run later, they act on this clone even
# after the recipe is regenerated for the configured package.
grep -Fq "Run 'aurgen aur-push --package ready-demo-git' to publish or 'aurgen aur-deploy --rollback --package ready-demo-git' to revert" "$tmp/git-ahead.out" \
    || fail "doctor did not pin the -git clone in the unpushed-commit hint" "$tmp/git-ahead.out"

git -C "$tmp/aur-main" worktree remove "$git_clone"
mkdir -p "$git_clone/.git"
if (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/git-broken.out" 2>|"$tmp/git-broken.err"; then
    fail "doctor should fail on broken -git clone selected by aur/.SRCINFO" "$tmp/git-broken.out"
fi
grep -Eq '\[FAIL\][[:space:]]+AUR clone:[[:space:]]+broken git repository at .*ready-demo-git$' "$tmp/git-broken.out" || fail "doctor did not fail on broken -git clone" "$tmp/git-broken.out"

printf 'pkgver = 1.0.0\n' > "$ready_repo/aur/.SRCINFO"
if ! (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/bad-srcinfo.out" 2>|"$tmp/bad-srcinfo.err"; then
    fail "doctor should fall back cleanly when aur/.SRCINFO lacks pkgbase/pkgname" "$tmp/bad-srcinfo.out"
fi
grep -Eq '\[WARN\][[:space:]]+AUR artifacts:[[:space:]]+aur/\.SRCINFO is missing valid pkgbase/pkgname' "$tmp/bad-srcinfo.out" || fail "doctor missing invalid aur/.SRCINFO warning" "$tmp/bad-srcinfo.out"
rm -rf "$git_clone" "$ready_repo/aur/.SRCINFO"

# 6. --json doctor output (ready, warnings, failures, non-git, pure stdout under RELEASE=0)
json_ready_rc=0
(cd "$ready_repo" && RELEASE=0 PATH="$base_bin" "$ROOT/bin/aurgen" --json doctor) >|"$tmp/json-ready.out" 2>|"$tmp/json-ready.err" || json_ready_rc=$?
(( json_ready_rc == 0 )) || fail "--json doctor failed on ready repo (rc=$json_ready_rc)" "$tmp/json-ready.err"
assert_origin_redacted "$tmp/json-ready.out" "$tmp/json-ready.err"
grep -Fq 'DEVELOPMENT mode' "$tmp/json-ready.err" || fail "--json doctor did not route RELEASE=0 dev info to stderr" "$tmp/json-ready.err"
python3 - "$tmp/json-ready.out" <<'PY' || fail "--json doctor ready output invalid" "$tmp/json-ready.out"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d["ready"] is True, d
assert d["result"] == "ready", d
assert d["summary"]["failures"] == 0, d
assert d["summary"]["warnings"] == 0, d
assert d["summary"]["passed"] > 0, d
labels = {c["label"]: c for c in d["checks"]}
assert labels["Bash"]["level"] == "PASS"
assert labels["Git repository"]["section"] == "Git & Remote"
assert labels["GitHub origin"]["detail"] == "https://github.com/example/ready-demo.git"
assert labels["Package name"]["detail"] == "ready-demo"
assert labels["GPG signing"]["level"] == "PASS"
PY

# Warnings: dirty AUR clone + orphaned aur/PKGBUILD -> ready=true, result="ready with warnings", exit 0
git -C "$tmp" init -q "$ready_clone"
git -C "$ready_clone" config user.name "Tester"
git -C "$ready_clone" config user.email "test@example.com"
git -C "$ready_clone" branch -M master
git -C "$ready_clone" remote add origin "$aur_upstream"
git -C "$ready_clone" config remote.origin.pushurl "ssh://aur@aur.archlinux.org/ready-demo.git"
printf 'pkgname=ready-demo\n' > "$ready_clone/PKGBUILD"
git -C "$ready_clone" add PKGBUILD
git -C "$ready_clone" commit -q -m "initial aur"
printf '# dirty\n' >> "$ready_clone/PKGBUILD"
printf 'pkgname=ready-demo\n' > "$ready_repo/aur/PKGBUILD"
json_warn_rc=0
(cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" --json doctor) >|"$tmp/json-warn.out" 2>|"$tmp/json-warn.err" || json_warn_rc=$?
(( json_warn_rc == 0 )) || fail "--json doctor should exit 0 with warnings only (rc=$json_warn_rc)" "$tmp/json-warn.err"
python3 - "$tmp/json-warn.out" <<'PY' || fail "--json doctor warning output invalid" "$tmp/json-warn.out"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d["ready"] is True, d
assert d["result"] == "ready with warnings", d
assert d["summary"]["failures"] == 0, d
assert d["summary"]["warnings"] >= 2, d
warns = [c for c in d["checks"] if c["level"] == "WARN"]
assert any(c["label"] == "AUR clone" and any("--rollback" in h for h in c["hints"]) for c in warns), warns
assert any(c["label"] == "AUR artifacts" for c in warns), warns
PY
rm -f "$ready_repo/aur/PKGBUILD"
rm -rf "$ready_clone"

# Failure outside git repo -> ready=false, result="not ready", exit 1, valid JSON
nongit_dir="$tmp/no-git"
mkdir -p "$nongit_dir"
json_nongit_rc=0
(cd "$nongit_dir" && RELEASE=0 PATH="$base_bin" "$ROOT/bin/aurgen" --json doctor) >|"$tmp/json-nongit.out" 2>|"$tmp/json-nongit.err" || json_nongit_rc=$?
(( json_nongit_rc == 1 )) || fail "--json doctor outside git repo should exit 1 (got $json_nongit_rc)" "$tmp/json-nongit.err"
python3 - "$tmp/json-nongit.out" <<'PY' || fail "--json doctor non-git output invalid" "$tmp/json-nongit.out"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d["ready"] is False, d
assert d["result"] == "not ready", d
assert d["summary"]["failures"] >= 1, d
git_check = [c for c in d["checks"] if c["label"] == "Git repository"]
assert len(git_check) == 1 and git_check[0]["level"] == "FAIL" and len(git_check[0]["hints"]) >= 1, git_check
PY

unset DOCTOR_TEST_GPG_FPR

# 7. Online GitHub auth and AUR SSH auth checks (AURGEN_DOCTOR_ONLINE=1 vs default offline)
export DOCTOR_TEST_GPG_FPR="0123456789ABCDEF0123456789ABCDEF01234567"
mkdir -p "$ready_clone"
git -C "$ready_clone" init -q
git -C "$ready_clone" remote add origin "ssh://aur@aur.archlinux.org/ready-demo.git"
export DOCTOR_ARGV_LOG="$tmp/doctor-online-argv.log"

cat > "$base_bin/gh" <<'EOF'
#!/bin/bash
if [[ -n "${DOCTOR_ARGV_LOG:-}" ]]; then
    printf 'gh %s\n' "$*" >> "$DOCTOR_ARGV_LOG"
fi
if [[ "${DOCTOR_GH_STATE:-ok}" == "ok" ]]; then
    exit 0
fi
printf 'You are not logged into any GitHub hosts.\n' >&2
exit 1
EOF
chmod +x "$base_bin/gh"

cat > "$base_bin/ssh" <<'EOF'
#!/bin/bash
if [[ -n "${DOCTOR_ARGV_LOG:-}" ]]; then
    printf 'ssh %s\n' "$*" >> "$DOCTOR_ARGV_LOG"
fi
case "${DOCTOR_SSH_STATE:-ok}" in
    ok)
        printf 'Commands:\n  help\n'
        exit 0
        ;;
    denied)
        printf 'aur@aur.archlinux.org: Permission denied (publickey).\n' >&2
        exit 255
        ;;
    hostkey)
        printf 'Host key verification failed.\n' >&2
        exit 255
        ;;
    unreachable)
        printf 'ssh: connect to host aur.archlinux.org port 22: Network is unreachable\n' >&2
        exit 255
        ;;
esac
exit 0
EOF
chmod +x "$base_bin/ssh"

# 7a. Default offline doctor makes no ssh or gh call
: > "$DOCTOR_ARGV_LOG"
if ! (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/offline-net.out" 2>|"$tmp/offline-net.err"; then
    fail "offline doctor failed" "$tmp/offline-net.out"
fi
[[ ! -s "$DOCTOR_ARGV_LOG" ]] || fail "offline doctor invoked ssh or gh" "$DOCTOR_ARGV_LOG"
if grep -Fq "AUR SSH auth:" "$tmp/offline-net.out" || grep -Fq "GitHub auth:" "$tmp/offline-net.out"; then
    fail "offline doctor emitted online auth checks" "$tmp/offline-net.out"
fi

# 7b. AURGEN_DOCTOR_ONLINE=1 with ok ssh and ok gh (text + JSON)
: > "$DOCTOR_ARGV_LOG"
if ! (cd "$ready_repo" && AURGEN_DOCTOR_ONLINE=1 DOCTOR_GH_STATE=ok DOCTOR_SSH_STATE=ok PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/online-ok.out" 2>|"$tmp/online-ok.err"; then
    fail "online doctor (ok) failed" "$tmp/online-ok.out"
fi
grep -Fq "gh auth status --hostname github.com" "$DOCTOR_ARGV_LOG" || fail "online doctor did not call gh auth status" "$DOCTOR_ARGV_LOG"
grep -Fq "ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes aur@aur.archlinux.org help" "$DOCTOR_ARGV_LOG" || fail "online doctor did not call ssh probe" "$DOCTOR_ARGV_LOG"
grep -Eq '\[PASS\][[:space:]]+GitHub auth:' "$tmp/online-ok.out" || fail "online doctor missing GitHub auth PASS" "$tmp/online-ok.out"
grep -Eq '\[PASS\][[:space:]]+AUR SSH auth:' "$tmp/online-ok.out" || fail "online doctor missing AUR SSH auth PASS" "$tmp/online-ok.out"

: > "$DOCTOR_ARGV_LOG"
if ! (cd "$ready_repo" && AURGEN_DOCTOR_ONLINE=1 DOCTOR_GH_STATE=ok DOCTOR_SSH_STATE=ok PATH="$base_bin" "$ROOT/bin/aurgen" --json doctor) >|"$tmp/online-ok.json" 2>|"$tmp/online-ok-json.err"; then
    fail "online --json doctor (ok) failed" "$tmp/online-ok.json"
fi
python3 - "$tmp/online-ok.json" <<'PY' || fail "online --json doctor (ok) invalid" "$tmp/online-ok.json"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d["ready"] is True, d
labels = {c["label"]: c for c in d["checks"]}
assert labels["GitHub auth"]["level"] == "PASS", labels["GitHub auth"]
assert labels["AUR SSH auth"]["level"] == "PASS", labels["AUR SSH auth"]
PY

# 7c. AURGEN_DOCTOR_ONLINE=1 with denied ssh and denied gh (text + JSON)
: > "$DOCTOR_ARGV_LOG"
if ! (cd "$ready_repo" && AURGEN_DOCTOR_ONLINE=1 DOCTOR_GH_STATE=denied DOCTOR_SSH_STATE=denied PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/online-denied.out" 2>|"$tmp/online-denied.err"; then
    fail "online doctor (denied) should exit 0 with warnings" "$tmp/online-denied.out"
fi
grep -Eq '\[WARN\][[:space:]]+GitHub auth:' "$tmp/online-denied.out" || fail "online doctor missing GitHub auth WARN" "$tmp/online-denied.out"
grep -Fq "gh auth login --hostname github.com" "$tmp/online-denied.out" || fail "online doctor missing gh auth login hint" "$tmp/online-denied.out"
grep -Eq '\[WARN\][[:space:]]+AUR SSH auth:.*permission denied' "$tmp/online-denied.out" || fail "online doctor missing AUR SSH auth WARN" "$tmp/online-denied.out"
grep -Fq "https://aur.archlinux.org/account" "$tmp/online-denied.out" || fail "online doctor missing AUR account hint" "$tmp/online-denied.out"
grep -Fq "ssh-add" "$tmp/online-denied.out" || fail "online doctor missing ssh-add hint" "$tmp/online-denied.out"

: > "$DOCTOR_ARGV_LOG"
if ! (cd "$ready_repo" && AURGEN_DOCTOR_ONLINE=1 DOCTOR_GH_STATE=denied DOCTOR_SSH_STATE=denied PATH="$base_bin" "$ROOT/bin/aurgen" --json doctor) >|"$tmp/online-denied.json" 2>|"$tmp/online-denied-json.err"; then
    fail "online --json doctor (denied) should exit 0 with warnings" "$tmp/online-denied.json"
fi
python3 - "$tmp/online-denied.json" <<'PY' || fail "online --json doctor (denied) invalid" "$tmp/online-denied.json"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d["ready"] is True, d
assert d["result"] == "ready with warnings", d
labels = {c["label"]: c for c in d["checks"]}
gh_c = labels["GitHub auth"]
ssh_c = labels["AUR SSH auth"]
assert gh_c["level"] == "WARN", gh_c
assert any("gh auth login --hostname github.com" in h for h in gh_c["hints"]), gh_c
assert ssh_c["level"] == "WARN", ssh_c
assert any("https://aur.archlinux.org/account" in h and "ssh-add" in h for h in ssh_c["hints"]), ssh_c
PY

# 7d. Direct unit check of aur_probe_ssh setting AUR_SSH_PROBE across verdicts without changing messages or rc
(
    export PATH="$base_bin"
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/aur-integration.sh
    source "$ROOT/lib/aur-integration.sh"
    for v in ok denied hostkey unreachable; do
        export DOCTOR_SSH_STATE="$v"
        out="$(aur_probe_ssh 2>&1)" || exit 1
        DOCTOR_SSH_STATE="$v" aur_probe_ssh >/dev/null 2>&1 || exit 1
        [[ "$AUR_SSH_PROBE" == "$v" ]] || { echo "expected AUR_SSH_PROBE=$v, got $AUR_SSH_PROBE"; exit 1; }
        case "$v" in
            ok) [[ "$out" == *"AUR SSH: ok"* ]] || exit 1 ;;
            denied) [[ "$out" == *"AUR SSH: permission denied: add your public key at https://aur.archlinux.org/account, or load the key into ssh-agent (ssh-add)"* ]] || exit 1 ;;
            hostkey) [[ "$out" == *"AUR SSH: host key verification failed: connect once with ssh aur@aur.archlinux.org to verify the key"* ]] || exit 1 ;;
            unreachable) [[ "$out" == *"AUR SSH: unreachable:"* ]] || exit 1 ;;
        esac
    done
) || fail "aur_probe_ssh AUR_SSH_PROBE verdict check failed"

unset DOCTOR_TEST_GPG_FPR DOCTOR_ARGV_LOG

# 7e. An invalid AURGEN_DOCTOR_ONLINE stops aurgen instead of silently running offline.
if (cd "$ready_repo" && AURGEN_DOCTOR_ONLINE=true PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/online-bad.out" 2>|"$tmp/online-bad.err"; then
    fail "AURGEN_DOCTOR_ONLINE=true was accepted" "$tmp/online-bad.out"
fi
grep -Fq "Invalid AURGEN_DOCTOR_ONLINE: true" "$tmp/online-bad.err" || fail "invalid AURGEN_DOCTOR_ONLINE was not named" "$tmp/online-bad.err"

# 7f. Online doctor without gh lists the GitHub auth check as skipped.
nogh_bin="$tmp/nogh-bin"
mkdir -p "$nogh_bin"
for tool in "$base_bin"/*; do
    [[ "$(basename "$tool")" == gh ]] || ln -sf "$tool" "$nogh_bin/$(basename "$tool")"
done
(cd "$ready_repo" && AURGEN_DOCTOR_ONLINE=1 DOCTOR_SSH_STATE=ok PATH="$nogh_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/online-nogh.out" 2>|"$tmp/online-nogh.err" || true
grep -Eq '\[INFO\][[:space:]]+GitHub auth:.*skipped: gh not installed' "$tmp/online-nogh.out" || fail "online doctor without gh did not report a skipped GitHub auth check" "$tmp/online-nogh.out"

# 7g. --online is the same as AURGEN_DOCTOR_ONLINE=1, and only valid with doctor.
(cd "$ready_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 DOCTOR_GH_STATE=ok DOCTOR_SSH_STATE=ok PATH="$base_bin" "$ROOT/bin/aurgen" -n --online doctor) >|"$tmp/online-flag.out" 2>|"$tmp/online-flag.err" || fail "aurgen --online doctor failed" "$tmp/online-flag.out"
grep -Eq '\[PASS\][[:space:]]+GitHub auth:' "$tmp/online-flag.out" || fail "--online did not run the GitHub auth check" "$tmp/online-flag.out"
grep -Eq '\[PASS\][[:space:]]+AUR SSH auth:' "$tmp/online-flag.out" || fail "--online did not run the AUR SSH auth check" "$tmp/online-flag.out"
if (cd "$ready_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n --online lint) >|"$tmp/online-lint.out" 2>|"$tmp/online-lint.err"; then
    fail "--online was accepted with lint" "$tmp/online-lint.out"
fi
grep -Fq -- "--online is only valid with doctor" "$tmp/online-lint.err" || fail "--online with lint was not refused clearly" "$tmp/online-lint.err"

# 7h. Only doctor reads AURGEN_DOCTOR_ONLINE: other modes ignore a bad value, and --online wins over it.
(cd "$ready_repo" && AURGEN_DOCTOR_ONLINE=true PATH="$base_bin" "$ROOT/bin/aurgen" --version) >|"$tmp/online-ver.out" 2>|"$tmp/online-ver.err" || fail "a bad AURGEN_DOCTOR_ONLINE blocked aurgen --version" "$tmp/online-ver.err"
(cd "$ready_repo" && AURGEN_DOCTOR_ONLINE=true DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 DOCTOR_GH_STATE=ok DOCTOR_SSH_STATE=ok PATH="$base_bin" "$ROOT/bin/aurgen" -n --online doctor) >|"$tmp/online-wins.out" 2>|"$tmp/online-wins.err" || fail "--online did not win over a bad AURGEN_DOCTOR_ONLINE" "$tmp/online-wins.err"
grep -Eq '\[PASS\][[:space:]]+GitHub auth:' "$tmp/online-wins.out" || fail "--online over a bad AURGEN_DOCTOR_ONLINE skipped the online checks" "$tmp/online-wins.out"

# 7i. --online reports who owns the AUR package name (RPC Maintainer vs ssh list-repos).
command -v jq >/dev/null 2>&1 || fail "jq is required for the AUR package checks"
rpc_bin="$tmp/rpc-bin"
mkdir -p "$rpc_bin"
for tool in "$base_bin"/*; do
    case "$(basename "$tool")" in
        curl|jq|ssh) ;;
        *) ln -sf "$tool" "$rpc_bin/$(basename "$tool")" ;;
    esac
done
ln -sf "$(command -v jq)" "$rpc_bin/jq"
cat > "$rpc_bin/curl" <<'EOF'
#!/bin/bash
printf 'curl %s\n' "$*" >> "$DOCTOR_ARGV_LOG"
[[ "${DOCTOR_RPC_FAIL:-0}" == 1 ]] && exit 22
printf '%s\n' "$DOCTOR_RPC_BODY"
EOF
cat > "$rpc_bin/ssh" <<'EOF'
#!/bin/bash
printf 'ssh %s\n' "$*" >> "$DOCTOR_ARGV_LOG"
[[ "${DOCTOR_SSH_STATE:-ok}" == ok ]] || { printf 'aur@aur.archlinux.org: Permission denied (publickey).\n' >&2; exit 255; }
case "${*: -1}" in
    help) printf 'Commands:\n  help\n  list-repos\n' ;;
    list-repos) printf '%b' "${DOCTOR_LIST_REPOS:-}" ;;
esac
exit 0
EOF
chmod +x "$rpc_bin/curl" "$rpc_bin/ssh"
export DOCTOR_ARGV_LOG="$tmp/doctor-aurpkg-argv.log"
rpc_ours='{"resultcount":1,"results":[{"Name":"ready-demo","Maintainer":"me"}]}'
rpc_other='{"resultcount":1,"results":[{"Name":"ready-demo","Maintainer":"someone-else"}]}'
rpc_orphan='{"resultcount":1,"results":[{"Name":"ready-demo","Maintainer":null}]}'
rpc_none='{"resultcount":0,"results":[]}'
aurpkg_run() { # <out> <rpc body> <list-repos> [extra env...]
    local out="$1" body="$2" repos="$3"
    shift 3
    : > "$DOCTOR_ARGV_LOG"
    (cd "$ready_repo" && env DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 DOCTOR_GH_STATE=ok \
        DOCTOR_RPC_BODY="$body" DOCTOR_LIST_REPOS="$repos" PATH="$rpc_bin" "$@" "$ROOT/bin/aurgen" -n --online doctor) >|"$out" 2>|"$out.err" \
        || fail "online doctor exited non-zero for the AUR package check" "$out"
}
aurpkg_run "$tmp/aurpkg-ours.out" "$rpc_ours" ' other-pkg\n ready-demo\n'
grep -Eq '\[PASS\][[:space:]]+AUR package:.*ready-demo is maintained by your account' "$tmp/aurpkg-ours.out" || fail "a listed package was not a PASS" "$tmp/aurpkg-ours.out"
grep -Fxq "ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes aur@aur.archlinux.org list-repos" "$DOCTOR_ARGV_LOG" || fail "list-repos was not sent with the probe's ssh options" "$DOCTOR_ARGV_LOG"
grep -Fq "https://aur.archlinux.org/rpc/v5/info/ready-demo" "$DOCTOR_ARGV_LOG" || fail "the AUR RPC was not asked for ready-demo" "$DOCTOR_ARGV_LOG"
# An empty repository is listed with a '*' prefix and is still ours.
aurpkg_run "$tmp/aurpkg-star.out" "$rpc_ours" '*ready-demo\n'
grep -Eq '\[PASS\][[:space:]]+AUR package:' "$tmp/aurpkg-star.out" || fail "a '*'-prefixed list-repos entry was not read" "$tmp/aurpkg-star.out"
aurpkg_run "$tmp/aurpkg-other.out" "$rpc_other" ' ready-demo-git\n ready-demo-extra\n'
grep -Eq '\[WARN\][[:space:]]+AUR package:.*maintained by someone-else; a push is refused unless you are a co-maintainer' "$tmp/aurpkg-other.out" || fail "another maintainer was not a WARN" "$tmp/aurpkg-other.out"
aurpkg_run "$tmp/aurpkg-orphan.out" "$rpc_orphan" ''
grep -Eq '\[WARN\][[:space:]]+AUR package:.*orphaned' "$tmp/aurpkg-orphan.out" || fail "an orphan was not a WARN" "$tmp/aurpkg-orphan.out"
grep -Fq "ssh aur@aur.archlinux.org adopt ready-demo" "$tmp/aurpkg-orphan.out" || fail "the orphan WARN had no adopt hint" "$tmp/aurpkg-orphan.out"
aurpkg_run "$tmp/aurpkg-none.out" "$rpc_none" ''
grep -Eq '\[INFO\][[:space:]]+AUR package:.*not published yet; the first push creates it' "$tmp/aurpkg-none.out" || fail "an unpublished name was not an INFO" "$tmp/aurpkg-none.out"
aurpkg_run "$tmp/aurpkg-rpcfail.out" "" '' DOCTOR_RPC_FAIL=1
grep -Eq '\[INFO\][[:space:]]+AUR package:.*skipped \(AUR RPC unavailable\)' "$tmp/aurpkg-rpcfail.out" || fail "a failed RPC was not a skipped INFO" "$tmp/aurpkg-rpcfail.out"
aurpkg_run "$tmp/aurpkg-denied.out" "$rpc_other" '' DOCTOR_SSH_STATE=denied
grep -Eq '\[INFO\][[:space:]]+AUR package:.*skipped \(AUR SSH auth denied\); ready-demo is maintained by someone-else' "$tmp/aurpkg-denied.out" || fail "a denied SSH probe did not skip with the maintainer name" "$tmp/aurpkg-denied.out"
grep -Fq "list-repos" "$DOCTOR_ARGV_LOG" && fail "list-repos ran after a denied SSH probe" "$DOCTOR_ARGV_LOG"
# An unpublished name an official repository already provides is a WARN: the AUR refuses it.
pacman_bin="$tmp/pacman-bin"
mkdir -p "$pacman_bin"
for tool in "$rpc_bin"/*; do
    ln -sf "$tool" "$pacman_bin/$(basename "$tool")"
done
cat > "$pacman_bin/pacman" <<'EOF'
#!/bin/bash
printf 'pacman %s\n' "$*" >> "$DOCTOR_ARGV_LOG"
case "$*" in
    "-Sl core") printf 'core ready-demo-core 1.0-1\n' ;;
    "-Sl extra") printf '%b' "${DOCTOR_PACMAN_EXTRA:-}" ;;
    *) printf 'error: repository "%s" was not found.\n' "${*: -1}" >&2; exit 1 ;;
esac
EOF
chmod +x "$pacman_bin/pacman"
aurpkg_run "$tmp/aurpkg-official.out" "$rpc_none" '' PATH="$pacman_bin" DOCTOR_PACMAN_EXTRA='extra other 2.0-1\nextra ready-demo 1.0-1 [installed]\n'
grep -Eq '\[WARN\][[:space:]]+AUR package:.*ready-demo is not on the AUR, but \[extra\] already has a package with that name; the AUR refuses such a push' "$tmp/aurpkg-official.out" || fail "an official repository name was not a WARN naming [extra]" "$tmp/aurpkg-official.out"
grep -Fq "Set another package.name" "$tmp/aurpkg-official.out" || fail "the official repository WARN had no package.name hint" "$tmp/aurpkg-official.out"
grep -Fq "not published yet" "$tmp/aurpkg-official.out" && fail "the official repository WARN also printed the unpublished INFO" "$tmp/aurpkg-official.out"
grep -Fxq "pacman -Sl extra" "$DOCTOR_ARGV_LOG" || fail "pacman -Sl extra was not run" "$DOCTOR_ARGV_LOG"
# A prefix match, or a name only a disabled repository could hold, keeps the INFO line.
aurpkg_run "$tmp/aurpkg-prefix.out" "$rpc_none" '' PATH="$pacman_bin" DOCTOR_PACMAN_EXTRA='extra ready-demo-extra 1.0-1\n'
grep -Eq '\[INFO\][[:space:]]+AUR package:.*ready-demo not published yet; the first push creates it' "$tmp/aurpkg-prefix.out" || fail "a prefix match in [extra] did not keep the unpublished INFO" "$tmp/aurpkg-prefix.out"
grep -Fxq "pacman -Sl multilib" "$DOCTOR_ARGV_LOG" || fail "an unreadable multilib database stopped the lookup early" "$DOCTOR_ARGV_LOG"
# A published name never asks pacman.
aurpkg_run "$tmp/aurpkg-published.out" "$rpc_other" '' PATH="$pacman_bin" DOCTOR_PACMAN_EXTRA='extra ready-demo 1.0-1\n'
grep -Eq '\[WARN\][[:space:]]+AUR package:.*maintained by someone-else' "$tmp/aurpkg-published.out" || fail "a published name lost its maintainer WARN with pacman on PATH" "$tmp/aurpkg-published.out"
grep -Fq "pacman" "$DOCTOR_ARGV_LOG" && fail "pacman ran for a published AUR package" "$DOCTOR_ARGV_LOG"
: > "$DOCTOR_ARGV_LOG"
(cd "$ready_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 DOCTOR_GH_STATE=ok DOCTOR_RPC_BODY="$rpc_other" DOCTOR_LIST_REPOS='' \
    PATH="$rpc_bin" "$ROOT/bin/aurgen" --json --online doctor) >|"$tmp/aurpkg.json" 2>|"$tmp/aurpkg-json.err" || fail "online --json doctor failed for the AUR package check" "$tmp/aurpkg.json"
python3 - "$tmp/aurpkg.json" <<'PY' || fail "online --json doctor lacks the AUR package check" "$tmp/aurpkg.json"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
c = {c["label"]: c for c in d["checks"]}["AUR package"]
assert c["level"] == "WARN", c
assert "someone-else" in c["detail"], c
assert any("co-maintainer" in h for h in c["hints"]), c
PY
: > "$DOCTOR_ARGV_LOG"
(cd "$ready_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 DOCTOR_RPC_BODY="$rpc_other" PATH="$rpc_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/aurpkg-offline.out" 2>|"$tmp/aurpkg-offline.err" || fail "offline doctor failed with the RPC stubs" "$tmp/aurpkg-offline.out"
[[ ! -s "$DOCTOR_ARGV_LOG" ]] || fail "offline doctor called ssh or curl" "$DOCTOR_ARGV_LOG"
grep -Fq "AUR package:" "$tmp/aurpkg-offline.out" && fail "offline doctor printed an AUR package line" "$tmp/aurpkg-offline.out"
unset DOCTOR_ARGV_LOG

# 8. archive and signed-tag build from the version tag: doctor says when it is missing or unsigned.
tag_repo="$tmp/tag-repo"
mkdir -p "$tag_repo/aur"
git -C "$tag_repo" init -q -b main
git -C "$tag_repo" config user.name "Tester"
git -C "$tag_repo" config user.email "test@example.com"
git -C "$tag_repo" config commit.gpgsign false
git -C "$tag_repo" config tag.gpgsign false
git -C "$tag_repo" remote add origin "https://github.com/example/tag-demo.git"
printf '1.2.3\n' > "$tag_repo/VERSION"
git -C "$tag_repo" add VERSION
git -C "$tag_repo" commit -q -m init
printf 'package:\n  source: archive\n' > "$tag_repo/aur/aurgen.install.yaml"
(cd "$tag_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/tag-none.out" 2>|"$tmp/tag-none.err" || true
grep -Eq '\[WARN\][[:space:]]+Release tag:.*no local tag v1\.2\.3' "$tmp/tag-none.out" || fail "archive without a tag should warn about the release tag" "$tmp/tag-none.out"
grep -Fq "git tag -a v1.2.3 -m 'v1.2.3'" "$tmp/tag-none.out" || fail "archive without a tag should hint git tag -a" "$tmp/tag-none.out"
git -C "$tag_repo" tag -a v1.2.3 -m v1.2.3
(cd "$tag_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/tag-ok.out" 2>|"$tmp/tag-ok.err" || true
grep -Eq '\[PASS\][[:space:]]+Release tag:[[:space:]]+v1\.2\.3' "$tmp/tag-ok.out" || fail "archive with its tag should pass the release tag check" "$tmp/tag-ok.out"
printf 'package:\n  source: signed-tag\n' >| "$tag_repo/aur/aurgen.install.yaml"
unsigned_rc=0
(cd "$tag_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/tag-unsigned.out" 2>|"$tmp/tag-unsigned.err" || unsigned_rc=$?
(( unsigned_rc != 0 )) || fail "doctor exited 0 with an unsigned tag for signed-tag" "$tmp/tag-unsigned.out"
grep -Eq '\[FAIL\][[:space:]]+Release tag:.*v1\.2\.3 is not signed' "$tmp/tag-unsigned.out" || fail "signed-tag with an unsigned tag should fail the release tag check" "$tmp/tag-unsigned.out"
# A lightweight tag on a commit that carries a gpgsig header is not a signed tag either.
git -C "$tag_repo" tag -d v1.2.3 >/dev/null
fake_commit="$(printf 'tree %s\nparent %s\nauthor T <t@example.com> 1700000000 +0000\ncommitter T <t@example.com> 1700000000 +0000\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n -----END PGP SIGNATURE-----\n\nsigned\n' "$(git -C "$tag_repo" rev-parse 'HEAD^{tree}')" "$(git -C "$tag_repo" rev-parse HEAD)" | git -C "$tag_repo" hash-object -t commit -w --stdin)"
git -C "$tag_repo" tag v1.2.3 "$fake_commit"
light_rc=0
(cd "$tag_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/tag-light.out" 2>|"$tmp/tag-light.err" || light_rc=$?
(( light_rc != 0 )) || fail "doctor exited 0 with a lightweight tag for signed-tag" "$tmp/tag-light.out"
grep -Eq '\[FAIL\][[:space:]]+Release tag:.*v1\.2\.3 is not signed' "$tmp/tag-light.out" || fail "signed-tag with a lightweight tag on a signed commit should fail the release tag check" "$tmp/tag-light.out"

# The tag has an armor marker in every case. Git gets the verdict from the local GPG stub.
git -C "$tag_repo" tag -f -a v1.2.3 -F - >/dev/null <<'EOF' || fail "could not create signed-tag fixture"
v1.2.3

-----BEGIN PGP SIGNATURE-----

ZmFrZQ==
-----END PGP SIGNATURE-----
EOF
for tag_status in BADSIG NO_PUBKEY VALIDSIG; do
    expected_rc=1 expected_level=FAIL
    if [[ "$tag_status" == VALIDSIG ]]; then
        expected_rc=0 expected_level=PASS
    fi
    text_rc=0 json_rc=0
    (cd "$tag_repo" && DOCTOR_TAG_STATUS="$tag_status" GIT_ALLOW_PROTOCOL=file PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/tag-verify.out" 2>|"$tmp/tag-verify.err" || text_rc=$?
    (( text_rc == expected_rc )) || fail "doctor exited $text_rc for $tag_status" "$tmp/tag-verify.out"
    grep -Eq "\\[$expected_level\\][[:space:]]+Release tag:[[:space:]]+v1\\.2\\.3" "$tmp/tag-verify.out" || fail "wrong release tag check for $tag_status" "$tmp/tag-verify.out"

    (cd "$tag_repo" && DOCTOR_TAG_STATUS="$tag_status" GIT_ALLOW_PROTOCOL=file PATH="$base_bin" "$ROOT/bin/aurgen" --json doctor) >|"$tmp/tag-verify.json" 2>|"$tmp/tag-verify.err" || json_rc=$?
    (( json_rc == expected_rc )) || fail "--json doctor exited $json_rc for $tag_status" "$tmp/tag-verify.json"
    python3 - "$tmp/tag-verify.json" "$expected_level" <<'PY' || fail "wrong JSON report for $tag_status" "$tmp/tag-verify.json"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    report = json.load(fh)
level = sys.argv[2]
checks = {check["label"]: check for check in report["checks"]}
assert report["ready"] == (level == "PASS"), report
assert checks["Release tag"]["level"] == level, checks
if level == "FAIL":
    assert "signature verification failed" in checks["Release tag"]["detail"], checks
assert "AUR clone" in checks and "Remote tag" not in checks, checks
PY
done

# Write the tag object RAW with the trailing-data variant CASE to OUT.
trailing_tag_cases=(text no-newline crlf blank-lines dup-footer pgp-block pgp-message ssh x509 no-footer)
write_trailing_tag() {
    local tt_case="$1" raw="$2" out="$3"
    if [[ "$tt_case" == no-footer ]]; then
        grep -v '^-----END PGP SIGNATURE-----$' "$raw" >| "$out"
        return
    fi
    cp "$raw" "$out"
    case "$tt_case" in
        text) printf 'trailing data\n' >> "$out" ;;
        no-newline) printf 'trailing data' >> "$out" ;;
        crlf) printf 'trailing data\r\n' >> "$out" ;;
        blank-lines) printf '\n\n' >> "$out" ;;
        dup-footer) printf -- '-----END PGP SIGNATURE-----\n' >> "$out" ;;
        pgp-block) printf -- '-----BEGIN PGP SIGNATURE-----\n\nAAAA\n-----END PGP SIGNATURE-----\n' >> "$out" ;;
        pgp-message) printf -- '-----BEGIN PGP MESSAGE-----\n\nAAAA\n-----END PGP MESSAGE-----\n' >> "$out" ;;
        ssh) printf -- '-----BEGIN SSH SIGNATURE-----\nAAAA\n-----END SSH SIGNATURE-----\n' >> "$out" ;;
        x509) printf -- '-----BEGIN SIGNED MESSAGE-----\nAAAA\n-----END SIGNED MESSAGE-----\n' >> "$out" ;;
    esac
}

# Offline verification hands gpg the same payload and signature bytes as git verify-tag,
# including data after the signature footer; a non-OpenPGP final header reaches no gpg.
cat >| "$tmp/capture-gpg" <<'EOF'
#!/bin/bash
sig=""
while (( $# > 0 )); do
    [[ "$1" == --verify ]] && sig="$2"
    shift
done
cat -- "$sig" >| "$TT_CAPTURE.sig"
cat >| "$TT_CAPTURE.payload"
exit 1
EOF
chmod +x "$tmp/capture-gpg"
git -C "$tag_repo" config gpg.openpgp.program "$tmp/capture-gpg"
fake_tag_oid="$(git -C "$tag_repo" rev-parse refs/tags/v1.2.3)"
git -C "$tag_repo" cat-file tag "$fake_tag_oid" >| "$tmp/tc-raw" || fail "could not read signed-tag fixture"
tc_gpg_runs=0
tc_gpg_skips=0
for tt_case in "${trailing_tag_cases[@]}"; do
    write_trailing_tag "$tt_case" "$tmp/tc-raw" "$tmp/tc-$tt_case"
    tt_oid="$(git -C "$tag_repo" hash-object -t tag -w --stdin < "$tmp/tc-$tt_case" 2>"$tmp/tc-hash.err")" ||
        fail "could not write $tt_case tag object" "$tmp/tc-hash.err"
    git -C "$tag_repo" update-ref refs/tags/v1.2.3 "$tt_oid" || fail "could not point v1.2.3 at the $tt_case tag object"
    rm -f "$tmp/tc-git".* "$tmp/tc-aurgen".*
    TT_CAPTURE="$tmp/tc-git" git -C "$tag_repo" verify-tag refs/tags/v1.2.3 >|"$tmp/tc-git.out" 2>&1 &&
        fail "git verify-tag accepted the $tt_case tag object with a failing gpg program" "$tmp/tc-git.out"
    tc_rc=0
    (cd "$tag_repo" && TT_CAPTURE="$tmp/tc-aurgen" PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/tc-doctor.out" 2>|"$tmp/tc-doctor.err" || tc_rc=$?
    (( tc_rc != 0 )) || fail "doctor passed the $tt_case tag object with a failing gpg program" "$tmp/tc-doctor.out"
    grep -Eq '\[FAIL\][[:space:]]+Release tag:[[:space:]]+v1\.2\.3 signature verification failed' "$tmp/tc-doctor.out" ||
        fail "doctor did not fail signature verification for the $tt_case tag object" "$tmp/tc-doctor.out"
    if [[ -e "$tmp/tc-git.sig" ]]; then
        tc_gpg_runs=$((tc_gpg_runs + 1))
        cmp -s "$tmp/tc-git.sig" "$tmp/tc-aurgen.sig" ||
            fail "offline verification passed gpg a different signature than git verify-tag for the $tt_case tag object" "$tmp/tc-aurgen.sig"
        cmp -s "$tmp/tc-git.payload" "$tmp/tc-aurgen.payload" ||
            fail "offline verification passed gpg a different payload than git verify-tag for the $tt_case tag object" "$tmp/tc-aurgen.payload"
    else
        tc_gpg_skips=$((tc_gpg_skips + 1))
        [[ ! -e "$tmp/tc-aurgen.sig" ]] || fail "offline verification ran gpg on the $tt_case tag object that git verifies with another backend" "$tmp/tc-aurgen.sig"
    fi
done
git -C "$tag_repo" update-ref refs/tags/v1.2.3 "$fake_tag_oid" || fail "could not restore the signed-tag fixture"
git -C "$tag_repo" config --unset gpg.openpgp.program
(( tc_gpg_runs > 0 && tc_gpg_skips > 0 )) || fail "trailing-data capture cases did not cover both backends (gpg=$tc_gpg_runs other=$tc_gpg_skips)"

# 9. Context-aware Next: command at the end of local, git, and aur (dry-run and real run, with and without AUR clone)
next_bin="$tmp/next-bin"
cp -a "$base_bin" "$next_bin"
cat > "$next_bin/makepkg" <<'EOF'
#!/bin/bash
if [[ "$*" == *"--printsrcinfo"* ]]; then
    pkg_name="ready-demo"
    if [[ -f PKGBUILD ]]; then
        pkg_name="$(awk -F= '/^[[:space:]]*pkgname[[:space:]]*=/ { gsub(/[[:space:]"'\'']/, "", $2); print $2; exit }' PKGBUILD)"
        [[ -n "$pkg_name" ]] || pkg_name="ready-demo"
    fi
    printf 'pkgbase = %s\n\tpkgver = 1.2.3\n\tpkgrel = 1\n\tpkgname = %s\n' "$pkg_name" "$pkg_name"
    exit 0
fi
if [[ "$*" == *"--packagelist"* ]]; then
    pkg="$PWD/ready-demo-1.2.3-1-any.pkg.tar.zst"
    : > "$pkg"
    printf '%s\n' "$pkg"
    exit 0
fi
exit 0
EOF
chmod +x "$next_bin/makepkg"
for tool in tar gzip cmp diff flock timeout perl wc date stat touch xargs mktemp ls sha256sum; do
    tool_path="$(command -v "$tool" || true)"
    [[ -n "$tool_path" ]] && ln -sf "$tool_path" "$next_bin/$tool"
done

rm -rf "$XDG_DATA_HOME/aurgen/aur/ready-demo" "$XDG_DATA_HOME/aurgen/aur/ready-demo-git"

# local --dry-run -> Next: aurgen local
if ! (cd "$ready_repo" && PATH="$next_bin" "$ROOT/bin/aurgen" -n --dry-run local) >|"$tmp/next-local-dry.out" 2>|"$tmp/next-local-dry.err"; then
    fail "--dry-run local failed" "$tmp/next-local-dry.err"
fi
grep -Fxq "Next: aurgen local" "$tmp/next-local-dry.out" || fail "--dry-run local should print Next: aurgen local" "$tmp/next-local-dry.out"
[[ "$(grep -c '^Next: ' "$tmp/next-local-dry.out")" -eq 1 ]] || fail "--dry-run local should print Next: once" "$tmp/next-local-dry.out"

# local real run -> Next: aurgen aur (or aurgen git)
if ! (cd "$ready_repo" && PATH="$next_bin" "$ROOT/bin/aurgen" -n local) >|"$tmp/next-local-real.out" 2>|"$tmp/next-local-real.err"; then
    fail "local failed" "$tmp/next-local-real.err"
fi
grep -Exq "Next: aurgen (aur|git)" "$tmp/next-local-real.out" || fail "local should print Next: aurgen aur (or aurgen git)" "$tmp/next-local-real.out"
[[ "$(grep -c '^Next: ' "$tmp/next-local-real.out")" -eq 1 ]] || fail "local should print Next: once" "$tmp/next-local-real.out"

# git --dry-run -> Next: aurgen git (the real run comes next)
if ! (cd "$ready_repo" && PATH="$next_bin" "$ROOT/bin/aurgen" -n --dry-run git) >|"$tmp/next-git-dry-nocln.out" 2>|"$tmp/next-git-dry-nocln.err"; then
    fail "--dry-run git (no clone) failed" "$tmp/next-git-dry-nocln.err"
fi
grep -Fxq "Next: aurgen git" "$tmp/next-git-dry-nocln.out" || fail "--dry-run git should print Next: aurgen git" "$tmp/next-git-dry-nocln.out"
[[ "$(grep -c '^Next: ' "$tmp/next-git-dry-nocln.out")" -eq 1 ]] || fail "--dry-run git without clone should print Next: once" "$tmp/next-git-dry-nocln.out"

# aur --dry-run -> Next: aurgen aur (and no static block)
if ! (cd "$ready_repo" && GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN PATH="$next_bin" "$ROOT/bin/aurgen" -n --dry-run aur) >|"$tmp/next-aur-dry-nocln.out" 2>|"$tmp/next-aur-dry-nocln.err"; then
    fail "--dry-run aur (no clone) failed" "$tmp/next-aur-dry-nocln.err"
fi
grep -Fxq "Next: aurgen aur" "$tmp/next-aur-dry-nocln.out" || fail "--dry-run aur should print Next: aurgen aur" "$tmp/next-aur-dry-nocln.out"
[[ "$(grep -c '^Next: ' "$tmp/next-aur-dry-nocln.out")" -eq 1 ]] || fail "--dry-run aur without clone should print Next: once" "$tmp/next-aur-dry-nocln.out"
if grep -Fq "=== AUR Integration Available ===" "$tmp/next-aur-dry-nocln.out"; then
    fail "mode_aur still printed static AUR Integration Available block" "$tmp/next-aur-dry-nocln.out"
fi

# A real git run without an AUR clone -> Next: aurgen aur-init
if ! (cd "$ready_repo" && PATH="$next_bin" "$ROOT/bin/aurgen" -n git) >|"$tmp/next-git-real-nocln.out" 2>|"$tmp/next-git-real-nocln.err"; then
    fail "git (no clone) failed" "$tmp/next-git-real-nocln.err"
fi
grep -Fxq "Next: aurgen aur-init" "$tmp/next-git-real-nocln.out" || fail "git without clone should print Next: aurgen aur-init" "$tmp/next-git-real-nocln.out"

# Initialize AUR clones for ready-demo and ready-demo-git -> Next: aurgen aur-deploy
mkdir -p "$XDG_DATA_HOME/aurgen/aur/ready-demo" "$XDG_DATA_HOME/aurgen/aur/ready-demo-git"
git -C "$XDG_DATA_HOME/aurgen/aur/ready-demo" init -q
git -C "$XDG_DATA_HOME/aurgen/aur/ready-demo-git" init -q
git -C "$XDG_DATA_HOME/aurgen/aur/ready-demo" remote add origin "ssh://aur@aur.archlinux.org/ready-demo.git"
git -C "$XDG_DATA_HOME/aurgen/aur/ready-demo-git" remote add origin "ssh://aur@aur.archlinux.org/ready-demo-git.git"

if ! (cd "$ready_repo" && PATH="$next_bin" "$ROOT/bin/aurgen" -n --dry-run git) >|"$tmp/next-git-dry-cln.out" 2>|"$tmp/next-git-dry-cln.err"; then
    fail "--dry-run git (with clone) failed" "$tmp/next-git-dry-cln.err"
fi
grep -Fxq "Next: aurgen git" "$tmp/next-git-dry-cln.out" || fail "--dry-run git with clone should print Next: aurgen git" "$tmp/next-git-dry-cln.out"

if ! (cd "$ready_repo" && PATH="$next_bin" "$ROOT/bin/aurgen" -n git) >|"$tmp/next-git-real-cln.out" 2>|"$tmp/next-git-real-cln.err"; then
    fail "git (with clone) failed" "$tmp/next-git-real-cln.err"
fi
grep -Fxq "Next: aurgen aur-deploy" "$tmp/next-git-real-cln.out" || fail "git with clone should print Next: aurgen aur-deploy" "$tmp/next-git-real-cln.out"

if ! (cd "$ready_repo" && GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN PATH="$next_bin" "$ROOT/bin/aurgen" -n --dry-run aur) >|"$tmp/next-aur-dry-cln.out" 2>|"$tmp/next-aur-dry-cln.err"; then
    fail "--dry-run aur (with clone) failed" "$tmp/next-aur-dry-cln.err"
fi
grep -Fxq "Next: aurgen aur" "$tmp/next-aur-dry-cln.out" || fail "--dry-run aur with clone should print Next: aurgen aur" "$tmp/next-aur-dry-cln.out"

if ! (cd "$ready_repo" && GPG_KEY_ID=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$next_bin" "$ROOT/bin/aurgen" -n --no-wait aur) >|"$tmp/next-aur-real-cln.out" 2>|"$tmp/next-aur-real-cln.err"; then
    fail "aur (with clone) failed" "$tmp/next-aur-real-cln.err"
fi
grep -Fxq "Next: aurgen aur-deploy" "$tmp/next-aur-real-cln.out" || fail "aur with clone should print Next: aurgen aur-deploy" "$tmp/next-aur-real-cln.out"

# 10. A -c config is kept in the suggested next command (doctor and a dry run).
cp "$ready_repo/aur/aurgen.install.yaml" "$tmp/alt-config.yaml" 2>/dev/null || printf 'package:\n  name: ready-demo\n' > "$tmp/alt-config.yaml"
(cd "$ready_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$base_bin" "$ROOT/bin/aurgen" -n -c "$tmp/alt-config.yaml" doctor) >|"$tmp/next-c-doctor.out" 2>|"$tmp/next-c-doctor.err" || true
grep -Fxq "Next: aurgen -c $(printf '%q' "$tmp/alt-config.yaml") -d local" "$tmp/next-c-doctor.out" || fail "doctor -c should keep -c in its Next: command" "$tmp/next-c-doctor.out"
(cd "$ready_repo" && PATH="$next_bin" "$ROOT/bin/aurgen" -n -c "$tmp/alt-config.yaml" --dry-run local) >|"$tmp/next-c-local.out" 2>|"$tmp/next-c-local.err" || true
grep -Fxq "Next: aurgen -c $(printf '%q' "$tmp/alt-config.yaml") local" "$tmp/next-c-local.out" || fail "a -c dry-run local should keep -c in its Next: command" "$tmp/next-c-local.out"

# 11. Next: is the last line of a real aur run, after the PKGBUILD-changed hint.
printf '# edited by hand\n' >> "$ready_repo/aur/PKGBUILD"
(cd "$ready_repo" && GPG_KEY_ID=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$next_bin" "$ROOT/bin/aurgen" -n --no-wait aur) >|"$tmp/next-aur-last.out" 2>|"$tmp/next-aur-last.err" || fail "aur after a PKGBUILD edit failed" "$tmp/next-aur-last.err"
grep -Fq "Changes since the previous PKGBUILD" "$tmp/next-aur-last.out" || fail "aur after a PKGBUILD edit did not print the changes hint" "$tmp/next-aur-last.out"
[[ "$(grep -v '^[[:space:]]*$' "$tmp/next-aur-last.out" | tail -n 1)" == "Next: aurgen aur-deploy" ]] || fail "Next: should be the last line of an aur run" "$tmp/next-aur-last.out"

# 12. VERSION ahead of the latest version tag: the tag still wins, so doctor warns.
vc_bin="$tmp/vercmp-bin"
cp -a "$base_bin" "$vc_bin"
ln -sf "$(command -v vercmp)" "$vc_bin/vercmp"
printf 'package:\n  source: archive\n' >| "$tag_repo/aur/aurgen.install.yaml"
git -C "$tag_repo" tag -f -a v1.2.3 -m v1.2.3 >/dev/null 2>&1
printf '1.3.0\n' >| "$tag_repo/VERSION"
(cd "$tag_repo" && PATH="$vc_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ver-ahead.out" 2>|"$tmp/ver-ahead.err" || true
grep -Eq '\[WARN\][[:space:]]+Version:.*1\.2\.3 \(tag\); VERSION says 1\.3\.0' "$tmp/ver-ahead.out" || fail "VERSION ahead of the tag was not reported" "$tmp/ver-ahead.out"
grep -Fq "git tag -a v1.3.0 -m 'v1.3.0'" "$tmp/ver-ahead.out" || fail "VERSION ahead of the tag did not hint the tag command" "$tmp/ver-ahead.out"
printf '1.2.3\n' >| "$tag_repo/VERSION"
(cd "$tag_repo" && PATH="$vc_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ver-same.out" 2>|"$tmp/ver-same.err" || true
grep -Eq '\[PASS\][[:space:]]+Version:.*1\.2\.3 \(tag\)' "$tmp/ver-same.out" || fail "a VERSION equal to the tag should pass" "$tmp/ver-same.out"
printf -- '-h\n' >| "$tag_repo/VERSION"
(cd "$tag_repo" && PATH="$vc_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ver-dash.out" 2>|"$tmp/ver-dash.err" || true
grep -Eq '\[PASS\][[:space:]]+Version:.*1\.2\.3 \(tag\)' "$tmp/ver-dash.out" || fail "a leading-dash VERSION behind a valid tag should not break doctor" "$tmp/ver-dash.out"
if grep -Fq 'arithmetic syntax error' "$tmp/ver-dash.err"; then
    fail "leading-dash VERSION caused arithmetic syntax error in doctor" "$tmp/ver-dash.err"
fi
printf '2.0.0-rc1\n' >| "$tag_repo/VERSION"
git -C "$tag_repo" tag -f -a v2.0.0-rc1 -m v2.0.0-rc1 >/dev/null 2>&1
(cd "$tag_repo" && PATH="$vc_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ver-prerelease.out" 2>|"$tmp/ver-prerelease.err" || true
git -C "$tag_repo" tag -d v2.0.0-rc1 >/dev/null 2>&1
grep -Eq "\[WARN\][[:space:]]+Version:.*1\.2\.3 \(tag\); VERSION says 2\.0\.0-rc1, which contains '-'" "$tmp/ver-prerelease.out" \
    || fail "pre-release VERSION with hyphen did not explain pkgver hyphen rule" "$tmp/ver-prerelease.out"
grep -Fq "git tag -a v2.0.0rc1 -m 'v2.0.0rc1'" "$tmp/ver-prerelease.out" \
    || fail "pre-release VERSION did not suggest hyphen-free v2.0.0rc1 tag" "$tmp/ver-prerelease.out"
printf '1.2.3\n' >| "$tag_repo/VERSION"

# 13. --online checks that the release tag of an archive source is on origin (a local bare repo).
ln -sf "$(command -v timeout)" "$vc_bin/timeout"
tag_origin="$tmp/tag-origin.git"
git init -q --bare -b main "$tag_origin"
git -C "$tag_repo" remote set-url origin "$tag_origin"
git -C "$tag_repo" push -q origin HEAD:main 2>/dev/null
(cd "$tag_repo" && GIT_ALLOW_PROTOCOL=file DOCTOR_SSH_STATE=ok PATH="$vc_bin" "$ROOT/bin/aurgen" -n --online doctor) >|"$tmp/rtag-missing.out" 2>|"$tmp/rtag-missing.err" || true
grep -Eq '\[WARN\][[:space:]]+Remote tag:.*v1\.2\.3 is not on origin' "$tmp/rtag-missing.out" || fail "an unpushed release tag was not reported" "$tmp/rtag-missing.out"
grep -Fq "git push origin v1.2.3" "$tmp/rtag-missing.out" || fail "an unpushed release tag did not hint git push" "$tmp/rtag-missing.out"
git -C "$tag_repo" push -q origin v1.2.3 2>/dev/null
(cd "$tag_repo" && GIT_ALLOW_PROTOCOL=file DOCTOR_SSH_STATE=ok PATH="$vc_bin" "$ROOT/bin/aurgen" -n --online doctor) >|"$tmp/rtag-ok.out" 2>|"$tmp/rtag-ok.err" || true
grep -Eq '\[PASS\][[:space:]]+Remote tag:.*v1\.2\.3 is on origin' "$tmp/rtag-ok.out" || fail "a pushed release tag was not reported" "$tmp/rtag-ok.out"
(cd "$tag_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/rtag-offline.out" 2>|"$tmp/rtag-offline.err" || true
if grep -Fq "Remote tag" "$tmp/rtag-offline.out"; then
    fail "offline doctor checked the remote tag" "$tmp/rtag-offline.out"
fi
grep -Eq '\[PASS\][[:space:]]+Release tag:[[:space:]]+v1\.2\.3' "$tmp/rtag-offline.out" || fail "offline doctor did not reach the release tag check" "$tmp/rtag-offline.out"

# 13b. GH_USER overriding the origin owner moves the tag check to its repository, as aur does.
tag_team="$tmp/tag-team.git"
git init -q --bare -b main "$tag_team"
git -C "$tag_repo" remote set-url origin "https://github.com/fork/tool.git"
git -C "$tag_repo" config "url.$tag_origin.insteadOf" "https://github.com/fork/tool.git"
git -C "$tag_repo" config "url.$tag_team.insteadOf" "https://github.com/team/tool.git"
(cd "$tag_repo" && GH_USER=team GIT_ALLOW_PROTOCOL=file DOCTOR_SSH_STATE=ok PATH="$vc_bin" "$ROOT/bin/aurgen" -n --online doctor) >|"$tmp/rtag-team-missing.out" 2>|"$tmp/rtag-team-missing.err" || true
grep -Eq '\[WARN\][[:space:]]+Remote tag:.*v1\.2\.3 is not on https://github\.com/team/tool$' "$tmp/rtag-team-missing.out" || fail "a tag only on origin passed while GH_USER names team" "$tmp/rtag-team-missing.out"
grep -Fq "git push https://github.com/team/tool.git v1.2.3" "$tmp/rtag-team-missing.out" || fail "the push hint should name the GH_USER repository" "$tmp/rtag-team-missing.out"
git -C "$tag_repo" push -q "https://github.com/team/tool.git" v1.2.3 2>/dev/null
(cd "$tag_repo" && GH_USER=team GIT_ALLOW_PROTOCOL=file DOCTOR_SSH_STATE=ok PATH="$vc_bin" "$ROOT/bin/aurgen" -n --online doctor) >|"$tmp/rtag-team-ok.out" 2>|"$tmp/rtag-team-ok.err" || true
grep -Eq '\[PASS\][[:space:]]+Remote tag:.*v1\.2\.3 is on https://github\.com/team/tool$' "$tmp/rtag-team-ok.out" || fail "a tag pushed to the GH_USER repository was not reported" "$tmp/rtag-team-ok.out"

# 13c. A hand-written PKGBUILD.0 (no stamp) whose source stays on $url keeps the check on
# origin under GH_USER, as aur does: the package never downloads from the GH_USER repository.
tag_origin_c="$tmp/tag-origin-c.git"
tag_team_c="$tmp/tag-team-c.git"
git init -q --bare -b main "$tag_origin_c"
git init -q --bare -b main "$tag_team_c"
git -C "$tag_repo" config --unset "url.$tag_origin.insteadOf"
git -C "$tag_repo" config --unset "url.$tag_team.insteadOf"
git -C "$tag_repo" config "url.$tag_origin_c.insteadOf" "https://github.com/fork/tool.git"
git -C "$tag_repo" config "url.$tag_team_c.insteadOf" "https://github.com/team/tool.git"
cat >| "$tag_repo/aur/PKGBUILD.0" <<'EOF'
pkgname=tool
pkgver=1.2.3
pkgrel=1
pkgdesc="Hand-written recipe"
arch=('any')
url="https://github.com/fork/tool"
license=('MIT')
source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")
sha256sums=('SKIP')
EOF
rm -f "$tag_repo/aur/.PKGBUILD.0.stamp"
(cd "$tag_repo" && GH_USER=team GIT_ALLOW_PROTOCOL=file DOCTOR_SSH_STATE=ok PATH="$vc_bin" "$ROOT/bin/aurgen" -n --online doctor) >|"$tmp/rtag-hand-missing.out" 2>|"$tmp/rtag-hand-missing.err" || true
grep -Eq '\[WARN\][[:space:]]+Remote tag:.*v1\.2\.3 is not on origin$' "$tmp/rtag-hand-missing.out" || fail "a hand-written PKGBUILD.0 on \$url should keep the tag check on origin" "$tmp/rtag-hand-missing.out"
grep -Fq "git push origin v1.2.3" "$tmp/rtag-hand-missing.out" || fail "the push hint for a hand-written PKGBUILD.0 should name origin" "$tmp/rtag-hand-missing.out"
if grep -Fq "github.com/team/tool" "$tmp/rtag-hand-missing.out"; then
    fail "a hand-written PKGBUILD.0 on \$url should never hint the GH_USER repository" "$tmp/rtag-hand-missing.out"
fi
git -C "$tag_repo" push -q origin v1.2.3 2>/dev/null
(cd "$tag_repo" && GH_USER=team GIT_ALLOW_PROTOCOL=file DOCTOR_SSH_STATE=ok PATH="$vc_bin" "$ROOT/bin/aurgen" -n --online doctor) >|"$tmp/rtag-hand-ok.out" 2>|"$tmp/rtag-hand-ok.err" || true
grep -Eq '\[PASS\][[:space:]]+Remote tag:.*v1\.2\.3 is on origin$' "$tmp/rtag-hand-ok.out" || fail "a hand-written PKGBUILD.0 with the tag on origin should pass" "$tmp/rtag-hand-ok.out"
rm -f "$tag_repo/aur/PKGBUILD.0"

# A VERSION that is not a valid pkgver fails doctor before a build would.
badver_repo="$tmp/badver-repo"
cp -a "$ready_repo" "$badver_repo"
printf '1.0.1-rc1\n' >| "$badver_repo/VERSION"
badver_rc=0
(cd "$badver_repo" && PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/badver.out" 2>|"$tmp/badver.err" || badver_rc=$?
(( badver_rc != 0 )) || fail "doctor passed an invalid pkgver" "$tmp/badver.out"
grep -Eq '\[FAIL\][[:space:]]+Version:[[:space:]]+1\.0\.1-rc1 \(version-file\) is not a valid pkgver' "$tmp/badver.out" || fail "doctor did not name the invalid pkgver" "$tmp/badver.out"

# GPG_KEY_ID follows select_gpg_key: a 0x key id matches, a one-digit suffix does not.
(cd "$ready_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 GPG_KEY_ID=0x89abcdef01234567 PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/keyid.out" 2>|"$tmp/keyid.err" || true
grep -Eq '\[PASS\][[:space:]]+GPG signing:[[:space:]]+GPG_KEY_ID matched' "$tmp/keyid.out" || fail "doctor did not match a 0x key id" "$tmp/keyid.out"
(cd "$ready_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 GPG_KEY_ID=7 PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/keyid-short.out" 2>|"$tmp/keyid-short.err" || true
grep -Eq '\[FAIL\][[:space:]]+GPG signing:' "$tmp/keyid-short.out" || fail "doctor matched a one-digit GPG_KEY_ID" "$tmp/keyid-short.out"

# TEST_KEY_FOR_DRY_RUN cannot sign a release: doctor marks release repos unready
# (even when package.gpg_key, gpg, or --dry-run is set, and when gpg is absent),
# while non-release source modes stay ready and dry-run packaging still accepts it.
ph_rc=0
(cd "$ready_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/placeholder.out" 2>|"$tmp/placeholder.err" || ph_rc=$?
(( ph_rc != 0 )) || fail "doctor reported a release repo ready with GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN" "$tmp/placeholder.out"
grep -Eq '\[FAIL\][[:space:]]+GPG signing:.*TEST_KEY_FOR_DRY_RUN cannot sign a release' "$tmp/placeholder.out" || fail "doctor did not report TEST_KEY_FOR_DRY_RUN failure" "$tmp/placeholder.out"

ph_json_rc=0
(cd "$ready_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN PATH="$base_bin" "$ROOT/bin/aurgen" --json doctor) >|"$tmp/placeholder.json" 2>|"$tmp/placeholder-json.err" || ph_json_rc=$?
(( ph_json_rc != 0 )) || fail "--json doctor reported a release repo ready with TEST_KEY_FOR_DRY_RUN" "$tmp/placeholder.json"
python3 - "$tmp/placeholder.json" <<'PY' || fail "--json doctor placeholder check invalid" "$tmp/placeholder.json"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    report = json.load(fh)
checks = {check["label"]: check for check in report["checks"]}
assert report["ready"] is False, report
assert checks["GPG signing"]["level"] == "FAIL", checks["GPG signing"]
assert "TEST_KEY_FOR_DRY_RUN" in checks["GPG signing"]["detail"], checks["GPG signing"]
PY

ph_dry_rc=0
(cd "$ready_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN PATH="$base_bin" "$ROOT/bin/aurgen" -n --dry-run doctor) >|"$tmp/placeholder-drydoc.out" 2>|"$tmp/placeholder-drydoc.err" || ph_dry_rc=$?
(( ph_dry_rc != 0 )) || fail "doctor --dry-run reported a release repo ready with TEST_KEY_FOR_DRY_RUN" "$tmp/placeholder-drydoc.out"
grep -Eq '\[FAIL\][[:space:]]+GPG signing:.*TEST_KEY_FOR_DRY_RUN' "$tmp/placeholder-drydoc.out" || fail "doctor --dry-run did not fail TEST_KEY_FOR_DRY_RUN" "$tmp/placeholder-drydoc.out"

nogpg_bin="$tmp/nogpg-bin"
mkdir -p "$nogpg_bin"
for tool in "$base_bin"/*; do
    [[ "$(basename "$tool")" == gpg ]] || ln -sf "$tool" "$nogpg_bin/$(basename "$tool")"
done
ph_nogpg_rc=0
(cd "$fresh_repo" && GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN PATH="$nogpg_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/placeholder-nogpg.out" 2>|"$tmp/placeholder-nogpg.err" || ph_nogpg_rc=$?
(( ph_nogpg_rc != 0 )) || fail "doctor without gpg accepted TEST_KEY_FOR_DRY_RUN on a release repo" "$tmp/placeholder-nogpg.out"
grep -Eq '\[FAIL\][[:space:]]+GPG signing:.*TEST_KEY_FOR_DRY_RUN cannot sign a release' "$tmp/placeholder-nogpg.out" || fail "doctor without gpg did not fail TEST_KEY_FOR_DRY_RUN" "$tmp/placeholder-nogpg.out"

# Dry-run packaging still accepts the placeholder key.
if ! (cd "$ready_repo" && GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN PATH="$next_bin" "$ROOT/bin/aurgen" -n --dry-run aur) >|"$tmp/placeholder-dry-aur.out" 2>|"$tmp/placeholder-dry-aur.err"; then
    fail "dry-run aur packaging should still accept TEST_KEY_FOR_DRY_RUN" "$tmp/placeholder-dry-aur.err"
fi

# Non-release source modes (archive, signed-tag) do not require a release signing key.
ph_src_repo="$tmp/placeholder-source-repo"
cp -a "$ready_repo" "$ph_src_repo"
git -C "$ph_src_repo" tag -f -a v1.2.3 -F - >/dev/null <<'EOF' || fail "could not create signed-tag fixture for placeholder test"
v1.2.3

-----BEGIN PGP SIGNATURE-----

ZmFrZQ==
-----END PGP SIGNATURE-----
EOF
for non_release_src in archive signed-tag; do
    printf 'package:\n  name: ready-demo\n  source: %s\n' "$non_release_src" >| "$ph_src_repo/aur/aurgen.install.yaml"
    if ! (cd "$ph_src_repo" && DOCTOR_TAG_STATUS=VALIDSIG GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ph-$non_release_src.out" 2>|"$tmp/ph-$non_release_src.err"; then
        fail "doctor failed with TEST_KEY_FOR_DRY_RUN when package.source=$non_release_src" "$tmp/ph-$non_release_src.out"
    fi
    grep -Eq "\\[PASS\\][[:space:]]+GPG signing:[[:space:]]+not required \\(package\\.source=${non_release_src}\\)" "$tmp/ph-$non_release_src.out" || fail "doctor did not mark GPG signing as not required for $non_release_src" "$tmp/ph-$non_release_src.out"
done

# Relative aur_integration.ssh_key resolves from PROJECT_ROOT, even when doctor runs in a subdirectory.
ssh_rel_repo="$tmp/ssh-rel-repo"
cp -a "$ready_repo" "$ssh_rel_repo"
mkdir -p "$ssh_rel_repo/sub/keys" "$ssh_rel_repo/keys"
cat >> "$ssh_rel_repo/aur/aurgen.install.yaml" <<'EOF'
aur_integration:
  ssh_key: keys/aur key
EOF
: >| "$ssh_rel_repo/keys/aur key"
if ! (cd "$ssh_rel_repo/sub" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ssh-rel-root.out" 2>|"$tmp/ssh-rel-root.err"; then
    fail "doctor from subdir failed when relative ssh_key exists at project root" "$tmp/ssh-rel-root.out"
fi
grep -Eq "\\[PASS\\][[:space:]]+AUR SSH key:[[:space:]]+${ssh_rel_repo}/keys/aur key$" "$tmp/ssh-rel-root.out" || fail "doctor from subdir did not pass project-root relative ssh_key" "$tmp/ssh-rel-root.out"
! grep -Fq 'ssh-keygen' "$tmp/ssh-rel-root.out" || fail "doctor hinted ssh-keygen although the configured ssh_key exists" "$tmp/ssh-rel-root.out"

# Move the key so it exists only under the invocation directory; doctor must warn like push/probe.
mv -- "$ssh_rel_repo/keys/aur key" "$ssh_rel_repo/sub/keys/aur key"
if ! (cd "$ssh_rel_repo/sub" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ssh-rel-cwd.out" 2>|"$tmp/ssh-rel-cwd.err"; then
    fail "doctor from subdir should exit 0 with warning for missing project-root ssh_key" "$tmp/ssh-rel-cwd.out"
fi
grep -Eq "\\[WARN\\][[:space:]]+AUR SSH key:[[:space:]]+configured file not found: ${ssh_rel_repo}/keys/aur key \\(will fall back to ~/.ssh/config\\)$" "$tmp/ssh-rel-cwd.out" || fail "doctor from subdir did not warn for key present only under invocation directory" "$tmp/ssh-rel-cwd.out"
# The warning names the command that creates the key, with the path shell-quoted so it pastes as is.
printf -v ssh_rel_quoted '%q' "$ssh_rel_repo/keys/aur key"
ssh_rel_hint="Create it with: ssh-keygen -t ed25519 -f $ssh_rel_quoted, then add $ssh_rel_quoted.pub at https://aur.archlinux.org/account (or remove aur_integration.ssh_key)"
grep -Fxq -- "         -> $ssh_rel_hint" "$tmp/ssh-rel-cwd.out" || fail "doctor did not hint how to create the missing ssh_key" "$tmp/ssh-rel-cwd.out"
(cd "$ssh_rel_repo/sub" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$base_bin" "$ROOT/bin/aurgen" --json doctor) >|"$tmp/ssh-rel-cwd.json" 2>|"$tmp/ssh-rel-cwd-json.err" || fail "--json doctor from subdir failed on warning" "$tmp/ssh-rel-cwd-json.err"
python3 - "$tmp/ssh-rel-cwd.json" "$ssh_rel_repo/keys/aur key" "$ssh_rel_hint" <<'PY' || fail "--json doctor subdir ssh_key warning invalid" "$tmp/ssh-rel-cwd.json"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    report = json.load(fh)
checks = {check["label"]: check for check in report["checks"]}
assert report["ready"] is True, report
assert checks["AUR SSH key"]["level"] == "WARN", checks["AUR SSH key"]
assert sys.argv[2] in checks["AUR SSH key"]["detail"], checks["AUR SSH key"]
assert checks["AUR SSH key"]["hints"] == [sys.argv[3]], checks["AUR SSH key"]
PY

# An online SSH denial names the configured key and its .pub when both exist.
mv -- "$ssh_rel_repo/sub/keys/aur key" "$ssh_rel_repo/keys/aur key"
: >| "$ssh_rel_repo/keys/aur key.pub"
if ! (cd "$ssh_rel_repo/sub" && AURGEN_DOCTOR_ONLINE=1 DOCTOR_GH_STATE=ok DOCTOR_SSH_STATE=denied DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ssh-denied-key.out" 2>|"$tmp/ssh-denied-key.err"; then
    fail "online doctor with a denied configured key should exit 0 with warnings" "$tmp/ssh-denied-key.out"
fi
printf -v ssh_denied_quoted '%q' "$ssh_rel_repo/keys/aur key"
ssh_denied_hint="add the public key in $ssh_denied_quoted.pub at https://aur.archlinux.org/account, or load $ssh_denied_quoted into ssh-agent (ssh-add $ssh_denied_quoted)"
ssh_denied_block="$(grep -A1 -E '\[WARN\][[:space:]]+AUR SSH auth:[[:space:]]+permission denied$' "$tmp/ssh-denied-key.out")"
grep -Fxq -- "         -> $ssh_denied_hint" <<< "$ssh_denied_block" || fail "online doctor did not name the configured public key under AUR SSH auth" "$tmp/ssh-denied-key.out"
# Without the .pub file the hint keeps the generic text.
rm -f -- "$ssh_rel_repo/keys/aur key.pub"
if ! (cd "$ssh_rel_repo/sub" && AURGEN_DOCTOR_ONLINE=1 DOCTOR_GH_STATE=ok DOCTOR_SSH_STATE=denied DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ssh-denied-nopub.out" 2>|"$tmp/ssh-denied-nopub.err"; then
    fail "online doctor with a denied key without .pub should exit 0 with warnings" "$tmp/ssh-denied-nopub.out"
fi
ssh_denied_block="$(grep -A1 -E '\[WARN\][[:space:]]+AUR SSH auth:[[:space:]]+permission denied$' "$tmp/ssh-denied-nopub.out")"
grep -Fxq -- "         -> add your public key at https://aur.archlinux.org/account, or load the key into ssh-agent (ssh-add)" <<< "$ssh_denied_block" || fail "online doctor changed the generic denied hint without a .pub file" "$tmp/ssh-denied-nopub.out"


# Compiled sources without a build system get placeholder steps from gen_pkgbuild0, so doctor
# must not call the project no-build because a README.md is present.
cc_repo="$tmp/compiled-repo"
mkdir -p "$cc_repo/src"
printf 'int main(void) { return 0; }\n' > "$cc_repo/src/main.c"
printf '# demo\n' > "$cc_repo/README.md"
git -C "$cc_repo" init -q -b main
git -C "$cc_repo" remote add origin "https://github.com/example/compiled-demo.git"
git -C "$cc_repo" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false add -A
git -C "$cc_repo" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -q -m init
# The tracked-file list (aurgen_ls_files) needs perl.
cc_bin="$tmp/cc-bin"
cp -a "$base_bin" "$cc_bin"
ln -sf "$(command -v perl)" "$cc_bin/perl"
# Usage: run_cc_doctor <name>; writes doctor's report to $tmp/<name>.out
run_cc_doctor() {
    (cd "$cc_repo" && PATH="$cc_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/$1.out" 2>|"$tmp/$1.err"
}
cc_hint='Set package.build and package.post_package'
# A real aur or git run refuses the placeholder package(), so doctor must not call this ready.
if run_cc_doctor cc; then fail "doctor called a project ready whose placeholder recipe aur refuses" "$tmp/cc.out"; fi
grep -Eq '\[FAIL\][[:space:]]+Build system:[[:space:]]+unknown' "$tmp/cc.out" || fail "doctor did not fail a compiled project without install steps" "$tmp/cc.out"
grep -Fq 'unknown (compiled sources found, but no build system detected)' "$tmp/cc.out" || fail "doctor did not say compiled sources were found" "$tmp/cc.out"
grep -Fq -- "$cc_hint" "$tmp/cc.out" || fail "doctor did not hint at package.build and package.post_package" "$tmp/cc.out"
grep -Fq 'post_package: [":"]' "$tmp/cc.out" || fail "doctor did not name the copy-rule confirmation" "$tmp/cc.out"
grep -Fq 'Result: not ready' "$tmp/cc.out" || fail "doctor did not report the refused project as not ready" "$tmp/cc.out"
[[ ! -e "$cc_repo/aur" ]] || fail "doctor created aur/ in the compiled project"
# A helper script beside the sources does not make it a no-build project.
printf '#!/bin/sh\nautoreconf -fi\n' > "$cc_repo/autogen.sh"
chmod +x "$cc_repo/autogen.sh"
git -C "$cc_repo" add autogen.sh
if run_cc_doctor cc-helper; then fail "doctor called a compiled project with autogen.sh ready" "$tmp/cc-helper.out"; fi
grep -Eq '\[FAIL\][[:space:]]+Build system:[[:space:]]+unknown' "$tmp/cc-helper.out" || fail "autogen.sh hid the compiled sources from doctor" "$tmp/cc-helper.out"
# A script project whose only compiled source is a test fixture stays a no-build project.
mkdir -p "$cc_repo/tests/fixtures"
git -C "$cc_repo" mv src/main.c tests/fixtures/sample.c
run_cc_doctor cc-fixture || fail "doctor called a script project with a C fixture not ready" "$tmp/cc-fixture.out"
grep -Eq '\[PASS\][[:space:]]+Build system:[[:space:]]+none' "$tmp/cc-fixture.out" || fail "a C fixture made the script project compiled for doctor" "$tmp/cc-fixture.out"
# Without the executable script only documents and data are left, and the verdict is the same.
chmod -x "$cc_repo/autogen.sh"
run_cc_doctor cc-data || fail "doctor called a data project with a C fixture not ready" "$tmp/cc-data.out"
grep -Eq '\[PASS\][[:space:]]+Build system:[[:space:]]+none' "$tmp/cc-data.out" || fail "a C fixture made the data project compiled for doctor" "$tmp/cc-data.out"
chmod +x "$cc_repo/autogen.sh"
mkdir -p "$cc_repo/src"
git -C "$cc_repo" mv tests/fixtures/sample.c src/main.c
# A valid stamp-less PKGBUILD.0 is hand-written: aur uses it, so doctor only warns.
mkdir -p "$cc_repo/aur"
cat > "$cc_repo/aur/PKGBUILD.0" <<'EOF'
pkgname=compiled-demo
pkgver=0.1.0
pkgrel=1
pkgdesc='Demo'
url='https://github.com/example/compiled-demo'
license=('MIT')
source=()
package() {
    install -Dm755 demo "$pkgdir/usr/bin/demo"
}
EOF
run_cc_doctor cc-hand || true
grep -Eq '\[WARN\][[:space:]]+Build system:[[:space:]]+unknown.*hand-written PKGBUILD\.0' "$tmp/cc-hand.out" || fail "doctor did not warn about the hand-written PKGBUILD.0" "$tmp/cc-hand.out"
# With a stamp the same file is a generated one; an empty file is replaced by a generated one.
: > "$cc_repo/aur/.PKGBUILD.0.stamp"
run_cc_doctor cc-stamp || true
grep -Eq '\[FAIL\][[:space:]]+Build system:' "$tmp/cc-stamp.out" || fail "doctor took a stamped PKGBUILD.0 for a hand-written one" "$tmp/cc-stamp.out"
rm -f -- "$cc_repo/aur/.PKGBUILD.0.stamp"
: >| "$cc_repo/aur/PKGBUILD.0"
run_cc_doctor cc-empty || true
grep -Eq '\[FAIL\][[:space:]]+Build system:' "$tmp/cc-empty.out" || fail "doctor accepted an empty PKGBUILD.0 that aur regenerates" "$tmp/cc-empty.out"
rm -f -- "$cc_repo/aur/PKGBUILD.0"
# package.build alone keeps the placeholder package(); post_package replaces it.
printf 'package:\n  name: compiled-demo\n  build:\n    - cc -o demo src/main.c\n' > "$cc_repo/aur/aurgen.install.yaml"
run_cc_doctor cc-build || true
grep -Eq '\[FAIL\][[:space:]]+Build system:' "$tmp/cc-build.out" || fail "doctor accepted package.build without post_package" "$tmp/cc-build.out"
printf '%s\n' '  post_package:' "    - 'install -Dm755 demo \"\$pkgdir/usr/bin/demo\"'" >> "$cc_repo/aur/aurgen.install.yaml"
run_cc_doctor cc-post || fail "doctor failed a compiled project with post_package" "$tmp/cc-post.out"
grep -Eq '\[WARN\][[:space:]]+Build system:[[:space:]]+unknown.*package\.post_package is the install step' "$tmp/cc-post.out" || fail "doctor did not name package.post_package as the install step" "$tmp/cc-post.out"
if grep -Fq -- "$cc_hint" "$tmp/cc-post.out"; then fail "doctor asked for the post_package that is already set" "$tmp/cc-post.out"; fi
# A tracked configure.ac is a build system: the generated recipe has real install steps.
rm -rf -- "$cc_repo/aur"
printf 'AC_INIT([demo], [1.0])\nAC_OUTPUT\n' > "$cc_repo/configure.ac"
run_cc_doctor cc-untracked-ac || true
grep -Eq '\[FAIL\][[:space:]]+Build system:[[:space:]]+unknown' "$tmp/cc-untracked-ac.out" || fail "doctor accepted an untracked configure.ac" "$tmp/cc-untracked-ac.out"
git -C "$cc_repo" add configure.ac
# The generated make check is verified against HEAD.
git -C "$cc_repo" -c user.name=t -c user.email=t@example.com commit -q -m autotools
run_cc_doctor cc-autotools || fail "doctor called an Autotools project not ready" "$tmp/cc-autotools.out"
grep -Eq '\[PASS\][[:space:]]+Build system:[[:space:]]+autotools$' "$tmp/cc-autotools.out" || fail "doctor did not detect Autotools" "$tmp/cc-autotools.out"
# The keys that replace the Autotools steps get the verdicts of an undetected build system.
mkdir -p "$cc_repo/aur"
printf 'package:\n  name: compiled-demo\n  build:\n    - ./configure --prefix=/usr && make\n' > "$cc_repo/aur/aurgen.install.yaml"
run_cc_doctor cc-ac-build || true
grep -Eq '\[FAIL\][[:space:]]+Build system:[[:space:]]+unknown.*replaces all generated Autotools steps' "$tmp/cc-ac-build.out" || fail "doctor accepted an Autotools package.build without post_package" "$tmp/cc-ac-build.out"
printf '%s\n' '  post_package:' "    - 'make DESTDIR=\"\$pkgdir\" install'" >> "$cc_repo/aur/aurgen.install.yaml"
run_cc_doctor cc-ac-post || fail "doctor failed an Autotools project with its own steps" "$tmp/cc-ac-post.out"
grep -Eq '\[WARN\][[:space:]]+Build system:[[:space:]]+unknown.*package\.post_package is the install step' "$tmp/cc-ac-post.out" || fail "doctor hid that post_package replaces the Autotools steps" "$tmp/cc-ac-post.out"
# Without compiled sources or payload files the detail still says nothing was found.
bare_repo="$tmp/bare-repo"
mkdir -p "$bare_repo"
git -C "$bare_repo" init -q -b main
git -C "$bare_repo" remote add origin "https://github.com/example/bare-demo.git"
(cd "$bare_repo" && PATH="$cc_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/bare.out" 2>|"$tmp/bare.err" || true
grep -Eq '\[WARN\][[:space:]]+Build system:[[:space:]]+unknown \(no manifest or payload files found\)$' "$tmp/bare.out" || fail "doctor changed the build system detail of an empty project" "$tmp/bare.out"


# A check() make target the Makefile lacks fails doctor, as aurgen aur would refuse it.
ct_repo="$tmp/check-target-repo"
cp -a "$ready_repo" "$ct_repo"
rm -f "$ct_repo/aur/.PKGBUILD.0.stamp" # This fixture supplies its own check().
printf 'all:\n\t@true\n' > "$ct_repo/Makefile"
git -C "$ct_repo" add Makefile
git -C "$ct_repo" -c commit.gpgsign=false commit -q -m makefile
printf 'pkgname=ready-demo\npkgver=1.2.3\npkgrel=1\ncheck() {\n  cd "$srcdir/$pkgname-$pkgver"\n  make check\n}\n' > "$ct_repo/aur/PKGBUILD.0"
ct_rc=0
(cd "$ct_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ct.out" 2>|"$tmp/ct.err" || ct_rc=$?
(( ct_rc != 0 )) || fail "doctor passed a check() target the Makefile lacks" "$tmp/ct.out"
grep -Eq "\[FAIL\][[:space:]]+Check target:[[:space:]]+check\(\) runs 'make check', but the Makefile at HEAD has no 'check' target" "$tmp/ct.out" || fail "doctor did not name the missing check target" "$tmp/ct.out"
printf 'all:\n\t@true\ncheck:\n\t@true\n' > "$ct_repo/Makefile"
git -C "$ct_repo" -c commit.gpgsign=false commit -q -am "check target"
(cd "$ct_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ct-ok.out" 2>|"$tmp/ct-ok.err" || true
if grep -Fq 'Check target' "$tmp/ct-ok.out"; then fail "doctor reported a check target the Makefile has" "$tmp/ct-ok.out"; fi
# A Makefile that includes another may define the target there: doctor warns, as aur does.
printf 'include extra.mk\nall:\n\t@true\n' > "$ct_repo/Makefile"
git -C "$ct_repo" -c commit.gpgsign=false commit -q -am "include"
(cd "$ct_repo" && DOCTOR_TEST_GPG_FPR=0123456789ABCDEF0123456789ABCDEF01234567 PATH="$base_bin" "$ROOT/bin/aurgen" -n doctor) >|"$tmp/ct-inc.out" 2>|"$tmp/ct-inc.err" || true
grep -Eq '\[WARN\][[:space:]]+Check target:.*may come from an included file' "$tmp/ct-inc.out" || fail "doctor did not warn about a check target an included Makefile may define" "$tmp/ct-inc.out"

# Offline doctor must not retrieve or import keys even when GnuPG automatic key retrieval is enabled.
real_gpg="$(command -v gpg || true)"
[[ -n "$real_gpg" ]] || fail "required host helper missing: gpg"
real_gpg_bin="$tmp/real-gpg-bin"
cp -a "$base_bin" "$real_gpg_bin"
ln -sf "$real_gpg" "$real_gpg_bin/gpg"

signer_gnupg="$tmp/gnupg-signer"
verifier_gnupg="$tmp/gnupg-verifier"
mkdir -m 700 "$signer_gnupg" "$verifier_gnupg"
if ! gpg --homedir "$signer_gnupg" --batch --passphrase '' --quick-gen-key 'Tag Signer <tag-signer@example.com>' default default never >|"$tmp/ks-keygen.out" 2>&1; then
    fail "could not generate ephemeral tag signing key" "$tmp/ks-keygen.out"
fi
signer_fpr="$(gpg --homedir "$signer_gnupg" --batch --with-colons --list-secret-keys 'tag-signer@example.com' 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')"
[[ -n "$signer_fpr" ]] || fail "could not read ephemeral tag signing key fingerprint"
gpg --homedir "$signer_gnupg" --armor --export "$signer_fpr" >|"$tmp/signer-pub.asc" 2>|"$tmp/ks-export.err" || fail "could not export ephemeral public key" "$tmp/ks-export.err"

signed_offline_repo="$tmp/signed-offline-repo"
cp -a "$ready_repo" "$signed_offline_repo"
rm -f "$signed_offline_repo/aur/PKGBUILD" "$signed_offline_repo/aur/PKGBUILD.0" "$signed_offline_repo/aur/.SRCINFO"
cat >| "$signed_offline_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  name: ready-demo
  source: signed-tag
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: []
EOF
if ! GNUPGHOME="$signer_gnupg" git -C "$signed_offline_repo" -c user.signingkey="$signer_fpr" tag -s v1.2.3 -m 'v1.2.3' >|"$tmp/ks-tag.out" 2>&1; then
    fail "could not create real signed tag fixture" "$tmp/ks-tag.out"
fi

ks_log="$tmp/keyserver.log"
ks_port_file="$tmp/keyserver.port"
: >| "$ks_log"
python3 - "$tmp/signer-pub.asc" "$ks_log" "$ks_port_file" <<'PY' &
import http.server, socketserver, sys

pub = open(sys.argv[1], "rb").read()
log_path = sys.argv[2]
port_path = sys.argv[3]

class ReusableTCPServer(socketserver.TCPServer):
    allow_reuse_address = True

class KeyserverHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(log_path, "a", encoding="utf-8") as fh:
            fh.write(self.path + "\n")
            fh.flush()
        self.send_response(200)
        self.send_header("Content-Type", "application/pgp-keys")
        self.send_header("Content-Length", str(len(pub)))
        self.end_headers()
        self.wfile.write(pub)

    def log_message(self, format, *args):
        pass

server = ReusableTCPServer(("127.0.0.1", 0), KeyserverHandler)
with open(port_path, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()
PY
ks_pid=$!
for _ in $(seq 1 50); do
    [[ -s "$ks_port_file" ]] && break
    sleep 0.1
done
ks_port="$(cat "$ks_port_file" 2>/dev/null || true)"
[[ "$ks_port" =~ ^[0-9]+$ ]] || fail "local keyserver fixture did not start"

cat >| "$verifier_gnupg/gpg.conf" <<EOF
auto-key-retrieve
keyserver-options auto-key-retrieve
keyserver hkp://127.0.0.1:${ks_port}
EOF
cat >| "$verifier_gnupg/dirmngr.conf" <<EOF
keyserver hkp://127.0.0.1:${ks_port}
disable-ipv6
EOF

# Unknown signer: offline doctor must fail verification without requesting or importing the key.
unk_rc=0
(
    cd "$signed_offline_repo" || exit 1
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
    GNUPGHOME="$verifier_gnupg" PATH="$real_gpg_bin" "$ROOT/bin/aurgen" -n doctor
) >|"$tmp/ks-unk.out" 2>|"$tmp/ks-unk.err" || unk_rc=$?
(( unk_rc != 0 )) || fail "offline doctor passed an unknown signed-tag signer with auto-key-retrieve enabled" "$tmp/ks-unk.out"
grep -Eq '\[FAIL\][[:space:]]+Release tag:[[:space:]]+v1\.2\.3 signature verification failed' "$tmp/ks-unk.out" || fail "offline doctor did not report signature verification failure for unknown signer" "$tmp/ks-unk.out"
[[ ! -s "$ks_log" ]] || fail "offline doctor requested a key from the keyserver" "$ks_log"
if grep -q '^pub:' < <(gpg --homedir "$verifier_gnupg" --batch --with-colons --list-keys 2>/dev/null); then
    fail "offline doctor imported a key into the fixture keyring"
fi

unk_json_rc=0
(
    cd "$signed_offline_repo" || exit 1
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
    GNUPGHOME="$verifier_gnupg" PATH="$real_gpg_bin" "$ROOT/bin/aurgen" --json doctor
) >|"$tmp/ks-unk.json" 2>|"$tmp/ks-unk-json.err" || unk_json_rc=$?
(( unk_json_rc != 0 )) || fail "offline --json doctor passed an unknown signed-tag signer" "$tmp/ks-unk.json"
python3 - "$tmp/ks-unk.json" <<'PY' || fail "offline --json doctor report invalid for unknown signer" "$tmp/ks-unk.json"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    report = json.load(fh)
checks = {check["label"]: check for check in report["checks"]}
assert report["ready"] is False, report
assert checks["Release tag"]["level"] == "FAIL", checks["Release tag"]
assert "signature verification failed" in checks["Release tag"]["detail"], checks["Release tag"]
PY
[[ ! -s "$ks_log" ]] || fail "offline --json doctor requested a key from the keyserver" "$ks_log"
if grep -q '^pub:' < <(gpg --homedir "$verifier_gnupg" --batch --with-colons --list-keys 2>/dev/null); then
    fail "offline --json doctor imported a key into the fixture keyring"
fi

# Configured gpg.openpgp.program is still honored while keeping verification offline.
custom_gpg_log="$tmp/custom-gpg.log"
: >| "$custom_gpg_log"
cat >| "$tmp/custom-gpg" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$custom_gpg_log"
exec "$real_gpg" "\$@"
EOF
chmod +x "$tmp/custom-gpg"
git -C "$signed_offline_repo" config gpg.openpgp.program "$tmp/custom-gpg"
custom_rc=0
(
    cd "$signed_offline_repo" || exit 1
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
    GNUPGHOME="$verifier_gnupg" PATH="$real_gpg_bin" "$ROOT/bin/aurgen" -n doctor
) >|"$tmp/ks-custom.out" 2>|"$tmp/ks-custom.err" || custom_rc=$?
git -C "$signed_offline_repo" config --unset gpg.openpgp.program
(( custom_rc != 0 )) || fail "offline doctor with custom gpg.openpgp.program passed unknown signer" "$tmp/ks-custom.out"
[[ -s "$custom_gpg_log" ]] || fail "offline doctor ignored configured gpg.openpgp.program" "$tmp/ks-custom.err"
[[ ! -s "$ks_log" ]] || fail "offline doctor with custom gpg.openpgp.program requested a key" "$ks_log"
if grep -q '^pub:' < <(gpg --homedir "$verifier_gnupg" --batch --with-colons --list-keys 2>/dev/null); then
    fail "offline doctor with custom gpg.openpgp.program imported a key"
fi

# With both gpg.openpgp.program and gpg.program set, offline doctor runs the same program
# git verify-tag runs for the repo, in either config order. The stubs never reach real gpg,
# so neither verifier can retrieve or import a key.
for gp_name in openpgp legacy; do
    cat >| "$tmp/gp-$gp_name" <<EOF
#!/bin/bash
printf '%s\n' "$gp_name" >> "$tmp/gp-run.log"
cat >/dev/null
exit 1
EOF
    chmod +x "$tmp/gp-$gp_name"
done
for gp_order in openpgp-first legacy-first; do
    if [[ "$gp_order" == openpgp-first ]]; then
        git -C "$signed_offline_repo" config gpg.openpgp.program "$tmp/gp-openpgp"
        git -C "$signed_offline_repo" config gpg.program "$tmp/gp-legacy"
    else
        git -C "$signed_offline_repo" config gpg.program "$tmp/gp-legacy"
        git -C "$signed_offline_repo" config gpg.openpgp.program "$tmp/gp-openpgp"
    fi
    : >| "$tmp/gp-run.log"
    (
        cd "$signed_offline_repo" || exit 1
        GNUPGHOME="$verifier_gnupg" PATH="$real_gpg_bin" git verify-tag v1.2.3
    ) >|"$tmp/gp-git.out" 2>&1 || true
    gp_git_ran="$(<"$tmp/gp-run.log")"
    : >| "$tmp/gp-run.log"
    gp_rc=0
    (
        cd "$signed_offline_repo" || exit 1
        unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
        GNUPGHOME="$verifier_gnupg" PATH="$real_gpg_bin" "$ROOT/bin/aurgen" -n doctor
    ) >|"$tmp/gp-doctor.out" 2>|"$tmp/gp-doctor.err" || gp_rc=$?
    gp_doctor_ran="$(<"$tmp/gp-run.log")"
    git -C "$signed_offline_repo" config --unset gpg.openpgp.program
    git -C "$signed_offline_repo" config --unset gpg.program
    [[ "$gp_git_ran" == openpgp || "$gp_git_ran" == legacy ]] ||
        fail "git verify-tag ran no configured gpg program ($gp_order)" "$tmp/gp-git.out"
    [[ "$gp_doctor_ran" == "$gp_git_ran" ]] ||
        fail "offline doctor ran '$gp_doctor_ran' but git verify-tag ran '$gp_git_ran' ($gp_order)" "$tmp/gp-doctor.err"
    (( gp_rc != 0 )) || fail "offline doctor passed with a failing gpg program ($gp_order)" "$tmp/gp-doctor.out"
done
[[ ! -s "$ks_log" ]] || fail "gpg program precedence checks requested a key" "$ks_log"

# Known signer already in the fixture keyring verifies successfully with automatic retrieval still enabled.
gpg --homedir "$verifier_gnupg" --batch --import "$tmp/signer-pub.asc" >|"$tmp/ks-import.out" 2>&1 || fail "could not import signer key into fixture keyring" "$tmp/ks-import.out"
known_rc=0
(
    cd "$signed_offline_repo" || exit 1
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
    GNUPGHOME="$verifier_gnupg" PATH="$real_gpg_bin" "$ROOT/bin/aurgen" -n doctor
) >|"$tmp/ks-known.out" 2>|"$tmp/ks-known.err" || known_rc=$?
(( known_rc == 0 )) || fail "offline doctor failed for signer already in keyring" "$tmp/ks-known.out"
grep -Eq '\[PASS\][[:space:]]+Release tag:[[:space:]]+v1\.2\.3$' "$tmp/ks-known.out" || fail "offline doctor did not pass Release tag for known signer" "$tmp/ks-known.out"
[[ ! -s "$ks_log" ]] || fail "offline doctor contacted keyserver for signer already in keyring" "$ks_log"

# Offline tag verification honors gpg.minTrustLevel just like git verify-tag.
git -C "$signed_offline_repo" config gpg.minTrustLevel fully
trust_rc=0
(
    cd "$signed_offline_repo" || exit 1
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
    GNUPGHOME="$verifier_gnupg" PATH="$real_gpg_bin" "$ROOT/bin/aurgen" -n doctor
) >|"$tmp/ks-trust.out" 2>|"$tmp/ks-trust.err" || trust_rc=$?
git -C "$signed_offline_repo" config --unset gpg.minTrustLevel
(( trust_rc != 0 )) || fail "offline doctor ignored gpg.minTrustLevel=fully for an untrusted signer" "$tmp/ks-trust.out"
grep -Eq '\[FAIL\][[:space:]]+Release tag:[[:space:]]+v1\.2\.3 signature verification failed' "$tmp/ks-trust.out" || fail "offline doctor did not report verification failure under gpg.minTrustLevel=fully" "$tmp/ks-trust.out"

# Tag objects with data after the signature footer (or without a footer) get the same
# accept/reject verdict from offline doctor as from git verify-tag.
signed_tag_oid="$(git -C "$signed_offline_repo" rev-parse refs/tags/v1.2.3)"
git -C "$signed_offline_repo" cat-file tag "$signed_tag_oid" >| "$tmp/tt-raw" || fail "could not read signed tag object"
grep -q '^-----END PGP SIGNATURE-----$' "$tmp/tt-raw" || fail "signed tag fixture has no signature footer" "$tmp/tt-raw"
tt_accepts=0
tt_rejects=0
for tt_case in "${trailing_tag_cases[@]}"; do
    tt_file="$tmp/tt-$tt_case"
    write_trailing_tag "$tt_case" "$tmp/tt-raw" "$tt_file"
    tt_oid="$(git -C "$signed_offline_repo" hash-object -t tag -w --stdin < "$tt_file" 2>"$tmp/tt-hash.err")" ||
        fail "could not write $tt_case tag object" "$tmp/tt-hash.err"
    git -C "$signed_offline_repo" update-ref refs/tags/v1.2.3 "$tt_oid" || fail "could not point v1.2.3 at the $tt_case tag object"
    git_rc=0
    GNUPGHOME="$verifier_gnupg" git -C "$signed_offline_repo" verify-tag refs/tags/v1.2.3 >|"$tmp/tt-git.out" 2>&1 || git_rc=$?
    tt_rc=0
    (
        cd "$signed_offline_repo" || exit 1
        unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
        GNUPGHOME="$verifier_gnupg" PATH="$real_gpg_bin" "$ROOT/bin/aurgen" -n doctor
    ) >|"$tmp/tt-doctor.out" 2>|"$tmp/tt-doctor.err" || tt_rc=$?
    if (( git_rc == 0 )); then
        tt_accepts=$((tt_accepts + 1))
        grep -Eq '\[PASS\][[:space:]]+Release tag:[[:space:]]+v1\.2\.3$' "$tmp/tt-doctor.out" ||
            fail "offline doctor rejected the $tt_case tag object that git verify-tag accepts" "$tmp/tt-doctor.out"
        (( tt_rc == 0 )) || fail "offline doctor failed for the $tt_case tag object that git verify-tag accepts" "$tmp/tt-doctor.out"
    else
        tt_rejects=$((tt_rejects + 1))
        grep -Eq '\[FAIL\][[:space:]]+Release tag:[[:space:]]+v1\.2\.3 signature verification failed' "$tmp/tt-doctor.out" ||
            fail "offline doctor accepted the $tt_case tag object that git verify-tag rejects" "$tmp/tt-doctor.out"
    fi
done
git -C "$signed_offline_repo" update-ref refs/tags/v1.2.3 "$signed_tag_oid" || fail "could not restore the signed v1.2.3 tag"
# Both verdicts occur, so the comparison is not vacuous.
(( tt_accepts > 0 && tt_rejects > 0 )) || fail "trailing-data tag cases did not cover both verdicts (accepts=$tt_accepts rejects=$tt_rejects)"
[[ ! -s "$ks_log" ]] || fail "offline doctor contacted keyserver for trailing-data tag objects" "$ks_log"

# Offline tag verification must work when TMPDIR is mounted noexec (no executed files under TMPDIR).
noexec_tmp="$tmp/noexec-tmp"
mkdir -p "$noexec_tmp"
noexec_bin="$tmp/noexec-bin"
cp -a "$real_gpg_bin" "$noexec_bin"
rm -f "$noexec_bin/chmod" "$noexec_bin/git"
real_git="$(command -v git)"
real_chmod="$(command -v chmod)"
real_find="$(command -v find)"
cat >| "$noexec_bin/chmod" <<EOF
#!/bin/bash
"$real_chmod" "\$@"
rc=\$?
"$real_find" "$noexec_tmp" -type f -exec "$real_chmod" a-x -- {} + 2>/dev/null || true
exit \$rc
EOF
cat >| "$noexec_bin/git" <<EOF
#!/bin/bash
"$real_find" "$noexec_tmp" -type f -exec "$real_chmod" a-x -- {} + 2>/dev/null || true
exec "$real_git" "\$@"
EOF
chmod +x "$noexec_bin/chmod" "$noexec_bin/git"

noexec_rc=0
(
    cd "$signed_offline_repo" || exit 1
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
    TMPDIR="$noexec_tmp" GNUPGHOME="$verifier_gnupg" PATH="$noexec_bin" "$ROOT/bin/aurgen" -n doctor
) >|"$tmp/ks-noexec.out" 2>|"$tmp/ks-noexec.err" || noexec_rc=$?
(( noexec_rc == 0 )) || fail "offline doctor failed for valid signed tag when TMPDIR disallows execution" "$tmp/ks-noexec.out"
grep -Eq '\[PASS\][[:space:]]+Release tag:[[:space:]]+v1\.2\.3$' "$tmp/ks-noexec.out" || fail "offline doctor did not pass Release tag under noexec TMPDIR" "$tmp/ks-noexec.out"
[[ ! -s "$ks_log" ]] || fail "offline doctor contacted keyserver under noexec TMPDIR" "$ks_log"
[[ -z "$(find "$noexec_tmp" -mindepth 1)" ]] || fail "offline doctor left temporary files under TMPDIR"

# Unknown signer under noexec TMPDIR still fails without contacting the keyserver or importing keys.
noexec_unk_gnupg="$tmp/gnupg-noexec-unk"
mkdir -m 700 "$noexec_unk_gnupg"
cp "$verifier_gnupg/gpg.conf" "$verifier_gnupg/dirmngr.conf" "$noexec_unk_gnupg/"
noexec_unk_rc=0
(
    cd "$signed_offline_repo" || exit 1
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
    TMPDIR="$noexec_tmp" GNUPGHOME="$noexec_unk_gnupg" PATH="$noexec_bin" "$ROOT/bin/aurgen" -n doctor
) >|"$tmp/ks-noexec-unk.out" 2>|"$tmp/ks-noexec-unk.err" || noexec_unk_rc=$?
gpgconf --homedir "$noexec_unk_gnupg" --kill all >/dev/null 2>&1 || true
(( noexec_unk_rc != 0 )) || fail "offline doctor passed unknown signer under noexec TMPDIR" "$tmp/ks-noexec-unk.out"
grep -Eq '\[FAIL\][[:space:]]+Release tag:[[:space:]]+v1\.2\.3 signature verification failed' "$tmp/ks-noexec-unk.out" || fail "offline doctor did not report verification failure for unknown signer under noexec TMPDIR" "$tmp/ks-noexec-unk.out"
[[ ! -s "$ks_log" ]] || fail "offline doctor requested a key under noexec TMPDIR" "$ks_log"
if grep -q '^pub:' < <(gpg --homedir "$noexec_unk_gnupg" --batch --with-colons --list-keys 2>/dev/null); then
    fail "offline doctor imported a key under noexec TMPDIR"
fi
[[ -z "$(find "$noexec_tmp" -mindepth 1)" ]] || fail "offline doctor left temporary files under TMPDIR after failure"

kill "$ks_pid" 2>/dev/null || true
wait "$ks_pid" 2>/dev/null || true
ks_pid=""
gpgconf --homedir "$signer_gnupg" --kill all >/dev/null 2>&1 || true
gpgconf --homedir "$verifier_gnupg" --kill all >/dev/null 2>&1 || true

echo "PASS test-doctor.sh"

