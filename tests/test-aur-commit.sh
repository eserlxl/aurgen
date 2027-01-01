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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-commit.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home"
export XDG_CONFIG_HOME="$tmp/config"
export XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
export AURGEN_LOG="$tmp/aurgen.log"
export AURGEN_ERROR_LOG="$tmp/aurgen-error.log"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"

gh_stub="$tmp/gh-bin"
mkdir -p "$gh_stub"
printf '#!/bin/bash\nexit 1\n' > "$gh_stub/gh"
chmod +x "$gh_stub/gh"
export PATH="$gh_stub:$PATH"

stub="$tmp/bin"
mkdir -p "$stub"
cat > "$stub/git" << 'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GIT_ARGV_LOG"
args=("$@")
if [[ "${args[0]}" == "-C" ]]; then
    args=("${args[@]:2}")
fi
case "${args[0]}" in
    commit)
        exit 1
        ;;
    diff)
        exit "$GIT_DIFF_STATUS"
        ;;
    ls-files)
        if [[ "${args[1]:-}" == -v ]]; then
            for path in "${args[@]:4}"; do
                [[ ! -e "$2/$path" ]] || printf 'H %s\0' "$path"
            done
        fi
        ;;
    status)
        case "${GIT_STATUS_STATE:-clean}" in
            staged) printf 'M  PKGBUILD\n' ;;
            unstaged) printf ' M PKGBUILD\n' ;;
            untracked)
                if [[ " ${args[*]} " != *" --untracked-files=no "* ]]; then
                    printf '?? notes.txt\n'
                fi
                ;;
            failed) exit 1 ;;
        esac
        exit 0
        ;;
    merge-base)
        exit "${GIT_MERGE_BASE_STATUS:-0}"
        ;;
    rev-list)
        printf '%s\n' "${GIT_REV_LIST_COUNT:-0}"
        exit 0
        ;;
    rev-parse)
        # A push pins HEAD to one commit before it validates and publishes it.
        if [[ "${args[*]:1}" == "--verify --quiet HEAD^{commit}" ]]; then
            printf '%s\n' "$FAKE_HEAD"
        fi
        exit 0
        ;;
    cat-file)
        # A clean clone commits what its checkout holds. A stage-0 blob read (the staged .SRCINFO
        # and --verify-build identity checks) returns the copy there; other blob reads stay empty.
        if [[ "${args[1]:-}" == blob && "${args[2]:-}" == :0:* ]]; then
            [[ -f "$2/${args[2]#:0:}" ]] || exit 128
            exec cat -- "$2/${args[2]#:0:}"
        elif [[ "${args[1]:-}" == --batch-check=* ]]; then
            while IFS= read -r spec; do
                if [[ -f "$2/${spec#*:}" && ! -L "$2/${spec#*:}" ]]; then
                    printf '100644 blob e69de29bb2d1d6434b8b29ae775ad8c2e48c5391\n'
                else
                    printf '%s missing\n' "$spec"
                fi
            done
        fi
        exit 0
        ;;
    worktree)
        printf 'worktree %s\0\0' "$2"
        exit 0
        ;;
    remote)
        # A deploy that pushes needs a verified AUR destination for the clone's package.
        if [[ "${args[*]:1}" == "get-url --push --all origin" ]]; then
            printf 'ssh://aur@aur.archlinux.org/%s.git\n' "${2##*/}"
        fi
        exit 0
        ;;
    config)
        # user.name / user.email reads. A set (a third argument) succeeds.
        # Empty GIT_CONFIG_USER_* is a missing key. Unset inherits an identity
        # so cases that do not care about it still reach commit.
        if [[ "${args[1]:-}" == user.name || "${args[1]:-}" == user.email ]]; then
            if (( ${#args[@]} > 2 )); then
                exit 0
            fi
            value=""
            if [[ "${args[1]}" == user.name ]]; then
                value="${GIT_CONFIG_USER_NAME-tester}"
            else
                value="${GIT_CONFIG_USER_EMAIL-tester@example.com}"
            fi
            if [[ -z "$value" ]]; then
                exit 1
            fi
            printf '%s\n' "$value"
        fi
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
EOF
chmod +x "$stub/git"
# deploy ends in aur_web_version, which curls the AUR RPC; keep it offline.
printf '#!/bin/bash\nexit 1\n' > "$stub/curl"
printf '#!/bin/bash\nexit 1\n' > "$stub/gh"
chmod +x "$stub/curl" "$stub/gh"
# Real-git cases reach the AUR SSH URL of the package; this serves it from AUR_FAKE_REMOTE.
mkdir -p "$tmp/ssh-bin"
cat > "$tmp/ssh-bin/aur-ssh" << 'EOF'
#!/bin/bash
cmd="${*: -1}"
case "$cmd" in
    # ssh:// URLs send /<path>, scp-style URLs send <path>.
    "git-"*"-pack '/demopkg.git'"|"git-"*"-pack '/demopkg'"|"git-"*"-pack 'demopkg.git/'"|"git-"*"-pack '/demo-alt.git'")
        exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
esac
exit 1
EOF
chmod +x "$tmp/ssh-bin/aur-ssh"
unset GIT_SSH_COMMAND
export GIT_SSH="$tmp/ssh-bin/aur-ssh" GIT_SSH_VARIANT=simple

unset RELEASE AURGEN_LIB_DIR
export PATH="$stub:$PATH"
export GIT_ARGV_LOG="$tmp/argv"
export FAKE_HEAD=0123456789abcdef0123456789abcdef01234567
export GIT_DIFF_STATUS=1
export color_enabled=0
export SILVER=""
export RESET=""
export YELLOW=""
export LIB_INSTALL_DIR="$ROOT/lib"
export AUR_DIR="$tmp/aurdir"
export PKGNAME="demopkg"
export PKGVER="1.0.0"
export PKGBUILD="$tmp/PKGBUILD"
export SRCINFO="$tmp/.SRCINFO"
: > "$GIT_ARGV_LOG"
: > "$AURGEN_LOG"
: > "$AURGEN_ERROR_LOG"
printf 'pkgver=%s\n' "$PKGVER" > "$PKGBUILD"
printf 'pkgbase=%s\n' "$PKGNAME" > "$SRCINFO"
mkdir -p "$AUR_DIR" "$tmp/aur/$PKGNAME/.git"
cat > "$AUR_DIR/aurgen.install.yaml" << EOF
aur_integration:
  aur_repo_dir: $tmp/aur
  auto_push: true
  commit_message: Update to version {version}
  validate_before_push: false
EOF

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/config.sh
source "$ROOT/lib/config.sh"
# shellcheck source=../lib/modes/aur-deploy.sh
source "$ROOT/lib/modes/aur-deploy.sh"
# The placeholder PKGBUILD is not a real one; .SRCINFO regeneration is covered in test-deploy-e2e.sh.
generate_srcinfo() { :; }

if mode_aur_deploy >"$tmp/out" 2>"$tmp/mode.err"; then
    echo "failing commit was treated as success"
    exit 1
fi
if grep -F -q "Successfully deployed" "$tmp/out"; then
    echo "failing commit printed a success message"
    cat "$tmp/out"
    exit 1
fi
if grep -F -q "has been pushed" "$tmp/out"; then
    echo "failing commit reported a push"
    cat "$tmp/out"
    exit 1
fi
if grep -F -q " push" "$GIT_ARGV_LOG"; then
    echo "failing commit still pushed"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
if grep -F -q -e 'aur-push' -e 'aur-deploy --rollback' "$tmp/mode.err"; then
    echo "failing commit named a recovery for a commit it did not make"
    cat "$tmp/mode.err"
    exit 1
fi
if ! grep -F -q "diff --cached --quiet" "$GIT_ARGV_LOG"; then
    echo "failing commit did not check the index"
    cat "$GIT_ARGV_LOG"
    exit 1
fi

# Stop a failing deploy at its first git command after the failed commit, where recovery
# starts. Every mutating entry point must refuse the same clone before running git, even then.
(
    # shellcheck source=../lib/modes/aur-init.sh
    source "$ROOT/lib/modes/aur-init.sh"
    ssh() { return 1; }
    rm -f -- "$tmp/recovery.committed"
    coproc RECOVERING {
        exec 3>&1
        git() {
            # Clone git commands run in subshells, so a file marks the commit attempt.
            if [[ "${1:-}" == -C && -e "$tmp/recovery.committed" ]]; then
                rm -f -- "$tmp/recovery.committed"
                printf 'recovery\n' >&3
                IFS= read -r -t 10 _ || return 1
            fi
            [[ "${1:-}" == -C && "${3:-}" == commit ]] && : >| "$tmp/recovery.committed"
            command git "$@"
        }
        deploy_to_aur "$PKGNAME" >/dev/null 2>|"$tmp/recovery.err"
    }
    recovering_pid=$!
    IFS= read -r -t 10 -u "${RECOVERING[0]}" phase && [[ "$phase" == recovery ]] || {
        echo "deploy did not reach staging recovery"
        exit 1
    }
    for operation in mode_aur_init init_aur_repo mode_aur_deploy deploy_to_aur mode_aur_push push_to_aur rollback_aur_repo; do
        : >| "$GIT_ARGV_LOG"
        if ( "$operation" "$PKGNAME" </dev/null ) >|"$tmp/busy.out" 2>|"$tmp/busy.err"; then
            echo "$operation succeeded during staging recovery"
            exit 1
        fi
        if [[ -s "$GIT_ARGV_LOG" ]] || ! grep -Fq 'locked' "$tmp/busy.err"; then
            echo "$operation reached the busy clone or failed without reporting contention"
            cat "$GIT_ARGV_LOG" "$tmp/busy.err"
            exit 1
        fi
    done
    printf 'finish\n' >&"${RECOVERING[1]}"
    if wait "$recovering_pid"; then
        echo "failed deploy reported success after recovery"
        exit 1
    fi
    push_to_aur "$PKGNAME" >/dev/null || { echo "recovery left the clone locked"; exit 1; }
) || exit 1

: > "$GIT_ARGV_LOG"
: > "$tmp/out"
export GIT_DIFF_STATUS=0
export GIT_REV_LIST_COUNT=0
if ! mode_aur_deploy >"$tmp/out" 2>"$tmp/mode.err"; then
    echo "empty index was treated as a commit failure"
    cat "$tmp/mode.err"
    exit 1
fi
if grep -F -q "has been pushed" "$tmp/out"; then
    echo "empty index reported a push"
    cat "$tmp/out"
    exit 1
fi
if grep -F -q "Successfully deployed" "$tmp/out"; then
    echo "empty index reported a successful deploy"
    cat "$tmp/out"
    exit 1
fi
if grep -F -q " push" "$GIT_ARGV_LOG"; then
    echo "empty index still pushed"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
# The old short name could resolve to a local branch called origin/master; the push target is the full ref.
if ! grep -F -q "rev-list --count refs/remotes/origin/master..HEAD" "$GIT_ARGV_LOG"; then
    echo "empty index did not count commits ahead of origin/master"
    cat "$GIT_ARGV_LOG"
    exit 1
fi

# With auto_push=false and identical files (nothing committed), aur-deploy must not claim
# a commit was created or tell the user to run aur-push.
: > "$GIT_ARGV_LOG"
: > "$tmp/out"
export GIT_DIFF_STATUS=0
export GIT_REV_LIST_COUNT=0
sed -i 's/auto_push: true/auto_push: false/' "$AUR_DIR/aurgen.install.yaml"
if ! mode_aur_deploy >"$tmp/out" 2>"$tmp/mode.err"; then
    sed -i 's/auto_push: false/auto_push: true/' "$AUR_DIR/aurgen.install.yaml"
    echo "empty index with auto_push=false failed"
    cat "$tmp/mode.err"
    exit 1
fi
sed -i 's/auto_push: false/auto_push: true/' "$AUR_DIR/aurgen.install.yaml"
if grep -F -q -e "Successfully deployed" -e "Package has been committed" -e "aur-push" "$tmp/out"; then
    echo "empty index with auto_push=false claimed a commit or suggested aur-push"
    cat "$tmp/out"
    exit 1
fi

: > "$GIT_ARGV_LOG"
: > "$tmp/out"
export GIT_REV_LIST_COUNT=1
if ! mode_aur_deploy >"$tmp/out" 2>"$tmp/mode.err"; then
    echo "unpushed commit was not pushed"
    cat "$tmp/mode.err"
    exit 1
fi
if ! grep -F -q "Pushing a previous unpushed commit" "$tmp/out"; then
    echo "unpushed commit was not announced"
    cat "$tmp/out"
    exit 1
fi
if ! grep -F -q "has been pushed" "$tmp/out"; then
    echo "unpushed commit did not report a push"
    cat "$tmp/out"
    exit 1
fi
if ! grep -F -q " push" "$GIT_ARGV_LOG"; then
    echo "unpushed commit did not push"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
export GIT_REV_LIST_COUNT=0

printf "pkgver=%s\ninstall='demo.install'\n" "$PKGVER" > "$PKGBUILD"
printf 'post_install() { :; }\n' > "$AUR_DIR/demo.install"
: > "$GIT_ARGV_LOG"
mode_aur_deploy >"$tmp/out" 2>"$tmp/mode.err" || true
if ! cmp -s "$AUR_DIR/demo.install" "$tmp/aur/$PKGNAME/demo.install"; then
    echo "install file was not copied"
    exit 1
fi
if ! grep -F -q "add -f -- PKGBUILD .SRCINFO demo.install" "$GIT_ARGV_LOG"; then
    echo "git add did not name the install file"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
if ! grep -F -q "Copied PKGBUILD, .SRCINFO and demo.install" "$tmp/out"; then
    echo "copy log did not name the install file"
    cat "$tmp/out"
    exit 1
fi

# An install file named like an option is still staged as a path, after --.
printf "pkgver=%s\ninstall='-f'\n" "$PKGVER" > "$PKGBUILD"
printf 'post_install() { :; }\n' > "$AUR_DIR/-f"
: > "$GIT_ARGV_LOG"
mode_aur_deploy >"$tmp/out" 2>"$tmp/mode.err" || true
if ! grep -F -q "add -f -- PKGBUILD .SRCINFO -f" "$GIT_ARGV_LOG"; then
    echo "git add did not stage the -f install file after --"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
rm -f -- "$AUR_DIR/-f" "$tmp/aur/$PKGNAME/-f"

printf "pkgver=%s\ninstall='missing.install'\n" "$PKGVER" > "$PKGBUILD"
: > "$GIT_ARGV_LOG"
: > "$tmp/mode.err"
if mode_aur_deploy >"$tmp/out" 2>"$tmp/mode.err"; then
    echo "missing install file was deployed"
    exit 1
fi
if ! grep -F -q "install file not found" "$tmp/mode.err"; then
    echo "missing install file did not report an error"
    cat "$tmp/mode.err"
    exit 1
fi
if grep -F -q "add -f -- PKGBUILD .SRCINFO missing.install" "$GIT_ARGV_LOG"; then
    echo "missing install file was staged"
    cat "$GIT_ARGV_LOG"
    exit 1
fi

cat > "$tmp/quoted.yaml" << 'EOF'
aur_integration:
  commit_message: "Update to version {version}"
  git_user_name: "Your Name"
  auto_push: "true"
EOF
cat > "$tmp/plain.yaml" << 'EOF'
aur_integration:
  commit_message: Update to version {version}
  git_user_name: Your Name
  auto_push: true
EOF
parse_aur_integration_config "$tmp/quoted.yaml"
quoted_message="$AUR_COMMIT_MESSAGE"
quoted_name="$AUR_GIT_USER_NAME"
quoted_push="$AUR_AUTO_PUSH"
parse_aur_integration_config "$tmp/plain.yaml"
printf 'aur_integration:\n  auto_push: false' > "$tmp/noeol.yaml"
parse_aur_integration_config "$tmp/noeol.yaml"
if [[ "$AUR_AUTO_PUSH" != "false" ]]; then
    echo "unterminated auto_push: false was ignored: [$AUR_AUTO_PUSH]"
    exit 1
fi
parse_aur_integration_config "$tmp/plain.yaml"
if [[ "$AUR_COMMIT_MESSAGE" != "$quoted_message" ]]; then
    echo "quoted and unquoted commit_message differ: [$quoted_message] [$AUR_COMMIT_MESSAGE]"
    exit 1
fi
if [[ "$AUR_COMMIT_MESSAGE" != "Update to version {version}" ]]; then
    echo "commit_message was not unquoted: [$AUR_COMMIT_MESSAGE]"
    exit 1
fi
if [[ "$AUR_GIT_USER_NAME" != "$quoted_name" ]]; then
    echo "quoted and unquoted git_user_name differ: [$quoted_name] [$AUR_GIT_USER_NAME]"
    exit 1
fi
if [[ "$AUR_GIT_USER_NAME" != "Your Name" ]]; then
    echo "git_user_name was not unquoted: [$AUR_GIT_USER_NAME]"
    exit 1
fi
if [[ "$AUR_AUTO_PUSH" != "$quoted_push" ]]; then
    echo "quoted and unquoted auto_push differ: [$quoted_push] [$AUR_AUTO_PUSH]"
    exit 1
fi
if [[ "$AUR_AUTO_PUSH" != "true" ]]; then
    echo "auto_push was not unquoted: [$AUR_AUTO_PUSH]"
    exit 1
fi

generate_default_config "$tmp/fresh.yaml" >"$tmp/gen.out" 2>"$tmp/gen.err" || exit 1
generate_example_config "$tmp/fresh-example.yaml" >"$tmp/ex.out" 2>"$tmp/ex.err" || exit 1
for generated in "$tmp/fresh.yaml" "$tmp/fresh-example.yaml"; do
    if grep -E -q '^[[:space:]]*git_user_name:' "$generated"; then
        echo "generated config sets git_user_name: $generated"
        exit 1
    fi
    if grep -E -q '^[[:space:]]*git_user_email:' "$generated"; then
        echo "generated config sets git_user_email: $generated"
        exit 1
    fi
    if grep -E -q '^[[:space:]]*ssh_key:' "$generated"; then
        echo "generated config sets ssh_key: $generated"
        exit 1
    fi
    if ! grep -F -q '# ssh_key: ~/.ssh/aur' "$generated"; then
        echo "generated config dropped the commented ssh_key: $generated"
        exit 1
    fi
done

printf 'pkgver=%s\n' "$PKGVER" > "$PKGBUILD"
cat > "$AUR_DIR/aurgen.install.yaml" << EOF
aur_integration:
  aur_repo_dir: $tmp/aur
  auto_push: false
  commit_message: "Update to version {version}"
  validate_before_push: false
EOF
: > "$GIT_ARGV_LOG"
mode_aur_deploy >"$tmp/out" 2>"$tmp/mode.err" || true
if ! grep -F -q "commit -m Update to version 1.0.0" "$GIT_ARGV_LOG"; then
    echo "quoted commit_message was not committed as Update to version 1.0.0"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
if grep -F -q 'commit -m "Update' "$GIT_ARGV_LOG"; then
    echo "quoted commit_message kept its quotes"
    cat "$GIT_ARGV_LOG"
    exit 1
fi

# commit_message also expands {pkgname}, {pkgver}, {pkgrel} and {epoch} from .SRCINFO.
printf 'pkgbase = %s\n\tepoch = 2\n\tpkgver = 1.2.3\n\tpkgrel = 4\n' "$PKGNAME" >| "$SRCINFO"
cat >| "$AUR_DIR/aurgen.install.yaml" << EOF
aur_integration:
  aur_repo_dir: $tmp/aur
  auto_push: false
  commit_message: "{pkgname} {pkgver}-{pkgrel} e{epoch} ({version}) {other}"
  validate_before_push: false
EOF
: > "$GIT_ARGV_LOG"
mode_aur_deploy >"$tmp/out" 2>"$tmp/mode.err" || true
if ! grep -F -q "commit -m demopkg 1.2.3-4 e2 (2:1.2.3-4) {other}" "$GIT_ARGV_LOG"; then
    echo "commit_message placeholders were not expanded"
    cat "$GIT_ARGV_LOG" "$tmp/mode.err"
    exit 1
fi

# AURGEN_COMMIT_MESSAGE (--message) replaces the template for one deploy, with the same placeholders.
# The template differs from the built-in default, so falling back to the default is not a restore.
printf 'pkgbase = %s\n\tpkgver = 1.0.0\n\tpkgrel = 1\n' "$PKGNAME" >| "$SRCINFO"
cat >| "$AUR_DIR/aurgen.install.yaml" << EOF
aur_integration:
  aur_repo_dir: $tmp/aur
  auto_push: false
  commit_message: "Publish demo build {version}"
  validate_before_push: false
EOF
cp -- "$AUR_DIR/aurgen.install.yaml" "$tmp/message-config.before"
: > "$GIT_ARGV_LOG"
AURGEN_COMMIT_MESSAGE='Rebuild for libfoo 3 ({version})' mode_aur_deploy >"$tmp/out" 2>"$tmp/mode.err" || true
if ! grep -F -q "commit -m Rebuild for libfoo 3 (1.0.0-1)" "$GIT_ARGV_LOG"; then
    echo "AURGEN_COMMIT_MESSAGE was not used as the commit message"
    cat "$GIT_ARGV_LOG" "$tmp/mode.err"
    exit 1
fi
if grep -F -q "Publish demo build" "$GIT_ARGV_LOG"; then
    echo "AURGEN_COMMIT_MESSAGE still committed the configured template"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
if ! cmp -s -- "$tmp/message-config.before" "$AUR_DIR/aurgen.install.yaml"; then
    echo "AURGEN_COMMIT_MESSAGE changed the config file"
    exit 1
fi
: > "$GIT_ARGV_LOG"
mode_aur_deploy >"$tmp/out" 2>"$tmp/mode.err" || true
if ! grep -F -q "commit -m Publish demo build 1.0.0-1" "$GIT_ARGV_LOG"; then
    echo "without AURGEN_COMMIT_MESSAGE the configured template was not committed"
    cat "$GIT_ARGV_LOG" "$tmp/mode.err"
    exit 1
fi
printf 'pkgbase=%s\n' "$PKGNAME" >| "$SRCINFO"

clone="$tmp/aur/$PKGNAME"
printf 'pkgver=%s\n' "$PKGVER" > "$clone/PKGBUILD"
chmod 444 "$clone/PKGBUILD"
chmod 555 "$clone"
: > "$tmp/mode.err"
if deploy_to_aur "$PKGNAME" >"$tmp/out" 2>"$tmp/mode.err"; then
    chmod 755 "$clone"
    chmod 644 "$clone/PKGBUILD"
    echo "unwritable PKGBUILD was deployed"
    exit 1
fi
chmod 755 "$clone"
chmod 644 "$clone/PKGBUILD"
if ! grep -F -q "[aur-integration] Failed to copy PKGBUILD to $clone" "$tmp/mode.err"; then
    echo "unwritable PKGBUILD did not report a copy error"
    cat "$tmp/mode.err"
    exit 1
fi

# A downloaded source must have a pinned checksum before it reaches the AUR.
pin="$tmp/pin.SRCINFO"
printf 'pkgbase = demopkg\n\tsource = https://example.com/demo-1.0.tar.gz\n\tb2sums = SKIP\n\npkgname = demopkg\n' > "$pin"
if aur_srcinfo_checksums_pinned "$pin" 2>/dev/null; then
    echo "SKIP checksum on a downloaded tarball was accepted"
    exit 1
fi
printf 'pkgbase = demopkg\n\tsource = demo::git+https://example.com/demo.git#tag=v1?signed\n\tb2sums = SKIP\n\npkgname = demopkg\n' > "$pin"
aur_srcinfo_checksums_pinned "$pin" || { echo "SKIP on a git source was refused"; exit 1; }
printf 'pkgbase = demopkg\n\tsource = https://example.com/demo-1.0.tar.gz\n\tsource = https://example.com/demo-1.0.tar.gz.sig\n\tb2sums = %s\n\tb2sums = SKIP\n\npkgname = demopkg\n' "$(printf 'a%.0s' {1..128})" > "$pin"
# makepkg writes SKIP for signature files itself; gpg verifies them.
aur_srcinfo_checksums_pinned "$pin" || { echo "SKIP on the detached signature was refused"; exit 1; }
printf 'pkgbase = demopkg\n\tsource = demo.tar.gz::https://example.com/download?id=1\n\tb2sums = SKIP\n\npkgname = demopkg\n' > "$pin"
if aur_srcinfo_checksums_pinned "$pin" 2>/dev/null; then
    echo "SKIP checksum on a renamed download was accepted"
    exit 1
fi
printf 'pkgbase = demopkg\n\tsource = https://example.com/demo-1.0.tar.gz\n\tsha256sums = %s\n\npkgname = demopkg\n' "$(printf 'b%.0s' {1..64})" > "$pin"
aur_srcinfo_checksums_pinned "$pin" || { echo "pinned checksum was refused"; exit 1; }

# deploy_to_aur stops before copying when a real deploy would publish a SKIP checksum.
printf 'pkgbase = demopkg\n\tsource = https://example.com/demo-1.0.tar.gz\n\tb2sums = SKIP\n' >| "$SRCINFO"
: >| "$GIT_ARGV_LOG"
if dry_run=0 deploy_to_aur "$PKGNAME" >"$tmp/skip.out" 2>"$tmp/skip.err"; then
    echo "deploy_to_aur published a SKIP checksum"
    exit 1
fi
grep -F -q 'b2sums is SKIP for downloaded source' "$tmp/skip.err" || { echo "SKIP refusal did not explain itself"; cat "$tmp/skip.err"; exit 1; }
if grep -F -q 'add -f -- PKGBUILD' "$GIT_ARGV_LOG"; then
    echo "deploy_to_aur staged files despite a SKIP checksum"
    exit 1
fi
# The regenerate hint keeps -c, %q-quoted: a bare 'aurgen aur' regenerates from the default config.
hint_cfg="$tmp/hint cfg/aurgen.install.yaml"
hint_next="aurgen -c $(printf '%q' "$hint_cfg")"
grep -F -q 'source https://example.com/demo-1.0.tar.gz; run aurgen aur so the checksum is pinned before deploying' "$tmp/skip.err" \
    || { echo "SKIP refusal without -c changed its bare aurgen aur hint"; cat "$tmp/skip.err"; exit 1; }
if AURGEN_CONFIG_FILE="$hint_cfg" dry_run=0 deploy_to_aur "$PKGNAME" >"$tmp/skip-cfg.out" 2>"$tmp/skip-cfg.err"; then
    echo "deploy_to_aur -c published a SKIP checksum"
    exit 1
fi
grep -F -q "source https://example.com/demo-1.0.tar.gz; run $hint_next aur so the checksum is pinned before deploying" "$tmp/skip-cfg.err" \
    || { echo "SKIP refusal under -c dropped the config from its aurgen aur hint"; cat "$tmp/skip-cfg.err"; exit 1; }

# A local-mode .SRCINFO names a tarball aur-deploy never copies: nothing is committed.
printf 'pkgbase = demopkg\n\tsource = demopkg-1.0.tar.gz\n\tb2sums = %s\n' "$(printf 'c%.0s' {1..128})" >| "$SRCINFO"
: >| "$GIT_ARGV_LOG"
if dry_run=0 deploy_to_aur "$PKGNAME" >"$tmp/localsrc.out" 2>"$tmp/localsrc.err"; then
    echo "deploy_to_aur published a local-mode source"
    exit 1
fi
grep -F -q 'names demopkg-1.0.tar.gz, a local file the AUR build cannot fetch' "$tmp/localsrc.err" || { echo "local-source refusal did not explain itself"; cat "$tmp/localsrc.err"; exit 1; }
if grep -F -q 'add -f -- PKGBUILD' "$GIT_ARGV_LOG"; then
    echo "deploy_to_aur staged files for a local-mode source"
    exit 1
fi
grep -F -q 'Include it in the AUR commit or regenerate with aurgen aur or aurgen git.' "$tmp/localsrc.err" \
    || { echo "local-source refusal without -c changed its bare regenerate hint"; cat "$tmp/localsrc.err"; exit 1; }
if AURGEN_CONFIG_FILE="$hint_cfg" dry_run=0 deploy_to_aur "$PKGNAME" >"$tmp/localsrc-cfg.out" 2>"$tmp/localsrc-cfg.err"; then
    echo "deploy_to_aur -c published a local-mode source"
    exit 1
fi
grep -F -q "Include it in the AUR commit or regenerate with $hint_next aur or $hint_next git." "$tmp/localsrc-cfg.err" \
    || { echo "local-source refusal under -c dropped the config from its regenerate hint"; cat "$tmp/localsrc-cfg.err"; exit 1; }

# First deploy must see both a patch in the upstream clone and a newly added scriptlet.
(
    export PATH="${PATH#"$stub:"}" GIT_ALLOW_PROTOCOL=file
    AUR_REPO_DIR="$tmp/source-clones"
    AUR_AUTO_PUSH=false
    AUR_GIT_USER_NAME=tester
    AUR_GIT_USER_EMAIL=tester@example.com
    PKGBUILD="$tmp/source.PKGBUILD"
    SRCINFO="$tmp/source.SRCINFO"
    clone="$AUR_REPO_DIR/$PKGNAME"
    upstream="$tmp/source-upstream"
    git init -q "$upstream" || exit 1
    printf 'upstream patch\n' > "$upstream/fix.patch"
    git -C "$upstream" add fix.patch || exit 1
    git -C "$upstream" -c user.name=tester -c user.email=tester@example.com -c commit.gpgsign=false commit -qm patch || exit 1
    export GIT_CONFIG_GLOBAL="$tmp/source.gitconfig"
    git config --global "url.$upstream.insteadOf" "https://aur.archlinux.org/$PKGNAME.git" || exit 1

    printf 'pkgver=1\npkgrel=1\ninstall=new.install\nsource=(./new.install)\nsource_x86_64=(fix.patch)\n' > "$PKGBUILD"
    printf 'post_install() { :; }\n' > "$tmp/new.install"
    printf 'pkgbase = %s\n\tpkgver = 1\n\tpkgrel = 1\n\tsource_x86_64 = fix.patch\n\tsource = ./new.install\n\tsha256sums = SKIP\n\tsha256sums_x86_64 = SKIP\n' "$PKGNAME" > "$SRCINFO"
    if dry_run=1 deploy_to_aur "$PKGNAME" >/dev/null 2>|"$tmp/source.err" \
        || ! grep -Fq 'Cannot check local source fix.patch' "$tmp/source.err" || [[ -e "$clone" ]]; then
        echo "preview did not report the unavailable clone"
        exit 1
    fi
    dry_run=0 deploy_to_aur "$PKGNAME" >/dev/null || exit 1
    git -C "$clone" cat-file -e HEAD:fix.patch || exit 1
    git -C "$clone" cat-file -e HEAD:new.install || exit 1
    before=$(git -C "$clone" rev-parse HEAD) || exit 1

    printf 'private patch\n' > "$clone/private.patch"
    for missing in private.patch new.install; do
        printf 'pkgver=2\npkgrel=1\nsource=(%s)\n' "$missing" >| "$PKGBUILD"
        printf 'pkgbase = %s\n\tpkgver = 2\n\tpkgrel = 1\n\tsource = %s\n\tsha256sums = SKIP\n' "$PKGNAME" "$missing" >| "$SRCINFO"
        if dry_run=0 deploy_to_aur "$PKGNAME" >/dev/null 2>|"$tmp/source.err" \
            || ! grep -Fq ".SRCINFO names $missing," "$tmp/source.err"; then
            echo "deploy did not reject the missing source $missing"
            cat "$tmp/source.err"
            exit 1
        fi
        if [[ "$(git -C "$clone" rev-parse HEAD)" != "$before" ]] || ! git -C "$clone" diff --quiet HEAD --; then
            echo "refusing $missing changed the clone"
            exit 1
        fi
    done
) || exit 1

assert_no_identity() {
    if grep -F -q 'core.sshCommand' "$GIT_ARGV_LOG"; then
        echo "$1 added core.sshCommand"
        cat "$GIT_ARGV_LOG"
        exit 1
    fi
    if grep -F -q -- '-i ' "$GIT_ARGV_LOG"; then
        echo "$1 added -i"
        cat "$GIT_ARGV_LOG"
        exit 1
    fi
}

AUR_SSH_KEY="$tmp/no-such-key"
: >| "$GIT_ARGV_LOG"
rm -rf "$tmp/aur/initpkg"
if ! init_aur_repo "initpkg" >|"$tmp/ssh-missing.out" 2>|"$tmp/ssh-missing.err"; then
    echo "init with a missing ssh_key failed"
    cat "$tmp/ssh-missing.err"
    exit 1
fi
assert_no_identity "missing ssh_key on init"
if grep -F -q "ssh_key" "$tmp/ssh-missing.out"; then
    echo "init warned about ssh_key"
    cat "$tmp/ssh-missing.out"
    exit 1
fi
: >| "$GIT_ARGV_LOG"
if ! push_to_aur "$PKGNAME" >|"$tmp/ssh-missing-push.out" 2>|"$tmp/ssh-missing-push.err"; then
    echo "push with a missing ssh_key failed"
    cat "$tmp/ssh-missing-push.err"
    exit 1
fi
assert_no_identity "missing ssh_key on push"
if ! grep -F -q "[aur-integration] ssh_key $tmp/no-such-key does not exist; using the ssh configuration" "$tmp/ssh-missing-push.out"; then
    echo "missing ssh_key did not warn on push"
    cat "$tmp/ssh-missing-push.out"
    exit 1
fi
# The pinned commit is pushed: HEAD:master re-read HEAD after validation.
if ! grep -E -q "(^| )push .*$FAKE_HEAD:refs/heads/master" "$GIT_ARGV_LOG"; then
    echo "missing ssh_key skipped the push"
    cat "$GIT_ARGV_LOG"
    exit 1
fi

AUR_SSH_KEY="$tmp/missing key; echo hi"
: >| "$GIT_ARGV_LOG"
if ! push_to_aur "$PKGNAME" >|"$tmp/ssh-missing-space.out" 2>|"$tmp/ssh-missing-space.err"; then
    echo "push with a missing spaced ssh_key failed"
    cat "$tmp/ssh-missing-space.err"
    exit 1
fi
assert_no_identity "missing spaced ssh_key on push"
if ! grep -F -q "[aur-integration] ssh_key $AUR_SSH_KEY does not exist; using the ssh configuration" "$tmp/ssh-missing-space.out"; then
    echo "missing spaced ssh_key did not warn on push"
    cat "$tmp/ssh-missing-space.out"
    exit 1
fi

touch "$tmp/aur_key"
AUR_SSH_KEY="$tmp/aur_key"
expected_ssh="core.sshCommand=ssh -o IdentitiesOnly=yes -i $(printf %q "$AUR_SSH_KEY")"
: >| "$GIT_ARGV_LOG"
rm -rf "$tmp/aur/initpkg"
if ! init_aur_repo "initpkg" >|"$tmp/ssh-key.out" 2>|"$tmp/ssh-key.err"; then
    echo "init with an existing ssh_key failed"
    cat "$tmp/ssh-key.err"
    exit 1
fi
if grep -F -q -- "$expected_ssh" "$GIT_ARGV_LOG"; then
    echo "init passed an ssh key to clone"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
: >| "$GIT_ARGV_LOG"
if ! push_to_aur "$PKGNAME" >|"$tmp/ssh-key-push.out" 2>|"$tmp/ssh-key-push.err"; then
    echo "push with an existing ssh_key failed"
    cat "$tmp/ssh-key-push.err"
    exit 1
fi
if ! grep -F -q -- "$expected_ssh" "$GIT_ARGV_LOG"; then
    echo "existing ssh_key was not passed to push"
    cat "$GIT_ARGV_LOG"
    exit 1
fi

# aur-push: one commit ahead pushes the validated commit to master; nothing ahead does not push.
# The old HEAD:master refspec re-read HEAD after validation, so a later commit could be published.
export GIT_REV_LIST_COUNT=1
: >| "$GIT_ARGV_LOG"
if ! mode_aur_push >|"$tmp/push.out" 2>|"$tmp/push.err"; then
    echo "aur-push with a commit ahead failed"
    cat "$tmp/push.err"
    exit 1
fi
if ! grep -F -q "push origin $FAKE_HEAD:refs/heads/master" "$GIT_ARGV_LOG"; then
    echo "aur-push did not push the validated commit to master"
    cat "$GIT_ARGV_LOG"
    exit 1
fi

# Reject tracked changes and status failures before validation or push.
export GIT_STATUS_STATE=clean
for push_entry in push_to_aur mode_aur_push; do
    # mode_aur_push reloads the yaml, so validation must be on there too, or the
    # "validated" check below could not fail.
    if [[ "$push_entry" == mode_aur_push ]]; then
        sed -i 's/^  validate_before_push: false$/  validate_before_push: true/' "$AUR_DIR/aurgen.install.yaml"
        grep -q '^  validate_before_push: true$' "$AUR_DIR/aurgen.install.yaml" || { echo "could not turn validation on for aur-push"; exit 1; }
    fi
    for GIT_STATUS_STATE in staged unstaged failed; do
        export AUR_VALIDATE_BEFORE_PUSH=true
        : >| "$GIT_ARGV_LOG"
        if "$push_entry" "$PKGNAME" >|"$tmp/push.out" 2>|"$tmp/push.err"; then
            echo "$push_entry accepted $GIT_STATUS_STATE status"
            exit 1
        fi
        if ! grep -F -q "AUR clone $clone has uncommitted changes, or git status failed there; commit or discard the changes in $clone, then re-run aurgen aur-push" "$tmp/push.err"; then
            echo "$push_entry did not name the clone and recovery for $GIT_STATUS_STATE status"
            cat "$tmp/push.err"
            exit 1
        fi
        if ! grep -F -q -- "-C $clone status --porcelain --untracked-files=no" "$GIT_ARGV_LOG"; then
            echo "$push_entry did not check tracked changes in the clone"
            cat "$GIT_ARGV_LOG"
            exit 1
        fi
        if grep -F -q ' push' "$GIT_ARGV_LOG"; then
            echo "$push_entry pushed with $GIT_STATUS_STATE status"
            cat "$GIT_ARGV_LOG"
            exit 1
        fi
        if grep -F -q 'Validating AUR repository' "$tmp/push.out"; then
            echo "$push_entry validated with $GIT_STATUS_STATE status"
            exit 1
        fi
        if grep -F -q '[FATAL]' "$tmp/push.err"; then
            echo "$push_entry tripped the error trap for $GIT_STATUS_STATE status"
            cat "$tmp/push.err"
            exit 1
        fi
    done

    sed -i 's/^  validate_before_push: true$/  validate_before_push: false/' "$AUR_DIR/aurgen.install.yaml"

    # Once the edit is committed, status is clean; untracked files also allow push.
    for GIT_STATUS_STATE in clean untracked; do
        export AUR_VALIDATE_BEFORE_PUSH=false
        : >| "$GIT_ARGV_LOG"
        if ! "$push_entry" "$PKGNAME" >|"$tmp/push.out" 2>|"$tmp/push.err"; then
            echo "$push_entry refused $GIT_STATUS_STATE status"
            cat "$tmp/push.err"
            exit 1
        fi
        # Pushed by commit id: HEAD:master re-read HEAD after validation.
        if ! grep -F -q "push origin $FAKE_HEAD:refs/heads/master" "$GIT_ARGV_LOG"; then
            echo "$push_entry did not push with $GIT_STATUS_STATE status"
            cat "$GIT_ARGV_LOG"
            exit 1
        fi
    done
done
unset GIT_STATUS_STATE

# --dry-run never pushes.
: >| "$GIT_ARGV_LOG"
if ! dry_run=1 mode_aur_push >|"$tmp/push.out" 2>|"$tmp/push.err"; then
    echo "aur-push --dry-run failed"
    cat "$tmp/push.err"
    exit 1
fi
if grep -F -q " push" "$GIT_ARGV_LOG"; then
    echo "aur-push --dry-run pushed"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
grep -F -q "(dry run) Would push 1 commit(s)" "$tmp/push.out" || { echo "aur-push --dry-run did not say what it would push"; cat "$tmp/push.out"; exit 1; }

export GIT_REV_LIST_COUNT=0
: >| "$GIT_ARGV_LOG"
if ! mode_aur_push >|"$tmp/push.out" 2>|"$tmp/push.err"; then
    echo "aur-push with nothing ahead failed"
    cat "$tmp/push.err"
    exit 1
fi
if grep -F -q " push" "$GIT_ARGV_LOG"; then
    echo "aur-push with nothing ahead still pushed"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
if ! grep -F -q "Nothing to push" "$tmp/push.out"; then
    echo "aur-push with nothing ahead did not say so"
    cat "$tmp/push.out"
    exit 1
fi

mv "$tmp/aur/$PKGNAME" "$tmp/aur/$PKGNAME.aside"
if mode_aur_push >|"$tmp/push.out" 2>|"$tmp/push.err"; then
    echo "aur-push with a missing clone succeeded"
    exit 1
fi
if ! grep -F -q "does not exist" "$tmp/push.err"; then
    echo "missing clone did not report an error"
    cat "$tmp/push.err"
    exit 1
fi
mv "$tmp/aur/$PKGNAME.aside" "$tmp/aur/$PKGNAME"

# No usable identity must stop before cp or git add and name the fix.
clone="$tmp/aur/$PKGNAME"
export AUR_REPO_DIR="$tmp/aur"
AUR_COMMIT_MESSAGE="Update to version {version}"
export GIT_DIFF_STATUS=0
export GIT_REV_LIST_COUNT=0
# git also reads an identity from its environment; the refused cases need none.
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL EMAIL
identity_msg="[aur-integration] No git identity for the AUR clone; set aur_integration.git_user_name/git_user_email or run: git -C $(printf '%q' "$clone") config user.name ... && git -C $(printf '%q' "$clone") config user.email ..."

seed_clone_markers() {
    printf 'pkgver=source-marker\n' >| "$PKGBUILD"
    printf 'pkgbase=%s\n' "$PKGNAME" >| "$SRCINFO"
    printf 'pkgver=clone-marker\n' >| "$clone/PKGBUILD"
    printf 'srcinfo-clone\n' >| "$clone/.SRCINFO"
}

assert_clone_untouched() {
    local label="$1"
    if grep -F -q "add -f -- PKGBUILD" "$GIT_ARGV_LOG"; then
        echo "$label staged files"
        cat "$GIT_ARGV_LOG"
        exit 1
    fi
    if grep -F -q "commit -m" "$GIT_ARGV_LOG"; then
        echo "$label committed"
        cat "$GIT_ARGV_LOG"
        exit 1
    fi
    if ! grep -F -x -q 'pkgver=clone-marker' "$clone/PKGBUILD"; then
        echo "$label copied PKGBUILD"
        exit 1
    fi
    if ! grep -F -x -q 'srcinfo-clone' "$clone/.SRCINFO"; then
        echo "$label copied .SRCINFO"
        exit 1
    fi
}

assert_identity_refused() {
    local label="$1"
    if ! grep -F -q "$identity_msg" "$tmp/ident.err"; then
        echo "$label did not name the fix"
        cat "$tmp/ident.err"
        exit 1
    fi
    if grep -F -q "[FATAL]" "$tmp/ident.err"; then
        echo "$label tripped the error trap"
        cat "$tmp/ident.err"
        exit 1
    fi
    if ! grep -F -q "merge-base --is-ancestor" "$GIT_ARGV_LOG"; then
        echo "$label stopped before the clone checks"
        cat "$GIT_ARGV_LOG"
        exit 1
    fi
    assert_clone_untouched "$label"
}

assert_deploy_copied() {
    local label="$1"
    if grep -F -q "No git identity" "$tmp/ident.err"; then
        echo "$label refused a usable identity"
        cat "$tmp/ident.err"
        exit 1
    fi
    if ! grep -F -q "add -f -- PKGBUILD .SRCINFO" "$GIT_ARGV_LOG"; then
        echo "$label did not stage files"
        cat "$GIT_ARGV_LOG"
        exit 1
    fi
    if ! grep -F -q "commit -m" "$GIT_ARGV_LOG"; then
        echo "$label did not commit"
        cat "$GIT_ARGV_LOG"
        exit 1
    fi
    if ! cmp -s "$PKGBUILD" "$clone/PKGBUILD"; then
        echo "$label did not copy PKGBUILD"
        exit 1
    fi
    if ! cmp -s "$SRCINFO" "$clone/.SRCINFO"; then
        echo "$label did not copy .SRCINFO"
        exit 1
    fi
}

# Fetch must detect an origin advanced by another clone before copying files.
(
    export PATH="${PATH#"$stub:"}"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    export LC_ALL=C
    AUR_REPO_DIR="$tmp/behind-aur"
    AUR_AUTO_PUSH=false
    AUR_SSH_KEY=""
    AUR_GIT_USER_NAME="tester"
    AUR_GIT_USER_EMAIL="tester@example.com"
    aur_web_version() { :; }
    clone="$AUR_REPO_DIR/$PKGNAME"
    origin="$tmp/behind-origin.git"
    writer="$tmp/behind-writer"
    git init -q --bare --initial-branch=master "$origin" || exit 1
    git clone -q "$origin" "$clone" || exit 1
    seed_clone_markers || exit 1
    printf 'pkgrel=1\n' >> "$clone/PKGBUILD" || exit 1
    git -C "$clone" add PKGBUILD .SRCINFO || exit 1
    git -C "$clone" -c user.name=tester -c user.email=tester@example.com \
        -c commit.gpgsign=false commit -qm baseline || exit 1
    git -C "$clone" push -q -u origin master || exit 1
    # A commit is prepared for the AUR only, so origin is the AUR URL served from the bare repository.
    export GIT_ALLOW_PROTOCOL=file:ssh AUR_FAKE_REMOTE="$origin"
    git -C "$clone" remote set-url origin "ssh://aur@aur.archlinux.org/$PKGNAME.git" || exit 1
    head_before=$(git -C "$clone" rev-parse HEAD) || exit 1
    cp "$clone/PKGBUILD" "$tmp/behind.PKGBUILD" || exit 1

    git clone -q "$origin" "$writer" || exit 1
    printf 'pkgver=clone-marker\npkgrel=2\n' >| "$writer/PKGBUILD" || exit 1
    git -C "$writer" add PKGBUILD || exit 1
    git -C "$writer" -c user.name=tester -c user.email=tester@example.com \
        -c commit.gpgsign=false commit -qm 'Bump pkgrel' || exit 1
    git -C "$writer" push -q origin master || exit 1
    writer_head=$(git -C "$writer" rev-parse HEAD) || exit 1

    # The ancestry fetch refreshes origin/master only: the clone's pruning, tag fetching and extra
    # fetch mapping must not fetch a remote tag, write another mapped ref or prune a local tag or a
    # stale remote-tracking ref, even though the deploy is then refused.
    git -C "$writer" tag remote-tag || exit 1
    git -C "$writer" push -q origin remote-tag || exit 1
    git -C "$clone" tag local-tag "$head_before" || exit 1
    git -C "$clone" update-ref refs/remotes/origin/gone "$head_before" || exit 1
    git -C "$clone" config fetch.prune true || exit 1
    git -C "$clone" config fetch.pruneTags true || exit 1
    git -C "$clone" config remote.origin.tagOpt --tags || exit 1
    git -C "$clone" config --add remote.origin.fetch "+refs/heads/master:refs/extra/master" || exit 1
    behind_other_refs() {
        git -C "$clone" for-each-ref --format='%(refname) %(objectname)' | grep -v '^refs/remotes/origin/master '
    }
    refs_before=$(behind_other_refs) || exit 1

    if dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/behind-real.out" 2>|"$tmp/behind-real.err"; then
        echo "deploy from a real clone behind origin succeeded"
        exit 1
    fi
    if ! grep -F -q "AUR clone $clone is behind origin" "$tmp/behind-real.err"; then
        echo "real behind clone did not report behind origin"
        cat "$tmp/behind-real.err"
        exit 1
    fi
    if ! cmp -s "$tmp/behind.PKGBUILD" "$clone/PKGBUILD"; then
        echo "real behind clone changed PKGBUILD"
        exit 1
    fi
    if [[ "$(git -C "$clone" rev-parse HEAD)" != "$head_before" ]]; then
        echo "real behind clone created a commit"
        exit 1
    fi
    if [[ "$(git -C "$clone" rev-parse refs/remotes/origin/master)" != "$writer_head" ]]; then
        echo "real behind deploy did not refresh origin/master"
        exit 1
    fi
    refs_after=$(behind_other_refs) || exit 1
    if [[ "$refs_after" != "$refs_before" ]]; then
        echo "real behind deploy fetched, wrote or pruned refs besides origin/master"
        printf 'before:\n%s\nafter:\n%s\n' "$refs_before" "$refs_after"
        exit 1
    fi
) || exit 1

# An unreachable origin with no earlier fetch refuses the deploy and names the connection.
# A clone whose .gitignore ignores all but its known files still takes a new install file.
(
    export PATH="${PATH#"$stub:"}"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null LC_ALL=C GIT_ALLOW_PROTOCOL=file:ssh
    AUR_REPO_DIR="$tmp/ignore-aur"
    AUR_VALIDATE_BEFORE_PUSH=false
    AUR_SSH_KEY=""
    AUR_GIT_USER_NAME="tester"
    AUR_GIT_USER_EMAIL="tester@example.com"
    aur_web_version() { :; }
    clone="$AUR_REPO_DIR/$PKGNAME"
    origin="$tmp/ignore-origin.git"
    git init -q --bare --initial-branch=master "$origin" || exit 1
    git init -q -b master "$clone" || exit 1
    git -C "$clone" remote add origin "ssh://aur@aur.archlinux.org/$PKGNAME.git" || exit 1
    git -C "$clone" config branch.master.remote origin || exit 1
    git -C "$clone" config branch.master.merge refs/heads/master || exit 1
    git -C "$clone" config commit.gpgsign false || exit 1
    PKGBUILD="$tmp/ignore.PKGBUILD"
    SRCINFO="$tmp/ignore.SRCINFO"
    printf 'pkgname=%s\npkgver=1\npkgrel=1\ninstall=ignored.install\n' "$PKGNAME" > "$PKGBUILD"
    printf 'pkgbase = %s\n\tpkgver = 1\n\tpkgrel = 1\n\tinstall = ignored.install\n\npkgname = %s\n' "$PKGNAME" "$PKGNAME" > "$SRCINFO"
    printf 'post_install() { :; }\n' > "$tmp/ignored.install"

    export AUR_FAKE_REMOTE="$tmp/ignore-unreachable.git"
    for AUR_AUTO_PUSH in true false; do
        if dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/ignore.out" 2>|"$tmp/ignore.err"; then
            echo "first deploy accepted an unreachable origin (auto_push=$AUR_AUTO_PUSH)"
            exit 1
        fi
        if ! grep -F -q "Cannot verify ancestry in $clone: origin could not be reached" "$tmp/ignore.err" \
            || ! grep -F -q "Check the connection" "$tmp/ignore.err" || grep -F -q "Git objects" "$tmp/ignore.err"; then
            echo "first deploy did not name the unreachable origin (auto_push=$AUR_AUTO_PUSH)"
            cat "$tmp/ignore.err"
            exit 1
        fi
        if git -C "$clone" rev-parse -q --verify HEAD >/dev/null || [[ -e "$clone/PKGBUILD" || -e "$clone/ignored.install" ]]; then
            echo "refused offline deploy changed the clone (auto_push=$AUR_AUTO_PUSH)"
            exit 1
        fi
    done

    # A damaged origin/master is no connection problem, even while origin is unreachable.
    mkdir -p "$clone/.git/refs/remotes/origin" || exit 1
    printf 'unreadable ref\n' > "$clone/.git/refs/remotes/origin/master"
    if dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/ignore.out" 2>|"$tmp/ignore.err" \
        || ! grep -F -q "Check the upstream ref and Git objects" "$tmp/ignore.err"; then
        echo "deploy did not report the damaged origin/master"
        cat "$tmp/ignore.err"
        exit 1
    fi
    rm -- "$clone/.git/refs/remotes/origin/master" || exit 1

    export AUR_FAKE_REMOTE="$origin"
    AUR_AUTO_PUSH=true
    printf '*\n!.gitignore\n!PKGBUILD\n!.SRCINFO\n' > "$clone/.gitignore"
    git -C "$clone" add .gitignore || exit 1
    git -C "$clone" -c user.name=tester -c user.email=tester@example.com commit -qm 'Ignore unknown files' || exit 1
    git -C "$clone" push -q origin master || exit 1
    if ! dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/ignore.out" 2>|"$tmp/ignore.err"; then
        echo "deploy refused a new install file the clone's .gitignore ignores"
        cat "$tmp/ignore.err"
        exit 1
    fi
    if [[ "$(git -C "$origin" show master:ignored.install)" != "$(cat "$tmp/ignored.install")" ]]; then
        echo "deploy did not publish the ignored install file"
        exit 1
    fi
    if [[ -n "$(git -C "$clone" status --porcelain)" ]]; then
        echo "deploy of an ignored install file left the clone dirty"
        exit 1
    fi
) || exit 1

# A wrong destination or another package's metadata stops the deploy before its commit,
# with or without auto-push and with optional validation off.
(
    export PATH="${PATH#"$stub:"}"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null LC_ALL=C GIT_ALLOW_PROTOCOL=file:ssh
    AUR_REPO_DIR="$tmp/dest-aur"
    AUR_VALIDATE_BEFORE_PUSH=false
    AUR_SSH_KEY=""
    AUR_GIT_USER_NAME="tester"
    AUR_GIT_USER_EMAIL="tester@example.com"
    aur_web_version() { :; }
    clone="$AUR_REPO_DIR/$PKGNAME"
    origin="$tmp/dest-origin.git"
    export AUR_FAKE_REMOTE="$origin"
    git init -q --bare --initial-branch=master "$origin" || exit 1
    git init -q -b master "$clone" || exit 1
    git -C "$clone" remote add origin "ssh://aur@aur.archlinux.org/$PKGNAME.git" || exit 1
    PKGBUILD="$tmp/dest.PKGBUILD"
    SRCINFO="$tmp/dest.SRCINFO"
    printf 'pkgname=%s\npkgver=1\npkgrel=1\n' "$PKGNAME" > "$PKGBUILD"
    printf 'pkgbase = %s\n\tpkgver = 1\n\tpkgrel = 1\n\npkgname = %s\n' "$PKGNAME" "$PKGNAME" > "$SRCINFO"
    expect_refused() {
        local label="$1" message="$2"
        if dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/dest.out" 2>|"$tmp/dest.err"; then
            echo "deploy accepted $label (auto_push=$AUR_AUTO_PUSH)"
            exit 1
        fi
        if ! grep -F -q -- "$message" "$tmp/dest.err"; then
            echo "deploy did not report $label (auto_push=$AUR_AUTO_PUSH)"
            cat "$tmp/dest.err"
            exit 1
        fi
        if git -C "$clone" rev-parse -q --verify HEAD >/dev/null || [[ -e "$clone/PKGBUILD" ]] \
            || git -C "$origin" rev-parse -q --verify master >/dev/null; then
            echo "deploy for $label changed the clone or origin (auto_push=$AUR_AUTO_PUSH)"
            exit 1
        fi
    }
    for AUR_AUTO_PUSH in false true; do
        git -C "$clone" config --add remote.origin.pushurl "ssh://aur@aur.archlinux.org/$PKGNAME.git" || exit 1
        git -C "$clone" config --add remote.origin.pushurl "$tmp/elsewhere.git" || exit 1
        expect_refused "a second push URL outside the AUR" "pushes to $tmp/elsewhere.git, which is not the AUR repository of $PKGNAME"
        git -C "$clone" config --unset-all remote.origin.pushurl || exit 1
        git -C "$clone" remote set-url origin "ssh://aur@aur.archlinux.org/other.git" || exit 1
        expect_refused "another package's AUR URL" "pushes to ssh://aur@aur.archlinux.org/other.git, which is not the AUR repository of $PKGNAME"
        git -C "$clone" remote set-url origin "ssh://aur@aur.archlinux.org/$PKGNAME.git" || exit 1
        printf 'pkgbase = other\n\tpkgver = 1\n\tpkgrel = 1\n\npkgname = other\n' >| "$SRCINFO"
        expect_refused "metadata for another package base" "publishes package base other, not the AUR package $PKGNAME"
        printf 'pkgbase = %s\n\tpkgver = 1\n\tpkgrel = 1\n\npkgname = %s\n' "$PKGNAME" "$PKGNAME" >| "$SRCINFO"
    done
    # A deploy that pushes needs the AUR even when origin names no AUR URL at all.
    git -C "$clone" remote set-url origin "$tmp/elsewhere.git" || exit 1
    expect_refused "an origin outside the AUR" "pushes to $tmp/elsewhere.git, which is not the AUR repository of $PKGNAME"
    git -C "$clone" remote set-url origin "ssh://aur@aur.archlinux.org/$PKGNAME.git" || exit 1
    # With a verified destination the same deploy commits and pushes.
    AUR_AUTO_PUSH=true
    dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/dest.out" 2>|"$tmp/dest.err" || { cat "$tmp/dest.err"; exit 1; }
    [[ "$(git -C "$origin" rev-parse master)" == "$(git -C "$clone" rev-parse HEAD)" ]] || { echo "verified deploy did not push"; exit 1; }
    # A commit-only deploy may stage into a clone whose origin is not the AUR yet; aur-push refuses it later.
    AUR_AUTO_PUSH=false
    git -C "$clone" remote set-url origin "$tmp/elsewhere.git" || exit 1
    printf 'pkgname=%s\npkgver=2\npkgrel=1\n' "$PKGNAME" >| "$PKGBUILD"
    printf 'pkgbase = %s\n\tpkgver = 2\n\tpkgrel = 1\n\npkgname = %s\n' "$PKGNAME" "$PKGNAME" >| "$SRCINFO"
    head_before=$(git -C "$clone" rev-parse HEAD) || exit 1
    dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/dest.out" 2>|"$tmp/dest.err" || { echo "commit-only deploy refused an origin outside the AUR"; cat "$tmp/dest.err"; exit 1; }
    [[ "$(git -C "$clone" rev-parse HEAD)" != "$head_before" ]] || { echo "commit-only deploy did not commit"; exit 1; }
    # The AUR takes the repository path without .git or with a trailing slash, so such clones deploy as before.
    pkgver=3
    for url in "https://aur.archlinux.org/$PKGNAME.git/" "ssh://aur@aur.archlinux.org/$PKGNAME" "aur@aur.archlinux.org:$PKGNAME.git/"; do
        [[ "$url" == https://* ]] && AUR_AUTO_PUSH=false || AUR_AUTO_PUSH=true
        git -C "$clone" remote set-url origin "$url" || exit 1
        printf 'pkgname=%s\npkgver=%s\npkgrel=1\n' "$PKGNAME" "$pkgver" >| "$PKGBUILD"
        printf 'pkgbase = %s\n\tpkgver = %s\n\tpkgrel = 1\n\npkgname = %s\n' "$PKGNAME" "$pkgver" "$PKGNAME" >| "$SRCINFO"
        head_before=$(git -C "$clone" rev-parse HEAD) || exit 1
        dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/dest.out" 2>|"$tmp/dest.err" \
            || { echo "deploy refused $url (auto_push=$AUR_AUTO_PUSH)"; cat "$tmp/dest.err"; exit 1; }
        [[ "$(git -C "$clone" rev-parse HEAD)" != "$head_before" ]] || { echo "deploy to $url did not commit"; exit 1; }
        if [[ "$AUR_AUTO_PUSH" == true && "$(git -C "$origin" rev-parse master)" != "$(git -C "$clone" rev-parse HEAD)" ]]; then
            echo "deploy to $url did not push"
            exit 1
        fi
        pkgver=$((pkgver + 1))
    done
) || exit 1

# A push the AUR rejects leaves the commit in the clone: the failure names the clone,
# the retry and the rollback, with the -c config of the run. A successful push does not.
(
    export PATH="${PATH#"$stub:"}"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null LC_ALL=C GIT_ALLOW_PROTOCOL=file:ssh
    unset AURGEN_CONFIG_FILE
    AUR_REPO_DIR="$tmp/reject-aur"
    AUR_AUTO_PUSH=true
    AUR_VALIDATE_BEFORE_PUSH=false
    AUR_SSH_KEY=""
    AUR_GIT_USER_NAME="tester"
    AUR_GIT_USER_EMAIL="tester@example.com"
    aur_web_version() { :; }
    clone="$AUR_REPO_DIR/$PKGNAME"
    origin="$tmp/reject-origin.git"
    export AUR_FAKE_REMOTE="$origin"
    git init -q --bare --initial-branch=master "$origin" || exit 1
    git clone -q "$origin" "$clone" 2>/dev/null || exit 1
    printf 'pkgname=%s\npkgver=1\npkgrel=1\n' "$PKGNAME" >| "$clone/PKGBUILD" || exit 1
    printf 'pkgbase = %s\n\tpkgver = 1\n\tpkgrel = 1\n\npkgname = %s\n' "$PKGNAME" "$PKGNAME" >| "$clone/.SRCINFO" || exit 1
    git -C "$clone" add PKGBUILD .SRCINFO || exit 1
    git -C "$clone" -c user.name=tester -c user.email=tester@example.com \
        -c commit.gpgsign=false commit -qm baseline || exit 1
    git -C "$clone" push -q -u origin master || exit 1
    git -C "$clone" remote set-url origin "ssh://aur@aur.archlinux.org/$PKGNAME.git" || exit 1
    git -C "$clone" config commit.gpgsign false || exit 1
    printf '#!/bin/sh\necho "rejected by the AUR" >&2\nexit 1\n' >| "$origin/hooks/pre-receive" || exit 1
    chmod +x "$origin/hooks/pre-receive" || exit 1
    PKGBUILD="$tmp/reject.PKGBUILD"
    SRCINFO="$tmp/reject.SRCINFO"
    printf 'pkgname=%s\npkgver=2\npkgrel=1\n' "$PKGNAME" > "$PKGBUILD"
    printf 'pkgbase = %s\n\tpkgver = 2\n\tpkgrel = 1\n\npkgname = %s\n' "$PKGNAME" "$PKGNAME" > "$SRCINFO"
    head_before=$(git -C "$clone" rev-parse HEAD) || exit 1

    deploy_pkg="$PKGNAME"
    # Usage: expect_push_hint <label> <needle>...
    expect_push_hint() {
        local label="$1" needle
        shift
        if dry_run=0 deploy_to_aur "$deploy_pkg" >|"$tmp/reject.out" 2>|"$tmp/reject.err"; then
            echo "deploy whose push was rejected succeeded ($label)"
            exit 1
        fi
        for needle in "The commit stays in $clone;" "$@"; do
            if ! grep -F -q -- "$needle" "$tmp/reject.err"; then
                echo "rejected push did not print \"$needle\" ($label)"
                cat "$tmp/reject.err"
                exit 1
            fi
        done
    }
    # Usage: refute_push_hint <label> <needle>...
    refute_push_hint() {
        local label="$1" needle
        shift
        for needle in "$@"; do
            if grep -F -q -- "$needle" "$tmp/reject.err"; then
                echo "rejected push printed \"$needle\" ($label)"
                cat "$tmp/reject.err"
                exit 1
            fi
        done
    }
    # A new commit whose push fails: the hints pin this clone with --package, preview the
    # rollback first and say what the real rollback discards.
    expect_push_hint "new commit" \
        "run 'aurgen aur-push --package $PKGNAME' to retry" \
        "preview with 'aurgen aur-deploy --rollback --dry-run --package $PKGNAME'" \
        "then run 'aurgen aur-deploy --rollback --package $PKGNAME'" \
        "resets every unpushed commit and discards uncommitted changes and untracked files in $clone" \
        "refuses unless @{u} matches origin's master"
    refute_push_hint "new commit" "must still name" "cannot drop it"
    head_after=$(git -C "$clone" rev-parse HEAD) || exit 1
    if [[ "$head_after" == "$head_before" ]] || ! grep -F -x -q 'pkgver=2' "$clone/PKGBUILD"; then
        echo "rejected push did not leave the new commit in the clone"
        exit 1
    fi
    if [[ "$(git -C "$origin" rev-parse master)" != "$head_before" ]]; then
        echo "rejected push moved the remote branch"
        exit 1
    fi
    # The previewed rollback finds the commit the hint names and leaves it in place.
    if ! dry_run=1 rollback_aur_repo "$PKGNAME" >|"$tmp/reject-rb.out" 2>|"$tmp/reject-rb.err" \
        || ! grep -F -q "Would reset 1 unpushed commit(s)" "$tmp/reject-rb.out" "$tmp/reject-rb.err" \
        || [[ "$(git -C "$clone" rev-parse HEAD)" != "$head_after" ]]; then
        echo "the rollback preview named by the hint did not find the unpushed commit"
        cat "$tmp/reject-rb.out" "$tmp/reject-rb.err"
        exit 1
    fi
    # The same deploy again pushes the earlier unpushed commit; -c config is kept in the hint.
    AURGEN_CONFIG_FILE="$tmp/reject-config.yaml" expect_push_hint "earlier commit" \
        "run 'aurgen -c $tmp/reject-config.yaml aur-push --package $PKGNAME' to retry" \
        "then run 'aurgen -c $tmp/reject-config.yaml aur-deploy --rollback --package $PKGNAME'"
    if [[ "$(git -C "$clone" rev-parse HEAD)" != "$head_after" ]]; then
        echo "retried deploy changed the unpushed commit"
        exit 1
    fi
    # Backslashes in the -c config and the clone path reach stderr verbatim: \c does not
    # cut the message off and the printf %q escapes of the commands are not collapsed.
    bs_config="$tmp/re\\cject\\n\\\\-config.yaml"
    bs_clone="$tmp/re\\cject\\n\\\\-aur/$PKGNAME"
    mkdir -p -- "${bs_clone%/*}" && mv -- "$clone" "$bs_clone" || exit 1
    (
        AUR_REPO_DIR="${bs_clone%/*}"
        clone="$bs_clone"
        bs_quoted=$(printf %q "$bs_config")
        AURGEN_CONFIG_FILE="$bs_config" expect_push_hint "backslash paths" \
            "run 'aurgen -c $bs_quoted aur-push --package $PKGNAME' to retry" \
            "then run 'aurgen -c $bs_quoted aur-deploy --rollback --package $PKGNAME'" \
            "discards uncommitted changes and untracked files in $bs_clone"
    ) || exit 1
    mv -- "$bs_clone" "$clone" || exit 1
    # A clone that is no sibling of the configured package cannot be pinned with --package:
    # the hint says aur/.SRCINFO must still name it.
    PKGNAME="otherpkg" expect_push_hint "other package base" \
        "run 'aurgen aur-push' to retry" \
        "pick the clone from aur/.SRCINFO, which must still name $deploy_pkg" \
        "then run 'aurgen aur-deploy --rollback'."
    refute_push_hint "other package base" "--package"
    # Without an upstream the rollback refuses: the hint keeps the retry and says so.
    git -C "$clone" branch -q --unset-upstream || exit 1
    expect_push_hint "no upstream" \
        "run 'aurgen aur-push --package $PKGNAME' to retry" \
        "'aurgen aur-deploy --rollback --package $PKGNAME' cannot drop it: $clone has no valid upstream tracking branch (@{u})"
    refute_push_hint "no upstream" "To drop it" "--dry-run"
    git -C "$clone" branch -q --set-upstream-to=origin/master || exit 1
    # Once the AUR accepts the push, nothing names a recovery.
    rm -- "$origin/hooks/pre-receive" || exit 1
    if ! dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/reject.out" 2>|"$tmp/reject.err"; then
        echo "deploy after the AUR accepted pushes failed"
        cat "$tmp/reject.err"
        exit 1
    fi
    if grep -F -q -e 'aur-push' -e 'aur-deploy --rollback' "$tmp/reject.err"; then
        echo "successful push printed a recovery hint"
        cat "$tmp/reject.err"
        exit 1
    fi
    if [[ "$(git -C "$origin" rev-parse master)" != "$head_after" ]]; then
        echo "deploy after the AUR accepted pushes did not push the earlier commit"
        exit 1
    fi
) || exit 1

# Auto-push saves the deployed metadata before it pushes. When that save fails after a commit to
# demo-alt, which is no sibling of the configured package, aur/.SRCINFO still names demo-git: a
# bare retry or rollback would publish or reset that clone, so none is printed.
(
    export PATH="${PATH#"$stub:"}"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null LC_ALL=C GIT_ALLOW_PROTOCOL=file:ssh
    unset AURGEN_CONFIG_FILE
    export PKGNAME=demo
    AUR_REPO_DIR="$tmp/save-fail-aur"
    AUR_AUTO_PUSH=true
    AUR_VALIDATE_BEFORE_PUSH=false
    AUR_SSH_KEY=""
    AUR_GIT_USER_NAME="tester"
    AUR_GIT_USER_EMAIL="tester@example.com"
    load_aur_integration_config() { :; }
    aur_web_version() { :; }
    clone="$AUR_REPO_DIR/demo-alt"
    origin="$tmp/save-fail-origin.git"
    export AUR_FAKE_REMOTE="$origin"
    git init -q --bare --initial-branch=master "$origin" || exit 1
    git clone -q "$origin" "$clone" 2>/dev/null || exit 1
    printf 'pkgname=demo-alt\npkgver=1\npkgrel=1\n' >| "$clone/PKGBUILD" || exit 1
    printf 'pkgbase = demo-alt\n\tpkgver = 1\n\tpkgrel = 1\n\npkgname = demo-alt\n' >| "$clone/.SRCINFO" || exit 1
    git -C "$clone" add PKGBUILD .SRCINFO || exit 1
    git -C "$clone" -c user.name=tester -c user.email=tester@example.com \
        -c commit.gpgsign=false commit -qm baseline || exit 1
    git -C "$clone" push -q -u origin master || exit 1
    git -C "$clone" remote set-url origin "ssh://aur@aur.archlinux.org/demo-alt.git" || exit 1
    git -C "$clone" config commit.gpgsign false || exit 1
    mkdir -p "$tmp/save-fail" || exit 1
    PKGBUILD="$tmp/save-fail/PKGBUILD"
    SRCINFO="$tmp/save-fail/.SRCINFO"
    printf 'pkgname=demo-alt\npkgver=2\npkgrel=1\n' > "$PKGBUILD"
    printf 'pkgbase = demo-git\n\tpkgver = 1\n\tpkgrel = 1\n\npkgname = demo-git\n' > "$SRCINFO"
    # The deployed recipe names demo-alt.
    generate_srcinfo() {
        printf 'pkgbase = demo-alt\n\tpkgver = 2\n\tpkgrel = 1\n\npkgname = demo-alt\n' >| "$SRCINFO"
    }
    # Only the replacement of the saved .SRCINFO fails.
    mv() {
        if [[ "${*: -1}" == "$SRCINFO" ]]; then
            return 1
        fi
        command mv "$@"
    }
    head_before=$(git -C "$clone" rev-parse HEAD) || exit 1
    if dry_run=0 AURGEN_JSON=0 _aur_deploy_package >|"$tmp/save-fail.out" 2>|"$tmp/save-fail.err"; then
        echo "deploy whose metadata save failed succeeded"
        exit 1
    fi
    if [[ "$(git -C "$clone" rev-parse HEAD)" == "$head_before" ]] \
        || [[ "$(git -C "$origin" rev-parse master)" != "$head_before" ]] \
        || [[ "$(aur_package_name)" != demo-git ]]; then
        echo "failed metadata save did not leave an unpushed demo-alt commit beside demo-git metadata"
        cat "$tmp/save-fail.err"
        exit 1
    fi
    for needle in "Could not replace $SRCINFO" \
        "The commit stays in $clone, but aur-push and aur-deploy --rollback cannot select it now" \
        "aur/.SRCINFO names demo-git, not demo-alt" \
        "would push or reset the clone of demo-git instead" \
        "cp -T --remove-destination -- $(printf '%q' "$clone/.SRCINFO") \"\$t\"" \
        "mv -fT -- \"\$t\" $(printf '%q' "$SRCINFO")"; do
        if ! grep -F -q -- "$needle" "$tmp/save-fail.err"; then
            echo "failed metadata save did not print \"$needle\""
            cat "$tmp/save-fail.err"
            exit 1
        fi
    done
    if grep -F -q -e 'aurgen aur-push' -e 'aurgen aur-deploy' "$tmp/save-fail.out" "$tmp/save-fail.err"; then
        echo "failed metadata save printed a retry or rollback that selects demo-git"
        cat "$tmp/save-fail.out" "$tmp/save-fail.err"
        exit 1
    fi
    # The printed restore makes aur/.SRCINFO select the committed clone again, and replaces a
    # symlink or hard link by rename instead of writing through it into the file it shares.
    unset -f mv
    restore=$(grep -F 'Restore the committed metadata with' "$tmp/save-fail.err") || exit 1
    restore=${restore#*"Restore the committed metadata with '"}
    restore=${restore%%"', check that"*}
    sentinel="$tmp/save-fail-shared.SRCINFO"
    for link in symlink hardlink; do
        printf 'pkgbase = demo-git\n\tpkgver = 1\n\tpkgrel = 1\n\npkgname = demo-git\n# shared\n' >| "$sentinel" || exit 1
        sentinel_before=$(sha256sum < "$sentinel") || exit 1
        rm -f -- "$SRCINFO" || exit 1
        if [[ "$link" == symlink ]]; then
            ln -s -- "$sentinel" "$SRCINFO" || exit 1
        else
            ln -- "$sentinel" "$SRCINFO" || exit 1
        fi
        if ! bash -c "$restore" >|"$tmp/save-fail-restore.out" 2>&1; then
            echo "the printed restore failed on a $link: $restore"
            cat "$tmp/save-fail-restore.out"
            exit 1
        fi
        if ! select=$(_aur_clone_selector demo-alt) || [[ -n "$select" ]]; then
            echo "the restored metadata over a $link does not select the demo-alt clone"
            exit 1
        fi
        if [[ -L "$SRCINFO" || "$SRCINFO" -ef "$sentinel" ]] \
            || [[ "$(sha256sum < "$sentinel")" != "$sentinel_before" ]]; then
            echo "the printed restore wrote through a $link into the file it shares"
            exit 1
        fi
        leftover=("$tmp/save-fail"/.aurgen-restore.*)
        if [[ -e "${leftover[0]}" ]]; then
            echo "the printed restore over a $link left a temporary file: ${leftover[*]}"
            exit 1
        fi
    done
) || exit 1

# With auto-push off, the commit-only hint is printed before aur-deploy saves the metadata. For
# demo-alt, no sibling of the configured package, a bare aur-push acts on the clone aur/.SRCINFO
# names: while that is still demo-git, no push is printed, and a failed save leaves it so.
(
    export PATH="${PATH#"$stub:"}"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null LC_ALL=C GIT_ALLOW_PROTOCOL=file:ssh
    unset AURGEN_CONFIG_FILE
    export PKGNAME=demo
    AUR_REPO_DIR="$tmp/commit-only-aur"
    AUR_AUTO_PUSH=false
    AUR_VALIDATE_BEFORE_PUSH=false
    AUR_SSH_KEY=""
    AUR_GIT_USER_NAME="tester"
    AUR_GIT_USER_EMAIL="tester@example.com"
    load_aur_integration_config() { :; }
    aur_web_version() { :; }
    clone="$AUR_REPO_DIR/demo-alt"
    origin="$tmp/commit-only-origin.git"
    export AUR_FAKE_REMOTE="$origin"
    git init -q --bare --initial-branch=master "$origin" || exit 1
    git clone -q "$origin" "$clone" 2>/dev/null || exit 1
    printf 'pkgname=demo-alt\npkgver=1\npkgrel=1\n' >| "$clone/PKGBUILD" || exit 1
    printf 'pkgbase = demo-alt\n\tpkgver = 1\n\tpkgrel = 1\n\npkgname = demo-alt\n' >| "$clone/.SRCINFO" || exit 1
    git -C "$clone" add PKGBUILD .SRCINFO || exit 1
    git -C "$clone" -c user.name=tester -c user.email=tester@example.com \
        -c commit.gpgsign=false commit -qm baseline || exit 1
    git -C "$clone" push -q -u origin master || exit 1
    git -C "$clone" remote set-url origin "ssh://aur@aur.archlinux.org/demo-alt.git" || exit 1
    git -C "$clone" config commit.gpgsign false || exit 1
    mkdir -p "$tmp/commit-only" || exit 1
    PKGBUILD="$tmp/commit-only/PKGBUILD"
    SRCINFO="$tmp/commit-only/.SRCINFO"
    # Usage: commit_only_deploy <pkgver> <label> [fail-save]
    commit_only_deploy() {
        commit_only_pkgver="$1"
        printf 'pkgname=demo-alt\npkgver=%s\npkgrel=1\n' "$1" > "$PKGBUILD"
        printf 'pkgbase = demo-git\n\tpkgver = 1\n\tpkgrel = 1\n\npkgname = demo-git\n' >| "$SRCINFO"
        # The deployed recipe names demo-alt.
        generate_srcinfo() {
            printf 'pkgbase = demo-alt\n\tpkgver = %s\n\tpkgrel = 1\n\npkgname = demo-alt\n' "$commit_only_pkgver" >| "$SRCINFO"
        }
        if [[ -n "${3:-}" ]]; then
            # Only the replacement of the saved .SRCINFO fails.
            mv() {
                if [[ "${*: -1}" == "$SRCINFO" ]]; then
                    return 1
                fi
                command mv "$@"
            }
        fi
        local status=0 head_before
        head_before=$(git -C "$clone" rev-parse HEAD) || exit 1
        dry_run=0 AURGEN_JSON=0 _aur_deploy_package >|"$tmp/$2.out" 2>|"$tmp/$2.err" || status=$?
        unset -f mv
        if [[ "$(git -C "$clone" rev-parse HEAD)" == "$head_before" ]] \
            || [[ "$(git -C "$origin" rev-parse master)" == "$(git -C "$clone" rev-parse HEAD)" ]]; then
            echo "commit-only deploy $2 did not leave an unpushed demo-alt commit"
            cat "$tmp/$2.err"
            exit 1
        fi
        return "$status"
    }
    if commit_only_deploy 2 commit-only-fail fail-save; then
        echo "commit-only deploy whose metadata save failed succeeded"
        exit 1
    fi
    if [[ "$(aur_package_name)" != demo-git ]]; then
        echo "failed metadata save did not keep the demo-git metadata"
        exit 1
    fi
    if grep -F -q -e "aur-push'" -e 'aurgen aur-push' "$tmp/commit-only-fail.out" "$tmp/commit-only-fail.err"; then
        echo "commit-only deploy whose metadata save failed printed a push that selects demo-git"
        cat "$tmp/commit-only-fail.out" "$tmp/commit-only-fail.err"
        exit 1
    fi
    for needle in "Could not replace $SRCINFO" \
        "The commit stays in $clone; aur-push selects it only once aur/.SRCINFO names demo-alt (it names demo-git now)"; do
        if ! grep -F -q -- "$needle" "$tmp/commit-only-fail.out" "$tmp/commit-only-fail.err"; then
            echo "commit-only deploy whose metadata save failed did not print \"$needle\""
            cat "$tmp/commit-only-fail.out" "$tmp/commit-only-fail.err"
            exit 1
        fi
    done
    # Once the save succeeds, aur/.SRCINFO selects demo-alt and the bare push is printed.
    if ! commit_only_deploy 3 commit-only-ok; then
        echo "commit-only deploy of demo-alt failed"
        cat "$tmp/commit-only-ok.err"
        exit 1
    fi
    if [[ "$(aur_package_name)" != demo-alt ]] \
        || ! grep -F -x -q "[aur-deploy] Run 'aurgen aur-push' to push to AUR" "$tmp/commit-only-ok.out"; then
        echo "commit-only deploy did not print the push once aur/.SRCINFO selects demo-alt"
        cat "$tmp/commit-only-ok.out"
        exit 1
    fi
) || exit 1

seed_clone_markers
: >| "$GIT_ARGV_LOG"
if GIT_MERGE_BASE_STATUS=1 dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/behind.out" 2>|"$tmp/behind.err"; then
    echo "deploy from a clone behind origin succeeded"
    exit 1
fi
if ! grep -F -q "AUR clone $clone is behind origin; run git -C $(printf '%q' "$clone") pull --ff-only, then re-run aurgen aur --deploy" "$tmp/behind.err"; then
    echo "behind clone did not name the pull and deploy recovery"
    cat "$tmp/behind.err"
    exit 1
fi
assert_clone_untouched "behind clone"

seed_clone_markers
AUR_GIT_USER_NAME=""
export AUR_GIT_USER_EMAIL=""
export GIT_CONFIG_USER_NAME=""
export GIT_CONFIG_USER_EMAIL=""
: >| "$GIT_ARGV_LOG"
if dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/ident.out" 2>|"$tmp/ident.err"; then
    echo "deploy without a git identity succeeded"
    exit 1
fi
assert_identity_refused "missing git identity"

# A name without an email is still no identity.
seed_clone_markers
AUR_GIT_USER_NAME="Only Name"
AUR_GIT_USER_EMAIL=""
export GIT_CONFIG_USER_NAME="Inherited Name"
export GIT_CONFIG_USER_EMAIL=""
: >| "$GIT_ARGV_LOG"
if dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/ident.out" 2>|"$tmp/ident.err"; then
    echo "deploy with only a git name succeeded"
    exit 1
fi
assert_identity_refused "git name without an email"

# The identity fix names a clone path with a space as one shell word.
(
    export PATH="${PATH#"$stub:"}"
    AUR_GIT_USER_NAME=""
    AUR_GIT_USER_EMAIL=""
    spaced="$tmp/identity space/$PKGNAME"
    git init -q -b master "$spaced" || exit 1
    if AUR_REPO_DIR="${spaced%/*}" dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/ident.out" 2>|"$tmp/ident.err"; then
        echo "deploy without a git identity succeeded in a spaced clone path"
        exit 1
    fi
    hint="$(grep -F "No git identity" "$tmp/ident.err")"
    hint="${hint#*or run: }"
    eval "words=(${hint%% && *})"
    # shellcheck disable=SC2154 # words is assigned by the eval above.
    if [[ "${words[0]}" != git || "${words[1]}" != -C || "${words[2]}" != "$spaced" || "${words[3]}" != config ]]; then
        echo "the identity fix split the spaced clone path"
        cat "$tmp/ident.err"
        exit 1
    fi
) || exit 1

# An identity from git's environment is enough when config has none, but only once it names a
# committer too. Real git makes the commit; useConfigOnly stops it from guessing from the host.
(
    export PATH="${PATH#"$stub:"}"
    AUR_REPO_DIR="$tmp/identity-env"
    AUR_AUTO_PUSH=false
    AUR_GIT_USER_NAME=""
    AUR_GIT_USER_EMAIL=""
    clone="$AUR_REPO_DIR/$PKGNAME"
    git init -q -b master "$clone" || exit 1
    git -C "$clone" config user.useConfigOnly true || exit 1
    seed_clone_markers
    git -C "$clone" add -- PKGBUILD .SRCINFO || exit 1
    git -C "$clone" -c user.name=Baseline -c user.email=baseline@example.com commit -qm baseline || exit 1
    baseline=$(git -C "$clone" rev-parse --verify HEAD) || exit 1

    export GIT_AUTHOR_NAME="Env Author" GIT_AUTHOR_EMAIL="author@example.com"
    : >| "$GIT_ARGV_LOG"
    if dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/ident.out" 2>|"$tmp/ident.err"; then
        echo "deploy with only an author identity in the environment succeeded"
        exit 1
    fi
    if ! grep -F -q "No git identity for the AUR clone" "$tmp/ident.err"; then
        echo "author-only environment identity did not name the fix"
        cat "$tmp/ident.err"
        exit 1
    fi
    assert_clone_untouched "author-only environment identity"
    if [[ "$(git -C "$clone" rev-parse HEAD)" != "$baseline" || -n "$(git -C "$clone" status --porcelain)" ]]; then
        echo "author-only environment identity changed the clone"
        git -C "$clone" status --short
        exit 1
    fi

    export GIT_COMMITTER_NAME="Env Committer" GIT_COMMITTER_EMAIL="committer@example.com"
    if ! dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/ident.out" 2>|"$tmp/ident.err"; then
        echo "deploy with an identity from the environment failed"
        cat "$tmp/ident.err"
        exit 1
    fi
    # The new commit sits directly on the baseline, so a skipped or failed commit cannot pass.
    if [[ "$(git -C "$clone" log -1 --format='%P|%an <%ae>|%cn <%ce>')" != \
        "$baseline|Env Author <author@example.com>|Env Committer <committer@example.com>" ]]; then
        echo "environment git identity did not create the expected commit"
        git -C "$clone" log --format='%H %P|%an <%ae>|%cn <%ce>'
        cat "$tmp/ident.out" "$tmp/ident.err"
        exit 1
    fi
    if ! git -C "$clone" cat-file blob HEAD:PKGBUILD | cmp -s - "$PKGBUILD" \
        || ! git -C "$clone" cat-file blob HEAD:.SRCINFO | cmp -s - "$SRCINFO"; then
        echo "environment git identity committed the wrong content"
        git -C "$clone" show HEAD
        exit 1
    fi
) || exit 1

# The configured override is enough when the clone config has no identity.
seed_clone_markers
AUR_GIT_USER_NAME="Override Name"
AUR_GIT_USER_EMAIL="override@example.com"
export GIT_CONFIG_USER_NAME=""
export GIT_CONFIG_USER_EMAIL=""
: >| "$GIT_ARGV_LOG"
if ! dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/ident.out" 2>|"$tmp/ident.err"; then
    echo "deploy with a configured git identity failed"
    cat "$tmp/ident.err"
    exit 1
fi
assert_deploy_copied "configured git identity"
if ! grep -F -q "config user.name Override Name" "$GIT_ARGV_LOG"; then
    echo "configured git identity was not applied"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
if ! grep -F -q "config user.email override@example.com" "$GIT_ARGV_LOG"; then
    echo "configured git email was not applied"
    cat "$GIT_ARGV_LOG"
    exit 1
fi

# Deploys from either worktree use the override only for their own commit.
(
    export PATH="${PATH#"$stub:"}"
    AUR_AUTO_PUSH=false
    main="$tmp/identity-main/$PKGNAME"
    linked="$tmp/identity-linked/$PKGNAME"
    git init -q -b master "$main" || exit 1
    git -C "$main" config user.name "Sibling Name" || exit 1
    git -C "$main" config user.email sibling@example.com || exit 1
    git -C "$main" commit -qm baseline --allow-empty || exit 1
    git -C "$main" worktree add -q -b deploy "$linked" || exit 1

    expected="$AUR_GIT_USER_NAME <$AUR_GIT_USER_EMAIL>"
    for checkout in "$linked" "$main"; do
        if ! AUR_REPO_DIR="${checkout%/*}" dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/ident.out" 2>|"$tmp/ident.err"; then
            echo "deploy from $checkout failed"
            cat "$tmp/ident.err"
            exit 1
        fi
        if [[ "$(git -C "$checkout" log -1 --format='%an <%ae>')" != "$expected" ||
              "$(git -C "$checkout" log -1 --format='%cn <%ce>')" != "$expected" ]]; then
            echo "deploy from $checkout used the wrong commit identity"
            exit 1
        fi
        if [[ "$(git -C "$main" config user.name)" != "Sibling Name" ||
              "$(git -C "$main" config user.email)" != sibling@example.com ]]; then
            echo "deploy from $checkout changed the shared Git identity"
            exit 1
        fi
    done
) || exit 1

# An inherited clone identity proceeds when no override is set.
seed_clone_markers
AUR_GIT_USER_NAME=""
AUR_GIT_USER_EMAIL=""
export GIT_CONFIG_USER_NAME="Inherited Name"
export GIT_CONFIG_USER_EMAIL="inherited@example.com"
: >| "$GIT_ARGV_LOG"
if ! dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/ident.out" 2>|"$tmp/ident.err"; then
    echo "deploy with an inherited git identity failed"
    cat "$tmp/ident.err"
    exit 1
fi
assert_deploy_copied "inherited git identity"
if ! grep -F -q "config user.name" "$GIT_ARGV_LOG"; then
    echo "inherited git identity was not read"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
if ! grep -F -q "config user.email" "$GIT_ARGV_LOG"; then
    echo "inherited git email was not read"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
if grep -F -q "config user.name Inherited Name" "$GIT_ARGV_LOG"; then
    echo "inherited git identity was written into the clone"
    cat "$GIT_ARGV_LOG"
    exit 1
fi

# A staged unrelated edit must survive a refused deploy without any copies.
(
    export PATH="${PATH#"$stub:"}"
    export HOME="$tmp/dirty-home"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    mkdir -p "$HOME"
    AUR_REPO_DIR="$tmp/dirty-aur"
    AUR_AUTO_PUSH=false
    AUR_SSH_KEY=""
    clone="$AUR_REPO_DIR/$PKGNAME"
    git init -q "$clone"
    git -C "$clone" config user.name tester
    git -C "$clone" config user.email tester@example.com
    seed_clone_markers
    printf "install='demo.install'\n" >> "$PKGBUILD"
    printf 'source install\n' >| "$tmp/demo.install"
    printf 'clone install\n' >| "$clone/demo.install"
    printf 'original note\n' >| "$clone/notes.txt"
    git -C "$clone" add PKGBUILD .SRCINFO demo.install notes.txt
    git -C "$clone" -c commit.gpgsign=false commit -qm baseline
    head_before=$(git -C "$clone" rev-parse HEAD)
    printf 'staged unrelated edit\n' >| "$clone/notes.txt"
    git -C "$clone" add notes.txt
    staged_before=$(git -C "$clone" diff --cached -- notes.txt)

    if dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/dirty.out" 2>|"$tmp/dirty.err"; then
        echo "deploy accepted a staged unrelated change"
        exit 1
    fi
    if ! grep -F -q "AUR clone $clone has uncommitted changes, or git status failed there; commit or discard the changes there before deploying" "$tmp/dirty.err"; then
        echo "dirty deploy did not name the clone and recovery"
        cat "$tmp/dirty.err"
        exit 1
    fi
    if [[ "$(git -C "$clone" rev-parse HEAD)" != "$head_before" ]]; then
        echo "dirty deploy created a commit"
        exit 1
    fi
    if [[ "$(git -C "$clone" status --porcelain --untracked-files=no)" != 'M  notes.txt' ]] \
        || [[ "$(git -C "$clone" diff --cached -- notes.txt)" != "$staged_before" ]]; then
        echo "dirty deploy copied files or changed the staged edit"
        exit 1
    fi
) || exit 1

# Every copy destination must be checked before the first write.
(
    export PATH="${PATH#"$stub:"}"
    AUR_REPO_DIR="$tmp/collision-aur"
    AUR_AUTO_PUSH=false
    AUR_GIT_USER_NAME=tester
    AUR_GIT_USER_EMAIL=tester@example.com
    aur_upstream_contained() { :; }
    clone="$AUR_REPO_DIR/$PKGNAME"
    git init -q "$clone" || exit 1
    seed_clone_markers || exit 1

    assert_collision() (
        cp() { echo "unexpected copy" >&2; return 1; }
        if dry_run=0 deploy_to_aur "$PKGNAME" >/dev/null 2>|"$tmp/collision.err" \
            || grep -Fq 'unexpected copy' "$tmp/collision.err" || ! grep -Fq -- "$clone/$1" "$tmp/collision.err"; then
            echo "deploy did not reject $1 before the first copy"
            cat "$tmp/collision.err"
            return 1
        fi
    )

    assert_collision PKGBUILD || exit 1
    target="$tmp/link-target"
    printf 'keep target\n' > "$target"
    ln -s "$target" "$clone/linked" || exit 1
    ln -s "$tmp/absent" "$clone/dangling" || exit 1
    printf 'tracked\n' > "$clone/note1.txt"
    printf 'old scriptlet\n' > "$clone/old.install"
    chmod +x "$clone/PKGBUILD" || exit 1
    git -C "$clone" add PKGBUILD linked dangling note1.txt old.install || exit 1
    git -C "$clone" -c user.name=tester -c user.email=tester@example.com \
        -c commit.gpgsign=false commit -qm baseline || exit 1
    assert_collision .SRCINFO || exit 1
    rm -- "$clone/.SRCINFO" || exit 1

    printf '/ignored\n' >> "$clone/.git/info/exclude"
    printf 'ignored work\n' > "$clone/ignored"
    scriptlet='note[12].txt'
    printf 'local work\n' > "$clone/$scriptlet"
    printf 'keep note\n' > "$clone/note2.txt"
    mkdir "$clone/directory" || exit 1
    mkfifo "$clone/fifo" || exit 1
    for name in ignored linked dangling directory fifo "$scriptlet"; do
        printf "install='%s'\n" "$name" >| "$PKGBUILD"
        printf 'source scriptlet\n' >| "$tmp/$name"
        assert_collision "$name" || exit 1
    done
    if [[ "$(<"$clone/$scriptlet")" != 'local work' || "$(<"$clone/ignored")" != 'ignored work' \
          || "$(<"$target")" != 'keep target' || -e "$tmp/absent" || -e "$clone/.SRCINFO" ]] \
        || ! git -C "$clone" diff --quiet HEAD --; then
        echo "refused deploy changed a destination or link target"
        exit 1
    fi

    rm -- "$clone/$scriptlet" || exit 1
    # Status hides both the edited recipe and the edited scriptlet scheduled for removal.
    for flag in assume-unchanged skip-worktree; do
        name=PKGBUILD
        [[ "$flag" == skip-worktree ]] && name=old.install
        git -C "$clone" update-index "--$flag" -- "$name" || exit 1
        printf 'private edit\n' >| "$clone/$name"
        assert_collision "$name" || exit 1
        grep -Fxq 'private edit' "$clone/$name" || { echo "deploy lost the $flag edit to $name"; exit 1; }
        git -C "$clone" update-index "--no-$flag" -- "$name" || exit 1
        git -C "$clone" restore -- "$name" || exit 1
    done

    ln -- "$clone/PKGBUILD" "$tmp/recipe-peer" || exit 1
    chmod +x "$tmp/$scriptlet" || exit 1
    dry_run=0 deploy_to_aur "$PKGNAME" >/dev/null || exit 1
    if ! git -C "$clone" show HEAD^:PKGBUILD | cmp -s - "$tmp/recipe-peer"; then
        echo "deploy changed the external hard link to PKGBUILD"
        exit 1
    fi
    # Both tracked and new files take the source file's executable bit (PKGBUILD is 0644, scriptlet is 0755).
    if ! cmp -s "$PKGBUILD" "$clone/PKGBUILD" || [[ -x "$clone/PKGBUILD" || ! -x "$clone/$scriptlet" ]]; then
        echo "deploy did not copy PKGBUILD and apply the source executable modes"
        exit 1
    fi
    # Toggling the executable bit on an already tracked file propagates both +x and -x into the commit.
    chmod -x "$tmp/$scriptlet" || exit 1
    dry_run=0 deploy_to_aur "$PKGNAME" >/dev/null || exit 1
    [[ "$(git -C "$clone" ls-tree HEAD "$scriptlet")" == 100644* ]] || {
        echo "deploy did not drop +x on tracked $scriptlet"
        exit 1
    }
    chmod +x "$tmp/$scriptlet" || exit 1
    dry_run=0 deploy_to_aur "$PKGNAME" >/dev/null || exit 1
    [[ "$(git -C "$clone" ls-tree HEAD "$scriptlet")" == 100755* ]] || {
        echo "deploy did not set +x on tracked $scriptlet"
        exit 1
    }
    if ! git -C "$clone" show "HEAD:$scriptlet" | cmp -s - "$tmp/$scriptlet" \
        || [[ "$(<"$clone/note2.txt")" != 'keep note' || "$(git -C "$clone" ls-files --others -- note2.txt)" != note2.txt ]]; then
        echo "deploy failed to copy the install file and preserve the unrelated untracked note"
        exit 1
    fi
) || exit 1

# A failed commit must put the clone back. The copies are staged, and a new
# install file is not in HEAD; the next deploy refuses a dirty clone.
(
    export PATH="${PATH#"$stub:"}"
    export HOME="$tmp/hook-home"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    export LC_ALL=C
    mkdir -p "$HOME"
    AUR_REPO_DIR="$tmp/hook-aur"
    AUR_AUTO_PUSH=false
    AUR_SSH_KEY=""
    AUR_GIT_USER_NAME=""
    AUR_GIT_USER_EMAIL=""
    clone="$AUR_REPO_DIR/$PKGNAME"
    git init -q "$clone"
    git -C "$clone" config user.name tester
    git -C "$clone" config user.email tester@example.com
    git -C "$clone" config commit.gpgsign false
    printf 'pkgver=clone-marker\n' >| "$clone/PKGBUILD"
    printf 'srcinfo-clone\n' >| "$clone/.SRCINFO"
    printf 'kept-baseline\n' >| "$clone/kept.install"
    git -C "$clone" add PKGBUILD .SRCINFO kept.install
    git -C "$clone" -c commit.gpgsign=false commit -qm baseline
    head_before=$(git -C "$clone" rev-parse HEAD)
    printf "pkgver=source-marker\ninstall='demo.install'\n" >| "$PKGBUILD"
    printf 'pkgbase=%s\n' "$PKGNAME" >| "$SRCINFO"
    printf 'source install\n' >| "$tmp/demo.install"
    printf '#!/bin/sh\nexit 1\n' >| "$clone/.git/hooks/pre-commit"
    chmod +x "$clone/.git/hooks/pre-commit"

    if dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/hook.out" 2>|"$tmp/hook.err"; then
        echo "deploy with a failing pre-commit hook succeeded"
        exit 1
    fi
    if ! grep -F -q "Failed to commit changes" "$tmp/hook.err"; then
        echo "failing hook did not report the commit error"
        cat "$tmp/hook.err"
        exit 1
    fi
    if grep -F -q -e 'aur-push' -e 'aur-deploy --rollback' "$tmp/hook.err"; then
        echo "failing hook named a recovery for a commit it did not make"
        cat "$tmp/hook.err"
        exit 1
    fi
    if [[ "$(git -C "$clone" rev-parse HEAD)" != "$head_before" ]]; then
        echo "failing hook moved HEAD"
        exit 1
    fi
    if [[ -n "$(git -C "$clone" status --porcelain)" ]]; then
        echo "failing hook left the clone dirty"
        git -C "$clone" status --porcelain
        exit 1
    fi
    if ! grep -F -x -q 'pkgver=clone-marker' "$clone/PKGBUILD"; then
        echo "failing hook did not restore PKGBUILD"
        exit 1
    fi
    if ! grep -F -x -q 'srcinfo-clone' "$clone/.SRCINFO"; then
        echo "failing hook did not restore .SRCINFO"
        exit 1
    fi
    if ! grep -F -x -q 'kept-baseline' "$clone/kept.install"; then
        echo "failing hook did not restore the tracked install file"
        exit 1
    fi
    if [[ -e "$clone/demo.install" ]]; then
        echo "failing hook left an install file HEAD does not track"
        exit 1
    fi

    rm -f -- "$clone/.git/hooks/pre-commit"
    if ! dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/hook2.out" 2>|"$tmp/hook2.err"; then
        echo "deploy after removing the hook failed"
        cat "$tmp/hook2.err"
        exit 1
    fi
    if [[ "$(git -C "$clone" rev-parse HEAD)" == "$head_before" ]]; then
        echo "deploy after removing the hook did not commit"
        exit 1
    fi
    if [[ -n "$(git -C "$clone" status --porcelain)" ]]; then
        echo "deploy after removing the hook left the clone dirty"
        git -C "$clone" status --porcelain
        exit 1
    fi
    if ! grep -F -x -q 'source install' "$clone/demo.install"; then
        echo "deploy after removing the hook did not commit the install file"
        exit 1
    fi
) || exit 1

# A failed first commit must leave an empty clone ready for another deploy.
(
    export PATH="${PATH#"$stub:"}"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    export LC_ALL=C
    AUR_REPO_DIR="$tmp/first-hook-aur"
    AUR_AUTO_PUSH=false
    AUR_SSH_KEY=""
    AUR_GIT_USER_NAME=""
    AUR_GIT_USER_EMAIL=""
    clone="$AUR_REPO_DIR/$PKGNAME"
    git init -q "$clone" || exit 1
    git -C "$clone" config user.name tester || exit 1
    git -C "$clone" config user.email tester@example.com || exit 1
    git -C "$clone" config commit.gpgsign false || exit 1
    printf "pkgver=source-marker\ninstall='demo.install'\n" >| "$PKGBUILD" || exit 1
    printf 'pkgbase=%s\n' "$PKGNAME" >| "$SRCINFO" || exit 1
    printf 'source install\n' >| "$tmp/demo.install" || exit 1
    printf '#!/bin/sh\nexit 1\n' >| "$clone/.git/hooks/pre-commit" || exit 1
    chmod +x "$clone/.git/hooks/pre-commit" || exit 1

    if dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/first-hook.out" 2>|"$tmp/first-hook.err"; then
        echo "first deploy with a failing pre-commit hook succeeded"
        exit 1
    fi
    if ! grep -F -q "Failed to commit changes" "$tmp/first-hook.err"; then
        echo "failing first hook did not report the commit error"
        cat "$tmp/first-hook.err"
        exit 1
    fi
    if git -C "$clone" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
        echo "failing first hook created a commit"
        exit 1
    fi
    repo_status=$(git -C "$clone" status --porcelain) || exit 1
    if [[ -n "$repo_status" ]]; then
        echo "failing first hook left staged or untracked files"
        exit 1
    fi
    for copied_file in PKGBUILD .SRCINFO demo.install; do
        if [[ -e "$clone/$copied_file" || -L "$clone/$copied_file" ]]; then
            echo "failing first hook left $copied_file in the clone"
            exit 1
        fi
    done

    rm -f -- "$clone/.git/hooks/pre-commit" || exit 1
    for failure in partial collision; do
        if (
            cp() {
                if [[ "${*: -2:1}" == "$SRCINFO" ]]; then
                    if [[ "$failure" == partial ]]; then
                        printf 'partial metadata\n' >| "${!#}"
                        return 1
                    fi
                    # An untracked file arrives after deploy has checked the index.
                    printf 'local metadata\n' > "$clone/.SRCINFO" || return 1
                fi
                command cp "$@"
            }
            dry_run=0 deploy_to_aur "$PKGNAME"
        ) >/dev/null 2>|"$tmp/copy.err" || ! grep -Fq 'Failed to copy .SRCINFO' "$tmp/copy.err"; then
            echo "deploy did not report the .SRCINFO copy failure ($failure)"
            exit 1
        fi
        if [[ "$failure" == collision ]]; then
            cmp -s -- "$clone/.SRCINFO" <(printf 'local metadata\n') || { echo "deploy lost the new local .SRCINFO"; exit 1; }
            rm -- "$clone/.SRCINFO" || exit 1
        fi
        repo_status=$(git -C "$clone" status --porcelain --untracked-files=all) || exit 1
        [[ -z "$repo_status" ]] || { echo ".SRCINFO copy failure left files in the clone: $repo_status"; exit 1; }
    done

    if ! dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/first-hook2.out" 2>|"$tmp/first-hook2.err"; then
        echo "first deploy after the .SRCINFO copy failures failed"
        cat "$tmp/first-hook2.err"
        exit 1
    fi
    git -C "$clone" rev-parse --verify --quiet HEAD >/dev/null || exit 1
    repo_status=$(git -C "$clone" status --porcelain) || exit 1
    [[ -z "$repo_status" ]] || { echo "first deploy retry left the clone dirty"; exit 1; }
    for copied_file in PKGBUILD .SRCINFO demo.install; do
        git -C "$clone" ls-files --error-unmatch -- "$copied_file" >/dev/null || exit 1
    done
) || exit 1

# Invalid aur_integration booleans and unknown keys must abort AUR modes before touching git.
(
    # shellcheck source=../lib/modes/aur-init.sh
    source "$ROOT/lib/modes/aur-init.sh"
    # shellcheck source=../lib/modes/aur-status.sh
    source "$ROOT/lib/modes/aur-status.sh"
    printf 'pkgver=1.0.0\n' >| "$PKGBUILD"
    printf 'pkgbase = %s\n\tpkgver = 1.0.0\n\tpkgrel = 1\n' "$PKGNAME" >| "$SRCINFO"
    for bad_spec in \
        "auto_push: no|Invalid configuration value for auto_push" \
        "validate_before_push: 0|Invalid configuration value for validate_before_push" \
        "autopush: false|Unknown aur_integration key 'autopush'" \
        "auto-push: false|Unknown aur_integration key 'auto-push'" \
        "- list_item|Invalid aur_integration entry"; do
        bad_line="${bad_spec%%|*}"
        bad_diag="${bad_spec#*|}"
        cat >| "$AUR_DIR/aurgen.install.yaml" <<EOF
aur_integration:
  aur_repo_dir: $tmp/aur
  $bad_line
EOF
        for fn in mode_aur_deploy mode_aur_push mode_aur_init mode_aur_status; do
            : >| "$GIT_ARGV_LOG"
            if "$fn" >|"$tmp/badcfg.out" 2>|"$tmp/badcfg.err"; then
                echo "$fn succeeded with invalid aur_integration line: $bad_line"
                exit 1
            fi
            if ! grep -Fq "$bad_diag" "$tmp/badcfg.err"; then
                echo "$fn did not report '$bad_diag' for: $bad_line"
                cat "$tmp/badcfg.err"
                exit 1
            fi
            if [[ -s "$GIT_ARGV_LOG" ]]; then
                echo "$fn invoked git despite invalid aur_integration line: $bad_line"
                cat "$GIT_ARGV_LOG"
                exit 1
            fi
        done
    done
) || exit 1

# Clone attributes can rewrite a copy on its way into the index. The project's CRLF patch passes
# the early check against its own bytes, but git stages it with LF, so the commit would carry a
# patch its .SRCINFO checksum rejects. The staged blobs are what must match.
(
    export PATH="${PATH#"$stub:"}"
    export HOME="$tmp/eol-home"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    export LC_ALL=C
    mkdir -p "$HOME"
    AUR_REPO_DIR="$tmp/eol-aur"
    AUR_DIR="$tmp/eol-project"
    # shellcheck disable=SC2034 # Read by _aur_extra_sources
    PROJECT_ROOT="$AUR_DIR" AUR_EXTRA_FILES=(fix.patch)
    AUR_AUTO_PUSH=false
    AUR_SSH_KEY=""
    AUR_GIT_USER_NAME=""
    AUR_GIT_USER_EMAIL=""
    PKGBUILD="$AUR_DIR/PKGBUILD"
    SRCINFO="$AUR_DIR/.SRCINFO"
    clone="$AUR_REPO_DIR/$PKGNAME"
    mkdir -p "$AUR_DIR"
    git init -q "$clone" || exit 1
    git -C "$clone" config user.name tester
    git -C "$clone" config user.email tester@example.com
    git -C "$clone" config commit.gpgsign false
    printf 'pkgver=clone-marker\n' >| "$clone/PKGBUILD"
    printf 'pkgbase = %s\n' "$PKGNAME" >| "$clone/.SRCINFO"
    git -C "$clone" add PKGBUILD .SRCINFO || exit 1
    git -C "$clone" commit -qm baseline || exit 1
    head_before=$(git -C "$clone" rev-parse HEAD) || exit 1
    printf '*.patch text eol=lf\n' >| "$clone/.git/info/attributes"

    eol_recipe() {
        printf 'pkgver=1\npkgrel=1\nsource=(fix.patch)\nsha256sums=(%s)\n' "$1" >| "$PKGBUILD"
        printf 'pkgbase = %s\n\tpkgver = 1\n\tpkgrel = 1\n\tsource = fix.patch\n\tsha256sums = %s\n\npkgname = %s\n' \
            "$PKGNAME" "$1" "$PKGNAME" >| "$SRCINFO"
    }
    printf 'line one\r\nline two\r\n' >| "$AUR_DIR/fix.patch"
    sum=$(sha256sum < "$AUR_DIR/fix.patch") || exit 1
    eol_recipe "${sum%% *}"

    if dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/eol.out" 2>|"$tmp/eol.err"; then
        echo "deploy committed a patch the clone's attributes rewrote away from its checksum"
        git -C "$clone" log --oneline
        exit 1
    fi
    if ! grep -F -q 'Local source fix.patch does not match its sha256sums entry' "$tmp/eol.err" \
        || ! grep -F -q 'do not match the staged .SRCINFO' "$tmp/eol.err"; then
        echo "the rewritten patch was not reported"
        cat "$tmp/eol.err"
        exit 1
    fi
    if [[ "$(git -C "$clone" rev-parse HEAD)" != "$head_before" ]] \
        || [[ -n "$(git -C "$clone" status --porcelain --untracked-files=all)" ]] \
        || ! git -C "$clone" diff --cached --quiet HEAD -- \
        || [[ -e "$clone/fix.patch" ]] \
        || ! grep -F -x -q 'pkgver=clone-marker' "$clone/PKGBUILD" \
        || ! grep -F -x -q "pkgbase = $PKGNAME" "$clone/.SRCINFO"; then
        echo "the refused deploy did not restore the index and checkout"
        git -C "$clone" status --porcelain --untracked-files=all
        exit 1
    fi

    # Bytes the attributes leave as they are commit as before.
    printf 'line one\nline two\n' >| "$AUR_DIR/fix.patch"
    sum=$(sha256sum < "$AUR_DIR/fix.patch") || exit 1
    eol_recipe "${sum%% *}"
    if ! dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/eol.out" 2>|"$tmp/eol.err"; then
        echo "deploy refused a patch whose staged bytes match its checksum"
        cat "$tmp/eol.err"
        exit 1
    fi
    staged_sum=$(git -C "$clone" cat-file blob HEAD:fix.patch | sha256sum) || exit 1
    if [[ "$(git -C "$clone" rev-parse HEAD^)" != "$head_before" || "${staged_sum%% *}" != "${sum%% *}" ]]; then
        echo "deploy did not commit the patch its checksum names"
        exit 1
    fi
) || exit 1

# The staged-blob check reads the staged .SRCINFO, so a clean filter that drops its source and
# checksum lines would drop their checks too, and a commit-only deploy with push validation off
# would keep that metadata. The staged .SRCINFO must be the one the deploy checked.
(
    export PATH="${PATH#"$stub:"}"
    export HOME="$tmp/filter-home"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    export LC_ALL=C
    mkdir -p "$HOME"
    AUR_REPO_DIR="$tmp/filter-aur"
    AUR_DIR="$tmp/filter-project"
    # shellcheck disable=SC2034 # Read by _aur_extra_sources
    PROJECT_ROOT="$AUR_DIR" AUR_EXTRA_FILES=(fix.patch)
    AUR_AUTO_PUSH=false
    # shellcheck disable=SC2034 # Read by push validation, which a commit-only deploy never reaches
    AUR_VALIDATE_BEFORE_PUSH=false
    AUR_SSH_KEY=""
    AUR_GIT_USER_NAME=""
    AUR_GIT_USER_EMAIL=""
    PKGBUILD="$AUR_DIR/PKGBUILD"
    SRCINFO="$AUR_DIR/.SRCINFO"
    clone="$AUR_REPO_DIR/$PKGNAME"
    mkdir -p "$AUR_DIR"
    git init -q "$clone" || exit 1
    git -C "$clone" config user.name tester
    git -C "$clone" config user.email tester@example.com
    git -C "$clone" config commit.gpgsign false
    printf 'pkgver=clone-marker\n' >| "$clone/PKGBUILD"
    printf 'pkgbase = %s\n' "$PKGNAME" >| "$clone/.SRCINFO"
    git -C "$clone" add PKGBUILD .SRCINFO || exit 1
    git -C "$clone" commit -qm baseline || exit 1
    head_before=$(git -C "$clone" rev-parse HEAD) || exit 1
    # The patch is staged with LF, away from its CRLF checksum, and the filter hides that.
    printf '*.patch text eol=lf\n.SRCINFO filter=strip\n' >| "$clone/.git/info/attributes"
    git -C "$clone" config filter.strip.clean "sed -e '/^[[:space:]]*source/d' -e '/sums[[:space:]]*=/d'"
    printf 'line one\r\nline two\r\n' >| "$AUR_DIR/fix.patch"
    sum=$(sha256sum < "$AUR_DIR/fix.patch") || exit 1
    sum="${sum%% *}"
    printf 'pkgver=1\npkgrel=1\nsource=(fix.patch)\nsha256sums=(%s)\n' "$sum" >| "$PKGBUILD"
    printf 'pkgbase = %s\n\tpkgver = 1\n\tpkgrel = 1\n\tsource = fix.patch\n\tsha256sums = %s\n\npkgname = %s\n' \
        "$PKGNAME" "$sum" "$PKGNAME" >| "$SRCINFO"

    if dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/filter.out" 2>|"$tmp/filter.err"; then
        echo "deploy committed a .SRCINFO a clean filter stripped of its sources and checksums"
        git -C "$clone" show HEAD:.SRCINFO
        exit 1
    fi
    if ! grep -F -q "The .SRCINFO git staged in $clone differs from $SRCINFO, which the deploy checked" "$tmp/filter.err"; then
        echo "the filtered .SRCINFO was not reported"
        cat "$tmp/filter.err"
        exit 1
    fi
    if [[ "$(git -C "$clone" rev-parse HEAD)" != "$head_before" ]] \
        || [[ -n "$(git -C "$clone" status --porcelain --untracked-files=all)" ]] \
        || ! git -C "$clone" diff --cached --quiet HEAD -- \
        || [[ -e "$clone/fix.patch" ]] \
        || ! grep -F -x -q 'pkgver=clone-marker' "$clone/PKGBUILD"; then
        echo "the refused deploy did not restore the index and checkout"
        git -C "$clone" status --porcelain --untracked-files=all
        exit 1
    fi

    # A filter that leaves the bytes as they are commits as before.
    git -C "$clone" config filter.strip.clean cat
    printf 'line one\nline two\n' >| "$AUR_DIR/fix.patch"
    sum=$(sha256sum < "$AUR_DIR/fix.patch") || exit 1
    sum="${sum%% *}"
    printf 'pkgver=1\npkgrel=1\nsource=(fix.patch)\nsha256sums=(%s)\n' "$sum" >| "$PKGBUILD"
    printf 'pkgbase = %s\n\tpkgver = 1\n\tpkgrel = 1\n\tsource = fix.patch\n\tsha256sums = %s\n\npkgname = %s\n' \
        "$PKGNAME" "$sum" "$PKGNAME" >| "$SRCINFO"
    if ! dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/filter.out" 2>|"$tmp/filter.err"; then
        echo "deploy refused a .SRCINFO the filter left as it was"
        cat "$tmp/filter.err"
        exit 1
    fi
    if [[ "$(git -C "$clone" rev-parse HEAD^)" != "$head_before" ]] \
        || ! cmp -s -- "$SRCINFO" <(git -C "$clone" cat-file blob HEAD:.SRCINFO); then
        echo "deploy did not commit the .SRCINFO it checked"
        exit 1
    fi
) || exit 1

# Edits made in the clone after the deploy checked it, staged or not, must survive a refused or
# failed deploy exactly, and a deploy that commits must leave them out of its commit.
(
    export PATH="${PATH#"$stub:"}"
    export HOME="$tmp/iso-home"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    export LC_ALL=C
    mkdir -p "$HOME"
    AUR_REPO_DIR="$tmp/iso-aur"
    AUR_DIR="$tmp/iso-project"
    # shellcheck disable=SC2034 # Read by _aur_extra_sources
    PROJECT_ROOT="$AUR_DIR" AUR_EXTRA_FILES=(fix.patch)
    AUR_AUTO_PUSH=false
    AUR_COMMIT_MESSAGE="Update to version {version}"
    AUR_SSH_KEY=""
    AUR_GIT_USER_NAME=""
    AUR_GIT_USER_EMAIL=""
    PKGBUILD="$AUR_DIR/PKGBUILD"
    SRCINFO="$AUR_DIR/.SRCINFO"
    clone="$AUR_REPO_DIR/$PKGNAME"
    mkdir -p "$AUR_DIR"
    git init -q "$clone" || exit 1
    git -C "$clone" config user.name tester
    git -C "$clone" config user.email tester@example.com
    git -C "$clone" config commit.gpgsign false
    printf 'pkgver=clone-marker\n' >| "$clone/PKGBUILD"
    printf 'pkgbase = %s\n' "$PKGNAME" >| "$clone/.SRCINFO"
    printf 'notes baseline\n' >| "$clone/notes.txt"
    printf 'other baseline\n' >| "$clone/other.txt"
    git -C "$clone" add PKGBUILD .SRCINFO notes.txt other.txt || exit 1
    git -C "$clone" commit -qm baseline || exit 1
    head_before=$(git -C "$clone" rev-parse HEAD) || exit 1
    printf 'untracked\n' >| "$clone/scratch.txt"
    printf '*.patch text eol=lf\n' >| "$clone/.git/info/attributes"

    iso_recipe() {
        printf '%b' "$1" >| "$AUR_DIR/fix.patch"
        local sum
        sum=$(sha256sum < "$AUR_DIR/fix.patch") || return 1
        sum="${sum%% *}"
        printf 'pkgver=1\npkgrel=1\nsource=(fix.patch)\nsha256sums=(%s)\n' "$sum" >| "$PKGBUILD"
        printf 'pkgbase = %s\n\tpkgver = 1\n\tpkgrel = 1\n\tsource = fix.patch\n\tsha256sums = %s\n\npkgname = %s\n' \
            "$PKGNAME" "$sum" "$PKGNAME" >| "$SRCINFO"
    }
    # The deploy copies PKGBUILD first, after every check of the clone.
    cp() {
        if [[ "${*: -2:1}" == "$PKGBUILD" && -e "$tmp/iso.edit" ]]; then
            rm -f -- "$tmp/iso.edit"
            printf 'staged edit\n' >| "$clone/notes.txt" || return 1
            command git -C "$clone" add -- notes.txt || return 1
            printf 'unstaged edit\n' >| "$clone/other.txt" || return 1
        fi
        command cp "$@"
    }
    iso_edits_kept() {
        [[ ! -e "$tmp/iso.edit" ]] || { echo "$1: the clone was not edited during the deploy"; return 1; }
        if [[ "$(<"$clone/notes.txt")" != 'staged edit' || "$(git -C "$clone" show :notes.txt)" != 'staged edit' \
            || "$(<"$clone/other.txt")" != 'unstaged edit' || "$(git -C "$clone" show :other.txt)" != 'other baseline' \
            || "$(<"$clone/scratch.txt")" != untracked \
            || "$(git -C "$clone" status --porcelain --untracked-files=all)" != $'M  notes.txt\n M other.txt\n?? scratch.txt' ]]; then
            echo "$1: the deploy changed edits made in the clone meanwhile"
            git -C "$clone" status --porcelain --untracked-files=all
            return 1
        fi
    }
    iso_refused() {
        local name="$1" expected="$2"
        : >| "$tmp/iso.edit"
        if dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/iso.out" 2>|"$tmp/iso.err"; then
            echo "$name: the deploy succeeded"
            exit 1
        fi
        grep -F -q "$expected" "$tmp/iso.err" || { echo "$name: no '$expected' reported"; cat "$tmp/iso.err"; exit 1; }
        iso_edits_kept "$name" || exit 1
        if [[ "$(git -C "$clone" rev-parse HEAD)" != "$head_before" || -e "$clone/fix.patch" ]] \
            || ! grep -F -x -q 'pkgver=clone-marker' "$clone/PKGBUILD" \
            || ! grep -F -x -q "pkgbase = $PKGNAME" "$clone/.SRCINFO"; then
            echo "$name: the deploy did not restore its own files"
            exit 1
        fi
        git -C "$clone" restore --staged --worktree -- notes.txt other.txt || exit 1
    }

    # git staging rewrites the CRLF patch away from its checksum.
    iso_recipe 'line one\r\nline two\r\n' || exit 1
    iso_refused checksum 'do not match the staged .SRCINFO'
    iso_recipe 'line one\nline two\n' || exit 1
    printf '#!/bin/sh\nexit 1\n' >| "$clone/.git/hooks/pre-commit"
    chmod +x "$clone/.git/hooks/pre-commit"
    iso_refused commit 'Failed to commit changes'
    rm -f -- "$clone/.git/hooks/pre-commit"

    : >| "$tmp/iso.edit"
    if ! dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/iso.out" 2>|"$tmp/iso.err"; then
        echo "the deploy with edits made in the clone meanwhile failed"
        cat "$tmp/iso.err"
        exit 1
    fi
    iso_edits_kept success || exit 1
    if [[ "$(git -C "$clone" rev-parse HEAD^)" != "$head_before" \
        || "$(git -C "$clone" diff-tree --no-commit-id --name-only -r HEAD | tr '\n' ' ')" != '.SRCINFO PKGBUILD fix.patch ' \
        || "$(git -C "$clone" show HEAD:notes.txt)" != 'notes baseline' ]] \
        || ! cmp -s "$PKGBUILD" "$clone/PKGBUILD"; then
        echo "the deploy did not commit exactly its own files"
        git -C "$clone" show --stat HEAD
        exit 1
    fi
) || exit 1

# deploy_to_aur includes .SRCINFO epoch in {version} commit messages when present.
(
    export PATH="${PATH#"$stub:"}"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    export LC_ALL=C
    AUR_REPO_DIR="$tmp/epoch-aur"
    AUR_AUTO_PUSH=false
    AUR_SSH_KEY=""
    AUR_GIT_USER_NAME=""
    AUR_GIT_USER_EMAIL=""
    clone="$AUR_REPO_DIR/$PKGNAME"
    git init -q "$clone" || exit 1
    git -C "$clone" config user.name tester || exit 1
    git -C "$clone" config user.email tester@example.com || exit 1
    git -C "$clone" config commit.gpgsign false || exit 1
    printf 'pkgname=%s\npkgver=1.0.0\npkgrel=1\nepoch=2\n' "$PKGNAME" >| "$PKGBUILD" || exit 1
    printf 'pkgbase = %s\n\tpkgver = 1.0.0\n\tpkgrel = 1\n\tepoch = 2\n' "$PKGNAME" >| "$SRCINFO" || exit 1

    if ! dry_run=0 deploy_to_aur "$PKGNAME" >|"$tmp/epoch-commit.out" 2>|"$tmp/epoch-commit.err"; then
        echo "deploy_to_aur failed with epoch in .SRCINFO"
        cat "$tmp/epoch-commit.err"
        exit 1
    fi
    commit_subject=$(git -C "$clone" log -1 --pretty=%s) || exit 1
    if [[ "$commit_subject" != "Update to version 2:1.0.0-1" ]]; then
        echo "expected commit subject 'Update to version 2:1.0.0-1', got '$commit_subject'"
        exit 1
    fi
) || exit 1

# deploy_to_aur must roll back staged/copied changes cleanly on secondary copy,
# git add, and git commit failures, while keeping pre-existing files on unborn HEAD.
(
    real_git=""
    for d in /usr/local/bin /usr/bin /bin; do
        if [[ -x "$d/git" ]]; then
            real_git="$d/git"
            break
        fi
    done
    [[ -x "$real_git" ]] || { echo "real git binary not found"; exit 1; }
    real_cp="$(command -v cp)"

    rb_dir="$tmp/rollback-staging"
    mkdir -p "$rb_dir/bin" "$rb_dir/aurdir" "$rb_dir/repo"
    rb_clone="$rb_dir/repo/demopkg"
    AUR_REPO_DIR="$rb_dir/repo"
    AUR_DIR="$rb_dir/aurdir"
    AUR_AUTO_PUSH="false"
    AUR_COMMIT_MESSAGE="Update to version {version}"
    AUR_GIT_USER_NAME="Tester"
    AUR_GIT_USER_EMAIL="tester@example.com"
    PKGNAME="demopkg"
    PKGVER="2.0.0"

    "$real_git" init -q "$rb_clone" || exit 1
    "$real_git" -C "$rb_clone" config user.name "Tester" || exit 1
    "$real_git" -C "$rb_clone" config user.email "tester@example.com" || exit 1
    "$real_git" -C "$rb_clone" config commit.gpgsign false || exit 1
    printf 'pkgver=1.0.0\ninstall=old.install\n' > "$rb_clone/PKGBUILD"
    printf 'pkgbase = demopkg\n\tpkgver = 1.0.0\n' > "$rb_clone/.SRCINFO"
    printf 'post_install() { :; }\n' > "$rb_clone/old.install"
    "$real_git" -C "$rb_clone" add PKGBUILD .SRCINFO old.install || exit 1
    "$real_git" -C "$rb_clone" commit -q -m "initial" || exit 1

    PKGBUILD="$rb_dir/PKGBUILD"
    SRCINFO="$rb_dir/.SRCINFO"
    printf 'pkgver=2.0.0\ninstall=new.install\n' > "$PKGBUILD"
    printf 'pkgbase = demopkg\n\tpkgver = 2.0.0\n\tpkgrel = 1\n' > "$SRCINFO"
    printf 'post_install() { echo hi; }\n' > "$rb_dir/new.install"

    clean_path="$(printf '%s' "$PATH" | tr ':' '\n' | grep -Fxv "$stub" | paste -sd: -)"

    # Case 1: secondary cp (.SRCINFO) failure after cp PKGBUILD succeeds restores PKGBUILD.
    cat > "$rb_dir/bin/cp" << EOF
#!/bin/bash
for file in "\$@"; do
    [[ "\$file" == "$SRCINFO" ]] && exit 1
done
exec "$real_cp" "\$@"
EOF
    chmod +x "$rb_dir/bin/cp"
    if PATH="$rb_dir/bin:$clean_path" dry_run=0 deploy_to_aur demopkg >"$rb_dir/cp.out" 2>"$rb_dir/cp.err"; then
        echo "deploy_to_aur succeeded when cp .SRCINFO failed"
        exit 1
    fi
    rm -f "$rb_dir/bin/cp"
    if ! grep -F -q 'pkgver=1.0.0' "$rb_clone/PKGBUILD" || [[ -n "$("$real_git" -C "$rb_clone" status --porcelain)" ]]; then
        echo "failed secondary cp left clone dirty"
        "$real_git" -C "$rb_clone" status --porcelain
        exit 1
    fi

    # Case 2: git add failure after git rm old.install restores old.install and drops new.install.
    rb_source="$rb_dir/source"
    "$real_git" clone -q "$rb_clone" "$rb_source" || exit 1
    source_refs=$("$real_git" -C "$rb_source" show-ref) || exit 1
    printf 'staged source edit\n' >| "$rb_source/PKGBUILD"
    "$real_git" -C "$rb_source" add PKGBUILD || exit 1
    cp "$rb_source/.git/index" "$rb_dir/source.index" || exit 1
    printf 'unstaged source edit\n' >| "$rb_source/PKGBUILD"
    printf 'previous fetch\n' >| "$rb_source/.git/FETCH_HEAD"
    cat > "$rb_dir/bin/git" << EOF
#!/bin/bash
args=("\$@")
if [[ "\${args[0]:-}" == "-C" ]]; then
    args=("\${args[@]:2}")
fi
if [[ "\${args[0]:-}" == "add" ]]; then
    exit 1
fi
exec "$real_git" "\$@"
EOF
    chmod +x "$rb_dir/bin/git"
    if (
        cd "$rb_source" || exit 1
        export GIT_DIR="$rb_source/.git" GIT_WORK_TREE="$rb_source" GIT_INDEX_FILE="$rb_source/.git/index"
        export GIT_COMMON_DIR="$GIT_DIR" GIT_OBJECT_DIRECTORY="$GIT_DIR/objects"
        PATH="$rb_dir/bin:$clean_path" dry_run=0 deploy_to_aur demopkg
    ) >"$rb_dir/add.out" 2>"$rb_dir/add.err" || ! grep -Fq 'Failed to stage files for commit' "$rb_dir/add.err"; then
        echo "deploy from the source hook did not report the forced staging failure"
        cat "$rb_dir/add.err"
        exit 1
    fi
    if [[ "$("$real_git" -C "$rb_source" show-ref)" != "$source_refs" ||
          "$(<"$rb_source/.git/FETCH_HEAD")" != 'previous fetch' ||
          "$(<"$rb_source/PKGBUILD")" != 'unstaged source edit' ]] ||
        ! cmp -s "$rb_source/.git/index" "$rb_dir/source.index"; then
        echo "staging recovery changed the source checkout"
        exit 1
    fi
    if [[ -e "$rb_clone/new.install" ]] || [[ ! -f "$rb_clone/old.install" ]] \
        || ! grep -F -q 'pkgver=1.0.0' "$rb_clone/PKGBUILD" \
        || [[ -n "$("$real_git" -C "$rb_clone" status --porcelain)" ]]; then
        echo "failed git add left clone dirty or leaked new.install / dropped old.install"
        "$real_git" -C "$rb_clone" status --porcelain
        exit 1
    fi

    # Case 2b: a git rm that edits old.install and then fails rolls back the copies, drops
    # new.install and keeps the edit, since a stale file git rm refused keeps its edits.
    rb_head=$("$real_git" -C "$rb_clone" rev-parse HEAD) || exit 1
    rb_head_pkgbuild=$("$real_git" -C "$rb_clone" show HEAD:PKGBUILD) || exit 1
    rb_head_srcinfo=$("$real_git" -C "$rb_clone" show HEAD:.SRCINFO) || exit 1
    rb_tmp="$rb_dir/rm-tmp"
    mkdir -p "$rb_tmp" || exit 1
    cat > "$rb_dir/bin/git" << EOF
#!/bin/bash
args=("\$@")
if [[ "\${args[0]:-}" == "-C" ]]; then
    args=("\${args[@]:2}")
fi
if [[ "\${args[0]:-}" == "rm" ]]; then
    printf 'hand edit\n' >> "$rb_clone/old.install"
    exit 1
fi
exec "$real_git" "\$@"
EOF
    chmod +x "$rb_dir/bin/git"
    if PATH="$rb_dir/bin:$clean_path" TMPDIR="$rb_tmp" dry_run=0 deploy_to_aur demopkg >"$rb_dir/rm.out" 2>"$rb_dir/rm.err"; then
        echo "deploy_to_aur succeeded when git rm old.install failed"
        exit 1
    fi
    if ! grep -Fq "Failed to remove old.install from $rb_clone" "$rb_dir/rm.err"; then
        echo "failed git rm did not report the removal failure"
        cat "$rb_dir/rm.err"
        exit 1
    fi
    if [[ "$("$real_git" -C "$rb_clone" rev-parse HEAD)" != "$rb_head" ]] \
        || [[ "$(<"$rb_clone/PKGBUILD")" != "$rb_head_pkgbuild" ]] \
        || [[ "$(<"$rb_clone/.SRCINFO")" != "$rb_head_srcinfo" ]] \
        || [[ -e "$rb_clone/new.install" ]]; then
        echo "failed git rm moved HEAD, left the new PKGBUILD/.SRCINFO or leaked new.install"
        "$real_git" -C "$rb_clone" status --porcelain
        exit 1
    fi
    if [[ "$(tail -n 1 "$rb_clone/old.install")" != 'hand edit' ]] \
        || [[ "$("$real_git" -C "$rb_clone" status --porcelain)" != ' M old.install' ]]; then
        echo "failed git rm did not keep the edit to old.install as the only change"
        "$real_git" -C "$rb_clone" status --porcelain
        exit 1
    fi
    if compgen -G "$rb_tmp/aurgen-deploy-index.*" >/dev/null; then
        echo "failed git rm left the deploy index behind"
        exit 1
    fi

    # Case 3: unborn HEAD preserves pre-existing untracked notes.txt while rolling back copied/staged files.
    unborn_clone="$rb_dir/repo/unbornpkg"
    "$real_git" init -q "$unborn_clone" || exit 1
    "$real_git" -C "$unborn_clone" config user.name "Tester" || exit 1
    "$real_git" -C "$unborn_clone" config user.email "tester@example.com" || exit 1
    "$real_git" -C "$unborn_clone" config commit.gpgsign false || exit 1
    printf 'keep-me\n' > "$unborn_clone/notes.txt"
    cat > "$rb_dir/bin/git" << EOF
#!/bin/bash
args=("\$@")
if [[ "\${args[0]:-}" == "-C" ]]; then
    args=("\${args[@]:2}")
fi
if [[ "\${args[0]:-}" == "commit" ]]; then
    exit 1
fi
exec "$real_git" "\$@"
EOF
    chmod +x "$rb_dir/bin/git"
    printf 'pkgver=2.0.0\n' >| "$PKGBUILD"
    printf 'pkgbase = unbornpkg\n\tpkgver = 2.0.0\n\tpkgrel = 1\n' >| "$SRCINFO"
    if PATH="$rb_dir/bin:$clean_path" dry_run=0 deploy_to_aur unbornpkg >"$rb_dir/unborn.out" 2>"$rb_dir/unborn.err"; then
        echo "deploy_to_aur succeeded when git commit failed on unborn HEAD"
        exit 1
    fi
    if [[ ! -f "$unborn_clone/notes.txt" ]] || ! grep -Fxq 'keep-me' "$unborn_clone/notes.txt"; then
        echo "unborn HEAD rollback deleted or altered pre-existing notes.txt"
        exit 1
    fi
    if [[ -e "$unborn_clone/PKGBUILD" || -e "$unborn_clone/.SRCINFO" ]] \
        || [[ -n "$("$real_git" -C "$unborn_clone" ls-files)" ]]; then
        echo "unborn HEAD rollback left copied or staged files behind"
        ls -la "$unborn_clone"
        "$real_git" -C "$unborn_clone" ls-files
        exit 1
    fi
) || exit 1

# aurgen aur-deploy --rollback safely previews and reverts unpushed commits and dirty files
# back to origin's master, leaves pushed history intact, and refuses history rewrites without
# an @{u} that matches origin's master.
(
    real_git=""
    for d in /usr/local/bin /usr/bin /bin; do
        if [[ -x "$d/git" ]]; then
            real_git="$d/git"
            break
        fi
    done
    [[ -x "$real_git" ]] || { echo "real git binary not found"; exit 1; }
    clean_path="$(printf '%s' "$PATH" | tr ':' '\n' | grep -Fxv "$stub" | paste -sd: -)"

    rbt_dir="$tmp/cli-rollback"
    rbt_remote="$rbt_dir/upstream.git"
    rbt_seed="$rbt_dir/seed"
    rbt_proj="$rbt_dir/proj"
    rbt_repo_dir="$rbt_dir/aur-repos"
    rbt_clone="$rbt_repo_dir/rbtpkg"
    mkdir -p "$rbt_repo_dir"

    "$real_git" init -q --bare -b master "$rbt_remote" || exit 1
    "$real_git" init -q -b master "$rbt_seed" || exit 1
    "$real_git" -C "$rbt_seed" config user.name "Tester" || exit 1
    "$real_git" -C "$rbt_seed" config user.email "tester@example.com" || exit 1
    "$real_git" -C "$rbt_seed" config commit.gpgsign false || exit 1
    printf 'pkgver=1.0.0\n' > "$rbt_seed/PKGBUILD"
    printf 'pkgbase = rbtpkg\n\tpkgver = 1.0.0\n' > "$rbt_seed/.SRCINFO"
    "$real_git" -C "$rbt_seed" add PKGBUILD .SRCINFO || exit 1
    "$real_git" -C "$rbt_seed" commit -q -m "Upstream v1.0.0" || exit 1
    "$real_git" -C "$rbt_seed" remote add origin "$rbt_remote" || exit 1
    "$real_git" -C "$rbt_seed" push -q -u origin master || exit 1
    pushed_sha="$("$real_git" -C "$rbt_seed" rev-parse HEAD)"

    "$real_git" clone -q "$rbt_remote" "$rbt_clone" || exit 1
    "$real_git" -C "$rbt_clone" config user.name "Tester" || exit 1
    "$real_git" -C "$rbt_clone" config user.email "tester@example.com" || exit 1
    "$real_git" -C "$rbt_clone" config commit.gpgsign false || exit 1

    # Add unpushed local commit + dirty tracked modification + untracked file.
    printf 'pkgver=1.1.0\n' > "$rbt_clone/PKGBUILD"
    printf 'pkgbase = rbtpkg\n\tpkgver = 1.1.0\n' > "$rbt_clone/.SRCINFO"
    "$real_git" -C "$rbt_clone" add PKGBUILD .SRCINFO || exit 1
    "$real_git" -C "$rbt_clone" commit -q -m "Unpushed v1.1.0" || exit 1
    unpushed_sha="$("$real_git" -C "$rbt_clone" rev-parse HEAD)"
    printf 'dirty\n' >> "$rbt_clone/PKGBUILD"
    printf 'untracked\n' > "$rbt_clone/stray.txt"

    "$real_git" clone -q "$rbt_remote" "$rbt_proj" || exit 1
    "$real_git" -C "$rbt_proj" remote set-url origin "https://github.com/example/rbtpkg.git" || exit 1
    mkdir -p "$rbt_proj/aur"
    cat > "$rbt_proj/aur/aurgen.install.yaml" << EOF
aur_integration:
  aur_repo_dir: $rbt_repo_dir
  auto_push: false
EOF

    # 1. --dry-run previews planned rollback without mutating HEAD or clone files.
    if ! (cd "$rbt_proj" && PATH="$clean_path" "$ROOT/bin/aurgen" -n --dry-run aur-deploy --rollback) >"$rbt_dir/dry.out" 2>"$rbt_dir/dry.err"; then
        echo "aurgen --dry-run aur-deploy --rollback failed"
        cat "$rbt_dir/dry.err"
        exit 1
    fi
    grep -Fq "Would reset 1 unpushed commit(s)" "$rbt_dir/dry.out" || { echo "dry-run missing unpushed count"; cat "$rbt_dir/dry.out"; exit 1; }
    grep -Fq "Would discard uncommitted changes and untracked files" "$rbt_dir/dry.out" || { echo "dry-run missing dirty summary"; cat "$rbt_dir/dry.out"; exit 1; }
    [[ "$("$real_git" -C "$rbt_clone" rev-parse HEAD)" == "$unpushed_sha" ]] || { echo "dry-run moved HEAD"; exit 1; }
    [[ -f "$rbt_clone/stray.txt" ]] || { echo "dry-run removed untracked file"; exit 1; }

    # 2. Rollback resets only the AUR clone when hook variables point at the source.
    "$real_git" -C "$rbt_proj" add aur/aurgen.install.yaml || exit 1
    "$real_git" -C "$rbt_proj" -c user.name=Tester -c user.email=tester@example.com \
        -c commit.gpgsign=false commit -qm "Source configuration" || exit 1
    source_sha="$("$real_git" -C "$rbt_proj" rev-parse HEAD)" || exit 1
    printf 'staged source edit\n' > "$rbt_proj/PKGBUILD"
    "$real_git" -C "$rbt_proj" add PKGBUILD || exit 1
    printf 'unstaged source edit\n' > "$rbt_proj/PKGBUILD"
    printf 'keep\n' > "$rbt_proj/keep.txt"
    if ! (
        cd "$rbt_proj" || exit 1
        export GIT_DIR="$rbt_proj/.git" GIT_WORK_TREE="$rbt_proj" GIT_INDEX_FILE="$rbt_proj/.git/index"
        export GIT_COMMON_DIR="$rbt_proj/.git" GIT_OBJECT_DIRECTORY="$rbt_proj/.git/objects"
        PATH="$clean_path" "$ROOT/bin/aurgen" -n aur-deploy --rollback
    ) >"$rbt_dir/rb.out" 2>"$rbt_dir/rb.err"; then
        echo "aurgen aur-deploy --rollback failed"
        cat "$rbt_dir/rb.err"
        exit 1
    fi
    if [[ "$("$real_git" -C "$rbt_proj" rev-parse HEAD)" != "$source_sha" ||
          "$("$real_git" -C "$rbt_proj" show :PKGBUILD)" != 'staged source edit' ||
          "$(<"$rbt_proj/PKGBUILD")" != 'unstaged source edit' || ! -f "$rbt_proj/keep.txt" ]]; then
        echo "rollback changed the source checkout"
        exit 1
    fi
    [[ "$("$real_git" -C "$rbt_clone" rev-parse HEAD)" == "$pushed_sha" ]] || { echo "rollback did not rewind to pushed upstream commit"; exit 1; }
    [[ -z "$("$real_git" -C "$rbt_clone" status --porcelain)" ]] || { echo "rollback left dirty/untracked files"; exit 1; }
    grep -Fxq 'pkgver=1.0.0' "$rbt_clone/PKGBUILD" || { echo "rollback did not restore pushed PKGBUILD"; exit 1; }

    # 3. Clean rollback is idempotent.
    if ! (cd "$rbt_proj" && PATH="$clean_path" "$ROOT/bin/aurgen" -n aur-deploy --rollback) >"$rbt_dir/clean.out" 2>"$rbt_dir/clean.err"; then
        echo "idempotent clean rollback failed"
        cat "$rbt_dir/clean.err"
        exit 1
    fi
    grep -Fq "nothing to roll back" "$rbt_dir/clean.out" || { echo "clean rollback missing idempotent message"; cat "$rbt_dir/clean.out"; exit 1; }

    # 4. Dirty working tree with ahead_count=0 cleans without altering HEAD.
    printf 'dirty-only\n' >> "$rbt_clone/PKGBUILD"
    printf 'tmp\n' > "$rbt_clone/dirty.txt"
    if ! (cd "$rbt_proj" && PATH="$clean_path" "$ROOT/bin/aurgen" -n aur-deploy --rollback) >"$rbt_dir/dirty.out" 2>"$rbt_dir/dirty.err"; then
        echo "dirty-only rollback failed"
        cat "$rbt_dir/dirty.err"
        exit 1
    fi
    [[ "$("$real_git" -C "$rbt_clone" rev-parse HEAD)" == "$pushed_sha" ]] || { echo "dirty-only rollback changed HEAD"; exit 1; }
    [[ -z "$("$real_git" -C "$rbt_clone" status --porcelain)" ]] || { echo "dirty-only rollback left working tree dirty"; exit 1; }

    # 4a. Another checkout publishes the clone's commit without refreshing origin/master here.
    printf 'pkgver=1.1.1\n' > "$rbt_clone/PKGBUILD"
    "$real_git" -C "$rbt_clone" add PKGBUILD || exit 1
    "$real_git" -C "$rbt_clone" commit -q -m "Published elsewhere" || exit 1
    published_sha="$("$real_git" -C "$rbt_clone" rev-parse HEAD)"
    # A push from the clone to origin's URL would refresh its origin/master; publish from the seed.
    "$real_git" -C "$rbt_seed" fetch -q "$rbt_clone" HEAD || exit 1
    "$real_git" -C "$rbt_seed" push -q origin FETCH_HEAD:master || exit 1
    [[ "$("$real_git" -C "$rbt_clone" rev-parse origin/master)" == "$pushed_sha" ]] || { echo "the clone's origin/master was refreshed before rollback"; exit 1; }
    if ! (cd "$rbt_proj" && PATH="$clean_path" "$ROOT/bin/aurgen" -n --dry-run aur-deploy --rollback) >"$rbt_dir/pub-dry.out" 2>"$rbt_dir/pub-dry.err"; then
        echo "rollback preview refused a clone whose commit is already published"
        cat "$rbt_dir/pub-dry.err"
        exit 1
    fi
    grep -Fq "nothing to roll back" "$rbt_dir/pub-dry.out" || { echo "rollback preview counted a published commit as unpushed"; cat "$rbt_dir/pub-dry.out"; exit 1; }
    if ! (cd "$rbt_proj" && PATH="$clean_path" "$ROOT/bin/aurgen" -n aur-deploy --rollback) >"$rbt_dir/pub.out" 2>"$rbt_dir/pub.err"; then
        echo "rollback refused a clone whose commit is already published"
        cat "$rbt_dir/pub.err"
        exit 1
    fi
    [[ "$("$real_git" -C "$rbt_clone" rev-parse HEAD)" == "$published_sha" ]] || { echo "rollback dropped a commit another checkout had published"; exit 1; }

    # 4b. A tracking branch that is not origin's master is refused, not used as the reset target.
    printf 'pkgver=1.1.2\n' > "$rbt_clone/PKGBUILD"
    "$real_git" -C "$rbt_clone" add PKGBUILD || exit 1
    "$real_git" -C "$rbt_clone" commit -q -m "Unpushed on a side upstream" || exit 1
    side_head="$("$real_git" -C "$rbt_clone" rev-parse HEAD)"
    "$real_git" -C "$rbt_clone" branch -q side "$pushed_sha" || exit 1
    "$real_git" -C "$rbt_clone" branch -q --set-upstream-to=side || exit 1
    if (cd "$rbt_proj" && PATH="$clean_path" "$ROOT/bin/aurgen" -n aur-deploy --rollback) >"$rbt_dir/side.out" 2>"$rbt_dir/side.err"; then
        echo "rollback accepted a tracking branch that is not origin's master"
        exit 1
    fi
    grep -Fq "does not match origin's master" "$rbt_dir/side.err" || { echo "mismatched-upstream refusal message missing"; cat "$rbt_dir/side.err"; exit 1; }
    [[ "$("$real_git" -C "$rbt_clone" rev-parse HEAD)" == "$side_head" ]] || { echo "rollback reset to a mismatched upstream"; exit 1; }
    "$real_git" -C "$rbt_clone" branch -q --set-upstream-to=origin/master || exit 1

    # 4c. An origin that cannot be read leaves the commits in place.
    if (cd "$rbt_proj" && GIT_ALLOW_PROTOCOL=none PATH="$clean_path" "$ROOT/bin/aurgen" -n aur-deploy --rollback) >"$rbt_dir/offline.out" 2>"$rbt_dir/offline.err"; then
        echo "rollback accepted an origin it could not read"
        exit 1
    fi
    grep -Fq "Cannot read master from origin" "$rbt_dir/offline.err" || { echo "unverifiable-upstream refusal message missing"; cat "$rbt_dir/offline.err"; exit 1; }
    [[ "$("$real_git" -C "$rbt_clone" rev-parse HEAD)" == "$side_head" ]] || { echo "rollback reset without reading origin"; exit 1; }

    # 4d. A co-maintainer push the clone has not fetched: the preview counts against the cached ref.
    co_sha="$("$real_git" -C "$rbt_seed" commit-tree "${published_sha}^{tree}" -p "$published_sha" -m "Co-maintainer push")" || exit 1
    "$real_git" -C "$rbt_seed" push -q origin "$co_sha:refs/heads/master" || exit 1
    "$real_git" -C "$rbt_clone" cat-file -e "${co_sha}^{commit}" 2>/dev/null && { echo "the clone already holds the co-maintainer commit"; exit 1; }
    printf 'dirty\n' >> "$rbt_clone/PKGBUILD"
    if ! (cd "$rbt_proj" && PATH="$clean_path" "$ROOT/bin/aurgen" -n --dry-run aur-deploy --rollback) >"$rbt_dir/unfetched-dry.out" 2>"$rbt_dir/unfetched-dry.err"; then
        echo "rollback preview failed when origin had unfetched commits"
        cat "$rbt_dir/unfetched-dry.err"
        exit 1
    fi
    grep -Fq "Would reset 1 unpushed commit(s)" "$rbt_dir/unfetched-dry.out" || { echo "unfetched preview missing unpushed count"; cat "$rbt_dir/unfetched-dry.out"; exit 1; }
    grep -Fq "Would discard uncommitted changes" "$rbt_dir/unfetched-dry.out" || { echo "unfetched preview missing dirty summary"; cat "$rbt_dir/unfetched-dry.out"; exit 1; }
    grep -Fq "not yet fetched" "$rbt_dir/unfetched-dry.out" "$rbt_dir/unfetched-dry.err" || { echo "unfetched preview did not warn about unfetched commits"; cat "$rbt_dir/unfetched-dry.err"; exit 1; }
    [[ "$("$real_git" -C "$rbt_clone" rev-parse HEAD)" == "$side_head" ]] || { echo "unfetched preview moved HEAD"; exit 1; }
    [[ "$("$real_git" -C "$rbt_clone" rev-parse origin/master)" == "$published_sha" ]] || { echo "unfetched preview wrote origin/master"; exit 1; }
    # The real rollback refreshes origin's master and resets to it, keeping the co-maintainer commit.
    # Its fetch ignores the clone's refmaps, tag fetching and pruning settings: it fetches no remote
    # tag, writes no other mapped ref and prunes no ref or tag the clone already had.
    "$real_git" -C "$rbt_seed" tag remote-tag "$co_sha" || exit 1
    "$real_git" -C "$rbt_seed" push -q origin remote-tag || exit 1
    "$real_git" -C "$rbt_clone" tag local-tag "$pushed_sha" || exit 1
    "$real_git" -C "$rbt_clone" update-ref refs/remotes/origin/gone "$pushed_sha" || exit 1
    "$real_git" -C "$rbt_clone" config fetch.prune true || exit 1
    "$real_git" -C "$rbt_clone" config fetch.pruneTags true || exit 1
    "$real_git" -C "$rbt_clone" config remote.origin.tagOpt --tags || exit 1
    "$real_git" -C "$rbt_clone" config --add remote.origin.fetch "+refs/heads/master:refs/extra/master" || exit 1
    rbt_other_refs() {
        "$real_git" -C "$rbt_clone" for-each-ref --format='%(refname) %(if)%(symref)%(then)-> %(symref)%(else)%(objectname)%(end)' \
            | grep -Ev '^refs/(heads/master|heads/side|remotes/origin/master) '
    }
    rbt_refs_before="$(rbt_other_refs)"
    if ! (cd "$rbt_proj" && PATH="$clean_path" "$ROOT/bin/aurgen" -n aur-deploy --rollback) >"$rbt_dir/unfetched.out" 2>"$rbt_dir/unfetched.err"; then
        echo "rollback failed when origin had unfetched commits"
        cat "$rbt_dir/unfetched.err"
        exit 1
    fi
    [[ "$("$real_git" -C "$rbt_clone" rev-parse HEAD)" == "$co_sha" ]] || { echo "rollback did not reset to origin's refreshed master"; exit 1; }
    [[ "$("$real_git" -C "$rbt_clone" rev-parse origin/master)" == "$co_sha" ]] || { echo "rollback did not refresh origin/master"; exit 1; }
    rbt_refs_after="$(rbt_other_refs)"
    if [[ "$rbt_refs_after" != "$rbt_refs_before" ]]; then
        echo "rollback fetched, wrote or pruned refs besides origin/master"
        printf 'before:\n%s\nafter:\n%s\n' "$rbt_refs_before" "$rbt_refs_after"
        exit 1
    fi
    [[ -z "$("$real_git" -C "$rbt_clone" status --porcelain)" ]] || { echo "unfetched rollback left working tree dirty"; exit 1; }

    # 4e. An unreadable origin with HEAD behind the cached origin/master still discards uncommitted
    # changes only: HEAD stays put instead of moving to the cached ref.
    [[ "$("$real_git" -C "$rbt_clone" rev-parse origin/master)" == "$co_sha" ]] || { echo "offline cleanup setup: origin/master is not the co-maintainer commit"; exit 1; }
    "$real_git" -C "$rbt_clone" reset -q --hard "$published_sha" || exit 1
    [[ "$("$real_git" -C "$rbt_clone" rev-parse HEAD)" == "$published_sha" && "$published_sha" != "$co_sha" ]] || { echo "offline cleanup setup: HEAD is not behind origin/master"; exit 1; }
    printf 'offline-dirty\n' >> "$rbt_clone/PKGBUILD"
    printf 'offline\n' > "$rbt_clone/offline-stray.txt"
    offline_pkgbuild="$(<"$rbt_clone/PKGBUILD")"
    if ! (cd "$rbt_proj" && GIT_ALLOW_PROTOCOL=none PATH="$clean_path" "$ROOT/bin/aurgen" -n --dry-run aur-deploy --rollback) >"$rbt_dir/offline-dirty-dry.out" 2>"$rbt_dir/offline-dirty-dry.err"; then
        echo "offline rollback preview of uncommitted changes failed"
        cat "$rbt_dir/offline-dirty-dry.err"
        exit 1
    fi
    grep -Fq "only uncommitted changes can be rolled back" "$rbt_dir/offline-dirty-dry.out" "$rbt_dir/offline-dirty-dry.err" || { echo "offline preview did not warn about the unreadable origin"; cat "$rbt_dir/offline-dirty-dry.err"; exit 1; }
    grep -Fq "Would discard uncommitted changes and untracked files" "$rbt_dir/offline-dirty-dry.out" || { echo "offline preview missing dirty summary"; cat "$rbt_dir/offline-dirty-dry.out"; exit 1; }
    grep -Fq "offline-stray.txt" "$rbt_dir/offline-dirty-dry.out" || { echo "offline preview did not list the untracked file"; cat "$rbt_dir/offline-dirty-dry.out"; exit 1; }
    if grep -Fq "unpushed commit(s)" "$rbt_dir/offline-dirty-dry.out"; then
        echo "offline preview planned a history reset"
        cat "$rbt_dir/offline-dirty-dry.out"
        exit 1
    fi
    [[ "$("$real_git" -C "$rbt_clone" rev-parse HEAD)" == "$published_sha" ]] || { echo "offline preview moved HEAD"; exit 1; }
    [[ "$(<"$rbt_clone/PKGBUILD")" == "$offline_pkgbuild" ]] || { echo "offline preview reverted PKGBUILD"; exit 1; }
    [[ -f "$rbt_clone/offline-stray.txt" ]] || { echo "offline preview removed the untracked file"; exit 1; }
    if ! (cd "$rbt_proj" && GIT_ALLOW_PROTOCOL=none PATH="$clean_path" "$ROOT/bin/aurgen" -n aur-deploy --rollback) >"$rbt_dir/offline-dirty.out" 2>"$rbt_dir/offline-dirty.err"; then
        echo "offline rollback of uncommitted changes failed"
        cat "$rbt_dir/offline-dirty.err"
        exit 1
    fi
    grep -Fq "only uncommitted changes can be rolled back" "$rbt_dir/offline-dirty.out" "$rbt_dir/offline-dirty.err" || { echo "offline rollback did not warn about the unreadable origin"; cat "$rbt_dir/offline-dirty.err"; exit 1; }
    [[ "$("$real_git" -C "$rbt_clone" rev-parse HEAD)" == "$published_sha" ]] || { echo "offline rollback moved HEAD"; exit 1; }
    [[ "$("$real_git" -C "$rbt_clone" rev-parse origin/master)" == "$co_sha" ]] || { echo "offline rollback changed origin/master"; exit 1; }
    [[ "$("$real_git" -C "$rbt_clone" show HEAD:PKGBUILD)" == "$(<"$rbt_clone/PKGBUILD")" ]] || { echo "offline rollback did not restore PKGBUILD"; exit 1; }
    [[ ! -e "$rbt_clone/offline-stray.txt" ]] || { echo "offline rollback left the untracked file"; exit 1; }
    [[ -z "$("$real_git" -C "$rbt_clone" status --porcelain)" ]] || { echo "offline rollback left working tree dirty"; exit 1; }

    # 5. Missing upstream tracking branch (@{u}) refuses history rollback clearly and keeps commits/files untouched.
    "$real_git" -C "$rbt_clone" branch --unset-upstream || exit 1
    printf 'pkgver=1.2.0\n' > "$rbt_clone/PKGBUILD"
    "$real_git" -C "$rbt_clone" add PKGBUILD || exit 1
    "$real_git" -C "$rbt_clone" commit -q -m "Local untracked branch commit" || exit 1
    no_up_sha="$("$real_git" -C "$rbt_clone" rev-parse HEAD)"
    if (cd "$rbt_proj" && PATH="$clean_path" "$ROOT/bin/aurgen" -n aur-deploy --rollback) >"$rbt_dir/noup.out" 2>"$rbt_dir/noup.err"; then
        echo "rollback unexpectedly succeeded without upstream tracking branch"
        exit 1
    fi
    grep -Fq "No valid upstream tracking branch" "$rbt_dir/noup.err" || { echo "missing-upstream refusal message missing"; cat "$rbt_dir/noup.err"; exit 1; }
    [[ "$("$real_git" -C "$rbt_clone" rev-parse HEAD)" == "$no_up_sha" ]] || { echo "rollback altered HEAD without @{u}"; exit 1; }

    # 6. Missing AUR clone exits non-zero clearly.
    rm -rf "$rbt_clone"
    if (cd "$rbt_proj" && PATH="$clean_path" "$ROOT/bin/aurgen" -n aur-deploy --rollback) >"$rbt_dir/missing.out" 2>"$rbt_dir/missing.err"; then
        echo "rollback unexpectedly succeeded for missing clone"
        exit 1
    fi
    grep -Fq "AUR repository does not exist" "$rbt_dir/missing.err" || { echo "missing clone message missing"; cat "$rbt_dir/missing.err"; exit 1; }
) || exit 1

# A non-ASCII install file name is the active scriptlet, not a stale one.
(
    real_git=""
    for d in /usr/local/bin /usr/bin /bin; do
        [[ -x "$d/git" ]] && { real_git="$d/git"; break; }
    done
    [[ -x "$real_git" ]] || { echo "real git binary not found"; exit 1; }
    PATH="${real_git%/*}:$PATH"
    nonascii_clone="$tmp/nonascii-clone"
    git init -q "$nonascii_clone" || exit 1
    printf 'post_install() { :; }\n' > "$nonascii_clone/çevir.install"
    printf 'post_install() { :; }\n' > "$nonascii_clone/old.install"
    git -C "$nonascii_clone" add -A || exit 1
    git -C "$nonascii_clone" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init || exit 1
    stale_out="$(aur_stale_install_files "$nonascii_clone" "çevir.install")" || { echo "aur_stale_install_files failed on a non-ASCII name"; exit 1; }
    if [[ "$stale_out" != "old.install" ]]; then
        echo "non-ASCII active install file reported as stale: [$stale_out]"
        exit 1
    fi

    # A changelog, in any section, keeps its .install file; a source keeps the name makepkg
    # looks up (its download alias), not the path after "::".
    for name in notes.install split-notes.install alias.install target.install; do
        printf 'notes\n' > "$nonascii_clone/$name"
    done
    git -C "$nonascii_clone" add -A || exit 1
    git -C "$nonascii_clone" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m notes || exit 1
    printf '%s\n' 'pkgbase = demopkg' $'\tchangelog = notes.install' $'\tsource = alias.install::target.install' \
        '' 'pkgname = demopkg' '' 'pkgname = demopkg-docs' $'\tchangelog = split-notes.install' > "$tmp/changelog.SRCINFO"
    stale_out="$(aur_stale_install_files "$nonascii_clone" "çevir.install" "$tmp/changelog.SRCINFO" | LC_ALL=C sort | tr '\n' ' ')" \
        || { echo "aur_stale_install_files failed with changelog entries"; exit 1; }
    if [[ "$stale_out" != "old.install target.install " ]]; then
        echo "a referenced changelog or aliased source was reported as stale, or the alias target kept: [$stale_out]"
        exit 1
    fi
) || exit 1
