#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# push_to_aur refuses a clone whose push URL is the anonymous https AUR URL.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d)" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

fail() {
    echo "$1"
    [[ -n "${2:-}" && -f "$2" ]] && cat "$2"
    exit 1
}

export color_enabled=0 AURGEN_ERROR_LOG="$tmp/err.log" AURGEN_LOG="$tmp/out.log"
export HOME="$tmp/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
# Only local transports and no prompts: a regressed check fails here instead of reaching the AUR.
# ssh is the GIT_SSH stub below, which serves AUR URLs from a local bare repository.
export GIT_ALLOW_PROTOCOL=file:ssh GIT_TERMINAL_PROMPT=0
mkdir -p "$HOME" "$tmp/bin"
upstream="$tmp/upstream.git"
cat > "$tmp/bin/aur-ssh" <<'EOF'
#!/bin/bash
# Stands in for ssh: record the host and command, then serve them from the local bare repository.
printf '%s\n' "$*" >> "$AUR_SSH_LOG"
case "${*: -1}" in
    "git-receive-pack "*) exec git receive-pack "$AUR_FAKE_REMOTE" ;;
    "git-upload-pack "*) exec git upload-pack "$AUR_FAKE_REMOTE" ;;
esac
exit 1
EOF
# ssh -G resolves only the alias used below; every other host resolves to itself.
cat > "$tmp/bin/ssh" <<'EOF'
#!/bin/bash
[[ "$1" == -G ]] || exit 255
host="${*: -1}"
host="${host#*@}"
case "$host" in
    aur-alias) printf 'user aur\nhostname aur.archlinux.org\n' ;;
    *) printf 'hostname %s\n' "$host" ;;
esac
EOF
chmod +x "$tmp/bin/aur-ssh" "$tmp/bin/ssh"
# GIT_SSH_COMMAND would take precedence over the stub.
unset GIT_SSH_COMMAND
export PATH="$tmp/bin:$PATH" GIT_SSH="$tmp/bin/aur-ssh" GIT_SSH_VARIANT=simple
export AUR_FAKE_REMOTE="$upstream" AUR_SSH_LOG="$tmp/ssh.log"
# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/aur-integration.sh
source "$ROOT/lib/aur-integration.sh"

export AUR_REPO_DIR="$tmp/aur"
export AUR_VALIDATE_BEFORE_PUSH=false
clone="$AUR_REPO_DIR/demo"
mkdir -p "$clone"
git -C "$clone" init -q -b master
printf 'pkgname=demo\n' > "$clone/PKGBUILD"
git -C "$clone" add PKGBUILD
git -C "$clone" -c user.email=t@example.com -c user.name=t commit -q -m init

# An https origin with no pushurl: refused before any push, with the set-url fix.
git -C "$clone" remote add origin "https://aur.archlinux.org/demo.git"
if push_to_aur demo >"$tmp/https.out" 2>"$tmp/https.err" </dev/null; then
    fail "push_to_aur accepted the anonymous https push URL"
fi
grep -Fq "remote set-url --push origin ssh://aur@aur.archlinux.org/demo.git" "$tmp/https.err" || \
    fail "push_to_aur did not name the set-url fix" "$tmp/https.err"

# The set-url fix names a clone path with a space as one shell word, and runs as printed.
spaced="$tmp/aur space/demo"
git init -q -b master "$spaced"
git -C "$spaced" remote add origin "https://aur.archlinux.org/demo.git"
if aur_check_push_destination "$spaced" demo 2>"$tmp/spaced.err"; then
    fail "the spaced clone's anonymous https push URL was accepted"
fi
fix="$(grep -F "remote set-url --push origin" "$tmp/spaced.err")"
fix="${fix#*run: }"
eval "words=($fix)"
# shellcheck disable=SC2154 # words is assigned by the eval above.
[[ "${words[1]}" == -C && "${words[2]}" == "$spaced" && "${words[3]}" == remote ]] || \
    fail "the set-url fix split the spaced clone path" "$tmp/spaced.err"
eval "$fix" || fail "the printed set-url fix failed" "$tmp/spaced.err"
[[ "$(git -C "$spaced" config --get remote.origin.pushurl)" == "ssh://aur@aur.archlinux.org/demo.git" ]] || \
    fail "the printed set-url fix did not set the AUR push URL"

git init -q --bare -b master "$upstream"
# A local path is not the AUR: the old check pushed anywhere except the https URL,
# so a publication could reach an unrelated repository.
git -C "$clone" remote set-url --push origin "$upstream"
if push_to_aur demo >"$tmp/local.out" 2>"$tmp/local.err" </dev/null; then
    fail "push_to_aur accepted a push URL that is not the AUR"
fi
grep -Fq "pushes to $upstream, which is not the AUR repository of demo" "$tmp/local.err" || \
    fail "push_to_aur did not name the wrong push URL" "$tmp/local.err"
! git -C "$upstream" rev-parse -q --verify master >/dev/null || fail "a refused push reached the local repository"

# The SSH URL of this package is pushed (the GIT_SSH stub serves it from the local bare repo).
git -C "$clone" remote set-url --push origin "ssh://aur@aur.archlinux.org/demo.git"
push_to_aur demo >"$tmp/ok.out" 2>"$tmp/ok.err" || fail "push_to_aur refused the AUR SSH push URL" "$tmp/ok.err"
[[ "$(git -C "$upstream" rev-parse master)" == "$(git -C "$clone" rev-parse HEAD)" ]] || fail "the push did not reach the push URL"
grep -Fq "aur.archlinux.org git-receive-pack '/demo.git'" "$AUR_SSH_LOG" || fail "the push did not go to the AUR host" "$AUR_SSH_LOG"

# Refuse a push for another package, or to a second destination, before anything is sent.
published="$(git -C "$upstream" rev-parse master)"
git -C "$clone" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m pending
check_refused() {
    : > "$AUR_SSH_LOG"
    if push_to_aur demo >"$tmp/refused.out" 2>"$tmp/refused.err" </dev/null; then
        fail "push_to_aur accepted $1"
    fi
    grep -Fq "$2" "$tmp/refused.err" || fail "push_to_aur did not report $1" "$tmp/refused.err"
    [[ ! -s "$AUR_SSH_LOG" ]] || fail "push_to_aur contacted a remote for $1" "$AUR_SSH_LOG"
    [[ "$(git -C "$upstream" rev-parse master)" == "$published" ]] || fail "push_to_aur published $1"
}
git -C "$clone" remote set-url --push origin "ssh://aur@aur.archlinux.org/other.git"
# An SSH login name is not a secret, so the refusal keeps it.
check_refused "another package's AUR URL" "pushes to ssh://aur@aur.archlinux.org/other.git, which is not the AUR repository of demo"
git -C "$clone" remote set-url --push origin "aur@aur.archlinux.org:other.git"
check_refused "another package's scp-style URL" "pushes to aur@aur.archlinux.org:other.git, which is not"
git -C "$clone" remote set-url --push origin "ssh://aur@aur.archlinux.org/demo.git"
git -C "$clone" config --add remote.origin.pushurl "$upstream"
check_refused "a second push URL outside the AUR" "pushes to $upstream, which is not the AUR repository of demo"
git -C "$clone" config --unset-all remote.origin.pushurl
git -C "$clone" remote set-url --push origin "other-host:demo.git"
check_refused "an alias that resolves elsewhere" "pushes to other-host:demo.git, which is not"
# Git's other SSH schemes get the same host and package checks, and a refusal keeps the login name.
for url in "git+ssh://aur@example.com/demo.git" "ssh+git://aur@example.com/demo.git" \
    "git+ssh://aur@aur.archlinux.org/other.git" "ssh+git://aur@aur.archlinux.org/other.git"; do
    git -C "$clone" remote set-url --push origin "$url"
    check_refused "$url" "pushes to $url, which is not the AUR repository of demo"
done
# Credentials in a refused push URL never reach the error output.
git -C "$clone" remote set-url --push origin "https://user:token@example.com/x.git"
check_refused "a push URL with embedded credentials" "pushes to https://example.com/x.git, which is not"
! grep -Fq "token" "$tmp/refused.err" || fail "the refusal printed the push URL's credentials" "$tmp/refused.err"
git -C "$clone" remote set-url --push origin "ssh://aur:token@example.com/x.git"
check_refused "an SSH push URL with a password" "pushes to ssh://example.com/x.git, which is not"
! grep -Fq "token" "$tmp/refused.err" || fail "the refusal printed the SSH push URL's password" "$tmp/refused.err"
# DEBUG_LEVEL=2 runs aur-push under set -x: the trace goes on, but the raw push URL stays out of it,
# whether it is set directly or comes from an insteadOf rewrite.
check_traced_refusal() {
    : > "$AUR_SSH_LOG"
    if ( set -x; push_to_aur demo ) >"$tmp/traced.out" 2>"$tmp/traced.err" </dev/null; then
        fail "push_to_aur accepted $1 under set -x"
    fi
    grep -Fq "pushes to $2, which is not" "$tmp/traced.err" || fail "push_to_aur did not report $1 under set -x" "$tmp/traced.err"
    grep -q '^+' "$tmp/traced.err" || fail "set -x did not trace push_to_aur" "$tmp/traced.err"
    ! grep -Fq "token" "$tmp/traced.out" "$tmp/traced.err" || fail "the set -x trace printed the credentials of $1" "$tmp/traced.err"
    [[ ! -s "$AUR_SSH_LOG" ]] || fail "push_to_aur contacted a remote for $1 under set -x" "$AUR_SSH_LOG"
}
git -C "$clone" remote set-url --push origin "https://user:token@example.com/x.git"
check_traced_refusal "a push URL with embedded credentials" "https://example.com/x.git"
git -C "$clone" remote set-url --push origin "ssh://aur@aur.archlinux.org/demo.git"
git -C "$clone" config "url.https://user:token@example.com/.insteadOf" "ssh://aur@aur.archlinux.org/"
check_traced_refusal "a push URL rewritten to embed credentials" "https://example.com/demo.git"
git -C "$clone" config --remove-section "url.https://user:token@example.com/"
# A rewritten URL is the one git pushes to, so it is the one checked.
git -C "$clone" remote set-url --push origin "ssh://aur@aur.archlinux.org/demo.git"
git -C "$clone" config "url.$upstream.insteadOf" "ssh://aur@aur.archlinux.org/demo.git"
check_refused "a push URL rewritten away from the AUR" "pushes to $upstream, which is not"
git -C "$clone" config --unset "url.$upstream.insteadOf"
# pushInsteadOf rewrites the fetch URL of a remote without an explicit push URL.
git -C "$clone" config --unset-all remote.origin.pushurl
git -C "$clone" config "url.$upstream.pushInsteadOf" "https://aur.archlinux.org/demo.git"
check_refused "a fetch URL rewritten for pushes away from the AUR" "pushes to $upstream, which is not"
git -C "$clone" config "url.ssh://aur@aur.archlinux.org/.pushInsteadOf" "https://aur.archlinux.org/"
git -C "$clone" config --unset "url.$upstream.pushInsteadOf"
push_to_aur demo >"$tmp/ok.out" 2>"$tmp/ok.err" || fail "push_to_aur refused a pushInsteadOf rewrite to the AUR" "$tmp/ok.err"
[[ "$(git -C "$upstream" rev-parse master)" == "$(git -C "$clone" rev-parse HEAD)" ]] || fail "the rewritten push did not arrive"
git -C "$clone" config --unset "url.ssh://aur@aur.archlinux.org/.pushInsteadOf"
git -C "$clone" remote set-url --push origin "ssh://aur@aur.archlinux.org/demo.git"
published="$(git -C "$upstream" rev-parse master)"
git -C "$clone" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m pending

# A clone whose HEAD publishes another package base is refused with optional validation off.
printf 'pkgbase = other\n\tpkgver = 1\n\tpkgrel = 1\npkgname = other\n' > "$clone/.SRCINFO"
git -C "$clone" add .SRCINFO
git -C "$clone" -c user.email=t@example.com -c user.name=t commit -q -m other
check_refused "a clone whose .SRCINFO names another package base" "publishes package base other, not the AUR package demo"
printf 'pkgbase = demo\n\tpkgver = 1\n\tpkgrel = 1\npkgname = demo\n' > "$clone/.SRCINFO"
git -C "$clone" add .SRCINFO
git -C "$clone" -c user.email=t@example.com -c user.name=t commit -q -m demo

# The scp-style URL and an ssh_config alias of the AUR host both reach the AUR.
# The AUR also accepts the repository path without .git or with a trailing slash.
# Git reaches the same repository through git+ssh:// and ssh+git://.
for url in "aur@aur.archlinux.org:demo.git" "aur-alias:demo.git" "ssh://aur-alias/demo.git" \
    "ssh://aur@aur.archlinux.org/demo" "aur@aur.archlinux.org:demo" "ssh://aur@aur.archlinux.org/demo.git/" \
    "aur-alias:demo/" "git+ssh://aur@aur.archlinux.org/demo.git" "ssh+git://aur@aur.archlinux.org/demo.git"; do
    git -C "$clone" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m "$url"
    git -C "$clone" remote set-url --push origin "$url"
    push_to_aur demo >"$tmp/ok.out" 2>"$tmp/ok.err" || fail "push_to_aur refused $url" "$tmp/ok.err"
    [[ "$(git -C "$upstream" rev-parse master)" == "$(git -C "$clone" rev-parse HEAD)" ]] || fail "the push to $url did not arrive"
done

# An explicit SSH port is still the AUR host. The simple GIT_SSH variant cannot pass a port,
# so this checks the destination directly instead of pushing.
git -C "$clone" remote set-url --push origin "ssh://aur@aur.archlinux.org:22/demo.git"
aur_verify_push_destination "$clone" demo 2>"$tmp/port.err" || fail "the AUR SSH URL with a port was refused" "$tmp/port.err"
git -C "$clone" remote set-url --push origin "ssh://aur@aur.archlinux.org:22/other.git"
if aur_verify_push_destination "$clone" demo 2>"$tmp/port.err"; then
    fail "another package's AUR SSH URL with a port was accepted"
fi

# A commit-only deploy still places a cleartext http URL on the AUR host, so it must name this
# package, while the anonymous https URL of the package passes there.
git -C "$clone" remote set-url --push origin "http://aur.archlinux.org/other.git"
if aur_verify_push_destination "$clone" demo commit 2>"$tmp/commit.err"; then
    fail "a commit-only deploy accepted another package's cleartext http AUR URL"
fi
grep -Fq "pushes to http://aur.archlinux.org/other.git, which is not" "$tmp/commit.err" \
    || fail "the commit-only refusal did not name the http URL" "$tmp/commit.err"
git -C "$clone" remote set-url --push origin "https://aur.archlinux.org/demo.git"
aur_verify_push_destination "$clone" demo commit 2>"$tmp/commit.err" \
    || fail "a commit-only deploy refused the anonymous https URL of the package" "$tmp/commit.err"
# An explicit port or userinfo leaves a web URL on the AUR host: it must still name this package.
for url in "https://aur.archlinux.org:443/other.git" "https://user:s3cret@aur.archlinux.org/other.git" \
    "http://user@AUR.archlinux.org:80/other.git"; do
    git -C "$clone" remote set-url --push origin "$url"
    if aur_verify_push_destination "$clone" demo commit 2>"$tmp/commit.err"; then
        fail "a commit-only deploy accepted another package's AUR URL $url"
    fi
    if grep -Fq 's3cret' "$tmp/commit.err"; then
        fail "the commit-only refusal printed the credentials of $url" "$tmp/commit.err"
    fi
done
for url in "https://aur.archlinux.org:443/demo.git" "https://user:s3cret@aur.archlinux.org/demo.git" \
    "https://user@aur.archlinux.org:443/demo.git/"; do
    _aur_push_url_reaches_aur "$url" demo https-ok || fail "the fetch check refused $url"
    _aur_push_url_reaches_aur "$url" demo web-ok || fail "the web check refused $url"
    git -C "$clone" remote set-url --push origin "$url"
    aur_verify_push_destination "$clone" demo commit 2>"$tmp/commit.err" \
        || fail "a commit-only deploy refused the package's AUR URL $url" "$tmp/commit.err"
done
# The host is the authority after the last @, exactly: a lookalike host or one named only in
# the userinfo is not the AUR, and cleartext http still fails the fetch check.
for url in "https://aur.archlinux.org@aur.example.org/demo.git" "https://aur.archlinux.org.example.org/demo.git" \
    "https://aur.archlinux.org:443x/demo.git"; do
    if _aur_push_url_reaches_aur "$url" "" web-ok; then
        fail "the web check placed $url on the AUR host"
    fi
done
if _aur_push_url_reaches_aur "http://aur.archlinux.org:80/demo.git" demo https-ok; then
    fail "the fetch check accepted a cleartext http URL with a port"
fi
# A real push still refuses web URLs with a port or userinfo: the AUR takes pushes over SSH only.
if _aur_push_url_reaches_aur "https://aur.archlinux.org:443/demo.git" demo; then
    fail "the push check accepted an https URL with a port"
fi
# A real push refuses the cleartext http URL like the https one, naming the set-url fix.
git -C "$clone" remote set-url --push origin "http://aur.archlinux.org/demo.git"
if aur_check_push_destination "$clone" demo 2>"$tmp/http.err"; then
    fail "the cleartext http push URL was accepted"
fi
grep -Fq "remote set-url --push origin ssh://aur@aur.archlinux.org/demo.git" "$tmp/http.err" \
    || fail "the http push refusal did not name the set-url fix" "$tmp/http.err"

# aur-push --dry-run refuses the same clone the real push refuses.
export LIB_INSTALL_DIR="$ROOT/lib" AUR_DIR="$tmp/proj" SRCINFO="$tmp/proj/.SRCINFO" dry_run=1
export SILVER="" RESET="" YELLOW="" GREEN="" RED="" CYAN=""
mkdir -p "$AUR_DIR"
printf 'pkgbase = demo\n\tpkgver = 1.0.0\n\tpkgrel = 1\npkgname = demo\n' > "$SRCINFO"
printf 'aur_integration:\n  aur_repo_dir: %s\n  validate_before_push: false\n' "$AUR_REPO_DIR" > "$AUR_DIR/aurgen.install.yaml"
git -C "$clone" remote set-url --push origin "https://aur.archlinux.org/demo.git"
git -C "$clone" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m ahead
# shellcheck source=../lib/config.sh
source "$ROOT/lib/config.sh"
# shellcheck source=../lib/modes/aur-deploy.sh
source "$ROOT/lib/modes/aur-deploy.sh"
if ( mode_aur_push ) >"$tmp/dry.out" 2>"$tmp/dry.err" </dev/null; then
    fail "aur-push --dry-run accepted the anonymous https push URL"
fi
grep -Fq "remote set-url --push origin" "$tmp/dry.err" || fail "aur-push --dry-run did not name the set-url fix" "$tmp/dry.err"

echo "PASS test-aur-push-url.sh"
