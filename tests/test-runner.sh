#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -euo pipefail

tests_dir="$(dirname "$(realpath "$0")")"
root="$(dirname "$tests_dir")"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

mkdir "$tmp"/{bin,empty,passing,failing}
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/gpgconf"
chmod +x "$tmp/bin/gpgconf"
caller_path="$PATH"
export PATH="$tmp/bin:$PATH" TMPDIR="$tmp"

# Stand in for a caller whose environment, global and system Git config all name trace files,
# half of them missing. The end of this file checks that none of them changed.
caller_git="$tmp/caller-git"
mkdir "$caller_git"
for trace in trace trace2 global; do printf 'caller %s\n' "$trace" > "$caller_git/$trace"; done
printf '[trace2]\n\teventTarget = %s/global\n' "$caller_git" > "$caller_git/global.gitconfig"
printf '[trace2]\n\tperfTarget = %s/system\n' "$caller_git" > "$caller_git/system.gitconfig"
cp -R -- "$caller_git" "$caller_git.expected"
unset GIT_CONFIG_NOSYSTEM
export GIT_CONFIG_GLOBAL="$caller_git/global.gitconfig" GIT_CONFIG_SYSTEM="$caller_git/system.gitconfig"
export GIT_TRACE="$caller_git/trace" GIT_TRACE_SETUP="$caller_git/setup" \
    GIT_TRACE_PERFORMANCE="$caller_git/performance" GIT_TRACE2="$caller_git/trace2"

# Git commands run here must not follow the caller's trace variables or system config. Each
# one also names its own global config.
unset -v "${!GIT_TRACE@}"
export GIT_CONFIG_NOSYSTEM=1

printf 'exit 0\n' > "$tmp/passing/test-pass.sh"
cp -- "$tmp/passing/test-pass.sh" "$tmp/failing/"
printf 'exit 1\n' > "$tmp/failing/test-fail.sh"

check_suite() {
    local suite="$1" expected_result="$2" summary="$3"
    local output result=success
    cp -- "$tests_dir/run.sh" "$tests_dir/fixture-env.sh" "$tmp/$suite/"
    output="$(bash "$tmp/$suite/run.sh")" || result=failure
    if [[ "$result" != "$expected_result" ]] || ! grep -Fxq -- "$summary" <<< "$output"; then
        printf 'Expected %s suite to return %s and report "%s". Got %s.\n%s\n' \
            "$suite" "$expected_result" "$summary" "$result" "$output" >&2
        exit 1
    fi
}

check_suite empty failure '0 test file(s), 0 failed'
check_suite passing success '1 test file(s), 0 failed'
check_suite failing failure '2 test file(s), 1 failed'

# A test file run alone must not see the aurgen settings a caller exported: fixture-env.sh
# clears each one it lists, and the list names the settings a real CLI run would follow.
fixture_list="$(bash -c 'source "$1" >/dev/null && printf "%s\n" "${fixture_aurgen_vars[@]}"' _ "$tests_dir/fixture-env.sh")"
mapfile -t fixture_vars <<< "$fixture_list"
# Every variable doc/USAGE.md documents is one, read from the backquoted names that open each
# bullet of its Environment Variables list. tests/run.sh sets the two log paths itself.
mapfile -t documented_vars < <(awk '
/^### Environment Variables[[:space:]]*$/ { in_list = 1; next }
in_list && /^#/ { exit }
in_list && /^- `/ {
    line = substr($0, 3)
    while (match(line, /^`[A-Za-z_][A-Za-z0-9_]*`/)) {
        print substr(line, 2, RLENGTH - 2)
        line = substr(line, RLENGTH + 1)
        if (!sub(/^ and /, "", line)) break
    }
}' "$root/doc/USAGE.md")
documented_list="$(printf '%s\n' "${documented_vars[@]}")"
for name in AURGEN_LOG AURGEN_ERROR_LOG AURGEN_COMMIT_MESSAGE GPG_KEY_ID; do
    if ! grep -Fxq -- "$name" <<< "$documented_list"; then
        printf 'Could not read %s from the Environment Variables list of doc/USAGE.md.\n' "$name" >&2
        exit 1
    fi
done
for name in RELEASE AURGEN_LIB_DIR DRY_RUN AURGEN_CONFIG_FILE GH_USER GPG_KEY_ID AURGEN_OVERWRITE_ASSETS \
    TEST_LOG_FILE TEST_ERRORS "${documented_vars[@]}"; do
    [[ "$name" == AURGEN_LOG || "$name" == AURGEN_ERROR_LOG ]] && continue
    if ! grep -Fxq -- "$name" <<< "$fixture_list"; then
        printf 'fixture-env.sh does not clear %s.\n' "$name" >&2
        exit 1
    fi
done
# A second source in a subshell keeps what the test exported since the first; a child
# process clears again, even when the parent exported the guard, and then a subshell of
# that child keeps what the child exported since.
scrub_check="$(cat <<'EOF'
fixture_env="$1"
shift
for name; do export "$name=caller value"; done
export DRY_RUN=1 AURGEN_OVERWRITE_ASSETS=bogus
source "$fixture_env" || exit 1
for name; do [[ ! -v $name ]] || echo "kept the caller's $name"; done
export PKGNAME=kept-by-test DRY_RUN=1
(
    source "$fixture_env" || exit 1
    [[ "${PKGNAME-}" == kept-by-test && "${DRY_RUN-}" == 1 ]] || echo "a second source cleared what the test set"
)
export fixture_env_cleared
bash -c '
    source "$1" || exit 1
    [[ ! -v DRY_RUN && ! -v PKGNAME ]] || echo "a child process kept its parent test'"'"'s settings"
    export PKGNAME=kept-by-child
    (
        source "$1" || exit 1
        [[ "${PKGNAME-}" == kept-by-child ]] || echo "a second source in a child process cleared what it set"
    )
' _ "$fixture_env"
EOF
)"
if ! output="$(bash -c "$scrub_check" _ "$tests_dir/fixture-env.sh" "${fixture_vars[@]}" 2>&1)" || [[ -n "$output" ]]; then
    printf 'fixture-env.sh did not clear the caller'"'"'s aurgen settings once.\n%s\n' "$output" >&2
    exit 1
fi

# The JSON checks are Python assert statements, which an inherited PYTHONOPTIMIZE strips. After
# sourcing fixture-env.sh a false assertion and a wrong control-byte round trip must still fail;
# the same false assertion passes without it, so the probe does see the caller's setting.
assert_probe="$(cat <<'EOF'
source "$1" || exit 1
python3 -c 'assert False' && echo "a false assertion passed"
printf '"\\u0001"' | python3 -c 'import json, sys; assert json.load(sys.stdin) == sys.argv[1]' $'\x02' \
    && echo "a wrong control-byte round trip passed"
exit 0
EOF
)"
for level in 1 2; do
    if ! PYTHONOPTIMIZE="$level" python3 -c 'assert False'; then
        printf 'PYTHONOPTIMIZE=%s did not strip assertions, so the probe proves nothing.\n' "$level" >&2
        exit 1
    fi
    if ! output="$(PYTHONOPTIMIZE="$level" bash -c "$assert_probe" _ "$tests_dir/fixture-env.sh" 2>&1)" \
        || [[ "$output" == *passed* || "$(grep -c '^AssertionError' <<< "$output")" != 2 ]]; then
        printf 'Python assertions are not active under PYTHONOPTIMIZE=%s.\n%s\n' "$level" "$output" >&2
        exit 1
    fi
done

# run.sh clears the same names, read from fixture-env.sh: export every name its unset commands
# or that list name, and only the listed names and the caller's agent sockets may be gone in
# a child test file.
agent_vars=(SSH_AUTH_SOCK SSH_AGENT_PID GPG_TTY GPG_AGENT_INFO)
mapfile -t run_sh_unset < <(awk '
{ if (sub(/\\$/, "")) { buf = buf $0 " "; next }; line = buf $0; buf = "" }
line ~ /^[[:space:]]*unset[[:space:]]/ {
    n = split(line, word, /[[:space:]]+/)
    for (i = 1; i <= n; i++) {
        if (word[i] ~ /^(#|;|&&|\|\|)/) break
        if (word[i] ~ /^[A-Za-z_][A-Za-z0-9_]*$/ && word[i] != "unset") print word[i]
    }
}' "$tests_dir/run.sh")
mkdir "$tmp/scrub"
cp -- "$tests_dir/run.sh" "$tests_dir/fixture-env.sh" "$tmp/scrub/"
printf 'compgen -e > "$SCRUB_PROBE_OUT"\n' > "$tmp/scrub/test-probe.sh"
mapfile -t candidates < <(printf '%s\n' "${fixture_vars[@]}" "${agent_vars[@]}" "${run_sh_unset[@]}" | sort -u)
removed="$(
    for name in "${candidates[@]}"; do export "$name=caller value"; done
    SCRUB_PROBE_OUT="$tmp/scrub/env" bash "$tmp/scrub/run.sh" </dev/null >"$tmp/scrub/out" 2>&1 \
        || { cat "$tmp/scrub/out" >&2; exit 1; }
    for name in "${candidates[@]}"; do grep -Fxq -- "$name" "$tmp/scrub/env" || echo "$name"; done
)"
expected="$(printf '%s\n' "${fixture_vars[@]}" "${agent_vars[@]}" | sort -u)"
if [[ "$removed" != "$expected" ]]; then
    printf 'run.sh and fixture-env.sh clear different aurgen settings.\n%s\n' \
        "$(diff <(printf '%s\n' "$expected") <(printf '%s\n' "$removed"))" >&2
    exit 1
fi

# These files, run alone, must not touch the logs a caller exported: bin/aurgen creates and
# appends to AURGEN_LOG and AURGEN_ERROR_LOG, and namcap_report to TEST_LOG_FILE. A missing
# log must stay absent and an existing one must keep its bytes.
mkdir -p "$tmp/caller-logs" "$tmp"/caller-home/{config,data,state,cache}
for test_file in test-aur-package-name.sh test-aur-repo-dir.sh test-aur-push-tag.sh test-aur-validate.sh \
    test-release-assets.sh test-source-kind.sh test-pkgbuild0-stamp.sh test-gen-pkgbuild.sh test-aur-gitignore.sh; do
    for log_state in missing existing; do
        caller_logs="$tmp/caller-logs/${test_file%.sh}-$log_state"
        mkdir "$caller_logs"
        if [[ "$log_state" == existing ]]; then
            for name in out err namcap; do printf 'caller %s\n' "$name" > "$caller_logs/$name.log"; done
        fi
        cp -R -- "$caller_logs" "$caller_logs.expected"
        if ! output="$(HOME="$tmp/caller-home" XDG_CONFIG_HOME="$tmp/caller-home/config" \
            XDG_DATA_HOME="$tmp/caller-home/data" XDG_STATE_HOME="$tmp/caller-home/state" \
            XDG_CACHE_HOME="$tmp/caller-home/cache" PATH="$caller_path" \
            AURGEN_LOG="$caller_logs/out.log" AURGEN_ERROR_LOG="$caller_logs/err.log" \
            TEST_LOG_FILE="$caller_logs/namcap.log" bash "$tests_dir/$test_file" </dev/null 2>&1)"; then
            printf '%s failed with %s caller logs.\n%s\n' "$test_file" "$log_state" "$output" >&2
            exit 1
        fi
        if ! output="$(diff -r -- "$caller_logs.expected" "$caller_logs" 2>&1)"; then
            printf '%s changed the %s logs its caller exported.\n%s\n' "$test_file" "$log_state" "$output" >&2
            exit 1
        fi
    done
done

# Git appends to every trace file its caller names, in GIT_TRACE* variables or the trace2
# settings of the global config. A test file run alone, and run.sh with test files that use Git
# with and without sourcing fixture-env.sh, must leave them alone, while a trace the test file
# sets itself still records its repository. The control proves Git writes each caller trace.
mkdir "$tmp/trace-suite"
cp -- "$tests_dir/run.sh" "$tests_dir/fixture-env.sh" "$tmp/trace-suite/"
cat > "$tmp/trace-suite/test-private-trace.sh" <<'EOF'
set -euo pipefail
source "$(dirname "$(realpath "$0")")/fixture-env.sh"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
physical_tmp="$(realpath -e -- "$tmp")" || { echo "could not resolve the scratch directory $tmp" >&2; exit 1; }
tmp="$physical_tmp"
git init -q "$tmp/repo"
GIT_TRACE_SETUP="$tmp/private.trace" git -C "$tmp/repo" status >/dev/null
grep -Fq -- "$tmp/repo" "$tmp/private.trace"
EOF
cat > "$tmp/trace-suite/test-unsourced.sh" <<'EOF'
[[ -n "${AURGEN_TEST_STATE_ROOT:-}" ]] || exit 1
git init -q "$TMPDIR/unsourced"
EOF
trace_names=(trace setup performance event perf config)
with_caller_traces() {
    local dir="$1"
    shift
    GIT_CONFIG_GLOBAL="$dir.gitconfig" GIT_TRACE="$dir/trace" GIT_TRACE_SETUP="$dir/setup" \
        GIT_TRACE_PERFORMANCE="$dir/performance" GIT_TRACE2_EVENT="$dir/event" GIT_TRACE2_PERF="$dir/perf" "$@"
}
for log_state in missing existing; do
    for entry in control "$tests_dir/test-arch.sh" "$tmp/trace-suite/test-private-trace.sh" "$tmp/trace-suite/run.sh"; do
        name="${entry##*/}"
        caller_traces="$tmp/caller-traces-$name-$log_state"
        mkdir "$caller_traces"
        printf '[trace2]\n\tnormalTarget = %s/config\n' "$caller_traces" > "$caller_traces.gitconfig"
        if [[ "$log_state" == existing ]]; then
            for trace in "${trace_names[@]}"; do printf 'caller %s\n' "$trace" > "$caller_traces/$trace"; done
        fi
        cp -R -- "$caller_traces" "$caller_traces.expected"
        if [[ "$entry" == control ]]; then
            clean_git=(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git)
            GIT_CONFIG_GLOBAL=/dev/null "${clean_git[@]}" init -q "$caller_traces.repo"
            with_caller_traces "$caller_traces" "${clean_git[@]}" -C "$caller_traces.repo" status >/dev/null
            for trace in "${trace_names[@]}"; do
                if [[ ! -s "$caller_traces/$trace" ]] || cmp -s -- "$caller_traces.expected/$trace" "$caller_traces/$trace"; then
                    printf 'Git did not write the %s caller trace "%s", so the probe proves nothing.\n' "$log_state" "$trace" >&2
                    exit 1
                fi
            done
            continue
        fi
        if ! output="$(HOME="$tmp/caller-home" XDG_CONFIG_HOME="$tmp/caller-home/config" \
            XDG_DATA_HOME="$tmp/caller-home/data" XDG_STATE_HOME="$tmp/caller-home/state" \
            XDG_CACHE_HOME="$tmp/caller-home/cache" PATH="$caller_path" \
            with_caller_traces "$caller_traces" bash "$entry" </dev/null 2>&1)"; then
            printf '%s failed with %s caller traces.\n%s\n' "$name" "$log_state" "$output" >&2
            exit 1
        fi
        if ! output="$(diff -r -- "$caller_traces.expected" "$caller_traces" 2>&1)"; then
            printf '%s changed the %s Git traces its caller exported.\n%s\n' "$name" "$log_state" "$output" >&2
            exit 1
        fi
    done
done

# Git's setup trace names physical directories, so the checks that read one must pass however
# the caller spells TMPDIR. test-doctor.sh is cut after its trace checks: the later sections
# do not read a trace. Its copy finds the tree under test through the symlinks.
mkdir -p "$tmp/doctor-trace/tests" "$tmp/spelled"
ln -s -- "$root/bin" "$root/lib" "$tmp/doctor-trace/"
ln -s -- "$tests_dir/fixture-env.sh" "$tmp/doctor-trace/tests/"
ln -s spelled "$tmp/spelled-link"
sed '/^# 3\. /,$d' "$tests_dir/test-doctor.sh" > "$tmp/doctor-trace/tests/test-doctor.sh"
printf 'echo "trace checks done"\n' >> "$tmp/doctor-trace/tests/test-doctor.sh"
if ! grep -Fq -- 'grep -Fq "$unrelated" "$tmp/clone.trace"' "$tmp/doctor-trace/tests/test-doctor.sh" \
    || cmp -s -- <(sed '$d' "$tmp/doctor-trace/tests/test-doctor.sh") "$tests_dir/test-doctor.sh"; then
    printf 'test-doctor.sh was not cut after its trace checks.\n' >&2
    exit 1
fi
for spelling in "$tmp/spelled" "$tmp/spelled-link" "$tmp/spelled/"; do
    for entry in "$tmp/trace-suite/test-private-trace.sh" "$tmp/doctor-trace/tests/test-doctor.sh"; do
        if ! output="$(TMPDIR="$spelling" PATH="$caller_path" bash "$entry" </dev/null 2>&1)" \
            || [[ "$entry" == */test-doctor.sh && "$output" != *"trace checks done" ]]; then
            printf 'The trace checks of %s failed with TMPDIR=%s.\n%s\n' "${entry##*/}" "$spelling" "$output" >&2
            exit 1
        fi
    done
done

# A copy of run.sh without fixture-env.sh beside it cannot clear the caller's settings, so it
# stops before running a test file and names the missing file.
mkdir "$tmp/no-fixture-env"
cp -- "$tests_dir/run.sh" "$tmp/passing/test-pass.sh" "$tmp/no-fixture-env/"
if output="$(bash "$tmp/no-fixture-env/run.sh" </dev/null 2>&1)" \
    || ! grep -Fq -- 'no fixture-env.sh beside run.sh' <<< "$output" || grep -Fq -- 'PASS test-pass.sh' <<< "$output"; then
    printf 'run.sh without fixture-env.sh beside it did not stop naming the file.\n%s\n' "$output" >&2
    exit 1
fi

# The scanners below share this awk prelude. open_heredoc sets doc to the delimiter of the
# here-document a line opens, and dash for <<-, and leaves the line without its comment in code. A << inside a single-quoted, double-quoted or
# $'...' string is text, not a redirection, so the copy it matches masks each < in quoted
# text; a $( ) inside double quotes is code again. The stack of open strings and parentheses
# (n, ctx) lasts across the lines of a file, so a string spanning lines stays text until it
# closes, and in_string tells a line starting with # inside it from a comment. An unquoted
# word-initial # ends the code of a line. Not parsed: a backtick substitution inside double
# quotes, and a case-pattern ) inside $( ), which closes the substitution early.
heredoc_awk="$(cat <<'AWK'
FNR == 1 { n = 0; split("", ctx) }
function in_string() {
    return n && ctx[n] != "("
}
function code_only(s,    out, i, c, t) {
    out = ""
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1); t = n ? ctx[n] : ""
        if (t == "'") {
            if (c == "'") n--
        } else if (c == "\\") {
            c = substr(s, ++i, 1); c = "\\" (c == "<" ? " " : c)
        } else if (t == "\"" || t == "$'") {
            if (c == substr(t, length(t), 1)) n--
            else if (t == "\"" && substr(s, i, 2) == "$(") { ctx[++n] = "("; c = "$("; i++ }
        } else if (c == "#" && (i == 1 || substr(s, i - 1, 1) ~ /[[:space:];&|()]/)) {
            break
        } else if (c == "'" || c == "\"") {
            ctx[++n] = c
        } else if (substr(s, i, 2) == "$'") {
            ctx[++n] = "$'"; c = "$'"; i++
        } else if (c == "(") {
            ctx[++n] = "("
        } else if (c == ")" && t == "(") {
            n--
        }
        if (t != "" && t != "(" && c == "<") c = " "
        out = out c
    }
    return out
}
function open_heredoc(s) {
    s = code_only(s)
    code = s
    if (match(s, /<<-?[[:space:]]*["']?[A-Za-z_][A-Za-z0-9_]*["']?/) && substr(s, RSTART - 1, 1) != "<") {
        doc = substr(s, RSTART, RLENGTH)
        dash = doc ~ /^<<-/
        gsub(/^<<-?[[:space:]]*|["']/, "", doc)
    }
}
AWK
)"

# Each scanner also reads this file, with CMD replaced by its offending command. Every CMD
# but the last is a here-document body: one opened on the line that closes a multi-line
# string, after a string line starting with #, after a comment holding a quote, and inside a
# $( ) that nests a subshell. The last CMD follows a multi-line string that holds <<END and
# a \<, neither of which opens a here-document, so the report names that line.
multiline_template="$(cat <<'EOF'
msg="first
last" && cat <<END
CMD
END
note="first
# second" && cat <<END
CMD
END
true # don't
cat <<END
CMD
END
out="$( (cd "$repo") && cat <<END
CMD
END
)"
cat <<END
CMD
END
msg="first
second <<END"
printf '%s\n' \<<END
CMD
EOF
)"
# The command comes on stdin, so the line that calls this holds no command the scans match.
multiline_fixture() {
    local cmd
    cmd="$(cat)"
    printf '%s\n' "${multiline_template//CMD/"$cmd"}"
}

# Each test file must run alone from a Git hook, whose exported GIT_DIR, GIT_WORK_TREE and
# GIT_INDEX_FILE take precedence over git -C. Print each file whose first git command comes
# before it clears them: by sourcing fixture-env.sh, by the --local-env-vars loop, or by an
# unset of at least those three. Comments and here-document bodies are not commands.
git_before_clearing() {
    awk -f /dev/fd/3 -f /dev/stdin "$@" 3<<<"$heredoc_awk" <<'AWK'
function report() {
    if (git_line && (!clear_line || clear_line > git_line))
        printf "%s:%d: git runs before the inherited Git variables are cleared\n", file, git_line
}
FNR == 1 {
    if (NR > 1) report()
    file = FILENAME; git_line = 0; clear_line = 0; doc = ""; buf = ""
}
doc != "" {
    body = $0
    if (dash) sub(/^\t+/, "", body)
    if (body == doc) doc = ""
    next
}
!in_string() && /^[[:space:]]*#/ { next }
{
    if (buf == "") start = FNR
    if (sub(/\\$/, "")) { buf = buf $0 " "; next }
    line = buf $0; buf = ""
}
!clear_line && (line ~ /(^|[[:space:]])(source|\.)[[:space:]].*fixture-env\.sh/ || line ~ /--local-env-vars/ ||
    (line ~ /(^|[[:space:]])unset[[:space:]]/ && line ~ /GIT_DIR/ && line ~ /GIT_WORK_TREE/ && line ~ /GIT_INDEX_FILE/)) {
    clear_line = start
}
!git_line && line ~ /(^|[;&|(!{]|(^|[[:space:]])(then|do|else|if|while|until|command|exec|time))[[:space:]]*(git|"?\$\{?(real_git|REAL_GIT)\}?"?)[[:space:]]+[-[:alnum:]]/ {
    git_line = start
}
{ open_heredoc(line) }
END { if (NR > 0) report() }
AWK
}

mkdir "$tmp/git-env"
cat > "$tmp/git-env/test-early.sh" <<'EOF'
ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
repo="$(mktemp -d)"
git -C "$repo" init -q
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
EOF
cat > "$tmp/git-env/test-partial.sh" <<'EOF'
unset GIT_DIR GIT_WORK_TREE ALLOW_DIRTY
repo="$(mktemp -d)"
if ! "$real_git" -C "$repo" init -q; then exit 1; fi
EOF
cat > "$tmp/git-env/test-quoted.sh" <<'EOF'
check $'cat <<END\nEND' "say <<END" 'x <<-END' $'don\'t <<END' <<<"$x"
git -C "$repo" init -q
source "$ROOT/tests/fixture-env.sh" || exit 1
EOF
cat > "$tmp/git-env/test-cleared.sh" <<'EOF'
cat > stub <<'STUB'
git -C "$repo" init -q
STUB
out="$(cat <<END
git -C "$repo" init -q
END
)"
python3 - "$repo" "a <b" <<'PY' \
    || exit 1
git -C "$repo" init -q
PY
cat <<-END
	git -C "$repo" init -q
	END
cat << 'END'
git -C "$repo" init -q
END
# git -C "$repo" init -q
echo "--- git stderr ---"
ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
source "$ROOT/tests/fixture-env.sh" || exit 1
git -C "$repo" init -q
EOF
multiline_fixture > "$tmp/git-env/test-multiline.sh" <<'EOF'
git -C "$repo" init -q
EOF
expected="$tmp/git-env/test-early.sh:3: git runs before the inherited Git variables are cleared
$tmp/git-env/test-partial.sh:3: git runs before the inherited Git variables are cleared
$tmp/git-env/test-quoted.sh:2: git runs before the inherited Git variables are cleared
$tmp/git-env/test-multiline.sh:23: git runs before the inherited Git variables are cleared"
actual="$(git_before_clearing "$tmp/git-env/test-early.sh" "$tmp/git-env/test-partial.sh" \
    "$tmp/git-env/test-quoted.sh" "$tmp/git-env/test-cleared.sh" "$tmp/git-env/test-multiline.sh")"
if [[ "$actual" != "$expected" ]]; then
    printf 'The Git-variable check reported the wrong files.\nExpected:\n%s\nGot:\n%s\n' "$expected" "$actual" >&2
    exit 1
fi

offenders="$(git_before_clearing "$tests_dir"/test-*.sh)"
if [[ -n "$offenders" ]]; then
    printf '%s\n' "$offenders" >&2
    exit 1
fi

# bin/aurgen loads the library from AURGEN_LIB_DIR, or from /usr/lib/aurgen under RELEASE=1,
# so a test file run alone with either exported by the caller would test another library.
# Print each file that names "$ROOT/bin/aurgen" before an unset of both variables. Comments
# and here-document bodies are not commands; a per-command RELEASE= prefix after the unset
# stays allowed.
cli_before_clearing() {
    awk -f /dev/fd/3 -f /dev/stdin "$@" 3<<<"$heredoc_awk" <<'AWK'
function report() {
    if (cli_line && (!clear_line || clear_line > cli_line))
        printf "%s:%d: bin/aurgen runs before RELEASE and AURGEN_LIB_DIR are cleared\n", file, cli_line
}
FNR == 1 {
    if (NR > 1) report()
    file = FILENAME; cli_line = 0; clear_line = 0; doc = ""; buf = ""
}
doc != "" {
    body = $0
    if (dash) sub(/^\t+/, "", body)
    if (body == doc) doc = ""
    next
}
!in_string() && /^[[:space:]]*#/ { next }
{
    if (buf == "") start = FNR
    if (sub(/\\$/, "")) { buf = buf $0 " "; next }
    line = buf $0; buf = ""
}
!clear_line && line ~ /(^|[[:space:];&|(])unset[[:space:]]/ &&
    line ~ /[[:space:]]RELEASE([[:space:];]|$)/ && line ~ /[[:space:]]AURGEN_LIB_DIR([[:space:];]|$)/ {
    clear_line = start
}
!cli_line && line ~ /\$\{?ROOT\}?\/bin\/aurgen/ {
    cli_line = start
}
{ open_heredoc(line) }
END { if (NR > 0) report() }
AWK
}

mkdir "$tmp/cli-env"
cat > "$tmp/cli-env/test-late.sh" <<'EOF'
ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
"$ROOT/bin/aurgen" --version
unset RELEASE AURGEN_LIB_DIR
EOF
cat > "$tmp/cli-env/test-partial.sh" <<'EOF'
unset RELEASE AURGEN_LIB_DIR_OLD AURGEN_CONFIG_FILE
out="$(cd "$repo" && PATH="$stub:$PATH" "${ROOT}/bin/aurgen" -n git)"
EOF
cat > "$tmp/cli-env/test-quoted.sh" <<'EOF'
printf '%s\n' 'msg="$(cat <<END' 'text' 'END'
"$ROOT/bin/aurgen" --version
unset RELEASE AURGEN_LIB_DIR
EOF
cat > "$tmp/cli-env/test-cleared.sh" <<'EOF'
out="$(cat <<END
"$ROOT/bin/aurgen" -n git
END
)"
cat > stub <<'STUB'
"$ROOT/bin/aurgen" -n git
STUB
# "$ROOT/bin/aurgen" -n git
unset GIT_CONFIG RELEASE \
    AURGEN_CONFIG_FILE AURGEN_LIB_DIR
RELEASE=0 "$ROOT/bin/aurgen" -n git
EOF
multiline_fixture > "$tmp/cli-env/test-multiline.sh" <<'EOF'
"$ROOT/bin/aurgen" --version
EOF
expected="$tmp/cli-env/test-late.sh:2: bin/aurgen runs before RELEASE and AURGEN_LIB_DIR are cleared
$tmp/cli-env/test-partial.sh:2: bin/aurgen runs before RELEASE and AURGEN_LIB_DIR are cleared
$tmp/cli-env/test-quoted.sh:2: bin/aurgen runs before RELEASE and AURGEN_LIB_DIR are cleared
$tmp/cli-env/test-multiline.sh:23: bin/aurgen runs before RELEASE and AURGEN_LIB_DIR are cleared"
actual="$(cli_before_clearing "$tmp/cli-env/test-late.sh" "$tmp/cli-env/test-partial.sh" \
    "$tmp/cli-env/test-quoted.sh" "$tmp/cli-env/test-cleared.sh" "$tmp/cli-env/test-multiline.sh")"
if [[ "$actual" != "$expected" ]]; then
    printf 'The library-variable check reported the wrong files.\nExpected:\n%s\nGot:\n%s\n' "$expected" "$actual" >&2
    exit 1
fi

offenders="$(cli_before_clearing "$tests_dir"/test-*.sh)"
if [[ -n "$offenders" ]]; then
    printf '%s\n' "$offenders" >&2
    exit 1
fi

# The test files run without set -e, so a line ending in `cd <dir> &&` guards only the
# commands its && chain reaches. A "$ROOT/bin/aurgen" call after the chain ends, before the
# enclosing subshell or group closes, runs in the caller's directory when cd fails and
# rewrites that checkout. Print each such cd line. Comments and here-document bodies are not
# commands; backslash-continued lines count as one.
cli_after_unchained_cd() {
    awk -f /dev/fd/3 -f /dev/stdin "$@" 3<<<"$heredoc_awk" <<'AWK'
FNR == 1 { file = FILENAME; chain = 0; after = 0; doc = ""; buf = "" }
doc != "" {
    body = $0
    if (dash) sub(/^\t+/, "", body)
    if (body == doc) doc = ""
    next
}
!in_string() && /^[[:space:]]*#/ { next }
{
    if (buf == "") start = FNR
    if (sub(/\\$/, "")) { buf = buf $0 " "; next }
    line = buf $0; buf = ""
}
{ open_heredoc(line) }
line ~ /(^|[[:space:];&|(!{])cd[[:space:]][^;&|]*&&[[:space:]]*$/ {
    chain = 1; after = 0; cd_line = start
    next
}
chain {
    if (line !~ /(&&|\|\|?)[[:space:]]*$/) { chain = 0; after = 1 }
    next
}
after && line ~ /^[[:space:]]*[)}]/ { after = 0 }
after && line ~ /\$\{?ROOT\}?\/bin\/aurgen/ {
    printf "%s:%d: bin/aurgen runs after the && chain of this cd ends\n", file, cd_line
    after = 0
}
AWK
}

mkdir "$tmp/cd-chain"
cat > "$tmp/cd-chain/test-unchained.sh" <<'EOF'
if ! (
    cd "$repo" &&
    unset AURGEN_BIN PKGBUILD0
    PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n git
) >out 2>err; then exit 1; fi
EOF
cat > "$tmp/cd-chain/test-quoted.sh" <<'EOF'
assert_refs heredoc $'build() {\n  cat <<END\n{\nEND\n}' "no <<END here"
(
    cd "$repo" &&
    true
    "$ROOT/bin/aurgen" -n git
)
EOF
cat > "$tmp/cd-chain/test-chained.sh" <<'EOF'
python3 - "$repo" <<'PY' \
    || exit 1
cd "$repo" &&
true
"$ROOT/bin/aurgen" -n git
PY
if ! (
    cd "$repo" &&
    unset GIT_SSH_COMMAND &&
    GIT_SSH=ssh \
        "$ROOT/bin/aurgen" -n aur-push
) >out 2>err; then exit 1; fi
(
    cd "$repo" || exit 1
    unset AURGEN_BIN
    "$ROOT/bin/aurgen" -n golden
)
out="$(cd "$repo" && PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n git)"
(
    cd "$repo" &&
    unset AURGEN_BIN
)
cat > stub <<'STUB'
cd "$repo" &&
true
"$ROOT/bin/aurgen" -n git
STUB
EOF
multiline_fixture > "$tmp/cd-chain/test-multiline.sh" <<'EOF'
cd "$repo" &&
true
"$ROOT/bin/aurgen" -n git
EOF
expected="$tmp/cd-chain/test-unchained.sh:2: bin/aurgen runs after the && chain of this cd ends
$tmp/cd-chain/test-quoted.sh:3: bin/aurgen runs after the && chain of this cd ends
$tmp/cd-chain/test-multiline.sh:33: bin/aurgen runs after the && chain of this cd ends"
actual="$(cli_after_unchained_cd "$tmp/cd-chain/test-unchained.sh" "$tmp/cd-chain/test-quoted.sh" \
    "$tmp/cd-chain/test-chained.sh" "$tmp/cd-chain/test-multiline.sh")"
if [[ "$actual" != "$expected" ]]; then
    printf 'The cd-chain check reported the wrong files.\nExpected:\n%s\nGot:\n%s\n' "$expected" "$actual" >&2
    exit 1
fi

offenders="$(cli_after_unchained_cd "$tests_dir"/test-*.sh)"
if [[ -n "$offenders" ]]; then
    printf '%s\n' "$offenders" >&2
    exit 1
fi

# Each test file run alone must clear the aurgen settings a caller exported from the one list
# run.sh reads, so it sources fixture-env.sh. Print each file but test-runner.sh, which runs
# copies of run.sh instead, that never does. Comments and here-document bodies are not commands.
fixture_env_unsourced() {
    awk -f /dev/fd/3 -f /dev/stdin "$@" 3<<<"$heredoc_awk" <<'AWK'
function report() {
    if (!sourced && file !~ /(^|\/)test-runner\.sh$/)
        printf "%s: does not source fixture-env.sh\n", file
}
FNR == 1 {
    if (NR > 1) report()
    file = FILENAME; sourced = 0; doc = ""; buf = ""
}
doc != "" {
    body = $0
    if (dash) sub(/^\t+/, "", body)
    if (body == doc) doc = ""
    next
}
!in_string() && /^[[:space:]]*#/ { next }
{
    if (sub(/\\$/, "")) { buf = buf $0 " "; next }
    line = buf $0; buf = ""
}
line ~ /(^|[[:space:];&|(])(source|\.)[[:space:]]+[^#]*fixture-env\.sh/ { sourced = 1 }
{ open_heredoc(line) }
END { if (NR > 0) report() }
AWK
}

mkdir "$tmp/fixture-env-scan"
cat > "$tmp/fixture-env-scan/test-missing.sh" <<'EOF'
ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
unset RELEASE AURGEN_LIB_DIR
EOF
cat > "$tmp/fixture-env-scan/test-hidden.sh" <<'EOF'
# source "$ROOT/tests/fixture-env.sh" || exit 1
cat > stub <<'STUB'
source "$ROOT/tests/fixture-env.sh" || exit 1
STUB
out="$(cat <<-END
	. "$ROOT/tests/fixture-env.sh"
	END
)"
EOF
cat > "$tmp/fixture-env-scan/test-sourced.sh" <<'EOF'
ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
EOF
cat > "$tmp/fixture-env-scan/test-dot.sh" <<'EOF'
cat <<END
text
END
[[ -n "$ROOT" ]] && . "$ROOT/tests/fixture-env.sh"
EOF
printf 'exit 0\n' > "$tmp/fixture-env-scan/test-runner.sh"
expected="$tmp/fixture-env-scan/test-missing.sh: does not source fixture-env.sh
$tmp/fixture-env-scan/test-hidden.sh: does not source fixture-env.sh"
actual="$(fixture_env_unsourced "$tmp/fixture-env-scan/test-missing.sh" "$tmp/fixture-env-scan/test-hidden.sh" \
    "$tmp/fixture-env-scan/test-sourced.sh" "$tmp/fixture-env-scan/test-dot.sh" "$tmp/fixture-env-scan/test-runner.sh")"
if [[ "$actual" != "$expected" ]]; then
    printf 'The fixture-env.sh check reported the wrong files.\nExpected:\n%s\nGot:\n%s\n' "$expected" "$actual" >&2
    exit 1
fi

# The failing-mktemp probe stops a child that ignores the failed mktemp at its first mkdir,
# before it writes a file under the empty tmp. The child runs without -e, like the test files.
mkdir "$tmp/mktemp-probe"
probe_sentinel="$tmp/mktemp-probe/sentinel"
{
    printf 'set -uo pipefail\n'
    printf 'tmp="$(mktemp -d)"\n'
    printf 'mkdir -p "$tmp/bin"\n'
    printf 'printf reached > %q\n' "$probe_sentinel"
    printf 'exit 0\n'
} > "$tmp/mktemp-probe/test-ignores-mktemp.sh"
if bash -c 'source "$1" >/dev/null && fixture_probe_failing_mktemp "$2" "$3"' _ "$tests_dir/fixture-env.sh" \
    "$tmp/mktemp-probe/test-ignores-mktemp.sh" "$tmp/mktemp-probe/probe.log" >"$tmp/mktemp-probe/probe.out" 2>&1; then
    printf 'The failing-mktemp probe let a child that ignored mktemp succeed.\n' >&2
    cat -- "$tmp/mktemp-probe/probe.out" >&2
    exit 1
fi
if [[ -e "$probe_sentinel" ]]; then
    printf 'The failing-mktemp probe let a child write files after its mkdir failed.\n' >&2
    exit 1
fi
if ! grep -q '^mktemp ' "$tmp/mktemp-probe/probe.log" || ! grep -q '^mkdir ' "$tmp/mktemp-probe/probe.log"; then
    printf 'The failing-mktemp probe did not log both mktemp and mkdir.\n' >&2
    cat -- "$tmp/mktemp-probe/probe.log" >&2
    exit 1
fi

offenders="$(fixture_env_unsourced "$tests_dir"/test-*.sh)"
if [[ -n "$offenders" ]]; then
    printf '%s\n' "$offenders" >&2
    exit 1
fi

# A test file without set -e whose scratch mktemp fails would go on with an empty tmp, so
# "$tmp/bin" means /bin and its stubs replace the host's tools; a nested scratch dir left
# empty turns "$dir/x" into /x the same way. Print each name="$(mktemp ...)" assignment that
# starts its command line and does not end it with || exit or && break (a retry loop), or
# with || return inside a function body; an if ! name=... form is checked by its if. Outside
# a function, return fails with status 1 and the file goes on with the empty name, so there it
# is no guard. A name() { or function name { line opens a body and a } at its indentation
# closes it; a one-line body closes on its own line. Only a top-level tmp= (at column 0) may
# instead rely on a set -e still in force: an indented assignment sits in a function or block
# whose caller can switch errexit off (an if condition, a $( )), so it needs its own guard
# whatever the file's errexit state, and so does any other name. Comments and here-document
# bodies are not commands; backslash-continued lines count as one.
unchecked_scratch_mktemp() {
    awk -f /dev/fd/3 -f /dev/stdin "$@" 3<<<"$heredoc_awk" <<'AWK'
FNR == 1 { file = FILENAME; errexit = 0; doc = ""; buf = ""; in_fn = 0 }
doc != "" {
    body = $0
    if (dash) sub(/^\t+/, "", body)
    if (body == doc) doc = ""
    next
}
!in_string() && /^[[:space:]]*#/ { next }
{
    if (buf == "") start = FNR
    if (sub(/\\$/, "")) { buf = buf $0 " "; next }
    line = buf $0; buf = ""
    top = !in_string()
    open_heredoc(line)
}
!top { next }
{
    indent = code
    sub(/[^[:space:]].*/, "", indent)
}
in_fn && indent == fn_indent && code ~ /^[[:space:]]*\}/ { in_fn = 0; next }
!in_fn && code ~ /^[[:space:]]*(function[[:space:]]+[A-Za-z_][-A-Za-z0-9_:.]*[[:space:]]*(\(\))?|[A-Za-z_][-A-Za-z0-9_:.]*[[:space:]]*\(\))[[:space:]]*\{([[:space:]]|$)/ {
    if (code !~ /\}[[:space:];]*$/) { in_fn = 1; fn_indent = indent }
    next
}
code ~ /^set[[:space:]]+(-[[:alnum:]]*e|-o[[:space:]]+errexit)/ { errexit = 1 }
code ~ /^set[[:space:]]+(\+[[:alnum:]]*e|\+o[[:space:]]+errexit)/ { errexit = 0 }
code ~ /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*="?\$\(mktemp[[:space:])]/ {
    if (errexit && code ~ /^tmp=/) next
    unquoted = code
    gsub(/"[^"]*"|'[^']*'/, "", unquoted)
    if (unquoted ~ /(\|\|[[:space:]]*exit|&&[[:space:]]*break)([[:space:];]|$)/) next
    if (in_fn && unquoted ~ /\|\|[[:space:]]*return([[:space:];]|$)/) next
    name = code
    sub(/^[[:space:]]*/, "", name)
    sub(/=.*/, "", name)
    printf "%s:%d: scratch mktemp is unchecked, so a failure leaves %s empty\n", file, start, name
}
AWK
}

mkdir "$tmp/mktemp-scan"
cat > "$tmp/mktemp-scan/test-unguarded.sh" <<'EOF'
ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-x.XXXXXX")"
tmp="$(mktemp -d)" # || exit 1
tmp="$(mktemp -d)" && echo "|| exit 1"
split_dir="$(mktemp -d "$tmp/split.XXXXXX")"
for x in a b; do
    AUR_DIR="$(mktemp -d "$tmp/x.XXXXXX")" && echo "&& break"
done
gh() { :; }
dir="$(mktemp -d "$tmp/top.XXXXXX")" || return 1
for x in a b; do
    dir="$(mktemp -d "$tmp/loop.XXXXXX")" || return 1
done
EOF
cat > "$tmp/mktemp-scan/test-guarded.sh" <<'EOF'
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-x.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
tmp="$(mktemp -d)" || exit 1
tmp="$(mktemp -d)" \
    && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
if ! tmp="$(mktemp -d)" || [[ -z "$tmp" || ! -d "$tmp" ]]; then
    exit 1
fi
make_dir() {
    tmp="$(mktemp -d "$base/x.XXXXXX")" && break
}
cat > stub <<'STUB'
tmp="$(mktemp -d)"
STUB
# tmp="$(mktemp -d)"
split_dir="$(mktemp -d "$tmp/split.XXXXXX")" || exit 1
scratch() {
    local dir
    dir="$(mktemp -d "$tmp/scratch.XXXXXX")" || return 1
    if ! dir="$(mktemp -d "$tmp/scratch.XXXXXX")"; then return 1; fi
    out="$(mktemp "$dir/out.XXXXXX")" || exit 1
}
EOF
cat > "$tmp/mktemp-scan/test-errexit.sh" <<'EOF'
set -euo pipefail
tmp="$(mktemp -d)"
set +e
tmp="$(mktemp -d)"
set -o errexit
tmp="$(mktemp -d)"
split_dir="$(mktemp -d "$tmp/split.XXXXXX")"
install_try() {
    dest="$(mktemp -d "$tmp/installed.XXXXXX")"
    tmp="$(mktemp -d)"
}
EOF
cat > "$tmp/mktemp-scan/test-late-errexit.sh" <<'EOF'
set -uo pipefail
tmp="$(mktemp -d)"
set -e
EOF
multiline_fixture > "$tmp/mktemp-scan/test-multiline.sh" <<'EOF'
tmp="$(mktemp -d)"
EOF
expected="$tmp/mktemp-scan/test-unguarded.sh:2: scratch mktemp is unchecked, so a failure leaves tmp empty
$tmp/mktemp-scan/test-unguarded.sh:3: scratch mktemp is unchecked, so a failure leaves tmp empty
$tmp/mktemp-scan/test-unguarded.sh:4: scratch mktemp is unchecked, so a failure leaves tmp empty
$tmp/mktemp-scan/test-unguarded.sh:5: scratch mktemp is unchecked, so a failure leaves split_dir empty
$tmp/mktemp-scan/test-unguarded.sh:7: scratch mktemp is unchecked, so a failure leaves AUR_DIR empty
$tmp/mktemp-scan/test-unguarded.sh:10: scratch mktemp is unchecked, so a failure leaves dir empty
$tmp/mktemp-scan/test-unguarded.sh:12: scratch mktemp is unchecked, so a failure leaves dir empty
$tmp/mktemp-scan/test-errexit.sh:4: scratch mktemp is unchecked, so a failure leaves tmp empty
$tmp/mktemp-scan/test-errexit.sh:7: scratch mktemp is unchecked, so a failure leaves split_dir empty
$tmp/mktemp-scan/test-errexit.sh:9: scratch mktemp is unchecked, so a failure leaves dest empty
$tmp/mktemp-scan/test-errexit.sh:10: scratch mktemp is unchecked, so a failure leaves tmp empty
$tmp/mktemp-scan/test-late-errexit.sh:2: scratch mktemp is unchecked, so a failure leaves tmp empty
$tmp/mktemp-scan/test-multiline.sh:23: scratch mktemp is unchecked, so a failure leaves tmp empty"
actual="$(unchecked_scratch_mktemp "$tmp/mktemp-scan/test-unguarded.sh" "$tmp/mktemp-scan/test-guarded.sh" \
    "$tmp/mktemp-scan/test-errexit.sh" "$tmp/mktemp-scan/test-late-errexit.sh" "$tmp/mktemp-scan/test-multiline.sh")"
if [[ "$actual" != "$expected" ]]; then
    printf 'The scratch-mktemp check reported the wrong files.\nExpected:\n%s\nGot:\n%s\n' "$expected" "$actual" >&2
    exit 1
fi

offenders="$(unchecked_scratch_mktemp "$tests_dir"/test-*.sh)"
if [[ -n "$offenders" ]]; then
    printf '%s\n' "$offenders" >&2
    exit 1
fi

# A project-local TMPDIR puts the scratch tree inside a checkout. A fixture outside Git must
# not find that checkout, run alone or under run.sh, while repositories a test creates are
# still found.
enclosing="$tmp/co"
mkdir -p "$enclosing/t" "$enclosing/suite"
if ! (
    # shellcheck source=fixture-env.sh
    source "$tests_dir/fixture-env.sh" || exit 1
    git init -q "$enclosing" || exit 1
    [[ "$(git -C "$enclosing/t" rev-parse --show-toplevel)" == "$(realpath -- "$enclosing")" ]]
); then
    printf 'The enclosing checkout is not found from its scratch directory.\n' >&2
    exit 1
fi
cp -- "$tests_dir/run.sh" "$tests_dir/fixture-env.sh" "$enclosing/suite/"
cat > "$enclosing/suite/test-discovery.sh" <<'EOF'
set -euo pipefail
source "$(dirname "$(realpath "$0")")/fixture-env.sh"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
tmp="$(realpath -- "$tmp")"
fail() { printf '%s\n' "$1"; exit 1; }
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache" GNUPGHOME="$tmp/gnupg" AURGEN_LOG="$tmp/out.log" AURGEN_ERROR_LOG="$tmp/err.log"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "$tmp/plain/sub"
mkdir -m 700 "$GNUPGHOME"

for dir in "$tmp" "$tmp/plain/sub"; do
    ! found="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || fail "$dir found $found"
done
cd "$tmp/plain"
! "$DISCOVERY_CLI" -n doctor > "$tmp/doctor.out" 2>&1 || fail "doctor passed outside a repository"
grep -Fq '[FAIL] Git repository:' "$tmp/doctor.out" || fail "doctor found a repository: $(cat "$tmp/doctor.out")"
! "$DISCOVERY_CLI" --json doctor > "$tmp/doctor.json" 2>/dev/null || fail "--json doctor passed outside a repository"
python3 - "$tmp/doctor.json" <<'PY' || fail "--json doctor found a repository: $(cat "$tmp/doctor.json")"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    checks = json.load(fh)["checks"]
assert [c["level"] for c in checks if c["label"] == "Git repository"] == ["FAIL"], checks
PY

git init -q "$tmp/outer"
git -C "$tmp/outer" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m init
git init -q "$tmp/outer/inner"
git -C "$tmp/outer" worktree add -q --detach "$tmp/linked"
git init -q --bare "$tmp/remote.git"
mkdir "$tmp/outer/sub" "$tmp/outer/inner/sub" "$tmp/linked/sub"
for repo in outer outer/inner linked; do
    [[ "$(git -C "$tmp/$repo/sub" rev-parse --show-toplevel)" == "$tmp/$repo" ]] || fail "$repo/sub did not find $repo"
done
[[ "$(git -C "$tmp/remote.git/refs" rev-parse --absolute-git-dir)" == "$tmp/remote.git" ]] || fail "the bare remote was not found"
EOF
# run.sh bounds the search for the directories it creates too, before and after a test file
# sources fixture-env.sh.
cat > "$enclosing/suite/test-runner-bound.sh" <<'EOF'
[[ -n "${AURGEN_TEST_STATE_ROOT:-}" ]] || exit 1
check() {
    local dir
    for dir in "$HOME" "$TMPDIR"; do
        ! git -C "$dir" rev-parse --show-toplevel 2>/dev/null || exit 1
    done
}
check
source "$(dirname "$(realpath "$0")")/fixture-env.sh" || exit 1
check
EOF
for entry in test-discovery.sh run.sh; do
    if ! output="$(unset GIT_CEILING_DIRECTORIES
        TMPDIR="$enclosing/t" PATH="$caller_path" DISCOVERY_CLI="$root/bin/aurgen" \
            bash "$enclosing/suite/$entry" </dev/null 2>&1)"; then
        printf '%s failed with TMPDIR inside a checkout.\n%s\n' "$entry" "$output" >&2
        exit 1
    fi
done

# An exported source tree ships bin, lib and tests but not the paths .gitattributes
# export-ignores. Each test file that reads one of them passes there, naming the absent
# path on a SKIP line; run where the path exists, it prints no exported-tree SKIP line.
exported="$tmp/exported"
mkdir "$exported"
cp -a -- "$root/bin" "$root/lib" "$root/tests" "$exported/"
rm -f -- "$exported/tests/.shellcheckrc"
# Each file runs under a copy of run.sh, so it gets the same isolated HOME, XDG and TMPDIR
# as in the suite and passes the runner-isolation checks of test-cli.sh. The symlink keeps
# the file's own ROOT on the tree under test. TMPDIR is inside the checkout made above, so
# rows that need a directory outside Git, such as the lint fallback, are checked there too.
isolated_run() {
    local tree="$1" test_file="$2" runner
    runner="$(mktemp -d)" || exit 1
    cp -- "$tests_dir/run.sh" "$tree/tests/fixture-env.sh" "$runner/"
    ln -s -- "$tree/tests/$test_file" "$runner/$test_file"
    TMPDIR="$enclosing/t" PATH="$caller_path" bash "$runner/run.sh" </dev/null 2>&1
}
while read -r test_file absent; do
    for tree in "$exported" "$root"; do
        [[ "$tree" == "$exported" || -f "$root/$absent" ]] || continue
        if ! output="$(isolated_run "$tree" "$test_file")"; then
            printf '%s failed in %s.\n%s\n' "$test_file" "$tree" "$output" >&2
            exit 1
        fi
        if [[ "$tree" == "$exported" ]]; then
            if ! grep -Fq -- "SKIP: $absent absent (exported source tree)" <<< "$output"; then
                printf '%s did not report the absent %s in an exported tree.\n%s\n' "$test_file" "$absent" "$output" >&2
                exit 1
            fi
        elif grep -Fq -- '(exported source tree)' <<< "$output"; then
            printf '%s skipped rows in a tree that has %s.\n%s\n' "$test_file" "$absent" "$output" >&2
            exit 1
        fi
    done
done <<'EOF'
test-lint.sh .github/workflows/shellcheck.yml
test-update-mapping.sh scripts/update-mapping
test-bump-version.sh scripts/bump-version.sh
test-aur-gitignore.sh aur/.gitignore
test-cli.sh aur/aurgen.install.yaml
EOF

# The release gate in doc/RELEASE_WORKFLOW.md, run as a script with or without errexit, runs
# all three checks in order and fails when any one of them fails. Offline stubs stand in for
# the suite and the CLI and record each call.
gate_block="$(awk '
/^## / { in_section = ($0 ~ /^## Release gate[[:space:]]*$/); next }
in_section && /^```bash[[:space:]]*$/ { in_block = 1; next }
in_block && /^```/ { exit }
in_block { print }' "$root/doc/RELEASE_WORKFLOW.md")"
for check in 'bash tests/run.sh' './bin/aurgen lint' './bin/aurgen test'; do
    if ! grep -Fq -- "$check" <<< "$gate_block"; then
        printf 'The release gate block in doc/RELEASE_WORKFLOW.md does not run "%s".\n%s\n' "$check" "$gate_block" >&2
        exit 1
    fi
done
gate="$tmp/gate"
mkdir -p "$gate/tests" "$gate/bin"
printf '%s\n' "$gate_block" > "$tmp/gate-block.sh"
cat > "$gate/tests/run.sh" <<'EOF'
echo suite >> "$GATE_CALLS"
[[ "$GATE_FAIL" != suite ]]
EOF
cat > "$gate/bin/aurgen" <<'EOF'
#!/bin/bash
echo "$1" >> "$GATE_CALLS"
[[ "$GATE_FAIL" != "$1" ]]
EOF
chmod +x "$gate/bin/aurgen"
for shell_opts in +e -e; do
    for failing in none suite lint test; do
        rm -f -- "$tmp/gate-calls"
        result=success
        (cd "$gate" && GATE_CALLS="$tmp/gate-calls" GATE_FAIL="$failing" \
            bash "$shell_opts" "$tmp/gate-block.sh" </dev/null >/dev/null 2>&1) || result=failure
        expected=failure
        [[ "$failing" == none ]] && expected=success
        calls="$(cat -- "$tmp/gate-calls" 2>/dev/null || true)"
        if [[ "$result" != "$expected" || "$calls" != $'suite\nlint\ntest' ]]; then
            printf 'Release gate (bash %s) with failing check "%s" returned %s, expected %s, and ran:\n%s\n' \
                "$shell_opts" "$failing" "$result" "$expected" "$calls" >&2
            exit 1
        fi
    done
done

# The import guide says that package() must run make install and names both ways forward for a
# recipe that does not. The README paragraph that promises the first-run import links to it.
import_guide="$(awk '
/^#+ / { in_section = ($0 == "#### Import from a PKGBUILD"); next }
in_section { print }' "$root/doc/PKGBUILD-GENERATION.md")"
# shellcheck disable=SC2016 # literal Markdown code spans
for phrase in '`package()` must run `make install`' 'package() has no make install line' \
    '`aurgen config generate`' 'write it as `aur/PKGBUILD.0`, without an `aur/.PKGBUILD.0.stamp`'; do
    if ! grep -Fq -- "$phrase" <<< "$import_guide"; then
        printf 'The import section of doc/PKGBUILD-GENERATION.md does not say: %s\n%s\n' "$phrase" "$import_guide" >&2
        exit 1
    fi
done
# .gitattributes export-ignores README.md, so an exported source tree skips the link row.
check_first_run_link() {
    local tree="$1" first_run
    if [[ ! -f "$tree/README.md" ]]; then
        printf 'SKIP: README.md absent (exported source tree), first-run import link row not run\n'
        return 0
    fi
    first_run="$(grep -F 'is imported on the first run' "$tree/README.md" || true)"
    if ! grep -Fq '](doc/PKGBUILD-GENERATION.md#import-from-a-pkgbuild)' <<< "$first_run"; then
        printf 'The first-run import paragraph of README.md does not link to the import guide.\n%s\n' "$first_run" >&2
        return 1
    fi
}
check_first_run_link "$root" || exit 1
# A tree without README.md passes with the SKIP line; a README.md that lacks the link fails.
if ! output="$(check_first_run_link "$exported" 2>&1)" ||
    ! grep -Fq 'SKIP: README.md absent (exported source tree)' <<< "$output"; then
    printf 'The first-run import link row did not skip an exported tree without README.md.\n%s\n' "$output" >&2
    exit 1
fi
printf 'A project is imported on the first run of a mode.\n' > "$exported/README.md"
if output="$(check_first_run_link "$exported" 2>&1)"; then
    printf 'The first-run import link row accepted a README.md without the link.\n%s\n' "$output" >&2
    exit 1
fi

# Nothing above may have written to the trace files the caller named.
if ! output="$(diff -r -- "$caller_git.expected" "$caller_git" 2>&1)"; then
    printf 'test-runner.sh changed the Git traces its caller named.\n%s\n' "$output" >&2
    exit 1
fi
