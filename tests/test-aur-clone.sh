#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Clone is https and the push URL is ssh. Deploy keeps referenced install
# files, drops obsolete root hooks, and does not write backup-* directories.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-aur-clone.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'chmod -R u+w "$tmp" 2>/dev/null || true; rm -rf "$tmp"' EXIT

export LC_ALL=C
export HOME="$tmp/home"
export XDG_DATA_HOME="$tmp/xdg"
export XDG_CONFIG_HOME="$tmp/config"
export XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"
export AURGEN_ERROR_LOG="$tmp/err.log"
export color_enabled=0
export DEBUG_LEVEL=0
mkdir -p "$HOME" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
: >| "$GIT_CONFIG_GLOBAL"
: >| "$AURGEN_ERROR_LOG"

saved_path="$PATH"
real_git="$(command -v git)"
bare="$tmp/bare.git"
"$real_git" init -q --bare "$bare"

export REAL_GIT="$real_git"
export AUR_BARE="$bare"
export GIT_CLONE_LOG="$tmp/clone-url"
: >| "$GIT_CLONE_LOG"
stub="$tmp/bin"
mkdir -p "$stub"
# An aur.archlinux.org clone stays on the local bare repo. The URL git was
# given is recorded and becomes origin, so get-url can be checked offline.
cat > "$stub/git" << 'EOF'
#!/bin/bash
if [[ "${1:-}" == clone && $# -ge 3 ]]; then
    args=("${@:2}")
    dest="${args[-1]}"
    url="${args[-2]}"
    opts=("${args[@]:0:${#args[@]}-2}")
    case "$url" in
        *aur.archlinux.org/*.git)
            printf '%s\n' "$url" >| "$GIT_CLONE_LOG"
            if [[ "${FAIL_AUR_CLONE:-0}" == 1 ]]; then
                mkdir -p "$dest/.git"
                printf 'partial\n' >| "$dest/partial.txt"
                exit 1
            fi
            "$REAL_GIT" clone "${opts[@]}" "$AUR_BARE" "$dest"
            status=$?
            if [[ "$status" -ne 0 ]]; then
                exit "$status"
            fi
            "$REAL_GIT" -C "$dest" remote set-url origin "$url"
            exit $?
            ;;
    esac
fi
exec "$REAL_GIT" "$@"
EOF
chmod +x "$stub/git"

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/config.sh
source "$ROOT/lib/config.sh"
# shellcheck source=../lib/aur-integration.sh
source "$ROOT/lib/aur-integration.sh"

export PATH="$stub:$saved_path"
export AUR_REPO_DIR="$tmp/aur"
if ! GIT_DIR="$bare" init_aur_repo demopkg >|"$tmp/init.out" 2>|"$tmp/init.err"; then
    echo "init_aur_repo failed"
    cat "$tmp/init.err"
    exit 1
fi
repo="$AUR_REPO_DIR/demopkg"
if ! origin=$(git -C "$repo" remote get-url origin); then
    echo "origin get-url failed"
    exit 1
fi
if ! push_url=$(git -C "$repo" remote get-url --push origin); then
    echo "push get-url failed"
    exit 1
fi
if [[ "$origin" != "https://aur.archlinux.org/demopkg.git" ]]; then
    echo "origin URL is not https: [$origin]"
    exit 1
fi
if [[ "$(cat "$GIT_CLONE_LOG")" != "https://aur.archlinux.org/demopkg.git" ]]; then
    echo "clone URL is not https: [$(cat "$GIT_CLONE_LOG")]"
    exit 1
fi
if [[ "$push_url" != "ssh://aur@aur.archlinux.org/demopkg.git" ]]; then
    echo "push URL is not ssh: [$push_url]"
    exit 1
fi

# clone.defaultRemoteName in the user's Git config does not rename the clone's origin.
(
    printf '[clone]\n\tdefaultRemoteName = upstream\n' >| "$tmp/gitconfig-remote" || exit 1
    export GIT_CONFIG_GLOBAL="$tmp/gitconfig-remote" AUR_REPO_DIR="$tmp/aur-remote"
    mkdir -p -- "$AUR_REPO_DIR" || exit 1
    "$real_git" clone -q "$bare" "$tmp/remote-plain" 2>/dev/null || exit 1
    if [[ "$("$real_git" -C "$tmp/remote-plain" remote)" != upstream ]]; then
        echo "clone.defaultRemoteName did not rename the remote of an untouched clone"
        exit 1
    fi
    if ! init_aur_repo demopkg >|"$tmp/remote-init.out" 2>&1; then
        echo "init_aur_repo failed under clone.defaultRemoteName"
        cat "$tmp/remote-init.out"
        exit 1
    fi
    clone="$AUR_REPO_DIR/demopkg"
    if [[ "$("$real_git" -C "$clone" remote)" != origin ||
        "$("$real_git" -C "$clone" remote get-url origin)" != "https://aur.archlinux.org/demopkg.git" ||
        "$("$real_git" -C "$clone" remote get-url --push origin)" != "ssh://aur@aur.archlinux.org/demopkg.git" ]]; then
        echo "clone.defaultRemoteName left the clone without origin's fetch and push URL"
        "$real_git" -C "$clone" config --list --local
        exit 1
    fi
) || exit 1

# Stub ssh before the first mode_aur_init call so its AUR probe stays offline.
cat > "$stub/ssh" << 'EOF'
#!/bin/bash
[[ -n "${SSH_STUB_LOG:-}" ]] && printf '%s\n' "$*" >> "$SSH_STUB_LOG"
printf '%s\n' 'AUR help'
exit 0
EOF
chmod +x "$stub/ssh"

# Under init.defaultBranch=main, a clone of an empty AUR repository is put on
# master, so its upstream resolves once the first commit reaches master.
(
    printf '[init]\n\tdefaultBranch = main\n[user]\n\tname = Test\n\temail = test@example.invalid\n' >| "$tmp/gitconfig-main" || exit 1
    # aur-init resolves the clone directory from the XDG data home.
    export GIT_CONFIG_GLOBAL="$tmp/gitconfig-main" XDG_DATA_HOME="$tmp/empty-xdg"
    export AUR_REPO_DIR="$XDG_DATA_HOME/aurgen/aur"
    mkdir -p -- "$AUR_REPO_DIR" || exit 1
    empty_main="$tmp/empty-main.git"
    "$real_git" init -q --bare "$empty_main" || exit 1
    "$real_git" clone -q "$empty_main" "$tmp/empty-main-plain" 2>/dev/null || exit 1
    if [[ "$("$real_git" -C "$tmp/empty-main-plain" symbolic-ref HEAD)" != refs/heads/main ]]; then
        echo "an untouched clone of the empty stand-in is not on main"
        exit 1
    fi
    if ! (
        # shellcheck source=../lib/modes/aur-init.sh
        source "$ROOT/lib/modes/aur-init.sh"
        SILVER="" RESET="" YELLOW="" LIB_INSTALL_DIR="$ROOT/lib" AUR_BARE="$empty_main" \
            SRCINFO="$tmp/absent.SRCINFO" PKGNAME=emptypkg dry_run=0 SSH_STUB_LOG="$tmp/empty-init.ssh" \
            mode_aur_init </dev/null
    ) >|"$tmp/empty-init.out" 2>&1; then
        echo "aur-init of an empty AUR repository failed"
        cat "$tmp/empty-init.out"
        exit 1
    fi
    # The AUR ssh probe must reach the stub, never the system ssh.
    if ! grep -Fq 'aur@aur.archlinux.org' "$tmp/empty-init.ssh" 2>/dev/null; then
        echo "aur-init of an empty AUR repository did not probe through the ssh stub"
        cat "$tmp/empty-init.out"
        exit 1
    fi
    empty_clone="$AUR_REPO_DIR/emptypkg"
    if [[ "$("$real_git" -C "$empty_clone" symbolic-ref HEAD)" != refs/heads/master ||
        "$("$real_git" -C "$empty_clone" config branch.master.merge)" != refs/heads/master ||
        "$("$real_git" -C "$empty_clone" config branch.master.remote)" != origin ]] ||
        "$real_git" -C "$empty_clone" config --get-regexp '^branch\.main\.' >/dev/null; then
        echo "aur-init left the empty clone off master or without master tracking"
        "$real_git" -C "$empty_clone" config --list --local
        exit 1
    fi
    if [[ "$("$real_git" -C "$empty_clone" remote get-url --push origin)" != "ssh://aur@aur.archlinux.org/emptypkg.git" ]]; then
        echo "aur-init of an empty AUR repository lost the ssh push URL"
        exit 1
    fi
    "$real_git" -C "$empty_clone" remote set-url origin "$empty_main" || exit 1
    "$real_git" -C "$empty_clone" remote set-url --push origin "$empty_main" || exit 1
    "$real_git" -C "$empty_clone" commit -q --allow-empty -m first || exit 1
    "$real_git" -C "$empty_clone" push -q origin "HEAD:refs/heads/master" 2>/dev/null || exit 1
    if [[ "$("$real_git" -C "$empty_clone" rev-parse --symbolic-full-name '@{u}' 2>/dev/null)" != refs/remotes/origin/master ]]; then
        echo "the upstream of an initialized empty clone does not resolve to origin/master after the first push"
        exit 1
    fi

    # A non-empty AUR repository keeps the branch its remote HEAD names.
    nonempty="$tmp/nonempty-main.git"
    "$real_git" init -q --bare "$nonempty" || exit 1
    "$real_git" -C "$empty_clone" push -q "$nonempty" "HEAD:refs/heads/main" 2>/dev/null || exit 1
    AUR_BARE="$nonempty" init_aur_repo nonemptypkg >|"$tmp/nonempty-init.out" 2>&1 || {
        echo "init_aur_repo of a non-empty AUR repository failed"
        cat "$tmp/nonempty-init.out"
        exit 1
    }
    if [[ "$("$real_git" -C "$AUR_REPO_DIR/nonemptypkg" symbolic-ref HEAD)" != refs/heads/main ||
        "$("$real_git" -C "$AUR_REPO_DIR/nonemptypkg" config branch.main.merge)" != refs/heads/main ]]; then
        echo "init_aur_repo moved a non-empty clone off the branch its remote HEAD names"
        exit 1
    fi

    # A clone initialized before the fix tracks origin/main; the rollback refusal names the recovery.
    old_bare="$tmp/empty-old.git"
    "$real_git" init -q --bare "$old_bare" || exit 1
    "$real_git" clone -q "$old_bare" "$AUR_REPO_DIR/oldpkg" 2>/dev/null || exit 1
    "$real_git" -C "$AUR_REPO_DIR/oldpkg" commit -q --allow-empty -m first || exit 1
    "$real_git" -C "$AUR_REPO_DIR/oldpkg" push -q origin "HEAD:refs/heads/master" 2>/dev/null || exit 1
    recovery="git -C $(printf '%q' "$AUR_REPO_DIR/oldpkg") branch --set-upstream-to=origin/master"
    if dry_run=1 rollback_aur_repo oldpkg >|"$tmp/old-rb.out" 2>|"$tmp/old-rb.err" ||
        ! grep -Fq 'No valid upstream tracking branch (@{u})' "$tmp/old-rb.err" ||
        ! grep -Fq "$recovery" "$tmp/old-rb.err"; then
        echo "rollback refusal for a clone tracking origin/main did not name the upstream recovery"
        cat "$tmp/old-rb.out" "$tmp/old-rb.err"
        exit 1
    fi
    "$real_git" -C "$AUR_REPO_DIR/oldpkg" branch -q --set-upstream-to=origin/master || exit 1
    if [[ "$("$real_git" -C "$AUR_REPO_DIR/oldpkg" rev-parse --symbolic-full-name '@{u}' 2>/dev/null)" != refs/remotes/origin/master ]]; then
        echo "the printed recovery did not restore the upstream of an older clone"
        exit 1
    fi

    # Under a clone directory with a space, the printed recovery still runs as pasted.
    spaced_dir="$tmp/aur clones"
    mkdir -p -- "$spaced_dir" || exit 1
    "$real_git" clone -q -b master "$old_bare" "$spaced_dir/oldpkg" 2>/dev/null || exit 1
    "$real_git" -C "$spaced_dir/oldpkg" branch -q --unset-upstream || exit 1
    if AUR_REPO_DIR="$spaced_dir" dry_run=1 rollback_aur_repo oldpkg >|"$tmp/spaced-rb.out" 2>|"$tmp/spaced-rb.err"; then
        echo "rollback without an upstream under a spaced clone directory was not refused"
        exit 1
    fi
    spaced_recovery=$(sed -n 's/.*set the upstream with: //p' "$tmp/spaced-rb.err")
    if [[ "$spaced_recovery" != "git -C $(printf '%q' "$spaced_dir/oldpkg") branch --set-upstream-to=origin/master" ]] ||
        ! bash -c "$spaced_recovery" >|"$tmp/spaced-fix.out" 2>&1 ||
        [[ "$("$real_git" -C "$spaced_dir/oldpkg" rev-parse --symbolic-full-name '@{u}' 2>/dev/null)" != refs/remotes/origin/master ]]; then
        echo "the printed recovery under a spaced clone directory did not run as pasted"
        cat "$tmp/spaced-rb.err" "$tmp/spaced-fix.out"
        exit 1
    fi
) || exit 1

# Under a shared parent and umask, an initialized checkout grants the same
# group access as a direct clone while keeping its temporary parent private.
(
    for spec in "2775:0002:0070" "0755:0022:0050"; do
        IFS=: read -r parent_mode clone_umask min_group_bits <<< "$spec"
        shared_parent="$tmp/shared-${parent_mode}-${clone_umask}"
        mkdir -- "$shared_parent" || exit 1
        chmod "$parent_mode" -- "$shared_parent" || exit 1
        (
            umask "$clone_umask"
            "$real_git" clone -q "$bare" "$shared_parent/direct" 2>|"$tmp/direct.err" || exit 1
            direct_mode=$(stat -c '%a' -- "$shared_parent/direct") || exit 1
            direct_git_mode=$(stat -c '%a' -- "$shared_parent/direct/.git") || exit 1
            AUR_REPO_DIR="$shared_parent" init_aur_repo sharedpkg >|"$tmp/shared.out" 2>|"$tmp/shared.err" || {
                echo "shared-parent init_aur_repo failed ($spec)"
                cat "$tmp/shared.err"
                exit 1
            }
            init_mode=$(stat -c '%a' -- "$shared_parent/sharedpkg") || exit 1
            init_git_mode=$(stat -c '%a' -- "$shared_parent/sharedpkg/.git") || exit 1
            if [[ "$init_mode" != "$direct_mode" || "$init_git_mode" != "$direct_git_mode" ]]; then
                echo "initialized checkout permissions ($init_mode / .git $init_git_mode) did not match direct clone ($direct_mode / .git $direct_git_mode) for $spec"
                exit 1
            fi
            if (( (8#$init_mode & 0070) != 8#$min_group_bits )); then
                echo "initialized checkout did not preserve group access for $spec ($init_mode)"
                exit 1
            fi
            if [[ -n "$(find "$shared_parent" -maxdepth 1 -name '.aur-clone.*' -print)" ]]; then
                echo "successful init left temporary staging parent behind for $spec"
                exit 1
            fi
            AUR_REPO_DIR="$shared_parent" init_aur_repo sharedpkg replace >|"$tmp/shared-reinit.out" 2>|"$tmp/shared-reinit.err" || {
                echo "shared-parent replacement init_aur_repo failed ($spec)"
                cat "$tmp/shared-reinit.err"
                exit 1
            }
            reinit_mode=$(stat -c '%a' -- "$shared_parent/sharedpkg") || exit 1
            if [[ "$reinit_mode" != "$direct_mode" ]]; then
                echo "reinitialized checkout permissions ($reinit_mode) did not match direct clone ($direct_mode) for $spec"
                exit 1
            fi
            if [[ -n "$(find "$shared_parent" -maxdepth 1 \( -name '.aur-clone.*' -o -name '.aur-init-backup.*' \) -print)" ]]; then
                echo "successful reinit left temporary staging or backup directory behind for $spec"
                exit 1
            fi
        ) || exit 1
    done
) || exit 1

export PATH="$saved_path"
export PROJECT_ROOT="$tmp/project"
export AUR_DIR="$PROJECT_ROOT/aur"
mkdir -p "$AUR_DIR"
cat > "$AUR_DIR/aurgen.install.yaml" << EOF
aur_integration:
  aur_repo_dir: $tmp/clones
  auto_push: false
  commit_message: Update to version {version}
  git_user_name: AURGen Test
  git_user_email: test@example.com
  backup_existing: true
  validate_before_push: false
EOF
load_aur_integration_config
if [[ "$AUR_REPO_DIR" != "$tmp/clones" || "$AUR_AUTO_PUSH" != "false" ]]; then
    echo "backup_existing config did not keep loading"
    exit 1
fi

export PKGBUILD="$PROJECT_ROOT/PKGBUILD"
export SRCINFO="$PROJECT_ROOT/.SRCINFO"
base_fields=$'pkgbase = demopkg\n\tpkgver = 1.2.3\n\tpkgrel = 1'

prepare_clone() {
    local dest="$1" name
    shift
    mkdir -p "$dest/nested"
    git init -q -b master "$dest"
    git -C "$dest" config user.email "test@example.com"
    git -C "$dest" config user.name "AURGen Test"
    git -C "$dest" config commit.gpgsign false
    printf 'kept\n' >| "$dest/nested/kept.install"
    for name in "$@"; do
        printf 'hook\n' >| "$dest/$name"
    done
    git -C "$dest" add -- nested/kept.install "$@"
    git -C "$dest" commit -q -m init
}

clone="$AUR_REPO_DIR/demopkg"
old_hook='old "hook".install'
prepare_clone "$clone" "$old_hook"
printf 'new scriptlet\n' >| "$PROJECT_ROOT/new.install"
printf "pkgname=demopkg\npkgver=1.2.3\npkgrel=1\ninstall='new.install'\n" >| "$PKGBUILD"
# A direct deploy can receive just the pkgbase section alongside the recipe.
printf '%s\n' "$base_fields" >| "$SRCINFO"
if ! dry_run=1 deploy_to_aur demopkg >|"$tmp/deploy.out" 2>&1 \
    || ! grep -Fxq 'new file: new.install' "$tmp/deploy.out"; then
    echo "preview with a pkgbase fragment missed the recipe's install file"
    cat "$tmp/deploy.out"
    exit 1
fi
printf '%s\n' $'\tinstall = new.install' '' 'pkgname = demopkg' >> "$SRCINFO"

# Without a clone the preview is a first deploy. An existing path that is not a readable
# clone must not pass as one with nothing tracked.
if ! AUR_REPO_DIR="$tmp/no-clones" dry_run=1 deploy_to_aur demopkg >|"$tmp/first.out" 2>&1 \
    || ! grep -Fxq 'new file: new.install' "$tmp/first.out"; then
    echo "preview without a clone did not show a first deploy"
    cat "$tmp/first.out"
    exit 1
fi
mkdir -p "$tmp/corrupt-clones/demopkg"
printf 'gitdir: %s\n' "$tmp/corrupt-clones/missing.git" >| "$tmp/corrupt-clones/demopkg/.git"
if AUR_REPO_DIR="$tmp/corrupt-clones" dry_run=1 deploy_to_aur demopkg >|"$tmp/corrupt.out" 2>&1 \
    || ! grep -Fq "Cannot list tracked install files: $tmp/corrupt-clones/demopkg exists" "$tmp/corrupt.out"; then
    echo "preview of an uninspectable clone did not fail with the stale-file error"
    cat "$tmp/corrupt.out"
    exit 1
fi
# Both listings name aur-init with the -c config: a bare aur-init would act on the default
# config's clone directory. Without a config the hint stays bare.
hint_cfg="$tmp/hint cfg/aurgen.install.yaml"
hint_next="aurgen -c $(printf '%q' "$hint_cfg")"
corrupt="$tmp/corrupt-clones/demopkg"
# Usage: corrupt_hint <name> <expected text> [VAR=value...] <function> [args...]
# The function runs in a subshell with the variables exported; it must fail and print the text.
corrupt_hint() {
    local name="$1" expected="$2"
    shift 2
    if (
        while [[ "$1" == *=* ]]; do
            export "${1?}"
            shift
        done
        "$@"
    ) >|"$tmp/$name.out" 2>|"$tmp/$name.err" || ! grep -Fq -- "$expected" "$tmp/$name.err"; then
        echo "$name: an uninspectable clone did not fail with: $expected"
        cat "$tmp/$name.out" "$tmp/$name.err"
        exit 1
    fi
}
stale_msg="Cannot list tracked install files: $corrupt exists but is not a readable AUR clone root. Move it aside or run"
corrupt_hint stale-bare "$stale_msg aurgen aur-init." aur_stale_install_files "$corrupt" new.install "$SRCINFO"
corrupt_hint stale-cfg "$stale_msg $hint_next aur-init." \
    AURGEN_CONFIG_FILE="$hint_cfg" aur_stale_install_files "$corrupt" new.install "$SRCINFO"
prune_msg="Cannot list tracked files: $corrupt exists but is not a readable AUR clone root. Move it aside or run"
corrupt_hint prune-bare "$prune_msg aurgen aur-init." AUR_PRUNE_EXTRA_FILES=true aur_pruned_extra_files "$corrupt" "$SRCINFO"
corrupt_hint prune-cfg "$prune_msg $hint_next aur-init." \
    AUR_PRUNE_EXTRA_FILES=true AURGEN_CONFIG_FILE="$hint_cfg" aur_pruned_extra_files "$corrupt" "$SRCINFO"
rm -rf -- "$tmp/corrupt-clones"

# A deploy launched by a source hook must fetch, commit and push from the AUR clone.
source_repo="$tmp/source"
prepare_clone "$source_repo" source.install
deploy_remote="$tmp/deploy.git"
git clone -q --bare "$clone" "$deploy_remote"
# Pushes go only to the AUR: its SSH URL is served from the local bare repository.
cat > "$stub/aur-ssh" << 'EOF'
#!/bin/bash
cmd="${*: -1}"
case "$cmd" in
    "git-receive-pack '/demopkg.git'"|"git-upload-pack '/demopkg.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
esac
exit 1
EOF
chmod +x "$stub/aur-ssh"
unset GIT_SSH_COMMAND
export GIT_SSH="$stub/aur-ssh" GIT_SSH_VARIANT=simple GIT_ALLOW_PROTOCOL=file:ssh AUR_FAKE_REMOTE="$deploy_remote"
git -C "$clone" remote add origin "ssh://aur@aur.archlinux.org/demopkg.git"
if ! (
    cd "$source_repo" || exit 1
    export GIT_DIR="$source_repo/.git" GIT_WORK_TREE="$source_repo" GIT_INDEX_FILE="$source_repo/.git/index"
    export GIT_COMMON_DIR="$GIT_DIR" GIT_OBJECT_DIRECTORY="$GIT_DIR/objects"
    export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.pushurl GIT_CONFIG_VALUE_0="$source_repo"
    AUR_AUTO_PUSH=true deploy_to_aur demopkg || exit 1
    [[ "$AUR_PUSH_SUCCEEDED" == true && "${GIT_DIR:-}" == "$source_repo/.git" ]]
) >|"$tmp/deploy.out" 2>|"$tmp/deploy.err"; then
    echo "deploy from the source hook failed"
    cat "$tmp/deploy.err"
    exit 1
fi
if [[ "$(git -C "$deploy_remote" rev-parse refs/heads/master)" != "$(git -C "$clone" rev-parse HEAD)" ]]; then
    echo "deploy did not push the AUR clone's commit"
    exit 1
fi
if git -C "$clone" cat-file -e "HEAD:$old_hook" 2>/dev/null; then
    echo "$old_hook still in HEAD"
    exit 1
fi
if ! git -C "$clone" cat-file -e HEAD:new.install 2>/dev/null; then
    echo "new.install missing from HEAD"
    exit 1
fi
if ! git -C "$clone" cat-file -e HEAD:nested/kept.install 2>/dev/null; then
    echo "nested install file was removed"
    exit 1
fi
if [[ -n "$(find "$clone" -name 'backup-*' -print)" ]]; then
    echo "deploy wrote a backup directory"
    find "$clone" -name 'backup-*' -print
    exit 1
fi

# A version-only fragment leaves the recipe's tracked hook active.
printf 'pkgver = 1.2.3\npkgrel = 1\n' >| "$SRCINFO"
printf 'updated scriptlet\n' >| "$PROJECT_ROOT/new.install"
if ! deploy_to_aur demopkg >|"$tmp/deploy.out" 2>&1 \
    || ! git -C "$clone" show HEAD:new.install | cmp -s "$PROJECT_ROOT/new.install" -; then
    echo "Deploy with version-only metadata did not commit the active install file"
    cat "$tmp/deploy.out"
    exit 1
fi

# The package drops install= but still uses the former hook as a local source.
printf 'pkgname=demopkg\npkgver=1.2.3\npkgrel=1\nsource=(new.install)\n' >| "$PKGBUILD"
source_srcinfo="$tmp/source.SRCINFO"
printf '%s\n' "$base_fields" $'\tsource = new.install' $'\tsha256sums = SKIP' >| "$source_srcinfo"
if dry_run=1 AUR_PREVIEW_SRCINFO="$source_srcinfo" deploy_to_aur demopkg >|"$tmp/source.out" 2>&1 \
    || ! grep -Fq '.SRCINFO names new.install, but declares no pkgname' "$tmp/source.out"; then
    echo "preview accepted incomplete package metadata or failed without identifying it"
    cat "$tmp/source.out"
    exit 1
fi
printf 'pkgname = demopkg\n' >> "$source_srcinfo"
if ! SRCINFO="$source_srcinfo" deploy_to_aur demopkg >|"$tmp/source.out" 2>&1 \
    || ! git -C "$clone" cat-file -e HEAD:new.install; then
    echo "deploy failed to retain the former hook as a local source"
    cat "$tmp/source.out"
    exit 1
fi

# makepkg omits an install assignment that the recipe subsequently clears.
printf 'pkgname=demopkg\npkgver=1.2.3\npkgrel=1\ninstall=new.install\nunset install\n' >| "$PKGBUILD"
printf '%s\n' "$base_fields" '' 'pkgname = demopkg' >| "$SRCINFO"
if ! deploy_to_aur demopkg >|"$tmp/drop.out" 2>|"$tmp/drop.err"; then
    echo "deploy without install= failed"
    cat "$tmp/drop.err"
    exit 1
fi
if git -C "$clone" cat-file -e HEAD:new.install 2>/dev/null; then
    echo "tracked install file remained after install= was removed"
    exit 1
fi
if ! git -C "$clone" cat-file -e HEAD:nested/kept.install 2>/dev/null; then
    echo "nested install file was removed when install= was dropped"
    exit 1
fi

dry="$AUR_REPO_DIR/drypkg"
dry_main="$AUR_REPO_DIR/drypkg-main"
referenced=(split.install 'common "hook".install' arch.install)
prepare_clone "$dry_main" old.install "${referenced[@]}"
git -C "$dry_main" worktree add -q --track -b drypkg "$dry" master
if ! (
    aur_web_version() { :; }
    AUR_REPO_DIR="$AUR_REPO_DIR/." PKGBUILD="" SRCINFO="" get_aur_status drypkg
) >|"$tmp/worktree-status.out" 2>&1; then
    echo "status failed on a clean linked worktree"
    cat "$tmp/worktree-status.out"
    exit 1
fi

cat >| "$PKGBUILD" << 'EOF'
pkgbase=drypkg
pkgname=(drypkg drypkg-tools drypkg-docs)
pkgver=1.2.3
pkgrel=1
install="${pkgbase}.install"
source=('common "hook".install' 'old.install::https://example.invalid/hook')
source_x86_64=('payload::./arch.install')
package_drypkg() { :; }
package_drypkg-tools() {
    install=split.install
}
package_drypkg-docs() {
    install=split.install
}
EOF
split_srcinfo="$tmp/split.SRCINFO"
cat > "$split_srcinfo" << 'EOF'
pkgbase = drypkg
	pkgver = 1.2.3
	pkgrel = 1
	install = drypkg.install
	source = common "hook".install
	source = old.install::https://example.invalid/hook
	source_x86_64 = payload::./arch.install
	sha256sums = SKIP
	sha256sums = abc
	sha256sums_x86_64 = SKIP

pkgname = drypkg
pkgname = drypkg-tools
	install = split.install

pkgname = drypkg-docs
	install = split.install
EOF
printf 'post_install() { echo base; }\n' > "$PROJECT_ROOT/drypkg.install"
before="$(git -C "$dry" rev-parse HEAD)"
before_status="$(git -C "$dry" status --porcelain)"
for preview in 1 0; do
    if dry_run="$preview" deploy_to_aur drypkg "$split_srcinfo" >|"$tmp/deploy.out" 2>|"$tmp/deploy.err" \
        || ! grep -Fq "install file not found: $AUR_DIR/split.install" "$tmp/deploy.err"; then
        echo "deploy accepted a missing split scriptlet or failed to name it (dry_run=$preview)"
        cat "$tmp/deploy.err"
        exit 1
    fi
done
printf 'post_install() { echo split; }\n' > "$AUR_DIR/split.install"
mkdir "$tmp/project-other"
outside_hook="$tmp/project-other/scriptlet"
printf 'external hook contents\n' > "$outside_hook"
hooks=("$PROJECT_ROOT/drypkg.install" "$AUR_DIR/split.install")
for hook in "${hooks[@]}"; do
    saved_hook="$PROJECT_ROOT/${hook##*/}.source"
    mv -- "$hook" "$saved_hook"
    ln -s -- "$outside_hook" "$hook"
    for preview in 1 0; do
        if dry_run="$preview" deploy_to_aur drypkg "$split_srcinfo" >|"$tmp/deploy.out" 2>&1 \
            || ! grep -Fq -- "$hook" "$tmp/deploy.out" || grep -Fq 'external hook contents' "$tmp/deploy.out"; then
            echo "deploy did not safely reject $hook (dry_run=$preview)"
            exit 1
        fi
    done
    # The same hook may link to a regular file elsewhere in the project.
    ln -sfn -- "$saved_hook" "$hook"
done

# makepkg looks a local source up by its download alias. The old fixture expected
# payload::./arch.install to be satisfied by arch.install, but makepkg needs a file named payload.
for preview in 1 0; do
    if dry_run="$preview" deploy_to_aur drypkg "$split_srcinfo" >|"$tmp/deploy.out" 2>&1 \
        || ! grep -Fq '.SRCINFO names payload, a local file' "$tmp/deploy.out"; then
        echo "deploy accepted a source alias missing from the clone (dry_run=$preview)"
        cat "$tmp/deploy.out"
        exit 1
    fi
done
sed -i 's|payload::\./arch\.install|arch.install::./arch.install|' "$PKGBUILD" "$split_srcinfo" || exit 1

deploy_from_output() {
    OUT_DIR="$1" PKGBUILD="$1/PKGBUILD" deploy_to_aur drypkg "$split_srcinfo" >|"$tmp/deploy.out" 2>&1
}

# A library caller can generate the hook beside its recipe in a separate OUT_DIR.
preview_dir="${outside_hook%/*}"
cp -- "$PKGBUILD" "$preview_dir/PKGBUILD"
printf 'generated output hook\n' > "$preview_dir/drypkg.install"
if ! dry_run=1 deploy_from_output "$preview_dir" || ! grep -Fxq '+generated output hook' "$tmp/deploy.out"; then
    echo "preview missed the generated hook in OUT_DIR"
    exit 1
fi
if dry_run=0 deploy_from_output "$preview_dir" || ! grep -Fq -- "$preview_dir/drypkg.install" "$tmp/deploy.out"; then
    echo "deploy did not reject the out-of-project hook before staging"
    exit 1
fi
ln -sf -- "$outside_hook" "$preview_dir/drypkg.install"
if dry_run=1 deploy_from_output "$preview_dir" || ! grep -Fq -- "$preview_dir/drypkg.install" "$tmp/deploy.out" \
    || grep -Fq 'external hook contents' "$tmp/deploy.out"; then
    echo "preview followed a hook link to another file in the separate OUT_DIR"
    exit 1
fi

# A dry-run recipe can already have a regular copy of the hand-written hook.
preview_dir="$AUR_DIR/dry-run"
mkdir "$preview_dir"
cp -- "$PKGBUILD" "$preview_dir/PKGBUILD"
printf 'external hook contents\n' > "$preview_dir/drypkg.install"
ln -s -- "$outside_hook" "$AUR_DIR/drypkg.install"
if dry_run=1 deploy_from_output "$preview_dir" \
    || ! grep -Fq -- "$AUR_DIR/drypkg.install" "$tmp/deploy.out" || grep -Fq 'external hook contents' "$tmp/deploy.out"; then
    echo "preview accepted a copy of an external hand-written hook"
    exit 1
fi
rm -- "$AUR_DIR/drypkg.install"

for name in PKGBUILD .SRCINFO drypkg.install; do
    ln -s -- "$outside_hook" "$dry/$name"
    if dry_run=1 deploy_to_aur drypkg "$split_srcinfo" >|"$tmp/dry.out" 2>&1 \
        || ! grep -Fq -- "$dry/$name" "$tmp/dry.out" || grep -Fq 'external hook contents' "$tmp/dry.out"; then
        echo "preview did not safely reject the clone symlink $name"
        exit 1
    fi
    rm -- "$dry/$name"
done

if ! dry_run=1 AUR_PREVIEW_SRCINFO="$split_srcinfo" deploy_to_aur drypkg >|"$tmp/dry.out" 2>|"$tmp/dry.err"; then
    echo "dry-run deploy failed"
    cat "$tmp/dry.err"
    exit 1
fi
if [[ "$(grep '^deleted file: ' "$tmp/dry.out")" != 'deleted file: old.install' ]]; then
    echo "dry-run should list only old.install for deletion"
    cat "$tmp/dry.out"
    exit 1
fi
for hook in "${hooks[@]}"; do
    if [[ "$(grep -Fxc "+$(<"$hook")" "$tmp/dry.out")" != 1 ]]; then
        echo "dry-run did not preview $hook exactly once"
        cat "$tmp/dry.out"
        exit 1
    fi
done
after="$(git -C "$dry" rev-parse HEAD)"
after_status="$(git -C "$dry" status --porcelain)"
if [[ "$before" != "$after" || "$before_status" != "$after_status" || ! -f "$dry/old.install" ]]; then
    echo "rejected deploy or preview changed the clone"
    exit 1
fi
if ! SRCINFO="$split_srcinfo" deploy_to_aur drypkg >|"$tmp/deploy.out" 2>|"$tmp/deploy.err"; then
    echo "split-package deploy failed"
    cat "$tmp/deploy.err"
    exit 1
fi
for hook in "${hooks[@]}"; do
    if ! git -C "$dry" show "HEAD:${hook##*/}" | cmp -s - "$hook"; then
        echo "split-package deploy did not commit the contents of $hook"
        exit 1
    fi
done
for name in "${referenced[@]}"; do
    if ! git -C "$dry" cat-file -e "HEAD:$name"; then
        echo "split-package deploy removed $name"
        exit 1
    fi
done
if git -C "$dry" cat-file -e HEAD:old.install 2>/dev/null; then
    echo "split-package deploy kept old.install"
    exit 1
fi

if ! GIT_DIR="$clone/.git" GIT_WORK_TREE="$clone" dry_run=1 rollback_aur_repo drypkg >|"$tmp/rollback.out" 2>&1 \
    || ! grep -Fq 'Would reset 1 unpushed commit(s) to master' "$tmp/rollback.out"; then
    echo "rollback missed the linked worktree's unpushed commit"
    cat "$tmp/rollback.out"
    exit 1
fi

# Rollback preview must not create clone locks under a read-only parent,
# must honor an existing (and held) lock read-only, must keep upstream checks,
# and real rollback must still require its writable clone lock.
(
    ro_parent="$tmp/ro-clones"
    ro_upstream="$tmp/ro-upstream.git"
    ro_clone="$ro_parent/ro-rollback"
    ro_no_up="$ro_parent/no-upstream"
    mkdir -p "$ro_parent" || exit 1
    "$real_git" init -q --bare -b master "$ro_upstream" || exit 1
    "$real_git" clone -q "$ro_upstream" "$ro_clone" 2>/dev/null || exit 1
    "$real_git" -C "$ro_clone" config user.email "test@example.com"
    "$real_git" -C "$ro_clone" config user.name "AURGen Test"
    "$real_git" -C "$ro_clone" config commit.gpgsign false
    printf 'pkgname=ro-rollback\n' >| "$ro_clone/PKGBUILD"
    "$real_git" -C "$ro_clone" add PKGBUILD || exit 1
    "$real_git" -C "$ro_clone" commit -q -m init || exit 1
    "$real_git" -C "$ro_clone" push -q -u origin master || exit 1
    published_head=$("$real_git" -C "$ro_clone" rev-parse HEAD) || exit 1
    printf '# local unpushed\n' >> "$ro_clone/PKGBUILD"
    "$real_git" -C "$ro_clone" add PKGBUILD || exit 1
    "$real_git" -C "$ro_clone" commit -q -m pending || exit 1
    touch -d '2001-01-01 UTC' "$ro_clone/PKGBUILD" || exit 1
    pending_head=$("$real_git" -C "$ro_clone" rev-parse HEAD) || exit 1
    pending_index=$(sha256sum "$ro_clone/.git/index") || exit 1

    # Clone without an upstream tracking branch to verify upstream checks remain enforced.
    "$real_git" init -q -b master "$ro_no_up" || exit 1
    "$real_git" -C "$ro_no_up" config user.email "test@example.com"
    "$real_git" -C "$ro_no_up" config user.name "AURGen Test"
    "$real_git" -C "$ro_no_up" config commit.gpgsign false
    printf 'pkgname=no-upstream\n' >| "$ro_no_up/PKGBUILD"
    "$real_git" -C "$ro_no_up" add PKGBUILD || exit 1
    "$real_git" -C "$ro_no_up" commit -q -m init || exit 1

    before_entries=$(ls -A "$ro_parent") || exit 1
    chmod 0555 "$ro_parent" || exit 1

    if ! AUR_REPO_DIR="$ro_parent" dry_run=1 rollback_aur_repo ro-rollback >|"$tmp/ro-rb-dry.out" 2>|"$tmp/ro-rb-dry.err"; then
        echo "rollback preview failed under a read-only clone parent without a lock"
        cat "$tmp/ro-rb-dry.out" "$tmp/ro-rb-dry.err"
        exit 1
    fi
    if ! grep -Fq 'Would reset 1 unpushed commit(s) to origin/master' "$tmp/ro-rb-dry.out"; then
        echo "rollback preview under read-only parent did not report the pending reset"
        cat "$tmp/ro-rb-dry.out"
        exit 1
    fi
    if [[ "$(ls -A "$ro_parent")" != "$before_entries" || -e "$ro_parent/.aurgen-locks" ]]; then
        echo "rollback preview created files in the clone parent"
        ls -la "$ro_parent"
        exit 1
    fi
    if [[ "$("$real_git" -C "$ro_clone" rev-parse HEAD)" != "$pending_head" || "$(sha256sum "$ro_clone/.git/index")" != "$pending_index" ]]; then
        echo "rollback preview changed HEAD or .git/index"
        exit 1
    fi

    # Upstream tracking check still rejects a clone without @{u} during preview.
    if AUR_REPO_DIR="$ro_parent" dry_run=1 rollback_aur_repo no-upstream >|"$tmp/ro-noup.out" 2>|"$tmp/ro-noup.err" \
        || ! grep -Fq 'No valid upstream tracking branch (@{u})' "$tmp/ro-noup.err" \
        || [[ -e "$ro_parent/.aurgen-locks" ]]; then
        echo "rollback preview did not reject missing upstream or created a lock"
        cat "$tmp/ro-noup.out" "$tmp/ro-noup.err"
        exit 1
    fi

    # Real rollback still refuses when it cannot create its clone mutation lock.
    if AUR_REPO_DIR="$ro_parent" dry_run=0 rollback_aur_repo ro-rollback >|"$tmp/ro-rb-real.out" 2>|"$tmp/ro-rb-real.err" \
        || ! grep -Fq "Cannot create $ro_parent/.aurgen-locks" "$tmp/ro-rb-real.err" \
        || [[ "$("$real_git" -C "$ro_clone" rev-parse HEAD)" != "$pending_head" ]]; then
        echo "real rollback did not require a writable clone lock directory"
        cat "$tmp/ro-rb-real.out" "$tmp/ro-rb-real.err"
        exit 1
    fi

    # An existing read-only clone lock is honored by preview, blocks when held,
    # and still prevents real rollback from acquiring a writable lock.
    chmod 0755 "$ro_parent" || exit 1
    mkdir -p "$ro_parent/.aurgen-locks" || exit 1
    : >| "$ro_parent/.aurgen-locks/ro-rollback" || exit 1
    chmod 0444 "$ro_parent/.aurgen-locks/ro-rollback" || exit 1
    chmod 0555 "$ro_parent/.aurgen-locks" "$ro_parent" || exit 1
    (
        exec {held_ro_fd}<"$ro_parent/.aurgen-locks/ro-rollback" || exit 1
        flock -n "$held_ro_fd" || exit 1
        if AUR_REPO_DIR="$ro_parent" dry_run=1 rollback_aur_repo ro-rollback >|"$tmp/ro-held.out" 2>|"$tmp/ro-held.err" \
            || ! grep -Fq 'locked by another operation' "$tmp/ro-held.err"; then
            echo "held clone lock did not block rollback preview"
            cat "$tmp/ro-held.out" "$tmp/ro-held.err"
            exit 1
        fi
    ) || exit 1
    if ! AUR_REPO_DIR="$ro_parent" dry_run=1 rollback_aur_repo ro-rollback >|"$tmp/ro-free.out" 2>|"$tmp/ro-free.err" \
        || ! grep -Fq 'Would reset 1 unpushed commit(s) to origin/master' "$tmp/ro-free.out" \
        || [[ "$("$real_git" -C "$ro_clone" rev-parse HEAD)" != "$pending_head" ]]; then
        echo "rollback preview failed with an unlocked read-only clone lock"
        cat "$tmp/ro-free.out" "$tmp/ro-free.err"
        exit 1
    fi
    if AUR_REPO_DIR="$ro_parent" dry_run=0 rollback_aur_repo ro-rollback >|"$tmp/ro-real-ro.out" 2>|"$tmp/ro-real-ro.err" \
        || [[ "$("$real_git" -C "$ro_clone" rev-parse HEAD)" != "$pending_head" ]]; then
        echo "real rollback succeeded with a read-only clone lock file"
        cat "$tmp/ro-real-ro.out" "$tmp/ro-real-ro.err"
        exit 1
    fi

    # Once writable, real rollback acquires its mutation lock and resets HEAD.
    chmod 0755 "$ro_parent" "$ro_parent/.aurgen-locks" || exit 1
    chmod 0644 "$ro_parent/.aurgen-locks/ro-rollback" || exit 1
    if ! AUR_REPO_DIR="$ro_parent" dry_run=0 rollback_aur_repo ro-rollback >|"$tmp/ro-real-ok.out" 2>|"$tmp/ro-real-ok.err" \
        || [[ "$("$real_git" -C "$ro_clone" rev-parse HEAD)" != "$published_head" ]]; then
        echo "real rollback failed to reset HEAD with writable locks"
        cat "$tmp/ro-real-ok.out" "$tmp/ro-real-ok.err"
        exit 1
    fi
) || exit 1

# Atomic reinit backup/restore and non-git collision protection
export PATH="$stub:$saved_path"
export LIB_INSTALL_DIR="$ROOT/lib"
export SILVER="" RESET="" YELLOW="" PKGNAME="demopkg"

# Another package name must not grant access to a locked checkout.
ln -s -- drypkg "$AUR_REPO_DIR/clone-alias"
(
    exec {held_fd}<"$AUR_REPO_DIR/.aurgen-locks/drypkg" || exit 1
    flock -n "$held_fd" || exit 1
    git() { printf '%s\n' "$*" >> "$tmp/alias.git"; return 1; }
    for preview in 0 1; do
        for operation in deploy_to_aur push_to_aur rollback_aur_repo; do
            if dry_run="$preview" "$operation" clone-alias >|"$tmp/alias.out" 2>&1 ||
                [[ -s "$tmp/alias.git" ]] || ! grep -Fq 'symlink' "$tmp/alias.out"; then
                echo "$operation did not refuse the symlink before using Git (dry_run=$preview)"
                cat "$tmp/alias.out"
                exit 1
            fi
        done
    done
) || exit 1

# A confirmed initialization can replace the link without disturbing its target.
if ! (
    # shellcheck source=../lib/modes/aur-init.sh
    source "$ROOT/lib/modes/aur-init.sh"
    have_tty() { return 0; }
    SRCINFO="$tmp/absent.SRCINFO" PKGNAME=clone-alias dry_run=0 mode_aur_init <<< "y"
) >|"$tmp/alias-init.out" 2>&1 || [[ -L "$AUR_REPO_DIR/clone-alias" || ! -d "$AUR_REPO_DIR/clone-alias/.git" || ! -f "$dry/.git" ]]; then
    echo "aur-init did not replace the symlink with an independent clone"
    cat "$tmp/alias-init.out"
    exit 1
fi

if ! (
    # shellcheck source=../lib/modes/aur-init.sh
    source "$ROOT/lib/modes/aur-init.sh"
    SRCINFO="$split_srcinfo" dry_run=0 mode_aur_init </dev/null
) >|"$tmp/worktree-init.out" 2>&1 || ! grep -Fq 'Skipping initialization - repository already exists' "$tmp/worktree-init.out"; then
    echo "aur-init did not recognize the existing linked worktree"
    cat "$tmp/worktree-init.out"
    exit 1
fi

# Reinitializing either checkout must preserve both commits and branch registrations.
registrations=$(git -C "$dry_main" worktree list --porcelain) || exit 1
main_head=$(git -C "$dry_main" rev-parse HEAD) || exit 1
linked_head=$(git -C "$dry" rev-parse HEAD) || exit 1
: >| "$GIT_CLONE_LOG"
for pkg in drypkg drypkg-main; do
    if init_aur_repo "$pkg" replace >|"$tmp/worktree-init.out" 2>&1; then
        echo "reinitialized $pkg while it shared its Git repository"
        exit 1
    fi
    if ! grep -Fq 'worktree' "$tmp/worktree-init.out" || [[ -s "$GIT_CLONE_LOG" ]]; then
        echo "reinitialization did not refuse $pkg before cloning"
        cat "$tmp/worktree-init.out"
        exit 1
    fi
    if [[ "$(git -C "$dry" rev-parse 'HEAD^{commit}')" != "$linked_head" ||
          "$(git -C "$dry_main" rev-parse 'HEAD^{commit}')" != "$main_head" ||
          "$(git -C "$dry_main" worktree list --porcelain)" != "$registrations" ]]; then
        echo "reinitializing $pkg changed a commit or worktree registration"
        exit 1
    fi
done

# A worktree registered during the replacement clone must also survive publication.
(
    sibling="$tmp/late-worktree"
    source_head=$(git -C "$source_repo" rev-parse HEAD) || exit 1
    git() {
        if [[ "$1" == clone ]]; then
            command git -C "$source_repo" worktree add -q -b late "$sibling" || return 1
        fi
        command git "$@"
    }
    if AUR_REPO_DIR="$tmp" init_aur_repo source replace >|"$tmp/worktree-init.out" 2>&1 \
        || ! grep -Fq 'registered Git worktree' "$tmp/worktree-init.out" \
        || [[ "$(git -C "$sibling" rev-parse 'HEAD^{commit}')" != "$source_head" ]]; then
        echo "reinitialization missed a worktree registered during cloning"
        cat "$tmp/worktree-init.out"
        exit 1
    fi
) || exit 1

# 1) init_aur_repo refuses an existing path before invoking git clone
: >| "$GIT_CLONE_LOG"
printf 'keep me\n' >| "$AUR_REPO_DIR/collide-file"
if init_aur_repo collide-file >|"$tmp/collide-direct.out" 2>|"$tmp/collide-direct.err"; then
    echo "init_aur_repo should reject existing destination"
    exit 1
fi
if ! grep -Fq "aurgen aur-init" "$tmp/collide-direct.err"; then
    echo "init_aur_repo collision error did not mention aurgen aur-init"
    cat "$tmp/collide-direct.err"
    exit 1
fi
collide_msg="Destination already exists at $AUR_REPO_DIR/collide-file; move/remove it or run"
if ! grep -Fq "$collide_msg 'aurgen aur-init' to reinitialize" "$tmp/collide-direct.err"; then
    echo "init_aur_repo collision error did not name a bare aurgen aur-init without a config"
    cat "$tmp/collide-direct.err"
    exit 1
fi
if AURGEN_CONFIG_FILE="$hint_cfg" init_aur_repo collide-file >|"$tmp/collide-cfg.out" 2>|"$tmp/collide-cfg.err" \
    || ! grep -Fq "$collide_msg '$hint_next aur-init' to reinitialize" "$tmp/collide-cfg.err"; then
    echo "init_aur_repo collision error under -c did not keep the config in its aur-init hint"
    cat "$tmp/collide-cfg.out" "$tmp/collide-cfg.err"
    exit 1
fi
if [[ -s "$GIT_CLONE_LOG" || "$(cat "$AUR_REPO_DIR/collide-file")" != "keep me" ]]; then
    echo "init_aur_repo touched existing colliding path or ran git clone"
    exit 1
fi

# 2) Failed clone cleans partial destination on fresh repo
rm -f "$AUR_REPO_DIR/collide-file"
if FAIL_AUR_CLONE=1 init_aur_repo freshfail >|"$tmp/freshfail.out" 2>|"$tmp/freshfail.err"; then
    echo "freshfail clone unexpectedly succeeded"
    exit 1
fi
if [[ -e "$AUR_REPO_DIR/freshfail" ]]; then
    echo "failed clone left partial directory behind"
    exit 1
fi

# Pause git after it creates partial data. A second initializer must contend
# before inspecting the destination, while another package can finish cloning.
coproc CLONING {
    log() { :; }
    git() {
        local dest="${!#}"
        [[ ! -e "$dest" && ! -L "$dest" ]] || return 1
        mkdir -p -- "$dest/.git"
        printf '%s\n' "$dest"
        IFS= read -r -t 10 _ || return 1
        return 1
    }
    init_aur_repo racing 2>|"$tmp/paused.err"
}
cloning_pid=$!
IFS= read -r -t 10 -u "${CLONING[0]}" staging || { echo "clone did not reach git"; exit 1; }
staging_parent="${staging%/*}"
staging_parent_mode=$(stat -c '%a' -- "$staging_parent") || exit 1
if [[ "${staging_parent%/*}" != "$AUR_REPO_DIR" || "${staging##*/}" != racing || $(( 8#$staging_parent_mode & 0077 )) -ne 0 || -e "$AUR_REPO_DIR/racing" || ! -d "$staging/.git" ]]; then
    echo "partial clone was not confined beneath a private sibling"
    exit 1
fi
if init_aur_repo racing >|"$tmp/contender.out" 2>|"$tmp/contender.err" || ! grep -Fq 'locked' "$tmp/contender.err"; then
    echo "concurrent initializer did not report lock contention"
    cat "$tmp/contender.err"
    exit 1
fi
init_aur_repo independent >|"$tmp/independent.out" || { echo "unrelated package was locked"; exit 1; }
mkdir -- "$AUR_REPO_DIR/racing"
printf 'keep\n' > "$AUR_REPO_DIR/racing/marker"
printf 'finish\n' >&"${CLONING[1]}"
if wait "$cloning_pid"; then
    echo "failed clone reported success"
    exit 1
fi
if [[ -e "$staging" || -e "$staging_parent" || ! -f "$AUR_REPO_DIR/racing/marker" || ! -d "$AUR_REPO_DIR/independent/.git" ]]; then
    echo "failed clone cleanup changed another destination or left partial data"
    exit 1
fi

# A destination created during a successful clone must also survive publication.
(
    git() {
        command git "$@" || return 1
        printf '%s\n' "${!#}" > "$tmp/unpublished"
        mkdir -- "$AUR_REPO_DIR/late"
    }
    if init_aur_repo late >|"$tmp/late.out" 2>|"$tmp/late.err"; then
        echo "published over a destination that appeared during cloning"
        exit 1
    fi
    unpublished=$(<"$tmp/unpublished")
    if [[ ! -d "$AUR_REPO_DIR/late" || -n "$(ls -A -- "$AUR_REPO_DIR/late")" || -e "$unpublished" || -e "${unpublished%/*}" ]]; then
        echo "publication changed the new destination or left its staging directory"
        exit 1
    fi
) || exit 1

# Reinitialization must preserve a directory substituted at the prompt, clone or backup rename.
(
    # shellcheck source=../lib/modes/aur-init.sh
    source "$ROOT/lib/modes/aur-init.sh"
    SRCINFO="$tmp/absent.SRCINFO"
    dry_run=0
    swap_entry() {
        command mv -- "$swap_path" "$tmp/$PKGNAME-original" || return 1
        mkdir -- "$swap_path" || return 1
        : > "$swap_path/substitute"
    }
    prompt() {
        if [[ "$swap_at" == prompt ]]; then swap_entry || return 1; fi
        printf -v "$2" '%s' y
    }
    git() {
        if [[ "$swap_at" == clone && "$1" == clone ]]; then swap_entry || return 1; fi
        command git "$@"
    }
    mv() {
        if [[ "$swap_at" == backup && "${!#}" == "$AUR_REPO_DIR"/.aur-init-backup.*/* ]]; then swap_entry || return 1; fi
        command mv "$@"
    }
    for swap_at in prompt clone backup; do
        PKGNAME="swap-$swap_at"
        swap_path="$AUR_REPO_DIR/$PKGNAME"
        mkdir -- "$swap_path" || exit 1
        if mode_aur_init >|"$tmp/swap.out" 2>&1 || ! grep -Fq 'changed during reinitialization' "$tmp/swap.out" ||
            [[ ! -f "$swap_path/substitute" || -e "$swap_path/.git" ]] ||
            [[ -n "$(find "$AUR_REPO_DIR" -maxdepth 1 \( -name '.aur-clone.*' -o -name '.aur-init-backup.*' \) -print)" ]]; then
            echo "aur-init did not refuse the replacement and preserve the directory substituted at $swap_at"
            cat "$tmp/swap.out"
            exit 1
        fi
    done
) || exit 1

# A noninteractive preview takes the real run's default "no" and skips an existing valid clone.
before_head="$(git -C "$clone" rev-parse HEAD)"
: >| "$GIT_CLONE_LOG"
if ! (
    # shellcheck source=../lib/modes/aur-init.sh
    source "$ROOT/lib/modes/aur-init.sh"
    have_tty() { return 1; }
    export FAIL_AUR_CLONE=0 dry_run=1
    mode_aur_init </dev/null
) >|"$tmp/reinit-dry-notty.out" 2>&1 \
    || ! grep -Fq 'Skipping initialization - repository already exists' "$tmp/reinit-dry-notty.out" \
    || grep -Fq 'Dry run: would' "$tmp/reinit-dry-notty.out" || [[ -s "$GIT_CLONE_LOG" ]] \
    || [[ "$(git -C "$clone" rev-parse HEAD)" != "$before_head" ]]; then
    echo "noninteractive aur-init preview did not skip the existing clone like the real run"
    cat "$tmp/reinit-dry-notty.out"
    exit 1
fi

# 3) Confirmed aur-init reinitialization keeps the previous clone on failure
if (
    # shellcheck source=../lib/modes/aur-init.sh
    source "$ROOT/lib/modes/aur-init.sh"
    have_tty() { return 0; }
    export FAIL_AUR_CLONE=1 dry_run=0
    mode_aur_init <<< "y"
) >|"$tmp/reinit-fail.out" 2>|"$tmp/reinit-fail.err"; then
    echo "aur-init should fail when replacement clone fails"
    exit 1
fi
after_head="$(git -C "$clone" rev-parse HEAD 2>/dev/null || true)"
if [[ "$after_head" != "$before_head" || ! -f "$clone/nested/kept.install" || -f "$clone/partial.txt" ]]; then
    echo "failed reinit did not restore prior clone intact"
    exit 1
fi
if [[ -n "$(find "$AUR_REPO_DIR" -maxdepth 1 -name '.aur-init-backup.*' -print)" ]]; then
    echo "failed reinit left backup directory behind"
    exit 1
fi

# 4) Confirmed aur-init reinitialization replaces clone and deletes backup on success
if ! (
    # shellcheck source=../lib/modes/aur-init.sh
    source "$ROOT/lib/modes/aur-init.sh"
    have_tty() { return 0; }
    export FAIL_AUR_CLONE=0 dry_run=0
    mode_aur_init <<< "y"
) >|"$tmp/reinit-ok.out" 2>|"$tmp/reinit-ok.err"; then
    echo "confirmed reinit failed"
    cat "$tmp/reinit-ok.err"
    exit 1
fi
if [[ ! -d "$clone/.git" || -f "$clone/nested/kept.install" ]]; then
    echo "successful reinit did not replace clone with fresh clone"
    exit 1
fi
if [[ -n "$(find "$AUR_REPO_DIR" -maxdepth 1 -name '.aur-init-backup.*' -print)" ]]; then
    echo "successful reinit left backup directory behind"
    exit 1
fi

# 5) Colliding non-git path handled cleanly under dry-run, decline, failed clone restore, and confirmed replacement
rm -rf "$clone"
printf 'important non-git file\n' >| "$clone"
if ! (
    # shellcheck source=../lib/modes/aur-init.sh
    source "$ROOT/lib/modes/aur-init.sh"
    have_tty() { return 0; }
    export FAIL_AUR_CLONE=0 dry_run=1
    mode_aur_init <<< "y"
) >|"$tmp/collide-dry.out" 2>|"$tmp/collide-dry.err"; then
    echo "dry-run collision check failed"
    exit 1
fi
if [[ ! -f "$clone" || "$(cat "$clone")" != "important non-git file" ]]; then
    echo "dry-run removed colliding non-git path"
    exit 1
fi
if ! grep -Fq "[aur-init] Dry run: would remove $clone" "$tmp/collide-dry.out"; then
    echo "confirmed dry-run collision did not describe the replacement"
    cat "$tmp/collide-dry.out"
    exit 1
fi
# Without a TTY, preview and real run both decline the collision with the same status.
for preview in 1 0; do
    collide_rc=0
    (
        # shellcheck source=../lib/modes/aur-init.sh
        source "$ROOT/lib/modes/aur-init.sh"
        have_tty() { return 1; }
        export FAIL_AUR_CLONE=0 dry_run="$preview"
        mode_aur_init </dev/null
    ) >|"$tmp/collide-notty-$preview.out" 2>&1 || collide_rc=$?
    if (( collide_rc != 1 )) || ! grep -Fq "is not an AUR git repository" "$tmp/collide-notty-$preview.out" \
        || grep -Fq 'Dry run: would' "$tmp/collide-notty-$preview.out" \
        || [[ ! -f "$clone" || "$(cat "$clone")" != "important non-git file" ]]; then
        echo "noninteractive aur-init did not decline the collision (dry_run=$preview, rc=$collide_rc)"
        cat "$tmp/collide-notty-$preview.out"
        exit 1
    fi
done
# Declining to replace a colliding path leaves no AUR repository: aur-init must fail.
if (
    # shellcheck source=../lib/modes/aur-init.sh
    source "$ROOT/lib/modes/aur-init.sh"
    have_tty() { return 0; }
    export FAIL_AUR_CLONE=0 dry_run=0
    mode_aur_init <<< "n"
) >|"$tmp/collide-decline.out" 2>|"$tmp/collide-decline.err"; then
    echo "declining to replace a colliding path still succeeded"
    exit 1
fi
grep -Fq "is not an AUR git repository" "$tmp/collide-decline.err" || { echo "a declined collision did not say why aur-init failed"; cat "$tmp/collide-decline.err"; exit 1; }
if [[ ! -f "$clone" || "$(cat "$clone")" != "important non-git file" ]]; then
    echo "a declined collision changed the colliding path"
    exit 1
fi
if (
    # shellcheck source=../lib/modes/aur-init.sh
    source "$ROOT/lib/modes/aur-init.sh"
    have_tty() { return 0; }
    export FAIL_AUR_CLONE=1 dry_run=0
    mode_aur_init <<< "y"
) >|"$tmp/collide-fail.out" 2>|"$tmp/collide-fail.err"; then
    echo "collision replacement should fail when clone fails"
    exit 1
fi
if [[ ! -f "$clone" || -d "$clone" || "$(cat "$clone")" != "important non-git file" ]]; then
    echo "failed collision replacement did not restore colliding file"
    exit 1
fi
if ! (
    # shellcheck source=../lib/modes/aur-init.sh
    source "$ROOT/lib/modes/aur-init.sh"
    have_tty() { return 0; }
    export FAIL_AUR_CLONE=0 dry_run=0
    mode_aur_init <<< "y"
) >|"$tmp/collide-ok.out" 2>|"$tmp/collide-ok.err"; then
    echo "confirmed collision replacement failed"
    cat "$tmp/collide-ok.err"
    exit 1
fi
if [[ ! -d "$clone/.git" ]]; then
    echo "confirmed collision replacement did not leave fresh git clone"
    exit 1
fi
if [[ -n "$(find "$AUR_REPO_DIR" -maxdepth 1 -name '.aur-init-backup.*' -print)" ]]; then
    echo "confirmed collision replacement left backup directory behind"
    exit 1
fi

# 6) init_aur_repo rejects pre-existing valid .git clones and broken empty .git dirs before invoking git clone
: >| "$GIT_CLONE_LOG"
printf 'keep-repo-marker\n' >| "$clone/marker.txt"
if FAIL_AUR_CLONE=1 init_aur_repo demopkg >|"$tmp/existing-fail.out" 2>|"$tmp/existing-fail.err"; then
    echo "init_aur_repo unexpectedly succeeded on existing clone"
    exit 1
fi
if ! grep -Fq "aurgen aur-init" "$tmp/existing-fail.err"; then
    echo "init_aur_repo existing-clone refusal did not mention aurgen aur-init"
    cat "$tmp/existing-fail.err"
    exit 1
fi
if [[ -s "$GIT_CLONE_LOG" || ! -d "$clone/.git" || "$(cat "$clone/marker.txt")" != "keep-repo-marker" ]]; then
    echo "init_aur_repo ran git clone or modified pre-existing repository"
    exit 1
fi

# Git can discover the enclosing checkout through the broken .git directory.
git init -q "$AUR_REPO_DIR"
mkdir -p "$AUR_REPO_DIR/broken-git/.git"
if GIT_DIR="$source_repo/.git" check_aur_repo_exists broken-git; then
    echo "recognized a broken .git directory as an AUR clone"
    exit 1
fi
git init -q --bare "$AUR_REPO_DIR/bare-pkg/.git"
if check_aur_repo_exists bare-pkg; then
    echo "recognized a bare Git repository as an AUR worktree"
    exit 1
fi
: >| "$GIT_CLONE_LOG"
if init_aur_repo broken-git >|"$tmp/broken-fail.out" 2>|"$tmp/broken-fail.err"; then
    echo "init_aur_repo unexpectedly succeeded on broken .git dir"
    exit 1
fi
if ! grep -Fq "aurgen aur-init" "$tmp/broken-fail.err"; then
    echo "init_aur_repo broken-.git refusal did not mention aurgen aur-init"
    cat "$tmp/broken-fail.err"
    exit 1
fi
if [[ -s "$GIT_CLONE_LOG" || ! -d "$AUR_REPO_DIR/broken-git/.git" ]]; then
    echo "init_aur_repo ran git clone or removed broken .git dir"
    exit 1
fi

# 7) Non-interactive mode_aur_init leaves a colliding non-git directory untouched and,
# since no AUR repository exists afterwards, exits non-zero.
rm -rf "$clone"
mkdir -p "$clone"
printf 'keep-dir-file\n' >| "$clone/keep.txt"
if (
    # shellcheck source=../lib/modes/aur-init.sh
    source "$ROOT/lib/modes/aur-init.sh"
    export dry_run=0
    mode_aur_init </dev/null
) >|"$tmp/collide-noninteractive.out" 2>|"$tmp/collide-noninteractive.err"; then
    echo "non-interactive aur-init with a colliding path reported success"
    exit 1
fi
if [[ ! -f "$clone/keep.txt" || -d "$clone/.git" ]]; then
    echo "non-interactive mode_aur_init modified colliding directory"
    exit 1
fi

# 8) aur_repo_dir: .. in a checkout named after the package selects the project itself as the
# clone. Confirmed initialization, rollback and their previews refuse it and leave it intact.
(
    export PATH="$stub:$saved_path"
    selfref="$tmp/selfref"
    selfref_up="$tmp/selfref-upstream.git"
    export PROJECT_ROOT="$selfref/demo" PKGNAME=demo SRCINFO="$tmp/absent.SRCINFO" SSH_STUB_LOG="$tmp/selfref.ssh"
    export AUR_DIR="$PROJECT_ROOT/aur"
    "$real_git" init -q --bare -b master "$selfref_up" || exit 1
    "$real_git" init -q -b master "$PROJECT_ROOT" || exit 1
    "$real_git" -C "$PROJECT_ROOT" config user.email "test@example.com"
    "$real_git" -C "$PROJECT_ROOT" config user.name "AURGen Test"
    "$real_git" -C "$PROJECT_ROOT" config commit.gpgsign false
    mkdir -p "$AUR_DIR" || exit 1
    printf 'aur_integration:\n  aur_repo_dir: ..\n  auto_push: false\n' >| "$AUR_DIR/aurgen.install.yaml"
    printf 'pushed\n' >| "$PROJECT_ROOT/tracked.txt"
    "$real_git" -C "$PROJECT_ROOT" add tracked.txt aur/aurgen.install.yaml || exit 1
    "$real_git" -C "$PROJECT_ROOT" commit -q -m init || exit 1
    "$real_git" -C "$PROJECT_ROOT" remote add origin "$selfref_up" || exit 1
    "$real_git" -C "$PROJECT_ROOT" push -q -u origin master 2>/dev/null || exit 1
    printf 'unpushed\n' >| "$PROJECT_ROOT/tracked.txt"
    "$real_git" -C "$PROJECT_ROOT" commit -q -am local || exit 1
    printf 'tracked edit\n' >| "$PROJECT_ROOT/tracked.txt"
    printf 'keep\n' >| "$PROJECT_ROOT/sentinel.untracked"
    selfref_head=$("$real_git" -C "$PROJECT_ROOT" rev-parse HEAD) || exit 1
    selfref_gitdir=$(stat -c '%d:%i' -- "$PROJECT_ROOT/.git") || exit 1
    selfref_intact() {
        [[ "$("$real_git" -C "$PROJECT_ROOT" rev-parse HEAD 2>/dev/null)" == "$selfref_head" &&
            "$(stat -c '%d:%i' -- "$PROJECT_ROOT/.git" 2>/dev/null)" == "$selfref_gitdir" &&
            "$(cat "$PROJECT_ROOT/tracked.txt" 2>/dev/null)" == "tracked edit" &&
            -f "$PROJECT_ROOT/sentinel.untracked" && ! -s "$GIT_CLONE_LOG" ]] &&
            [[ -z "$(find "$selfref" -maxdepth 1 \( -name '.aur-clone.*' -o -name '.aur-init-backup.*' \) -print)" ]]
    }
    load_aur_integration_config || exit 1
    if [[ "$AUR_REPO_DIR" != "$selfref" ]]; then
        echo "aur_repo_dir: .. did not resolve to the project's parent: [$AUR_REPO_DIR]"
        exit 1
    fi
    : >| "$GIT_CLONE_LOG"
    for selfref_dry in 0 1; do
        if (
            # shellcheck source=../lib/modes/aur-init.sh
            source "$ROOT/lib/modes/aur-init.sh"
            have_tty() { return 0; }
            export FAIL_AUR_CLONE=0 dry_run="$selfref_dry"
            mode_aur_init <<< "y"
        ) >|"$tmp/selfref-init.out" 2>&1 || ! grep -Fq 'it is or contains the project' "$tmp/selfref-init.out" ||
            ! selfref_intact; then
            echo "aur-init (dry_run=$selfref_dry) did not refuse a clone path that is the project"
            cat "$tmp/selfref-init.out"
            exit 1
        fi
        if dry_run="$selfref_dry" rollback_aur_repo demo >|"$tmp/selfref-rb.out" 2>&1 ||
            ! grep -Fq 'it is or contains the project' "$tmp/selfref-rb.out" || ! selfref_intact; then
            echo "rollback (dry_run=$selfref_dry) did not refuse a clone path that is the project"
            cat "$tmp/selfref-rb.out"
            exit 1
        fi
    done
    # The project's grandparent is refused too, but a clone beneath the project, a sibling
    # and a symlink entry that initialization replaces without following stay usable.
    mkdir -p "$selfref/nest" || exit 1
    ln -s "$PROJECT_ROOT" "$selfref/nest/link" || exit 1
    if AUR_REPO_DIR="$tmp" _aur_validate_clone_target selfref 2>/dev/null ||
        ! AUR_REPO_DIR="$PROJECT_ROOT/clones" _aur_validate_clone_target demo ||
        ! AUR_REPO_DIR="$selfref" _aur_validate_clone_target demo2 ||
        ! AUR_REPO_DIR="$selfref/nest" _aur_validate_clone_target link --init; then
        echo "clone target check misjudged an ancestor, nested, sibling or symlinked clone of the project"
        exit 1
    fi
) || exit 1

# 9) A bind mount shows the checkout under a second path whose string never matches the first.
# Initialization, rollback and their previews refuse the alias in both directions, as does an
# alias of the project's parent and the backing parent of a project bind-mounted on its own;
# nested, sibling and replaceable symlinked clones stay usable.
(
    export PATH="$stub:$saved_path"
    export BIND_ROOT="$tmp/bind" BIND_OUT="$tmp" ROOT
    bind_project="$BIND_ROOT/real/demo"
    mkdir -p "$BIND_ROOT/alias" "$BIND_ROOT/project" "$BIND_ROOT/real/demo2" || exit 1
    "$real_git" init -q --bare -b master "$BIND_ROOT/upstream.git" || exit 1
    "$real_git" init -q -b master "$bind_project" || exit 1
    "$real_git" -C "$bind_project" config user.email "test@example.com"
    "$real_git" -C "$bind_project" config user.name "AURGen Test"
    "$real_git" -C "$bind_project" config commit.gpgsign false
    printf 'pushed\n' >| "$bind_project/tracked.txt"
    "$real_git" -C "$bind_project" add tracked.txt || exit 1
    "$real_git" -C "$bind_project" commit -q -m init || exit 1
    "$real_git" -C "$bind_project" remote add origin "$BIND_ROOT/upstream.git" || exit 1
    "$real_git" -C "$bind_project" push -q -u origin master 2>/dev/null || exit 1
    printf 'unpushed\n' >| "$bind_project/tracked.txt"
    "$real_git" -C "$bind_project" commit -q -am local || exit 1
    printf 'tracked edit\n' >| "$bind_project/tracked.txt"
    printf 'keep\n' >| "$bind_project/sentinel.untracked"
    mkdir -p "$bind_project/aur" "$bind_project/clones/demo" || exit 1
    ln -s "$bind_project" "$BIND_ROOT/real/link" || exit 1
    BIND_HEAD=$("$real_git" -C "$bind_project" rev-parse HEAD) || exit 1
    BIND_IDS=$(stat -c '%d:%i' -- "$bind_project" "$bind_project/.git") || exit 1
    export BIND_HEAD BIND_IDS
    if ! unshare --user --map-root-user --mount --propagation private true 2>/dev/null; then
        echo "SKIP: bind-mounted clone alias checks need unprivileged user and mount namespaces"
        exit 0
    fi
    bind_script=$(cat << 'EOF'
set -uo pipefail
mount --bind "$BIND_ROOT/real" "$BIND_ROOT/alias" || exit 1
[[ "$BIND_ROOT/alias/demo" -ef "$BIND_ROOT/real/demo" ]] || exit 1
source "$ROOT/lib/helpers.sh" || exit 1
source "$ROOT/lib/config.sh" || exit 1
source "$ROOT/lib/aur-integration.sh" || exit 1
source "$ROOT/lib/modes/aur-init.sh" || exit 1
have_tty() { return 0; }
real="$BIND_ROOT/real/demo"
export PKGNAME=demo SRCINFO="$BIND_OUT/absent.SRCINFO" SSH_STUB_LOG="$BIND_OUT/bind.ssh" FAIL_AUR_CLONE=0
bind_intact() {
    [[ "$("$REAL_GIT" -C "$real" rev-parse HEAD 2>/dev/null)" == "$BIND_HEAD" &&
        "$(stat -c '%d:%i' -- "$real" "$real/.git" 2>/dev/null)" == "$BIND_IDS" &&
        "$(cat "$real/tracked.txt" 2>/dev/null)" == "tracked edit" &&
        -f "$real/sentinel.untracked" && ! -s "$GIT_CLONE_LOG" ]] &&
        [[ -z "$(find "$BIND_ROOT/real" -maxdepth 1 \( -name '.aur-clone.*' -o -name '.aur-init-backup.*' \) -print)" ]]
}
for pair in real:alias alias:real; do
    export PROJECT_ROOT="$BIND_ROOT/${pair%%:*}/demo"
    export AUR_DIR="$PROJECT_ROOT/aur"
    printf 'aur_integration:\n  aur_repo_dir: %s\n  auto_push: false\n' "$BIND_ROOT/${pair#*:}" >| "$AUR_DIR/aurgen.install.yaml"
    load_aur_integration_config || exit 1
    : >| "$GIT_CLONE_LOG"
    for dry in 0 1; do
        if (export dry_run="$dry"; mode_aur_init <<< "y") >|"$BIND_OUT/bind-init.out" 2>&1 ||
            ! grep -Fq 'it is or contains the project' "$BIND_OUT/bind-init.out" || ! bind_intact; then
            echo "aur-init ($pair, dry_run=$dry) did not refuse a bind-mounted alias of the project"
            cat "$BIND_OUT/bind-init.out"
            exit 1
        fi
        if dry_run="$dry" rollback_aur_repo demo >|"$BIND_OUT/bind-rb.out" 2>&1 ||
            ! grep -Fq 'it is or contains the project' "$BIND_OUT/bind-rb.out" || ! bind_intact; then
            echo "rollback ($pair, dry_run=$dry) did not refuse a bind-mounted alias of the project"
            cat "$BIND_OUT/bind-rb.out"
            exit 1
        fi
    done
done
export PROJECT_ROOT="$real"
if AUR_REPO_DIR="$BIND_ROOT" _aur_validate_clone_target alias 2>/dev/null ||
    ! AUR_REPO_DIR="$BIND_ROOT/alias/demo/clones" _aur_validate_clone_target demo ||
    ! AUR_REPO_DIR="$BIND_ROOT/alias" _aur_validate_clone_target demo2 ||
    ! AUR_REPO_DIR="$BIND_ROOT/alias" _aur_validate_clone_target link --init; then
    echo "clone target check misjudged a bind-mounted ancestor, nested, sibling or symlinked clone"
    exit 1
fi
# With only the checkout bind-mounted, its original parent is hidden from the visible ancestors.
mount --bind "$real" "$BIND_ROOT/project" || exit 1
export PROJECT_ROOT="$BIND_ROOT/project" PKGNAME=real
export AUR_DIR="$PROJECT_ROOT/aur"
printf 'aur_integration:\n  aur_repo_dir: %s\n  auto_push: false\n' "$BIND_ROOT" >| "$AUR_DIR/aurgen.install.yaml"
load_aur_integration_config || exit 1
: >| "$GIT_CLONE_LOG"
for dry in 0 1; do
    if (export dry_run="$dry"; mode_aur_init <<< "y") >|"$BIND_OUT/bind-init.out" 2>&1 ||
        ! grep -Fq 'it is or contains the project' "$BIND_OUT/bind-init.out" || ! bind_intact ||
        [[ -e "$BIND_ROOT/.aurgen-locks" ]]; then
        echo "aur-init (dry_run=$dry) did not refuse the backing parent of a bind-mounted project"
        cat "$BIND_OUT/bind-init.out"
        exit 1
    fi
    if dry_run="$dry" rollback_aur_repo real >|"$BIND_OUT/bind-rb.out" 2>&1 ||
        ! grep -Fq 'it is or contains the project' "$BIND_OUT/bind-rb.out" || ! bind_intact ||
        [[ -e "$BIND_ROOT/.aurgen-locks" ]]; then
        echo "rollback (dry_run=$dry) did not refuse the backing parent of a bind-mounted project"
        cat "$BIND_OUT/bind-rb.out"
        exit 1
    fi
done
if ! AUR_REPO_DIR="$BIND_ROOT/project/clones" _aur_validate_clone_target demo ||
    ! AUR_REPO_DIR="$BIND_ROOT/real" _aur_validate_clone_target demo2 ||
    ! AUR_REPO_DIR="$BIND_ROOT/alias" _aur_validate_clone_target demo2 ||
    ! AUR_REPO_DIR="$BIND_ROOT/real" _aur_validate_clone_target link --init; then
    echo "clone target check misjudged a nested, sibling or symlinked clone of a bind-mounted project"
    exit 1
fi
EOF
)
    unshare --user --map-root-user --mount --propagation private bash -c "$bind_script" || exit 1
    if [[ "$("$real_git" -C "$bind_project" rev-parse HEAD)" != "$BIND_HEAD" ||
        "$(stat -c '%d:%i' -- "$bind_project" "$bind_project/.git")" != "$BIND_IDS" ||
        "$(cat "$bind_project/tracked.txt")" != "tracked edit" || ! -f "$bind_project/sentinel.untracked" ]]; then
        echo "the checkout changed after the bind-mounted alias checks"
        exit 1
    fi
) || exit 1

echo "PASS test-aur-clone.sh"
