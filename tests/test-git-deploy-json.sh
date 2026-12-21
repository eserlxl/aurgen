#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen --json git prints one result line on stdout and every log on stderr. With --deploy,
# aur and git print one document: the mode's fields plus "deploy" holding the aur-deploy
# document. A failed generation or deploy prints nothing on stdout. Text runs stay unchanged.

set -uo pipefail

for tool in makepkg vercmp python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "test-git-deploy-json requires $tool" >&2
        exit 1
    fi
done

ROOT="$(dirname "$(dirname "$(realpath -- "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-git-deploy-json.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache" GNUPGHOME="$tmp/gnupg" TMPDIR="$tmp"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
mkdir -m 700 "$GNUPGHOME"
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_LOG AURGEN_ERROR_LOG PKGVER PKGREL GIT_SSH_COMMAND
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

# gh answers like a repository without releases; gpg writes a stub signature.
stub="$tmp/bin"
mkdir -p "$stub"
cat > "$stub/gh" <<'EOF'
#!/bin/bash
case "$1 $2" in
    "auth status"|"release upload"|"release create") exit 0 ;;
esac
exit 1
EOF
cat > "$stub/gpg" <<'EOF'
#!/bin/bash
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
# MAKEPKG_FAIL=1 fails .SRCINFO generation inside the mode. With BUILT_VERSION set, a
# --build-only build writes that pkgver back as a VCS build does and prints to stdout.
real_makepkg="$(command -v makepkg)"
cat > "$stub/makepkg" <<EOF
#!/bin/bash
[[ -z "\${MAKEPKG_FAIL:-}" ]] || { echo "makepkg: MAKEPKG_FAIL is set" >&2; exit 1; }
[[ " \$* " != *" --verifysource "* ]] || exit 0
if [[ -n "\${BUILT_VERSION:-}" ]]; then
    case "\$1" in
        -sf)
            sed -i "s/^pkgver=.*/pkgver=\$BUILT_VERSION/" PKGBUILD || exit 1
            echo "stub makepkg: build output"
            : >| testpkg-git-stub.pkg.tar.zst
            exit 0 ;;
        --packagelist) printf '%s\n' "\$PWD/testpkg-git-stub.pkg.tar.zst"; exit 0 ;;
    esac
fi
exec $(printf '%q' "$real_makepkg") "\$@"
EOF
printf '#!/bin/bash\necho "stub namcap: no findings"\nexit 0\n' > "$stub/namcap"
printf '#!/bin/bash\n[[ " $* " != *" -w "* ]] || printf "\\n404"\nexit 22\n' > "$stub/curl"
# Each AUR SSH URL is served from a local bare repository of the same name.
cat > "$stub/aur-ssh" <<'EOF'
#!/bin/bash
cmd="${*: -1}"
re="^(git-receive-pack|git-upload-pack) '/([A-Za-z0-9._+-]+)\.git'$"
if [[ "$cmd" =~ $re ]]; then
    exec "${BASH_REMATCH[1]}" "$AUR_FAKE_REMOTES/${BASH_REMATCH[2]}.git"
fi
exit 1
EOF
chmod +x "$stub"/*
export PATH="$stub:$PATH"
export GIT_SSH="$stub/aur-ssh" GIT_SSH_VARIANT=simple GIT_ALLOW_PROTOCOL=file:ssh AUR_FAKE_REMOTES="$tmp/aur-remotes"

# A tagged project whose GitHub URL is served by a local bare repository. The config stays
# untracked in aur/ so rows can change it without dirtying the worktree.
repo="$tmp/project"
origin="$tmp/origin.git"
git init -q --bare "$origin" || exit 1
git init -q -b master "$repo" || exit 1
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" remote add origin "https://github.com/testuser/testpkg.git"
git -C "$repo" config "url.$origin.insteadOf" "https://github.com/testuser/testpkg.git"
printf 'all:\n\t@true\ncheck:\n\t@true\n' > "$repo/Makefile"
printf 'demo package\n' > "$repo/README.md"
printf '1.0.0\n' > "$repo/VERSION"
git -C "$repo" add Makefile README.md VERSION
git -C "$repo" commit -q -m init
git -C "$repo" tag -a v1.0.0 -m v1.0.0
git -C "$repo" push -q origin master refs/tags/v1.0.0 || exit 1
mkdir -p "$repo/aur"

# Usage: write_config [extra package lines...]
write_config() {
    local line
    {
        printf 'package:\n  name: testpkg\n  description: demo package\n'
        for line in "$@"; do
            printf '  %s\n' "$line"
        done
        printf 'aur_integration:\n  aur_repo_dir: %s\n  auto_push: %s\n' "$tmp/aurclones" "${AUTO_PUSH:-false}"
        printf '  commit_message: Update to version {version}\n  git_user_name: AURGen Test\n'
        printf '  git_user_email: test@example.com\n  validate_before_push: false\n'
    } >| "$repo/aur/aurgen.install.yaml"
}
write_config

# Empty AUR clones and the bare repositories their ssh URLs reach.
for name in testpkg testpkg-git; do
    git init -q --bare -b master "$AUR_FAKE_REMOTES/$name.git" || exit 1
    git init -q -b master "$tmp/aurclones/$name" || exit 1
    git -C "$tmp/aurclones/$name" config user.email "test@example.com"
    git -C "$tmp/aurclones/$name" config user.name "AURGen Test"
    git -C "$tmp/aurclones/$name" remote add origin "ssh://aur@aur.archlinux.org/$name.git" || exit 1
done
git_clone="$tmp/aurclones/testpkg-git"
aur_clone="$tmp/aurclones/testpkg"

# Usage: run <name> <aurgen args...>; stdout and stderr go to $tmp/<name>.out and .err.
run() {
    local name="$1"
    shift
    (cd "$repo" && "$ROOT/bin/aurgen" -n --no-wait "$@" </dev/null) >|"$tmp/$name.out" 2>|"$tmp/$name.err"
}

# Usage: expect_json <name> <comma-separated keys> <path=json-value>...
# stdout must be exactly one JSON line with exactly these top-level keys and these values;
# a path is a key or deploy.<key>, and deploy.keys=<comma-separated keys> checks the nested keys.
# Types are compared too: Python treats 0 and 1 as equal to false and true.
expect_json() {
    local name="$1"
    shift
    python3 - "$tmp/$name.out" "$@" <<'PY' || fail "$name: stdout is not the expected JSON line" "$name"
import json, sys
path, keys, *pairs = sys.argv[1:]
text = open(path, encoding="utf-8").read()
lines = text.splitlines()
if len(lines) != 1 or not text.endswith("\n"):
    sys.exit(f"expected exactly one line on stdout, got {text!r}")
doc = json.loads(lines[0])
if list(doc) != keys.split(","):
    sys.exit(f"keys {list(doc)} are not {keys}")
for pair in pairs:
    key, _, value = pair.partition("=")
    node = doc
    if key.startswith("deploy."):
        node, key = doc["deploy"], key[len("deploy."):]
        if key == "keys":
            if list(node) != value.split(","):
                sys.exit(f"deploy keys {list(node)} are not {value}")
            continue
    expected = json.loads(value)
    if type(node[key]) is not type(expected) or node[key] != expected:
        sys.exit(f"{pair.partition('=')[0]} is {node[key]!r}, expected {value}")
PY
}

# Usage: json_field <name> <python expression on doc>
json_field() {
    python3 -c 'import json, sys; doc = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$tmp/$1.out" "$2"
}

# Usage: expect_failed_quietly <name>: non-zero exit already checked; stdout must be empty
# and no step document may be left behind.
expect_failed_quietly() {
    [[ ! -s "$tmp/$1.out" ]] || fail "$1: a failed run wrote stdout" "$1"
    if compgen -G "$tmp/aurgen-json.*" >/dev/null; then
        fail "$1: the step documents were not removed" "$1"
    fi
}

srcinfo_version() {
    local pkgver pkgrel
    pkgver=$(awk -F ' = ' '/^[[:space:]]*pkgver[[:space:]]*=/ { print $2; exit }' "$1") || return 1
    pkgrel=$(awk -F ' = ' '/^[[:space:]]*pkgrel[[:space:]]*=/ { print $2; exit }' "$1") || return 1
    [[ -n "$pkgver" && -n "$pkgrel" ]] || return 1
    printf '"%s-%s"' "$pkgver" "$pkgrel"
}

git_keys="package,version,branch,dry_run"
aur_keys="package,version,release_tag,tarball_url,release,uploaded,dry_run"
deploy_keys="package,version,committed,commit,pushed,dry_run"

# expect_json itself accepts genuine booleans and null, and refuses 0 or 1 in their place,
# at the top level and inside "deploy".
# Usage: check_bool_doc <dry_run> <deploy.committed> <deploy.pushed> <deploy.dry_run>
check_bool_doc() {
    printf '{"branch":null,"dry_run":%s,"deploy":{"committed":%s,"commit":null,"pushed":%s,"dry_run":%s}}\n' \
        "$@" >| "$tmp/bool.out"
    expect_json bool branch,dry_run,deploy branch=null dry_run=false deploy.keys=committed,commit,pushed,dry_run \
        deploy.committed=true deploy.commit=null deploy.pushed=false deploy.dry_run=true
}
check_bool_doc false true false true
for values in "0 true false true" "false 1 false true" "false true 0 true" "false true false 1"; do
    read -ra row <<< "$values"
    if (check_bool_doc "${row[@]}") >/dev/null 2>&1; then
        fail "expect_json accepted a number for a boolean" bool
    fi
done

# --- --json git: one document; logs on stderr. ---
run git-json --json git || fail "--json git failed" git-json
version=$(srcinfo_version "$repo/aur/.SRCINFO") || fail "git mode .SRCINFO has no pkgver or pkgrel" git-json
expect_json git-json "$git_keys" package='"testpkg-git"' version="$version" branch='"master"' dry_run=false
grep -Fxq "[git] PKGBUILD.git generated and copied to PKGBUILD." "$tmp/git-json.err" || fail "--json git log is not on stderr" git-json

run git-json-dry --json --dry-run git || fail "--json --dry-run git failed" git-json-dry
dry_version=$(srcinfo_version "$repo/aur/dry-run/.SRCINFO") || fail "dry-run .SRCINFO has no pkgver or pkgrel" git-json-dry
expect_json git-json-dry "$git_keys" package='"testpkg-git"' version="$dry_version" branch='"master"' dry_run=true

# --build-only reports the pkgver the build wrote back; build output stays on stderr.
BUILT_VERSION=1.0.0.r1.gabcdef0 run git-json-build --json --build-only git || fail "--json --build-only git failed" git-json-build
expect_json git-json-build "$git_keys" package='"testpkg-git"' version='"1.0.0.r1.gabcdef0-1"' branch='"master"' dry_run=false
grep -Fxq "stub makepkg: build output" "$tmp/git-json-build.err" || fail "build output is not on stderr" git-json-build

# package.git_branch is reported as written, even when origin does not know it.
write_config 'git_branch: develop'
run git-json-branch --json git || fail "--json git with package.git_branch failed" git-json-branch
expect_json git-json-branch "$git_keys" branch='"develop"'
grep -Fq "package.git_branch 'develop' is not a known origin branch" "$tmp/git-json-branch.err" \
    || fail "package.git_branch warning is not on stderr" git-json-branch
write_config

# A detached checkout leaves #branch= out of the source: branch is null.
git -C "$repo" checkout -q --detach || exit 1
run git-json-detached --json git || fail "--json git on a detached HEAD failed" git-json-detached
expect_json git-json-detached "$git_keys" branch=null
git -C "$repo" checkout -q master || exit 1

# Text git keeps its log on stdout and prints no document.
run git-text git || fail "git without --json failed" git-text
grep -Fxq "[git] PKGBUILD.git generated and copied to PKGBUILD." "$tmp/git-text.out" || fail "git without --json lost its text on stdout" git-text
if grep -Fq '{"package"' "$tmp/git-text.out" "$tmp/git-text.err"; then
    fail "git without --json printed a JSON document" git-text
fi

# A generation failure inside the mode prints no document, with or without --deploy.
if MAKEPKG_FAIL=1 run git-json-bad --json git; then
    fail "--json git with a failing .SRCINFO generation succeeded" git-json-bad
fi
expect_failed_quietly git-json-bad
grep -Fq "makepkg: MAKEPKG_FAIL is set" "$tmp/git-json-bad.err" || fail "--json git did not fail in .SRCINFO generation" git-json-bad
if MAKEPKG_FAIL=1 run git-deploy-bad --json --deploy git; then
    fail "--json --deploy git with a failing .SRCINFO generation succeeded" git-deploy-bad
fi
expect_failed_quietly git-deploy-bad
grep -Fq "makepkg: MAKEPKG_FAIL is set" "$tmp/git-deploy-bad.err" || fail "--json --deploy git did not fail in .SRCINFO generation" git-deploy-bad
if git -C "$git_clone" rev-parse --verify --quiet HEAD >/dev/null; then
    fail "--json --deploy git deployed after a failed generation" git-deploy-bad
fi

# --- --json --deploy git: one merged document. ---
run git-deploy-dry --json --deploy --dry-run git || fail "--json --deploy --dry-run git failed" git-deploy-dry
expect_json git-deploy-dry "$git_keys,deploy" package='"testpkg-git"' branch='"master"' dry_run=true \
    deploy.keys="$deploy_keys" deploy.package='"testpkg-git"' deploy.version="$dry_version" deploy.committed=false \
    deploy.commit=null deploy.pushed=false deploy.dry_run=true
grep -Fq "Update to version" "$tmp/git-deploy-dry.err" || fail "dry-run deploy preview is not on stderr" git-deploy-dry
if git -C "$git_clone" rev-parse --verify --quiet HEAD >/dev/null; then
    fail "--json --deploy --dry-run git created a commit" git-deploy-dry
fi

run git-deploy --json --deploy git || fail "--json --deploy git failed" git-deploy
git_head=$(git -C "$git_clone" rev-parse HEAD) || fail "--json --deploy git did not commit" git-deploy
version=$(srcinfo_version "$repo/aur/.SRCINFO") || exit 1
expect_json git-deploy "$git_keys,deploy" package='"testpkg-git"' version="$version" branch='"master"' dry_run=false \
    deploy.keys="$deploy_keys" deploy.package='"testpkg-git"' deploy.version="$version" deploy.committed=true \
    deploy.commit="\"$git_head\"" deploy.pushed=false deploy.dry_run=false
grep -Fq "Package has been committed to local AUR repository" "$tmp/git-deploy.err" || fail "deploy log is not on stderr" git-deploy
if git -C "$AUR_FAKE_REMOTES/testpkg-git.git" rev-parse --verify --quiet refs/heads/master >/dev/null; then
    fail "auto_push: false pushed" git-deploy
fi
if compgen -G "$tmp/aurgen-json.*" >/dev/null; then
    fail "--json --deploy git left its step documents behind" git-deploy
fi

# A deploy failure after a successful generation prints no document.
: > "$git_clone/.git/index.lock"
if run git-deploy-locked --json --deploy git; then
    fail "--json --deploy git with a locked AUR clone succeeded" git-deploy-locked
fi
expect_failed_quietly git-deploy-locked
grep -Fq "[git] PKGBUILD.git generated and copied to PKGBUILD." "$tmp/git-deploy-locked.err" \
    || fail "the locked-clone row did not reach the deploy step" git-deploy-locked
grep -Fq "index.lock" "$tmp/git-deploy-locked.err" || fail "the locked-clone row did not report the lock" git-deploy-locked
rm -f -- "$git_clone/.git/index.lock"

# auto_push: true pushes the earlier commit: nothing new is committed.
AUTO_PUSH=true write_config
run git-deploy-push --json --deploy git || fail "--json --deploy git with auto_push failed" git-deploy-push
expect_json git-deploy-push "$git_keys,deploy" package='"testpkg-git"' deploy.committed=false \
    deploy.commit="\"$git_head\"" deploy.pushed=true deploy.dry_run=false
[[ "$(git -C "$AUR_FAKE_REMOTES/testpkg-git.git" rev-parse refs/heads/master)" == "$git_head" ]] \
    || fail "upstream master is not the reported commit" git-deploy-push
write_config

# Text git --deploy keeps its text on stdout.
run git-deploy-text --deploy git || fail "git --deploy without --json failed" git-deploy-text
grep -Fxq "[git] PKGBUILD.git generated and copied to PKGBUILD." "$tmp/git-deploy-text.out" \
    || fail "git --deploy without --json lost the mode text on stdout" git-deploy-text
grep -Fq "[aur-deploy]" "$tmp/git-deploy-text.out" || fail "git --deploy without --json lost the deploy text on stdout" git-deploy-text
if grep -Fq '{"package"' "$tmp/git-deploy-text.out" "$tmp/git-deploy-text.err"; then
    fail "git --deploy without --json printed a JSON document" git-deploy-text
fi

# --- --json --deploy aur: the release document plus "deploy". ---
run aur-deploy-dry --json --deploy --dry-run aur || fail "--json --deploy --dry-run aur failed" aur-deploy-dry
expect_json aur-deploy-dry "$aur_keys,deploy" package='"testpkg"' dry_run=true \
    deploy.keys="$deploy_keys" deploy.package='"testpkg"' deploy.committed=false deploy.commit=null \
    deploy.pushed=false deploy.dry_run=true
if git -C "$aur_clone" rev-parse --verify --quiet HEAD >/dev/null; then
    fail "--json --deploy --dry-run aur created a commit" aur-deploy-dry
fi

run aur-deploy --json --deploy aur || fail "--json --deploy aur failed" aur-deploy
aur_head=$(git -C "$aur_clone" rev-parse HEAD) || fail "--json --deploy aur did not commit" aur-deploy
expect_json aur-deploy "$aur_keys,deploy" package='"testpkg"' version='"1.0.0-1"' release_tag='"v1.0.0"' dry_run=false \
    deploy.keys="$deploy_keys" deploy.package='"testpkg"' deploy.version='"1.0.0-1"' deploy.committed=true \
    deploy.commit="\"$aur_head\"" deploy.pushed=false deploy.dry_run=false
[[ "$(json_field aur-deploy 'doc["release"]')" == created ]] || fail "--json --deploy aur did not report the created release" aur-deploy

# Standalone --json aur keeps its own document, without "deploy".
run aur-json --json --dry-run aur || fail "--json --dry-run aur failed" aur-json
expect_json aur-json "$aur_keys" package='"testpkg"' dry_run=true

# --json --rollback stays refused.
if run json-rollback --json aur-deploy --rollback; then
    fail "--json aur-deploy --rollback succeeded" json-rollback
fi
grep -Fq -- '--json cannot be combined with --rollback' "$tmp/json-rollback.err" || fail "--json --rollback was not refused" json-rollback
[[ ! -s "$tmp/json-rollback.out" ]] || fail "refused --json --rollback wrote stdout" json-rollback

# The docs must say --json --deploy prints one merged document, and list the standalone
# aur-deploy and aur-push documents. Skipped when the tree ships without doc/.
if [[ -d "$ROOT/doc" ]]; then
    quick_row=$(grep -F -- '| `aurgen --json aur` |' "$ROOT/doc/AUR-QUICK-REFERENCE.md")
    [[ -n "$quick_row" ]] || fail "doc/AUR-QUICK-REFERENCE.md has no \`aurgen --json aur\` row"
    [[ "$quick_row" != *'not with'* ]] || fail "doc/AUR-QUICK-REFERENCE.md still says --json aur excludes --deploy: $quick_row"
    [[ "$quick_row" == *'--deploy'*'nested `deploy` object'* ]] \
        || fail "doc/AUR-QUICK-REFERENCE.md --json aur row does not name the nested deploy object: $quick_row"
    json_entry=$(grep -F -- '- **`--json`**:' "$ROOT/doc/AUR.md")
    [[ -n "$json_entry" ]] || fail "doc/AUR.md has no --json option entry"
    for want in '`aur-deploy` (writes one JSON object with `package`, `version`, `committed`, `commit`, `pushed`, and `dry_run`' \
        '`aur-push` (writes one JSON object with `package`, `commit`, `pushed`, and `dry_run`'; do
        [[ "$json_entry" == *"$want"* ]] || fail "doc/AUR.md --json entry does not say: $want"
    done
fi

echo "test-git-deploy-json: all checks passed"
