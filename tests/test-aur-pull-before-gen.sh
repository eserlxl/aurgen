#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen --pull aur and --pull git fast-forward a behind AUR clone before aur/ is cleaned, so aur
# and git read the pkgrel a co-maintainer pushed and --deploy commits and pushes in one command.
# git reconciles only pkgrel, so the documented VCS review must catch and correct a lower version
# after a build, and a deploy that would lower the published pkgrel at the same version is
# refused. A diverged or dirty
# clone stops the run before aur/ or any release is touched, a missing clone is skipped, --dry-run
# changes neither the clone nor aur/, and --json keeps one document on stdout.

set -uo pipefail

for tool in makepkg jq; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "test-aur-pull-before-gen requires $tool" >&2
        exit 1
    fi
done

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
# An empty tmp would point every fixture path at the root.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-pull-before-gen.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache" GNUPGHOME="$tmp/gnupg" TMPDIR="$tmp"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
mkdir -m 700 "$GNUPGHOME"
unset RELEASE AURGEN_LIB_DIR AURGEN_LOG AURGEN_ERROR_LOG AURGEN_AUR_PACKAGE AURGEN_CONFIG_FILE AURGEN_JSON \
    GIT_SSH GIT_SSH_COMMAND GIT_SSH_VARIANT DRY_RUN
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file:ssh GIT_TERMINAL_PROMPT=0
export GPG_KEY_ID='0123456789ABCDEF0123456789ABCDEF01234567' AURGEN_NON_INTERACTIVE=1

fail() {
    echo "FAIL: $1"
    local name
    for name in "${@:2}"; do
        [[ -f "$tmp/$name.out" ]] && { echo "--- $name stdout ---"; cat "$tmp/$name.out"; }
        [[ -f "$tmp/$name.err" ]] && { echo "--- $name stderr ---"; cat "$tmp/$name.err"; }
    done
    exit 1
}

# gh and gpg record every call; gh answers like a repository without releases. ssh serves the
# AUR URLs of testpkg, testpkg-git and testpkg-alt from local bare repositories. aur-cfg is an
# ssh_config alias of the AUR host serving testpkg-alt from its own bare repository, so a run
# through the alternate configuration's clone is told apart from one through the default clone.
stub="$tmp/bin"
mkdir -p "$stub"
export GH_LOG="$tmp/gh.log" GPG_LOG="$tmp/gpg.log"
cat > "$stub/gh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 $2" in
    "auth status"|"release upload"|"release create") exit 0 ;;
esac
exit 1
EOF
cat > "$stub/gpg" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GPG_LOG"
[[ "$*" != *--list-secret-keys* ]] || exit 1
args=("$@")
for (( i = 0; i < ${#args[@]}; i++ )); do
    [[ "${args[i]}" == --output ]] && printf 'sig\n' > "${args[i + 1]}"
done
exit 0
EOF
cat > "$stub/updpkgsums" <<'EOF'
#!/bin/bash
sed -i "s/^b2sums=.*/b2sums=('deadbeef' 'SKIP')/" PKGBUILD
EOF
# The real makepkg writes .SRCINFO; the stub signature cannot pass --verifysource.
real_makepkg="$(command -v makepkg)"
cat > "$stub/makepkg" <<EOF
#!/bin/bash
[[ " \$* " != *" --verifysource "* ]] || exit 0
exec $(printf '%q' "$real_makepkg") "\$@"
EOF
printf '#!/bin/bash\n[[ " $* " != *" -w "* ]] || printf "\\n404"\nexit 22\n' > "$stub/curl"
cat > "$stub/ssh" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == -G ]]; then
    host="${*: -1}"
    host="${host#*@}"
    [[ "$host" != aur-cfg ]] || host=aur.archlinux.org
    printf 'hostname %s\n' "$host"
    exit 0
fi
cmd="${*: -1}"
if [[ "${@: -2:1}" == *@aur-cfg ]]; then
    case "$cmd" in
        "git-upload-pack '/testpkg-alt.git'"|"git-receive-pack '/testpkg-alt.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE_ALT_CFG" ;;
    esac
    exit 1
fi
case "$cmd" in
    "git-upload-pack '/testpkg.git'"|"git-receive-pack '/testpkg.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
    "git-upload-pack '/testpkg-git.git'"|"git-receive-pack '/testpkg-git.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE_GIT" ;;
    "git-upload-pack '/testpkg-alt.git'"|"git-receive-pack '/testpkg-alt.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE_ALT" ;;
esac
exit 1
EOF
chmod +x "$stub"/*
export PATH="$stub:$PATH" AUR_FAKE_REMOTE="$tmp/aur-testpkg.git" AUR_FAKE_REMOTE_GIT="$tmp/aur-testpkg-git.git"
export AUR_FAKE_REMOTE_ALT="$tmp/aur-testpkg-alt.git" AUR_FAKE_REMOTE_ALT_CFG="$tmp/aur-cfg-testpkg-alt.git"

# A tagged project whose GitHub URL is served by a local bare repository. aur/ stays untracked,
# so --strict finds a clean worktree.
repo="$tmp/project"
git init -q --bare "$tmp/github.git" || exit 1
git -C "$tmp" init -q -b master project || exit 1
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" remote add origin "https://github.com/testuser/testpkg.git"
git -C "$repo" config "url.$tmp/github.git.insteadOf" "https://github.com/testuser/testpkg.git"
printf 'all:\n\t@true\ncheck:\n\t@true\n' > "$repo/Makefile"
printf 'demo package\n' > "$repo/README.md"
printf '1.0.0\n' > "$repo/VERSION"
git -C "$repo" add Makefile README.md VERSION
git -C "$repo" commit -q -m init
git -C "$repo" tag -a v1.0.0 -m v1.0.0
git -C "$repo" push -q origin master refs/tags/v1.0.0 || exit 1
mkdir -p "$repo/aur"
clones="$tmp/aurclones"
cat > "$repo/aur/aurgen.install.yaml" <<EOF
package:
  name: testpkg
  description: demo package
aur_integration:
  aur_repo_dir: $clones
  auto_push: true
  validate_before_push: false
  git_user_name: AURGen Test
  git_user_email: test@example.com
EOF

# Usage: run <name> <aurgen args...>
run() {
    local name="$1"
    shift
    : >| "$GH_LOG"
    : >| "$GPG_LOG"
    (cd "$repo" && "$ROOT/bin/aurgen" -n --no-wait "$@" </dev/null) >|"$tmp/$name.out" 2>|"$tmp/$name.err"
}

# A refused run neither signed nor touched a GitHub release.
no_release_calls() {
    if grep -q -- '--detach-sign' "$GPG_LOG"; then
        fail "$1 signed a tarball" "$1"
    fi
    if grep -Eq '^release (create|upload|edit|delete)' "$GH_LOG"; then
        fail "$1 created or uploaded a GitHub release" "$1"
    fi
}

# Everything under aur/ but the lock and the dry-run scratch directory, by name, size, mode, time and content.
aur_snapshot() {
    (
        cd "$repo" || exit 1
        find aur -mindepth 1 \( -path aur/.aurgen.lock -o -path aur/dry-run \) -prune -o -printf '%p %s %m %T@\n' | sort
        find aur \( -path aur/.aurgen.lock -o -path aur/dry-run \) -prune -o -type f -exec sha256sum {} + | sort
    )
}

# The refs, HEAD, index and FETCH_HEAD of a clone.
clone_state() {
    local git_dir
    git_dir=$(git -C "$1" rev-parse --absolute-git-dir) || return 1
    git -C "$1" for-each-ref --format='%(refname) %(objectname)'
    git -C "$1" rev-parse HEAD
    cat "$git_dir/FETCH_HEAD" 2>/dev/null
    sha256sum < "$git_dir/index"
}

srcinfo_pkgrel() {
    awk -F ' = ' '/^[[:space:]]*pkgrel[[:space:]]*=/ { print $2; exit }' "$1"
}

# A co-maintainer's checkout of each AUR repository, and the maintainer's clone behind it.
# Usage: setup_aur <pkgname> <bare> [<clone root> <AUR host> <co-maintainer checkout>]
#        comaint_push <pkgname> <pkgrel> <note> [<co-maintainer checkout>]
setup_aur() {
    local pkgname="$1" bare="$2" root="${3:-$clones}" host="${4:-aur.archlinux.org}" dir="${5:-$tmp/comaint-$1}"
    git init -q --bare -b master "$bare" || exit 1
    git clone -q "$bare" "$dir" 2>/dev/null || exit 1
    git -C "$dir" config user.email c@example.com
    git -C "$dir" config user.name c
    comaint_push "$pkgname" 1 seed "$dir" >/dev/null || exit 1
    mkdir -p "$root"
    git clone -q "ssh://aur@$host/$pkgname.git" "$root/$pkgname" || exit 1
}
comaint_push() {
    local pkgname="$1" pkgrel="$2" note="$3" dir="${4:-$tmp/comaint-$1}"
    # The co-maintainer builds on what the AUR serves, the maintainer's deploys included.
    git -C "$dir" fetch -q origin 2>/dev/null || return 1
    if git -C "$dir" rev-parse -q --verify refs/remotes/origin/master >/dev/null; then
        git -C "$dir" reset -q --hard origin/master || return 1
    fi
    # COMAINT_PKGVER publishes another pkgver, as a co-maintainer's build of a -git package does.
    local pkgver="${COMAINT_PKGVER:-1.0.0}"
    printf 'pkgname=%s\npkgver=%s\npkgrel=%s\n# %s\n' "$pkgname" "$pkgver" "$pkgrel" "$note" > "$dir/PKGBUILD"
    printf 'pkgbase = %s\n\tpkgver = %s\n\tpkgrel = %s\n\npkgname = %s\n' "$pkgname" "$pkgver" "$pkgrel" "$pkgname" > "$dir/.SRCINFO"
    git -C "$dir" add PKGBUILD .SRCINFO
    git -C "$dir" commit -q -m "$note"
    git -C "$dir" push -q origin HEAD:master || return 1
    git -C "$dir" rev-parse HEAD
}

clone="$clones/testpkg"
setup_aur testpkg "$AUR_FAKE_REMOTE"
upstream_head() { git -C "$AUR_FAKE_REMOTE" rev-parse refs/heads/master; }

# --- 1. Without --pull a behind clone gives a stale pkgrel and the deploy refuses after the upload. ---
comaint=$(comaint_push testpkg 3 "co-maintainer rebuild") || exit 1
if run nopull --deploy aur; then
    fail "--deploy aur without --pull passed with a behind clone" nopull
fi
grep -Fq "AUR clone $clone is behind origin" "$tmp/nopull.err" || fail "nopull: the deploy did not refuse the behind clone" nopull
[[ "$(srcinfo_pkgrel "$repo/aur/.SRCINFO")" == 2 ]] || fail "nopull: aur did not read the stale pkgrel 1" nopull

# --- 2. --pull --deploy aur pulls, regenerates from pkgrel 3, commits and pushes in one run. ---
run pull-deploy --pull --deploy aur || fail "--pull --deploy aur failed with a behind clone" pull-deploy
grep -Fq "[aur-pull] Fast-forwarded $clone by 1 commit(s)" "$tmp/pull-deploy.out" || fail "pull-deploy: no fast-forward message" pull-deploy
[[ "$(srcinfo_pkgrel "$repo/aur/.SRCINFO")" == 4 ]] || fail "pull-deploy: aur did not read pkgrel 3 from the pulled clone" pull-deploy
[[ "$(srcinfo_pkgrel "$clone/.SRCINFO")" == 4 ]] || fail "pull-deploy: the clone commit is not pkgrel 4" pull-deploy
[[ "$(git -C "$clone" rev-parse HEAD^)" == "$comaint" ]] || fail "pull-deploy: the deploy commit is not on the co-maintainer's commit" pull-deploy
[[ "$(upstream_head)" == "$(git -C "$clone" rev-parse HEAD)" ]] || fail "pull-deploy: the deploy commit was not pushed" pull-deploy

# --- 3. --strict --pull --deploy aur: the pull runs before the strict behind-origin check. ---
comaint=$(comaint_push testpkg 7 "second rebuild") || exit 1
run strict --strict --pull --deploy aur || fail "--strict --pull --deploy aur failed with a behind clone" strict
[[ "$(srcinfo_pkgrel "$clone/.SRCINFO")" == 8 ]] || fail "strict: the clone commit is not pkgrel 8" strict
[[ "$(git -C "$clone" rev-parse HEAD^)" == "$comaint" ]] || fail "strict: the deploy commit is not on the co-maintainer's commit" strict
[[ "$(upstream_head)" == "$(git -C "$clone" rev-parse HEAD)" ]] || fail "strict: the deploy commit was not pushed" strict

# --- 4. --pull aur without --deploy pulls and regenerates; nothing is committed. ---
comaint=$(comaint_push testpkg 10 "third rebuild") || exit 1
run pull-only --pull aur || fail "--pull aur failed with a behind clone" pull-only
[[ "$(git -C "$clone" rev-parse HEAD)" == "$comaint" ]] || fail "pull-only: the clone was not fast-forwarded" pull-only
[[ "$(srcinfo_pkgrel "$repo/aur/.SRCINFO")" == 11 ]] || fail "pull-only: aur did not read pkgrel 10" pull-only
[[ "$(upstream_head)" == "$comaint" ]] || fail "pull-only: something was pushed" pull-only

# --- 5. --dry-run --pull previews the pull and changes neither the clone nor aur/. ---
comaint=$(comaint_push testpkg 12 "fourth rebuild") || exit 1
clone_before=$(clone_state "$clone")
aur_before=$(aur_snapshot)
run dry --dry-run --pull --deploy aur || fail "--dry-run --pull --deploy aur failed" dry
grep -Fq "[aur-pull] (dry run) Would fetch origin's master" "$tmp/dry.out" || fail "dry: no pull preview" dry
[[ "$(clone_state "$clone")" == "$clone_before" ]] || fail "dry: the preview changed the clone" dry
aur_after=$(aur_snapshot)
[[ "$aur_after" == "$aur_before" ]] || fail "dry: the preview changed aur/: $(diff <(printf '%s\n' "$aur_before") <(printf '%s\n' "$aur_after"))" dry
no_release_calls dry

# --- 6. --json --pull --deploy aur: one document on stdout, the pull's messages on stderr. ---
run json --json --pull --deploy aur || fail "--json --pull --deploy aur failed" json
jq -e --slurp 'length == 1 and .[0].package == "testpkg" and .[0].deploy.committed == true and .[0].deploy.pushed == true' \
    "$tmp/json.out" >/dev/null || fail "json: stdout is not one deploy document" json
[[ "$(wc -l < "$tmp/json.out")" == 1 ]] || fail "json: stdout is not one line" json
grep -Fq "[aur-pull] Fast-forwarded $clone by 1 commit(s)" "$tmp/json.err" || fail "json: the pull message is not on stderr" json
[[ "$(git -C "$clone" rev-parse HEAD^)" == "$comaint" ]] || fail "json: the deploy commit is not on the co-maintainer's commit" json
[[ "$(upstream_head)" == "$(git -C "$clone" rev-parse HEAD)" ]] || fail "json: the deploy commit was not pushed" json

# --- 7. A diverged or dirty clone stops the run before aur/ or any release is touched. ---
# Usage: refused <label> <message> <aurgen args...>
refused() {
    local label="$1" message="$2"
    shift 2
    local clone_before aur_before
    clone_before=$(clone_state "$clone")
    aur_before=$(aur_snapshot)
    if run "$label" "$@"; then
        fail "$label: aurgen $* passed" "$label"
    fi
    grep -Fq -- "$message" "$tmp/$label.err" || fail "$label: missing message: $message" "$label"
    [[ "$(aur_snapshot)" == "$aur_before" ]] || fail "$label changed aur/" "$label"
    if [[ "$label" != diverged* ]]; then
        [[ "$(clone_state "$clone")" == "$clone_before" ]] || fail "$label changed the clone" "$label"
    fi
    no_release_calls "$label"
    if compgen -G "$repo/aur/.aurgen-recovery.*" >/dev/null; then
        fail "$label left a recovery directory" "$label"
    fi
}

printf 'local\n' >> "$clone/PKGBUILD"
git -C "$clone" commit -q -am local
local_head=$(git -C "$clone" rev-parse HEAD)
comaint_push testpkg 20 diverged >/dev/null || exit 1
refused diverged "AUR clone $clone has diverged from origin" --pull --deploy aur
refused diverged-strict "AUR clone $clone has diverged from origin" --strict --pull --deploy aur
[[ "$(git -C "$clone" rev-parse HEAD)" == "$local_head" ]] || fail "diverged: the clone's HEAD moved" diverged
git -C "$clone" reset -q --hard origin/master

printf 'edit\n' >> "$clone/PKGBUILD"
refused dirty "AUR clone $clone has uncommitted changes" --pull --deploy aur
refused dirty-json "AUR clone $clone has uncommitted changes" --json --pull --deploy aur
[[ ! -s "$tmp/dirty-json.out" ]] || fail "dirty-json wrote stdout" dirty-json
git -C "$clone" checkout -q -- PKGBUILD

mv "$clone" "$tmp/clone-real"
mkdir "$clone"
refused stray "$clone exists but is not the root of a git clone" --pull aur
stray_msg="[aur-pull] $clone exists but is not the root of a git clone; move/remove it or run"
grep -Fq -- "$stray_msg 'aurgen aur-init' to reinitialize" "$tmp/stray.err" \
    || fail "stray: the aur-init hint is not bare without -c" stray
# Under -c the hint keeps the config: a bare aur-init would act on the default config's clones.
stray_cfg="$tmp/stray cfg/aurgen.install.yaml"
mkdir -p -- "${stray_cfg%/*}" && cp -- "$repo/aur/aurgen.install.yaml" "$stray_cfg" || exit 1
stray_next="aurgen -c $(printf '%q' "$(realpath -m -- "$stray_cfg")")"
refused stray-cfg "$stray_msg '$stray_next aur-init' to reinitialize" -c "$stray_cfg" --pull aur
rmdir "$clone"

# --- 8. A clone that does not exist yet is skipped. ---
run absent --dry-run --pull --deploy aur || fail "--dry-run --pull --deploy aur refused a missing clone" absent
grep -Fq "[aur-pull] No AUR clone at $clone yet; nothing to pull" "$tmp/absent.out" || fail "absent: no skip message" absent
[[ ! -e "$clone" ]] || fail "absent: the preview created the clone" absent
mv "$tmp/clone-real" "$clone"

# --- 9. --pull --deploy git pulls the <name>-git clone. ---
git_clone="$clones/testpkg-git"
setup_aur testpkg-git "$AUR_FAKE_REMOTE_GIT"
# git reads pkgrel 1 from the pulled clone and deploys its changed recipe at 2; section 9b covers a
# rebuild that raised it.
comaint=$(comaint_push testpkg-git 1 "git co-maintainer edit") || exit 1
aur_head=$(git -C "$clone" rev-parse HEAD)
run git --pull --deploy git || fail "--pull --deploy git failed with a behind clone" git
[[ "$(srcinfo_pkgrel "$git_clone/.SRCINFO")" == 2 ]] || fail "git: the deploy did not raise the pulled pkgrel 1 to 2" git
grep -Fq "[aur-pull] Fast-forwarded $git_clone by 1 commit(s)" "$tmp/git.out" || fail "git: the -git clone was not pulled" git
[[ "$(git -C "$git_clone" rev-parse HEAD^)" == "$comaint" ]] || fail "git: the deploy commit is not on the co-maintainer's commit" git
[[ "$(git -C "$AUR_FAKE_REMOTE_GIT" rev-parse refs/heads/master)" == "$(git -C "$git_clone" rev-parse HEAD)" ]] \
    || fail "git: the deploy commit was not pushed" git
[[ "$(git -C "$clone" rev-parse HEAD)" == "$aur_head" ]] || fail "git: the testpkg clone changed" git

# --json --pull --deploy git prints one document as well.
comaint_push testpkg-git 1 "git co-maintainer edit 2" >/dev/null || exit 1
run git-json --json --pull --deploy git || fail "--json --pull --deploy git failed" git-json
jq -e --slurp 'length == 1 and .[0].package == "testpkg-git" and .[0].deploy.pushed == true' "$tmp/git-json.out" >/dev/null \
    || fail "git-json: stdout is not one deploy document" git-json

# --- 9b. A co-maintainer's rebuild raised the -git pkgrel at the same pkgver. git mode reads it from
# the pulled clone, so doc/USAGE.md deploys in one command. Only pkgrel is reconciled, so a release
# with another pkgver gets a review: pull and generate without deploying, compare the versions,
# correct aur/PKGBUILD and deploy it alone. The guide must give exactly these commands, which run
# here in order; the published pkgrel must never go down. ---
review_heading='### Reviewing a Pulled VCS Release'
# shellcheck disable=SC2016 # The guide's lines, expanded only when review_step runs them.
review_cmds=(
    'aurgen [-c <file>] --pull --deploy git'
    'aurgen [-c <file>] --pull git'
    'aurgen [-c <file>] aur-status'
    'vercmp <generated> <published>'
    'root=$(git rev-parse --show-toplevel) &&'
    "sed -i 's/^pkgrel=.*/pkgrel=<pkgrel>/' \"\$root/aur/PKGBUILD\" &&"
    'aurgen [-c <file>] --dry-run aur-deploy'
    'aurgen [-c <file>] aur-deploy'
)
if [[ -f "$ROOT/doc/USAGE.md" ]]; then
    # The code lines of the section, without their trailing comments.
    review_doc=$(awk -v h="$review_heading" '
        $0 == h { on = 1; next }
        on && /^```/ { code = !code; next }
        on && !code && /^#/ { exit }
        on && code { sub(/[[:space:]]+# .*/, ""); print }
    ' "$ROOT/doc/USAGE.md")
    [[ "$review_doc" == "$(printf '%s\n' "${review_cmds[@]}")" ]] \
        || fail "doc/USAGE.md '$review_heading' does not give the commands this test runs: $review_doc"
    for guide in "$ROOT/doc/USAGE.md" "$ROOT/doc/AUR.md" "$ROOT/doc/AUR-INTEGRATION.md"; do
        [[ -f "$guide" ]] || continue
        grep -Fq '#reviewing-a-pulled-vcs-release)' "$guide" || fail "$guide does not link the VCS version review"
        # git mode reads the published pkgrel now; a guide must not send a -git package through a
        # manual pkgrel review because of the template's pkgrel.
        if stale=$(grep -Fno -e 'never reads the published' -e 'never derived from the published' \
            -e 'mode keeps the `pkgrel`' -e 'git` keeps the `pkgrel`' -e 'compare the versions with' \
            -e 'and the same review' -e 'and review the version' "$guide"); then
            fail "$guide still says git mode keeps the template's pkgrel: $stale"
        fi
    done
    # Usage: section_prose <heading>; prints each prose paragraph of the doc/USAGE.md section on
    # one line, so a phrase is found across line wraps.
    section_prose() {
        awk -v h="$1" '
            function flush() { if (p != "") print p; p = "" }
            $0 == h { on = 1; next }
            on && /^```/ { flush(); code = !code; next }
            on && !code && /^#/ { exit }
            on && !code { if ($0 == "") flush(); else p = (p == "" ? $0 : p " " $0) }
            END { flush() }
        ' "$ROOT/doc/USAGE.md"
    }
    # The review states what git mode reconciles, from where, and when it keeps the template's pkgrel.
    reconcile=$(grep -F -- 'takes `pkgrel` from the AUR clone it deploys to' <<< "$(section_prose "$review_heading")") \
        || fail "doc/USAGE.md '$review_heading' does not say git mode takes pkgrel from the clone"
    for want in 'unchanged' 'gets the next' 'starts at `1`' 'never the AUR RPC' 'keeps the `pkgrel` of `PKGBUILD.0`' \
        'never read the clone'; do
        grep -Fq -- "$want" <<< "$reconcile" || fail "doc/USAGE.md '$review_heading' reconciliation does not say: $want"
    done
    # The recovery of a refused reviewed deploy warns against the error's ending for both package
    # kinds; a -git package gets the ending _aur_redeploy_hint prints for it.
    recovery_heading='### Recovering a Refused Reviewed Deploy'
    recovery_prose=$(section_prose "$recovery_heading")
    git_hint=$(source "$ROOT/lib/aur-integration.sh" >/dev/null 2>&1 && _aur_redeploy_hint testpkg-git) \
        && release_hint=$(source "$ROOT/lib/aur-integration.sh" >/dev/null 2>&1 && _aur_redeploy_hint testpkg) \
        && [[ -n "$git_hint" && "$git_hint" != "$release_hint" ]] \
        || fail "_aur_redeploy_hint does not give a -git ending of its own: [$git_hint] [$release_hint]"
    for want in "$release_hint" "$git_hint"; do
        grep -Fq -- "\`$want\`" <<< "$recovery_prose" \
            || fail "doc/USAGE.md '$recovery_heading' does not quote the refusal's ending: $want"
    done
else
    printf 'SKIP: doc/USAGE.md absent (trimmed source tree), VCS review doc rows not run\n'
fi
generated="" published="" new_pkgrel=""
# Usage: review_step <name> <documented line>...; runs the lines without -c, placeholders filled in.
review_step() {
    local name="$1" script
    shift
    script=$(printf '%s\n' "$@")
    script="${script//' [-c <file>]'/}"
    script="${script//'<generated>'/"$generated"}"
    script="${script//'<published>'/"$published"}"
    script="${script//'<pkgrel>'/"$new_pkgrel"}"
    (
        cd "$repo" || exit 1
        # shellcheck disable=SC2329 # Called by the documented lines.
        aurgen() { "$ROOT/bin/aurgen" -n "$@" </dev/null; }
        eval "$script"
    ) >|"$tmp/$name.out" 2>|"$tmp/$name.err"
}
comaint=$(comaint_push testpkg-git 2 "git co-maintainer rebuild") || exit 1
review_step review-pull-deploy "${review_cmds[0]}" || fail "the documented one-step pull and deploy failed" review-pull-deploy
[[ "$(git -C "$AUR_FAKE_REMOTE_GIT" rev-parse 'refs/heads/master^')" == "$comaint" ]] \
    || fail "review-pull-deploy: the deploy commit is not on the co-maintainer's commit" review-pull-deploy
git -C "$AUR_FAKE_REMOTE_GIT" show refs/heads/master:.SRCINFO > "$tmp/pull-deploy.srcinfo" || exit 1
[[ "$(srcinfo_pkgrel "$tmp/pull-deploy.srcinfo")" == 3 ]] \
    || fail "review-pull-deploy: git did not deploy pkgrel 3 over the pulled 2" review-pull-deploy
deployed=$(git -C "$AUR_FAKE_REMOTE_GIT" rev-parse refs/heads/master)
# Regenerating the published recipe keeps its pkgrel, so the deploy has nothing new to publish.
run unchanged --deploy git || fail "--deploy git failed on the published recipe" unchanged
[[ "$(srcinfo_pkgrel "$repo/aur/.SRCINFO")" == 3 ]] || fail "unchanged: git did not keep the published pkgrel 3" unchanged
[[ "$(git -C "$AUR_FAKE_REMOTE_GIT" rev-parse refs/heads/master)" == "$deployed" ]] \
    || fail "unchanged: the published recipe was deployed again" unchanged
# The deploy still refuses a hand-lowered pkgrel, with the clone and the AUR remote unchanged.
# Usage: pkgrel_refused <label> <staged version> <published version> <aurgen command> <aurgen args...>
pkgrel_refused() {
    local label="$1" staged="$2" live="$3" next="$4" head_before remote_before
    shift 4
    head_before=$(git -C "$git_clone" rev-parse HEAD)
    remote_before=$(git -C "$AUR_FAKE_REMOTE_GIT" for-each-ref --format='%(refname) %(objectname)')
    if run "$label" "$@"; then
        fail "$label: aurgen $* deployed $staged over $live" "$label"
    fi
    grep -Fq "Refusing to deploy $staged: origin's master in $git_clone already publishes $live," "$tmp/$label.err" \
        || fail "$label: the refusal does not name $staged and $live" "$label"
    grep -Fq "Raise pkgrel above ${live##*-} in aur/PKGBUILD, then run '$next aur-deploy'" "$tmp/$label.err" \
        || fail "$label: the refusal does not name the correction" "$label"
    [[ "$(git -C "$git_clone" rev-parse HEAD)" == "$head_before" ]] || fail "$label moved the clone's HEAD" "$label"
    [[ -z "$(git -C "$git_clone" status --porcelain)" ]] || fail "$label changed files in the clone" "$label"
    [[ "$(git -C "$AUR_FAKE_REMOTE_GIT" for-each-ref --format='%(refname) %(objectname)')" == "$remote_before" ]] \
        || fail "$label changed the AUR remote" "$label"
}
sed -i 's/^pkgrel=.*/pkgrel=1/' "$repo/aur/PKGBUILD" || exit 1
pkgrel_refused lower-deploy 1.0.0-1 1.0.0-3 aurgen aur-deploy
pkgrel_refused lower-dry 1.0.0-1 1.0.0-3 aurgen --dry-run aur-deploy
pkgrel_refused lower-cfg 1.0.0-1 1.0.0-3 "$stray_next" -c "$stray_cfg" aur-deploy
# A dry run skips the behind check: a clone behind the fetched master is sent to aur-pull, since the
# real deploy refuses it as behind and the pull and regeneration would drop a hand-raised pkgrel.
git -C "$git_clone" reset -q --hard HEAD^ || exit 1
behind_head=$(git -C "$git_clone" rev-parse HEAD)
behind_remote=$(git -C "$AUR_FAKE_REMOTE_GIT" for-each-ref --format='%(refname) %(objectname)')
if run lower-behind --dry-run aur-deploy; then
    fail "lower-behind: a dry run accepted 1.0.0-1 over 1.0.0-3" lower-behind
fi
grep -Fq "Refusing to deploy 1.0.0-1: origin's master in $git_clone already publishes 1.0.0-3," "$tmp/lower-behind.err" \
    || fail "lower-behind: the refusal does not name 1.0.0-1 and 1.0.0-3" lower-behind
grep -Fq "AUR clone $git_clone lacks commits of the last fetched origin/master; run aurgen aur-pull --package testpkg-git, then re-run aurgen git --deploy" "$tmp/lower-behind.err" \
    || fail "lower-behind: the refusal does not name aur-pull" lower-behind
! grep -Fq "Raise pkgrel above" "$tmp/lower-behind.err" || fail "lower-behind: a behind clone was told to raise pkgrel" lower-behind
[[ "$(git -C "$git_clone" rev-parse HEAD)" == "$behind_head" ]] || fail "lower-behind moved the clone's HEAD" lower-behind
[[ -z "$(git -C "$git_clone" status --porcelain)" ]] || fail "lower-behind changed files in the clone" lower-behind
[[ "$(git -C "$AUR_FAKE_REMOTE_GIT" for-each-ref --format='%(refname) %(objectname)')" == "$behind_remote" ]] \
    || fail "lower-behind changed the AUR remote" lower-behind
git -C "$git_clone" reset -q --hard "$deployed" || exit 1
# A co-maintainer's build published a pkgver that a plain git run does not write: the documented
# review finds the older version, and after a --build-only rebuild, whose pkgver() run makes
# makepkg reset pkgrel to 1, the same pkgver at a lower pkgrel that the correction raises.
built=1.0.0.r2.gabc1234
comaint=$(COMAINT_PKGVER="$built" comaint_push testpkg-git 2 "git co-maintainer build") || exit 1
# Usage: review_versions <name>; runs the documented aur-status and vercmp lines into published,
# generated and $tmp/<name>-cmp.out.
review_versions() {
    local review_status=0 version_line
    review_step "$1-status" "${review_cmds[2]}" || review_status=$?
    (( review_status == 3 )) || fail "$1-status: aur-status exited $review_status, not 3 for a pending deploy" "$1-status"
    version_line=$(grep -m 1 -E '^Version: AUR [^ ]+, generated [^ ]+ ' "$tmp/$1-status.out") \
        || fail "$1-status: no Version line" "$1-status"
    read -r _ _ published _ generated _ <<< "$version_line"
    published="${published%,}"
    [[ "$published" == "$built-2" ]] || fail "$1-status: the published version is $published, not the pulled $built-2" "$1-status"
    review_step "$1-cmp" "${review_cmds[3]}" || fail "the documented vercmp failed" "$1-cmp"
    # Only 1 passes the review uncorrected.
    [[ "$(<"$tmp/$1-cmp.out")" == -1 ]] || fail "$1-cmp: the review lets $generated through over $published" "$1-cmp"
}
review_step review-gen "${review_cmds[1]}" || fail "the documented pull and generation failed" review-gen
[[ "$(git -C "$git_clone" rev-parse HEAD)" == "$comaint" ]] || fail "review-gen: the -git clone is not at the co-maintainer's commit" review-gen
review_versions review
[[ "$generated" == 1.0.0-1 ]] || fail "review: a new pkgver did not start at pkgrel 1: $generated" review-status
[[ "$(git -C "$AUR_FAKE_REMOTE_GIT" rev-parse refs/heads/master)" == "$comaint" ]] \
    || fail "review: something was published before the review" review-gen
# Stand in for the --build-only rebuild: makepkg writes the built pkgver and pkgrel 1 back.
sed -i -e "s/^pkgver=.*/pkgver=$built/" -e 's/^pkgrel=.*/pkgrel=1/' "$repo/aur/PKGBUILD" || exit 1
(cd "$repo/aur" && makepkg --printsrcinfo) >| "$repo/aur/.SRCINFO" || exit 1
review_versions review-built
[[ "$generated" == "$built-1" ]] || fail "review-built: the rebuilt version is $generated, not $built-1" review-built-status
pkgrel_refused lower-built "$built-1" "$built-2" aurgen --dry-run aur-deploy
new_pkgrel=3
review_step review-fix "${review_cmds[@]:4:3}" || fail "the documented correction and preview failed" review-fix
grep -Fq "Deploying to AUR repository: $git_clone" "$tmp/review-fix.out" || fail "review-fix: the preview does not name $git_clone" review-fix
grep -qx -- '+pkgrel=3' "$tmp/review-fix.out" || fail "review-fix: the preview does not raise pkgrel" review-fix
[[ "$(git -C "$git_clone" rev-parse HEAD)" == "$comaint" ]] || fail "review-fix: the preview committed" review-fix
review_step review-deploy "${review_cmds[7]}" || fail "the documented standalone deploy failed" review-deploy
[[ "$(git -C "$AUR_FAKE_REMOTE_GIT" rev-parse 'refs/heads/master^')" == "$comaint" ]] \
    || fail "review-deploy: the deploy commit is not on the co-maintainer's commit" review-deploy
git -C "$AUR_FAKE_REMOTE_GIT" show refs/heads/master:.SRCINFO > "$tmp/review.srcinfo" || exit 1
git -C "$AUR_FAKE_REMOTE_GIT" show refs/heads/master:PKGBUILD > "$tmp/review.pkgbuild" || exit 1
[[ "$(srcinfo_pkgrel "$tmp/review.srcinfo")" == 3 ]] || fail "review-deploy: the published .SRCINFO lost the reviewed pkgrel" review-deploy
grep -qx 'pkgrel=3' "$tmp/review.pkgbuild" || fail "review-deploy: the published PKGBUILD lost the reviewed pkgrel" review-deploy
[[ "$(git -C "$clone" rev-parse HEAD)" == "$aur_head" ]] || fail "review: the testpkg clone changed" review-deploy

# --- 9c. The refusal compares pkgrel numerically with origin's master, and only at the same epoch
# and pkgver. ---
comaint_push testpkg-git 3.10 "git minor rebuild" >/dev/null || exit 1
run minor-gen --pull git || fail "--pull git failed after a minor rebuild" minor-gen
cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.minor" || exit 1
# Usage: stage_version <pkgver> <pkgrel> <epoch>; writes the version into the generated PKGBUILD.
stage_version() {
    sed -e "s/^pkgver=.*/pkgver=$1/" -e "s/^pkgrel=.*/pkgrel=$2\nepoch=$3/" \
        "$tmp/PKGBUILD.minor" > "$repo/aur/PKGBUILD" || exit 1
}
for lower in 2 3 3.9; do
    stage_version 1.0.0 "$lower" 0
    pkgrel_refused "minor-$lower" "0:1.0.0-$lower" 1.0.0-3.10 aurgen --dry-run aur-deploy
done
# An unpushed commit is not published: its lower pkgrel must not hide origin's.
sed -i 's/pkgrel = .*/pkgrel = 1/' "$git_clone/.SRCINFO"
git -C "$git_clone" -c user.name=t -c user.email=t@example.com commit -q -am unpushed || exit 1
pkgrel_refused minor-unpushed 0:1.0.0-3.9 1.0.0-3.10 aurgen --dry-run aur-deploy
git -C "$git_clone" reset -q --hard origin/master || exit 1
# An offline deploy compares with the last fetched master.
mv "$AUR_FAKE_REMOTE_GIT" "$tmp/offline.git" || exit 1
if run minor-offline aur-deploy; then
    fail "an offline deploy lowered the published pkgrel" minor-offline
fi
mv "$tmp/offline.git" "$AUR_FAKE_REMOTE_GIT" || exit 1
grep -Fq "Refusing to deploy 0:1.0.0-3.9:" "$tmp/minor-offline.err" \
    || fail "minor-offline: the lower pkgrel was not refused against the cached master" minor-offline
while read -r new_pkgver new_pkgrel new_epoch; do
    stage_version "$new_pkgver" "$new_pkgrel" "$new_epoch"
    label="accepted-$new_epoch-$new_pkgver-$new_pkgrel"
    run "$label" --dry-run aur-deploy || fail "$label: refused over 1.0.0-3.10" "$label"
    grep -qx -- "+pkgrel=$new_pkgrel" "$tmp/$label.out" || [[ "$new_pkgrel" == 3.10 ]] \
        || fail "$label: the preview does not stage pkgrel $new_pkgrel" "$label"
done <<'EOF'
1.0.0 3.10 0
1.0.0 3.11 0
1.0.0 10 0
0.9.0 1 0
1.0.0 1 1
EOF

# --- 10. A hand-written recipe with another pkgbase publishes to that clone, which --pull never
# names: the documented recovery checks aur/.SRCINFO, previews and runs a bare aur-pull, then
# regenerates with --deploy and without --pull. Only the recipe's clone moves. The commands are
# read from doc/AUR-INTEGRATION.md, so the guide must document this recovery. ---
integ="$ROOT/doc/AUR-INTEGRATION.md"
usage="$ROOT/doc/USAGE.md"
aur_ref="$ROOT/doc/AUR.md"
# Print each backticked span of <line>, one per line.
backticked() {
    local rest="$1"
    while [[ "$rest" == *\`*\`* ]]; do
        rest=${rest#*\`}
        printf '%s\n' "${rest%%\`*}"
        rest=${rest#*\`}
    done
}
# Defaults for a trimmed source tree without the guides.
preview_doc='aurgen [-c <file>] --dry-run aur-pull'
pull_doc='aurgen [-c <file>] aur-pull'
deploy_doc='aurgen [-c <file>] --deploy aur'
if [[ -f "$integ" && -f "$usage" && -f "$aur_ref" ]]; then
    behind_entry=$(awk '$0 == "**AUR clone is behind origin**" { on = 1 } on && /^$/ { exit } on { print }' "$integ")
    combined_line=$(grep -m 1 -F -- '- Or pull and deploy in one command' <<< "$behind_entry") \
        || fail "$integ AUR clone is behind origin has no combined pull"
    other_line=$(grep -m 1 -F -- '- When the refused package is neither the configured package' <<< "$behind_entry") \
        || fail "$integ AUR clone is behind origin has no recovery for another package base"
    # The combined command is tied to the configured package's clones and sends another pkgbase
    # to the standalone pull.
    for want in '`aurgen [-c <file>] --pull --deploy aur` when the refused clone is `<aur_repo_dir>/<name>`' \
        'When it is `<aur_repo_dir>/<name>-git`' 'run `aurgen [-c <file>] --pull --deploy git`' \
        'never from the recipe' '`pkgbase` differs' 'standalone pull'; do
        grep -Fq -- "$want" <<< "$combined_line" || fail "$integ combined pull does not say: $want"
    done
    other_spans=$(backticked "$other_line")
    grep -Fqx -- "grep -Fx 'pkgbase = <package>' aur/.SRCINFO" <<< "$other_spans" \
        || fail "$integ other-base recovery does not check aur/.SRCINFO"
    preview_doc=$(grep -m 1 -Fx -- "$preview_doc" <<< "$other_spans") \
        || fail "$integ other-base recovery does not preview a bare aur-pull"
    pull_doc=$(grep -m 1 -Fx -- "$pull_doc" <<< "$other_spans") \
        || fail "$integ other-base recovery does not run a bare aur-pull"
    deploy_doc=$(grep -m 1 -Fx -- "$deploy_doc" <<< "$other_spans") \
        || fail "$integ other-base recovery does not regenerate and deploy after the pull"
    grep -Fq -- 'without `--pull`' <<< "$other_line" || fail "$integ other-base recovery does not drop --pull"
    # The --pull references name the configured package's clone and give the same recovery,
    # with the failed run's -c on the preview, the pull and the deploy.
    usage_pull=$(awk '$0 == "#### `--pull`" { on = 1; next } on && /^(#|```)/ { exit } on { print }' "$usage")
    usage_aur_pull=$(awk '$0 == "#### `aur-pull`" { on = 1; next } on && /^#/ { exit } on { print }' "$usage")
    usage_aur_pull=$(grep -m 1 -F -- '- [`--pull`](#--pull)' <<< "$usage_aur_pull") \
        || fail "$usage aur-pull has no --pull entry"
    aur_pull_ref=$(grep -m 1 -F -- '- **`--pull`**' "$aur_ref") || fail "$aur_ref has no --pull entry"
    integ_aur_pull=$(grep -m 1 -F -- 'To pull, regenerate and deploy in one command' "$integ") \
        || fail "$integ aur-pull has no combined pull paragraph"
    # Usage: pull_ref_recovery <label> <text>
    pull_ref_recovery() {
        local want spans
        for want in 'configured package' '`pkgbase`' 'without `--pull`'; do
            grep -Fq -- "$want" <<< "$2" || fail "$1 --pull does not say: $want"
        done
        spans=$(backticked "$2")
        for want in "$preview_doc" "$pull_doc" "$deploy_doc"; do
            grep -Fqx -- "$want" <<< "$spans" || fail "$1 --pull recovery does not give: $want"
        done
    }
    pull_ref_recovery "$usage --pull" "$usage_pull"
    pull_ref_recovery "$usage aur-pull" "$usage_aur_pull"
    pull_ref_recovery "$aur_ref" "$aur_pull_ref"
    # Usage: keeps_config <label> <text>; every aurgen command the recovery gives carries [-c <file>].
    keeps_config() {
        local span
        while IFS= read -r span; do
            [[ "$span" != "aurgen "* || "$span" == "aurgen [-c <file>] "* ]] \
                || fail "$1 recovery drops the selected configuration: $span"
        done < <(backticked "$2")
    }
    keeps_config "$usage aur-pull" "${usage_aur_pull#*whose \`pkgbase\` differs}"
    keeps_config "$usage --pull" "${usage_pull#*For such a recipe}"
    keeps_config "$aur_ref" "${aur_pull_ref#*publishes to}"
    keeps_config "$integ aur-pull" "${integ_aur_pull#*when a hand-written}"
    keeps_config "$integ other-base" "$other_line"
else
    printf 'SKIP: doc guides absent (trimmed source tree), other-base recovery doc rows not run\n'
fi
# Usage: doc_args <documented aurgen command> [config]; prints its arguments one per line. The
# documented [-c <file>] becomes -c <config>, or is dropped when no config is given.
doc_args() {
    local -a words
    local i
    read -ra words <<< "$1"
    [[ "${words[0]:-}" == aurgen ]] || return 1
    for (( i = 1; i < ${#words[@]}; i++ )); do
        case "${words[i]}" in
            '[-c')
                (( i += 1 ))
                [[ "${words[i]:-}" == '<file>]' ]] || return 1
                [[ -z "${2:-}" ]] || printf '%s\n' -c "$2" ;;
            --dry-run|--deploy|aur|aur-pull) printf '%s\n' "${words[i]}" ;;
            *) return 1 ;;
        esac
    done
}
mapfile -t preview_args < <(doc_args "$preview_doc")
mapfile -t pull_args < <(doc_args "$pull_doc")
mapfile -t deploy_args < <(doc_args "$deploy_doc")
[[ "${preview_args[*]}" == '--dry-run aur-pull' ]] || fail "unexpected documented preview: $preview_doc"
[[ "${pull_args[*]}" == aur-pull ]] || fail "unexpected documented pull: $pull_doc"
[[ "${deploy_args[*]}" == '--deploy aur' ]] || fail "unexpected documented regeneration: $deploy_doc"

alt_clone="$clones/testpkg-alt"
setup_aur testpkg-alt "$AUR_FAKE_REMOTE_ALT"
pkgbuild0="$repo/aur/PKGBUILD.0"
[[ -f "$pkgbuild0" ]] || fail "no PKGBUILD.0 to hand-edit"
rm -f "$repo/aur/.PKGBUILD.0.stamp"
sed -i '0,/^pkgname=/s//pkgbase=testpkg-alt\n&/' "$pkgbuild0"
grep -qx 'pkgbase=testpkg-alt' "$pkgbuild0" || fail "could not plant pkgbase in PKGBUILD.0"
# Both clones fall behind; the configured package's clone must stay where it is.
comaint_push testpkg 30 "unrelated rebuild" >/dev/null || exit 1
aur_head=$(git -C "$clone" rev-parse HEAD)
alt_comaint=$(comaint_push testpkg-alt 5 "alt co-maintainer rebuild") || exit 1
if run alt-refused --deploy aur; then
    fail "--deploy aur passed with a behind testpkg-alt clone" alt-refused
fi
grep -Fq "AUR clone $alt_clone is behind origin" "$tmp/alt-refused.err" \
    || fail "alt-refused: the deploy did not refuse the behind recipe clone" alt-refused
# --package cannot pin the recipe's clone, as the guide says.
if run alt-package --dry-run --package testpkg-alt aur-pull; then
    fail "--package testpkg-alt was accepted" alt-package
fi
grep -Fq -- '--package must name testpkg or testpkg-git' "$tmp/alt-package.err" \
    || fail "alt-package: --package was not refused as the guide says" alt-package
# The saved metadata names the recipe's clone, so the documented bare aur-pull picks it.
grep -qx 'pkgbase = testpkg-alt' "$repo/aur/.SRCINFO" || fail "alt: aur/.SRCINFO does not name testpkg-alt" alt-refused
alt_before=$(clone_state "$alt_clone")
run alt-pull-dry "${preview_args[@]}" || fail "the documented preview '$preview_doc' failed for the recipe clone" alt-pull-dry
grep -Fq "[aur-pull] (dry run) Would fast-forward $alt_clone by 1 commit(s)" "$tmp/alt-pull-dry.out" \
    || fail "alt-pull-dry: the preview does not name $alt_clone" alt-pull-dry
[[ "$(clone_state "$alt_clone")" == "$alt_before" ]] || fail "alt-pull-dry: the preview changed the clone" alt-pull-dry
run alt-pull "${pull_args[@]}" || fail "the documented pull '$pull_doc' failed for the recipe clone" alt-pull
grep -Fq "[aur-pull] Fast-forwarded $alt_clone by 1 commit(s)" "$tmp/alt-pull.out" \
    || fail "alt-pull: the recipe clone was not pulled" alt-pull
[[ "$(git -C "$alt_clone" rev-parse HEAD)" == "$alt_comaint" ]] || fail "alt-pull: the recipe clone is not at the co-maintainer's commit" alt-pull
[[ "$(git -C "$clone" rev-parse HEAD)" == "$aur_head" ]] || fail "alt-pull: the configured package's clone moved" alt-pull
run alt-deploy "${deploy_args[@]}" || fail "the documented regeneration '$deploy_doc' failed after the standalone pull" alt-deploy
[[ "$(srcinfo_pkgrel "$repo/aur/.SRCINFO")" == 6 ]] || fail "alt-deploy: aur did not read pkgrel 5 from the pulled recipe clone" alt-deploy
[[ "$(srcinfo_pkgrel "$alt_clone/.SRCINFO")" == 6 ]] || fail "alt-deploy: the recipe clone commit is not pkgrel 6" alt-deploy
[[ "$(git -C "$alt_clone" rev-parse HEAD^)" == "$alt_comaint" ]] \
    || fail "alt-deploy: the deploy commit is not on the co-maintainer's commit" alt-deploy
[[ "$(git -C "$AUR_FAKE_REMOTE_ALT" rev-parse refs/heads/master)" == "$(git -C "$alt_clone" rev-parse HEAD)" ]] \
    || fail "alt-deploy: the deploy commit was not pushed" alt-deploy
[[ "$(git -C "$clone" rev-parse HEAD)" == "$aur_head" ]] || fail "alt: the configured package's clone moved" alt-deploy

# --- 11. The same recovery under -c: an alternate configuration keeps its clones under another
# aur_repo_dir, where testpkg-alt is cloned too and fetches from its own repository. Both
# testpkg-alt clones fall behind; the documented commands, run with the refused run's -c, pull
# and deploy only the selected configuration's clone, and the default clone and its repository
# stay as they were. ---
cfg_clones="$tmp/aurclones-cfg"
cfg="$tmp/cfg-alt/aurgen.install.yaml"
mkdir -p "$tmp/cfg-alt" || exit 1
sed "s|^  aur_repo_dir: .*|  aur_repo_dir: $cfg_clones|" "$repo/aur/aurgen.install.yaml" > "$cfg" || exit 1
grep -Fqx "  aur_repo_dir: $cfg_clones" "$cfg" || fail "could not point the alternate config at $cfg_clones"
cfg_alt_clone="$cfg_clones/testpkg-alt"
cfg_comaint_dir="$tmp/comaint-cfg-testpkg-alt"
setup_aur testpkg-alt "$AUR_FAKE_REMOTE_ALT_CFG" "$cfg_clones" aur-cfg "$cfg_comaint_dir"
mapfile -t cfg_preview_args < <(doc_args "$preview_doc" "$cfg")
mapfile -t cfg_pull_args < <(doc_args "$pull_doc" "$cfg")
mapfile -t cfg_deploy_args < <(doc_args "$deploy_doc" "$cfg")
[[ "${cfg_preview_args[*]}" == "-c $cfg --dry-run aur-pull" ]] || fail "the documented preview drops -c: $preview_doc"
[[ "${cfg_pull_args[*]}" == "-c $cfg aur-pull" ]] || fail "the documented pull drops -c: $pull_doc"
[[ "${cfg_deploy_args[*]}" == "-c $cfg --deploy aur" ]] || fail "the documented regeneration drops -c: $deploy_doc"
cfg_comaint=$(comaint_push testpkg-alt 40 "alt config co-maintainer rebuild" "$cfg_comaint_dir") || exit 1
comaint_push testpkg-alt 50 "default config co-maintainer rebuild" >/dev/null || exit 1
default_alt_before=$(clone_state "$alt_clone")
default_remote_before=$(git -C "$AUR_FAKE_REMOTE_ALT" for-each-ref --format='%(refname) %(objectname)')
aur_head=$(git -C "$clone" rev-parse HEAD)
# Usage: default_untouched <label>; the default configuration's clones and repository did not move.
default_untouched() {
    [[ "$(clone_state "$alt_clone")" == "$default_alt_before" ]] || fail "$1: the default config's testpkg-alt clone changed" "$1"
    [[ "$(git -C "$AUR_FAKE_REMOTE_ALT" for-each-ref --format='%(refname) %(objectname)')" == "$default_remote_before" ]] \
        || fail "$1: the default config's testpkg-alt repository changed" "$1"
    [[ "$(git -C "$clone" rev-parse HEAD)" == "$aur_head" ]] || fail "$1: the default config's testpkg clone moved" "$1"
}
if run cfg-refused -c "$cfg" --deploy aur; then
    fail "-c --deploy aur passed with a behind testpkg-alt clone" cfg-refused
fi
grep -Fq "AUR clone $cfg_alt_clone is behind origin" "$tmp/cfg-refused.err" \
    || fail "cfg-refused: the deploy did not refuse the selected config's behind clone" cfg-refused
grep -qx 'pkgbase = testpkg-alt' "$repo/aur/.SRCINFO" || fail "cfg: aur/.SRCINFO does not name testpkg-alt" cfg-refused
default_untouched cfg-refused
cfg_before=$(clone_state "$cfg_alt_clone")
run cfg-pull-dry "${cfg_preview_args[@]}" || fail "the documented preview '$preview_doc' failed under -c" cfg-pull-dry
grep -Fq "[aur-pull] (dry run) Would fast-forward $cfg_alt_clone by 1 commit(s)" "$tmp/cfg-pull-dry.out" \
    || fail "cfg-pull-dry: the preview does not name $cfg_alt_clone" cfg-pull-dry
[[ "$(clone_state "$cfg_alt_clone")" == "$cfg_before" ]] || fail "cfg-pull-dry: the preview changed the clone" cfg-pull-dry
default_untouched cfg-pull-dry
run cfg-pull "${cfg_pull_args[@]}" || fail "the documented pull '$pull_doc' failed under -c" cfg-pull
grep -Fq "[aur-pull] Fast-forwarded $cfg_alt_clone by 1 commit(s)" "$tmp/cfg-pull.out" \
    || fail "cfg-pull: the selected config's clone was not pulled" cfg-pull
[[ "$(git -C "$cfg_alt_clone" rev-parse HEAD)" == "$cfg_comaint" ]] \
    || fail "cfg-pull: the selected config's clone is not at its co-maintainer's commit" cfg-pull
default_untouched cfg-pull
run cfg-deploy "${cfg_deploy_args[@]}" || fail "the documented regeneration '$deploy_doc' failed under -c" cfg-deploy
[[ "$(srcinfo_pkgrel "$repo/aur/.SRCINFO")" == 41 ]] \
    || fail "cfg-deploy: aur did not read pkgrel 40 from the selected config's clone" cfg-deploy
[[ "$(srcinfo_pkgrel "$cfg_alt_clone/.SRCINFO")" == 41 ]] || fail "cfg-deploy: the selected clone commit is not pkgrel 41" cfg-deploy
[[ "$(git -C "$cfg_alt_clone" rev-parse HEAD^)" == "$cfg_comaint" ]] \
    || fail "cfg-deploy: the deploy commit is not on the selected config's co-maintainer commit" cfg-deploy
[[ "$(git -C "$AUR_FAKE_REMOTE_ALT_CFG" rev-parse refs/heads/master)" == "$(git -C "$cfg_alt_clone" rev-parse HEAD)" ]] \
    || fail "cfg-deploy: the deploy commit was not pushed to the selected config's repository" cfg-deploy
default_untouched cfg-deploy

printf 'PASS: --pull fast-forwards the AUR clone before aur and git\n'
