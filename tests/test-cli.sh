#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Unknown options are parse errors, not a missing GNU getopt.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-cli.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

fail() {
    printf '%s\n' "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat "$2"
    fi
    exit 1
}

# Check runner isolation before this fixture replaces any destinations.
if [[ -n "${AURGEN_TEST_STATE_ROOT:-}" ]]; then
    [[ "$HOME" == "$AURGEN_TEST_STATE_ROOT/home" && "${XDG_CONFIG_HOME:-}" == "$AURGEN_TEST_STATE_ROOT/config" ]] || fail "runner did not isolate HOME and XDG_CONFIG_HOME"
    [[ "${TMPDIR:-}" == "$AURGEN_TEST_STATE_ROOT/tmp" && "$tmp" == "$AURGEN_TEST_STATE_ROOT/tmp/"* ]] || fail "runner did not isolate TMPDIR"
    global_config="$(env GIT_CONFIG_COUNT=0 git config --global --list)" || fail "runner global Git config is unreadable"
    [[ -z "$global_config" ]] || fail "runner inherited global Git config after fixture overrides"
    [[ -z "${RELEASE+x}" ]] || fail "runner kept the caller's RELEASE=$RELEASE"
    [[ -z "${REPO_NAME+x}" && -z "${DRY_RUN+x}" && -z "${NO_WAIT+x}" && -z "${ALLOW_DIRTY+x}" && -z "${AUR_PREVIEW_SRCINFO+x}" && -z "${AURGEN_CONFIG_FILE+x}" && -z "${AURGEN_MAKEPKG_FLAGS+x}" && -z "${AURGEN_NOCHECK+x}" && -z "${AURGEN_NON_INTERACTIVE+x}" && -z "${AURGEN_OVERWRITE_ASSETS+x}" && -z "${nocheck+x}" && -z "${build_only+x}" && -z "${AURGEN_JSON+x}" && -z "${AURGEN_STATUS_DIFF+x}" && -z "${AURGEN_ROLLBACK+x}" && -z "${AURGEN_CONFIG_ACTION+x}" && -z "${PKG_URL+x}" && -z "${PKG_EPOCH+x}" && -z "${PKG_REPLACES+x}" && -z "${PKG_OPTIONS+x}" ]] || fail "runner kept caller CLI/env overrides"
fi

export AURGEN_LOG="$tmp/aurgen.log"
export AURGEN_ERROR_LOG="$tmp/aurgen-error.log"
# bin/aurgen creates its state dir and aur mode reads the AUR clone dir; keep both in tmp.
export XDG_STATE_HOME="$tmp/state"
export XDG_DATA_HOME="$tmp/data"
export XDG_CACHE_HOME="$tmp/cache"
export HOME="$tmp/home"
export XDG_CONFIG_HOME="$tmp/config"
export GNUPGHOME="$tmp/gnupg"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
mkdir -m 700 "$GNUPGHOME"
unset RELEASE AURGEN_LIB_DIR AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CHROOT_DIR AURGEN_CONFIG_FILE AURGEN_MAKEPKG_FLAGS AURGEN_NOCHECK AURGEN_NON_INTERACTIVE AURGEN_OVERWRITE_ASSETS AURGEN_JSON AURGEN_STATUS_DIFF AURGEN_ROLLBACK AURGEN_CONFIG_ACTION \
    GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT ALLOW_DIRTY SOURCE_DATE_EPOCH nocheck build_only COLOR NO_COLOR CI DEBUG_LEVEL \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO \
    PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

(
    cd "$tmp" || exit 1
    umask 022
    export XDG_STATE_HOME="$tmp/explicit-state"
    "$ROOT/bin/aurgen" --version >/dev/null || fail "could not open external logs"
    [[ ! -e "$XDG_STATE_HOME/aurgen" ]] || fail "external logs created an unused state directory"

    export AURGEN_LOG=explicit-state/aurgen/output.log AURGEN_ERROR_LOG="$XDG_STATE_HOME/aurgen/error.log"
    "$ROOT/bin/aurgen" --version >/dev/null || fail "could not open explicit logs in a fresh state directory"
    [[ -f "$AURGEN_LOG" && -f "$AURGEN_ERROR_LOG" ]] || fail "missing explicit log files"
    [[ "$(stat -c %a "$XDG_STATE_HOME/aurgen")" == 700 ]] || fail "explicit logs need a private state directory"
    [[ -z "$(find "$XDG_STATE_HOME/aurgen" -maxdepth 1 -name 'run.*' -print -quit)" ]] || fail "explicit logs allocated a run directory"
) || exit 1

# Without overrides, each run's logs live in a fresh run.* directory, never directly under the state directory.
(
    cd "$tmp" || exit 1
    unset AURGEN_LOG AURGEN_ERROR_LOG
    export XDG_STATE_HOME="$tmp/default-state"
    "$ROOT/bin/aurgen" --version >/dev/null 2>"$tmp/default-logs.err" || fail "could not open default logs" "$tmp/default-logs.err"
    mapfile -t found < <(find "$XDG_STATE_HOME" -name aurgen.log)
    [[ ${#found[@]} -eq 1 && "${found[0]}" == "$XDG_STATE_HOME"/aurgen/run.*/aurgen.log ]] || fail "default aurgen.log is not inside a run.* directory: ${found[*]}"
    [[ -f "${found[0]%/*}/aurgen-error.log" ]] || fail "default aurgen-error.log is not beside aurgen.log"
    grep -Fxq "[aurgen] Output log at ${found[0]}" "$tmp/default-logs.err" || fail "default log path was not printed on stderr" "$tmp/default-logs.err"
) || exit 1

# A default run prunes run.* directories older than the 30-day retention, and nothing else.
(
    cd "$tmp" || exit 1
    export XDG_STATE_HOME="$tmp/prune-state"
    state="$XDG_STATE_HOME/aurgen"
    outside="$tmp/prune-outside"
    mkdir -p "$XDG_STATE_HOME" || exit 1
    mkdir -m 700 "$state" || exit 1
    mkdir -p "$state/run.aged0001" "$state/run.recent01" "$outside" || exit 1
    printf 'old\n' > "$state/run.aged0001/aurgen.log"
    printf 'recent\n' > "$state/run.recent01/aurgen.log"
    printf 'keep\n' > "$outside/keep.txt"
    ln -s "$outside" "$state/run.link0001" || exit 1
    printf 'backup\n' > "$state/config.recovery.20250101.1"
    touch -d '40 days ago' "$state/run.aged0001" "$outside" "$state/config.recovery.20250101.1" || exit 1
    touch -h -d '40 days ago' "$state/run.link0001" || exit 1

    # Explicit logs allocate no run directory, so they prune nothing.
    AURGEN_LOG="$tmp/prune-explicit.log" AURGEN_ERROR_LOG="$tmp/prune-explicit-error.log" \
        "$ROOT/bin/aurgen" --version >/dev/null || fail "could not open explicit logs beside aged run directories"
    [[ -d "$state/run.aged0001" ]] || fail "a run with explicit logs pruned an aged run directory"

    unset AURGEN_LOG AURGEN_ERROR_LOG
    "$ROOT/bin/aurgen" --version >/dev/null 2>"$tmp/prune.err" || fail "default run failed beside aged run directories" "$tmp/prune.err"
    [[ ! -e "$state/run.aged0001" ]] || fail "aged run directory was not pruned"
    [[ -f "$state/run.recent01/aurgen.log" ]] || fail "recent run directory was pruned"
    [[ -L "$state/run.link0001" && -f "$outside/keep.txt" ]] || fail "pruning followed or removed a run.* symlink"
    [[ -f "$state/config.recovery.20250101.1" ]] || fail "pruning removed a recovery backup"
    new_log="$(sed -n 's/^\[aurgen\] Output log at //p' "$tmp/prune.err")"
    [[ "$new_log" == "$state"/run.*/aurgen.log && -f "$new_log" && -f "${new_log%/*}/aurgen-error.log" ]] \
        || fail "default run lost its own logs while pruning" "$tmp/prune.err"
) || exit 1

# Release archives before package.keep listed doc/ export-ignored the guides, so an exported source tree may lack them.
for guide in doc/AUR.md doc/DEVELOPER_GUIDE.md; do
    if [[ ! -f "$ROOT/$guide" ]]; then
        printf 'SKIP: %s absent (exported source tree), default log location row not run\n' "$guide"
        continue
    fi
    if grep -En 'aurgen/aurgen(-error)?\.log' "$ROOT/$guide"; then
        fail "$guide names a fixed log file directly under the state directory; default logs live in a per-run run.* directory"
    fi
done

# CONTRIBUTING.md is the page GitHub shows on a pull request, so it must name the local gate and
# point at the developer guide. .gitattributes export-ignores .github/, so an exported tree may lack it.
contributing="$ROOT/.github/CONTRIBUTING.md"
if [[ ! -f "$contributing" ]]; then
    printf 'SKIP: .github/CONTRIBUTING.md absent (exported source tree), local gate row not run\n'
else
    # Anchored at line start: the prose below the command block names the same commands.
    for gate_re in 'bash tests/run\.sh' '\./bin/aurgen lint' '\./bin/aurgen test'; do
        grep -E -q -- "^${gate_re}([[:space:]]|$)" "$contributing" \
            || fail "CONTRIBUTING.md command block does not name the '${gate_re//\\/}' gate command"
    done
    grep -E -q -- '\]\(\.\./doc/DEVELOPER_GUIDE\.md(#[^)]*)?\)' "$contributing" || fail "CONTRIBUTING.md does not link doc/DEVELOPER_GUIDE.md"
fi

# The FIFO keeps both CLI runs active after they open their logs in the same state home.
(
    unset AURGEN_LOG AURGEN_ERROR_LOG
    export LOG_BARRIER="$tmp/log-barrier"
    mkfifo "$LOG_BARRIER" || exit 1
    shellcheck() {
        local project="${PWD##*/}"
        if [[ "$project" == project-one ]]; then
            printf 'ready\n' > "$LOG_BARRIER"
        else
            read -r _ < "$LOG_BARRIER"
        fi
        printf 'output from %s\n' "$project" >> "$AURGEN_LOG"
        printf 'error from %s\n' "$project" >> "$AURGEN_ERROR_LOG"
    }
    export -f shellcheck
    pids=()
    for project in project-one project-two; do
        git init -q "$tmp/$project" || exit 1
        git -C "$tmp/$project" remote add origin "https://github.com/example/$project.git" || exit 1
        printf '#!/bin/bash\n:\n' > "$tmp/$project/check.sh"
        git -C "$tmp/$project" add check.sh || exit 1
        (cd "$tmp/$project" && timeout 15 "$ROOT/bin/aurgen" lint) > /dev/null 2> "$tmp/$project.err" &
        pids+=("$!")
    done
    failed=0
    for pid in "${pids[@]}"; do
        wait "$pid" || failed=1
    done
    (( failed == 0 )) || fail "overlapping lint run failed"
    for project in project-one project-two; do
        out_log=$(sed -n 's/^\[aurgen\] Output log at //p' "$tmp/$project.err")
        err_log=$(sed -n 's/^\[aurgen\] Error log at //p' "$tmp/$project.err")
        [[ -f "$out_log" && "$(grep '^output from project-' "$out_log")" == "output from $project" ]] || fail "missing or mixed output for $project" "$out_log"
        [[ -f "$err_log" && "$(grep '^error from project-' "$err_log")" == "error from $project" ]] || fail "missing or mixed errors for $project" "$err_log"
    done
) || exit 1

expect_parse_error() {
    local name="$1"
    shift
    if "$ROOT/bin/aurgen" "$@" >"$tmp/$name.out" 2>"$tmp/$name.err"; then
        fail "$name: expected a non-zero exit" "$tmp/$name.err"
    fi
    if ! grep -F -q 'Failed to parse options' "$tmp/$name.err"; then
        fail "$name: missing parse error" "$tmp/$name.err"
    fi
    if grep -F -q 'GNU getopt required' "$tmp/$name.err"; then
        fail "$name: reported a missing getopt" "$tmp/$name.err"
    fi
    if ! grep -F -q 'Usage: aurgen' "$tmp/$name.out"; then
        fail "$name: missing usage" "$tmp/$name.out"
    fi
}

expect_parse_error bogus --bogus
expect_parse_error maxdepth --maxdepth

for mode in local aur git; do
    if (cd "$tmp" && "$ROOT/bin/aurgen" --build-only --deploy "$mode") >|"$tmp/build-deploy.out" 2>|"$tmp/build-deploy.err"; then
        fail "--build-only --deploy $mode should fail" "$tmp/build-deploy.out"
    fi
    grep -F -q -- '--build-only cannot be combined with --deploy' "$tmp/build-deploy.err" || fail "build-only deploy refusal did not explain the error" "$tmp/build-deploy.err"
done
if (cd "$tmp" && "$ROOT/bin/aurgen" --build-only lint) >|"$tmp/build-only.out" 2>|"$tmp/build-only.err"; then
    fail "--build-only lint should fail" "$tmp/build-only.out"
fi
grep -F -q -- '--build-only is only valid with local, aur or git' "$tmp/build-only.err" || fail "build-only mode refusal did not explain the error" "$tmp/build-only.err"
[[ ! -e "$tmp/aur" ]] || fail "invalid build-only options should fail before initialization"

repo="$tmp/repo"
mkdir -p "$repo"
git -C "$repo" init -q -b main
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" config commit.gpgsign false
printf '#!/bin/bash\nprintf ok\n' > "$repo/ok.sh"
chmod +x "$repo/ok.sh"
git -C "$repo" add ok.sh
git -C "$repo" commit -q -m init

# Exercise the runner and a standalone tag fixture from a disposable caller checkout.
caller_origin="$tmp/caller-origin.git"
git init -q --bare "$caller_origin" || exit 1
git -C "$repo" remote add origin "$caller_origin" || exit 1
caller_state() {
    sha256sum "$repo/.git/index" "$repo/.git/config" "$repo/.git/HEAD" "$caller_origin/config" "$caller_origin/HEAD" || return 1
    git -C "$repo" for-each-ref || return 1
    git -C "$caller_origin" for-each-ref
}
before=$(caller_state) || exit 1
runner_dir="$tmp/runner"
mkdir -p "$runner_dir"
cp "$ROOT/tests/run.sh" "$ROOT/tests/fixture-env.sh" "$runner_dir/" || fail "could not copy the test runner"
cat > "$runner_dir/test-git.sh" <<'EOF'
set -eu
git init -q "$TMPDIR/fixture"
cd -P "$TMPDIR/fixture"
[[ "$(git rev-parse --show-toplevel)" == "$PWD" ]]
[[ "$(git rev-parse --path-format=absolute --git-path index)" == "$PWD/.git/index" ]]
[[ "$(git rev-parse --path-format=absolute --git-path objects)" == "$PWD/.git/objects" ]]
[[ "$(git config --bool commit.gpgsign)" == false && "$(git config --bool tag.gpgsign)" == false ]]
EOF
(
    cd "$repo" || exit 1
    export GIT_DIR="$repo/.git" GIT_WORK_TREE="$repo" GIT_COMMON_DIR="$repo/.git"
    export GIT_INDEX_FILE="$repo/.git/index" GIT_OBJECT_DIRECTORY="$repo/.git/objects"
    bash "$runner_dir/run.sh" >"$tmp/runner.out" 2>&1 || fail "runner did not isolate its child's Git fixture" "$tmp/runner.out"
    GIT_ALLOW_PROTOCOL=none bash "$ROOT/tests/test-remote-tag.sh" >"$tmp/tag-fixture.out" 2>&1 || fail "standalone tag fixture failed" "$tmp/tag-fixture.out"
) || exit 1
after=$(caller_state) || exit 1
[[ "$after" == "$before" ]] || fail "Git fixtures changed the caller's index, configuration, refs or origin"
git -C "$repo" remote set-url origin "https://github.com/example/demo.git" || exit 1

stub="$tmp/bin"
mkdir -p "$stub"
printf '#!/bin/bash\nexit 0\n' > "$stub/makepkg"
printf '#!/bin/bash\nexit 0\n' > "$stub/updpkgsums"
# Report a final 404 like curl -w: a bare exit 22 also covers a 403 or 503, which is not absence.
printf '#!/bin/bash\n[[ " $* " != *" -w "* ]] || printf "\\n404"\nexit 22\n' > "$stub/curl"
signing_key=0123456789ABCDEF0123456789ABCDEF01234567
cat > "$stub/gpg" <<'EOF'
#!/bin/bash
[[ "$1" == --detach-sign ]] || exit 1
while (( $# > 1 )) && [[ "$1" != --output ]]; do shift; done
[[ "$1" == --output ]] || exit 1
printf 'signature bytes\n' >| "$2"
EOF
# Logged in; no release exists yet; creating and uploading succeed.
cat > "$stub/gh" <<'EOF'
#!/bin/bash
case "${1:-} ${2:-}" in
    "auth status"|"release create"|"release upload") exit 0 ;;
esac
exit 1
EOF
chmod +x "$stub/makepkg" "$stub/updpkgsums" "$stub/curl" "$stub/gpg" "$stub/gh"

run_in_repo() {
    local name="$1"
    shift
    if ! (cd "$repo" && "$@") >"$tmp/$name.out" 2>"$tmp/$name.err"; then
        fail "$name failed" "$tmp/$name.err"
    fi
}

# Run a refused option combination from a fresh scratch repository, never from the
# caller's directory: a regressed refusal must not act on the checkout the suite was
# started from. The row needs the refusal text and must leave the scratch repo without aur/.
expect_refused_in_scratch() {
    local name="$1" expected="$2"
    shift 2
    local scratch="$tmp/refused-$name"
    mkdir -p "$scratch"
    git -C "$scratch" init -q -b main
    git -C "$scratch" remote add origin "https://github.com/example/refused-demo.git"
    if (cd "$scratch" && env EDITOR=true VISUAL=true PATH="$stub:$PATH" "$ROOT/bin/aurgen" "$@") </dev/null >|"$tmp/$name.out" 2>|"$tmp/$name.err"; then
        fail "aurgen $* unexpectedly succeeded" "$tmp/$name.out"
    fi
    grep -F -q -- "$expected" "$tmp/$name.err" || fail "aurgen $* did not print: $expected" "$tmp/$name.err"
    [[ ! -e "$scratch/aur" ]] || fail "refused aurgen $* created aur/ in its scratch repository"
}

mkdir -p "$repo/aur"
printf 'package:\n  name: demo\n' >| "$repo/aur/aurgen.install.yaml"
run_in_repo release-debug env PATH="$stub:$PATH" RELEASE=1 DEBUG_LEVEL=1 AURGEN_LIB_DIR="$ROOT/lib" "$ROOT/bin/aurgen" lint
grep -F -q '[DEBUG] [config] Loading configuration from' "$tmp/release-debug.out" || fail "release ignored DEBUG_LEVEL=1" "$tmp/release-debug.out"
run_in_repo release-quiet env -u DEBUG_LEVEL PATH="$stub:$PATH" RELEASE=1 AURGEN_LIB_DIR="$ROOT/lib" "$ROOT/bin/aurgen" lint
if grep -F -q '[DEBUG]' "$tmp/release-quiet.out" "$tmp/release-quiet.err"; then
    fail "release enabled debug logging by default" "$tmp/release-quiet.out"
fi
rm "$repo/aur/aurgen.install.yaml"

run_in_repo lint-env env PATH="$stub:$PATH" MAXDEPTH=2 "$ROOT/bin/aurgen" lint
if ! grep -E -q 'depth 2([^0-9]|$)' "$tmp/lint-env.out"; then
    fail "MAXDEPTH=2 lint did not log depth 2" "$tmp/lint-env.out"
fi

run_in_repo lint-flag env PATH="$stub:$PATH" MAXDEPTH=9 "$ROOT/bin/aurgen" --maxdepth 2 lint
if ! grep -E -q 'depth 2([^0-9]|$)' "$tmp/lint-flag.out"; then
    fail "--maxdepth did not override MAXDEPTH" "$tmp/lint-flag.out"
fi
if grep -E -q 'depth 9([^0-9]|$)' "$tmp/lint-flag.out"; then
    fail "--maxdepth kept the MAXDEPTH value" "$tmp/lint-flag.out"
fi

# Git lint includes new scripts, skips ignored/generated paths and respects depth.
(
    repo="$tmp/lint-repo"
    mkdir -p "$repo"
    git -C "$repo" init -q -b main
    git -C "$repo" remote add origin https://github.com/example/lint-repo.git
    printf 'node_modules/\nbuild/\n' >| "$repo/.gitignore"
    mkdir -p "$repo/node_modules" "$repo/build" "$repo/aur" "$repo/Backups" \
        "$repo/nested/aur" "$repo/nested/Backups" "$repo/nested/deep"
    printf '#!/bin/bash\nprintf ok\n' >| "$repo/ok.sh"
    printf '#!/bin/bash\nif\n' >| "$repo/deleted.sh"
    git -C "$repo" add .gitignore ok.sh deleted.sh
    rm "$repo/deleted.sh"
    for path in node_modules/broken.sh build/broken.sh aur/broken.sh Backups/broken.sh \
        nested/aur/broken.sh nested/Backups/broken.sh nested/deep/broken.sh; do
        printf '#!/bin/bash\nif\n' >| "$repo/$path"
    done
    printf '#!/bin/bash\nprintf ok\n' >| "$repo/nested/ok.sh"
    run_in_repo lint-git env PATH="$stub:$PATH" "$ROOT/bin/aurgen" --maxdepth 2 lint
    grep -F -q 'nested/ok.sh' "$tmp/lint-git.out" || fail "lint skipped a file at maxdepth" "$tmp/lint-git.out"

    printf '#!/bin/bash\nif\n' >| "$repo/new.sh"
    if (cd "$repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --maxdepth 2 lint) >|"$tmp/lint-new.out" 2>|"$tmp/lint-new.err"; then
        fail "lint accepted a broken untracked script" "$tmp/lint-new.out"
    fi
    grep -F -q 'new.sh' "$tmp/lint-new.out" || fail "lint did not report the new script" "$tmp/lint-new.out"
    rm "$repo/new.sh"

    printf '#!/bin/bash\nif\n' >| "$repo/new-command"
    if (cd "$repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --maxdepth 2 lint) >|"$tmp/lint-shebang.out" 2>|"$tmp/lint-shebang.err"; then
        fail "lint accepted a broken extensionless Bash script" "$tmp/lint-shebang.out"
    fi
    grep -F -q 'new-command' "$tmp/lint-shebang.out" || fail "lint did not report the Bash shebang script" "$tmp/lint-shebang.out"
    rm "$repo/new-command"

    if (cd "$repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --maxdepth 3 lint) >|"$tmp/lint-depth.out" 2>|"$tmp/lint-depth.err"; then
        fail "lint skipped a broken script at maxdepth 3" "$tmp/lint-depth.out"
    fi
    grep -F -q 'nested/deep/broken.sh' "$tmp/lint-depth.out" || fail "lint did not report the deeper script" "$tmp/lint-depth.out"
    rm "$repo/nested/deep/broken.sh"
    run_in_repo lint-generated env PATH="$stub:$PATH" "$ROOT/bin/aurgen" --maxdepth 3 lint
) || exit 1

run_in_repo local-env env PATH="$stub:$PATH" DRY_RUN=1 "$ROOT/bin/aurgen" local
if ! grep -F -q 'Dry run: skipping install' "$tmp/local-env.out"; then
    fail "DRY_RUN=1 local did not skip install" "$tmp/local-env.out"
fi

run_in_repo local-flag env PATH="$stub:$PATH" DRY_RUN=0 "$ROOT/bin/aurgen" -d local
if ! grep -F -q 'Dry run: skipping install' "$tmp/local-flag.out"; then
    fail "-d did not override DRY_RUN=0" "$tmp/local-flag.out"
fi

run_in_repo aur-env env PATH="$stub:$PATH" DRY_RUN=0 NO_WAIT=1 GPG_KEY_ID="$signing_key" "$ROOT/bin/aurgen" aur
if ! grep -F -q 'Asset(s) uploaded.' "$tmp/aur-env.out"; then
    fail "aur-env did not upload missing release assets" "$tmp/aur-env.out"
fi
if ! grep -F -q 'Skipping post-upload wait' "$tmp/aur-env.err"; then
    fail "NO_WAIT=1 aur did not skip the upload wait" "$tmp/aur-env.err"
fi
if grep -F -q 'Waiting for GitHub to propagate' "$tmp/aur-env.err"; then
    fail "NO_WAIT=1 aur still waited" "$tmp/aur-env.err"
fi

# --notes-file is aur-only, and a relative path is resolved from the start directory.
if (cd "$repo" && env PATH="$stub:$PATH" "$ROOT/bin/aurgen" --notes-file NOTES.md lint) >"$tmp/notes-lint.out" 2>"$tmp/notes-lint.err"; then
    fail "--notes-file was accepted with lint" "$tmp/notes-lint.err"
fi
grep -F -q -- '--notes-file is only valid with aur' "$tmp/notes-lint.err" || fail "--notes-file with lint was not refused clearly" "$tmp/notes-lint.err"
if (cd "$repo" && env PATH="$stub:$PATH" "$ROOT/bin/aurgen" --notes-file "" lint) >"$tmp/notes-empty-lint.out" 2>"$tmp/notes-empty-lint.err"; then
    fail "an empty --notes-file was accepted with lint" "$tmp/notes-empty-lint.err"
fi
if (cd "$repo" && env PATH="$stub:$PATH" AURGEN_RELEASE_NOTES_FILE=notes.md NO_WAIT=1 GPG_KEY_ID="$signing_key" "$ROOT/bin/aurgen" --notes-file "" aur) >"$tmp/notes-empty.out" 2>"$tmp/notes-empty.err"; then
    fail "an empty --notes-file was accepted with aur" "$tmp/notes-empty.err"
fi
grep -F -q -- '--notes-file needs a file' "$tmp/notes-empty.err" || fail "an empty --notes-file was not refused clearly" "$tmp/notes-empty.err"
printf 'old tarball\n' >| "$repo/aur/demo-0.9.0.tar.gz"
if (cd "$repo" && env PATH="$stub:$PATH" NO_WAIT=1 GPG_KEY_ID="$signing_key" "$ROOT/bin/aurgen" --notes-file missing-notes.md aur) >"$tmp/notes-missing.out" 2>"$tmp/notes-missing.err"; then
    fail "aur with a missing --notes-file succeeded" "$tmp/notes-missing.err"
fi
grep -F -q "AURGEN_RELEASE_NOTES_FILE is not a readable file: $(realpath -m "$repo/missing-notes.md")" "$tmp/notes-missing.err" || fail "a missing --notes-file was not named with its resolved path" "$tmp/notes-missing.err"
[[ -f "$repo/aur/demo-0.9.0.tar.gz" ]] || fail "a missing --notes-file let cleanup delete aur/ artifacts before stopping"
rm -f "$repo/aur/demo-0.9.0.tar.gz"

# --message only feeds a deploy commit; anything else is refused before aur/, a clone or the config changes.
message_state() {
    find "$repo/aur" "$XDG_DATA_HOME" "$HOME" -printf '%p %s %T@\n' 2>/dev/null | LC_ALL=C sort
}
message_state >"$tmp/message-state.before"
check_message_refused() {
    local name="$1" expect="$2"
    shift 2
    if (cd "$repo" && env PATH="$stub:$PATH" "$ROOT/bin/aurgen" "$@") >"$tmp/$name.out" 2>"$tmp/$name.err"; then
        fail "aurgen $* was accepted" "$tmp/$name.err"
    fi
    grep -F -q -- "$expect" "$tmp/$name.err" || fail "aurgen $* did not name --message" "$tmp/$name.err"
    message_state >"$tmp/message-state.after"
    cmp -s "$tmp/message-state.before" "$tmp/message-state.after" || fail "aurgen $* changed state before refusing" "$tmp/message-state.after"
}
check_message_refused message-status '--message is only valid with aur-deploy' --message x aur-status
check_message_refused message-push '--message is only valid with aur-deploy' --message x aur-push
check_message_refused message-pull '--message is only valid with aur-deploy' --message x aur-pull
check_message_refused message-aur '--message is only valid with aur-deploy' --message x aur
check_message_refused message-rollback '--message cannot be combined with --rollback' --message x aur-deploy --rollback
check_message_refused message-empty '--message needs a non-empty text' --message '' aur-deploy
grep -F -q -- '--message TEXT' "$ROOT/lib/valid-modes.sh" || fail "usage text does not list --message"

# --package only selects the clone aur-push, aur-pull or aur-deploy --rollback reads; every other mode,
# and an empty name, is refused before aur/ is created.
for bad_package_args in aur-status aur-deploy aur-init aur git local; do
    pkg_bad_repo="$tmp/package-$bad_package_args"
    mkdir -p "$pkg_bad_repo"
    git -C "$pkg_bad_repo" init -q -b main
    git -C "$pkg_bad_repo" remote add origin "https://github.com/example/demopkg.git"
    if (cd "$pkg_bad_repo" && env PATH="$stub:$PATH" "$ROOT/bin/aurgen" --package demopkg "$bad_package_args") >|"$tmp/pkg-$bad_package_args.out" 2>|"$tmp/pkg-$bad_package_args.err"; then
        fail "--package unexpectedly accepted with $bad_package_args"
    fi
    grep -Fq -- "--package is only valid with aur-push, aur-pull, or aur-deploy with --rollback" "$tmp/pkg-$bad_package_args.err" \
        || fail "--package refusal missing for $bad_package_args" "$tmp/pkg-$bad_package_args.err"
    [[ ! -e "$pkg_bad_repo/aur" ]] || fail "--package preflight refusal created aur/ for $bad_package_args"
done
pkg_empty_repo="$tmp/package-empty"
mkdir -p "$pkg_empty_repo"
git -C "$pkg_empty_repo" init -q -b main
git -C "$pkg_empty_repo" remote add origin "https://github.com/example/demopkg.git"
if (cd "$pkg_empty_repo" && env PATH="$stub:$PATH" "$ROOT/bin/aurgen" --package '' aur-push) >|"$tmp/pkg-empty.out" 2>|"$tmp/pkg-empty.err"; then
    fail "an empty --package was accepted"
fi
grep -Fq -- '--package needs a package name' "$tmp/pkg-empty.err" || fail "an empty --package was not refused clearly" "$tmp/pkg-empty.err"
[[ ! -e "$pkg_empty_repo/aur" ]] || fail "an empty --package created aur/ before refusing"
check_message_refused message-rollback-package '--message cannot be combined with --rollback' --message x --package demopkg aur-deploy --rollback
grep -F -q -- '--package NAME' "$ROOT/lib/valid-modes.sh" || fail "usage text does not list --package"

# Every long option bin/aurgen parses needs a bullet in the doc/AUR.md Options list and a heading
# in the doc/USAGE.md option reference. An exported source tree may lack the guides.
getopt_line="$(grep -E -m1 '^long_options=' "$ROOT/bin/aurgen")" || fail "bin/aurgen getopt --long list not found"
getopt_long="${getopt_line#*=}"
IFS=',' read -r -a getopt_long_names <<<"${getopt_long//:/}"
[[ " ${getopt_long_names[*]} " == *" dry-run "* && " ${getopt_long_names[*]} " == *" version "* ]] \
    || fail "bin/aurgen getopt --long list misread: ${getopt_long_names[*]}"
if [[ ! -f "$ROOT/doc/AUR.md" ]]; then
    printf 'SKIP: doc/AUR.md absent (exported source tree), Options list row not run\n'
else
    aur_options="$(awk '/^### Options$/ { f = 1; next } f && /^#/ { exit } f' "$ROOT/doc/AUR.md")"
    [[ -n "$aur_options" ]] || fail "doc/AUR.md has no Options list"
    for long_name in "${getopt_long_names[@]}"; do
        grep -E -q -- "^- \*\*\`--${long_name}[\` ]" <<<"$aur_options" \
            || fail "doc/AUR.md Options list has no bullet for --$long_name"
    done
fi
if [[ ! -f "$ROOT/doc/USAGE.md" ]]; then
    printf 'SKIP: doc/USAGE.md absent (exported source tree), option reference row not run\n'
else
    for long_name in "${getopt_long_names[@]}"; do
        grep -E -q -- "^#### \`(-[A-Za-z], )?--${long_name}[\` ]" "$ROOT/doc/USAGE.md" \
            || fail "doc/USAGE.md option reference has no heading for --$long_name"
    done
fi

run_in_repo aur-flag env PATH="$stub:$PATH" DRY_RUN=0 NO_WAIT=0 GPG_KEY_ID="$signing_key" "$ROOT/bin/aurgen" --no-wait aur
if ! grep -F -q 'Skipping post-upload wait' "$tmp/aur-flag.err"; then
    fail "--no-wait did not override NO_WAIT=0" "$tmp/aur-flag.err"
fi

# Build the final recipe with isolated tools; no network, signing, or installation.
(
    stub="$tmp/build-bin"
    mkdir -p "$stub" "$tmp/chroot/root"
    export BUILD_TRACE="$tmp/build.trace" BUILT="$tmp/built.pkg.tar.zst"
    export BUILT_GIT_VERSION=1.0.0.r1.gabcdef0
    export RECIPE_BUILT="$tmp/recipe-built" REAL_GIT
    REAL_GIT="$(command -v git)"
    export PATH="$stub:$PATH" DRY_RUN=0 GIT_ALLOW_PROTOCOL=file
    unset AURGEN_CHROOT_DIR
    cat >| "$stub/git" <<'EOF'
#!/bin/bash
args=("$@")
[[ "${1:-}" != -C ]] || shift 2
case "${1:-}" in
    verify-tag)
        printf '[GNUPG:] VALIDSIG 0123456789ABCDEF0123456789ABCDEF01234567\n'
        exit 0 ;;
    push|clone|fetch|archive)
        printf 'forbidden git %s\n' "$*" >> "$BUILD_TRACE"
        exit 99 ;;
esac
exec "$REAL_GIT" "${args[@]}"
EOF
    cat >| "$stub/makepkg" <<'EOF'
#!/bin/bash
printf 'makepkg %s|%s\n' "$PWD" "$*" >> "$BUILD_TRACE"
case "${1:-}" in
    --printsrcinfo)
        sed -n -e 's/^pkgname=/pkgbase = /p' -e 's/^pkgver=/\tpkgver = /p' -e 's/^pkgrel=/\tpkgrel = /p' PKGBUILD ;;
    -sf)
        (( ${BUILD_STATUS:-0} == 0 )) || exit "$BUILD_STATUS"
        if grep -q '^pkgver()' PKGBUILD; then
            sed -i "s/^pkgver=.*/pkgver=$BUILT_GIT_VERSION/" PKGBUILD || exit 1
        fi
        cp PKGBUILD "$RECIPE_BUILT" || exit 1
        printf 'pkg\n' >| "$BUILT" ;;
    --packagelist) printf '%s\n' "$BUILT" ;;
    *) exit 99 ;;
esac
EOF
    cat >| "$stub/makechrootpkg" <<'EOF'
#!/bin/bash
printf 'makechrootpkg %s|%s\n' "$PWD" "$*" >> "$BUILD_TRACE"
cp PKGBUILD "$RECIPE_BUILT" || exit 1
(( ${BUILD_STATUS:-0} == 0 )) || exit "$BUILD_STATUS"
printf 'pkg\n' >| "$BUILT"
EOF
    cat >| "$stub/namcap" <<'EOF'
#!/bin/bash
printf 'namcap %s\n' "$*" >> "$BUILD_TRACE"
if [[ "${NAMCAP_ERROR:-0}" == 1 ]]; then
    printf '%s E: stub package error\n' "$1"
    exit 1
fi
EOF
    cat >| "$stub/updpkgsums" <<'EOF'
#!/bin/bash
[[ -f PKGBUILD ]] || exit 1
sed -i "s/^b2sums=.*/b2sums=('deadbeef')/" PKGBUILD
EOF
    for tool in curl gh gpg ssh scp pacman; do
        cat >| "$stub/$tool" <<'EOF'
#!/bin/bash
if [[ "${0##*/}" == gh && "${1:-} ${2:-}" == 'repo view' ]]; then
    printf 'Test package\n'
    exit 0
fi
printf 'forbidden %s %s\n' "${0##*/}" "$*" >> "$BUILD_TRACE"
exit 99
EOF
    done
    chmod +x "$stub/"*

    # AUR lookup stays local, and the signed-tag fixture needs no real key.
    mkdir -p "$XDG_DATA_HOME/aurgen/aur/demo"
    printf 'pkgbase = demo\n\tpkgver = 0.9\n\tpkgrel = 1\n' >| "$XDG_DATA_HOME/aurgen/aur/demo/.SRCINFO"
    git -C "$repo" config "url.$repo.insteadOf" "https://github.com/example/demo.git"
    commit="$(git -C "$repo" rev-parse HEAD)"
    tagsha="$(printf 'object %s\ntype commit\ntag v1.0.0\ntagger Test <t@example.com> 1700000000 +0000\n\nv1.0.0\n\n-----BEGIN PGP SIGNATURE-----\n\nZmFrZQ==\n-----END PGP SIGNATURE-----\n' "$commit" | git -C "$repo" hash-object -t tag -w --stdin)"
    git -C "$repo" update-ref refs/tags/v1.0.0 "$tagsha"
    printf '1.0.0\n' >| "$repo/VERSION"

    for kind in local archive signed-tag git; do
        mode=aur
        [[ "$kind" != git && "$kind" != local ]] || mode="$kind"
        source_kind="$kind"
        [[ "$kind" != git && "$kind" != local ]] || source_kind=release
        printf 'package:\n  name: demo\n  source: %s\n' "$source_kind" >| "$repo/aur/aurgen.install.yaml"
        for builder in host chroot; do
            unset AURGEN_CHROOT_DIR
            [[ "$builder" != chroot ]] || export AURGEN_CHROOT_DIR="$tmp/chroot"
            : >| "$BUILD_TRACE"
            run_in_repo "build-$kind-$builder" "$ROOT/bin/aurgen" --build-only "$mode"
            cmp -s "$RECIPE_BUILT" "$repo/aur/PKGBUILD" || fail "$kind $builder did not build the final recipe"
            if [[ "$kind" == git && "$builder" == host ]]; then
                grep -Fxq "pkgver=$BUILT_GIT_VERSION" "$repo/aur/PKGBUILD" || fail "git build did not update pkgver" "$RECIPE_BUILT"
                grep -Fxq $'\t'"pkgver = $BUILT_GIT_VERSION" "$repo/aur/.SRCINFO" || fail "git build left .SRCINFO at the pre-build version" "$repo/aur/.SRCINFO"
            fi
            case "$kind" in
                archive) source_pattern='/archive/refs/tags/' ;;
                signed-tag) source_pattern='?signed' ;;
                git) source_pattern='.git#branch=' ;;
                local) source_pattern='source=("demo-1.0.0.tar.gz")' ;;
            esac
            grep -F -q "$source_pattern" "$RECIPE_BUILT" || fail "$kind built the wrong source" "$RECIPE_BUILT"
            grep -Fx -q "namcap $BUILT" "$BUILD_TRACE" || fail "$kind $builder skipped package namcap" "$BUILD_TRACE"
            if [[ "$builder" == host ]]; then
                grep -Fx -q "makepkg $repo/aur|-sf" "$BUILD_TRACE" || fail "$kind did not build in OUT_DIR" "$BUILD_TRACE"
            else
                grep -Fx -q "makechrootpkg $repo/aur|-c -r $tmp/chroot" "$BUILD_TRACE" || fail "$kind ignored the chroot" "$BUILD_TRACE"
                ! grep -F -q '|-sf' "$BUILD_TRACE" || fail "$kind chroot built on the host" "$BUILD_TRACE"
            fi
            ! grep -E -q 'forbidden|\|(-i|-sif)( |$)' "$BUILD_TRACE" || fail "$kind installed or published" "$BUILD_TRACE"

            if (cd "$repo" && BUILD_STATUS=17 "$ROOT/bin/aurgen" --build-only "$mode") >|"$tmp/build-fail.out" 2>|"$tmp/build-fail.err"; then
                fail "$kind $builder hid the build failure"
            fi
            if (cd "$repo" && NAMCAP_ERROR=1 "$ROOT/bin/aurgen" --build-only "$mode") >|"$tmp/namcap-fail.out" 2>|"$tmp/namcap-fail.err"; then
                fail "$kind $builder hid the package namcap failure"
            fi
        done
        unset AURGEN_CHROOT_DIR
        : >| "$BUILD_TRACE"
        run_in_repo "build-$kind-dry" "$ROOT/bin/aurgen" --build-only --dry-run "$mode"
        ! grep -E -q 'makechrootpkg|\|-sf|namcap |forbidden' "$BUILD_TRACE" || fail "$kind dry run built or published" "$BUILD_TRACE"
    done
    for kind in release default; do
        printf 'package:\n  name: demo\n' >| "$repo/aur/aurgen.install.yaml"
        [[ "$kind" != release ]] || printf '  source: release\n' >> "$repo/aur/aurgen.install.yaml"
        # Cover both an existing template and rejection during template generation.
        rm -f "$repo/aur/.PKGBUILD.0.stamp"
        [[ "$kind" != default ]] || rm -f "$repo/aur/PKGBUILD.0"
        : >| "$BUILD_TRACE"
        if (cd "$repo" && "$ROOT/bin/aurgen" --build-only aur) >|"$tmp/release-build.out" 2>|"$tmp/release-build.err"; then
            fail "$kind release source accepted --build-only"
        fi
        grep -F -q -- '--build-only is not supported with package.source=release' "$tmp/release-build.err" || fail "release refusal did not explain the error" "$tmp/release-build.err"
        ! grep -E -q 'forbidden|\|-sf|makechrootpkg' "$BUILD_TRACE" || fail "release refusal happened after side effects" "$BUILD_TRACE"
        [[ ! -e "$repo/aur/demo-1.0.0.tar.gz" && ! -e "$repo/aur/demo-1.0.0.tar.gz.sig" ]] || fail "release refusal created assets"
    done
    # --nocheck and AURGEN_MAKEPKG_FLAGS through bin/aurgen in host and chroot build-only runs
    printf 'package:\n  name: demo\n  source: release\n' >| "$repo/aur/aurgen.install.yaml"
    unset AURGEN_CHROOT_DIR
    : >| "$BUILD_TRACE"
    run_in_repo "build-nocheck-host" env AURGEN_MAKEPKG_FLAGS="--cleanbuild --noconfirm" "$ROOT/bin/aurgen" --build-only --nocheck git
    grep -Fx -q "makepkg $repo/aur|-sf --nocheck --cleanbuild --noconfirm" "$BUILD_TRACE" || fail "CLI --nocheck + AURGEN_MAKEPKG_FLAGS host mismatch" "$BUILD_TRACE"

    export AURGEN_CHROOT_DIR="$tmp/chroot"
    : >| "$BUILD_TRACE"
    run_in_repo "build-nocheck-chroot" env AURGEN_MAKEPKG_FLAGS="--holdver" "$ROOT/bin/aurgen" --build-only --nocheck local
    grep -Fx -q "makechrootpkg $repo/aur|-c -r $tmp/chroot -- --nocheck --holdver" "$BUILD_TRACE" || fail "CLI --nocheck + AURGEN_MAKEPKG_FLAGS chroot mismatch" "$BUILD_TRACE"
    unset AURGEN_CHROOT_DIR

    # Refuse actions that install or skip the build, including long prefixes and short clusters.
    for flag in --install --in -si --nobuild --nob -so --noarchive --allsource --source -S \
                --geninteg -g --verifysource --packagelist --printsrcinfo --pri --repackage -R -F \
                --help -h --version -V; do
        : >| "$BUILD_TRACE"
        if (cd "$repo" && AURGEN_MAKEPKG_FLAGS="$flag" "$ROOT/bin/aurgen" --build-only local) >|"$tmp/build-flag.out" 2>|"$tmp/build-flag.err"; then
            fail "--build-only local accepted AURGEN_MAKEPKG_FLAGS=$flag" "$tmp/build-flag.out"
        fi
        grep -F -q -- "$flag" "$tmp/build-flag.err" || fail "--build-only did not name refused flag $flag" "$tmp/build-flag.err"
        [[ ! -s "$BUILD_TRACE" ]] || fail "--build-only ran a command before refusing $flag" "$BUILD_TRACE"
    done
    : >| "$BUILD_TRACE"
    run_in_repo "build-only-plain-nocheck" env AURGEN_MAKEPKG_FLAGS="--nocheck" "$ROOT/bin/aurgen" --build-only local
    grep -Fx -q "makepkg $repo/aur|-sf --nocheck" "$BUILD_TRACE" || fail "AURGEN_MAKEPKG_FLAGS=--nocheck did not build under --build-only" "$BUILD_TRACE"
) || exit 1

# --version, --help and --usage need no run logs, so an unusable state directory must not stop them.
# A regular file as the state home fails for root too, unlike a read-only directory.
: >| "$tmp/state-blocker"
for log_case in blocked no-home bad-log; do
    case "$log_case" in
        blocked) log_env=(-u AURGEN_LOG -u AURGEN_ERROR_LOG "XDG_STATE_HOME=$tmp/state-blocker"); log_error="$tmp/state-blocker" ;;
        no-home) log_env=(-u AURGEN_LOG -u AURGEN_ERROR_LOG -u HOME -u XDG_STATE_HOME); log_error='set HOME or XDG_STATE_HOME' ;;
        bad-log) log_env=("AURGEN_LOG=$tmp/state-blocker/aurgen.log"); log_error="$tmp/state-blocker/aurgen.log" ;;
    esac
    for info_opt in --version --help --usage; do
        info_text='Usage: aurgen <mode>'
        [[ "$info_opt" != --version ]] || info_text='aurgen version '
        run_in_repo "info-$log_case$info_opt" env "${log_env[@]}" "$ROOT/bin/aurgen" "$info_opt"
        grep -F -q -- "$info_text" "$tmp/info-$log_case$info_opt.out" || fail "$info_opt printed no text ($log_case)" "$tmp/info-$log_case$info_opt.err"
    done
    if (cd "$repo" && env "${log_env[@]}" PATH="$stub:$PATH" "$ROOT/bin/aurgen" lint) >|"$tmp/info-mode.out" 2>|"$tmp/info-mode.err"; then
        fail "lint ran without its run logs ($log_case)" "$tmp/info-mode.out"
    fi
    grep -F -q -- "$log_error" "$tmp/info-mode.err" || fail "lint did not explain the missing run logs ($log_case)" "$tmp/info-mode.err"
    if grep -E -q 'unbound variable|\[FATAL\]' "$tmp/info-mode.err"; then
        fail "the missing run logs ended in a shell error ($log_case)" "$tmp/info-mode.err"
    fi
done

# The published release accepted these prefixes; verify-build and message made them ambiguous.
for version_args in --v --ve --ver 'lint --ver' '-cFILE --ver' '--config=FILE --ver' '--message x --ver'; do
    read -r -a version_argv <<< "$version_args"
    run_in_repo abbrev-version "$ROOT/bin/aurgen" "${version_argv[@]}"
    grep -q '^aurgen version ' "$tmp/abbrev-version.out" || fail "$version_args did not print the version" "$tmp/abbrev-version.out"
done
for depth_args in '--m 3' '--ma 3' '--m=3' '--ma=3'; do
    read -r -a depth_argv <<< "$depth_args"
    run_in_repo abbrev-depth env PATH="$stub:$PATH" "$ROOT/bin/aurgen" "${depth_argv[@]}" lint
    grep -E -q 'depth 3([^0-9]|$)' "$tmp/abbrev-depth.out" || fail "$depth_args did not set the depth" "$tmp/abbrev-depth.out"
done
expect_parse_error abbrev-version-value --ver=x
grep -F -q -- "'--version'" "$tmp/abbrev-version-value.err" || fail "--ver=x was not read as --version" "$tmp/abbrev-version-value.err"
# An option's value and the operands after -- keep their spelling.
expect_refused_in_scratch abbrev-in-depth 'Invalid --maxdepth: --ver ' --maxdepth --ver lint
expect_refused_in_scratch abbrev-in-abbrev 'Invalid --maxdepth: --ma ' --m --ma lint
expect_refused_in_scratch abbrev-in-config "$tmp/refused-abbrev-in-config/--ver" -nc --ver local
expect_refused_in_scratch abbrev-operand 'Unknown mode: --ver' -- --ver
# makepkg inherits the parsed message, so a failing stub can record it.
abbrev_stub="$tmp/abbrev-bin"
mkdir -p "$abbrev_stub"
cat > "$abbrev_stub/makepkg" <<'EOF'
#!/bin/bash
printf '%s\n' "${AURGEN_COMMIT_MESSAGE:-}" >| "$ABBREV_MESSAGE"
exit 1
EOF
chmod +x "$abbrev_stub/makepkg"
for message_opt in --message --mess; do
    rm -f "$tmp/abbrev-message"
    (cd "$repo" && ABBREV_MESSAGE="$tmp/abbrev-message" PATH="$abbrev_stub:$stub:$PATH" "$ROOT/bin/aurgen" "$message_opt" --ver --deploy --dry-run git) >|"$tmp/abbrev-message.out" 2>&1
    [[ -f "$tmp/abbrev-message" && "$(cat "$tmp/abbrev-message")" == --ver ]] || fail "$message_opt --ver did not keep --ver as the message" "$tmp/abbrev-message.out"
done

expect_refused_in_scratch maxdepth 'Invalid --maxdepth: abc (expected a positive integer)' --maxdepth abc lint
run_in_repo maxdepth-ok env PATH="$stub:$PATH" "$ROOT/bin/aurgen" --maxdepth 3 lint

# clean has no dry run, so --dry-run clean is refused and deletes nothing.
mkdir -p "$repo/aur"
printf 'pkgname=demo\n' > "$repo/aur/PKGBUILD"
if (cd "$repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --dry-run clean) >"$tmp/dry-clean.out" 2>"$tmp/dry-clean.err"; then
    fail "--dry-run clean should fail" "$tmp/dry-clean.out"
fi
[[ -f "$repo/aur/PKGBUILD" ]] || fail "--dry-run clean deleted aur/PKGBUILD" "$tmp/dry-clean.err"

# golden replaces the files in aur/golden/, so it has no dry run either. The CLI refuses
# before mode_golden runs, so its text must match the one in lib/modes/golden.sh.
golden_refusal="$(sed -n 's/^[[:space:]]*err "\(\[golden\] golden has no dry run: [^"]*\)"$/\1/p' "$ROOT/lib/modes/golden.sh")"
[[ -n "$golden_refusal" && "$golden_refusal" != *$'\n'* ]] || fail "could not read the golden dry-run refusal from lib/modes/golden.sh" "$ROOT/lib/modes/golden.sh"
if (cd "$repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" --dry-run golden) >|"$tmp/dry-golden.out" 2>|"$tmp/dry-golden.err"; then
    fail "--dry-run golden should fail" "$tmp/dry-golden.out"
fi
[[ -f "$repo/aur/PKGBUILD" ]] || fail "--dry-run golden deleted aur/PKGBUILD" "$tmp/dry-golden.err"
[[ "$(cat "$repo/aur/PKGBUILD")" == 'pkgname=demo' ]] || fail "--dry-run golden changed aur/PKGBUILD" "$tmp/dry-golden.err"
grep -F -q -- "$golden_refusal" "$tmp/dry-golden.err" || fail "--dry-run golden did not give the mode_golden refusal text" "$tmp/dry-golden.err"
grep -F -q 'aur/golden/' "$tmp/dry-golden.err" || fail "--dry-run golden refusal did not name aur/golden/" "$tmp/dry-golden.err"
if grep -F -q 'cleans' "$tmp/dry-golden.err"; then
    fail "--dry-run golden refusal still claims golden cleans" "$tmp/dry-golden.err"
fi

# A non-GitHub remote is refused before cleanup removes existing artifacts, even
# when github.com appears elsewhere in the URL.
other="$tmp/other"
mkdir -p "$other/aur"
git -C "$other" init -q -b main
git -C "$other" remote add origin "https://gitlab.com/example/demo.git"
for url in "https://gitlab.com/example/demo.git" "https://evilgithub.com/example/demo.git" \
    "https://gitlab.com/github.com/demo.git" "git@notgithub.com:example/demo.git"; do
    git -C "$other" remote set-url origin "$url"
    printf 'pkgname=demo\n' > "$other/aur/PKGBUILD"
    if (cd "$other" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n local) >"$tmp/gitlab.out" 2>"$tmp/gitlab.err"; then
        fail "remote $url should be refused" "$tmp/gitlab.out"
    fi
    if ! grep -F -q 'only supports GitHub projects' "$tmp/gitlab.err"; then
        fail "refusal of $url did not name the GitHub requirement" "$tmp/gitlab.err"
    fi
    if [[ ! -f "$other/aur/PKGBUILD" ]]; then
        fail "refused run for $url deleted aur/PKGBUILD" "$tmp/gitlab.err"
    fi
done

# aurgen's own package (aurgen and aurgen-git alike) installs its lib and VERSION
# where the installed bin/aurgen looks for them.
grep -F -q 'LIB_INSTALL_DIR="/usr/lib/aurgen"' "$ROOT/bin/aurgen" || fail "bin/aurgen no longer searches /usr/lib/aurgen"
# .gitattributes export-ignores aur/aurgen.install.yaml, so an exported source tree has no own config to load.
if [[ ! -f "$ROOT/aur/aurgen.install.yaml" ]]; then
    printf 'SKIP: aur/aurgen.install.yaml absent (exported source tree), own-package config rows not run\n'
else
    (
        export AUR_DIR="$ROOT/aur" AURGEN_ERROR_LOG="$tmp/own-config.err" DEBUG_LEVEL=0 color_enabled=0
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/config.sh
        source "$ROOT/lib/config.sh"
        load_aurgen_config >/dev/null 2>&1 || exit 1
        [[ "$COPY_RULES_LIB" == usr/lib/aurgen:* ]] || { echo "lib rule: $COPY_RULES_LIB"; exit 1; }
        [[ "${PKG_POST_PACKAGE[*]}" == *'/usr/lib/aurgen/VERSION'* ]] || { echo "post_package: ${PKG_POST_PACKAGE[*]}"; exit 1; }
    ) >"$tmp/own-config.out" 2>&1 || fail "aurgen's own config installs its lib outside /usr/lib/aurgen" "$tmp/own-config.out"

    # The help text names /usr/share/doc/aurgen, so the package must install the guides there
    # and the release archive must carry them (no export-ignore on doc/).
    own_guides=(doc/USAGE.md doc/AUR-INTEGRATION.md doc/AUR.md)
    if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        ignored_guides="$(git -C "$ROOT" check-attr export-ignore -- "${own_guides[@]}")" || fail "git check-attr failed on the user guides"
        if grep -F -q ': export-ignore: set' <<<"$ignored_guides"; then
            fail "the release archive drops a user guide the help text names: $ignored_guides"
        fi
        (
            own="$tmp/own-docs"
            mkdir -p "$own" || exit 1
            # Copy every tracked file so the regenerated .gitattributes block is comparable.
            git -C "$ROOT" ls-files -z | (cd "$ROOT" && xargs -0 cp --parents -P -t "$own") || exit 1
            git -C "$own" init -q || exit 1
            git -C "$own" config user.email "t@example.com"
            git -C "$own" config user.name "t"
            git -C "$own" remote add origin "https://github.com/example/aurgen.git" || exit 1
            git -C "$own" add -A || exit 1
            git -C "$own" commit -q -m init || exit 1
            (
                export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$own" AUR_DIR="$own/aur"
                export PKGNAME=aurgen AURGEN_ERROR_LOG="$tmp/own-docs.err" AURGEN_MODE=test
                export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN color_enabled=0 DEBUG_LEVEL=0
                # shellcheck source=../lib/gen-pkgbuild0.sh
                source "$ROOT/lib/gen-pkgbuild0.sh"
                load_aurgen_config || exit 1
                gen_pkgbuild0
            ) || { echo "gen_pkgbuild0 failed"; exit 1; }
            # gen_pkgbuild0 rewrites the export-ignore block from package.keep; the tracked file must match.
            cmp -- "$ROOT/.gitattributes" "$own/.gitattributes" || { diff -u -- "$ROOT/.gitattributes" "$own/.gitattributes"; exit 1; }
            cd "$own" || exit 1
            # shellcheck disable=SC1091 # Generated at run time.
            source "$own/aur/PKGBUILD.0" || exit 1
            pkgdir="$tmp/own-docs-pkg" package || { echo "package() failed"; exit 1; }
            for guide in "${own_guides[@]}"; do
                installed="$tmp/own-docs-pkg/usr/share/doc/aurgen/${guide#doc/}"
                [[ -f "$installed" ]] || { echo "missing $installed"; exit 1; }
                [[ "$(stat -c %a "$installed")" == 644 ]] || { echo "$installed is not 644"; exit 1; }
            done
            [[ -f "$tmp/own-docs-pkg/usr/lib/aurgen/VERSION" ]] || { echo "post_package VERSION line did not run"; exit 1; }
            # git mode rewrites only pkgname= to aurgen-git and keeps package(); the guides must still
            # land where the help text points, not under /usr/share/doc/aurgen-git.
            # shellcheck disable=SC2034 # Read by package() from PKGBUILD.0.
            pkgname=aurgen-git
            pkgdir="$tmp/own-docs-git-pkg" package || { echo "package() failed for aurgen-git"; exit 1; }
            for guide in "${own_guides[@]}"; do
                installed="$tmp/own-docs-git-pkg/usr/share/doc/aurgen/${guide#doc/}"
                [[ -f "$installed" ]] || { echo "aurgen-git: missing $installed"; exit 1; }
            done
            [[ ! -e "$tmp/own-docs-git-pkg/usr/share/doc/aurgen-git" ]] || { echo "aurgen-git installs guides under /usr/share/doc/aurgen-git"; exit 1; }
        ) >"$tmp/own-docs.out" 2>&1 || fail "aurgen's own package does not install the user guides under /usr/share/doc/aurgen" "$tmp/own-docs.out"
    fi
fi

# www.github.com is GitHub too: it gets past the refusal.
rm -rf "$other/aur"
mkdir -p "$other/bin"
git -C "$other" config user.email "t@example.com"
git -C "$other" config user.name "t"
git -C "$other" config commit.gpgsign false
printf '#!/bin/sh\necho hi\n' > "$other/bin/imagetool"
chmod +x "$other/bin/imagetool"
git -C "$other" add bin/imagetool
git -C "$other" commit -q -m init
git -C "$other" remote set-url origin "https://www.github.com/example/imagetool.git"
if ! (cd "$other" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --dry-run local) >"$tmp/www.out" 2>"$tmp/www.err"; then
    fail "a www.github.com remote failed" "$tmp/www.err"
fi
if grep -F -q 'only supports GitHub projects' "$tmp/www.err"; then
    fail "a www.github.com remote was refused" "$tmp/www.err"
fi
grep -F -q 'pkgname=imagetool' "$other/aur/dry-run/PKGBUILD" || fail "www.github.com did not write pkgname=imagetool" "$other/aur/dry-run/PKGBUILD"

# ssh.github.com (GitHub's port-443 SSH host) is GitHub too, in both portless spellings.
for ssh_remote in "git@ssh.github.com:example/imagetool.git" "ssh://git@ssh.github.com/example/imagetool.git"; do
    rm -rf "$other/aur"
    git -C "$other" remote set-url origin "$ssh_remote"
    if ! (cd "$other" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --dry-run local) >"$tmp/ssh.out" 2>"$tmp/ssh.err"; then
        fail "the $ssh_remote remote failed" "$tmp/ssh.err"
    fi
    grep -F -q "url='https://github.com/example/imagetool'" "$other/aur/dry-run/PKGBUILD" || fail "$ssh_remote did not give the github.com url" "$other/aur/dry-run/PKGBUILD"
done
# With a port the owner/repo parsers would misread it, so that form is still refused.
rm -rf "$other/aur"
git -C "$other" remote set-url origin "ssh://git@ssh.github.com:443/example/imagetool.git"
if (cd "$other" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --dry-run local) >"$tmp/ssh443.out" 2>"$tmp/ssh443.err"; then
    fail "the ssh.github.com:443 remote was accepted" "$tmp/ssh443.err"
fi
git -C "$other" remote set-url origin "https://www.github.com/example/imagetool.git"

# A Turkish locale must not drop i from the [a-z] ranges that validate names.
tr_loc="$(LC_ALL=C grep -im1 '^tr_TR\.utf-\?8$' < <(locale -a 2>/dev/null) || true)"
if [[ -n "$tr_loc" ]]; then
    trrepo="$tmp/linux-cleaner"
    mkdir -p "$trrepo/bin"
    git -C "$trrepo" init -q -b main
    git -C "$trrepo" config user.email "t@example.com"
    git -C "$trrepo" config user.name "t"
    git -C "$trrepo" config commit.gpgsign false
    git -C "$trrepo" remote add origin "https://github.com/example/linux-cleaner.git"
    printf '#!/bin/sh\necho hi\n' > "$trrepo/bin/linux-cleaner"
    chmod +x "$trrepo/bin/linux-cleaner"
    git -C "$trrepo" add bin/linux-cleaner
    git -C "$trrepo" commit -q -m init
    if ! (cd "$trrepo" && env LC_ALL=tr_TR.UTF-8 PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --dry-run local) >"$tmp/tr.out" 2>"$tmp/tr.err"; then
        fail "a Turkish LC_ALL failed on linux-cleaner" "$tmp/tr.err"
    fi
    if grep -F -q 'Invalid package name' "$tmp/tr.out" "$tmp/tr.err"; then
        fail "a Turkish LC_ALL rejected the name linux-cleaner" "$tmp/tr.err"
    fi
    grep -F -q 'pkgname=linux-cleaner' "$trrepo/aur/dry-run/PKGBUILD" || fail "linux-cleaner did not become the package name linux-cleaner" "$trrepo/aur/dry-run/PKGBUILD"
    # The default package name is the repo name in ASCII lowercase, never a dotless i.
    caprepo="$tmp/ImageTool"
    mkdir -p "$caprepo/bin"
    git -C "$caprepo" init -q -b main
    git -C "$caprepo" config user.email "t@example.com"
    git -C "$caprepo" config user.name "t"
    git -C "$caprepo" config commit.gpgsign false
    git -C "$caprepo" remote add origin "https://github.com/example/ImageTool.git"
    printf '#!/bin/sh\necho hi\n' > "$caprepo/bin/imagetool"
    chmod +x "$caprepo/bin/imagetool"
    git -C "$caprepo" add bin/imagetool
    git -C "$caprepo" commit -q -m init
    if ! (cd "$caprepo" && env LC_ALL=tr_TR.UTF-8 PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --dry-run local) >"$tmp/trcap.out" 2>"$tmp/trcap.err"; then
        fail "a Turkish LC_ALL failed on ImageTool" "$tmp/trcap.err"
    fi
    if grep -F -q 'Invalid package name' "$tmp/trcap.out" "$tmp/trcap.err"; then
        fail "a Turkish LC_ALL folded ImageTool into an invalid package name" "$tmp/trcap.err"
    fi
    grep -F -q 'pkgname=imagetool' "$caprepo/aur/dry-run/PKGBUILD" || fail "ImageTool did not become the package name imagetool" "$caprepo/aur/dry-run/PKGBUILD"
else
    printf 'SKIP: tr_TR.UTF-8 unavailable, Turkish-locale linux-cleaner and ImageTool name rows not run\n'
fi

# Installed layout: bin/ and lib/ live apart and VERSION sits in the lib dir.
inst="$tmp/inst"
mkdir -p "$inst/usr/bin" "$inst/usr/lib/aurgen"
cp "$ROOT/bin/aurgen" "$inst/usr/bin/aurgen"
cp -r "$ROOT/lib/." "$inst/usr/lib/aurgen/"
printf '9.9.9\n' > "$inst/usr/lib/aurgen/VERSION"
if ! RELEASE=0 AURGEN_LIB_DIR="$inst/usr/lib/aurgen" "$inst/usr/bin/aurgen" --version >"$tmp/inst.out" 2>&1; then
    fail "installed aurgen --version failed" "$tmp/inst.out"
fi
if ! grep -F -q 'aurgen version 9.9.9' "$tmp/inst.out"; then
    fail "installed aurgen did not read VERSION from its lib dir" "$tmp/inst.out"
fi

# A copied aurgen runs in release mode on the lib AURGEN_LIB_DIR names, with no
# fallback to development mode. CI=1 (aurgen test sets it for its child runs) must
# not switch it to development mode either.
for env_case in "RELEASE=1" "CI=1"; do
    if ! (unset RELEASE; env "$env_case" AURGEN_LIB_DIR="$inst/usr/lib/aurgen" "$inst/usr/bin/aurgen" --version) >"$tmp/rel.out" 2>&1; then
        fail "installed aurgen --version failed under $env_case" "$tmp/rel.out"
    fi
    grep -F -q 'aurgen version 9.9.9' "$tmp/rel.out" || fail "$env_case: AURGEN_LIB_DIR was not used" "$tmp/rel.out"
    if grep -E -q 'DEVELOPMENT mode|Falling back' "$tmp/rel.out"; then
        fail "$env_case: installed aurgen left release mode" "$tmp/rel.out"
    fi
done


# A relative lib path must survive aur mode changing from a subdirectory to the project root.
cat >> "$inst/usr/lib/aurgen/aur-integration.sh" <<'EOF'
printf 'relative-lib: %s|%s\n' "$PWD" "$LIB_INSTALL_DIR"
EOF
mkdir -p "$repo/subdir"
ln -s "$inst/usr/lib/aurgen" "$repo/subdir/lib"
for release in 0 1; do
    for cdpath in '' .; do
        if ! (cd "$repo/subdir" && env CDPATH="$cdpath" PATH="$stub:$PATH" RELEASE="$release" AURGEN_LIB_DIR="lib" GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN "$inst/usr/bin/aurgen" --dry-run aur) >| "$tmp/relative-lib.out" 2>&1; then
            fail "RELEASE=$release CDPATH=$cdpath: relative AURGEN_LIB_DIR failed" "$tmp/relative-lib.out"
        fi
        grep -F -x -q "relative-lib: $repo|$repo/subdir/lib" "$tmp/relative-lib.out" || fail "RELEASE=$release CDPATH=$cdpath: lib was not absolute and loaded after cd" "$tmp/relative-lib.out"
    done
done


# A color choice made before lib/colors.sh is sourced again (-n, CI) must survive it.
# The check needs a terminal: init_colors already turns color off without one.
color_probe() {
    script -qec "bash -c '$1 AURGEN_ERROR_LOG=/dev/null; source \"$ROOT/lib/colors.sh\"; init_colors; printf \"[%s]\" \"\$YELLOW\"'" /dev/null | tr -d '\r'
}
[[ "$(color_probe '')" == "["$'\e'* ]] || fail "colors.sh should color a terminal by default (pty probe broken?)"
[[ "$(color_probe 'color_enabled=0;')" == "[]" ]] || fail "re-sourcing colors.sh turned color back on after color_enabled=0"

# COLOR=0 or 1 forces color after --no-color and CI. Count escapes in a real run on a terminal.
# script -e passes aurgen's exit status through, so a crash cannot pass as zero escapes.
color_run() {
    local rc=0
    (cd "$repo" && script -qec "env $1 '$ROOT/bin/aurgen' $2 --maxdepth 1 lint" /dev/null) >| "$tmp/color.out" || rc=$?
    # stderr: callers read stdout as the count.
    (( rc == 0 )) || fail "aurgen lint failed on a terminal ($1 $2, exit $rc)" "$tmp/color.out" >&2
    grep -c $'\e\[' "$tmp/color.out" || true
}
color_count="$(color_run X=1 '')" || exit 1
[[ "$color_count" -gt 0 ]] || fail "aurgen lint printed no color on a terminal (pty probe broken?)"
color_count="$(color_run COLOR=0 '')" || exit 1
[[ "$color_count" -eq 0 ]] || fail "COLOR=0 still printed color"
color_count="$(color_run COLOR=1 -n)" || exit 1
[[ "$color_count" -gt 0 ]] || fail "COLOR=1 did not override --no-color"

# aur and git only write packaging files; the AUR push is aur-deploy (or --deploy).
"$ROOT/bin/aurgen" --help >"$tmp/help.out" 2>&1 || fail "--help failed" "$tmp/help.out"
grep -F -q -- 'on stdout (aur, aur-status, doctor' "$tmp/help.out" || fail "--help does not list aur among the --json modes" "$tmp/help.out"
grep -F -q -- 'lint, test, git, aur-deploy, aur-push, aur-pull)' "$tmp/help.out" || fail "--help does not list git, aur-deploy, aur-push and aur-pull among the --json modes" "$tmp/help.out"
# The doc/ paths exist only in a checkout; an installed aurgen must name where the package puts them.
grep -F -q -- '/usr/share/doc/aurgen/' "$tmp/help.out" || fail "--help does not name the installed guides under /usr/share/doc/aurgen/" "$tmp/help.out"
if grep -E -q '^  (aur|git) .*upload to AUR' "$tmp/help.out"; then
    fail "--help says aur or git uploads to the AUR" "$tmp/help.out"
fi
if grep -E -q 'Lint PKGBUILD|on this script' "$tmp/help.out"; then
    fail "--help says lint checks the PKGBUILD or only this script" "$tmp/help.out"
fi
if grep -F -q '(local only)' "$tmp/help.out" || ! grep -E -q '^  --build-only .*local, aur, git' "$tmp/help.out"; then
    fail "--help does not advertise --build-only for local, aur, git" "$tmp/help.out"
fi
# --help ends with a first-run walkthrough naming the Next: chain in order; --usage stays minimal.
"$ROOT/bin/aurgen" --help >"$tmp/help-stdout.out" 2>/dev/null || fail "--help failed" "$tmp/help-stdout.out"
first_run="$(sed -n '/^First run:/,$p' "$tmp/help-stdout.out" | tr '\n' ' ')"
if ! grep -E -q '^First run: [^ ].*aurgen doctor.* config init .* -d local .* aur-deploy' <<< "$first_run"; then
    fail "--help does not end with a First run: walkthrough from aurgen doctor through config init, -d local and aur-deploy" "$tmp/help-stdout.out"
fi
first_run_usage="$("$ROOT/bin/aurgen" --usage 2>/dev/null)" || fail "--usage failed"
if grep -F -q 'First run:' <<< "$first_run_usage"; then
    fail "--usage prints the First run: walkthrough"
fi
# A dry run writes preview files and logs, so --help must not promise "no changes".
if grep -F -q 'no changes, for testing' "$tmp/help.out" || ! grep -E -q '^  -d, --dry-run .*aur/dry-run/' "$tmp/help.out"; then
    fail "--help still says --dry-run makes no changes, or does not name aur/dry-run/" "$tmp/help.out"
fi

# Untagged repos and controlled mode/build failures must not trigger ERR-trap [FATAL] diagnostics.
fatal_repo="$tmp/fatal-check"
mkdir -p "$fatal_repo"
git -C "$fatal_repo" init -q -b main
git -C "$fatal_repo" config user.email "t@example.com"
git -C "$fatal_repo" config user.name "t"
git -C "$fatal_repo" config commit.gpgsign false
printf '#!/bin/bash\nprintf ok\n' > "$fatal_repo/app"
chmod +x "$fatal_repo/app"
git -C "$fatal_repo" add app
git -C "$fatal_repo" commit -q -m init
git -C "$fatal_repo" remote add origin "https://github.com/example/fatal-check.git"

: >| "$AURGEN_ERROR_LOG"
if ! (cd "$fatal_repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n -d git) >"$tmp/untagged-git.out" 2>"$tmp/untagged-git.err"; then
    fail "dry-run git on untagged repo failed" "$tmp/untagged-git.err"
fi
if grep -F -q '[FATAL]' "$tmp/untagged-git.err" "$AURGEN_ERROR_LOG"; then
    fail "untagged dry-run git emitted [FATAL]" "$tmp/untagged-git.err"
fi

for err_case in "config-no-arg:config" "deploy-no-pkgbuild:aur-deploy"; do
    label="${err_case%%:*}"
    mode_arg="${err_case#*:}"
    : >| "$AURGEN_ERROR_LOG"
    rm -f "$fatal_repo/aur/PKGBUILD" "$fatal_repo/aur/.SRCINFO"
    if (cd "$fatal_repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n "$mode_arg") >"$tmp/$label.out" 2>"$tmp/$label.err"; then
        fail "$label: expected non-zero exit" "$tmp/$label.out"
    fi
    if grep -F -q '[FATAL]' "$tmp/$label.err" "$AURGEN_ERROR_LOG"; then
        fail "$label: controlled failure emitted [FATAL]" "$tmp/$label.err"
    fi
done

fail_stub="$tmp/fail-makepkg"
mkdir -p "$fail_stub"
cat > "$fail_stub/makepkg" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == "--printsrcinfo" ]]; then
    printf 'pkgbase = fatal-check-git\n\tpkgname = fatal-check-git\n'
    exit 0
fi
exit 2
EOF
chmod +x "$fail_stub/makepkg"
: >| "$AURGEN_ERROR_LOG"
rc=0
(cd "$fatal_repo" && PATH="$fail_stub:$stub:$PATH" "$ROOT/bin/aurgen" -n --build-only git) >"$tmp/build-fail.out" 2>"$tmp/build-fail.err" || rc=$?
[[ "$rc" -eq 2 ]] || fail "--build-only git did not preserve makepkg exit status 2 (got $rc)" "$tmp/build-fail.err"
if grep -F -q '[FATAL]' "$tmp/build-fail.err" "$AURGEN_ERROR_LOG"; then
    fail "--build-only makepkg failure emitted [FATAL]" "$tmp/build-fail.err"
fi

# Direct unit tests for lib/valid-modes.sh (guard, VALID_MODES, is_valid_mode, and usage).
if bash "$ROOT/lib/valid-modes.sh" >"$tmp/vm-direct.out" 2>"$tmp/vm-direct.err"; then
    fail "lib/valid-modes.sh should refuse direct execution"
fi
grep -Fq 'must be sourced, not executed' "$tmp/vm-direct.err" || fail "lib/valid-modes.sh guard message missing" "$tmp/vm-direct.err"

if ! (
    # shellcheck source=../lib/valid-modes.sh
    source "$ROOT/lib/valid-modes.sh"
    expected_modes=(local aur git aur-init aur-deploy aur-push aur-pull aur-status doctor clean recover test lint golden config)
    [[ "${#VALID_MODES[@]}" -eq "${#expected_modes[@]}" ]] || exit 1
    for m in "${expected_modes[@]}"; do
        is_valid_mode "$m" || exit 2
    done
    for bad in "" "unknown" "local " " local" "AUR" "--help"; do
        if is_valid_mode "$bad"; then
            exit 3
        fi
    done
    usage_out="$(usage)"
    [[ "$usage_out" == *"Usage: aurgen <mode> [options]"* ]] || exit 4
    [[ "$usage_out" == *"aur-push"* && "$usage_out" == *"--build-only"* && "$usage_out" == *"--rollback"* ]] || exit 5
    [[ "$usage_out" == *"  aur-pull  Fast-forward a behind AUR clone from the AUR"* ]] || exit 8
    [[ "$usage_out" == *"  recover   Restore the backups an interrupted run left in aur/"* ]] || exit 7
    [[ "$usage_out" != *"no changes, for testing"* && "$usage_out" == *"--dry-run       Preview"*"aur/dry-run/"* ]] || exit 6
); then
    fail "lib/valid-modes.sh unit assertions failed"
fi

# aurgen_init's mode classes: every mode in VALID_MODES has an expected class here, and the
# predicates agree with it. Values are "<imports recipe> <generates PKGBUILD.0>".
if ! (
    set +u
    export LIB_INSTALL_DIR="$ROOT/lib" AURGEN_ERROR_LOG="$tmp/mode-class.err" color_enabled=0
    # shellcheck source=../lib/valid-modes.sh
    source "$ROOT/lib/valid-modes.sh"
    # shellcheck source=../lib/init.sh
    source "$ROOT/lib/init.sh"
    declare -A expected_class=(
        [local]="1 1" [aur]="1 1" [git]="1 1" [golden]="1 1"
        [aur-init]="1 0" [aur-deploy]="1 0" [aur-push]="1 0" [aur-pull]="1 0"
        [lint]="0 0" [clean]="0 0" [config]="0 0" [test]="0 0"
        [aur-status]="0 0" [doctor]="0 0" [recover]="0 0"
    )
    mode_class() {
        local imports=0 generates=0
        _init_mode_imports_recipe && imports=1
        _init_mode_generates_pkgbuild0 && generates=1
        printf '%s %s' "$imports" "$generates"
    }
    for m in "${VALID_MODES[@]}"; do
        if [[ -z "${expected_class[$m]+x}" ]]; then
            echo "mode '$m' in VALID_MODES has no expected init class"
            exit 1
        fi
        got="$(AURGEN_MODE="$m" mode_class)"
        if [[ "$got" != "${expected_class[$m]}" ]]; then
            echo "mode '$m' init class is '$got', expected '${expected_class[$m]}'"
            exit 2
        fi
    done
    # Direct aurgen_init callers run without a mode; they and unknown modes import and generate.
    got="$(unset AURGEN_MODE; mode_class)"
    [[ "$got" == "1 1" ]] || { echo "unset mode init class is '$got', expected '1 1'"; exit 3; }
    got="$(AURGEN_MODE=unknown-mode mode_class)"
    [[ "$got" == "1 1" ]] || { echo "unknown mode init class is '$got', expected '1 1'"; exit 4; }
) >"$tmp/mode-class.out" 2>&1; then
    fail "aurgen_init mode classes disagree with the expected table" "$tmp/mode-class.out"
fi

# The maintained mode lists must follow the tree: every lib/modes/*.sh file has an entry in
# PROJECT-STRUCTURE.md's Mode Implementations list, and every aur-* mode in VALID_MODES has a
# row in the quick reference Commands table.
structure_doc="$ROOT/doc/PROJECT-STRUCTURE.md"
quick_doc="$ROOT/doc/AUR-QUICK-REFERENCE.md"
if [[ ! -f "$structure_doc" || ! -f "$quick_doc" ]]; then
    echo "SKIP: doc/PROJECT-STRUCTURE.md or doc/AUR-QUICK-REFERENCE.md is absent; mode lists not checked"
else
    mode_list=$(awk '/^### Mode Implementations \(`lib\/modes\/`\)$/ { on = 1; next } on && /^#/ { exit } on { print }' "$structure_doc")
    [[ -n "$mode_list" ]] || fail "$structure_doc has no Mode Implementations list"
    mode_files=("$ROOT"/lib/modes/*.sh)
    [[ -f "${mode_files[0]}" ]] || fail "lib/modes/ has no mode files"
    for mode_file in "${mode_files[@]}"; do
        mode_base=${mode_file##*/}
        grep -Fq -- "- \`$mode_base\` — " <<<"$mode_list" \
            || fail "$structure_doc Mode Implementations does not list lib/modes/$mode_base"
    done
    grep -Fq -- '`aur-pull`' <<<"$(grep -F -- '- `aur-deploy.sh` — ' <<<"$mode_list")" \
        || fail "$structure_doc Mode Implementations does not name aur-pull on the aur-deploy.sh entry"

    commands_table=$(awk '$0 == "## Commands" { on = 1; next } on && /^## / { exit } on { print }' "$quick_doc")
    [[ -n "$commands_table" ]] || fail "$quick_doc has no Commands table"
    aur_modes=$(
        # shellcheck source=../lib/valid-modes.sh
        source "$ROOT/lib/valid-modes.sh"
        for m in "${VALID_MODES[@]}"; do
            [[ "$m" != aur-* ]] || printf '%s\n' "$m"
        done
    )
    [[ "$aur_modes" == $'aur-init\naur-deploy\naur-push\naur-pull\naur-status' ]] \
        || fail "VALID_MODES aur-* modes changed; got: $aur_modes"
    while IFS= read -r m; do
        grep -Fq -- "| \`aurgen $m\` | " <<<"$commands_table" \
            || fail "$quick_doc Commands table has no \`aurgen $m\` row"
    done <<<"$aur_modes"
fi

# Preflight refusals (missing/non-GitHub origin, --dry-run clean/golden, missing required tools)
# must fail fast before aurgen_init creates aur/ or mutates a tracked .gitattributes.
preflight="$tmp/preflight-clean"
mkdir -p "$preflight"
git -C "$preflight" init -q -b main
git -C "$preflight" config user.email "t@example.com"
git -C "$preflight" config user.name "t"
git -C "$preflight" config commit.gpgsign false
printf '*.txt text\n' > "$preflight/.gitattributes"
printf '# preflight\n' > "$preflight/README.md"
git -C "$preflight" add .gitattributes README.md
git -C "$preflight" commit -q -m init

: >| "$AURGEN_ERROR_LOG"
if (cd "$preflight" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n local) >"$tmp/pf-noorigin.out" 2>"$tmp/pf-noorigin.err"; then
    fail "missing origin should be refused" "$tmp/pf-noorigin.out"
fi
grep -F -q 'No remote origin URL found' "$tmp/pf-noorigin.err" || fail "missing origin error not explained" "$tmp/pf-noorigin.err"
[[ ! -e "$preflight/aur" ]] || fail "missing origin refusal created aur/"
[[ -z "$(git -C "$preflight" status --porcelain)" ]] || fail "missing origin refusal dirtied worktree"

origin_credential=synthetic-origin-token
origin_userinfo="${origin_credential}-user:${origin_credential}-pass"
git -C "$preflight" remote add origin "https://$origin_userinfo@gitlab.com:8443/example/preflight@v2.git?token=${origin_credential}-query#${origin_credential}-fragment"
for color in 0 1; do
    origin_err="$tmp/pf-gitlab-$color.err"
    # Color detection needs a terminal on stdout. Capture aurgen's stderr separately.
    if (cd "$preflight" && TERM=xterm COLOR="$color" PATH="$ROOT/bin:$stub:$PATH" \
        cli_stderr="$origin_err" script -qec 'aurgen local 2>"$cli_stderr"' /dev/null) >|"$tmp/pf-gitlab.out"; then
        fail "non-GitHub origin should be refused with COLOR=$color" "$tmp/pf-gitlab.out"
    fi
    if grep -Fq -- "$origin_credential" "$tmp/pf-gitlab.out" "$origin_err"; then
        fail "non-GitHub refusal exposed the origin credential with COLOR=$color"
    fi
    if (( color )) && ! grep -Fq $'\e[' "$origin_err"; then
        fail "non-GitHub refusal did not use color on a terminal" "$origin_err"
    fi
    grep -Fq 'only supports GitHub projects' "$origin_err" || fail "non-GitHub refusal missing message" "$origin_err"
    grep -Fq 'https://gitlab.com:8443/example/preflight@v2.git' "$origin_err" || fail "non-GitHub refusal missing origin URL" "$origin_err"
done
for url in "https://github.com/example/preflight.git#${origin_credential}-fragment" \
    "user:$origin_credential@github.com:example/preflight.git" \
    "hg::https://${origin_credential}-helper@gitlab.com/example/preflight.git" \
    "custom://https://$origin_userinfo@gitlab.com/example/preflight.git" \
    "custom::private/${origin_credential}-helper"; do
    git -C "$preflight" remote set-url origin "$url"
    if (cd "$preflight" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n config show effective) >|"$tmp/pf-url.out" 2>|"$tmp/pf-url.err"; then
        fail "unsupported origin should be refused"
    fi
    if grep -Fq -- "$origin_credential" "$tmp/pf-url.out" "$tmp/pf-url.err"; then
        fail "origin refusal exposed private remote data"
    fi
done
[[ ! -e "$preflight/aur" ]] || fail "non-GitHub refusal created aur/"
[[ -z "$(git -C "$preflight" status --porcelain)" ]] || fail "non-GitHub refusal modified .gitattributes"

git -C "$preflight" remote set-url origin "https://github.com/example/preflight.git"
for dry_mode in clean golden; do
    if (cd "$preflight" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --dry-run "$dry_mode") >"$tmp/pf-dry-$dry_mode.out" 2>"$tmp/pf-dry-$dry_mode.err"; then
        fail "--dry-run $dry_mode should be refused" "$tmp/pf-dry-$dry_mode.out"
    fi
    [[ ! -e "$preflight/aur" ]] || fail "--dry-run $dry_mode created aur/ before refusal"
    [[ -z "$(git -C "$preflight" status --porcelain)" ]] || fail "--dry-run $dry_mode modified .gitattributes"
done

min_bin="$tmp/min-bin"
mkdir -p "$min_bin"
for tool in bash git getopt awk tr dirname basename realpath mkdir chmod rm cat curl; do
    ln -s "$(command -v "$tool")" "$min_bin/$tool"
done
if (cd "$preflight" && PATH="$min_bin" "$ROOT/bin/aurgen" -n local) >"$tmp/pf-notool.out" 2>"$tmp/pf-notool.err"; then
    fail "missing makepkg/updpkgsums should be refused" "$tmp/pf-notool.out"
fi
grep -F -q "Missing required tool(s) for 'local' mode" "$tmp/pf-notool.out" "$tmp/pf-notool.err" || fail "missing-tool error not printed" "$tmp/pf-notool.err"
grep -F -q "/usr/share/doc/aurgen/AUR.md" "$tmp/pf-notool.out" "$tmp/pf-notool.err" || fail "missing-tool error does not name the installed guide path" "$tmp/pf-notool.err"
grep -F -q "sudo pacman -S pacman-contrib" "$tmp/pf-notool.out" "$tmp/pf-notool.err" || fail "missing-tool hint for updpkgsums not printed" "$tmp/pf-notool.out"
[[ ! -e "$preflight/aur" ]] || fail "missing-tool refusal created aur/"
[[ -z "$(git -C "$preflight" status --porcelain)" ]] || fail "missing-tool refusal modified .gitattributes"
if grep -F -q '[FATAL]' "$tmp/pf-noorigin.err" "$tmp"/pf-gitlab-{0,1}.err "$tmp/pf-dry-clean.err" "$tmp/pf-dry-golden.err" "$tmp/pf-notool.err" "$AURGEN_ERROR_LOG"; then
    fail "preflight refusal emitted [FATAL]" "$AURGEN_ERROR_LOG"
fi

# Invalid COLOR must fail fast with a clear diagnostic and never trigger [FATAL].
for bad_color in yes 2 foo-bar " "; do
    if env COLOR="$bad_color" "$ROOT/bin/aurgen" --version >|"$tmp/bad-color.out" 2>|"$tmp/bad-color.err"; then
        fail "COLOR=$bad_color should fail" "$tmp/bad-color.out"
    fi
    grep -F -q "Invalid COLOR: $bad_color (expected 0 or 1)" "$tmp/bad-color.err" || fail "bad COLOR=$bad_color missing message" "$tmp/bad-color.err"
    if grep -F -q '[FATAL]' "$tmp/bad-color.err"; then
        fail "bad COLOR=$bad_color emitted [FATAL]" "$tmp/bad-color.err"
    fi
done

# Point the copied executable at a missing release library on any host.
fallback_repo="$tmp/fallback-repo"
mkdir -p "$fallback_repo/bin"
sed "s|/usr/lib/aurgen|$tmp/missing-usr-lib|g" "$ROOT/bin/aurgen" > "$fallback_repo/bin/aurgen"
chmod +x "$fallback_repo/bin/aurgen"

# Sourcing the project's helper would make --version exit successfully.
library_project="$tmp/library-project"
mkdir -p "$library_project/lib" "$library_project/subdir"
printf 'exit 0\n' > "$library_project/lib/helpers.sh" || fail "could not prepare the project library"
for start_dir in "$library_project" "$library_project/subdir"; do
    if (cd "$start_dir" && "$fallback_repo/bin/aurgen" --version) >|"$tmp/missing-lib.out" 2>|"$tmp/missing-lib.err"; then
        fail "copied aurgen loaded the project library from $start_dir" "$tmp/missing-lib.out"
    fi
    grep -Fq "$fallback_repo/lib/helpers.sh" "$tmp/missing-lib.err" || fail "missing-library error omitted the executable's library path" "$tmp/missing-lib.err"
done

# Non-TTY and CI=1 fallbacks from missing release lib dir must skip the 5s sleep.
ln -s "$ROOT/lib" "$fallback_repo/lib"
ln -s "$ROOT/VERSION" "$fallback_repo/VERSION"

SECONDS=0
if ! (env -u CI RELEASE=1 "$fallback_repo/bin/aurgen" --version < /dev/null >|"$tmp/fallback.out" 2>|"$tmp/fallback.err"); then
    fail "non-TTY fallback failed" "$tmp/fallback.err"
fi
(( SECONDS < 3 )) || fail "non-TTY fallback waited ${SECONDS}s instead of skipping sleep" "$tmp/fallback.err"
grep -F -q 'Falling back to development mode (RELEASE=0)...' "$tmp/fallback.err" || fail "fallback notice missing" "$tmp/fallback.err"

SECONDS=0
if ! script -qec "env CI=1 RELEASE=1 '$fallback_repo/bin/aurgen' --version" /dev/null >|"$tmp/fallback-ci.out" 2>&1; then
    fail "CI=1 TTY fallback failed" "$tmp/fallback-ci.out"
fi
(( SECONDS < 3 )) || fail "CI=1 fallback waited ${SECONDS}s instead of skipping sleep" "$tmp/fallback-ci.out"
grep -F -q 'Falling back to development mode (RELEASE=0)...' "$tmp/fallback-ci.out" || fail "CI=1 fallback notice missing" "$tmp/fallback-ci.out"

# Early CLI errors before option parsing must honor CI=1 and COLOR=0/1 on a terminal.
no_getopt_bin="$tmp/no-getopt-bin"
bad_getopt_bin="$tmp/bad-getopt-bin"
mkdir -p "$no_getopt_bin" "$bad_getopt_bin"
for tool in bash dirname realpath mkdir chmod tr tput; do
    tool_path="$(command -v "$tool")" || fail "required test helper tool missing: $tool"
    ln -s "$tool_path" "$no_getopt_bin/$tool"
    ln -s "$tool_path" "$bad_getopt_bin/$tool"
done
printf '#!/bin/bash\nexit 0\n' > "$bad_getopt_bin/getopt"
chmod +x "$bad_getopt_bin/getopt"

check_early_color() {
    local label="$1" bin_dir="$2" env_spec="$3" expect_color="$4" expect_msg="$5"
    local rc=0 escapes=0
    script -qec "env -u CI -u COLOR -u NO_COLOR $env_spec PATH='$bin_dir' '$ROOT/bin/aurgen' --version" /dev/null >| "$tmp/early-color.out" || rc=$?
    (( rc != 0 )) || fail "$label unexpectedly succeeded" "$tmp/early-color.out"
    grep -F -q "$expect_msg" "$tmp/early-color.out" || fail "$label missing expected message '$expect_msg'" "$tmp/early-color.out"
    escapes="$(grep -c $'\e\[' "$tmp/early-color.out" || true)"
    if [[ "$expect_color" == "0" && "$escapes" -gt 0 ]]; then
        fail "$label emitted ANSI color escapes" "$tmp/early-color.out"
    fi
    if [[ "$expect_color" == "1" && "$escapes" -eq 0 ]]; then
        fail "$label did not emit ANSI color escapes" "$tmp/early-color.out"
    fi
}

check_early_color "missing getopt CI=1" "$no_getopt_bin" "CI=1" 0 "Missing required tool:"
check_early_color "missing getopt COLOR=0" "$no_getopt_bin" "COLOR=0" 0 "Missing required tool:"
check_early_color "missing getopt CI=1 COLOR=1" "$no_getopt_bin" "CI=1 COLOR=1" 1 "Missing required tool:"
check_early_color "non-GNU getopt CI=1" "$bad_getopt_bin" "CI=1" 0 "GNU getopt required (util-linux)"
check_early_color "non-GNU getopt COLOR=0" "$bad_getopt_bin" "COLOR=0" 0 "GNU getopt required (util-linux)"
check_early_color "non-GNU getopt CI=1 COLOR=1" "$bad_getopt_bin" "CI=1 COLOR=1" 1 "GNU getopt required (util-linux)"

# --config and AURGEN_CONFIG_FILE option handling
usage_out="$("$ROOT/bin/aurgen" --usage 2>&1)" || fail "--usage failed"
grep -F -q -- "-c, --config FILE" <<< "$usage_out" || fail "--usage missing -c, --config FILE" "$usage_out"
help_out="$("$ROOT/bin/aurgen" --help 2>&1)" || fail "--help failed"
grep -F -q -- "-c, --config FILE" <<< "$help_out" || fail "--help missing -c, --config FILE" "$help_out"

cfg_repo="$tmp/cfg-repo"
mkdir -p "$cfg_repo/bin" "$cfg_repo/custom"
printf '#!/bin/bash\necho hi\n' > "$cfg_repo/bin/demo"
chmod +x "$cfg_repo/bin/demo"
(
    cd "$cfg_repo" || exit 1
    git init -q
    git config user.email test@example.com
    git config user.name Tester
    git remote add origin https://github.com/example/cfg-repo.git
    git add bin/demo
    git commit -q -m "init"
    git tag -a v1.0.0 -m "v1.0.0"
)

if (cd "$cfg_repo" && "$ROOT/bin/aurgen" -n -c "" local) >|"$tmp/cfg-empty.out" 2>|"$tmp/cfg-empty.err"; then
    fail "empty --config unexpectedly succeeded" "$tmp/cfg-empty.err"
fi
grep -F -q -- "--config requires a non-empty file path" "$tmp/cfg-empty.err" || fail "empty --config error mismatch" "$tmp/cfg-empty.err"
[[ ! -e "$cfg_repo/aur" ]] || fail "empty --config preflight created aur/"

if (cd "$cfg_repo" && "$ROOT/bin/aurgen" -n -c "$cfg_repo" local) >|"$tmp/cfg-dir.out" 2>|"$tmp/cfg-dir.err"; then
    fail "directory --config unexpectedly succeeded" "$tmp/cfg-dir.err"
fi
grep -F -q "is a directory" "$tmp/cfg-dir.err" || fail "directory --config error mismatch" "$tmp/cfg-dir.err"
[[ ! -e "$cfg_repo/aur" ]] || fail "directory --config preflight created aur/"

if (cd "$cfg_repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n -c "$cfg_repo/missing.yaml" local) >|"$tmp/cfg-missing.out" 2>|"$tmp/cfg-missing.err"; then
    fail "missing --config unexpectedly succeeded" "$tmp/cfg-missing.err"
fi
grep -F -q "Configuration file not found" "$tmp/cfg-missing.err" || fail "missing --config error mismatch" "$tmp/cfg-missing.err"
[[ ! -e "$cfg_repo/aur" ]] || fail "missing --config preflight created aur/"

if (cd "$cfg_repo" && AURGEN_CONFIG_FILE="$cfg_repo" "$ROOT/bin/aurgen" -n local) >|"$tmp/cfg-envdir.out" 2>|"$tmp/cfg-envdir.err"; then
    fail "directory AURGEN_CONFIG_FILE unexpectedly succeeded" "$tmp/cfg-envdir.err"
fi
grep -F -q "is a directory" "$tmp/cfg-envdir.err" || fail "directory AURGEN_CONFIG_FILE error mismatch" "$tmp/cfg-envdir.err"
[[ ! -e "$cfg_repo/aur" ]] || fail "directory AURGEN_CONFIG_FILE preflight created aur/"

mkdir -p "$cfg_repo/aur"
cat > "$cfg_repo/aur/PKGBUILD" <<'EOF'
pkgname=decoy-from-pkgbuild
pkgver=1.0.0
pkgrel=1
EOF
cat > "$cfg_repo/custom/alt.yaml" <<'EOF'
package:
  name: custom-cli-pkg
  description: Custom CLI config package

bin:
  source: bin
  destination: usr/bin
  permissions: executable
EOF
if ! (cd "$cfg_repo" && AURGEN_CONFIG_FILE="$cfg_repo/missing-env.yaml" PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n -c custom/alt.yaml --dry-run local) >|"$tmp/cfg-dry.out" 2>|"$tmp/cfg-dry.err"; then
    fail "relative --config dry-run local failed" "$tmp/cfg-dry.err"
fi
grep -F -q "pkgname=custom-cli-pkg" "$cfg_repo/aur/dry-run/PKGBUILD" || fail "--config custom package.name not applied to dry-run PKGBUILD" "$cfg_repo/aur/dry-run/PKGBUILD"
[[ ! -e "$cfg_repo/aur/aurgen.install.yaml" ]] || fail "--config run auto-imported or created default aur/aurgen.install.yaml"

# --diff and --json preflight checks
grep -F -q -- "--diff" <<< "$usage_out" || fail "--usage missing --diff" "$usage_out"
grep -F -q -- "--json" <<< "$usage_out" || fail "--usage missing --json" "$usage_out"
grep -F -q -- "--non-interactive" <<< "$usage_out" || fail "--usage missing --non-interactive" "$usage_out"
grep -F -q -- "--diff" <<< "$help_out" || fail "--help missing --diff" "$help_out"
grep -F -q -- "--json" <<< "$help_out" || fail "--help missing --json" "$help_out"
grep -F -q -- "--non-interactive" <<< "$help_out" || fail "--help missing --non-interactive" "$help_out"

json_modes_refusal="--json is only valid with aur, aur-status, doctor, config detect, config show effective, lint, or test, and with git, aur-deploy, aur-push or aur-pull"
expect_refused_in_scratch diff-badmode "--diff is only valid with aur-status" --diff local
expect_refused_in_scratch json-badmode "$json_modes_refusal" --json clean
# --json --deploy is one aur or git run; tests/test-git-deploy-json.sh checks its merged document.
expect_refused_in_scratch json-deploy "--deploy is only valid with aur or git" --json --deploy local
expect_refused_in_scratch json-rollback "--json cannot be combined with --rollback" --json aur-deploy --rollback
expect_refused_in_scratch json-badcfg "$json_modes_refusal" --json config edit

# --verify-build only checks a deploy; tests/test-deploy-verify-build.sh runs the build itself.
grep -F -q -- "--verify-build" <<< "$usage_out" || fail "--usage missing --verify-build" "$usage_out"
grep -F -q -- "--verify-build" <<< "$help_out" || fail "--help missing --verify-build" "$help_out"
verify_build_refusal="--verify-build is only valid with aur-deploy, or aur/git with --deploy"
expect_refused_in_scratch verify-build-local "$verify_build_refusal" --verify-build local
expect_refused_in_scratch verify-build-aur "$verify_build_refusal" --verify-build aur
expect_refused_in_scratch verify-build-push "$verify_build_refusal" --verify-build aur-push
expect_refused_in_scratch verify-build-rollback "--verify-build cannot be combined with --rollback" --verify-build aur-deploy --rollback
expect_refused_in_scratch verify-build-build-only "--verify-build cannot be combined with --build-only" --verify-build --build-only aur

# --pull only precedes a run that regenerates from the pulled clone; tests/test-aur-pull-before-gen.sh
# runs the pull itself. A standalone aur-deploy after a pull could downgrade a newer pkgrel.
grep -F -q -- "--pull" <<< "$usage_out" || fail "--usage missing --pull" "$usage_out"
grep -F -q -- "--pull" <<< "$help_out" || fail "--help missing --pull" "$help_out"
for pull_mode in local aur-init aur-deploy aur-push aur-pull aur-status doctor clean recover test lint golden; do
    expect_refused_in_scratch "pull-$pull_mode" "--pull is only valid with aur or git" --pull "$pull_mode"
done
expect_refused_in_scratch pull-package "--pull is only valid with aur or git" --pull --package demo aur-pull

lint_json_repo="$tmp/lint-json-repo"
mkdir -p "$lint_json_repo"
printf '#!/bin/bash\nprintf "ok\\n"\n' >| "$lint_json_repo/ok.sh"
if ! (
    cd "$lint_json_repo" || exit 1
    git init -q
    git remote add origin "https://github.com/example/demo.git"
    git add ok.sh
    "$ROOT/bin/aurgen" --json lint
) >|"$tmp/lint-json.out" 2>|"$tmp/lint-json.err"; then
    fail "--json lint failed on valid repo" "$tmp/lint-json.err"
fi
python3 - "$tmp/lint-json.out" <<'PY' || fail "--json lint output invalid" "$tmp/lint-json.out"
import json, sys
data = json.loads(open(sys.argv[1]).read())
assert data["ok"] is True
assert data["summary"]["passed"] == 1 and data["summary"]["failed"] == 0
assert [f["path"] for f in data["files"]] == ["ok.sh"]
assert data["files"][0]["bashn_report"] is None
assert data["files"][0]["shellcheck_report"] is None
PY

test_json_stub="$tmp/test-json-bin"
mkdir -p "$test_json_stub"
cat >| "$test_json_stub/makepkg" <<'EOF'
#!/bin/bash
if [[ "${FAIL_GIT_MODE:-0}" == "1" ]] && grep -Fq -- 'pkgname=demo-git' PKGBUILD 2>/dev/null; then
    exit 1
fi
exit 0
EOF
for tool in updpkgsums gpg jq; do
    printf '#!/bin/bash\nexit 0\n' >| "$test_json_stub/$tool"
done
cat > "$test_json_stub/namcap" <<'EOF'
#!/bin/bash
# The first test still needs its local report, but its dry-run child has released the build lock.
if [[ -n "${SECOND_TEST_LOG:-}" && ! -e "$SECOND_TEST_LOG" ]]; then
    "$AURGEN_BIN" clean >/dev/null 2>>"$AURGEN_ERROR_LOG" || exit 1
    AURGEN_LOG="$SECOND_TEST_LOG" SECOND_TEST_LOG='' "$AURGEN_BIN" --json test >/dev/null 2>>"$AURGEN_ERROR_LOG" || exit 1
fi
printf 'namcap for %s\n' "$AURGEN_LOG"
EOF
# test and golden mark their dry-run children offline: any gh or curl call is recorded and fails.
test_json_probe="$tmp/test-json-network-probe.called"
for tool in gh curl; do
    printf '#!/bin/bash\nprintf "%%s mode=%%s %%s\\n" %s "${AURGEN_MODE:-}" "$*" >> %q\nexit 99\n' "$tool" "$test_json_probe" >| "$test_json_stub/$tool"
done
chmod +x "$test_json_stub"/*

test_reports="$lint_json_repo/aur/test"
mkdir -p -- "$test_reports" || exit 1
explicit_log="$test_reports/test-local-1.log"
printf 'prior output\n' > "$explicit_log"
if ! (
    cd "$lint_json_repo" || exit 1
    git config user.email "t@example.com"
    git config user.name "t"
    git config commit.gpgsign false
    git commit -q -m init
    AURGEN_LOG=aur/test/test-local-1.log AURGEN_ERROR_LOG='' SECOND_TEST_LOG="$tmp/second-test.log" \
        PATH="$test_json_stub:$PATH" "$ROOT/bin/aurgen" --json test
) >|"$tmp/test-json-ok.out" 2>|"$tmp/test-json-ok.err"; then
    fail "--json test failed when all stubbed modes succeeded" "$tmp/test-json-ok.err"
fi
[[ ! -e "$test_json_probe" ]] || fail "--json test ran gh or curl in its dry-run children" "$test_json_probe"
for run_log in "$explicit_log" "$tmp/second-test.log"; do
    report=$(grep -Fxl "namcap for $run_log" "$test_reports"/run.*/test-local.log) || fail "missing local report for $run_log"
    report_dir=${report%/*}
    [[ "$(stat -c %a "$report_dir")" == 700 ]] || fail "report directory is not private: $report_dir"
    for mode in local aur git; do
        grep -Fxq "Running in \"$mode\" mode" "$run_log" || fail "test report lost $mode child output" "$run_log"
        report="$report_dir/test-$mode.log"
        [[ "$(grep -F 'namcap for ' "$report")" == "namcap for $run_log" ]] || fail "overlapping tests mixed their $mode reports" "$report"
    done
    grep -Fq 'Failed to parse options.' "$report_dir/test-invalid--0.log" || fail "missing invalid argument report in $report_dir"
    grep -Fxq 'Error: Failed to parse options.' "$run_log" || fail "test report lost invalid argument diagnostics"
done
grep -Fxq 'prior output' "$explicit_log" || fail "test truncated its explicit output log"

# Also keep unrelated files and explicit destinations inside a completed run's directory.
printf 'operator notes\n' > "$report_dir/test-notes.log"
if ! (cd "$lint_json_repo" && AURGEN_ERROR_LOG="$report_dir/test-aur.log" "$ROOT/bin/aurgen" clean) >|"$tmp/clean-reports.out" 2>&1; then
    fail "clean failed on completed test reports" "$tmp/clean-reports.out"
fi
[[ ! -e "$report_dir/test-local.log" && ! -e "$report_dir/test-invalid--0.log" ]] || fail "clean kept a completed child report"
grep -Fxq "namcap for $tmp/second-test.log" "$report_dir/test-aur.log" || fail "clean removed its explicit error log"
grep -Fxq 'operator notes' "$report_dir/test-notes.log" || fail "clean removed an unrecorded file"
grep -Fxq 'prior output' "$explicit_log" || fail "clean removed a user log from aur/test"

python3 - "$tmp/test-json-ok.out" <<'PY' || fail "--json test passing output invalid" "$tmp/test-json-ok.out"
import json, sys
raw = open(sys.argv[1]).read()
assert len(raw.splitlines()) == 1, raw
data = json.loads(raw)
assert data == {
    "ok": True,
    "errors": 0,
    "namcap_available": True,
    "modes": [
        {"mode": "local", "ok": True, "golden_status": "skipped_missing"},
        {"mode": "aur", "ok": True, "golden_status": "skipped_missing"},
        {"mode": "git", "ok": True, "golden_status": "skipped_missing"},
    ],
}, data
PY

if (
    cd "$lint_json_repo" || exit 1
    FAIL_GIT_MODE=1 PATH="$test_json_stub:$PATH" "$ROOT/bin/aurgen" --json test
) >|"$tmp/test-json-fail.out" 2>|"$tmp/test-json-fail.err"; then
    fail "--json test unexpectedly succeeded when git mode failed" "$tmp/test-json-fail.out"
fi
python3 - "$tmp/test-json-fail.out" <<'PY' || fail "--json test failing output invalid" "$tmp/test-json-fail.out"
import json, sys
raw = open(sys.argv[1]).read()
assert len(raw.splitlines()) == 1, raw
data = json.loads(raw)
assert data == {
    "ok": False,
    "errors": 1,
    "namcap_available": True,
    "modes": [
        {"mode": "local", "ok": True, "golden_status": "skipped_missing"},
        {"mode": "aur", "ok": True, "golden_status": "skipped_missing"},
        {"mode": "git", "ok": False, "golden_status": "skipped_missing"},
    ],
}, data
PY
[[ ! -e "$test_json_probe" ]] || fail "--json test with a failing git mode ran gh or curl" "$test_json_probe"

# golden then test agree for all three modes. The real golden parent may ask gh for the
# description while it regenerates aur/PKGBUILD.0; its dry-run children may not probe.
if ! (
    cd "$lint_json_repo" || exit 1
    PATH="$test_json_stub:$PATH" "$ROOT/bin/aurgen" golden
) >|"$tmp/golden-rt.out" 2>|"$tmp/golden-rt.err" </dev/null; then
    fail "golden failed with stubbed tools" "$tmp/golden-rt.err"
fi
if [[ -e "$test_json_probe" ]]; then
    # shellcheck disable=SC2094 # fail only prints the file before exiting.
    while IFS= read -r probe_line; do
        [[ "$probe_line" == "gh mode=golden repo view "* ]] || fail "a golden dry-run child ran gh or curl" "$test_json_probe"
    done < "$test_json_probe"
    rm -f -- "$test_json_probe"
fi
for mode in local aur git; do
    [[ -f "$lint_json_repo/aur/golden/PKGBUILD.$mode.golden" ]] || fail "golden did not write the $mode golden" "$tmp/golden-rt.err"
done
if ! (
    cd "$lint_json_repo" || exit 1
    PATH="$test_json_stub:$PATH" "$ROOT/bin/aurgen" --json test
) >|"$tmp/golden-rt-test.out" 2>|"$tmp/golden-rt-test.err" </dev/null; then
    fail "--json test after golden failed" "$tmp/golden-rt-test.err"
fi
[[ ! -e "$test_json_probe" ]] || fail "--json test after golden ran gh or curl" "$test_json_probe"
for mode in local aur git; do
    grep -Fq "$mode PKGBUILD matches golden file." "$tmp/golden-rt-test.err" || fail "--json test after golden: $mode does not match its golden" "$tmp/golden-rt-test.err"
    diffs=("$test_reports"/run.*/"diff-$mode.log")
    [[ -f "${diffs[0]}" && ! -e "$test_reports/diff-$mode.log" ]] || fail "missing private diff report for $mode"
done
python3 - "$tmp/golden-rt-test.out" <<'PY' || fail "--json test after golden output invalid" "$tmp/golden-rt-test.out"
import json, sys
raw = open(sys.argv[1]).read()
assert len(raw.splitlines()) == 1, raw
data = json.loads(raw)
assert data == {
    "ok": True,
    "errors": 0,
    "namcap_available": True,
    "modes": [
        {"mode": "local", "ok": True, "golden_status": "matched"},
        {"mode": "aur", "ok": True, "golden_status": "matched"},
        {"mode": "git", "ok": True, "golden_status": "matched"},
    ],
}, data
PY
# With the goldens present, a git child that fails before the diff reports mismatched.
if (
    cd "$lint_json_repo" || exit 1
    FAIL_GIT_MODE=1 PATH="$test_json_stub:$PATH" "$ROOT/bin/aurgen" --json test
) >|"$tmp/golden-rt-fail.out" 2>|"$tmp/golden-rt-fail.err" </dev/null; then
    fail "--json test after golden unexpectedly succeeded when git mode failed" "$tmp/golden-rt-fail.out"
fi
python3 - "$tmp/golden-rt-fail.out" <<'PY' || fail "--json test after golden with a failing git mode output invalid" "$tmp/golden-rt-fail.out"
import json, sys
raw = open(sys.argv[1]).read()
assert len(raw.splitlines()) == 1, raw
data = json.loads(raw)
assert data == {
    "ok": False,
    "errors": 1,
    "namcap_available": True,
    "modes": [
        {"mode": "local", "ok": True, "golden_status": "matched"},
        {"mode": "aur", "ok": True, "golden_status": "matched"},
        {"mode": "git", "ok": False, "golden_status": "mismatched"},
    ],
}, data
PY
grep -Fq "Golden PKGBUILD git: mismatched" "$tmp/golden-rt-fail.err" || fail "--json test did not report the git golden status on stderr" "$tmp/golden-rt-fail.err"
grep -Fq "namcap: ran" "$tmp/golden-rt-fail.err" || fail "--json test did not report that namcap ran" "$tmp/golden-rt-fail.err"
[[ ! -e "$test_json_probe" ]] || fail "--json test after golden with a failing git mode ran gh or curl" "$test_json_probe"

# The offline marker is refused on a real packaging run, before any write or probe.
for mode in local aur git; do
    if (
        cd "$lint_json_repo" || exit 1
        _AURGEN_OFFLINE_DRY_RUN=1 PATH="$test_json_stub:$PATH" "$ROOT/bin/aurgen" "$mode"
    ) >|"$tmp/offline-real.out" 2>|"$tmp/offline-real.err" </dev/null; then
        fail "_AURGEN_OFFLINE_DRY_RUN=1 aurgen $mode without --dry-run succeeded" "$tmp/offline-real.err"
    fi
    grep -Fq "_AURGEN_OFFLINE_DRY_RUN=1 is only valid with --dry-run" "$tmp/offline-real.err" || fail "the $mode refusal does not name the marker" "$tmp/offline-real.err"
    [[ ! -e "$lint_json_repo/aur/PKGBUILD" ]] || fail "aurgen $mode with the offline marker wrote aur/PKGBUILD"
    [[ ! -e "$test_json_probe" ]] || fail "aurgen $mode with the offline marker ran gh or curl" "$test_json_probe"
done

# With no AUR clone, an aur/PKGBUILD left by a real local run (same pkgver, pkgrel 1, local
# tarball source) must not make test's aur child bump pkgrel while golden's child does not.
published_repo="$tmp/published-repo"
published_stub="$tmp/published-bin"
cp -a -- "$lint_json_repo" "$published_repo" || exit 1
mkdir -p -- "$published_stub" "$tmp/published-data" || exit 1
# The real local run builds, lists and installs one package; only the package file is real.
cat >| "$published_stub/makepkg" <<'EOF'
#!/bin/bash
case " $* " in
    *" --printsrcinfo "*)
        # shellcheck source=/dev/null
        source ./PKGBUILD || exit 1
        printf 'pkgbase = %s\n\tpkgver = %s\n\tpkgrel = %s\n\npkgname = %s\n' "$pkgname" "$pkgver" "$pkgrel" "$pkgname"
        ;;
    *" --packagelist "*) printf '%s\n' "$PUBLISHED_PKG" ;;
    *" -sf "*) : >| "$PUBLISHED_PKG" ;;
esac
exit 0
EOF
chmod +x "$published_stub/makepkg" || exit 1
# published_aurgen NAME ARGS...: run aurgen in the fixture with an empty AUR clone directory.
published_aurgen() {
    local name="$1"
    shift
    (
        cd "$published_repo" || exit 1
        XDG_DATA_HOME="$tmp/published-data" PUBLISHED_PKG="$tmp/published-demo.pkg.tar.zst" \
            PATH="$published_stub:$test_json_stub:$PATH" "$ROOT/bin/aurgen" "$@"
    ) >|"$tmp/published-$name.out" 2>|"$tmp/published-$name.err" </dev/null
}
published_aurgen local local || fail "local failed with stubbed tools" "$tmp/published-local.err"
rm -f -- "$test_json_probe"
[[ -z "$(ls -A -- "$tmp/published-data")" ]] || fail "the published-PKGBUILD fixture has AUR clone data"
grep -Fxq 'pkgrel=1' "$published_repo/aur/PKGBUILD" || fail "local did not publish pkgrel=1" "$published_repo/aur/PKGBUILD"
grep -Eq '^source=.*demo-[^/]*\.tar\.gz' "$published_repo/aur/PKGBUILD" || fail "local did not publish a local tarball source" "$published_repo/aur/PKGBUILD"
[[ -s "$published_repo/aur/.SRCINFO" ]] || fail "local did not publish .SRCINFO" "$tmp/published-local.err"
published_sums=$(cd "$published_repo/aur" && sha256sum PKGBUILD .SRCINFO) || exit 1
published_aurgen golden golden || fail "golden failed beside a published aur/PKGBUILD" "$tmp/published-golden.err"
rm -f -- "$test_json_probe"
grep -Fxq 'pkgrel=1' "$published_repo/aur/golden/PKGBUILD.aur.golden" || fail "the aur golden does not hold pkgrel=1" "$published_repo/aur/golden/PKGBUILD.aur.golden"
published_aurgen test --json test || fail "test after golden failed beside a published aur/PKGBUILD" "$tmp/published-test.err"
[[ ! -e "$test_json_probe" ]] || fail "test beside a published aur/PKGBUILD ran gh or curl" "$test_json_probe"
python3 - "$tmp/published-test.out" <<'PY' || fail "test beside a published aur/PKGBUILD: not every golden matched" "$tmp/published-test.out"
import json, sys
data = json.loads(open(sys.argv[1]).read())
assert data["ok"] is True, data
assert [(m["mode"], m["golden_status"]) for m in data["modes"]] == [
    ("local", "matched"), ("aur", "matched"), ("git", "matched")], data
PY
[[ "$(cd "$published_repo/aur" && sha256sum PKGBUILD .SRCINFO)" == "$published_sums" ]] || fail "golden or test changed the published aur/PKGBUILD or .SRCINFO"
# A real template difference still fails the gate.
sed -i 's/^pkgdesc=.*/pkgdesc="edited description"/' "$published_repo/aur/golden/PKGBUILD.aur.golden" || exit 1
grep -Fxq 'pkgdesc="edited description"' "$published_repo/aur/golden/PKGBUILD.aur.golden" || fail "could not edit the aur golden pkgdesc"
if published_aurgen edited --json test; then
    fail "test passed after the aur golden pkgdesc was edited" "$tmp/published-edited.out"
fi
grep -Fq "aur PKGBUILD does not match golden file" "$tmp/published-edited.err" || fail "test did not report the edited aur golden" "$tmp/published-edited.err"
[[ "$(cd "$published_repo/aur" && sha256sum PKGBUILD .SRCINFO)" == "$published_sums" ]] || fail "a failing test changed the published aur/PKGBUILD or .SRCINFO"

(
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    [[ "$(_aurgen_json_escape $'a\nb"c\\d\te')" == 'a\nb\"c\\d\te' ]] || exit 1
    [[ "$(_aurgen_json_nullable_string "")" == "null" ]] || exit 1
    [[ "$(_aurgen_json_nullable_string)" == "null" ]] || exit 1
    [[ "$(_aurgen_json_nullable_string "ok")" == '"ok"' ]] || exit 1
) || fail "_aurgen_json_escape or _aurgen_json_nullable_string failed in helpers.sh"

# DRY_RUN and NO_WAIT must be 0 or 1: DRY_RUN=true used to run for real.
for bad in DRY_RUN=true NO_WAIT=yes; do
    if env "$bad" "$ROOT/bin/aurgen" --usage >|"$tmp/badbool.out" 2>|"$tmp/badbool.err"; then
        fail "$bad was unexpectedly accepted"
    fi
    grep -F -q -- "Invalid ${bad%%=*}: ${bad#*=}" "$tmp/badbool.err" || fail "missing Invalid ${bad%%=*} error" "$tmp/badbool.err"
done
DRY_RUN=1 "$ROOT/bin/aurgen" --usage >/dev/null 2>&1 || fail "DRY_RUN=1 was refused"

# A tracked file name with a newline is refused before any packaging mode runs.
nlrepo="$tmp/newline-repo"
mkdir -p "$nlrepo/tool"$'\n'".."
printf '#!/bin/sh\necho hi\n' > "$nlrepo/run.sh"
printf 'x\n' > "$nlrepo/tool"$'\n'"../secret.sh"
git -C "$nlrepo" init -q
git -C "$nlrepo" add -A
git -C "$nlrepo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
git -C "$nlrepo" remote add origin "https://github.com/example/nl.git"
if (cd "$nlrepo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --dry-run git) >"$tmp/nl.out" 2>"$tmp/nl.err"; then
    fail "a repository with a newline in a tracked name was packaged" "$tmp/nl.err"
fi
grep -Fq 'contains a newline' "$tmp/nl.err" || fail "missing newline refusal" "$tmp/nl.err"
[[ ! -e "$nlrepo/aur/dry-run/PKGBUILD" ]] || fail "the newline refusal still wrote a PKGBUILD"

# A config value rejected during PKGBUILD.0 generation ends with its own error, not a FATAL trace.
epoch_repo="$tmp/epoch-repo"
mkdir -p "$epoch_repo/aur"
printf '#!/bin/sh\necho hi\n' > "$epoch_repo/tool"
printf 'package:\n  name: demo\n  epoch: 0\n' > "$epoch_repo/aur/aurgen.install.yaml"
git -C "$epoch_repo" init -q
git -C "$epoch_repo" add -A
git -C "$epoch_repo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
git -C "$epoch_repo" remote add origin "https://github.com/example/epoch.git"
if (cd "$epoch_repo" && PATH="$stub:$PATH" DEBUG_LEVEL=0 "$ROOT/bin/aurgen" -n --dry-run local) >"$tmp/epoch.out" 2>"$tmp/epoch.err"; then
    fail "package.epoch: 0 was accepted" "$tmp/epoch.err"
fi
grep -Fq "Invalid package.epoch '0'" "$tmp/epoch.err" || fail "missing epoch error" "$tmp/epoch.err"
if grep -Fq '[FATAL]' "$tmp/epoch.out" "$tmp/epoch.err"; then
    fail "a config error ended with a FATAL trace" "$tmp/epoch.err"
fi

# --non-interactive and AURGEN_NON_INTERACTIVE preflight checks
if AURGEN_NON_INTERACTIVE=maybe "$ROOT/bin/aurgen" --usage >|"$tmp/nonint-bad.out" 2>|"$tmp/nonint-bad.err"; then
    fail "invalid AURGEN_NON_INTERACTIVE=maybe was unexpectedly accepted"
fi
grep -F -q -- "Invalid AURGEN_NON_INTERACTIVE: maybe" "$tmp/nonint-bad.err" || fail "missing Invalid AURGEN_NON_INTERACTIVE error" "$tmp/nonint-bad.err"

nonint_repo="$tmp/nonint-repo"
mkdir -p "$nonint_repo"
git -C "$nonint_repo" init -q
git -C "$nonint_repo" remote add origin "https://github.com/example/demo.git"
if (
    cd "$nonint_repo" || exit 1
    export AURGEN_NON_INTERACTIVE=0 EDITOR=true
    "$ROOT/bin/aurgen" --non-interactive config edit
) >|"$tmp/nonint-edit1.out" 2>|"$tmp/nonint-edit1.err"; then
    fail "--non-interactive config edit unexpectedly succeeded"
fi
grep -F -q -- "non-interactive" "$tmp/nonint-edit1.err" || fail "--non-interactive config edit lacked non-interactive error" "$tmp/nonint-edit1.err"
[[ ! -e "$nonint_repo/aur/aurgen.install.yaml" ]] || fail "--non-interactive config edit created aur/aurgen.install.yaml before failing"

mkdir -p "$nonint_repo/aur"
printf 'package:\n  name: demo\n  source: release\n' >| "$nonint_repo/aur/aurgen.install.yaml"
before_nonint_cfg="$(cat "$nonint_repo/aur/aurgen.install.yaml")"
if (
    cd "$nonint_repo" || exit 1
    export AURGEN_NON_INTERACTIVE=1 EDITOR=true
    "$ROOT/bin/aurgen" config edit
) >|"$tmp/nonint-edit2.out" 2>|"$tmp/nonint-edit2.err"; then
    fail "AURGEN_NON_INTERACTIVE=1 config edit unexpectedly succeeded"
fi
[[ "$(cat "$nonint_repo/aur/aurgen.install.yaml")" == "$before_nonint_cfg" ]] || fail "AURGEN_NON_INTERACTIVE=1 config edit modified existing config"

expect_refused_in_scratch diff-json "--diff cannot be combined with --json" --diff --json aur-status

# --nocheck and AURGEN_MAKEPKG_FLAGS preflight checks
grep -F -q -- "--nocheck" <<< "$usage_out" || fail "--usage missing --nocheck" "$usage_out"
grep -F -q -- "--nocheck" <<< "$help_out" || fail "--help missing --nocheck" "$help_out"

for bad_nocheck_mode in lint aur git aur-status; do
    nocheck_repo="$tmp/nocheck-$bad_nocheck_mode"
    mkdir -p "$nocheck_repo"
    git -C "$nocheck_repo" init -q -b main
    git -C "$nocheck_repo" remote add origin "https://github.com/example/nocheck-demo.git"
    if (cd "$nocheck_repo" && "$ROOT/bin/aurgen" --nocheck "$bad_nocheck_mode") >|"$tmp/nc-$bad_nocheck_mode.out" 2>|"$tmp/nc-$bad_nocheck_mode.err"; then
        fail "--nocheck unexpectedly accepted with $bad_nocheck_mode"
    fi
    grep -F -q -- "--nocheck is only valid with local, or aur/git with --build-only" "$tmp/nc-$bad_nocheck_mode.err" || fail "--nocheck mode refusal missing for $bad_nocheck_mode" "$tmp/nc-$bad_nocheck_mode.err"
    [[ ! -e "$nocheck_repo/aur" ]] || fail "--nocheck preflight refusal created aur/ for $bad_nocheck_mode"
done

nc_ok_repo="$tmp/nocheck-ok"
mkdir -p "$nc_ok_repo/bin"
printf '#!/bin/sh\necho ok\n' > "$nc_ok_repo/bin/nc-demo"
git -C "$nc_ok_repo" init -q -b main
git -C "$nc_ok_repo" config user.email "t@example.com"
git -C "$nc_ok_repo" config user.name "t"
git -C "$nc_ok_repo" config commit.gpgsign false
git -C "$nc_ok_repo" add bin/nc-demo
git -C "$nc_ok_repo" commit -q -m init
git -C "$nc_ok_repo" remote add origin "https://github.com/example/nocheck-ok.git"
if ! (cd "$nc_ok_repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --nocheck --dry-run local) >|"$tmp/nc-local.out" 2>|"$tmp/nc-local.err"; then
    fail "--nocheck --dry-run local failed" "$tmp/nc-local.err"
fi
if ! (cd "$nc_ok_repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --build-only --nocheck --dry-run git) >|"$tmp/nc-git.out" 2>|"$tmp/nc-git.err"; then
    fail "--build-only --nocheck --dry-run git failed" "$tmp/nc-git.err"
fi

nc_badflag_repo="$tmp/nocheck-badflag"
mkdir -p "$nc_badflag_repo"
git -C "$nc_badflag_repo" init -q -b main
git -C "$nc_badflag_repo" remote add origin "https://github.com/example/nocheck-badflag.git"
if (cd "$nc_badflag_repo" && AURGEN_MAKEPKG_FLAGS="--foo=bar" "$ROOT/bin/aurgen" -n --dry-run local) >|"$tmp/nc-badflag.out" 2>|"$tmp/nc-badflag.err"; then
    fail "malformed AURGEN_MAKEPKG_FLAGS unexpectedly passed CLI preflight"
fi
grep -F -q "Invalid AURGEN_MAKEPKG_FLAGS" "$tmp/nc-badflag.err" || fail "CLI preflight malformed AURGEN_MAKEPKG_FLAGS message missing" "$tmp/nc-badflag.err"
[[ ! -e "$nc_badflag_repo/aur" ]] || fail "malformed AURGEN_MAKEPKG_FLAGS preflight created aur/"

# Inherited AURGEN_NOCHECK=1 without --nocheck must neither trip non-build lint nor inject --nocheck into makepkg.
nc_env_bin="$tmp/nc-env-bin"
mkdir -p "$nc_env_bin"
cat > "$nc_env_bin/makepkg" <<'EOF'
#!/bin/bash
if [[ "$*" == *"--packagelist"* ]]; then
    pkg="$PWD/nocheck-ok-1.0.0-1-any.pkg.tar.zst"
    : > "$pkg"
    printf '%s\n' "$pkg"
    exit 0
fi
printf '%s\n' "$*" >> "$NC_ENV_LOG"
exit 0
EOF
printf '#!/bin/bash\nexit 0\n' > "$nc_env_bin/namcap"
chmod +x "$nc_env_bin/makepkg" "$nc_env_bin/namcap"
: > "$tmp/nc-env-makepkg.log"
if ! (cd "$nc_ok_repo" && env AURGEN_NOCHECK=1 "$ROOT/bin/aurgen" lint) >|"$tmp/nc-env-lint.out" 2>|"$tmp/nc-env-lint.err"; then
    fail "inherited AURGEN_NOCHECK=1 unexpectedly broke lint" "$tmp/nc-env-lint.err"
fi
if ! (cd "$nc_ok_repo" && env AURGEN_NOCHECK=1 NC_ENV_LOG="$tmp/nc-env-makepkg.log" PATH="$nc_env_bin:$stub:$PATH" "$ROOT/bin/aurgen" -n --build-only local) >|"$tmp/nc-env-local.out" 2>|"$tmp/nc-env-local.err"; then
    fail "AURGEN_NOCHECK=1 local --build-only failed" "$tmp/nc-env-local.err"
fi
[[ -s "$tmp/nc-env-makepkg.log" ]] || fail "AURGEN_NOCHECK=1 local --build-only did not invoke makepkg" "$tmp/nc-env-local.err"
if grep -Fq -- '--nocheck' "$tmp/nc-env-makepkg.log"; then
    fail "inherited AURGEN_NOCHECK=1 leaked --nocheck without CLI --nocheck" "$tmp/nc-env-makepkg.log"
fi

# --rollback is only valid with aur-deploy, fails before aurgen_init creates aur/, and env leakage is ignored.
for bad_rollback_mode in local aur git aur-init aur-push aur-pull aur-status clean lint config; do
    rb_bad_repo="$tmp/rollback-$bad_rollback_mode"
    mkdir -p "$rb_bad_repo"
    git -C "$rb_bad_repo" init -q -b main
    git -C "$rb_bad_repo" remote add origin "https://github.com/example/rb-demo.git"
    if (cd "$rb_bad_repo" && "$ROOT/bin/aurgen" --rollback "$bad_rollback_mode") >|"$tmp/rb-$bad_rollback_mode.out" 2>|"$tmp/rb-$bad_rollback_mode.err"; then
        fail "--rollback unexpectedly accepted with $bad_rollback_mode"
    fi
    grep -Fq -- "--rollback is only valid with aur-deploy" "$tmp/rb-$bad_rollback_mode.err" \
        || fail "--rollback refusal missing for $bad_rollback_mode" "$tmp/rb-$bad_rollback_mode.err"
    [[ ! -e "$rb_bad_repo/aur" ]] || fail "--rollback preflight refusal created aur/ for $bad_rollback_mode"
done

if ! (cd "$nc_ok_repo" && env AURGEN_ROLLBACK=1 "$ROOT/bin/aurgen" lint) >|"$tmp/rb-env-lint.out" 2>|"$tmp/rb-env-lint.err"; then
    fail "inherited AURGEN_ROLLBACK=1 unexpectedly broke lint" "$tmp/rb-env-lint.err"
fi
rb_env_repo="$tmp/rollback-env-deploy"
mkdir -p "$rb_env_repo/aur"
git -C "$rb_env_repo" init -q -b main
git -C "$rb_env_repo" remote add origin "https://github.com/example/rb-env.git"
if (cd "$rb_env_repo" && env AURGEN_ROLLBACK=1 PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n aur-deploy) >|"$tmp/rb-env-deploy.out" 2>|"$tmp/rb-env-deploy.err"; then
    fail "aur-deploy without PKGBUILD unexpectedly succeeded with inherited AURGEN_ROLLBACK=1"
fi
grep -Fq "PKGBUILD not found" "$tmp/rb-env-deploy.err" \
    || fail "inherited AURGEN_ROLLBACK=1 triggered rollback path instead of normal deploy check" "$tmp/rb-env-deploy.err"

# The missing-artifact hints of aur-deploy keep -c, %q-quoted: a bare 'aurgen aur' would
# regenerate from the default config. Without -c they stay bare.
deploy_cfg="$tmp/deploy cfg/aurgen.install.yaml"
mkdir -p -- "${deploy_cfg%/*}" || exit 1
printf 'package:\n  name: rb-env\n' >| "$deploy_cfg"
deploy_next="aurgen -c $(printf '%q' "$deploy_cfg")"
# Usage: deploy_artifact_hint <name> <expected line> [-c config]; aur-deploy must fail with the line on stderr.
deploy_artifact_hint() {
    local name="$1" expected="$2"
    shift 2
    if (cd "$rb_env_repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n "$@" aur-deploy) >|"$tmp/$name.out" 2>|"$tmp/$name.err"; then
        fail "aur-deploy $* unexpectedly succeeded ($name)" "$tmp/$name.out"
    fi
    grep -Fq -- "$expected" "$tmp/$name.err" || fail "aur-deploy $* printed the wrong missing-artifact hint ($name)" "$tmp/$name.err"
}
deploy_artifact_hint deploy-nopkgbuild-bare "[aur-deploy] PKGBUILD not found. Run 'aurgen aur' first to generate it."
deploy_artifact_hint deploy-nopkgbuild-cfg "[aur-deploy] PKGBUILD not found. Run '$deploy_next aur' first to generate it." -c "$deploy_cfg"
# A default config keeps the bare run from importing the lone PKGBUILD.
cp -- "$deploy_cfg" "$rb_env_repo/aur/aurgen.install.yaml" || exit 1
printf 'pkgname=rb-env\n' >| "$rb_env_repo/aur/PKGBUILD"
deploy_artifact_hint deploy-nosrcinfo-bare "[aur-deploy] .SRCINFO not found. Run 'aurgen aur' first to generate it."
deploy_artifact_hint deploy-nosrcinfo-cfg "[aur-deploy] .SRCINFO not found. Run '$deploy_next aur' first to generate it." -c "$deploy_cfg"
rm -f -- "$rb_env_repo/aur/PKGBUILD" "$rb_env_repo/aur/aurgen.install.yaml"

# --overwrite-assets and AURGEN_OVERWRITE_ASSETS preflight checks
grep -F -q -- "--overwrite-assets" <<< "$usage_out" || fail "--usage missing --overwrite-assets" "$usage_out"
grep -F -q -- "--overwrite-assets" <<< "$help_out" || fail "--help missing --overwrite-assets" "$help_out"

for bad_ow_val in yes 2 foo " "; do
    if env AURGEN_OVERWRITE_ASSETS="$bad_ow_val" "$ROOT/bin/aurgen" --usage >|"$tmp/ow-bad.out" 2>|"$tmp/ow-bad.err"; then
        fail "invalid AURGEN_OVERWRITE_ASSETS='$bad_ow_val' was unexpectedly accepted"
    fi
    grep -F -q -- "Invalid AURGEN_OVERWRITE_ASSETS: $bad_ow_val (expected 0 or 1)" "$tmp/ow-bad.err" \
        || fail "missing Invalid AURGEN_OVERWRITE_ASSETS error for '$bad_ow_val'" "$tmp/ow-bad.err"
done

for bad_ow_mode in local git aur-init aur-deploy aur-push aur-status doctor clean test lint golden config; do
    ow_bad_repo="$tmp/ow-$bad_ow_mode"
    mkdir -p "$ow_bad_repo"
    git -C "$ow_bad_repo" init -q -b main
    git -C "$ow_bad_repo" remote add origin "https://github.com/example/ow-demo.git"
    if (cd "$ow_bad_repo" && "$ROOT/bin/aurgen" --overwrite-assets "$bad_ow_mode") >|"$tmp/ow-$bad_ow_mode.out" 2>|"$tmp/ow-$bad_ow_mode.err"; then
        fail "--overwrite-assets unexpectedly accepted with $bad_ow_mode"
    fi
    grep -Fq -- "--overwrite-assets is only valid with aur" "$tmp/ow-$bad_ow_mode.err" \
        || fail "--overwrite-assets refusal missing for $bad_ow_mode" "$tmp/ow-$bad_ow_mode.err"
    [[ ! -e "$ow_bad_repo/aur" ]] || fail "--overwrite-assets preflight refusal created aur/ for $bad_ow_mode"
done

if ! (cd "$nc_ok_repo" && env AURGEN_OVERWRITE_ASSETS=1 "$ROOT/bin/aurgen" lint) >|"$tmp/ow-env-lint.out" 2>|"$tmp/ow-env-lint.err"; then
    fail "inherited AURGEN_OVERWRITE_ASSETS=1 unexpectedly broke lint" "$tmp/ow-env-lint.err"
fi
if ! (cd "$nc_ok_repo" && env AURGEN_OVERWRITE_ASSETS=1 PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --dry-run local) >|"$tmp/ow-env-local.out" 2>|"$tmp/ow-env-local.err"; then
    fail "inherited AURGEN_OVERWRITE_ASSETS=1 unexpectedly broke local" "$tmp/ow-env-local.err"
fi
if ! (cd "$nc_ok_repo" && env AURGEN_OVERWRITE_ASSETS=0 PATH="$stub:$PATH" GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN "$ROOT/bin/aurgen" -n --overwrite-assets --dry-run aur) >|"$tmp/ow-cli-aur.out" 2>|"$tmp/ow-cli-aur.err"; then
    fail "--overwrite-assets --dry-run aur failed" "$tmp/ow-cli-aur.err"
fi

# aur-push never reads PKGBUILD.0, so a run in an unconfigured repository writes no aur/ files.
nogen_repo="$tmp/nogen-repo"
mkdir -p "$nogen_repo/bin"
printf '#!/bin/bash\necho ok\n' > "$nogen_repo/bin/tool"
git -C "$nogen_repo" init -q -b main
git -C "$nogen_repo" remote add origin https://github.com/example/nogen.git
if (cd "$nogen_repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n aur-push) >|"$tmp/nogen.out" 2>|"$tmp/nogen.err"; then
    fail "aur-push without an AUR clone unexpectedly succeeded" "$tmp/nogen.err"
fi
grep -F -q 'AUR clone does not exist' "$tmp/nogen.err" || fail "aur-push did not report the missing clone" "$tmp/nogen.err"
[[ ! -e "$nogen_repo/aur/PKGBUILD.0" && ! -e "$nogen_repo/.gitattributes" ]] || fail "aur-push generated PKGBUILD.0 or .gitattributes" "$tmp/nogen.err"

# config's writing actions have no dry run; detect still previews.
cfg_dry_repo="$tmp/cfg-dry-repo"
mkdir -p "$cfg_dry_repo/bin"
printf '#!/bin/bash\necho ok\n' > "$cfg_dry_repo/bin/tool"
git -C "$cfg_dry_repo" init -q -b main
git -C "$cfg_dry_repo" remote add origin https://github.com/example/cfg-dry.git
if (cd "$cfg_dry_repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --dry-run config init) >|"$tmp/cfg-dry.out" 2>|"$tmp/cfg-dry.err"; then
    fail "--dry-run config init was accepted" "$tmp/cfg-dry.err"
fi
grep -F -q 'config init has no dry run' "$tmp/cfg-dry.err" || fail "--dry-run config init did not explain the refusal" "$tmp/cfg-dry.err"
[[ ! -e "$cfg_dry_repo/aur/aurgen.install.yaml" ]] || fail "--dry-run config init wrote a config" "$cfg_dry_repo/aur/aurgen.install.yaml"
if ! (cd "$cfg_dry_repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --dry-run config detect) >|"$tmp/cfg-dry-detect.out" 2>|"$tmp/cfg-dry-detect.err"; then
    fail "--dry-run config detect was refused" "$tmp/cfg-dry-detect.err"
fi
[[ ! -e "$cfg_dry_repo/aur/aurgen.install.yaml" ]] || fail "--dry-run config detect wrote a config" "$cfg_dry_repo/aur/aurgen.install.yaml"

