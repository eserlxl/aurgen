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
tmp="$(mktemp -d)" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
# Run the checkout's lib, not one named by the caller's RELEASE or AURGEN_LIB_DIR.
unset RELEASE AURGEN_LIB_DIR
export GOLDEN_TEST_CLI="$ROOT/bin/aurgen"
printf '%s\n' 'pkgver=1.0.0' > "$tmp/PKGBUILD.0"
: > "$tmp/out.log"
: > "$tmp/err.log"

cat > "$tmp/aurgen" <<'EOF'
#!/bin/bash
mode="${2:-$1}"
# Exercise real child startup while stubbing package generation.
"$GOLDEN_TEST_CLI" --version >/dev/null || exit 1
printf 'stdout from %s\n' "$mode"
printf 'stderr from %s\n' "$mode" >&2
printf '%s %s\n' "$mode" "${_AURGEN_OFFLINE_DRY_RUN-unset}" >> "$AUR_DIR/../marker.log"
# mode_golden must run each generation as a dry run.
if [[ "$mode" != clean && "$1" != --dry-run ]]; then
    exit 1
fi
case "$mode" in
    clean)
        # Like mode_clean: deletes the goldens and the published packaging files.
        rm -f "$GOLDEN_DIR"/PKGBUILD.*.golden "$AUR_DIR/PKGBUILD" "$AUR_DIR/.SRCINFO" "$AUR_DIR/PKGBUILD.prev"
        exit 0
        ;;
    local|aur|git)
        # The git child fails unless a scenario needs every child to succeed.
        [[ "$mode" != git || "${GOLDEN_TEST_GIT_OK:-0}" == 1 ]] || exit 1
        # A real --dry-run child writes under aur/dry-run/ and leaves $PKGBUILD alone.
        # The published files stay in place, the same as under aurgen test.
        [[ -e "$AUR_DIR/PKGBUILD" && -e "$AUR_DIR/.SRCINFO" ]] || : >| "$AUR_DIR/../missed-published-$mode"
        mkdir -p "$AUR_DIR/dry-run"
        printf '%s\n' "pkgname=demo-$mode" "pkgver=${GOLDEN_TEST_VER:-1.0.0}" >| "$AUR_DIR/dry-run/PKGBUILD"
        exit 0
        ;;
    *)
        exit 1
        ;;
esac
EOF
chmod +x "$tmp/aurgen"

export AURGEN_BIN="$tmp/aurgen"
export AURGEN_LOG="$tmp/out.log"
export AURGEN_ERROR_LOG="$tmp/err.log"
export PKGBUILD0="$tmp/PKGBUILD.0"
export PKGBUILD="$tmp/PKGBUILD"
export AUR_DIR="$tmp/aur"
export GOLDEN_DIR="$tmp/golden"
export color_enabled=0
export DEBUG_LEVEL=0

# shellcheck source=../lib/colors.sh
source "$ROOT/lib/colors.sh"
export color_enabled=0
init_colors
# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/modes/golden.sh
source "$ROOT/lib/modes/golden.sh"

# The git dry run fails below: its previous golden must survive.
mkdir -p "$GOLDEN_DIR"
printf 'old git golden\n' >| "$GOLDEN_DIR/PKGBUILD.git.golden"
# golden must not touch the published packaging files or their rollback copies.
# Every run below is compared with this one snapshot, taken before the first run.
published_files=(PKGBUILD .SRCINFO PKGBUILD.prev)
mkdir -p "$AUR_DIR" "$tmp/published.before"
for f in "${published_files[@]}"; do
    printf 'published %s\n' "$f" >| "$AUR_DIR/$f"
    cp -- "$AUR_DIR/$f" "$tmp/published.before/$f" || exit 1
done

# Fail unless the published files still have their original bytes after the run named $1.
assert_published_unchanged() {
    local f
    for f in "${published_files[@]}"; do
        cmp -s "$tmp/published.before/$f" "$AUR_DIR/$f" || { echo "$1 removed or changed aur/$f"; exit 1; }
    done
}

status=0
unset _AURGEN_OFFLINE_DRY_RUN
( mode_golden ) >| "$tmp/golden1.out" || status=$?
assert_published_unchanged "the first golden run"
for mode in local aur git; do
    grep -Fxq "stdout from $mode" "$AURGEN_LOG" || { echo "missing golden stdout from $mode"; exit 1; }
    grep -Fxq "stderr from $mode" "$AURGEN_ERROR_LOG" || { echo "missing golden stderr from $mode"; exit 1; }
done
# Every dry-run child runs offline (no gh or curl), the same way aurgen test runs them.
[[ "$(cat "$tmp/marker.log")" == $'local 1\naur 1\ngit 1' ]] || { echo "golden children did not get _AURGEN_OFFLINE_DRY_RUN=1"; cat "$tmp/marker.log"; exit 1; }
[[ "$(cat "$GOLDEN_DIR/PKGBUILD.git.golden")" == "old git golden" ]] || exit 1
grep -Fxq "Created $GOLDEN_DIR/PKGBUILD.local.golden" "$tmp/golden1.out" || { echo "a first golden was not reported as Created"; cat "$tmp/golden1.out"; exit 1; }
for mode in local aur; do
    [[ ! -e "$AUR_DIR/../missed-published-$mode" ]] || { echo "golden moved the published files away from its $mode child"; exit 1; }
done
[[ -z "$(find "$GOLDEN_DIR" -name '.aurgen-golden.*')" ]] || { echo "golden left its staging directory behind"; exit 1; }
[[ "$status" -eq 1 ]] || exit 1
golden_header='# This is a golden file for test comparison only. Do not use for actual builds or releases.'
for mode in local aur; do
    golden="$GOLDEN_DIR/PKGBUILD.$mode.golden"
    [[ -f "$golden" ]] || exit 1
    IFS= read -r first_line < "$golden" || exit 1
    [[ "$first_line" == "$golden_header" ]] || exit 1
    grep -F -x -q "pkgname=demo-$mode" "$golden" || exit 1
done

# A rerun reports each golden as Unchanged; a changed PKGBUILD is reported with its diff.
touch -d '2001-01-01 00:00' "$GOLDEN_DIR/PKGBUILD.local.golden"
( mode_golden ) >| "$tmp/golden2.out" || true
assert_published_unchanged "the unchanged golden rerun"
grep -Fxq "Unchanged $GOLDEN_DIR/PKGBUILD.local.golden" "$tmp/golden2.out" || { echo "an identical golden was not reported as Unchanged"; cat "$tmp/golden2.out"; exit 1; }
if grep -Fq "Updated $GOLDEN_DIR/PKGBUILD.local.golden" "$tmp/golden2.out"; then
    echo "an unchanged golden was also reported as Updated"
    cat "$tmp/golden2.out"
    exit 1
fi
[[ "$(stat -c %Y "$GOLDEN_DIR/PKGBUILD.local.golden")" == "$(date -d '2001-01-01 00:00' +%s)" ]] || { echo "an unchanged golden was rewritten"; exit 1; }
( GOLDEN_TEST_VER=2.0.0 mode_golden ) >| "$tmp/golden3.out" || true
assert_published_unchanged "the changed golden rerun"
grep -Fxq "Changed $GOLDEN_DIR/PKGBUILD.aur.golden:" "$tmp/golden3.out" || { echo "a changed golden was not reported as Changed"; cat "$tmp/golden3.out"; exit 1; }
grep -Fxq "+pkgver=2.0.0" "$tmp/golden3.out" || { echo "a changed golden did not show its diff"; cat "$tmp/golden3.out"; exit 1; }
grep -Fxq "pkgver=2.0.0" "$GOLDEN_DIR/PKGBUILD.aur.golden" || { echo "the changed golden was not written"; exit 1; }

# If staging a golden fails, the published files and the previous goldens stay as they were.
# Every child succeeds here, so only the injected read failure can make golden fail.
cp -a -- "$GOLDEN_DIR" "$tmp/golden.before" || exit 1
cp -a -- "$GOLDEN_DIR" "$tmp/golden-control" || exit 1
stage_fail_marker="$tmp/stage-fail.marker"

# Run mode_golden on golden directory $1; when $2 is 1, reading a generated PKGBUILD fails.
run_staging_golden() (
    GOLDEN_DIR="$1"
    inject="$2"
    cat() {
        if [[ "$inject" == 1 && "$1" == "$AUR_DIR/dry-run/PKGBUILD" ]]; then
            printf 'injected\n' >> "$stage_fail_marker"
            return 1
        fi
        command cat "$@"
    }
    GOLDEN_TEST_GIT_OK=1 GOLDEN_TEST_VER=3.0.0 mode_golden
)

run_staging_golden "$tmp/golden-control" 0 >| "$tmp/golden-stage-control.out" 2>&1 || {
    echo "golden failed without an injected staging failure"
    cat "$tmp/golden-stage-control.out"
    exit 1
}
assert_published_unchanged "the staging control"
[[ ! -e "$stage_fail_marker" ]] || { echo "the staging control injected a failure"; exit 1; }
for mode in local aur git; do
    grep -Fxq "pkgver=3.0.0" "$tmp/golden-control/PKGBUILD.$mode.golden" || { echo "the staging control did not write the $mode golden"; exit 1; }
done

if run_staging_golden "$GOLDEN_DIR" 1 >| "$tmp/golden-stage-fail.out" 2>&1; then
    echo "golden succeeded although staging a golden failed"
    exit 1
fi
assert_published_unchanged "a failed golden staging"
[[ -s "$stage_fail_marker" ]] || { echo "the injected staging failure was never reached"; cat "$tmp/golden-stage-fail.out"; exit 1; }
for mode in local aur git; do
    cmp -s "$tmp/golden.before/PKGBUILD.$mode.golden" "$GOLDEN_DIR/PKGBUILD.$mode.golden" || { echo "a failed staging changed the $mode golden"; exit 1; }
done
[[ -z "$(find "$GOLDEN_DIR" -name '.aurgen-golden.*')" ]] || { echo "a failed golden left its staging directory behind"; exit 1; }

# Real CLI golden generation must write refreshed templates and hooks into scratch output,
# preserving the published recipe and published hook when unit hints change.
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset GIT_CONFIG GIT_CONFIG_PARAMETERS
cli_stub="$tmp/cli-bin"
mkdir -p "$cli_stub"
printf '#!/bin/bash\nif [[ "${1:-}" == --printsrcinfo ]]; then\n    printf "pkgbase = demo\\n"\nfi\nexit 0\n' > "$cli_stub/makepkg"
for tool in updpkgsums curl gh gpg jq namcap; do
    printf '#!/bin/bash\nexit 0\n' > "$cli_stub/$tool"
done
cat > "$cli_stub/bwrap" <<'EOF'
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
chmod +x "$cli_stub"/*

cli_repo="$tmp/cli-golden"
mkdir -p "$cli_repo/aur" "$cli_repo/systemd"
printf '[Unit]\nDescription=Demo Service\n' > "$cli_repo/systemd/demo.service"
printf '[Unit]\nDescription=Demo Timer\n' > "$cli_repo/systemd/demo.timer"
printf '%s\n' \
    'PREFIX ?= /usr' \
    'UNITDIR ?= /usr/lib/systemd/system' \
    'install:' \
    $'\tinstall -Dm644 systemd/demo.service "$(DESTDIR)$(UNITDIR)/demo.service"' > "$cli_repo/Makefile"
cat > "$cli_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  name: demo
  description: Golden hook preservation test
  source: archive
  install_vars:
    - UNITDIR=/usr/lib/systemd/system
EOF
git -C "$cli_repo" init -q -b main
git -C "$cli_repo" config user.email "t@example.com"
git -C "$cli_repo" config user.name "t"
git -C "$cli_repo" config commit.gpgsign false
git -C "$cli_repo" remote add origin "https://github.com/example/demo.git"
git -C "$cli_repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git -C "$cli_repo" add Makefile systemd/demo.service systemd/demo.timer aur/aurgen.install.yaml
git -C "$cli_repo" commit -q -m init
git -C "$cli_repo" tag v1.0.0

if ! (
    cd "$cli_repo" || exit 1
    unset AURGEN_BIN PKGBUILD0 PKGBUILD AUR_DIR GOLDEN_DIR OUT_DIR SRCINFO
    PATH="$cli_stub:$PATH" "$ROOT/bin/aurgen" -n git
) >"$tmp/cli-pub.out" 2>"$tmp/cli-pub.err"; then
    echo "initial real git publish for golden test failed"
    cat "$tmp/cli-pub.err"
    exit 1
fi
grep -Fq 'sudo systemctl enable --now demo.service' "$cli_repo/aur/demo.install" || {
    echo "initial published hook missing demo.service hint"
    exit 1
}
mkdir -p "$tmp/cli-published"
for f in PKGBUILD .SRCINFO PKGBUILD.0 .PKGBUILD.0.stamp demo.install; do
    cp -- "$cli_repo/aur/$f" "$tmp/cli-published/$f" || exit 1
done

# Change unit hints so golden initialization must regenerate the template and hook.
printf '%s\n' \
    'PREFIX ?= /usr' \
    'UNITDIR ?= /usr/lib/systemd/system' \
    'install:' \
    $'\tinstall -Dm644 systemd/demo.service "$(DESTDIR)$(UNITDIR)/demo.service"' \
    $'\tinstall -Dm644 systemd/demo.timer "$(DESTDIR)$(UNITDIR)/demo.timer"' >| "$cli_repo/Makefile"

ext_golden_hook="$tmp/ext-golden-hook"
printf 'external golden hook target\n' >| "$ext_golden_hook"
mkdir -p "$cli_repo/aur/dry-run"
ln -s -- "$ext_golden_hook" "$cli_repo/aur/dry-run/demo.install"

if ! (
    cd "$cli_repo" || exit 1
    unset AURGEN_BIN PKGBUILD0 PKGBUILD AUR_DIR GOLDEN_DIR OUT_DIR SRCINFO
    PATH="$cli_stub:$PATH" "$ROOT/bin/aurgen" -n golden
) >"$tmp/cli-golden.out" 2>"$tmp/cli-golden.err"; then
    echo "real CLI golden failed after unit hints changed"
    cat "$tmp/cli-golden.err"
    exit 1
fi
for f in PKGBUILD .SRCINFO PKGBUILD.0 .PKGBUILD.0.stamp demo.install; do
    cmp -s "$tmp/cli-published/$f" "$cli_repo/aur/$f" || {
        echo "aurgen golden modified published aur/$f"
        exit 1
    }
done
[[ ! -e "$cli_repo/aur/PKGBUILD.0.bak" ]] || { echo "aurgen golden wrote aur/PKGBUILD.0.bak"; exit 1; }
cmp -s "$ext_golden_hook" <(printf 'external golden hook target\n') || {
    echo "aurgen golden wrote through linked scratch hook"
    exit 1
}
[[ -f "$cli_repo/aur/dry-run/demo.install" && ! -L "$cli_repo/aur/dry-run/demo.install" ]] || {
    echo "aurgen golden did not write a detached scratch hook"
    exit 1
}
grep -Fq 'sudo systemctl enable --now demo.timer' "$cli_repo/aur/dry-run/demo.install" || {
    echo "aurgen golden scratch hook missing new timer hints"
    cat "$cli_repo/aur/dry-run/demo.install"
    exit 1
}
for mode in local aur git; do
    grep -Fxq "install='demo.install'" "$cli_repo/aur/golden/PKGBUILD.$mode.golden" || {
        echo "golden $mode recipe missing install='demo.install'"
        cat "$cli_repo/aur/golden/PKGBUILD.$mode.golden"
        exit 1
    }
done

# write_validpgpkeys inserts validpgpkeys=(...) immediately after license= when absent,
# falling back to EOF only if license= is missing, and replaces existing entries in place.
vpk_key='0123456789ABCDEF0123456789ABCDEF01234567'
vpk_file="$tmp/write-validpgpkeys.PKGBUILD"

cat >| "$vpk_file" <<'EOF'
pkgname=demo
license=('MIT')
source=('demo-1.0.0.tar.gz')
EOF
write_validpgpkeys "$vpk_file" "$vpk_key" || { echo "write_validpgpkeys failed on single-line license"; exit 1; }
if [[ "$(cat "$vpk_file")" != $'pkgname=demo\nlicense=(\'MIT\')\nvalidpgpkeys=(\''"$vpk_key"$'\')\nsource=(\'demo-1.0.0.tar.gz\')' ]]; then
    echo "write_validpgpkeys did not insert immediately after single-line license="
    cat "$vpk_file"
    exit 1
fi

cat >| "$vpk_file" <<'EOF'
pkgname=demo
license=( # dual (spdx)
    'MIT'
    'Apache-2.0'
) # end
source=('demo-1.0.0.tar.gz')
EOF
write_validpgpkeys "$vpk_file" "$vpk_key" || { echo "write_validpgpkeys failed on multi-line license"; exit 1; }
expected_multiline=$(cat <<EOF
pkgname=demo
license=( # dual (spdx)
    'MIT'
    'Apache-2.0'
) # end
validpgpkeys=('$vpk_key')
source=('demo-1.0.0.tar.gz')
EOF
)
if [[ "$(cat "$vpk_file")" != "$expected_multiline" ]]; then
    echo "write_validpgpkeys did not insert immediately after multi-line license="
    cat "$vpk_file"
    exit 1
fi

cat >| "$vpk_file" <<'EOF'
pkgname=demo
package() {
    license=('inner')
}
EOF
write_validpgpkeys "$vpk_file" "$vpk_key" || { echo "write_validpgpkeys failed without top-level license"; exit 1; }
expected_fallback=$(cat <<EOF
pkgname=demo
package() {
    license=('inner')
}
validpgpkeys=('$vpk_key')
EOF
)
if [[ "$(cat "$vpk_file")" != "$expected_fallback" ]]; then
    echo "write_validpgpkeys did not fall back to EOF when top-level license= is missing"
    cat "$vpk_file"
    exit 1
fi

cat >| "$vpk_file" <<'EOF'
pkgname=demo
license=('MIT')
source=('demo-1.0.0.tar.gz')
validpgpkeys=('OLDKEYOLDKEYOLDKEYOLDKEYOLDKEYOLDKEYOLDK')
EOF
write_validpgpkeys "$vpk_file" "$vpk_key" || { echo "write_validpgpkeys failed when replacing existing key"; exit 1; }
expected_replace=$(cat <<EOF
pkgname=demo
license=('MIT')
source=('demo-1.0.0.tar.gz')
validpgpkeys=('$vpk_key')
EOF
)
if [[ "$(cat "$vpk_file")" != "$expected_replace" ]]; then
    echo "write_validpgpkeys did not replace existing validpgpkeys= in place"
    cat "$vpk_file"
    exit 1
fi

# End-to-end workflows for default package.source=release and online/offline template caching:
# 1) golden -> aur -> test and test -> golden -> local -> test must match all three goldens.
# 2) test (offline) -> golden (online) -> golden (cached) -> git (online) -> test must match
#    the GitHub description across all three goldens without child or repeat gh probes.
wf_stub="$tmp/wf-bin"
wf_gh_log="$tmp/wf-gh.log"
mkdir -p "$wf_stub"
cat > "$wf_stub/makepkg" <<'EOF'
#!/bin/bash
case "${1:-}" in
    --printsrcinfo)
        printf 'pkgbase = demo\n'
        ;;
    --packagelist)
        : > "$PWD/demo-1.0.0-1-any.pkg.tar.zst"
        printf '%s\n' "$PWD/demo-1.0.0-1-any.pkg.tar.zst"
        ;;
esac
exit 0
EOF
# Report a final 404 like curl -w: a bare exit 22 also covers a 403 or 503, which is not absence.
printf '#!/bin/bash\n[[ " $* " != *" -w "* ]] || printf "\\n404"\nexit 22\n' > "$wf_stub/curl"
for tool in updpkgsums jq namcap; do
    printf '#!/bin/bash\nexit 0\n' > "$wf_stub/$tool"
done
cat > "$wf_stub/gpg" <<'EOF'
#!/bin/bash
args=("$@")
i=0
while (( i < ${#args[@]} )); do
    if [[ "${args[$i]}" == "--output" ]]; then
        printf 'sig\n' >| "${args[$((i + 1))]}"
    fi
    i=$((i + 1))
done
exit 0
EOF
cat > "$wf_stub/gh" <<EOF
#!/bin/bash
printf 'gh mode=%s %s\n' "\${AURGEN_MODE:-}" "\$*" >> '$wf_gh_log'
case "\$1 \${2:-}" in
    "repo view") printf '%s\n' 'From GitHub.' ;;
    "release view") exit 1 ;;
esac
exit 0
EOF
chmod +x "$wf_stub"/*

new_release_repo() {
    local repo="$1"
    mkdir -p "$repo"
    git -C "$repo" init -q -b main
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" config commit.gpgsign false
    git -C "$repo" config tag.gpgsign false
    printf '1.0.0\n' > "$repo/VERSION"
    printf '# Demo\n\nFrom local README.\n' > "$repo/README.md"
    printf '#!/bin/bash\nprintf "ok\\n"\n' > "$repo/ok.sh"
    git -C "$repo" add VERSION README.md ok.sh
    git -C "$repo" commit -q -m init
    git -C "$repo" tag v1.0.0
    git -C "$repo" remote add origin "https://github.com/example/demo.git"
    git -C "$repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
}

run_wf() {
    local repo="$1" label="$2"
    shift 2
    local -a envs=()
    while [[ "$1" != "--" ]]; do
        envs+=("$1")
        shift
    done
    shift
    if ! (
        cd "$repo" || exit 1
        unset AURGEN_BIN PKGBUILD0 PKGBUILD AUR_DIR GOLDEN_DIR OUT_DIR SRCINFO GPG_KEY_ID GH_USER _AURGEN_OFFLINE_DRY_RUN DRY_RUN NO_WAIT
        env PATH="$wf_stub:$PATH" ${envs[@]+"${envs[@]}"} "$ROOT/bin/aurgen" -n "$@"
    ) >| "$tmp/$label.out" 2>| "$tmp/$label.err" < /dev/null; then
        echo "workflow step $label failed"
        cat "$tmp/$label.out"
        cat "$tmp/$label.err"
        exit 1
    fi
}

assert_wf_test_matched() {
    local label="$1" mode
    for mode in local aur git; do
        grep -Fq "$mode PKGBUILD matches golden file." "$tmp/$label.out" "$tmp/$label.err" || {
            echo "$label: $mode PKGBUILD did not match golden"
            cat "$tmp/$label.out"
            cat "$tmp/$label.err"
            exit 1
        }
    done
}

# Workflow 1: missing aur/PKGBUILD.0 -> golden -> aur (writes validpgpkeys= after license=) -> test.
wf1="$tmp/wf-golden-aur-test"
new_release_repo "$wf1"
rm -f "$wf_gh_log"
run_wf "$wf1" wf1-golden -- golden
[[ ! -e "$wf1/aur/PKGBUILD.0" ]] || { echo "wf1: golden created aur/PKGBUILD.0"; exit 1; }
awk '
    /^license=/ { saw_license = 1; next }
    saw_license { exit($0 == "validpgpkeys=(\x27TEST_KEY_FOR_DRY_RUN\x27)" ? 0 : 1) }
    END { if (!saw_license) exit 1 }
' "$wf1/aur/golden/PKGBUILD.aur.golden" || {
    echo "wf1: golden aur PKGBUILD did not place validpgpkeys= immediately after license="
    cat "$wf1/aur/golden/PKGBUILD.aur.golden"
    exit 1
}
run_wf "$wf1" wf1-aur "GPG_KEY_ID=$vpk_key" -- --no-wait aur
grep -Fxq "validpgpkeys=('$vpk_key')" "$wf1/aur/PKGBUILD.0" || {
    echo "wf1: real aur did not record validpgpkeys= in aur/PKGBUILD.0"
    cat "$wf1/aur/PKGBUILD.0"
    exit 1
}
run_wf "$wf1" wf1-test -- test
assert_wf_test_matched wf1-test

# Workflow 2: stale aur/PKGBUILD.0 -> test (offline) -> golden (online) -> local (no validpgpkeys=) -> test.
wf2="$tmp/wf-test-golden-local-test"
new_release_repo "$wf2"
mkdir -p "$wf2/aur"
cat > "$wf2/aur/PKGBUILD.0" <<'EOF'
pkgname=demo
pkgver=0.1.0
pkgrel=1
pkgdesc='stale template'
arch=('any')
url='https://github.com/example/demo'
license=('custom')
source=('demo-0.1.0.tar.gz')
EOF
printf 'stale-stamp\n' > "$wf2/aur/.PKGBUILD.0.stamp"
rm -f "$wf_gh_log"

run_wf "$wf2" wf2-test1 -- test
[[ ! -e "$wf_gh_log" ]] || { echo "wf2: offline test probed gh"; cat "$wf_gh_log"; exit 1; }
grep -Fxq "pkgdesc='From local README.'" "$wf2/aur/dry-run/PKGBUILD.0" || {
    echo "wf2: offline test did not use README pkgdesc"
    cat "$wf2/aur/dry-run/PKGBUILD.0"
    exit 1
}
[[ "$(tail -n 1 "$wf2/aur/dry-run/.PKGBUILD.0.stamp")" == "offline" ]] || {
    echo "wf2: offline test did not tag aur/dry-run/.PKGBUILD.0.stamp as offline"
    cat "$wf2/aur/dry-run/.PKGBUILD.0.stamp"
    exit 1
}

run_wf "$wf2" wf2-golden1 -- golden
[[ -s "$wf_gh_log" ]] || { echo "wf2: online golden did not regenerate offline dry-run template via gh"; exit 1; }
wf_gh_out=$(<"$wf_gh_log")
while IFS= read -r line; do
    [[ "$line" == "gh mode=golden repo view "* ]] || { echo "wf2: unexpected gh call during golden: $line"; printf '%s\n' "$wf_gh_out"; exit 1; }
done <<< "$wf_gh_out"
grep -Fxq "pkgdesc='From GitHub.'" "$wf2/aur/dry-run/PKGBUILD.0" || {
    echo "wf2: online golden did not refresh aur/dry-run/PKGBUILD.0 with GitHub pkgdesc"
    cat "$wf2/aur/dry-run/PKGBUILD.0"
    exit 1
}
for mode in local aur git; do
    grep -Fxq "pkgdesc='From GitHub.'" "$wf2/aur/golden/PKGBUILD.$mode.golden" || {
        echo "wf2: $mode golden did not get GitHub pkgdesc"
        cat "$wf2/aur/golden/PKGBUILD.$mode.golden"
        exit 1
    }
done
[[ "$(<"$wf2/aur/.PKGBUILD.0.stamp")" == "stale-stamp" ]] || {
    echo "wf2: golden overwrote stale aur/.PKGBUILD.0.stamp"
    exit 1
}

# A second golden and an offline test must both reuse the online scratch template without probing gh.
rm -f "$wf_gh_log"
run_wf "$wf2" wf2-golden2 -- golden
[[ ! -e "$wf_gh_log" ]] || { echo "wf2: second golden probed gh instead of reusing online scratch template"; cat "$wf_gh_log"; exit 1; }
run_wf "$wf2" wf2-test2 -- test
[[ ! -e "$wf_gh_log" ]] || { echo "wf2: test after golden probed gh"; cat "$wf_gh_log"; exit 1; }
assert_wf_test_matched wf2-test2

# Real local generates aur/PKGBUILD.0 online without validpgpkeys=; subsequent test must still match all goldens.
# No AUR clone exists, and test's aur child must not take local's aur/PKGBUILD as a prior release.
mkdir -p "$tmp/wf2-home"
run_wf "$wf2" wf2-local "HOME=$tmp/wf2-home" -- local
grep -Fxq "pkgdesc='From GitHub.'" "$wf2/aur/PKGBUILD.0" || {
    echo "wf2: real local did not write GitHub pkgdesc to aur/PKGBUILD.0"
    cat "$wf2/aur/PKGBUILD.0"
    exit 1
}
if grep -q '^validpgpkeys=' "$wf2/aur/PKGBUILD.0"; then
    echo "wf2: real local unexpectedly wrote validpgpkeys= to aur/PKGBUILD.0"
    cat "$wf2/aur/PKGBUILD.0"
    exit 1
fi
rm -f "$wf_gh_log"
run_wf "$wf2" wf2-test3 "HOME=$tmp/wf2-home" -- test
[[ ! -e "$wf_gh_log" ]] || { echo "wf2: test after real local probed gh"; cat "$wf_gh_log"; exit 1; }
assert_wf_test_matched wf2-test3

# Release archives before package.keep listed doc/ export-ignored the guides, so an exported
# source tree may lack them. aurgen clean deletes
# the published PKGBUILD and .SRCINFO and the goldens with no backup, so a guide step or
# fenced block that lists it under a testing or cleanup label must name what it deletes.
if compgen -G "$ROOT/doc/*.md" >/dev/null; then
    clean_label_re='(^|[^A-Za-z])([Tt]est|[Cc]lean[- ]?up|[Ll]int)'
    names_clean_losses() {
        [[ "$1" == *golden* && "$1" == *PKGBUILD* && "$1" == *.SRCINFO* ]]
    }
    unsafe_clean=""
    for guide in "$ROOT"/doc/*.md; do
        heading="" prev="" in_fence=0 block="" block_label="" lists_clean=0
        while IFS= read -r line; do
            if [[ "$line" =~ ^[[:space:]]*\`\`\` ]]; then
                if (( in_fence )); then
                    if (( lists_clean )) && [[ "$block_label" =~ $clean_label_re ]] \
                        && ! names_clean_losses "$block_label"$'\n'"$block"; then
                        unsafe_clean+="${guide#"$ROOT"/}: block under: ${block_label//$'\n'/ | }"$'\n'
                    fi
                    in_fence=0
                else
                    in_fence=1 block="" lists_clean=0 block_label="$heading"$'\n'"$prev"
                fi
                continue
            fi
            if (( in_fence )); then
                block+="$line"$'\n'
                [[ "$line" =~ ^[[:space:]]*aurgen[[:space:]]+clean([[:space:]]|$) ]] && lists_clean=1
                [[ "$line" =~ ^[[:space:]]*# ]] && block_label+=$'\n'"$line"
                continue
            fi
            [[ "$line" =~ ^# ]] && heading="$line"
            if [[ "$line" =~ ^[[:space:]]*([0-9]+\.|[-*])[[:space:]] && "$line" == *'`aurgen clean`'* ]] \
                && [[ "$line" =~ $clean_label_re ]] && ! names_clean_losses "$line"; then
                unsafe_clean+="${guide#"$ROOT"/}: $line"$'\n'
            fi
            [[ -n "${line//[[:space:]]/}" ]] && prev="$line"
        done <"$guide"
    done
    [[ -z "$unsafe_clean" ]] || {
        echo "a guide lists aurgen clean as test cleanup without naming the goldens and the published PKGBUILD/.SRCINFO:"
        printf '%s' "$unsafe_clean"
        exit 1
    }
else
    printf 'SKIP: doc/ absent (exported source tree), aurgen clean guide row not run\n'
fi
