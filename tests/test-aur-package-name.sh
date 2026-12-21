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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-aur-package-name.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'chmod -R u+w "$tmp" 2>/dev/null || true; rm -rf "$tmp"' EXIT
unset RELEASE AURGEN_LIB_DIR dry_run
export TMPDIR="$tmp" HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"

export color_enabled=0
export DEBUG_LEVEL=0
export SILVER=""
export RESET=""
export YELLOW=""
export PKGNAME="demopkg"
export LIB_INSTALL_DIR="$ROOT/lib"
export AURGEN_ERROR_LOG="$tmp/err.log" AURGEN_LOG="$tmp/out.log"
: > "$AURGEN_ERROR_LOG"

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/config.sh
source "$ROOT/lib/config.sh"
# shellcheck source=../lib/aur-integration.sh
source "$ROOT/lib/aur-integration.sh"

assert_name_error() {
    local diagnostic="$1"
    shift
    if "$@" >|"$tmp/bad.out" 2>|"$tmp/bad.err" || ! grep -Fq "$diagnostic" "$tmp/bad.err"; then
        echo "Expected $* to fail with '$diagnostic'"
        cat "$tmp/bad.out" "$tmp/bad.err"
        exit 1
    fi
    if [[ "$1" == aur_package_name && -s "$tmp/bad.out" ]]; then
        echo "aur_package_name printed a name on failure"
        exit 1
    fi
}

export SRCINFO="$tmp/both.SRCINFO"
printf 'pkgbase = demopkg-git\n\tpkgname = othername\n' >|"$SRCINFO"
got=$(aur_package_name) || exit 1
if [[ "$got" != "demopkg-git" ]]; then
    echo "pkgbase did not win: $got"
    exit 1
fi

export SRCINFO="$tmp/pkgname.SRCINFO"
printf '\tpkgname = +demo_pkg@2.0-1\n' >|"$SRCINFO"
got=$(aur_package_name) || exit 1
if [[ "$got" != "+demo_pkg@2.0-1" ]]; then
    echo "pkgname fallback failed: $got"
    exit 1
fi
for bad_name in .hidden -option Upper 'two words' path/component; do
    printf 'pkgname = %s\n' "$bad_name" >|"$SRCINFO"
    assert_name_error 'Invalid AUR package name' aur_package_name
done
printf 'pkgbase = \t\npkgname = demopkg\n' >|"$SRCINFO"
assert_name_error 'Invalid AUR package name' aur_package_name
printf 'pkgver = 1\n' >|"$SRCINFO"
assert_name_error '.SRCINFO has no pkgbase or pkgname' aur_package_name

export SRCINFO="$tmp/missing.SRCINFO"
got=$(aur_package_name) || exit 1
if [[ "$got" != "demopkg" ]]; then
    echo "missing .SRCINFO did not use PKGNAME: $got"
    exit 1
fi
PKGNAME=-option assert_name_error 'Invalid AUR package name' aur_package_name
SRCINFO="$tmp" assert_name_error 'Cannot read .SRCINFO' aur_package_name

export AUR_DIR="$tmp/aurdir"
mkdir -p "$AUR_DIR"
printf '%s\n' 'aur_integration:' "  aur_repo_dir: $tmp/aur" >|"$AUR_DIR/aurgen.install.yaml"
export SRCINFO="$tmp/git.SRCINFO"
printf 'pkgbase = demopkg-git\n' >|"$SRCINFO"

saved_path="$PATH"
stub="$tmp/bin"
mkdir -p "$stub"
printf '%s\n' '#!/bin/bash' 'exit 1' >|"$stub/curl"
printf '%s\n' '#!/bin/bash' "printf '%s\n' \"\$*\" >> \"$tmp/git.log\"" 'exit 0' >|"$stub/git"
# aur-init probes AUR SSH after a successful init; the test never connects.
printf '%s\n' '#!/bin/bash' 'exit 0' >|"$stub/ssh"
chmod +x "$stub/curl" "$stub/git" "$stub/ssh"
export PATH="$stub:$PATH"

# shellcheck source=../lib/modes/aur-status.sh
source "$ROOT/lib/modes/aur-status.sh"

if ! mode_aur_status >|"$tmp/status.out" 2>|"$tmp/status.err"; then
    echo "mode_aur_status failed"
    cat "$tmp/status.out"
    cat "$tmp/status.err"
    exit 1
fi
if ! grep -F -q '=== AUR Repository Status: demopkg-git ===' "$tmp/status.out"; then
    echo "status did not name demopkg-git"
    cat "$tmp/status.out"
    exit 1
fi
if ! grep -F -q 'Checking AUR repository status for package: demopkg-git' "$tmp/status.out"; then
    echo "status log did not name demopkg-git"
    cat "$tmp/status.out"
    exit 1
fi

# mode_aur_init sources $LIB_INSTALL_DIR/aur-integration.sh, so the init_aur_repo stub goes after the real file.
stub_lib="$tmp/lib"
mkdir -p "$stub_lib"
# The library has no trailing newline; the stub needs its own line.
{ cat "$ROOT/lib/aur-integration.sh"; printf '\n'; } >|"$stub_lib/aur-integration.sh"
cat >>"$stub_lib/aur-integration.sh" <<STUB
init_aur_repo() {
    printf '%s\n' "\$1" >|"$tmp/init.arg"
    git clone "https://aur.archlinux.org/\$1.git" "\$AUR_REPO_DIR/\$1"
}
STUB
export LIB_INSTALL_DIR="$stub_lib"

# shellcheck source=../lib/modes/aur-init.sh
source "$ROOT/lib/modes/aur-init.sh"

if ! mode_aur_init >|"$tmp/init.out" 2>&1; then
    echo "mode_aur_init failed"
    cat "$tmp/init.out"
    exit 1
fi
if [[ "$(cat "$tmp/init.arg" 2>/dev/null)" != "demopkg-git" ]]; then
    echo "aur-init did not clone demopkg-git: $(cat "$tmp/init.arg" 2>/dev/null)"
    cat "$tmp/init.out"
    exit 1
fi

# dry-run with an existing clone and reinit answer y must not delete or clone.
clone="$tmp/aur/demopkg-git"
mkdir -p "$clone/.git"
printf 'keep\n' >|"$clone/marker"
rm -f "$tmp/init.arg" "$tmp/git.log"
export dry_run=1
(
    prompt() { printf -v "$2" '%s' y; }
    mode_aur_init >|"$tmp/dry.out" 2>&1
) || exit 1
if [[ ! -f "$clone/marker" || "$(cat "$clone/marker")" != "keep" ]]; then
    echo "dry-run removed the existing clone"
    exit 1
fi
if [[ -f "$tmp/init.arg" || -f "$tmp/git.log" ]]; then
    echo "dry-run called git clone"
    cat "$tmp/init.arg" 2>/dev/null || true
    cat "$tmp/git.log" 2>/dev/null || true
    exit 1
fi
if ! grep -F -q "[aur-init] Dry run: would remove $clone" "$tmp/dry.out"; then
    echo "dry-run did not report the removal"
    cat "$tmp/dry.out"
    exit 1
fi
if ! grep -F -q "[aur-init] Dry run: would clone https://aur.archlinux.org/demopkg-git.git into $clone and set the push URL to ssh://aur@aur.archlinux.org/demopkg-git.git" "$tmp/dry.out"; then
    echo "dry-run did not report the clone"
    cat "$tmp/dry.out"
    exit 1
fi

# shellcheck source=../lib/modes/aur-deploy.sh
source "$ROOT/lib/modes/aur-deploy.sh"

# Simulate generation holding the published lock between removing and writing .SRCINFO.
export SRCINFO="$AUR_DIR/.SRCINFO"
unset OUT_DIR PKGBUILD _AURGEN_LOCK_FD

# Rollback preview with absent locks must not create output or clone lock files
# even when both parents are read-only, while real rollback still requires them.
(
    ro_aur="$tmp/ro-aur"
    ro_clones="$tmp/ro-clones"
    ro_stub_lib="$tmp/ro-lib"
    mkdir -p "$ro_aur" "$ro_clones" "$ro_stub_lib" || exit 1
    printf '%s\n' 'aur_integration:' "  aur_repo_dir: $ro_clones" >|"$ro_aur/aurgen.install.yaml"
    printf 'pkgbase = demopkg-git\n' >|"$ro_aur/.SRCINFO"
    chmod 0555 "$ro_aur" "$ro_clones" || exit 1
    { cat "$ROOT/lib/aur-integration.sh"; printf '\n'; } >|"$ro_stub_lib/aur-integration.sh"
    cat >>"$ro_stub_lib/aur-integration.sh" <<STUB
_aur_rollback_repo() {
    printf '%s\n' "\$1" >|"$tmp/ro-preview.arg"
    if [[ -e "$ro_aur/.aurgen.lock" || -e "$ro_clones/.aurgen-locks/\$1" ]]; then
        if flock -n "$ro_aur/.aurgen.lock" true || flock -n "$ro_clones/.aurgen-locks/\$1" true; then
            echo "Rollback preview did not hold existing locks in order" >&2
            return 1
        fi
    fi
}
STUB
    export LIB_INSTALL_DIR="$ro_stub_lib"
    if ! AUR_DIR="$ro_aur" SRCINFO="$ro_aur/.SRCINFO" dry_run=1 AURGEN_ROLLBACK=1 mode_aur_deploy >|"$tmp/ro-mode.out" 2>|"$tmp/ro-mode.err"; then
        echo "Direct rollback preview failed under read-only parents without locks"
        cat "$tmp/ro-mode.out" "$tmp/ro-mode.err"
        exit 1
    fi
    if [[ "$(<"$tmp/ro-preview.arg")" != demopkg-git || -e "$ro_aur/.aurgen.lock" || -e "$ro_clones/.aurgen-locks" ]]; then
        echo "Direct rollback preview created lock files or selected the wrong package"
        exit 1
    fi
    rm -f "$tmp/ro-preview.arg"
    if AUR_DIR="$ro_aur" SRCINFO="$ro_aur/.SRCINFO" dry_run=0 AURGEN_ROLLBACK=1 mode_aur_deploy >|"$tmp/ro-mode-real.out" 2>|"$tmp/ro-mode-real.err" \
        || [[ -e "$tmp/ro-preview.arg" ]]; then
        echo "Direct real rollback bypassed a read-only output directory"
        exit 1
    fi

    # Pre-existing read-only locks are acquired in output-before-clone order for preview,
    # and a held clone lock blocks preview.
    chmod 0755 "$ro_aur" "$ro_clones" || exit 1
    mkdir -p "$ro_clones/.aurgen-locks" || exit 1
    : >| "$ro_aur/.aurgen.lock"
    : >| "$ro_clones/.aurgen-locks/demopkg-git"
    chmod 0444 "$ro_aur/.aurgen.lock" "$ro_clones/.aurgen-locks/demopkg-git" || exit 1
    chmod 0555 "$ro_aur" "$ro_clones" "$ro_clones/.aurgen-locks" || exit 1
    (
        : >| "$tmp/ro-lock-order"
        aurgen_lock_output() {
            printf '%s\n' "$2" >> "$tmp/ro-lock-order"
            flock -n "$1" && [[ "$2" -ef "/proc/self/fd/$1" ]]
        }
        AUR_DIR="$ro_aur" SRCINFO="$ro_aur/.SRCINFO" dry_run=1 AURGEN_ROLLBACK=1 mode_aur_deploy
    ) >|"$tmp/ro-order.out" 2>|"$tmp/ro-order.err" || {
        echo "Direct rollback preview failed to acquire existing read-only locks"
        cat "$tmp/ro-order.out" "$tmp/ro-order.err"
        exit 1
    }
    if ! cmp -s "$tmp/ro-lock-order" <(printf '%s\n' "$ro_aur/.aurgen.lock" "$ro_clones/.aurgen-locks/demopkg-git"); then
        echo "Direct rollback preview did not acquire output lock before clone lock"
        cat "$tmp/ro-lock-order"
        exit 1
    fi
    rm -f "$tmp/ro-preview.arg"
    (
        exec {clone_fd}<"$ro_clones/.aurgen-locks/demopkg-git" || exit 1
        flock -n "$clone_fd" || exit 1
        if AUR_DIR="$ro_aur" SRCINFO="$ro_aur/.SRCINFO" dry_run=1 AURGEN_ROLLBACK=1 mode_aur_deploy >|"$tmp/ro-clone-held.out" 2>|"$tmp/ro-clone-held.err" \
            || ! grep -Fq 'locked by another operation' "$tmp/ro-clone-held.err" \
            || [[ -e "$tmp/ro-preview.arg" ]]; then
            echo "Direct rollback preview ignored a held clone lock"
            cat "$tmp/ro-clone-held.out" "$tmp/ro-clone-held.err"
            exit 1
        fi
    ) || exit 1
) || exit 1

# End-to-end CLI rollback preview through aurgen_init must not create aur/.gitignore,
# aur/.aurgen.lock, or clone locks, must honor held output locks, and real rollback
# must still require its mutation locks.
(
    export PATH="$saved_path"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file GIT_TERMINAL_PROMPT=0
    unset LIB_INSTALL_DIR SRCINFO PKGBUILD OUT_DIR AUR_DIR PKGNAME AURGEN_ROLLBACK dry_run _AURGEN_LOCK_FD
    mapfile -t git_local_vars < <(git rev-parse --local-env-vars)
    wait "$!" || exit 1
    unset -v "${git_local_vars[@]}" || exit 1

    cli_repo="$tmp/cli-rollback-repo"
    cli_clones="$tmp/cli-rollback-clones"
    cli_upstream="$tmp/cli-rollback-upstream.git"
    cli_clone="$cli_clones/demopkg-git"
    mkdir -p "$cli_repo/aur" "$cli_clones" || exit 1
    git init -q -b main "$cli_repo" || exit 1
    git -C "$cli_repo" remote add origin "https://github.com/example/demopkg.git" || exit 1
    printf '%s\n' 'aur_integration:' "  aur_repo_dir: $cli_clones" >|"$cli_repo/aur/aurgen.install.yaml"
    printf 'pkgbase = demopkg-git\n' >|"$cli_repo/aur/.SRCINFO"

    git init -q --bare -b master "$cli_upstream" || exit 1
    git clone -q "$cli_upstream" "$cli_clone" 2>/dev/null || exit 1
    git -C "$cli_clone" config user.email "test@example.com"
    git -C "$cli_clone" config user.name "AURGen Test"
    git -C "$cli_clone" config commit.gpgsign false
    printf 'pkgname=demopkg-git\n' >|"$cli_clone/PKGBUILD"
    git -C "$cli_clone" add PKGBUILD || exit 1
    git -C "$cli_clone" commit -q -m init || exit 1
    git -C "$cli_clone" push -q -u origin master || exit 1
    cli_published=$(git -C "$cli_clone" rev-parse HEAD) || exit 1
    printf '# pending\n' >> "$cli_clone/PKGBUILD"
    git -C "$cli_clone" add PKGBUILD || exit 1
    git -C "$cli_clone" commit -q -m pending || exit 1
    cli_pending=$(git -C "$cli_clone" rev-parse HEAD) || exit 1

    chmod 0555 "$cli_repo/aur" "$cli_clones" || exit 1
    if ! (cd "$cli_repo" && "$ROOT/bin/aurgen" -n --dry-run aur-deploy --rollback </dev/null) >|"$tmp/cli-rb-dry.out" 2>|"$tmp/cli-rb-dry.err"; then
        echo "CLI rollback preview failed with read-only output and clone parents"
        cat "$tmp/cli-rb-dry.out" "$tmp/cli-rb-dry.err"
        exit 1
    fi
    if ! grep -Fq 'Would reset 1 unpushed commit(s) to origin/master' "$tmp/cli-rb-dry.out" \
        || [[ -e "$cli_repo/aur/.aurgen.lock" || -e "$cli_repo/aur/.gitignore" || -e "$cli_clones/.aurgen-locks" ]] \
        || [[ "$(git -C "$cli_clone" rev-parse HEAD)" != "$cli_pending" ]]; then
        echo "CLI rollback preview created files, missed reset report, or changed HEAD"
        cat "$tmp/cli-rb-dry.out" "$tmp/cli-rb-dry.err"
        exit 1
    fi

    # An existing held output lock blocks CLI rollback preview.
    chmod 0755 "$cli_repo/aur" || exit 1
    : >| "$cli_repo/aur/.aurgen.lock"
    (
        exec {cli_out_fd}<"$cli_repo/aur/.aurgen.lock" || exit 1
        flock -n "$cli_out_fd" || exit 1
        if (cd "$cli_repo" && "$ROOT/bin/aurgen" -n --dry-run aur-deploy --rollback </dev/null) >|"$tmp/cli-rb-held.out" 2>|"$tmp/cli-rb-held.err" \
            || ! grep -Fq 'Another process is already updating PKGBUILD' "$tmp/cli-rb-held.err" \
            || [[ -e "$cli_repo/aur/.gitignore" || -e "$cli_clones/.aurgen-locks" ]]; then
            echo "Held output lock did not block CLI rollback preview cleanly"
            cat "$tmp/cli-rb-held.out" "$tmp/cli-rb-held.err"
            exit 1
        fi
    ) || exit 1

    # An existing unlocked read-only output lock is acquired read-only and released cleanly on exit.
    chmod 0444 "$cli_repo/aur/.aurgen.lock" || exit 1
    chmod 0555 "$cli_repo/aur" || exit 1
    if ! (cd "$cli_repo" && "$ROOT/bin/aurgen" -n --dry-run aur-deploy --rollback </dev/null) >|"$tmp/cli-rb-ro.out" 2>|"$tmp/cli-rb-ro.err" \
        || ! grep -Fq 'Would reset 1 unpushed commit(s) to origin/master' "$tmp/cli-rb-ro.out" \
        || [[ -e "$cli_clones/.aurgen-locks" || "$(git -C "$cli_clone" rev-parse HEAD)" != "$cli_pending" ]]; then
        echo "CLI rollback preview failed with an unlocked read-only output lock"
        cat "$tmp/cli-rb-ro.out" "$tmp/cli-rb-ro.err"
        exit 1
    fi

    # Real CLI rollback still fails when the clone parent is read-only and succeeds once writable.
    chmod 0755 "$cli_repo/aur" || exit 1
    chmod 0644 "$cli_repo/aur/.aurgen.lock" || exit 1
    if (cd "$cli_repo" && "$ROOT/bin/aurgen" -n aur-deploy --rollback </dev/null) >|"$tmp/cli-rb-real-ro.out" 2>|"$tmp/cli-rb-real-ro.err" \
        || [[ "$(git -C "$cli_clone" rev-parse HEAD)" != "$cli_pending" ]]; then
        echo "Real CLI rollback succeeded with a read-only clone parent"
        cat "$tmp/cli-rb-real-ro.out" "$tmp/cli-rb-real-ro.err"
        exit 1
    fi
    chmod 0755 "$cli_clones" || exit 1
    if ! (cd "$cli_repo" && "$ROOT/bin/aurgen" -n aur-deploy --rollback </dev/null) >|"$tmp/cli-rb-real-ok.out" 2>|"$tmp/cli-rb-real-ok.err" \
        || [[ ! -e "$cli_clones/.aurgen-locks/demopkg-git" || "$(git -C "$cli_clone" rev-parse HEAD)" != "$cli_published" ]]; then
        echo "Real CLI rollback failed to create its clone lock and reset HEAD"
        cat "$tmp/cli-rb-real-ok.out" "$tmp/cli-rb-real-ok.err"
        exit 1
    fi

    # --package reaches the rollback, an inherited AURGEN_AUR_PACKAGE does not.
    if (cd "$cli_repo" && "$ROOT/bin/aurgen" -n --dry-run --package otherpkg aur-deploy --rollback </dev/null) >|"$tmp/cli-rb-pkg.out" 2>|"$tmp/cli-rb-pkg.err" \
        || ! grep -Fq -- '--package must name demopkg or demopkg-git, not otherpkg' "$tmp/cli-rb-pkg.err"; then
        echo "CLI rollback did not check --package against the sibling names"
        cat "$tmp/cli-rb-pkg.out" "$tmp/cli-rb-pkg.err"
        exit 1
    fi
    if ! (cd "$cli_repo" && AURGEN_AUR_PACKAGE=otherpkg "$ROOT/bin/aurgen" -n --dry-run aur-deploy --rollback </dev/null) >|"$tmp/cli-rb-env.out" 2>|"$tmp/cli-rb-env.err"; then
        echo "An inherited AURGEN_AUR_PACKAGE selected the rollback clone"
        cat "$tmp/cli-rb-env.out" "$tmp/cli-rb-env.err"
        exit 1
    fi
) || exit 1

# --package (AURGEN_AUR_PACKAGE) points aur-push and aur-deploy --rollback at the sibling
# clone that aur/.SRCINFO does not name, without regenerating it.
(
    export PATH="$saved_path" LIB_INSTALL_DIR="$ROOT/lib" PKGNAME=demopkg dry_run=0
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
    unset OUT_DIR PKGBUILD _AURGEN_LOCK_FD AURGEN_ROLLBACK AURGEN_AUR_PACKAGE GIT_SSH_COMMAND
    mapfile -t git_local_vars < <(git rev-parse --local-env-vars)
    wait "$!" || exit 1
    unset -v "${git_local_vars[@]}" || exit 1
    # A real push must not query the AUR website.
    curl() { return 1; }

    sib="$tmp/sibling"
    export AUR_DIR="$sib/aur" SRCINFO="$sib/aur/.SRCINFO"
    mkdir -p "$AUR_DIR" "$sib/clones" "$sib/bin" || exit 1
    printf '%s\n' 'aur_integration:' "  aur_repo_dir: $sib/clones" '  validate_before_push: false' >|"$AUR_DIR/aurgen.install.yaml"
    printf 'pkgbase = demopkg-git\n\tpkgname = demopkg-git\n' >|"$SRCINFO"

    # The AUR SSH URL of each package is served from its own local bare repository.
    cat >|"$sib/bin/aur-ssh" <<EOF
#!/bin/bash
cmd="\${*: -1}"
# A push-fails marker makes every push fail, as a dropped SSH connection would.
[[ "\$cmd" == git-receive-pack* && -e "$sib/push-fails" ]] && exit 1
case "\$cmd" in
    "git-receive-pack '/demopkg.git'"|"git-upload-pack '/demopkg.git'") exec "\${cmd%% *}" "$sib/demopkg.git" ;;
    "git-receive-pack '/demopkg-git.git'"|"git-upload-pack '/demopkg-git.git'") exec "\${cmd%% *}" "$sib/demopkg-git.git" ;;
    "git-receive-pack '/my.tool.git'"|"git-upload-pack '/my.tool.git'") exec "\${cmd%% *}" "$sib/my.tool.git" ;;
esac
exit 1
EOF
    chmod +x "$sib/bin/aur-ssh" || exit 1
    export GIT_SSH="$sib/bin/aur-ssh" GIT_SSH_VARIANT=simple GIT_ALLOW_PROTOCOL=file:ssh

    for name in demopkg demopkg-git; do
        git init -q --bare -b master "$sib/$name.git" || exit 1
        git clone -q "$sib/$name.git" "$sib/clones/$name" 2>/dev/null || exit 1
        git -C "$sib/clones/$name" remote set-url origin "ssh://aur@aur.archlinux.org/$name.git" || exit 1
        printf 'pkgname=%s\n' "$name" >|"$sib/clones/$name/PKGBUILD"
        git -C "$sib/clones/$name" add PKGBUILD || exit 1
        git -C "$sib/clones/$name" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init || exit 1
        git -C "$sib/clones/$name" push -q -u origin master 2>/dev/null || exit 1
    done
    printf '# pending\n' >> "$sib/clones/demopkg/PKGBUILD"
    git -C "$sib/clones/demopkg" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -am pending || exit 1
    release_head=$(git -C "$sib/clones/demopkg" rev-parse HEAD) || exit 1
    release_published=$(git -C "$sib/demopkg.git" rev-parse master) || exit 1
    sibling_state() {
        git -C "$sib/clones/demopkg-git" show-ref
        git -C "$sib/clones/demopkg-git" status --porcelain
        git -C "$sib/demopkg-git.git" show-ref
    }
    git_state=$(sibling_state)

    # Without --package the clone .SRCINFO names is used: demopkg-git has nothing to push.
    if ! mode_aur_push >|"$tmp/sib-default.out" 2>|"$tmp/sib-default.err" \
        || ! grep -Fq '[aur-push] Nothing to push' "$tmp/sib-default.out" \
        || [[ "$(git -C "$sib/demopkg.git" rev-parse master)" != "$release_published" ]]; then
        echo "aur-push without --package did not use the demopkg-git clone from .SRCINFO"
        cat "$tmp/sib-default.out" "$tmp/sib-default.err"
        exit 1
    fi
    for bad in otherpkg demopkg-git-git; do
        if AURGEN_AUR_PACKAGE="$bad" mode_aur_push >|"$tmp/sib-bad.out" 2>|"$tmp/sib-bad.err" \
            || ! grep -Fq -- "[aur-push] --package must name demopkg or demopkg-git, not $bad" "$tmp/sib-bad.err" \
            || [[ "$(git -C "$sib/demopkg.git" rev-parse master)" != "$release_published" ]]; then
            echo "aur-push accepted --package $bad or pushed"
            cat "$tmp/sib-bad.out" "$tmp/sib-bad.err"
            exit 1
        fi
        if AURGEN_ROLLBACK=1 AURGEN_AUR_PACKAGE="$bad" mode_aur_deploy >|"$tmp/sib-bad-rb.out" 2>|"$tmp/sib-bad-rb.err" \
            || ! grep -Fq -- "[aur-deploy] --package must name demopkg or demopkg-git, not $bad" "$tmp/sib-bad-rb.err" \
            || [[ "$(git -C "$sib/clones/demopkg" rev-parse HEAD)" != "$release_head" ]]; then
            echo "aur-deploy --rollback accepted --package $bad or rolled back"
            cat "$tmp/sib-bad-rb.out" "$tmp/sib-bad-rb.err"
            exit 1
        fi
    done
    # PKGNAME may carry the -git suffix; the sibling names stay the same.
    if ! PKGNAME=demopkg-git AURGEN_AUR_PACKAGE=demopkg dry_run=1 mode_aur_push >|"$tmp/sib-dry.out" 2>|"$tmp/sib-dry.err" \
        || ! grep -Fq "Would push 1 commit(s) from $sib/clones/demopkg to AUR" "$tmp/sib-dry.out"; then
        echo "aur-push --dry-run --package demopkg did not preview the release clone"
        cat "$tmp/sib-dry.out" "$tmp/sib-dry.err"
        exit 1
    fi
    if ! AURGEN_ROLLBACK=1 AURGEN_AUR_PACKAGE=demopkg dry_run=1 mode_aur_deploy >|"$tmp/sib-rb.out" 2>|"$tmp/sib-rb.err" \
        || ! grep -Fq 'Would reset 1 unpushed commit(s) to origin/master' "$tmp/sib-rb.out" \
        || [[ "$(git -C "$sib/clones/demopkg" rev-parse HEAD)" != "$release_head" ]]; then
        echo "aur-deploy --dry-run --rollback --package demopkg did not preview the release clone"
        cat "$tmp/sib-rb.out" "$tmp/sib-rb.err"
        exit 1
    fi
    if ! AURGEN_AUR_PACKAGE=demopkg mode_aur_push >|"$tmp/sib-push.out" 2>|"$tmp/sib-push.err" \
        || [[ "$(git -C "$sib/demopkg.git" rev-parse master)" != "$release_head" ]]; then
        echo "aur-push --package demopkg did not push the release clone"
        cat "$tmp/sib-push.out" "$tmp/sib-push.err"
        exit 1
    fi
    if [[ "$(sibling_state)" != "$git_state" || "$(<"$SRCINFO")" != $'pkgbase = demopkg-git\n\tpkgname = demopkg-git' ]]; then
        echo "--package changed the demopkg-git clone or aur/.SRCINFO"
        exit 1
    fi

    # The documented retries after a failed push must keep the failed selection: aur/.SRCINFO can
    # name the other sibling (whose clone is ahead too), carry only pkgname, or be absent.
    integ="$ROOT/doc/AUR-INTEGRATION.md"
    if [[ ! -f "$integ" ]]; then
        printf 'SKIP: doc/AUR-INTEGRATION.md absent (trimmed source tree), push retry rows not run\n'
        exit 0
    fi
    push_entry=$(awk '$0 == "**Failed to push to AUR**" { on = 1 } on && /^$/ { exit } on { print }' "$integ")
    # Print each backticked span of <line>, one per line.
    backticked() {
        local rest="$1"
        while [[ "$rest" == *\`*\`* ]]; do
            rest=${rest#*\`}
            printf '%s\n' "${rest%%\`*}"
            rest=${rest#*\`}
        done
    }
    # Usage: doc_line <line prefix>; prints the first line of the entry that starts with it.
    doc_line() {
        local line
        while IFS= read -r line; do
            [[ "$line" == "$1"* ]] && { printf '%s\n' "$line"; return 0; }
        done <<< "$push_entry"
        return 1
    }
    pinned_line=$(doc_line '- Retry with `') || { echo "$integ Failed to push to AUR has no pinned retry"; exit 1; }
    sibling_line=$(doc_line '- When the failed package is the configured one or its `-git` sibling') \
        || { echo "$integ Failed to push to AUR has no sibling retry"; exit 1; }
    bare_line=$(doc_line '- Retry without `--package`') || { echo "$integ Failed to push to AUR has no bare retry"; exit 1; }
    pinned_doc=$(backticked "$pinned_line" | head -n 1)
    sibling_spans=$(backticked "$sibling_line")
    bare_spans=$(backticked "$bare_line")
    sibling_doc=$(grep -m 1 '^aurgen .*--package' <<< "$sibling_spans")
    bare_preview_doc=$(grep -m 1 '^aurgen .*--dry-run aur-push$' <<< "$bare_spans")
    bare_doc=$(grep -m 1 '^aurgen \[-c <file>\] aur-push$' <<< "$bare_spans")
    bare_expect_doc=$(grep -m 1 '^Would push ' <<< "$bare_spans")
    for doc_cmd in pinned_doc sibling_doc bare_preview_doc bare_doc bare_expect_doc; do
        [[ -n "${!doc_cmd}" ]] || { echo "$integ Failed to push to AUR lacks the $doc_cmd command"; exit 1; }
    done
    # Siblings keep --package rather than regenerating; the metadata fallbacks are documented.
    for want in 'standalone `aurgen [-c <file>] --package <name> aur-push`' 'never regenerate' \
        'outside that sibling pair' '`pkgname`' 'when `aur/.SRCINFO` is absent' 'configured package name'; do
        grep -Fq -- "$want" <<< "$push_entry" || { echo "$integ Failed to push to AUR does not say: $want"; exit 1; }
    done

    # Run a documented aur-push command for a push of <failed> that used config <cfg> (empty: none).
    # Returns 2 for a word it does not know, such as a regeneration.
    # Usage: run_doc_command <command> <failed package> <config file or empty>
    run_doc_command() {
        local failed="$2" cfg="$3" i dry=0
        local -a words selection=()
        read -ra words <<< "$1"
        [[ "${words[0]:-}" == aurgen ]] || return 2
        for (( i = 1; i < ${#words[@]}; i++ )); do
            case "${words[i]}" in
                '[-c'|-c)
                    (( i += 1 ))
                    [[ "${words[i]}" == '<file>]' || "${words[i]}" == '<file>' ]] || return 2
                    [[ -z "$cfg" ]] || selection+=("AURGEN_CONFIG_FILE=$cfg") ;;
                --package)
                    (( i += 1 ))
                    [[ "${words[i]}" == '<name>' || "${words[i]}" == '<package>' ]] || return 2
                    selection+=("AURGEN_AUR_PACKAGE=$failed") ;;
                --dry-run) dry=1 ;;
                aur-push) ;;
                *) return 2 ;;
            esac
        done
        (
            unset AURGEN_CONFIG_FILE AURGEN_AUR_PACKAGE
            dry_run=$dry
            (( ${#selection[@]} == 0 )) || export "${selection[@]}"
            mode_aur_push
        )
    }

    # Write aur/.SRCINFO from <spec>: pkgbase:<name>, pkgname:<name> (no pkgbase) or absent.
    write_srcinfo() {
        case "$1" in
            pkgbase:*) printf 'pkgbase = %s\n\tpkgname = %s\n' "${1#*:}" "${1#*:}" >|"$SRCINFO" ;;
            pkgname:*) printf 'pkgver = 1\n\tpkgname = %s\n' "${1#*:}" >|"$SRCINFO" ;;
            absent) rm -f -- "$SRCINFO" ;;
            *) return 1 ;;
        esac
    }

    # Fail a push of <failed> (explicit: with --package; bare: the clone the metadata picks), switch
    # aur/.SRCINFO to <retry metadata>, then follow the <kind> retry (pinned, sibling or bare).
    # Usage: retry_case <metadata at failure> <retry metadata> <failed> <explicit|bare> <kind> <cfg or empty> <clones dir>
    retry_case() {
        local at_fail="$1" at_retry="$2" failed="$3" how="$4" kind="$5" cfg="$6" clones="$7"
        local other=demopkg name failed_head other_published label status cmd expect
        [[ "$failed" != demopkg ]] || other=demopkg-git
        label="$how push of $failed ($at_fail, then $at_retry${cfg:+, -c $cfg}), $kind retry"
        write_srcinfo "$at_fail" || return 1
        for name in demopkg demopkg-git; do
            printf '# retry %s\n' "$label" >> "$clones/$name/PKGBUILD"
            git -C "$clones/$name" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -am "retry" || return 1
        done
        failed_head=$(git -C "$clones/$failed" rev-parse HEAD) || return 1
        other_published=$(git -C "$sib/$other.git" rev-parse master) || return 1

        : >|"$sib/push-fails"
        local -a fail_env=("AURGEN_CONFIG_FILE=$cfg")
        [[ "$how" == bare ]] || fail_env+=("AURGEN_AUR_PACKAGE=$failed")
        if ( export "${fail_env[@]}"; mode_aur_push ) >|"$tmp/retry-fail.out" 2>|"$tmp/retry-fail.err" \
            || ! grep -Fq '[aur-integration] Failed to push to AUR' "$tmp/retry-fail.err" \
            || ! grep -Fq "Pushing to AUR: $failed" "$tmp/retry-fail.out" "$tmp/retry-fail.err"; then
            echo "The $label did not fail on $failed"
            cat "$tmp/retry-fail.out" "$tmp/retry-fail.err"
            rm -f -- "$sib/push-fails"
            return 1
        fi
        rm -f -- "$sib/push-fails"
        write_srcinfo "$at_retry" || return 1

        case "$kind" in
            pinned) cmd="$pinned_doc" ;;
            sibling) cmd="$sibling_doc" ;;
            bare)
                cmd="$bare_doc"
                expect=${bare_expect_doc//<n>/1}
                expect=${expect//<aur_repo_dir>/$clones}
                expect=${expect//<package>/$failed}
                run_doc_command "$bare_preview_doc" "$failed" "$cfg" >|"$tmp/retry-preview.out" 2>|"$tmp/retry-preview.err"
                status=$?
                if (( status != 0 )) || ! grep -Fq -- "$expect" "$tmp/retry-preview.out"; then
                    echo "The documented preview '$bare_preview_doc' for the $label did not print: $expect"
                    cat "$tmp/retry-preview.out" "$tmp/retry-preview.err"
                    return 1
                fi ;;
            *) return 1 ;;
        esac
        run_doc_command "$cmd" "$failed" "$cfg" >|"$tmp/retry.out" 2>|"$tmp/retry.err"
        status=$?
        if (( status == 2 )); then
            echo "Unknown word in the documented retry: $cmd"
            return 1
        fi
        if (( status != 0 )) \
            || [[ "$(git -C "$sib/$failed.git" rev-parse master)" != "$failed_head" ]] \
            || [[ "$(git -C "$sib/$other.git" rev-parse master)" != "$other_published" ]]; then
            echo "The documented retry '$cmd' after the $label did not publish only $failed"
            cat "$tmp/retry.out" "$tmp/retry.err"
            return 1
        fi
        # Leave the other clone in sync for the next case.
        git -C "$clones/$other" push -q origin HEAD:master 2>/dev/null || return 1
    }

    retry_case pkgbase:demopkg pkgbase:demopkg demopkg-git explicit pinned "" "$sib/clones" || exit 1
    retry_case pkgbase:demopkg-git pkgbase:demopkg-git demopkg explicit pinned "" "$sib/clones" || exit 1
    # After aurgen clean the bare selection falls back to PKGNAME (demopkg); --package still wins.
    retry_case absent absent demopkg-git explicit pinned "" "$sib/clones" || exit 1
    # A bare retry is right when its preview names the failed clone: absent metadata picks PKGNAME,
    # pkgname-only metadata picks its pkgname.
    retry_case absent absent demopkg bare bare "" "$sib/clones" || exit 1
    retry_case pkgname:demopkg-git pkgname:demopkg-git demopkg-git bare bare "" "$sib/clones" || exit 1
    # A failed bare push of a sibling, then a generation of the other one: --package retries it
    # without regenerating (which would delete the release tarball and signature).
    retry_case pkgbase:demopkg-git pkgbase:demopkg demopkg-git bare sibling "" "$sib/clones" || exit 1
    # In that state the bare preview names the other clone, so the documented gate refuses it.
    gate_expect=${bare_expect_doc//<n>/1}
    gate_expect=${gate_expect//<aur_repo_dir>/$sib/clones}
    gate_expect=${gate_expect//<package>/demopkg-git}
    for name in demopkg demopkg-git; do
        printf '# gate\n' >> "$sib/clones/$name/PKGBUILD"
        git -C "$sib/clones/$name" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -am gate || exit 1
    done
    if ! run_doc_command "$bare_preview_doc" demopkg-git "" >|"$tmp/gate.out" 2>|"$tmp/gate.err" \
        || grep -Fq -- "$gate_expect" "$tmp/gate.out" \
        || ! grep -Fq "Would push 1 commit(s) from $sib/clones/demopkg to AUR" "$tmp/gate.out"; then
        echo "The bare preview with aur/.SRCINFO naming demopkg did not name only the demopkg clone"
        cat "$tmp/gate.out" "$tmp/gate.err"
        exit 1
    fi
    for name in demopkg demopkg-git; do
        git -C "$sib/clones/$name" push -q origin HEAD:master 2>/dev/null || exit 1
    done

    # With an alternate config the retry must reach that config's clone; the default
    # config's clones are in sync, so a retry without -c pushes nothing.
    alt_cfg="$sib/alt.yaml"
    printf '%s\n' 'aur_integration:' "  aur_repo_dir: $sib/alt-clones" '  validate_before_push: false' >|"$alt_cfg"
    for name in demopkg demopkg-git; do
        git clone -q "$sib/$name.git" "$sib/alt-clones/$name" 2>/dev/null || exit 1
        git -C "$sib/alt-clones/$name" remote set-url origin "ssh://aur@aur.archlinux.org/$name.git" || exit 1
    done
    retry_case pkgbase:demopkg pkgbase:demopkg demopkg-git explicit pinned "$alt_cfg" "$sib/alt-clones" || exit 1
    retry_case absent absent demopkg-git explicit pinned "$alt_cfg" "$sib/alt-clones" || exit 1

    # A package base outside the sibling pair (a hand-written pkgbase=my.tool) that aur/.SRCINFO
    # already names is retried and rolled back without a regeneration, which would rebuild the
    # reviewed aur/PKGBUILD and delete the release assets. The documented check is literal, so
    # metadata naming myxtool never passes for my.tool, and a `Nothing to push` preview leads to a
    # remote check of the commit, not to another clone.
    # Usage: first_span <text> <prefix>; prints the first backticked span of <text> starting with <prefix>.
    first_span() {
        local span
        while IFS= read -r span; do
            [[ "$span" == "$2"* ]] && { printf '%s\n' "$span"; return 0; }
        done < <(backticked "$1")
        return 1
    }
    # Run a documented grep or git command for <package> from $sib, where aur/.SRCINFO is $SRCINFO.
    # Returns 3 for shell syntax the documentation should not need.
    # Usage: run_doc_check <command> <package>
    run_doc_check() {
        local cmd="$1" raw repo_dir
        raw=${cmd//"<package>"/}
        raw=${raw//"<aur_repo_dir>"/}
        if [[ "$raw" == *[\;\|\&\$\`\<\>\(\)]* || ( "$cmd" != 'grep '* && "$cmd" != 'git '* ) ]]; then
            echo "Unexpected documented check: $cmd"
            return 3
        fi
        printf -v repo_dir '%q' "$sib/clones"
        cmd=${cmd//"<package>"/"$2"}
        cmd=${cmd//"<aur_repo_dir>"/"$repo_dir"}
        (cd -- "$sib" && bash -c "$cmd")
    }
    behind_entry=$(awk '$0 == "**AUR clone is behind origin**" { on = 1 } on && /^$/ { exit } on { print }' "$integ")
    other_line=$(grep -m 1 -F -- '- When the refused package is neither the configured package' <<< "$behind_entry") \
        || { echo "$integ AUR clone is behind origin has no recovery for another package base"; exit 1; }
    usage_rb=""
    if [[ -f "$ROOT/doc/USAGE.md" ]]; then
        usage_rb=$(awk '$0 == "#### `--rollback`" { on = 1; next } on && /^(#|```)/ { exit } on { print }' "$ROOT/doc/USAGE.md")
        [[ -n "$usage_rb" ]] || { echo "doc/USAGE.md has no --rollback section"; exit 1; }
    fi
    if grep -Fq 'means it picks another clone' <<< "$bare_line"; then
        echo "$integ still reads Nothing to push as a sign of another clone: $bare_line"
        exit 1
    fi
    for passage in bare_line other_line usage_rb; do
        [[ -n "${!passage}" ]] || continue
        check=$(first_span "${!passage}" "grep -Fx 'pkgbase = <package>'") \
            || { echo "The $passage passage has no literal aur/.SRCINFO check: ${!passage}"; exit 1; }
        first=$(grep -m 1 -F 'pkgbase = <package>' < <(backticked "${!passage}"))
        [[ "$first" == "$check" ]] || { echo "The $passage passage offers $first before its literal check"; exit 1; }
        grep -Fq 'do not regenerate' <<< "${!passage}" \
            || { echo "The $passage passage does not keep an already selected package: ${!passage}"; exit 1; }
        write_srcinfo pkgbase:myxtool || exit 1
        run_doc_check "$check" my.tool >|"$tmp/check.out" 2>&1
        status=$?
        (( status == 1 )) || { echo "The $passage check '$check' accepted myxtool for my.tool (status $status)"; cat "$tmp/check.out"; exit 1; }
        write_srcinfo pkgbase:my.tool || exit 1
        run_doc_check "$check" my.tool >|"$tmp/check.out" 2>&1
        status=$?
        (( status == 0 )) || { echo "The $passage check '$check' rejected my.tool (status $status)"; cat "$tmp/check.out"; exit 1; }
    done
    pkgname_check=$(first_span "$other_line" "grep -m 1 -F 'pkgname = '") \
        || { echo "$integ gives no check for pkgname-only metadata: $other_line"; exit 1; }
    write_srcinfo pkgname:my.tool || exit 1
    [[ "$(run_doc_check "$pkgname_check" my.tool)" == $'\tpkgname = my.tool' ]] \
        || { echo "The pkgname-only check '$pkgname_check' did not print the first pkgname"; exit 1; }
    fetch_doc=$(first_span "$bare_line" 'git -C <aur_repo_dir>/<package> fetch ') \
        || { echo "$integ bare retry does not fetch before checking the commit: $bare_line"; exit 1; }
    published_doc=$(first_span "$bare_line" 'git -C <aur_repo_dir>/<package> merge-base --is-ancestor ') \
        || { echo "$integ bare retry does not check the commit against the remote: $bare_line"; exit 1; }

    third="$sib/clones/my.tool"
    git init -q --bare -b master "$sib/my.tool.git" || exit 1
    git clone -q "$sib/my.tool.git" "$third" 2>/dev/null || exit 1
    git -C "$third" remote set-url origin "ssh://aur@aur.archlinux.org/my.tool.git" || exit 1
    printf 'pkgbase=my.tool\n' >|"$third/PKGBUILD"
    git -C "$third" add PKGBUILD || exit 1
    git -C "$third" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init || exit 1
    git -C "$third" push -q -u origin master 2>/dev/null || exit 1
    printf 'pkgbase=my.tool # reviewed\n' >|"$AUR_DIR/PKGBUILD"
    printf 'tarball\n' >|"$AUR_DIR/my.tool-1.0.tar.gz"
    printf 'signature\n' >|"$AUR_DIR/my.tool-1.0.tar.gz.sig"
    write_srcinfo pkgbase:my.tool || exit 1
    kept_outputs() { cat -- "$AUR_DIR/PKGBUILD" "$AUR_DIR/my.tool-1.0.tar.gz" "$AUR_DIR/my.tool-1.0.tar.gz.sig" "$SRCINFO"; }
    kept=$(kept_outputs) || exit 1
    pair_state() { git -C "$sib/clones/demopkg" show-ref; sibling_state; git -C "$sib/demopkg.git" show-ref; }
    pair=$(pair_state)

    printf '# release\n' >> "$third/PKGBUILD"
    git -C "$third" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -am release || exit 1
    third_head=$(git -C "$third" rev-parse HEAD) || exit 1
    : >|"$sib/push-fails"
    if ( unset AURGEN_CONFIG_FILE AURGEN_AUR_PACKAGE; mode_aur_push ) >|"$tmp/third-fail.out" 2>|"$tmp/third-fail.err" \
        || ! grep -Fq '[aur-integration] Failed to push to AUR' "$tmp/third-fail.err"; then
        echo "The push of my.tool did not fail"
        cat "$tmp/third-fail.out" "$tmp/third-fail.err"
        exit 1
    fi
    rm -f -- "$sib/push-fails"
    # The push reached the AUR but its response was lost; a later fetch (aur-status) saw it.
    git -C "$third" push -q "$sib/my.tool.git" HEAD:master || exit 1
    git -C "$third" fetch -q origin 2>/dev/null || exit 1
    run_doc_command "$bare_preview_doc" my.tool "" >|"$tmp/third-preview.out" 2>|"$tmp/third-preview.err"
    status=$?
    if (( status != 0 )) || ! grep -Fq '[aur-push] Nothing to push' "$tmp/third-preview.out"; then
        echo "The documented preview '$bare_preview_doc' of a published my.tool commit did not print Nothing to push"
        cat "$tmp/third-preview.out" "$tmp/third-preview.err"
        exit 1
    fi
    check=$(first_span "$bare_line" "grep -Fx 'pkgbase = <package>'") || exit 1
    run_doc_check "$check" my.tool >|"$tmp/third-check.out" 2>&1 \
        || { echo "The documented check did not find my.tool selected"; cat "$tmp/third-check.out"; exit 1; }
    for doc_cmd in "$fetch_doc" "$published_doc"; do
        run_doc_check "$doc_cmd" my.tool >|"$tmp/third-published.out" 2>&1 \
            || { echo "The documented '$doc_cmd' did not confirm the published my.tool commit"; cat "$tmp/third-published.out"; exit 1; }
    done
    if [[ "$(git -C "$sib/my.tool.git" rev-parse master)" != "$third_head" || "$(kept_outputs)" != "$kept" \
        || "$(pair_state)" != "$pair" ]]; then
        echo "The published my.tool retry changed the AUR, the reviewed outputs or the sibling clones"
        exit 1
    fi

    # An unpublished commit fails the same remote check, and the bare rollback the check allows
    # resets only the my.tool clone.
    printf '# unpublished\n' >> "$third/PKGBUILD"
    git -C "$third" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -am unpublished || exit 1
    printf 'draft\n' >|"$third/draft.patch"
    run_doc_check "$fetch_doc" my.tool >|"$tmp/third-unpublished.out" 2>&1 || exit 1
    run_doc_check "$published_doc" my.tool >>"$tmp/third-unpublished.out" 2>&1
    status=$?
    (( status == 1 )) || { echo "The documented '$published_doc' accepted an unpublished commit (status $status)"; exit 1; }
    if ! ( unset AURGEN_AUR_PACKAGE; AURGEN_ROLLBACK=1 dry_run=1 mode_aur_deploy ) >|"$tmp/third-rb-preview.out" 2>|"$tmp/third-rb-preview.err" \
        || ! grep -Fq "Would reset 1 unpushed commit(s) to origin/master in $third" "$tmp/third-rb-preview.out"; then
        echo "The bare rollback preview did not name the my.tool clone"
        cat "$tmp/third-rb-preview.out" "$tmp/third-rb-preview.err"
        exit 1
    fi
    if ! ( unset AURGEN_AUR_PACKAGE; AURGEN_ROLLBACK=1 dry_run=0 mode_aur_deploy ) >|"$tmp/third-rb.out" 2>|"$tmp/third-rb.err" \
        || [[ "$(git -C "$third" rev-parse HEAD)" != "$third_head" || -e "$third/draft.patch" ]]; then
        echo "The bare rollback did not reset the my.tool clone"
        cat "$tmp/third-rb.out" "$tmp/third-rb.err"
        exit 1
    fi
    if [[ "$(kept_outputs)" != "$kept" || "$(pair_state)" != "$pair" ]]; then
        echo "The my.tool rollback changed the reviewed outputs or the sibling clones"
        exit 1
    fi
) || exit 1

cat >>"$stub_lib/aur-integration.sh" <<'STUB'
_aur_rollback_repo() {
    if flock -n "$AUR_DIR/.aurgen.lock" true || flock -n "$AUR_REPO_DIR/.aurgen-locks/$1" true; then
        echo "Rollback reached $1 without holding both locks" >&2
        return 1
    fi
    printf '%s\n' "$1" >|"$tmp/rollback.arg"
}
STUB
exec {generation_fd}>>"$AUR_DIR/.aurgen.lock"
flock -n "$generation_fd" || exit 1
for dry_run in 0 1; do
    AURGEN_ROLLBACK=1 assert_name_error 'Another process is already updating PKGBUILD' mode_aur_deploy
done
printf 'pkgbase = demopkg-git\n' >|"$SRCINFO"
exec {generation_fd}>&-
export dry_run=0
AURGEN_ROLLBACK=1 mode_aur_deploy || exit 1
if [[ "$(<"$tmp/rollback.arg")" != demopkg-git ]]; then
    echo "Direct rollback selected the wrong clone after generation"
    exit 1
fi

# A bad pkgbase takes precedence over both the valid pkgname and PKGNAME.
export SRCINFO="$tmp/traversal.SRCINFO"
export PKGBUILD="$tmp/PKGBUILD"
: > "$PKGBUILD"
printf 'pkgbase = ../victim\npkgname = demopkg\n' >|"$SRCINFO"
mkdir -p "$tmp/victim"
printf 'safe\n' >|"$tmp/victim/keep"
cat >>"$stub_lib/aur-integration.sh" <<'STUB'
check_aur_repo_exists() { echo "lookup $1" >> "$tmp/clone.calls"; return 1; }
rollback_aur_repo() { echo "rollback $1" >> "$tmp/clone.calls"; return 1; }
deploy_to_aur() {
    echo "deploy $1" >> "$tmp/clone.calls"
    cmp -s "$2" "$tmp/generated.SRCINFO"
}
STUB
# shellcheck source=../lib/modes/aur.sh
source "$ROOT/lib/modes/aur.sh"
printf 'pkgbase = Bad\n' >|"$tmp/generated.SRCINFO"
makepkg() { cat "$tmp/generated.SRCINFO"; }

for mode in mode_aur_init mode_aur_status mode_aur_deploy mode_aur_push; do
    assert_name_error 'Invalid AUR package name: ../victim' "$mode"
done
AURGEN_JSON=1 assert_name_error 'Invalid AUR package name: ../victim' mode_aur_status
AURGEN_ROLLBACK=1 assert_name_error 'Invalid AUR package name: ../victim' mode_aur_deploy

exec {lock_fd}</dev/null
aur_clone=""
out="$AUR_DIR" assert_name_error 'Invalid AUR package name: ../victim' _aur_resolve_published_version
if [[ -n "$aur_clone" || -e "/dev/fd/$lock_fd" ]]; then
    echo "Published version lookup selected a clone or kept its lock after a bad name"
    exit 1
fi

# A previous preparation can leave an empty .SRCINFO. Only version lookup uses PKGNAME here.
: >| "$SRCINFO"
assert_name_error '.SRCINFO has no pkgbase or pkgname' mode_aur_push
exec {lock_fd}</dev/null
if ! dry_run=1 out="$AUR_DIR" _aur_resolve_published_version >/dev/null || [[ "$aur_clone" != "$tmp/aur/demopkg" ]]; then
    echo "Published version lookup did not use PKGNAME with an empty .SRCINFO"
    exit 1
fi
PKGNAME=-option out="$AUR_DIR" assert_name_error 'Invalid AUR package name: -option' _aur_resolve_published_version

# Both the deployment and its dry-run preview must check the regenerated name.
for dry_run in 0 1; do
    printf 'pkgbase = demopkg\n' >|"$SRCINFO"
    assert_name_error 'Invalid AUR package name: Bad' mode_aur_deploy
    if [[ "$(<"$SRCINFO")" != 'pkgbase = demopkg' ]]; then
        echo "Invalid regenerated name replaced the current .SRCINFO"
        exit 1
    fi
done

dry_run=0
printf 'pkgver = 2\npkgrel = 1\n' >|"$tmp/generated.SRCINFO"
printf 'pkgbase = \t\npkgname = demopkg\n' >|"$SRCINFO"
assert_name_error 'Invalid AUR package name' mode_aur_deploy

printf 'pkgver = 1\npkgrel = 3\n' >|"$SRCINFO"
cp -- "$SRCINFO" "$tmp/previous.SRCINFO"
assert_name_error '.SRCINFO has no pkgbase or pkgname' mode_aur_deploy
makepkg() { printf 'pkgbase = partial\n'; return 1; }
assert_name_error 'Could not regenerate .SRCINFO' mode_aur_deploy
if ! cmp -s "$SRCINFO" "$tmp/previous.SRCINFO"; then
    echo "Failed regeneration replaced the version-only .SRCINFO"
    exit 1
fi
if [[ ! -f "$tmp/victim/keep" || "$(cat "$tmp/victim/keep")" != "safe" ]]; then
    echo "traversal name touched the sibling directory"
    exit 1
fi
if [[ -f "$tmp/clone.calls" || -f "$tmp/git.log" ]]; then
    echo "Invalid package metadata reached a clone operation"
    cat "$tmp/clone.calls" "$tmp/git.log" 2>/dev/null || true
    exit 1
fi

# The CLI keeps the published path read-only while makepkg prints the replacement.
readonly SRCINFO
printf '%s\n' 'pkgname=demopkg-git' 'pkgver=2' 'pkgrel=1' "arch=('any')" 'package() { :; }' >|"$PKGBUILD"
printf 'pkgbase = demopkg-git\npkgver = 2\npkgrel = 1\npkgname = demopkg-git\n' >|"$tmp/generated.SRCINFO"
makepkg() {
    cat "$tmp/generated.SRCINFO"
    cmp -s "$SRCINFO" "$tmp/previous.SRCINFO"
}
for previous in '' $'pkgver = 1\npkgrel = 3\n'; do
    printf '%s' "$previous" >|"$SRCINFO"
    cp -- "$SRCINFO" "$tmp/previous.SRCINFO"
    : >|"$tmp/clone.calls"
    if ! mode_aur_deploy >|"$tmp/deploy.out" 2>&1 \
        || [[ "$(<"$tmp/clone.calls")" != 'deploy demopkg-git' ]] \
        || ! cmp -s "$SRCINFO" "$tmp/generated.SRCINFO"; then
        echo "Deploy did not publish the regenerated metadata over an incomplete .SRCINFO"
        cat "$tmp/deploy.out"
        exit 1
    fi
done
