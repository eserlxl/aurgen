#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Stubbed ssh: success, permission denied, and an unknown host key.
# The configured key is passed as -i. A dry run does not call ssh.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
# The name holds -i on purpose: a temp path in the Git argv log must not read as an -i argument.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-aur-ssh-identity.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export LC_ALL=C
export HOME="$tmp/home"
export XDG_DATA_HOME="$tmp/xdg"
export XDG_CONFIG_HOME="$tmp/config"
export XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
export PROJECT_ROOT="$tmp/project"
export AUR_DIR="$PROJECT_ROOT/aur"
export AURGEN_ERROR_LOG="$tmp/err.log"
export LIB_INSTALL_DIR="$ROOT/lib"
export PKGNAME="demopkg"
export color_enabled=0
export DEBUG_LEVEL=0
export SILVER=""
export RESET=""
export YELLOW=""
export SSH_ARGV_LOG="$tmp/ssh.argv"
export GIT_ARGV_LOG="$tmp/git.argv"
export SSH_STUB_MODE="ok"

mkdir -p "$HOME" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "$AUR_DIR"
: >| "$AURGEN_ERROR_LOG"
: >| "$SSH_ARGV_LOG"
: >| "$GIT_ARGV_LOG"

stub="$tmp/bin"
mkdir -p "$stub"
cat > "$stub/ssh" << 'EOF'
#!/bin/bash
printf '%s\n' "$@" >> "$SSH_ARGV_LOG"
case "${SSH_STUB_MODE:-}" in
    ok)
        printf '%s\n' 'AUR help'
        exit 0
        ;;
    denied)
        printf '%s\n' 'aur@aur.archlinux.org: Permission denied (publickey).' >&2
        exit 255
        ;;
    hostkey)
        printf '%s\n' 'No ED25519 host key is known for aur.archlinux.org and you have requested strict checking.' 'Host key verification failed.' >&2
        exit 255
        ;;
    *)
        printf '%s\n' "unexpected ssh: ${SSH_STUB_MODE:-}" >&2
        exit 99
        ;;
esac
EOF
cat > "$stub/git" << 'EOF'
#!/bin/bash
printf '%s\n' "$@" >> "$GIT_ARGV_LOG"
# A push needs a verified AUR destination; an empty answer is no push URL at all.
if [[ "$*" == *" remote get-url --push --all origin" ]]; then
    printf '%s\n' "ssh://aur@aur.archlinux.org/demopkg.git"
fi
# A push pins HEAD to one commit and reads .SRCINFO from it; this clone has none.
if [[ "$*" == *" rev-parse --verify --quiet HEAD^{commit}" ]]; then
    printf '%s\n' "$FAKE_HEAD"
elif [[ "$*" == *" cat-file --batch-check="* ]]; then
    while IFS= read -r spec; do printf '%s missing\n' "$spec"; done
fi
exit 0
EOF
chmod +x "$stub/ssh" "$stub/git"
export FAKE_HEAD=0123456789abcdef0123456789abcdef01234567
export PATH="$stub:$PATH"

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/aur-integration.sh
source "$ROOT/lib/aur-integration.sh"
# shellcheck source=../lib/modes/aur-init.sh
source "$ROOT/lib/modes/aur-init.sh"

expect_line() {
    local file="$1"
    local line="$2"
    if ! grep -F -x -q -- "$line" "$file"; then
        echo "missing line: $line"
        cat "$file"
        exit 1
    fi
}

expect_argv() {
    local expected="$1"
    local got
    got="$(cat "$SSH_ARGV_LOG")"
    if [[ "$got" != "$expected" ]]; then
        echo "ssh arguments did not match"
        printf 'got:\n%s\n' "$got"
        exit 1
    fi
}

run_probe() {
    : >| "$SSH_ARGV_LOG"
    if ! aur_probe_ssh >|"$tmp/probe.out" 2>|"$tmp/probe.err"; then
        echo "aur_probe_ssh returned non-zero"
        cat "$tmp/probe.out"
        cat "$tmp/probe.err"
        exit 1
    fi
}

base_argv=$'-o\nBatchMode=yes\n-o\nConnectTimeout=10\n-o\nStrictHostKeyChecking=yes\naur@aur.archlinux.org\nhelp'

AUR_SSH_KEY=""
export SSH_STUB_MODE="ok"
run_probe
expect_line "$tmp/probe.out" "AUR SSH: ok"
expect_argv "$base_argv"

export SSH_STUB_MODE="denied"
run_probe
expect_line "$tmp/probe.out" "AUR SSH: permission denied: add your public key at https://aur.archlinux.org/account, or load the key into ssh-agent (ssh-add)"
expect_argv "$base_argv"

export SSH_STUB_MODE="hostkey"
run_probe
expect_line "$tmp/probe.out" "AUR SSH: host key verification failed: connect once with ssh aur@aur.archlinux.org to verify the key"
expect_argv "$base_argv"

AUR_SSH_KEY="aur key"
key="$PROJECT_ROOT/$AUR_SSH_KEY"
: >| "$key"
cd "$AUR_DIR" || exit 1
# Shared path resolution resolves relative keys against PROJECT_ROOT from any subdirectory.
resolved_key=""
expected_key=""
if ! aur_resolve_ssh_key --quiet resolved_key expected_key >|"$tmp/resolve.out" 2>|"$tmp/resolve.err"; then
    echo "aur_resolve_ssh_key --quiet failed for project-root relative key"
    exit 1
fi
if [[ "$resolved_key" != "$key" || "$expected_key" != "$key" || -s "$tmp/resolve.out" || -s "$tmp/resolve.err" ]]; then
    echo "aur_resolve_ssh_key --quiet returned unexpected values: resolved='$resolved_key' expected='$expected_key'"
    exit 1
fi
export SSH_STUB_MODE="ok"
run_probe
expect_line "$tmp/probe.out" "AUR SSH: ok"
expect_argv $'-o\nBatchMode=yes\n-o\nConnectTimeout=10\n-o\nStrictHostKeyChecking=yes\n-o\nIdentitiesOnly=yes\n-i\n'"$key"$'\naur@aur.archlinux.org\nhelp'

# A denial names the configured key and the .pub beside it, shell-quoted.
export SSH_STUB_MODE="denied"
: >| "$key.pub"
printf -v quoted_key '%q' "$key"
run_probe
expect_line "$tmp/probe.out" "AUR SSH: permission denied: add the public key in $quoted_key.pub at https://aur.archlinux.org/account, or load $quoted_key into ssh-agent (ssh-add $quoted_key)"
expect_argv $'-o\nBatchMode=yes\n-o\nConnectTimeout=10\n-o\nStrictHostKeyChecking=yes\n-o\nIdentitiesOnly=yes\n-i\n'"$key"$'\naur@aur.archlinux.org\nhelp'
# Without a .pub beside the key, the generic text is kept.
rm -f -- "$key.pub"
run_probe
expect_line "$tmp/probe.out" "AUR SSH: permission denied: add your public key at https://aur.archlinux.org/account, or load the key into ssh-agent (ssh-add)"
export SSH_STUB_MODE="ok"

# A key found only in the caller's directory must still use the SSH configuration.
mv -- "$key" "$AUR_DIR/"
resolved_key="stale"
expected_key=""
if aur_resolve_ssh_key --quiet resolved_key expected_key >|"$tmp/resolve-miss.out" 2>|"$tmp/resolve-miss.err"; then
    echo "aur_resolve_ssh_key --quiet unexpectedly succeeded for key present only under caller cwd"
    exit 1
fi
if [[ -n "$resolved_key" || "$expected_key" != "$key" || -s "$tmp/resolve-miss.out" || -s "$tmp/resolve-miss.err" ]]; then
    echo "aur_resolve_ssh_key --quiet miss returned unexpected values: resolved='$resolved_key' expected='$expected_key'"
    exit 1
fi
run_probe
expect_argv "$base_argv"
expect_line "$tmp/probe.out" "[aur-integration] ssh_key $AUR_SSH_KEY does not exist; using the ssh configuration"

# Push retains its configured fallback to ~/.ssh/config when the resolved key is missing.
export AUR_REPO_DIR="$tmp/aur-clones"
export AUR_VALIDATE_BEFORE_PUSH="false"
mkdir -p "$AUR_REPO_DIR/$PKGNAME"
: >| "$GIT_ARGV_LOG"
export dry_run=0
if ! push_to_aur "$PKGNAME" >|"$tmp/push-fallback.out" 2>|"$tmp/push-fallback.err"; then
    echo "push_to_aur failed when relative ssh_key was missing from PROJECT_ROOT"
    cat "$tmp/push-fallback.out"
    cat "$tmp/push-fallback.err"
    exit 1
fi
expect_line "$tmp/push-fallback.out" "[aur-integration] ssh_key $AUR_SSH_KEY does not exist; using the ssh configuration"
if grep -F -q 'core.sshCommand' "$GIT_ARGV_LOG" || grep -F -x -q -- '-i' "$GIT_ARGV_LOG"; then
    echo "push_to_aur passed an identity flag for a key present only under caller cwd"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
expect_line "$GIT_ARGV_LOG" "push"
# The old HEAD:master refspec re-read HEAD after validation; the pinned commit is pushed.
expect_line "$GIT_ARGV_LOG" "$FAKE_HEAD:refs/heads/master"

# A failed probe warns and aur-init still succeeds. git and ssh are stubs.
export dry_run=0
export SSH_STUB_MODE="denied"
: >| "$SSH_ARGV_LOG"
: >| "$GIT_ARGV_LOG"
if ! mode_aur_init >|"$tmp/init.out" 2>|"$tmp/init.err"; then
    echo "aur-init failed when SSH was denied"
    cat "$tmp/init.out"
    cat "$tmp/init.err"
    exit 1
fi
expect_line "$tmp/init.out" "AUR SSH: permission denied: add your public key at https://aur.archlinux.org/account, or load the key into ssh-agent (ssh-add)"
expect_argv "$base_argv"
# The warning must not end aur-init before the clone.
expect_line "$GIT_ARGV_LOG" "clone"

export dry_run=1
export SSH_STUB_MODE="unexpected"
: >| "$SSH_ARGV_LOG"
: >| "$GIT_ARGV_LOG"
# The stubbed clone left a non-Git entry, so the preview must decline it as the real run does.
# The old expectation (preview announces replacement) was wrong: without a TTY the real run declines.
collision_entry="$AUR_REPO_DIR/$PKGNAME"
if [[ ! -d "$collision_entry" || -e "$collision_entry/.git" ]]; then
    echo "test setup: expected a non-Git entry at $collision_entry"
    exit 1
fi
if mode_aur_init >|"$tmp/dry.out" 2>|"$tmp/dry.err" </dev/null \
    || ! grep -F -q "[aur-init] Not initialized: $collision_entry is not an AUR git repository" "$tmp/dry.err" \
    || grep -F -q "Dry run: would" "$tmp/dry.out" || [[ ! -d "$collision_entry" ]]; then
    echo "noninteractive dry run did not decline the non-Git collision like the real run"
    cat "$tmp/dry.out"
    cat "$tmp/dry.err"
    exit 1
fi
rm -rf -- "$collision_entry"
if ! mode_aur_init >|"$tmp/dry.out" 2>|"$tmp/dry.err"; then
    echo "dry run failed"
    cat "$tmp/dry.out"
    cat "$tmp/dry.err"
    exit 1
fi
if grep -F -q clone "$GIT_ARGV_LOG"; then
    echo "dry run called git clone"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
if [[ -s "$SSH_ARGV_LOG" ]]; then
    echo "dry run called ssh"
    cat "$SSH_ARGV_LOG"
    exit 1
fi
if ! grep -F -q "[aur-init] Dry run: would clone https://aur.archlinux.org/demopkg.git" "$tmp/dry.out"; then
    echo "dry run did not reach the clone step"
    cat "$tmp/dry.out"
    exit 1
fi
