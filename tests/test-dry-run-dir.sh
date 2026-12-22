#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# A dry run writes under aur/dry-run/ and leaves published files byte-identical.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-dry-run.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" GNUPGHOME="$tmp/gnupg"
export XDG_CACHE_HOME="$tmp/cache" AURGEN_LOG="$tmp/aurgen.log" AURGEN_ERROR_LOG="$tmp/aurgen-error.log"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
mkdir -m 700 "$GNUPGHOME"
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

fail() {
    printf '%s\n' "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat "$2"
    fi
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub"
printf '#!/bin/bash\nif [[ "${1:-}" == --printsrcinfo ]]; then\n    printf "pkgbase = tmpcleaner\\n"\nfi\nexit 0\n' > "$stub/makepkg"
for tool in updpkgsums curl gh gpg jq namcap; do
    printf '#!/bin/bash\nexit 0\n' > "$stub/$tool"
done
chmod +x "$stub"/*

repo="$tmp/repo"
mkdir -p "$repo"
cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$repo/"
git -C "$repo" init -q -b main
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" config commit.gpgsign false
printf '*.txt text\n' > "$repo/.gitattributes"
cp "$repo/.gitattributes" "$tmp/gitattributes.orig"
git -C "$repo" add -A
git -C "$repo" commit -q -m init
git -C "$repo" remote add origin "https://github.com/eserlxl/tmpCleaner.git"

printf 'published pkgbuild\n' > "$repo/aur/PKGBUILD"
printf 'published srcinfo\n' > "$repo/aur/.SRCINFO"
printf 'published scriptlet\n' > "$repo/aur/published.install"
cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.orig"
cp "$repo/aur/.SRCINFO" "$tmp/SRCINFO.orig"

export PATH="$stub:$PATH"
export XDG_STATE_HOME="$tmp/state"
mkdir -p "$XDG_STATE_HOME"

run_aurgen() {
    local name="$1"
    shift
    if ! (cd "$repo" && "$ROOT/bin/aurgen" -n "$@") >"$tmp/$name.out" 2>"$tmp/$name.err"; then
        fail "aurgen $* failed" "$tmp/$name.err"
    fi
}

assert_no_aur_templates() {
    cmp -s "$tmp/gitattributes.orig" "$repo/.gitattributes" || fail ".gitattributes changed during dry-run/test initialization" "$repo/.gitattributes"
    local f
    for f in PKGBUILD.0 PKGBUILD.0.bak .PKGBUILD.0.stamp PKGBUILD.HEADER aurgen.install.yaml.example linux-tmpcleaner.install; do
        [[ ! -e "$repo/aur/$f" ]] || fail "initialization created aur/$f" "$repo/aur/$f"
    done
}

assert_published_files() {
    cmp -s "$tmp/PKGBUILD.orig" "$repo/aur/PKGBUILD" || fail "published PKGBUILD changed" "$repo/aur/PKGBUILD"
    cmp -s "$tmp/SRCINFO.orig" "$repo/aur/.SRCINFO" || fail "published .SRCINFO changed" "$repo/aur/.SRCINFO"
    cmp -s <(printf 'published scriptlet\n') "$repo/aur/published.install" || fail "published scriptlet changed"
}

assert_published() {
    assert_published_files
    assert_no_aur_templates
    [[ -f "$repo/aur/dry-run/PKGBUILD" ]] || fail "aur/dry-run/PKGBUILD was not written"
    [[ -f "$repo/aur/dry-run/PKGBUILD.0" ]] || fail "aur/dry-run/PKGBUILD.0 was not written"
    [[ -f "$repo/aur/dry-run/.PKGBUILD.0.stamp" ]] || fail "aur/dry-run/.PKGBUILD.0.stamp was not written"
    [[ -s "$repo/aur/dry-run/.SRCINFO" ]] || fail "aur/dry-run/.SRCINFO was not written or is empty"
    # The scriptlet the dry-run PKGBUILD names must sit next to it; stale copies go.
    local named
    named=$(sed -n "s/^install=['\"]\{0,1\}\([^'\"]*\)['\"]\{0,1\}$/\1/p" "$repo/aur/dry-run/PKGBUILD" | head -n 1)
    if [[ -n "$named" ]]; then
        [[ -f "$repo/aur/dry-run/$named" ]] || fail "aur/dry-run/PKGBUILD names $named but the file is missing" "$repo/aur/dry-run/PKGBUILD"
    fi
    [[ ! -e "$repo/aur/dry-run/stale.install" ]] || fail "a stale aur/dry-run/stale.install survived the dry-run cleanup"
    grep -qF 'pkgbase = ' "$repo/aur/dry-run/.SRCINFO" || fail "aur/dry-run/.SRCINFO is missing pkgbase"
    local stray
    stray=$(find "$repo" -path "$repo/aur/dry-run" -prune -o -type f \( -name '*.tar.gz' -o -name '*.tar.gz.sig' -o -name '*.tar.gz.asc' -o -name '*.pkg.tar.*' \) -print)
    [[ -z "$stray" ]] || fail "generated archive outside aur/dry-run/: $stray"
}

expect_unsafe_dir() {
    local dir="$1"
    shift
    if (cd "$repo" && "$ROOT/bin/aurgen" -n "$@") >"$tmp/unsafe.out" 2>&1; then
        fail "aurgen $* accepted the unsafe output directory $dir"
    fi
    grep -Fq "output directory '$dir'" "$tmp/unsafe.out" || fail "aurgen $* did not identify $dir" "$tmp/unsafe.out"
}

expect_unsafe_init_dir() {
    local dir="$1"
    expect_unsafe_dir "$@"
    [[ ! -e "$repo/aur/.gitignore" && ! -e "$repo/aur/.aurgen.lock" && ! -e "$dir/.aurgen.lock" ]] ||
        fail "aurgen wrote an ignore file or lock before rejecting $dir"
}

outside="$tmp/repo-sibling"
mkdir "$outside"
printf 'external scriptlet\n' > "$outside/sentinel.install"
for target in . "$outside"; do
    ln -s -- "$target" "$repo/aur/dry-run"
    expect_unsafe_init_dir "$repo/aur/dry-run" --dry-run local
    expect_unsafe_init_dir "$repo/aur/dry-run" clean
    assert_published_files
    rm -- "$repo/aur/dry-run"
done
printf 'ordinary scratch file\n' > "$repo/aur/dry-run"
for unsafe_cmd in "--dry-run local" "--dry-run aur" "--dry-run git" clean test golden; do
    read -r -a unsafe_args <<< "$unsafe_cmd"
    expect_unsafe_init_dir "$repo/aur/dry-run" "${unsafe_args[@]}"
done
assert_published_files
cmp -s <(printf 'ordinary scratch file\n') "$repo/aur/dry-run" || fail "ordinary file at aur/dry-run changed"
rm -- "$repo/aur/dry-run"
mv -- "$repo/aur" "$tmp/published"
ln -s -- "$outside" "$repo/aur"
expect_unsafe_init_dir "$repo/aur" --dry-run local
expect_unsafe_init_dir "$repo/aur" aur-push
[[ ! -e "$outside/dry-run" ]] || fail "initialization created a scratch directory outside the project"
cmp -s <(printf 'external scriptlet\n') "$outside/sentinel.install" || fail "external scriptlet changed"
rm -- "$repo/aur"
mv -- "$tmp/published" "$repo/aur"

mkdir -p "$repo/aur/dry-run"
printf 'post_install() { :; }\n' > "$repo/aur/dry-run/stale.install"
run_aurgen local --dry-run local
assert_published
run_aurgen git --dry-run git
assert_published

# Test mode initialization must not create or mutate templates or .gitattributes.
if ! (
    cd "$repo" || exit 1
    export LIB_INSTALL_DIR="$ROOT/lib"
    export AURGEN_ERROR_LOG="$tmp/test-init.errlog"
    export AURGEN_LOG="$tmp/test-init.log"
    export AURGEN_MODE=test
    export dry_run=0
    source "$ROOT/lib/init.sh"
    aurgen_init
) >"$tmp/test-init.out" 2>"$tmp/test-init.err"; then
    fail "AURGEN_MODE=test aurgen_init failed" "$tmp/test-init.err"
fi
assert_no_aur_templates

# Stale aur/PKGBUILD.0 + stamp must be read-only under dry-run: no PKGBUILD.0.bak or overwrite in aur/.
cat > "$repo/aur/PKGBUILD.0" <<'EOF'
pkgname=linux-tmpcleaner
pkgver=1.0.0
pkgrel=1
pkgdesc='stale template'
arch=('any')
url='https://github.com/eserlxl/tmpCleaner'
license=('MIT')
source=('tmpcleaner')
EOF
printf 'stale-stamp\n' > "$repo/aur/.PKGBUILD.0.stamp"
cp "$repo/aur/PKGBUILD.0" "$tmp/PKGBUILD0.stale"
rm -rf "$repo/aur/dry-run"

run_aurgen stale --dry-run local
cmp -s "$tmp/PKGBUILD0.stale" "$repo/aur/PKGBUILD.0" || fail "dry-run modified stale aur/PKGBUILD.0"
[[ ! -e "$repo/aur/PKGBUILD.0.bak" ]] || fail "dry-run wrote aur/PKGBUILD.0.bak"
[[ "$(<"$repo/aur/.PKGBUILD.0.stamp")" == "stale-stamp" ]] || fail "dry-run overwrote aur/.PKGBUILD.0.stamp"
[[ ! -e "$repo/aur/linux-tmpcleaner.install" ]] || fail "stale dry-run wrote aur/linux-tmpcleaner.install"
cmp -s "$tmp/gitattributes.orig" "$repo/.gitattributes" || fail "stale dry-run modified .gitattributes"
[[ -f "$repo/aur/dry-run/PKGBUILD.0" ]] || fail "stale dry-run did not write preview PKGBUILD.0"
grep -qF 'pkgname=linux-tmpcleaner' "$repo/aur/dry-run/PKGBUILD.0" || fail "stale dry-run preview PKGBUILD.0 missing pkgname" "$repo/aur/dry-run/PKGBUILD.0"
! grep -qF "pkgdesc='stale template'" "$repo/aur/dry-run/PKGBUILD.0" || fail "stale dry-run reused stale pkgdesc" "$repo/aur/dry-run/PKGBUILD.0"

# Cleanup keeps the scriptlet PKGBUILD.0 names even with an inline comment on install=.
cl_dir="$tmp/cleanup-comment"
cl_reports="$cl_dir/reports"
mkdir -p "$cl_dir/aur/dry-run" "$cl_reports"
printf "pkgname=demo\npkgver=1\npkgrel=1\ninstall='keep.install' # scriptlet\n" >| "$cl_dir/aur/dry-run/PKGBUILD.0"
printf 'keep\n' >| "$cl_dir/aur/dry-run/keep.install"
printf 'stale\n' >| "$cl_dir/aur/dry-run/stale.install"
for name in test-aur-1.log test-local-2.log test-aur-1-notes.log; do
    printf 'prior output\n' > "$cl_reports/$name"
done
ln -s -- "$cl_dir" "$tmp/linked-cleanup"
if ! (
    export AUR_DIR="$cl_dir/aur" OUT_DIR="$cl_dir/aur/dry-run" PKGBUILD0="$cl_dir/aur/dry-run/PKGBUILD.0"
    export PKGBUILD="$cl_dir/aur/dry-run/PKGBUILD" SRCINFO="$cl_dir/aur/dry-run/.SRCINFO" TEST_DIR="$cl_reports"
    export PKGNAME=demo PROJECT_ROOT="$cl_dir" AURGEN_ERROR_LOG="$tmp/cl.err" color_enabled=0 dry_run=1
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/modes/clean.sh
    source "$ROOT/lib/modes/clean.sh"
    if TEST_DIR="$tmp/linked-cleanup/reports" cleanup; then
        fail "cleanup accepted a report directory below a symlink"
    fi
    [[ -f "$cl_reports/test-aur-1.log" ]] || fail "cleanup removed a report through a symlink"
    AURGEN_LOG="$cl_reports/test-local-2.log" cleanup
) >"$tmp/cl.out" 2>&1; then
    fail "cleanup failed in the comment case" "$tmp/cl.out"
fi
[[ -f "$cl_dir/aur/dry-run/keep.install" ]] || fail "cleanup removed the scriptlet named by install= with a comment"
[[ ! -e "$cl_dir/aur/dry-run/stale.install" ]] || fail "cleanup kept a stale scriptlet in the comment case"
[[ ! -e "$cl_reports/test-aur-1.log" ]] || fail "cleanup kept a legacy child report in the caller's report directory"
for name in test-local-2.log test-aur-1-notes.log; do
    grep -Fxq 'prior output' "$cl_reports/$name" || fail "cleanup removed $name from the caller's report directory"
done

# Standalone modes also validate the caller's paths before creating any reports.
for mode in test golden; do
    if (
        cd "$repo" || exit 1
        unset PROJECT_ROOT
        export AUR_DIR="$repo/aur" TEST_DIR="$tmp/new-reports" GOLDEN_DIR="$tmp/linked-cleanup/reports"
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=/dev/null
        source "$ROOT/lib/modes/$mode.sh"
        "mode_$mode"
    ) >"$tmp/sourced.out" 2>&1; then
        fail "sourced $mode accepted a golden directory below a symlink"
    fi
    grep -Fq "output directory '$tmp/linked-cleanup/reports'" "$tmp/sourced.out" || fail "sourced $mode did not identify the unsafe directory" "$tmp/sourced.out"
    [[ ! -e "$tmp/new-reports" ]] || fail "sourced $mode created reports before validating the golden directory"
done

# Even files named like generated outputs are off limits through a directory symlink.
for name in test-local.log diff-aur.log PKGBUILD.local.golden; do
    printf 'external %s\n' "$name" > "$outside/$name"
done
cp -a -- "$outside" "$tmp/expected-outside" || exit 1
export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
for dir in golden test; do
    ln -s -- "$outside" "$repo/aur/$dir" || exit 1
    expect_unsafe_dir "$repo/aur/$dir" clean
    expect_unsafe_dir "$repo/aur/$dir" test
    if [[ "$dir" == golden ]]; then
        expect_unsafe_dir "$repo/aur/$dir" golden
    else
        # Golden's children run cleanup, and staging and publishing must stay inside aur/golden.
        mkdir -- "$repo/aur/golden" || exit 1
        ln -s -- "$outside/test-local.log" "$repo/aur/golden/PKGBUILD.local.golden.tmp" || exit 1
        ln -s -- "$outside" "$repo/aur/golden/PKGBUILD.aur.golden" || exit 1
        run_aurgen golden golden
        cmp -s "$tmp/PKGBUILD0.stale" "$repo/aur/PKGBUILD.0" || fail "golden modified stale aur/PKGBUILD.0"
        [[ ! -e "$repo/aur/PKGBUILD.0.bak" ]] || fail "golden wrote aur/PKGBUILD.0.bak"
        [[ "$(<"$repo/aur/.PKGBUILD.0.stamp")" == "stale-stamp" ]] || fail "golden overwrote aur/.PKGBUILD.0.stamp"
        [[ ! -e "$repo/aur/linux-tmpcleaner.install" ]] || fail "golden wrote aur/linux-tmpcleaner.install"
        cmp -s "$tmp/gitattributes.orig" "$repo/.gitattributes" || fail "golden modified .gitattributes"
    fi
    diff -r -- "$tmp/expected-outside" "$outside" || fail "aurgen changed files through aur/$dir"
    assert_published_files
    rm -- "$repo/aur/$dir"
done

printf 'project golden\n' > "$repo/aur/golden/PKGBUILD.notes.golden"
run_aurgen clean clean
[[ ! -e "$repo/aur/golden/PKGBUILD.local.golden" ]] || fail "clean kept the generated local golden"
grep -Fxq 'project golden' "$repo/aur/golden/PKGBUILD.notes.golden" || fail "clean removed an unrelated golden"

# clean needs only the clone directory: a bad deploy-only setting must not stop it, but an
# invalid aur_repo_dir must, before anything is removed, because clean protects the clone there.
cp -- "$repo/aur/aurgen.install.yaml" "$tmp/clean-config.orig" || exit 1
for setting in 'auto_push: maybe' 'ssh_key: ~other/key' 'aur_repo_dir: ~other/aur'; do
    cp -- "$tmp/clean-config.orig" "$repo/aur/aurgen.install.yaml" || exit 1
    printf 'aur_integration:\n  %s\n' "$setting" >> "$repo/aur/aurgen.install.yaml"
    printf 'generated golden\n' > "$repo/aur/golden/PKGBUILD.local.golden"
    printf 'generated recipe\n' > "$repo/aur/PKGBUILD.git"
    if [[ "$setting" == aur_repo_dir:* ]]; then
        if (cd "$repo" && "$ROOT/bin/aurgen" -n clean) >"$tmp/clean-setting.out" 2>"$tmp/clean-setting.err"; then
            fail "clean accepted '$setting'" "$tmp/clean-setting.err"
        fi
        grep -Fq 'Invalid configuration value for aur_repo_dir' "$tmp/clean-setting.err" ||
            fail "clean did not report '$setting'" "$tmp/clean-setting.err"
        [[ -e "$repo/aur/golden/PKGBUILD.local.golden" && -e "$repo/aur/PKGBUILD.git" ]] ||
            fail "clean removed generated files despite '$setting'"
    else
        run_aurgen clean-setting clean
        [[ ! -e "$repo/aur/golden/PKGBUILD.local.golden" && ! -e "$repo/aur/PKGBUILD.git" ]] ||
            fail "clean kept generated files with '$setting'"
    fi
done
cp -- "$tmp/clean-config.orig" "$repo/aur/aurgen.install.yaml" || exit 1

# Real aur-push never reads or writes aur/dry-run, so an ordinary file there must not block it.
push_repo="$tmp/push-repo"
aur_upstream="$tmp/aur-upstream.git"
aur_root="$XDG_DATA_HOME/aurgen/aur"
aur_clone="$aur_root/demo"
mkdir -p "$push_repo/aur" "$aur_root"
git init -q -b main "$push_repo"
git -C "$push_repo" config user.email "t@example.com"
git -C "$push_repo" config user.name "t"
git -C "$push_repo" config commit.gpgsign false
git -C "$push_repo" remote add origin "https://github.com/example/demo.git"
printf 'package:\n  name: demo\naur_integration:\n  validate_before_push: false\n' > "$push_repo/aur/aurgen.install.yaml"
printf 'pkgbase = demo\n\tpkgver = 1.0.0\n\tpkgrel = 1\npkgname = demo\n' > "$push_repo/aur/.SRCINFO"
printf 'ordinary scratch file\n' > "$push_repo/aur/dry-run"
git init -q --bare -b master "$aur_upstream"
git init -q -b master "$aur_clone"
git -C "$aur_clone" config user.email "t@example.com"
git -C "$aur_clone" config user.name "t"
git -C "$aur_clone" config commit.gpgsign false
printf 'pkgname=demo\npkgver=1.0.0\npkgrel=1\n' > "$aur_clone/PKGBUILD"
printf 'pkgbase = demo\n\tpkgver = 1.0.0\n\tpkgrel = 1\npkgname = demo\n' > "$aur_clone/.SRCINFO"
git -C "$aur_clone" add PKGBUILD .SRCINFO
git -C "$aur_clone" commit -q -m "initial demo"
# Pushes go only to the AUR: its SSH URL is served from the local bare repository.
cat > "$stub/aur-ssh" <<'EOF'
#!/bin/bash
cmd="${*: -1}"
case "$cmd" in
    "git-receive-pack '/demo.git'"|"git-upload-pack '/demo.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
esac
exit 1
EOF
chmod +x "$stub/aur-ssh"
git -C "$aur_clone" remote add origin "ssh://aur@aur.archlinux.org/demo.git"
if ! (
    cd "$push_repo" &&
    unset GIT_SSH_COMMAND &&
    GIT_SSH="$stub/aur-ssh" GIT_SSH_VARIANT=simple AUR_FAKE_REMOTE="$aur_upstream" \
        GIT_ALLOW_PROTOCOL=file:ssh GIT_TERMINAL_PROMPT=0 "$ROOT/bin/aurgen" -n aur-push
) >"$tmp/push.out" 2>"$tmp/push.err"; then
    fail "real aur-push failed with an ordinary file occupying aur/dry-run" "$tmp/push.err"
fi
[[ "$(git -C "$aur_upstream" rev-parse master)" == "$(git -C "$aur_clone" rev-parse HEAD)" ]] ||
    fail "real aur-push did not push the clone to upstream" "$tmp/push.out"
cmp -s <(printf 'ordinary scratch file\n') "$push_repo/aur/dry-run" ||
    fail "real aur-push modified the ordinary file at aur/dry-run"

# Changing systemd unit hints must update the dry-run preview hook without letting the stale
# published hook overwrite it, and linked preview destinations must preserve their external targets.
cat > "$stub/bwrap" <<'EOF'
#!/bin/bash
while (( $# > 0 )); do
    case "$1" in
        --unshare-all|--new-session|--die-with-parent) shift ;;
        --ro-bind|--bind) shift 3 ;;
        --dev|--proc|--tmpfs) shift 2 ;;
        --) shift; break ;;
        -*) shift ;;
        *) break ;;
    esac
done
exec "$@"
EOF
chmod +x "$stub/bwrap"

unit_repo="$tmp/systemd-preview"
mkdir -p "$unit_repo/aur" "$unit_repo/systemd"
printf '[Unit]\nDescription=Demo Service\n' > "$unit_repo/systemd/demo.service"
printf '[Unit]\nDescription=Demo Timer\n' > "$unit_repo/systemd/demo.timer"
printf '%s\n' \
    'PREFIX ?= /usr' \
    'UNITDIR ?= /usr/lib/systemd/system' \
    'install:' \
    $'\tinstall -Dm644 systemd/demo.service "$(DESTDIR)$(UNITDIR)/demo.service"' > "$unit_repo/Makefile"
cat > "$unit_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  name: demo
  description: Systemd-only preview test
  source: archive
  install_vars:
    - UNITDIR=/usr/lib/systemd/system
EOF
git -C "$unit_repo" init -q -b main
git -C "$unit_repo" config user.email "t@example.com"
git -C "$unit_repo" config user.name "t"
git -C "$unit_repo" config commit.gpgsign false
git -C "$unit_repo" remote add origin "https://github.com/example/demo.git"
git -C "$unit_repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git -C "$unit_repo" add Makefile systemd/demo.service systemd/demo.timer aur/aurgen.install.yaml
git -C "$unit_repo" commit -q -m init
git -C "$unit_repo" tag v1.0.0

if ! (cd "$unit_repo" && "$ROOT/bin/aurgen" -n git) >"$tmp/unit-pub.out" 2>"$tmp/unit-pub.err"; then
    fail "initial real git run for systemd-only repo failed" "$tmp/unit-pub.err"
fi
grep -Fq 'sudo systemctl enable --now demo.service' "$unit_repo/aur/demo.install" ||
    fail "initial published hook missing demo.service hint" "$unit_repo/aur/demo.install"
cp -- "$unit_repo/aur/demo.install" "$tmp/unit-published.install"

# Change the installed unit from service to timer so the generated hints change.
printf '%s\n' \
    'PREFIX ?= /usr' \
    'UNITDIR ?= /usr/lib/systemd/system' \
    'install:' \
    $'\tinstall -Dm644 systemd/demo.service "$(DESTDIR)$(UNITDIR)/demo.service"' \
    $'\tinstall -Dm644 systemd/demo.timer "$(DESTDIR)$(UNITDIR)/demo.timer"' >| "$unit_repo/Makefile"

mkdir -p "$unit_repo/aur/dry-run"
for link_kind in symlink hardlink; do
    ext_unit_hook="$tmp/ext-unit-preview-$link_kind"
    printf 'external unit preview target %s\n' "$link_kind" >| "$ext_unit_hook"
    rm -f -- "$unit_repo/aur/dry-run/demo.install" "$unit_repo/aur/dry-run/PKGBUILD.0" "$unit_repo/aur/dry-run/.PKGBUILD.0.stamp"
    if [[ "$link_kind" == symlink ]]; then
        ln -s -- "$ext_unit_hook" "$unit_repo/aur/dry-run/demo.install"
    else
        ln -- "$ext_unit_hook" "$unit_repo/aur/dry-run/demo.install"
    fi
    for preview_mode in local aur git; do
        if ! (cd "$unit_repo" && "$ROOT/bin/aurgen" -n --dry-run "$preview_mode") >"$tmp/unit-$link_kind-$preview_mode.out" 2>"$tmp/unit-$link_kind-$preview_mode.err"; then
            fail "systemd preview --dry-run $preview_mode failed ($link_kind)" "$tmp/unit-$link_kind-$preview_mode.err"
        fi
        cmp -s "$ext_unit_hook" <(printf 'external unit preview target %s\n' "$link_kind") ||
            fail "systemd preview --dry-run $preview_mode wrote through $link_kind"
        [[ -f "$unit_repo/aur/dry-run/demo.install" && ! -L "$unit_repo/aur/dry-run/demo.install" && "$(stat -c %h "$unit_repo/aur/dry-run/demo.install")" == 1 ]] ||
            fail "systemd preview --dry-run $preview_mode did not detach $link_kind"
        grep -Fq 'sudo systemctl enable --now demo.timer' "$unit_repo/aur/dry-run/demo.install" ||
            fail "systemd preview --dry-run $preview_mode lost updated timer hints" "$unit_repo/aur/dry-run/demo.install"
        if grep -Fq 'demo.service' "$unit_repo/aur/dry-run/demo.install"; then
            fail "stale published hook overwrote systemd preview in --dry-run $preview_mode" "$unit_repo/aur/dry-run/demo.install"
        fi
        cmp -s "$tmp/unit-published.install" "$unit_repo/aur/demo.install" ||
            fail "systemd preview --dry-run $preview_mode changed published aur/demo.install"
    done
done

# Refreshing a preview from an intact published template must also detach linked preview hooks.
if ! (cd "$unit_repo" && "$ROOT/bin/aurgen" -n git) >"$tmp/unit-pub2.out" 2>"$tmp/unit-pub2.err"; then
    fail "second real git run for systemd-only repo failed" "$tmp/unit-pub2.err"
fi
for link_kind in symlink hardlink; do
    ext_refresh_hook="$tmp/ext-unit-refresh-$link_kind"
    printf 'external unit refresh target %s\n' "$link_kind" >| "$ext_refresh_hook"
    rm -f -- "$unit_repo/aur/dry-run/demo.install"
    if [[ "$link_kind" == symlink ]]; then
        ln -s -- "$ext_refresh_hook" "$unit_repo/aur/dry-run/demo.install"
    else
        ln -- "$ext_refresh_hook" "$unit_repo/aur/dry-run/demo.install"
    fi
    if ! (cd "$unit_repo" && "$ROOT/bin/aurgen" -n --dry-run git) >"$tmp/unit-refresh-$link_kind.out" 2>"$tmp/unit-refresh-$link_kind.err"; then
        fail "preview refresh --dry-run git failed ($link_kind)" "$tmp/unit-refresh-$link_kind.err"
    fi
    cmp -s "$ext_refresh_hook" <(printf 'external unit refresh target %s\n' "$link_kind") ||
        fail "preview refresh wrote through $link_kind"
    [[ -f "$unit_repo/aur/dry-run/demo.install" && ! -L "$unit_repo/aur/dry-run/demo.install" && "$(stat -c %h "$unit_repo/aur/dry-run/demo.install")" == 1 ]] ||
        fail "preview refresh left $link_kind linked"
    cmp -s "$unit_repo/aur/demo.install" "$unit_repo/aur/dry-run/demo.install" ||
        fail "preview refresh did not copy published hook"
done
