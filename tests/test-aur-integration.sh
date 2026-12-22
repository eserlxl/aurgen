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
# The name holds -i on purpose: a temp path in the Git argv log must not read as an -i argument.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-integration.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home"
export XDG_CONFIG_HOME="$tmp/config"
export XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
stub="$tmp/bin"
mkdir -p "$stub" "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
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
chmod +x "$stub/git"
export FAKE_HEAD=0123456789abcdef0123456789abcdef01234567

export PATH="$stub:$PATH"
export GIT_ARGV_LOG="$tmp/argv"
export AURGEN_ERROR_LOG="$tmp/err.log"
export color_enabled=0
: > "$GIT_ARGV_LOG"
: > "$AURGEN_ERROR_LOG"

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/aur-integration.sh
source "$ROOT/lib/aur-integration.sh"

log() { :; }
warn() { :; }

export AUR_REPO_DIR="$tmp/aur"
export AUR_VALIDATE_BEFORE_PUSH="false"
AUR_SSH_KEY="$tmp"'/"; touch '"$tmp"'/pwned; echo "'
mkdir -p -- "$(dirname "$AUR_SSH_KEY")"
touch -- "$AUR_SSH_KEY"

expect_key_as_data() {
    local label="$1"
    local key="$2"
    local expected
    expected="core.sshCommand=ssh -o IdentitiesOnly=yes -i $(printf %q "$key")"
    if [[ -e "$tmp/pwned" ]]; then
        echo "$label: hostile ssh_key created $tmp/pwned"
        exit 1
    fi
    if ! grep -F -x -q -- "$expected" "$GIT_ARGV_LOG"; then
        echo "$label: ssh_key was not passed as one git -c argument"
        printf 'argv:\n'
        cat "$GIT_ARGV_LOG"
        exit 1
    fi
}

if ! init_aur_repo "demopkg"; then
    echo "init_aur_repo failed"
    exit 1
fi
if [[ -e "$tmp/pwned" ]]; then
    echo "init_aur_repo: hostile ssh_key created $tmp/pwned"
    exit 1
fi
if ! grep -F -x -q clone "$GIT_ARGV_LOG"; then
    echo "init_aur_repo did not run git clone"
    exit 1
fi
if grep -F -q 'core.sshCommand' "$GIT_ARGV_LOG"; then
    echo "init_aur_repo passed ssh_key to clone"
    printf 'argv:\n'
    cat "$GIT_ARGV_LOG"
    exit 1
fi

: > "$GIT_ARGV_LOG"
if ! push_to_aur "demopkg"; then
    echo "push_to_aur failed"
    exit 1
fi
expect_key_as_data "push_to_aur" "$AUR_SSH_KEY"
# The old HEAD:master refspec re-read HEAD after validation; the pinned commit is pushed.
if ! grep -F -x -q -- "$FAKE_HEAD:refs/heads/master" "$GIT_ARGV_LOG"; then
    echo "push_to_aur should push the validated commit to refs/heads/master"
    cat "$GIT_ARGV_LOG"
    exit 1
fi

PROJECT_ROOT="$tmp/project"
AUR_SSH_KEY="aur key"
mkdir -p "$PROJECT_ROOT"
: > "$PROJECT_ROOT/$AUR_SSH_KEY"
cd "$AUR_REPO_DIR/demopkg" || exit 1
: > "$GIT_ARGV_LOG"
push_to_aur "demopkg"
expect_key_as_data "push_to_aur with a relative key" "$PROJECT_ROOT/$AUR_SSH_KEY"

AUR_SSH_KEY="$tmp/missing key"
: > "$GIT_ARGV_LOG"
warn() { printf '%s\n' "$*"; }
if ! push_to_aur "demopkg" > "$tmp/missing.out" 2> "$tmp/missing.err"; then
    echo "push_to_aur with missing spaced ssh_key failed"
    cat "$tmp/missing.err"
    exit 1
fi
if grep -F -q 'core.sshCommand' "$GIT_ARGV_LOG" || grep -F -x -q -- '-i' "$GIT_ARGV_LOG"; then
    echo "missing spaced ssh_key passed -i or core.sshCommand"
    cat "$GIT_ARGV_LOG"
    exit 1
fi
if ! grep -F -q "[aur-integration] ssh_key $AUR_SSH_KEY does not exist; using the ssh configuration" "$tmp/missing.out"; then
    echo "missing spaced ssh_key did not warn"
    cat "$tmp/missing.out"
    exit 1
fi
# Pushed by commit id: HEAD:master re-read HEAD after validation.
if ! grep -F -x -q push "$GIT_ARGV_LOG" || ! grep -F -x -q -- "$FAKE_HEAD:refs/heads/master" "$GIT_ARGV_LOG"; then
    echo "missing spaced ssh_key skipped the push"
    cat "$GIT_ARGV_LOG"
    exit 1
fi

# The guides name the refspec push_to_aur runs: the validated commit to refs/heads/master, not HEAD:master.
for guide in README.md doc/USAGE.md doc/AUR-INTEGRATION.md doc/AUR-QUICK-REFERENCE.md; do
    if [[ ! -f "$ROOT/$guide" ]]; then
        printf 'SKIP: %s absent (trimmed source tree), push refspec doc row not run\n' "$guide"
        continue
    fi
    if grep -F -q -e 'git push origin HEAD:master' -e 'push goes to `HEAD:master`' \
        -e 'the push sends `HEAD`' "$ROOT/$guide"; then
        echo "$guide still describes the AUR push as HEAD:master"
        exit 1
    fi
    if ! grep -F -q 'pushes the validated commit' "$ROOT/$guide" \
        || ! grep -F -q 'git push origin <commit>:refs/heads/master' "$ROOT/$guide"; then
        echo "$guide does not say the validated commit is pushed to refs/heads/master"
        exit 1
    fi
done
