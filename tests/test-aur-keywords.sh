#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aur_integration.keywords: aur-push runs ssh set-keywords after a push, and with nothing to
# push only when the RPC Keywords differ. Without the key no set-keywords call is made.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-aur-keywords.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
unset GIT_SSH_COMMAND RELEASE AURGEN_LIB_DIR AURGEN_LOG AURGEN_ERROR_LOG

fail() {
    echo "FAIL: $1"
    local name
    for name in "${@:2}"; do
        [[ -f "$tmp/$name.out" ]] && { echo "--- $name stdout ---"; cat "$tmp/$name.out"; }
        [[ -f "$tmp/$name.err" ]] && { echo "--- $name stderr ---"; cat "$tmp/$name.err"; }
    done
    [[ -f "$SSH_LOG" ]] && { echo "--- ssh log ---"; cat "$SSH_LOG"; }
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub"
# ssh: resolve -G for the push-destination check, serve git's transport (core.sshCommand
# with ssh_key), log every other argv and exit SSH_RC.
cat > "$stub/ssh" <<'EOF'
#!/bin/bash
if [[ "$1" == -G ]]; then
    host="${*: -1}"
    printf 'user %s\nhostname %s\n' "${host%@*}" "${host#*@}"
    exit 0
fi
cmd="${*: -1}"
case "$cmd" in
    "git-receive-pack '/demopkg.git'"|"git-upload-pack '/demopkg.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
esac
printf 'ssh %s\n' "$*" >> "$SSH_LOG"
[[ "${SSH_RC:-0}" == 0 ]] || echo "set-keywords: permission denied" >&2
exit "${SSH_RC:-0}"
EOF
# curl: print CURL_BODY, or fail when it is empty.
cat > "$stub/curl" <<'EOF'
#!/bin/bash
[[ -n "${CURL_BODY:-}" ]] || exit 22
printf '%s\n' "$CURL_BODY"
EOF
# git's own transport: the AUR SSH URL is served from the local bare repository.
cat > "$stub/aur-ssh" <<'EOF'
#!/bin/bash
cmd="${*: -1}"
case "$cmd" in
    "git-receive-pack '/demopkg.git'"|"git-upload-pack '/demopkg.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
esac
exit 1
EOF
printf '#!/bin/bash\nexit 1\n' > "$stub/gh"
chmod +x "$stub/ssh" "$stub/curl" "$stub/aur-ssh" "$stub/gh"
export PATH="$stub:$PATH" SSH_LOG="$tmp/ssh.log"

repo="$tmp/repo"
upstream="$tmp/upstream.git"
clone="$XDG_DATA_HOME/aurgen/aur/demopkg"
mkdir -p "$repo/aur" "$(dirname "$clone")"
git init -q -b main "$repo"
git -C "$repo" remote add origin "https://github.com/example/demopkg.git"
printf 'pkgbase = demopkg\n\tpkgver = 1.0.0\n\tpkgrel = 1\npkgname = demopkg\n' > "$repo/aur/.SRCINFO"
git init -q --bare -b master "$upstream"
git init -q -b master "$clone"
git -C "$clone" config user.email "t@example.com"
git -C "$clone" config user.name "t"
printf 'pkgname=demopkg\npkgver=1.0.0\npkgrel=1\n' > "$clone/PKGBUILD"
cp "$repo/aur/.SRCINFO" "$clone/.SRCINFO"
git -C "$clone" add PKGBUILD .SRCINFO
git -C "$clone" commit -q -m "initial demopkg"
git -C "$clone" remote add origin "ssh://aur@aur.archlinux.org/demopkg.git"
export GIT_SSH="$stub/aur-ssh" GIT_SSH_VARIANT=simple AUR_FAKE_REMOTE="$upstream"
export GIT_ALLOW_PROTOCOL=file:ssh GIT_TERMINAL_PROMPT=0

# Usage: write_config [keywords-line]
write_config() {
    printf 'package:\n  name: demopkg\naur_integration:\n  validate_before_push: false\n' > "$repo/aur/aurgen.install.yaml"
    [[ -z "${1:-}" ]] || printf '  %s\n' "$1" >> "$repo/aur/aurgen.install.yaml"
}

# Usage: run <name> <aurgen args...>; stdout and stderr go to $tmp/<name>.out and .err.
run() {
    local name="$1"
    shift
    : > "$SSH_LOG"
    (cd "$repo" && "$ROOT/bin/aurgen" -n "$@") >|"$tmp/$name.out" 2>|"$tmp/$name.err"
}

# Add a commit to the clone so aur-push has something to push.
pending_commit() {
    git -C "$clone" commit -q --allow-empty -m "pending $1"
}

set_keywords_calls() {
    grep -c ' set-keywords ' "$SSH_LOG"
}

expected="ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes aur@aur.archlinux.org set-keywords demopkg packaging aur"

# A pushing aur-push sets the lowercased, de-duplicated keywords once.
write_config 'keywords: [Packaging, aur, aur]'
run push aur-push || fail "aur-push with keywords failed" push
[[ "$(git -C "$upstream" rev-parse master)" == "$(git -C "$clone" rev-parse HEAD)" ]] || fail "aur-push did not push" push
[[ "$(set_keywords_calls)" == 1 ]] || fail "a pushing aur-push did not call set-keywords exactly once" push
grep -Fxq "$expected" "$SSH_LOG" || fail "set-keywords argv is not: $expected" push

# Without the key a push makes no set-keywords call.
write_config
pending_commit no-key
run push-nokey aur-push || fail "aur-push without keywords failed" push-nokey
[[ "$(git -C "$upstream" rev-parse master)" == "$(git -C "$clone" rev-parse HEAD)" ]] || fail "aur-push without keywords did not push" push-nokey
[[ ! -s "$SSH_LOG" ]] || fail "aur-push without keywords called ssh" push-nokey
grep -Eq 'AUR keywords|set-keywords' "$tmp/push-nokey.out" "$tmp/push-nokey.err" && fail "aur-push without keywords mentioned keywords" push-nokey

# A dry run names the keywords and calls nothing.
write_config 'keywords: [Packaging, aur, aur]'
pending_commit dry-run
run dry-run --dry-run aur-push || fail "--dry-run aur-push failed" dry-run
[[ ! -s "$SSH_LOG" ]] || fail "--dry-run aur-push called ssh" dry-run
grep -Fq 'would set AUR keywords: packaging aur' "$tmp/dry-run.out" || fail "--dry-run aur-push did not print the keywords it would set" dry-run
run push-pending aur-push || fail "aur-push of the pending commit failed" push-pending

# Nothing to push: a matching RPC Keywords set makes no call, a different one makes one.
export CURL_BODY='{"resultcount":1,"results":[{"Version":"1.0.0-1","Keywords":["aur","packaging"]}]}'
run same aur-push || fail "aur-push with nothing to push failed" same
grep -Fq 'Nothing to push' "$tmp/same.out" || fail "aur-push did not report Nothing to push" same
[[ ! -s "$SSH_LOG" ]] || fail "matching RPC keywords still called ssh" same
export CURL_BODY='{"resultcount":1,"results":[{"Version":"1.0.0-1","Keywords":["old"]}]}'
run differ aur-push || fail "aur-push with different RPC keywords failed" differ
[[ "$(set_keywords_calls)" == 1 ]] || fail "different RPC keywords did not call set-keywords once" differ
grep -Fxq "$expected" "$SSH_LOG" || fail "set-keywords argv is not: $expected" differ
# An unpublished package or an unavailable RPC skips the call.
export CURL_BODY='{"resultcount":0,"results":[]}'
run unpublished aur-push || fail "aur-push of an unpublished package failed" unpublished
[[ ! -s "$SSH_LOG" ]] || fail "an unpublished package called set-keywords" unpublished
export CURL_BODY=''
run no-rpc aur-push || fail "aur-push without the RPC failed" no-rpc
[[ ! -s "$SSH_LOG" ]] || fail "an unavailable RPC called set-keywords" no-rpc

# A failed set-keywords is a warning naming the manual command; the push still succeeds,
# and --json keeps its document on stdout with the warning on stderr.
export SSH_RC=1
pending_commit ssh-fail
run ssh-fail aur-push || fail "a failed set-keywords changed the exit status" ssh-fail
grep -Fq 'ssh aur@aur.archlinux.org set-keywords demopkg packaging aur' "$tmp/ssh-fail.out" || fail "the warning does not name the manual command" ssh-fail
# A release build (DEBUG_LEVEL=0) exits on the ERR trap that development builds only report.
grep -Fq '[FATAL]' "$tmp/ssh-fail.out" "$tmp/ssh-fail.err" && fail "a failed set-keywords tripped the ERR trap" ssh-fail
pending_commit ssh-fail-json
run ssh-fail-json --json aur-push || fail "a failed set-keywords changed the --json exit status" ssh-fail-json
grep -Fq 'ssh aur@aur.archlinux.org set-keywords demopkg' "$tmp/ssh-fail-json.err" || fail "--json did not put the warning on stderr" ssh-fail-json
python3 - "$tmp/ssh-fail-json.out" <<'PY' || fail "--json document changed after a failed set-keywords" ssh-fail-json
import json, sys
text = open(sys.argv[1], encoding="utf-8").read()
lines = text.splitlines()
assert len(lines) == 1, lines
doc = json.loads(lines[0])
assert list(doc) == ["package", "commit", "pushed", "dry_run"], doc
assert doc["package"] == "demopkg" and doc["pushed"] is True and doc["dry_run"] is False, doc
PY
unset SSH_RC

# ssh_key is applied as for list-repos.
printf 'key\n' > "$tmp/aur-key"
write_config 'keywords: Packaging, aur aur'
printf '  ssh_key: %s\n' "$tmp/aur-key" >> "$repo/aur/aurgen.install.yaml"
pending_commit ssh-key
run ssh-key aur-push || fail "aur-push with ssh_key failed" ssh-key
grep -Fxq "ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes -i $tmp/aur-key aur@aur.archlinux.org set-keywords demopkg packaging aur" "$SSH_LOG" \
    || fail "set-keywords did not use the configured ssh_key, or the scalar form was not parsed" ssh-key

# Effective configuration reports the parsed list.
write_config 'keywords: [Packaging, aur, aur]'
run eff-json --json config show effective || fail "--json config show effective failed" eff-json
python3 - "$tmp/eff-json.out" <<'PY' || fail "--json config show effective did not report the keywords" eff-json
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["aur_integration"]["keywords"] == ["packaging", "aur"], doc["aur_integration"]
PY
run eff-text config show effective || fail "config show effective failed" eff-text
if ! grep -Fxq '  keywords:' "$tmp/eff-text.out" || ! grep -Fxq '    - packaging' "$tmp/eff-text.out"; then
    fail "config show effective did not list the keywords" eff-text
fi

# Unsafe words stop config loading before anything runs.
for bad in '"-x"' '"a;b"' '[ok, "$(id)"]'; do
    write_config "keywords: $bad"
    if run bad aur-push; then
        fail "keywords: $bad was accepted" bad
    fi
    grep -Fq 'Invalid configuration value for keywords' "$tmp/bad.err" "$tmp/bad.out" || fail "keywords: $bad did not report an invalid value" bad
    [[ ! -s "$SSH_LOG" ]] || fail "keywords: $bad still called ssh" bad
done

# An empty list leaves the AUR keywords alone.
write_config 'keywords: []'
pending_commit empty
run empty aur-push || fail "aur-push with keywords: [] failed" empty
[[ ! -s "$SSH_LOG" ]] || fail "keywords: [] called ssh" empty

echo "PASS: test-aur-keywords"
