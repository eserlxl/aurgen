#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen --json aur-deploy and --json aur-push: one result line on stdout, every log,
# git and diff line on stderr, no document on failure. Text output without --json stays.

set -uo pipefail

if ! command -v makepkg >/dev/null 2>&1; then
    echo "test-deploy-json requires a real makepkg to generate .SRCINFO" >&2
    exit 1
fi

SCRIPT="$(realpath -- "$0")"
ROOT="$(dirname "$(dirname "$SCRIPT")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-deploy-json.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" GNUPGHOME="$tmp/gnupg"
export TMPDIR="$tmp" XDG_CACHE_HOME="$tmp/cache"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
mkdir -m 700 "$GNUPGHOME"
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_LOG AURGEN_ERROR_LOG PKGVER PKGREL GIT_SSH_COMMAND

fail() {
    echo "FAIL: $1"
    local name
    for name in "${@:2}"; do
        [[ -f "$tmp/$name.out" ]] && { echo "--- $name stdout ---"; cat "$tmp/$name.out"; }
        [[ -f "$tmp/$name.err" ]] && { echo "--- $name stderr ---"; cat "$tmp/$name.err"; }
    done
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub"
printf '#!/bin/bash\nexit 0\n' > "$stub/gh"
printf '#!/bin/bash\nexit 1\n' > "$stub/gpg"
printf '#!/bin/bash\nexit 1\n' > "$stub/curl"
chmod +x "$stub/gh" "$stub/gpg" "$stub/curl"

repo="$tmp/src"
mkdir -p "$repo"
cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$repo/"
cat >> "$repo/aur/aurgen.install.yaml" << EOF

aur_integration:
  aur_repo_dir: $tmp/aur
  auto_push: false
  commit_message: Update to version {version}
  git_user_name: AURGen Test
  git_user_email: test@example.com
  validate_before_push: false
EOF
git -C "$repo" init -q -b master
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" add -A
git -C "$repo" commit -q -m init
git -C "$repo" tag v9.8.7
git -C "$repo" remote add origin "https://github.com/eserlxl/tmpCleaner.git"

pkg="linux-tmpcleaner-git"
clone="$tmp/aur/$pkg"
git init -q -b master "$clone"
git -C "$clone" config user.email "test@example.com"
git -C "$clone" config user.name "AURGen Test"
upstream="$tmp/upstream.git"
git init -q --bare -b master "$upstream" || exit 1
# The clone's AUR SSH URL is served from the local bare repository.
cat > "$stub/aur-ssh" <<'EOF'
#!/bin/bash
cmd="${*: -1}"
case "$cmd" in
    "git-receive-pack '/linux-tmpcleaner-git.git'"|"git-upload-pack '/linux-tmpcleaner-git.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
esac
exit 1
EOF
chmod +x "$stub/aur-ssh"
export GIT_SSH="$stub/aur-ssh" GIT_SSH_VARIANT=simple GIT_ALLOW_PROTOCOL=file:ssh AUR_FAKE_REMOTE="$upstream"
git -C "$clone" remote add origin "ssh://aur@aur.archlinux.org/$pkg.git" || exit 1
export PATH="$stub:$PATH"

# Usage: run <name> <aurgen args...>; stdout and stderr go to $tmp/<name>.out and .err.
run() {
    local name="$1"
    shift
    (cd "$repo" && "$ROOT/bin/aurgen" -n "$@") >|"$tmp/$name.out" 2>|"$tmp/$name.err"
}

# Usage: expect_json <name> <comma-separated keys> <key=json-value>...
# stdout must be exactly one JSON line with exactly these keys and these values. Types are
# compared too: Python treats 0 and 1 as equal to false and true.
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
    expected = json.loads(value)
    if type(doc[key]) is not type(expected) or doc[key] != expected:
        sys.exit(f"{key} is {doc[key]!r}, expected {value}")
PY
}

deploy_keys="package,version,committed,commit,pushed,dry_run"
push_keys="package,commit,pushed,dry_run"

# expect_json itself accepts genuine booleans and null, and refuses 0 or 1 in their place.
# Usage: check_bool_doc <committed> <pushed> <dry_run>
check_bool_doc() {
    printf '{"committed":%s,"commit":null,"pushed":%s,"dry_run":%s}\n' "$@" >| "$tmp/bool.out"
    expect_json bool committed,commit,pushed,dry_run committed=true commit=null pushed=false dry_run=true
}
check_bool_doc true false true
for values in "1 false true" "true 0 true" "true false 1"; do
    read -ra row <<< "$values"
    if (check_bool_doc "${row[@]}") >/dev/null 2>&1; then
        fail "expect_json accepted a number for a boolean" bool
    fi
done

run git git || fail "aurgen git failed" git
srcinfo="$repo/aur/.SRCINFO"
pkgver=$(awk -F ' = ' '/^[[:space:]]*pkgver[[:space:]]*=/ { print $2; exit }' "$srcinfo") || exit 1
pkgrel=$(awk -F ' = ' '/^[[:space:]]*pkgrel[[:space:]]*=/ { print $2; exit }' "$srcinfo") || exit 1
[[ -n "$pkgver" && -n "$pkgrel" ]] || fail "git mode .SRCINFO has no pkgver or pkgrel"
version="\"$pkgver-$pkgrel\""

# Refused before anything runs: --rollback has no result document. --json --deploy is
# one aur or git run with a merged document; tests/test-git-deploy-json.sh checks it.
if run json-rollback --json aur-deploy --rollback; then
    fail "--json aur-deploy --rollback succeeded" json-rollback
fi
grep -Fq -- '--json cannot be combined with --rollback' "$tmp/json-rollback.err" || fail "--json --rollback was not refused by the CLI check" json-rollback
[[ ! -s "$tmp/json-rollback.out" ]] || fail "refused --json --rollback wrote stdout" json-rollback

# A dry run previews on stderr and reports no commit: the clone has none yet.
run dry --dry-run --json aur-deploy || fail "--dry-run --json aur-deploy failed" dry
expect_json dry "$deploy_keys" package="\"$pkg\"" version="$version" committed=false commit=null pushed=false dry_run=true
grep -Eq '^(---|\+\+\+) .*PKGBUILD' "$tmp/dry.err" || fail "dry-run diff preview is not on stderr" dry
grep -Fq "Update to version $pkgver-$pkgrel" "$tmp/dry.err" || fail "dry-run commit message is not on stderr" dry
if git -C "$clone" rev-parse --verify --quiet HEAD >/dev/null; then
    fail "--dry-run --json aur-deploy created a commit" dry
fi
# The same preview without --json keeps its text on stdout.
run dry-text --dry-run aur-deploy || fail "--dry-run aur-deploy failed" dry-text
grep -Eq '^(---|\+\+\+) .*PKGBUILD' "$tmp/dry-text.out" || fail "text dry run lost its diff on stdout" dry-text
grep -Fq "Dry run: nothing was copied, committed or pushed" "$tmp/dry-text.out" || fail "text dry run lost its notice" dry-text
if grep -Fq '{"package"' "$tmp/dry-text.out" "$tmp/dry-text.err"; then
    fail "dry run without --json printed a JSON document" dry-text
fi

# auto_push: false commits in the clone and pushes nothing.
run deploy1 --json aur-deploy || fail "--json aur-deploy failed" deploy1
head1=$(git -C "$clone" rev-parse HEAD) || fail "--json aur-deploy did not commit" deploy1
expect_json deploy1 "$deploy_keys" package="\"$pkg\"" version="$version" committed=true commit="\"$head1\"" pushed=false dry_run=false
grep -Fq "Package has been committed to local AUR repository" "$tmp/deploy1.err" || fail "deploy log is not on stderr" deploy1
if git -C "$upstream" rev-parse --verify --quiet refs/heads/master >/dev/null; then
    fail "auto_push: false pushed" deploy1
fi
# Both commit-only hints pin the deployed clone, so the push run as printed does not act
# on whichever sibling aur/.SRCINFO names by then.
for hint in "[aur-integration] Auto-push disabled. Run 'aurgen aur-push --package $pkg' to push changes" \
    "[aur-deploy] Run 'aurgen aur-push --package $pkg' to push to AUR"; do
    grep -Fxq "$hint" "$tmp/deploy1.err" || fail "deploy1 lacks the hint: $hint" deploy1
done

# Nothing to commit the second time.
run deploy2 --json aur-deploy || fail "second --json aur-deploy failed" deploy2
expect_json deploy2 "$deploy_keys" package="\"$pkg\"" committed=false commit="\"$head1\"" pushed=false dry_run=false

# The push preview and the push.
run push-dry --dry-run --json aur-push || fail "--dry-run --json aur-push failed" push-dry
expect_json push-dry "$push_keys" package="\"$pkg\"" commit="\"$head1\"" pushed=false dry_run=true
grep -Fq "Would push 1 commit(s)" "$tmp/push-dry.err" || fail "push preview message is not on stderr" push-dry
run push1 --json aur-push || fail "--json aur-push failed" push1
expect_json push1 "$push_keys" package="\"$pkg\"" commit="\"$head1\"" pushed=true dry_run=false
[[ "$(git -C "$upstream" rev-parse refs/heads/master)" == "$head1" ]] || fail "upstream master is not the reported commit" push1
grep -Fq "AUR web:" "$tmp/push1.err" || fail "AUR web line is not on stderr" push1
run push2 --json aur-push || fail "second --json aur-push failed" push2
expect_json push2 "$push_keys" package="\"$pkg\"" commit="\"$head1\"" pushed=false dry_run=false
run push-text aur-push || fail "aur-push without --json failed" push-text
grep -Fxq "[aur-push] Nothing to push" "$tmp/push-text.out" || fail "aur-push without --json lost its text on stdout" push-text

# A deploy that fails prints no document and exits non-zero.
cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.good" || exit 1
printf 'pkgname=(\n' >> "$repo/aur/PKGBUILD"
if run broken --json aur-deploy; then
    fail "--json aur-deploy with a broken PKGBUILD succeeded" broken
fi
[[ ! -s "$tmp/broken.out" ]] || fail "failed --json aur-deploy wrote stdout" broken
grep -Fq "Could not regenerate .SRCINFO" "$tmp/broken.err" || fail "failed --json aur-deploy did not report the cause" broken
cp "$tmp/PKGBUILD.good" "$repo/aur/PKGBUILD" || exit 1

# A change committed with auto_push: false, then pushed by a deploy that has nothing new to commit.
printf '# json change\n' >> "$repo/aur/PKGBUILD"
# The run reads a -c config whose path needs quoting; both hints keep it, %q-quoted.
cfg="$tmp/my cfg\\dir/aurgen.install.yaml"
mkdir -p -- "${cfg%/*}" && cp -- "$repo/aur/aurgen.install.yaml" "$cfg" || exit 1
run deploy3 -c "$cfg" --json aur-deploy || fail "--json aur-deploy of a change failed" deploy3
head3=$(git -C "$clone" rev-parse HEAD) || exit 1
[[ "$head3" != "$head1" ]] || fail "changed PKGBUILD did not commit" deploy3
expect_json deploy3 "$deploy_keys" committed=true commit="\"$head3\"" pushed=false
quoted_cfg=$(printf %q "$cfg")
for hint in "[aur-integration] Auto-push disabled. Run 'aurgen -c $quoted_cfg aur-push --package $pkg' to push changes" \
    "[aur-deploy] Run 'aurgen -c $quoted_cfg aur-push --package $pkg' to push to AUR"; do
    grep -Fxq "$hint" "$tmp/deploy3.err" || fail "deploy3 lacks the hint: $hint" deploy3
done
sed -i 's/^  auto_push: false$/  auto_push: true/' "$repo/aur/aurgen.install.yaml" || exit 1
grep -Fxq '  auto_push: true' "$repo/aur/aurgen.install.yaml" || fail "could not enable auto_push"
run deploy4 --json aur-deploy || fail "--json aur-deploy with auto_push failed" deploy4
expect_json deploy4 "$deploy_keys" committed=false commit="\"$head3\"" pushed=true dry_run=false
[[ "$(git -C "$upstream" rev-parse refs/heads/master)" == "$head3" ]] || fail "earlier unpushed commit was not pushed" deploy4

# A new change with auto_push: true is committed and pushed in one run.
printf '# pushed change\n' >> "$repo/aur/PKGBUILD"
run deploy5 --json aur-deploy || fail "--json aur-deploy commit and push failed" deploy5
head5=$(git -C "$clone" rev-parse HEAD) || exit 1
expect_json deploy5 "$deploy_keys" committed=true commit="\"$head5\"" pushed=true dry_run=false
[[ "$(git -C "$upstream" rev-parse refs/heads/master)" == "$head5" ]] || fail "auto_push deploy did not push the reported commit" deploy5
grep -Fq "Package has been pushed to AUR" "$tmp/deploy5.err" || fail "auto_push deploy log is not on stderr" deploy5

# Without --json the deploy text stays on stdout.
printf '# text change\n' >> "$repo/aur/PKGBUILD"
run deploy-text aur-deploy || fail "aur-deploy without --json failed" deploy-text
grep -Fxq "[aur-deploy] Package has been pushed to AUR and should be available shortly" "$tmp/deploy-text.out" \
    || fail "aur-deploy without --json lost its text on stdout" deploy-text
if grep -Fq '{"package"' "$tmp/deploy-text.out" "$tmp/deploy-text.err"; then
    fail "aur-deploy without --json printed a JSON document" deploy-text
fi

echo "test-deploy-json: all checks passed"
