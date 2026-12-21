#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -uo pipefail

if ! command -v makepkg >/dev/null 2>&1; then
    echo "test-deploy-e2e requires a real makepkg to generate .SRCINFO" >&2
    exit 1
fi

SCRIPT="$(realpath -- "$0")"
ROOT="$(dirname "$(dirname "$SCRIPT")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
bash_bin="$(realpath -- "$BASH")"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-deploy-e2e.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" GNUPGHOME="$tmp/gnupg"
export TMPDIR="$tmp" XDG_CACHE_HOME="$tmp/cache"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
mkdir -m 700 "$GNUPGHOME"
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LOG AURGEN_ERROR_LOG AURGEN_LIB_DIR AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CHROOT_DIR AURGEN_CONFIG_FILE GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO

fail() {
    echo "$1"
    if [[ -f "$tmp/git.err" ]]; then
        echo "--- git stderr ---"
        cat "$tmp/git.err"
    fi
    if [[ -f "$tmp/deploy.err" ]]; then
        echo "--- deploy stderr ---"
        cat "$tmp/deploy.err"
    fi
    if [[ -f "$tmp/bad.err" ]]; then
        echo "--- bad deploy stderr ---"
        cat "$tmp/bad.err"
    fi
    if [[ -f "$tmp/dry.err" ]]; then
        echo "--- dry-run stderr ---"
        cat "$tmp/dry.err"
    fi
    if [[ -f "$tmp/dry.out" ]]; then
        echo "--- dry-run stdout ---"
        cat "$tmp/dry.out"
    fi
    if [[ -f "$tmp/handdry.err" ]]; then
        echo "--- hand-edit dry-run stderr ---"
        cat "$tmp/handdry.err"
    fi
    if [[ -f "$tmp/handdry.out" ]]; then
        echo "--- hand-edit dry-run stdout ---"
        cat "$tmp/handdry.out"
    fi
    if [[ -f "$tmp/hand.err" ]]; then
        echo "--- hand-edit deploy stderr ---"
        cat "$tmp/hand.err"
    fi
    if [[ -f "$tmp/hand.out" ]]; then
        echo "--- hand-edit deploy stdout ---"
        cat "$tmp/hand.out"
    fi
    if [[ -f "$tmp/deploygit.err" ]]; then
        echo "--- deploy-git stderr ---"
        cat "$tmp/deploygit.err"
    fi
    if [[ -f "$tmp/deploygit.out" ]]; then
        echo "--- deploy-git stdout ---"
        cat "$tmp/deploygit.out"
    fi
    if [[ -f "$tmp/local.err" ]]; then
        echo "--- deploy local stderr ---"
        cat "$tmp/local.err"
    fi
    exit 1
}

# In a repository checkout, verify that the functional CI workflow asserts its
# Arch packaging environment, then run this test from an exported source tree
# without .github/workflows/test.yml (which .gitattributes export-ignores).
if [[ -f "$ROOT/.github/workflows/test.yml" ]]; then
    (
        workflow_script="$tmp/ci-env-step.sh"
        python3 - "$ROOT/.github/workflows/test.yml" "$workflow_script" >|"$tmp/ci-env-shell.nul" 2>|"$tmp/ci-env-parse.err" <<'PY' \
            || { cat "$tmp/ci-env-parse.err"; fail "could not parse functional CI packaging environment step"; }
import re, shlex, sys

workflow_path, script_path = sys.argv[1], sys.argv[2]
with open(workflow_path, encoding="utf-8") as fh:
    lines = fh.read().splitlines()

def strip_unquoted_comment(value):
    in_single = False
    in_double = False
    escaped = False
    for idx, ch in enumerate(value):
        if escaped:
            escaped = False
            continue
        if in_double:
            if ch == "\\":
                escaped = True
            elif ch == '"':
                in_double = False
        elif in_single:
            if ch == "'":
                in_single = False
        else:
            if ch == "'":
                in_single = True
            elif ch == '"':
                in_double = True
            elif ch == "#" and (idx == 0 or value[idx - 1].isspace()):
                return value[:idx].rstrip()
    return value.rstrip()

def unquote_yaml_scalar(value):
    value = strip_unquoted_comment(value).strip()
    if re.fullmatch(r"'(?:[^']|'')*'", value):
        return value[1:-1].replace("''", "'")
    if re.fullmatch(r'"(?:[^"\\]|\\.)*"', value):
        return bytes(value[1:-1], "utf-8").decode("unicode_escape")
    return value

def read_block_scalar(src_lines, start_idx, parent_indent, header):
    chomp = "strip" if "-" in header else ("keep" if "+" in header else "clip")
    m = re.search(r"([1-9])", header)
    block_indent = (parent_indent + int(m.group(1))) if m else None

    block = []
    idx = start_idx
    while idx < len(src_lines):
        line = src_lines[idx]
        if line.strip() == "":
            block.append("")
            idx += 1
            continue
        indent = len(line) - len(line.lstrip(" "))
        if indent <= parent_indent:
            break
        if block_indent is None:
            block_indent = indent
        block.append(line[block_indent:] if len(line) >= block_indent else "")
        idx += 1

    if chomp == "strip":
        while block and block[-1] == "":
            block.pop()
        text = "\n".join(block)
    elif chomp == "keep":
        text = "\n".join(block) + ("\n" if block else "")
    else:
        while block and block[-1] == "":
            block.pop()
        text = ("\n".join(block) + "\n") if block else ""
    return text, idx

workflow_default_shell = ""
job_default_shell = ""
steps = []
current_step = None
stack = []
steps_indent = None
step_item_indent = None

i = 0
while i < len(lines):
    raw = lines[i]
    stripped = raw.lstrip(" ")
    if not stripped or stripped.startswith("#"):
        i += 1
        continue
    indent = len(raw) - len(stripped)

    while stack and stack[-1][0] >= indent:
        stack.pop()

    if steps_indent is not None and indent <= steps_indent:
        steps_indent = None
        step_item_indent = None
        current_step = None

    is_step_start = False
    if steps_indent is not None and (stripped == "-" or stripped.startswith("- ")):
        if step_item_indent is None or indent == step_item_indent:
            step_item_indent = indent
            current_step = {}
            steps.append(current_step)
            is_step_start = True
            if stripped == "-":
                i += 1
                continue
            rest = stripped[2:].lstrip(" ")
            indent = indent + (len(stripped) - len(rest))
            stripped = rest
            while stack and stack[-1][0] >= indent:
                stack.pop()

    m = re.match(r"^([A-Za-z0-9_-]+)\s*:(?:\s+(.*))?$", stripped)
    if not m:
        i += 1
        continue
    key, val = m.group(1), m.group(2)

    if val is None or strip_unquoted_comment(val).strip() == "":
        stack.append((indent, key))
        path = [k for _, k in stack]
        if path == ["jobs", "test", "steps"]:
            steps_indent = indent
            step_item_indent = None
            current_step = None
        i += 1
        continue

    val_clean = strip_unquoted_comment(val).strip()
    block_header = ""
    if re.match(r"^[|>](?:[+-][1-9]?|[1-9][+-]?)?$", val_clean):
        block_header = val_clean
        parent_for_block = step_item_indent if is_step_start else indent
        scalar, i = read_block_scalar(lines, i + 1, parent_for_block, val_clean)
    else:
        scalar = unquote_yaml_scalar(val)
        i += 1

    path = [k for _, k in stack] + [key]
    if current_step is not None and stack and stack[-1] == (steps_indent, "steps"):
        if key in ("name", "shell", "run", "uses"):
            if key in ("shell", "run") and block_header and not block_header.startswith("|"):
                raise SystemExit(f"unsupported YAML block scalar style for {key}: {block_header}")
            current_step[key] = scalar
    elif path == ["defaults", "run", "shell"]:
        if block_header and not block_header.startswith("|"):
            raise SystemExit(f"unsupported YAML block scalar style for shell: {block_header}")
        workflow_default_shell = scalar
    elif path == ["jobs", "test", "defaults", "run", "shell"]:
        if block_header and not block_header.startswith("|"):
            raise SystemExit(f"unsupported YAML block scalar style for shell: {block_header}")
        job_default_shell = scalar

checkout_indices = [idx for idx, s in enumerate(steps) if s.get("uses", "").startswith("actions/checkout")]
if not checkout_indices:
    raise SystemExit("jobs.test has no actions/checkout step")
verify_indices = [
    idx for idx, s in enumerate(steps)
    if ".github/workflows/test.yml" in s.get("run", "") and "makepkg" in s.get("run", "")
]
if len(verify_indices) != 1:
    raise SystemExit(f"expected 1 packaging environment verification step in jobs.test, found {len(verify_indices)}")
run_tests_indices = [idx for idx, s in enumerate(steps) if "tests/run.sh" in s.get("run", "")]
if not run_tests_indices:
    raise SystemExit("jobs.test has no tests/run.sh step")
verify_idx = verify_indices[0]
if not (checkout_indices[0] < verify_idx < run_tests_indices[0]):
    raise SystemExit("packaging environment check must run after checkout and before tests/run.sh")

step = steps[verify_idx]
run_script = step["run"]
if not run_script.endswith("\n"):
    run_script += "\n"
with open(script_path, "w", encoding="utf-8") as fh:
    fh.write(run_script)

declared_shell = step.get("shell") or job_default_shell or workflow_default_shell
if not declared_shell:
    argv = ["bash", "-e", script_path]
elif declared_shell == "bash":
    argv = ["bash", "--noprofile", "--norc", "-eo", "pipefail", script_path]
elif declared_shell == "sh":
    argv = ["sh", "-e", script_path]
elif "{0}" in declared_shell:
    argv = [script_path if tok == "{0}" else tok.replace("{0}", script_path) for tok in shlex.split(declared_shell)]
else:
    raise SystemExit(f"unsupported workflow shell declaration: {declared_shell!r}")

sys.stdout.write("\0".join(argv) + "\0")
PY
        mapfile -d '' -t workflow_shell < "$tmp/ci-env-shell.nul"
        (( ${#workflow_shell[@]} > 0 )) || fail "functional CI step command was empty"
        [[ -s "$workflow_script" ]] || fail "functional CI step script was empty"
        workflow_bin="$(command -v "${workflow_shell[0]}")" || fail "workflow shell ${workflow_shell[0]} not found"

        tool_dir="$tmp/ci-tools"
        no_makepkg_dir="$tmp/ci-no-makepkg"
        no_updpkgsums_dir="$tmp/ci-no-updpkgsums"
        mkdir -p "$tool_dir" "$no_makepkg_dir" "$no_updpkgsums_dir"
        awk_bin="$(command -v awk)" || fail "awk not found on PATH"
        ln -s "$awk_bin" "$tool_dir/awk"
        ln -s "$awk_bin" "$no_makepkg_dir/awk"
        ln -s "$awk_bin" "$no_updpkgsums_dir/awk"
        printf '#!/bin/bash\nexit 0\n' >| "$tool_dir/makepkg"
        printf '#!/bin/bash\nexit 0\n' >| "$tool_dir/updpkgsums"
        printf '#!/bin/bash\nexit 0\n' >| "$no_makepkg_dir/updpkgsums"
        printf '#!/bin/bash\nexit 0\n' >| "$no_updpkgsums_dir/makepkg"
        chmod +x "$tool_dir/makepkg" "$tool_dir/updpkgsums" "$no_makepkg_dir/updpkgsums" "$no_updpkgsums_dir/makepkg"

        if ! (
            cd "$ROOT" || exit 1
            env -u SHELLOPTS -u BASHOPTS -u BASH_ENV -u ENV PATH="$tool_dir" "$workflow_bin" "${workflow_shell[@]:1}"
        ) >|"$tmp/ci-ok.out" 2>|"$tmp/ci-ok.err"; then
            cat "$tmp/ci-ok.err"
            fail "functional CI packaging check failed on checked-out workflow"
        fi

        no_container_wf="$tmp/wf-no-container"
        mkdir -p "$no_container_wf/.github/workflows"
        awk '!/^    container:/' "$ROOT/.github/workflows/test.yml" >| "$no_container_wf/.github/workflows/test.yml"
        if (
            cd "$no_container_wf" || exit 1
            env -u SHELLOPTS -u BASHOPTS -u BASH_ENV -u ENV PATH="$tool_dir" "$workflow_bin" "${workflow_shell[@]:1}"
        ) >|"$tmp/ci-nocontainer.out" 2>|"$tmp/ci-nocontainer.err"; then
            fail "functional CI packaging check passed without archlinux:base-devel container"
        fi
        grep -Fq "Functional CI is missing the Arch base-devel image that supplies makepkg" "$tmp/ci-nocontainer.err" \
            || { cat "$tmp/ci-nocontainer.err"; fail "missing-container check did not report the Arch base-devel image"; }

        wrong_container_wf="$tmp/wf-wrong-container"
        mkdir -p "$wrong_container_wf/.github/workflows"
        awk '/^    container:/ { print "    container: ubuntu:latest"; next } { print }' \
            "$ROOT/.github/workflows/test.yml" >| "$wrong_container_wf/.github/workflows/test.yml"
        if (
            cd "$wrong_container_wf" || exit 1
            env -u SHELLOPTS -u BASHOPTS -u BASH_ENV -u ENV PATH="$tool_dir" "$workflow_bin" "${workflow_shell[@]:1}"
        ) >|"$tmp/ci-wrongcontainer.out" 2>|"$tmp/ci-wrongcontainer.err"; then
            fail "functional CI packaging check passed with a non-Arch container"
        fi
        grep -Fq "Functional CI is missing the Arch base-devel image that supplies makepkg" "$tmp/ci-wrongcontainer.err" \
            || { cat "$tmp/ci-wrongcontainer.err"; fail "non-Arch container check did not report the Arch base-devel image"; }

        if (
            cd "$ROOT" || exit 1
            env -u SHELLOPTS -u BASHOPTS -u BASH_ENV -u ENV PATH="$no_makepkg_dir" "$workflow_bin" "${workflow_shell[@]:1}"
        ) >|"$tmp/ci-nomakepkg.out" 2>|"$tmp/ci-nomakepkg.err"; then
            fail "functional CI packaging check passed without makepkg"
        fi
        grep -Fq "Functional CI is missing makepkg" "$tmp/ci-nomakepkg.err" \
            || { cat "$tmp/ci-nomakepkg.err"; fail "missing-makepkg CI check did not name makepkg"; }

        if (
            cd "$ROOT" || exit 1
            env -u SHELLOPTS -u BASHOPTS -u BASH_ENV -u ENV PATH="$no_updpkgsums_dir" "$workflow_bin" "${workflow_shell[@]:1}"
        ) >|"$tmp/ci-noupdpkgsums.out" 2>|"$tmp/ci-noupdpkgsums.err"; then
            fail "functional CI packaging check passed without updpkgsums"
        fi
        grep -Fq "Functional CI is missing updpkgsums" "$tmp/ci-noupdpkgsums.err" \
            || { cat "$tmp/ci-noupdpkgsums.err"; fail "missing-updpkgsums CI check did not name updpkgsums"; }

        # The guides that describe test.yml must state its real environment: the
        # Arch container (with pacman-contrib for updpkgsums), not a bare Ubuntu host,
        # and the developer guide must note the default-container bubblewrap skip.
        # Release archives before package.keep listed doc/ export-ignored both.
        for guide in doc/PROJECT-STRUCTURE.md doc/DEVELOPER_GUIDE.md; do
            if [[ ! -f "$ROOT/$guide" ]]; then
                echo "SKIP: $guide is absent; functional CI environment wording not checked"
                continue
            fi
            ci_lines="$(grep -F '`test.yml`' "$ROOT/$guide" | grep -F 'tests/run.sh')"
            [[ -n "$ci_lines" ]] || fail "$guide does not describe the test.yml run of tests/run.sh"
            if grep -Fq 'on Ubuntu' <<<"$ci_lines"; then
                fail "$guide says test.yml runs tests/run.sh on Ubuntu instead of the archlinux:base-devel container"
            fi
            grep -Fq 'archlinux:base-devel' <<<"$ci_lines" \
                || fail "$guide does not name the archlinux:base-devel container that runs tests/run.sh"
            grep -Fq 'pacman-contrib' <<<"$ci_lines" \
                || fail "$guide does not name pacman-contrib for updpkgsums in test.yml"
            while IFS= read -r ci_line; do
                if [[ "$ci_line" == *updpkgsums* && "$ci_line" != *pacman-contrib* ]]; then
                    fail "$guide names updpkgsums on a test.yml line without pacman-contrib"
                fi
            done <<<"$ci_lines"
            if [[ "$guide" == doc/DEVELOPER_GUIDE.md ]]; then
                grep -Fq 'bubblewrap' <<<"$ci_lines" \
                    || fail "$guide does not mention bubblewrap on its test.yml CI bullet"
                grep -Fqi 'skip' <<<"$ci_lines" \
                    || fail "$guide does not note that bubblewrap rows skip in a default job container"
            fi
        done

        # The suite reads the whole set of tracked files (it regenerates the
        # export-ignore block from `git ls-files`), so adding, removing or renaming
        # any file can break it. Both events must therefore start the suite for
        # every change except a VERSION-only one: no `paths` allow-list, and a
        # `paths-ignore` list that is exactly VERSION.
        trigger_check="$tmp/ci-trigger-check.py"
        cat >| "$trigger_check" <<'PY'
import sys

with open(sys.argv[1], encoding="utf-8") as fh:
    lines = fh.read().splitlines()

def scalar(value):
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        return value[1:-1]
    return value

events = {}
in_on = False
event = None
key = None
for line in lines:
    stripped = line.split(" #", 1)[0].rstrip()
    if not stripped.strip() or stripped.lstrip().startswith("#"):
        continue
    indent = len(stripped) - len(stripped.lstrip(" "))
    text = stripped.strip()
    if indent == 0:
        in_on = text in ("on:", '"on":', "'on':")
        event = key = None
        continue
    if not in_on:
        continue
    if indent == 2:
        event = text[:-1] if text.endswith(":") else text
        events[event] = {}
        key = None
        continue
    if event is None:
        continue
    if indent == 4 and ":" in text:
        key, _, value = text.partition(":")
        key = key.strip()
        value = value.strip()
        events[event][key] = []
        if value.startswith("[") and value.endswith("]"):
            events[event][key] = [scalar(v) for v in value[1:-1].split(",") if v.strip()]
            key = None
        elif value:
            events[event][key] = [scalar(value)]
            key = None
        continue
    if key is not None and indent > 4 and text.startswith("- "):
        events[event][key].append(scalar(text[2:]))

errors = []
for name in ("push", "pull_request"):
    filters = events.get(name)
    if filters is None:
        errors.append(f"on.{name} is missing")
        continue
    if "paths" in filters:
        errors.append(f"on.{name}.paths limits the suite to listed paths; use paths-ignore: ['VERSION']")
    ignored = filters.get("paths-ignore")
    if ignored is None:
        errors.append(f"on.{name}.paths-ignore is missing; a VERSION-only change would start the suite")
    elif ignored != ["VERSION"]:
        errors.append(f"on.{name}.paths-ignore is {ignored!r}, not exactly ['VERSION']")
if errors:
    sys.exit("\n".join(errors))
PY
        python3 "$trigger_check" "$ROOT/.github/workflows/test.yml" >|"$tmp/ci-trigger.out" 2>&1 \
            || { cat "$tmp/ci-trigger.out"; fail "functional CI triggers do not start the suite for every non-VERSION change"; }

        # Each mutant must be rejected, naming the event and filter it breaks.
        trigger_mutant() {
            local name="$1" expect="$2" program="$3" wf="$tmp/wf-trigger-$1.yml"
            awk "$program" "$ROOT/.github/workflows/test.yml" >| "$wf"
            if python3 "$trigger_check" "$wf" >|"$tmp/ci-trigger-$name.out" 2>&1; then
                fail "functional CI trigger check accepted the $name mutant"
            fi
            grep -Fq "$expect" "$tmp/ci-trigger-$name.out" \
                || { cat "$tmp/ci-trigger-$name.out"; fail "functional CI trigger check did not report the $name mutant as: $expect"; }
        }
        trigger_mutant push-paths "on.push.paths limits" \
            '{ print } /^  push:/ { print "    paths:"; print "      - '"'"'bin/**'"'"'" }'
        trigger_mutant pr-paths "on.pull_request.paths limits" \
            '/^  pull_request:/ { pr = 1 } pr && /^    paths-ignore:/ { print "    paths:"; next } { print }'
        trigger_mutant push-extra-ignore "on.push.paths-ignore is" \
            '{ print } /^  push:/ { push = 1 } push && /^    paths-ignore:/ { print "      - '"'"'README.md'"'"'"; push = 0 }'
        trigger_mutant pr-other-ignore "on.pull_request.paths-ignore is" \
            '/^[^ ]/ { pr = 0 } /^  pull_request:/ { pr = 1 } pr && /^      - / { print "      - '"'"'doc/**'"'"'"; next } { print }'
        trigger_mutant push-no-ignore "on.push.paths-ignore is missing" \
            '/^  push:/ { push = 1; print; next } push && /^    / { next } /^  [^ ]/ { push = 0 } { print }'
    ) || exit 1

    exported="$tmp/exported"
    mkdir -p "$exported/.github/workflows" "$exported/tests/fixtures"
    # doc/ ships in the export: the copyable workflows below run from its guides.
    cp -a "$ROOT/bin" "$ROOT/lib" "$ROOT/doc" "$exported/" || fail "could not copy bin/lib/doc into exported source tree"
    cp -a "$ROOT/tests/fixtures/tmpcleaner" "$exported/tests/fixtures/" || fail "could not copy tmpcleaner fixture into exported source tree"
    cp "$ROOT/tests/test-deploy-e2e.sh" "$ROOT/tests/fixture-env.sh" "$exported/tests/" || fail "could not copy test-deploy-e2e.sh into exported source tree"
    "$bash_bin" "$exported/tests/test-deploy-e2e.sh"
    exit $?
fi

# Missing makepkg must fail explicitly before setup or deployment.
no_makepkg_bin="$tmp/no-makepkg-bin"
mkdir -p "$no_makepkg_bin"
if (
    env -u SHELLOPTS -u BASHOPTS -u BASH_ENV -u ENV PATH="$no_makepkg_bin" "$bash_bin" "$SCRIPT"
) >|"$tmp/nomakepkg.out" 2>|"$tmp/nomakepkg.err"; then
    fail "test-deploy-e2e succeeded without makepkg"
fi
grep -Fq "test-deploy-e2e requires a real makepkg to generate .SRCINFO" "$tmp/nomakepkg.err" \
    || { cat "$tmp/nomakepkg.err"; fail "missing makepkg did not report the real-makepkg prerequisite"; }

stub="$tmp/bin"
mkdir -p "$stub"
printf '#!/bin/bash\nexit 0\n' > "$stub/gh"
printf '#!/bin/bash\nexit 1\n' > "$stub/gpg"
printf '#!/bin/bash\nexit 1\n' > "$stub/curl"
chmod +x "$stub/gh" "$stub/gpg" "$stub/curl"

repo="$tmp/src"
mkdir -p "$repo"
cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$repo/"
# commit_message differs from the built-in default, so a deploy that ignores it fails the message checks.
cat >> "$repo/aur/aurgen.install.yaml" << EOF

aur_integration:
  aur_repo_dir: $tmp/aur
  auto_push: false
  commit_message: Publish tmpCleaner build {version}
  git_user_name: AURGen Test
  git_user_email: test@example.com
  validate_before_push: false
EOF

# A plain .gitattributes without an aurgen block: the real CLI (errexit, pipefail) must add the block and go on.
printf '* text=auto\n' >| "$repo/.gitattributes"
git -C "$repo" init -q -b master
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" config commit.gpgsign false
git -C "$repo" config tag.gpgsign false
git -C "$repo" add -A
git -C "$repo" commit -q -m init
git -C "$repo" tag v9.8.7
git -C "$repo" remote add origin "https://github.com/eserlxl/tmpCleaner.git"

aur_root="$tmp/aur"
git_pkg="$aur_root/linux-tmpcleaner-git"
release_pkg="$aur_root/linux-tmpcleaner"
for dest in "$git_pkg" "$release_pkg"; do
    git init -q -b master "$dest"
    git -C "$dest" config user.email "test@example.com"
    git -C "$dest" config user.name "AURGen Test"
    git -C "$dest" config commit.gpgsign false
done
upstream="$tmp/upstream.git"
git init -q --bare -b master "$upstream" || exit 1
# A commit is prepared for the AUR only: its SSH URL is served from the local bare repository.
cat > "$stub/aur-ssh" <<'EOF'
#!/bin/bash
cmd="${*: -1}"
# A stalled fetch or push: signal that it started, then hang until the test cancels it.
if [[ -n "${AUR_FAKE_STALL:-}" && "$cmd" == "${AUR_FAKE_STALL_ON:-git-receive-pack}"* ]]; then
    : >"$AUR_FAKE_STALL"
    sleep 30
    exit 1
fi
case "$cmd" in
    "git-receive-pack '/linux-tmpcleaner-git.git'"|"git-upload-pack '/linux-tmpcleaner-git.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
esac
exit 1
EOF
chmod +x "$stub/aur-ssh"
unset GIT_SSH_COMMAND
export GIT_SSH="$stub/aur-ssh" GIT_SSH_VARIANT=simple GIT_ALLOW_PROTOCOL=file:ssh AUR_FAKE_REMOTE="$upstream"
git -C "$git_pkg" remote add origin "ssh://aur@aur.archlinux.org/linux-tmpcleaner-git.git" || exit 1

export PATH="$stub:$PATH"
export XDG_STATE_HOME="$tmp/state"
mkdir -p "$XDG_STATE_HOME"
unset PKGVER
unset PKGREL

if ! (
    cd "$repo" || exit 1
    # A dry run writes aur/dry-run/; deploy needs the real aur/ output.
    "$ROOT/bin/aurgen" -n git
) >"$tmp/git.out" 2>"$tmp/git.err"; then
    fail "aurgen git failed"
fi
if [[ "$(head -1 "$repo/.gitattributes")" != '* text=auto' ]] || ! grep -Fxq '# BEGIN aurgen export-ignore' "$repo/.gitattributes"; then
    fail "aurgen git did not keep the user line and add the export-ignore block" "$repo/.gitattributes"
fi

if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n --dry-run --deploy git
) >"$tmp/deploygit.out" 2>"$tmp/deploygit.err"; then
    fail "aurgen --dry-run --deploy git failed"
fi
if ! grep -F -q "Dry run: nothing was copied" "$tmp/deploygit.out"; then
    fail "deploy dry-run output has no dry-run notice"
fi
if git -C "$git_pkg" rev-parse --verify HEAD >"$tmp/deploygit.head" 2>"$tmp/deploygit.head.err"; then
    fail "--deploy dry-run created a commit"
fi
if (
    # In the scratch repo: a regressed mode check must not act on the caller's checkout.
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n --deploy local
) >"$tmp/local.out" 2>"$tmp/local.err"; then
    fail "--deploy local succeeded"
fi
grep -F -q -- "--deploy is only valid with aur or git" "$tmp/local.err" || fail "--deploy local was not refused by the mode check"

srcinfo="$repo/aur/.SRCINFO"
[[ -f "$srcinfo" ]] || fail "git mode did not write .SRCINFO"
pkgver=$(awk -F ' = ' '/^[[:space:]]*pkgver[[:space:]]*=/ { print $2; exit }' "$srcinfo") || exit 1
pkgrel=$(awk -F ' = ' '/^[[:space:]]*pkgrel[[:space:]]*=/ { print $2; exit }' "$srcinfo") || exit 1
[[ -n "$pkgver" ]] || fail "git mode .SRCINFO has no pkgver"
[[ -n "$pkgrel" ]] || fail "git mode .SRCINFO has no pkgrel"

if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n --dry-run aur-deploy
) >"$tmp/dry.out" 2>"$tmp/dry.err"; then
    fail "aurgen aur-deploy --dry-run failed"
fi
if ! grep -E -q '^(---|\+\+\+) .*PKGBUILD' "$tmp/dry.out"; then
    fail "dry-run output has no PKGBUILD diff header"
fi
if ! grep -F -q "Publish tmpCleaner build ${pkgver}-${pkgrel}" "$tmp/dry.out"; then
    fail "dry-run did not print the commit message"
fi
if grep -F -q "Successfully deployed" "$tmp/dry.out"; then
    fail "dry-run reported a successful deploy"
fi
if grep -F -q "has been committed" "$tmp/dry.out"; then
    fail "dry-run reported a commit"
fi
if ! grep -F -q "Dry run" "$tmp/dry.out"; then
    fail "dry-run output has no dry-run notice"
fi
if git -C "$git_pkg" rev-parse --verify HEAD >"$tmp/dry.head" 2>"$tmp/dry.head.err"; then
    fail "dry-run created a commit"
fi
if [[ -n "$(git -C "$git_pkg" status --porcelain --untracked-files=all)" ]]; then
    fail "dry-run changed files in the AUR clone"
fi

if (
    cd "$repo" || exit 1
    GIT_ALLOW_PROTOCOL=none "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/unverified.out" 2>"$tmp/unverified.err"; then
    fail "first deploy accepted an unreachable origin without a cached ref"
fi
grep -Fqi 'cannot verify ancestry' "$tmp/unverified.err" || fail "first deploy did not report the unverified origin"
[[ ! -e "$git_pkg/PKGBUILD" && ! -e "$git_pkg/.SRCINFO" ]] || fail "unverified first deploy copied files"
if git -C "$git_pkg" rev-parse --verify --quiet HEAD >/dev/null; then
    fail "unverified first deploy committed"
fi

if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/deploy.out" 2>"$tmp/deploy.err"; then
    fail "aurgen aur-deploy failed"
fi

msg=$(git -C "$git_pkg" log -1 --format=%s) || fail "no commit in linux-tmpcleaner-git"
# Tag v9.8.7 above; the message must carry that version, not one read from .SRCINFO.
[[ "$msg" == *'9.8.7-1'* ]] || fail "commit message [$msg] does not contain 9.8.7-1"
git -C "$git_pkg" show HEAD:PKGBUILD | grep -qx 'pkgname=linux-tmpcleaner-git' || fail "committed PKGBUILD is not the -git package"

if git -C "$release_pkg" rev-parse --verify HEAD >"$tmp/release.head" 2>"$tmp/release.err"; then
    fail "linux-tmpcleaner received a commit"
fi

# A hand-edited PKGBUILD: dry-run leaves aur/.SRCINFO byte-identical, then
# aur-deploy publishes that pkgrel in the clone and in the commit subject.
cp "$srcinfo" "$tmp/srcinfo.hand" || exit 1
awk 'BEGIN{done=0} /^[[:space:]]*pkgrel[[:space:]]*=/ && !done {print "pkgrel=2"; done=1; next} {print}' \
    "$repo/aur/PKGBUILD" > "$tmp/PKGBUILD.hand" || exit 1
cp "$tmp/PKGBUILD.hand" "$repo/aur/PKGBUILD" || exit 1
grep -qx 'pkgrel=2' "$repo/aur/PKGBUILD" || fail "hand edit did not set pkgrel=2"
# The renamed pkgbase has an empty clone. The pkgname still points to the populated clone.
printf '\npkgbase=linux-tmpcleaner\n' >> "$repo/aur/PKGBUILD"
if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n --dry-run aur-deploy
) >"$tmp/handdry.out" 2>"$tmp/handdry.err"; then
    fail "hand-edit dry-run deploy failed"
fi
cmp -s "$tmp/srcinfo.hand" "$srcinfo" || fail "dry-run deploy changed aur/.SRCINFO"
if grep -F -q "Regenerated .SRCINFO" "$tmp/handdry.out"; then
    fail "hand-edit dry-run regenerated .SRCINFO"
fi
# The preview is what a real run would publish: the regenerated pkgrel, not the stale one.
grep -E -q 'Publish tmpCleaner build [^ ]+-2$' "$tmp/handdry.out" || fail "hand-edit dry-run did not preview the regenerated pkgrel"
grep -F -q ".SRCINFO would be regenerated" "$tmp/handdry.out" || fail "hand-edit dry-run did not say .SRCINFO would be regenerated"
grep -Fxq "[aur-integration] Deploying to AUR repository: $release_pkg" "$tmp/handdry.out" || fail "preview selected the wrong clone after a pkgbase rename"
grep -Fxq 'new file: .SRCINFO' "$tmp/handdry.out" || fail "preview did not diff against the empty clone"
grep -Fxq '+pkgbase = linux-tmpcleaner' "$tmp/handdry.out" || fail "preview diff omitted the regenerated pkgbase"
cp "$tmp/PKGBUILD.hand" "$repo/aur/PKGBUILD" || exit 1
# An exported AUR_PREVIEW_SRCINFO (the stale pkgrel=1 copy) must not reach a real deploy.
if ! (
    cd "$repo" || exit 1
    AUR_PREVIEW_SRCINFO="$tmp/srcinfo.hand" "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/hand.out" 2>"$tmp/hand.err"; then
    fail "hand-edit aur-deploy failed"
fi
hand_rel=$(awk -F ' = ' '/^[[:space:]]*pkgrel[[:space:]]*=/ { print $2; exit }' "$git_pkg/.SRCINFO") || exit 1
[[ "$hand_rel" == "2" ]] || fail "clone .SRCINFO pkgrel is [$hand_rel], expected 2"
hand_ver=$(awk -F ' = ' '/^[[:space:]]*pkgver[[:space:]]*=/ { print $2; exit }' "$git_pkg/.SRCINFO") || exit 1
[[ -n "$hand_ver" ]] || fail "clone .SRCINFO has no pkgver after hand-edit deploy"
hand_msg=$(git -C "$git_pkg" log -1 --format=%s) || fail "no commit after hand-edit deploy"
[[ "$hand_msg" == "Publish tmpCleaner build ${hand_ver}-${hand_rel}" ]] || fail "commit message [$hand_msg] is not Publish tmpCleaner build ${hand_ver}-${hand_rel}"
grep -F -q "Regenerated .SRCINFO" "$tmp/hand.out" || fail "hand-edit deploy did not log .SRCINFO regeneration"

# --message replaces commit_message for one real commit, with its placeholders expanded; the next
# deploy commits the configured template again. %B shows a message split over several paragraphs.
# Usage: check_deploy_message <name> <expected-message> [aurgen-option...]
check_deploy_message() {
    local name="$1" expect="$2" head_before parent got
    shift 2
    head_before=$(git -C "$git_pkg" rev-parse HEAD) || exit 1
    printf '# %s\n' "$name" >> "$repo/aur/PKGBUILD" || exit 1
    if ! (
        cd "$repo" || exit 1
        "$ROOT/bin/aurgen" -n "$@" aur-deploy
    ) >"$tmp/$name.out" 2>"$tmp/$name.err"; then
        cat "$tmp/$name.err"
        fail "$name: aur-deploy failed"
    fi
    parent=$(git -C "$git_pkg" rev-parse --verify --quiet HEAD^) || fail "$name: the deploy commit has no parent"
    [[ "$parent" == "$head_before" ]] || fail "$name: aur-deploy did not add exactly one commit"
    got=$(git -C "$git_pkg" show HEAD:PKGBUILD) || exit 1
    grep -Fxq "# $name" <<< "$got" || fail "$name: aur-deploy did not commit the PKGBUILD change"
    got=$(git -C "$git_pkg" log -1 --format=%B) || exit 1
    [[ "$got" == "$expect" ]] || fail "$name: commit message is [$got], expected [$expect]"
    cmp -s "$tmp/config.message" "$repo/aur/aurgen.install.yaml" || fail "$name: aur-deploy changed the config file"
}
cp "$repo/aur/aurgen.install.yaml" "$tmp/config.message" || exit 1
check_deploy_message message-override "Rebuild linux-tmpcleaner-git for libfoo 3 (${hand_ver}-${hand_rel}, ${hand_ver} rel ${hand_rel})" \
    --message 'Rebuild {pkgname} for libfoo 3 ({version}, {pkgver} rel {pkgrel})'
check_deploy_message message-template "Publish tmpCleaner build ${hand_ver}-${hand_rel}"

# A .SRCINFO with pkgver removed is stale. aur-deploy rewrites it from the
# PKGBUILD before copying, so that file is not committed and pkgver is not reported missing.
before=$(git -C "$git_pkg" rev-parse HEAD) || exit 1
cp "$srcinfo" "$tmp/srcinfo.good" || exit 1
grep -E -v '^[[:space:]]*pkgver[[:space:]]*=' "$srcinfo" > "$tmp/srcinfo.nopkgver" || exit 1
cp "$tmp/srcinfo.nopkgver" "$srcinfo" || exit 1
if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/bad.out" 2>"$tmp/bad.err"; then
    fail "deploy did not regenerate .SRCINFO from the PKGBUILD"
fi
if grep -F -q ".SRCINFO has no pkgver" "$tmp/bad.err"; then
    fail "stale .SRCINFO was still missing pkgver after regeneration"
fi
after=$(git -C "$git_pkg" rev-parse HEAD) || exit 1
[[ "$before" == "$after" ]] || fail "restoring .SRCINFO from an unchanged PKGBUILD still committed"
cmp -s "$tmp/srcinfo.good" "$srcinfo" || fail "regenerated .SRCINFO does not match the previous PKGBUILD output"
cp "$tmp/srcinfo.good" "$srcinfo" || exit 1

# makepkg cannot read a broken PKGBUILD: deploy stops, commits nothing, and keeps the old .SRCINFO.
cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.good" || exit 1
printf 'pkgname=(\n' >> "$repo/aur/PKGBUILD"
if (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n --dry-run aur-deploy
) >"$tmp/brokendry.out" 2>"$tmp/brokendry.err"; then
    fail "preview with a broken PKGBUILD succeeded"
fi
grep -Fq 'Could not regenerate .SRCINFO' "$tmp/brokendry.err" || fail "broken preview did not report the regeneration failure"
cmp -s "$tmp/srcinfo.good" "$srcinfo" || fail "broken preview changed aur/.SRCINFO"
if grep -Eq 'Dry run: nothing was copied|Successfully deployed' "$tmp/brokendry.out"; then
    fail "broken preview reported success"
fi
if compgen -G "$tmp/aurgen-srcinfo.*" >/dev/null; then
    fail "preview left temporary metadata behind"
fi
if (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/broken.out" 2>"$tmp/broken.err"; then
    fail "deploy with a broken PKGBUILD succeeded"
fi
grep -F -q "Could not regenerate .SRCINFO" "$tmp/broken.err" || fail "broken PKGBUILD did not name the regeneration failure"
cmp -s "$tmp/srcinfo.good" "$srcinfo" || fail "a failed regeneration did not keep the previous .SRCINFO"
[[ "$(git -C "$git_pkg" rev-parse HEAD)" == "$after" ]] || fail "a failed regeneration still committed"
cp "$tmp/PKGBUILD.good" "$repo/aur/PKGBUILD" || exit 1

# A co-maintainer pushes to the AUR from a second clone; ours is now behind.
other="$tmp/other"
{
    git -C "$git_pkg" push -q -u origin master &&
    git clone -q "$upstream" "$other" &&
    git -C "$other" config user.email "co@example.com" &&
    git -C "$other" config user.name "Co Maintainer" &&
    git -C "$other" config commit.gpgsign false &&
    printf 'co-maintainer note\n' > "$other/NOTES" &&
    git -C "$other" add NOTES &&
    git -C "$other" commit -q -m "Co-maintainer update" &&
    git -C "$other" push -q origin master
} 2>"$tmp/upstream.err" || { cat "$tmp/upstream.err"; fail "upstream setup failed"; }
# A changed PKGBUILD: a deploy that copied it would dirty the clone.
printf '# local change\n' >> "$repo/aur/PKGBUILD"
cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.behind" || exit 1
# A new pkgrel makes the regenerated .SRCINFO differ; the refused deploy must not save it.
sed -i 's/^pkgrel=.*/pkgrel=3/' "$repo/aur/PKGBUILD" || exit 1
grep -qx 'pkgrel=3' "$repo/aur/PKGBUILD" || fail "behind setup did not set pkgrel=3"
cp "$srcinfo" "$tmp/srcinfo.behind" || exit 1
before=$(git -C "$git_pkg" rev-parse HEAD) || exit 1
if (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/behind.out" 2>"$tmp/behind.err"; then
    fail "deploy from a clone behind origin succeeded"
fi
grep -F -q "AUR clone $git_pkg is behind origin; run git -C $(printf '%q' "$git_pkg") pull --ff-only, then run aurgen git, compare the versions with aurgen aur-status, then run aurgen aur-deploy" "$tmp/behind.err" \
    || { cat "$tmp/behind.err"; fail "behind clone was not refused with the pull hint"; }
after=$(git -C "$git_pkg" rev-parse HEAD) || exit 1
[[ "$before" == "$after" ]] || fail "behind clone still committed"
[[ -z "$(git -C "$git_pkg" status --porcelain --untracked-files=all)" ]] || fail "behind clone worktree was changed"
cmp -s "$tmp/srcinfo.behind" "$srcinfo" || fail "a refused deploy replaced aur/.SRCINFO with the metadata it refused"
if compgen -G "$srcinfo.*" >/dev/null; then
    fail "a refused deploy left a temporary .SRCINFO behind"
fi
cp "$tmp/PKGBUILD.behind" "$repo/aur/PKGBUILD" || exit 1

# Once pulled, the clone deploys on top of origin.
git -C "$git_pkg" pull -q --ff-only 2>"$tmp/pull.err" || { cat "$tmp/pull.err"; fail "pull --ff-only failed"; }
if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/uptodate.out" 2>"$tmp/uptodate.err"; then
    cat "$tmp/uptodate.err"
    fail "deploy from an up-to-date clone failed"
fi
git -C "$git_pkg" merge-base --is-ancestor origin/master HEAD || fail "up-to-date deploy did not build on origin"
git -C "$git_pkg" show HEAD:PKGBUILD | grep -qx '# local change' || fail "up-to-date deploy did not commit the PKGBUILD"
if grep -F -q "Cannot fetch origin" "$tmp/uptodate.out"; then
    fail "up-to-date deploy warned about fetch"
fi

# An auto-push that stalls after the commit: aur/.SRCINFO is saved before SSH starts, and a
# cancelled push leaves it in step with the committed clone and no temporary file behind.
config="$repo/aur/aurgen.install.yaml"
cp "$config" "$tmp/config.stall" || exit 1
cp "$repo/aur/PKGBUILD" "$tmp/PKGBUILD.stall" || exit 1
sed -i 's/^  auto_push: false$/  auto_push: true/' "$config" || exit 1
grep -qx '  auto_push: true' "$config" || fail "stall setup did not enable auto_push"
sed -i 's/^pkgrel=.*/pkgrel=4/' "$repo/aur/PKGBUILD" || exit 1
grep -qx 'pkgrel=4' "$repo/aur/PKGBUILD" || fail "stall setup did not set pkgrel=4"
stall="$tmp/ssh-stalled"
# Start aur-deploy with the SSH stub hanging on <git-upload-pack|git-receive-pack> and wait
# until it does. Its own process group lets the cancel reach git and the stub, as a terminal would.
# Usage: start_stalled_deploy <ssh-command>
start_stalled_deploy() {
    rm -f -- "$stall"
    (
        cd "$repo" || exit 1
        AUR_FAKE_STALL="$stall" AUR_FAKE_STALL_ON="$1" exec setsid "$ROOT/bin/aurgen" -n aur-deploy
    ) >"$tmp/stall.out" 2>"$tmp/stall.err" &
    stall_pid=$!
    for (( i = 0; i < 300; i++ )); do
        [[ -e "$stall" ]] && return 0
        kill -0 "$stall_pid" 2>/dev/null || break
        sleep 0.1
    done
    cat "$tmp/stall.err"
    stall_fail "aur-deploy never reached $1"
}
# A failure before the cancel must not leave the stalled deploy writing into the removed tree.
stall_fail() {
    kill -KILL -- "-$stall_pid" 2>/dev/null
    wait "$stall_pid" 2>/dev/null
    fail "$@"
}
cancel_stalled_deploy() {
    kill -TERM -- "-$stall_pid" || fail "could not cancel the stalled deploy"
    local status=0
    wait "$stall_pid" || status=$?
    (( status != 0 )) || fail "a cancelled deploy reported success"
}

# Cancelled while fetching, before the commit: aur/.SRCINFO keeps its contents.
cp "$srcinfo" "$tmp/srcinfo.fetch" || exit 1
before=$(git -C "$git_pkg" rev-parse HEAD) || exit 1
start_stalled_deploy git-upload-pack
compgen -G "$srcinfo.*" >/dev/null || stall_fail "the stalled fetch ran without the temporary .SRCINFO"
cancel_stalled_deploy
cmp -s "$tmp/srcinfo.fetch" "$srcinfo" || fail "a deploy cancelled before its commit replaced aur/.SRCINFO"
if compgen -G "$srcinfo.*" >/dev/null; then
    fail "a deploy cancelled while fetching left a temporary .SRCINFO behind"
fi
[[ "$(git -C "$git_pkg" rev-parse HEAD)" == "$before" ]] || fail "a deploy cancelled while fetching committed"

# Cancelled while pushing, after the commit.
start_stalled_deploy git-receive-pack
git -C "$git_pkg" show HEAD:.SRCINFO >"$tmp/stall.committed" || stall_fail "stalled deploy did not commit"
grep -Eq '^[[:space:]]*pkgrel = 4$' "$tmp/stall.committed" || stall_fail "stalled deploy did not commit the pkgrel=4 metadata"
cmp -s "$tmp/stall.committed" "$srcinfo" || stall_fail "aur/.SRCINFO was not saved before the push started"
cancel_stalled_deploy
cmp -s "$tmp/stall.committed" "$srcinfo" || fail "a cancelled push left aur/.SRCINFO behind the committed clone"
if compgen -G "$srcinfo.*" >/dev/null; then
    fail "a cancelled push left a temporary .SRCINFO behind"
fi
cp "$tmp/config.stall" "$config" || exit 1
cp "$tmp/PKGBUILD.stall" "$repo/aur/PKGBUILD" || exit 1

# Offline: the fetch fails, a warning is printed, and the deploy goes on.
# The origin URL stays the AUR one; a local path there is no longer an accepted destination.
export AUR_FAKE_REMOTE="$tmp/missing.git"
printf '# offline change\n' >> "$repo/aur/PKGBUILD"
if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n aur-deploy
) >"$tmp/offline.out" 2>"$tmp/offline.err"; then
    cat "$tmp/offline.err"
    fail "deploy with a failing fetch was refused"
fi
grep -F -q "Cannot fetch origin in $git_pkg" "$tmp/offline.out" || { cat "$tmp/offline.out"; fail "failing fetch did not warn"; }
git -C "$git_pkg" show HEAD:PKGBUILD | grep -qx '# offline change' || fail "offline deploy did not commit the PKGBUILD"

# Bring origin back empty. A broken configured upstream must still block deployment.
git init -q --bare -b master "$tmp/missing.git" || exit 1
before=$(git -C "$git_pkg" rev-parse HEAD) || exit 1
git -C "$git_pkg" update-ref refs/remotes/origin/tracked "$before" || exit 1
git -C "$git_pkg" branch --set-upstream-to=origin/tracked >/dev/null || exit 1
missing_oid=$(git -C "$git_pkg" hash-object --stdin <<< 'missing upstream object') || exit 1
printf '# unverified change\n' >> "$repo/aur/PKGBUILD"
for bad_tip in "$missing_oid" 'unreadable ref'; do
    printf '%s\n' "$bad_tip" >| "$git_pkg/.git/refs/remotes/origin/tracked" || exit 1
    if (
        cd "$repo" || exit 1
        "$ROOT/bin/aurgen" -n aur-deploy
    ) >|"$tmp/unverified.out" 2>|"$tmp/unverified.err"; then
        fail "deploy accepted a broken tracking ref containing $bad_tip"
    fi
    grep -Fqi 'cannot verify ancestry' "$tmp/unverified.err" || fail "deploy did not report the broken tracking ref"
    [[ "$(git -C "$git_pkg" rev-parse HEAD)" == "$before" ]] || fail "unverified deploy created a commit"
    git -C "$git_pkg" diff --quiet HEAD -- || fail "unverified deploy changed files in the clone"
done

# The copyable workflows of the guides, run as pasted into a plain shell. A failed aur or git
# generation restores the previous aur/ files, here those of the sibling package, so a workflow
# that still started a standalone aur-deploy would publish the sibling. A failed generation must
# leave both AUR remotes unchanged and never start aur-deploy; a successful one publishes the
# intended package. Each case: <doc>|<heading>|<bash block count>|<intended package>.
wf_cases=(
    "doc/AUR-INTEGRATION.md|### Alternative: One-Step Deployment|2|testpkg"
    "doc/AUR-INTEGRATION.md|### VCS (\`-git\`) Package Workflow|1|testpkg-git"
    "doc/AUR-QUICK-REFERENCE.md|### Complete AUR Release|1|testpkg"
    "doc/AUR-QUICK-REFERENCE.md|### Git Package|1|testpkg-git"
    "doc/USAGE.md|### Basic Package Development|1|testpkg"
    "doc/USAGE.md|### Git-based Package|1|testpkg-git"
    "doc/USAGE.md|### Release to the AUR|2|testpkg"
)
(
    wf="$tmp/wf"
    wf_bin="$wf/bin"
    mkdir -p "$wf_bin" "$wf/blocks" || exit 1
    unset GIT_SSH GIT_SSH_COMMAND GIT_SSH_VARIANT AUR_FAKE_STALL AUR_FAKE_STALL_ON AURGEN_JSON
    export GIT_ALLOW_PROTOCOL=file:ssh GIT_TERMINAL_PROMPT=0 AURGEN_NON_INTERACTIVE=1
    export GPG_KEY_ID='0123456789ABCDEF0123456789ABCDEF01234567'
    export WF_LOG="$wf/aurgen.log" WF_AURGEN="$ROOT/bin/aurgen"
    export AUR_FAKE_REMOTE="$wf/aur-testpkg.git" AUR_FAKE_REMOTE_GIT="$wf/aur-testpkg-git.git"
    # A first-time init clones the https URL; pushes go to the ssh push URL, served by the ssh stub.
    export GIT_CONFIG_GLOBAL="$wf/gitconfig"
    git config --global "url.$AUR_FAKE_REMOTE.insteadOf" "https://aur.archlinux.org/testpkg.git" || exit 1
    git config --global "url.$AUR_FAKE_REMOTE_GIT.insteadOf" "https://aur.archlinux.org/testpkg-git.git" || exit 1

    # gh answers like a repository without releases; gpg writes a stub signature.
    cat > "$wf_bin/gh" <<'EOF'
#!/bin/bash
case "$1 $2" in
    "auth status"|"release upload"|"release create") exit 0 ;;
esac
exit 1
EOF
    cat > "$wf_bin/gpg" <<'EOF'
#!/bin/bash
[[ "$*" != *--list-secret-keys* ]] || exit 1
args=("$@")
for (( i = 0; i < ${#args[@]}; i++ )); do
    [[ "${args[i]}" == --output ]] && printf 'sig\n' > "${args[i + 1]}"
done
exit 0
EOF
    cat > "$wf_bin/updpkgsums" <<'EOF'
#!/bin/bash
sed -i "s/^b2sums=.*/b2sums=('deadbeef' 'SKIP')/" PKGBUILD
EOF
    # The real makepkg writes .SRCINFO, except in a generation the aurgen stub marked as failing.
    # The stub signature cannot pass --verifysource.
    cat > "$wf_bin/makepkg" <<EOF
#!/bin/bash
[[ " \$* " != *" --verifysource "* ]] || exit 0
[[ -z "\${WF_FAIL_SRCINFO:-}" || " \$* " != *" --printsrcinfo "* ]] || exit 1
exec $(printf '%q' "$(command -v makepkg)") "\$@"
EOF
    printf '#!/bin/bash\n[[ " $* " != *" -w "* ]] || printf "\\n404"\nexit 22\n' > "$wf_bin/curl"
    # aur requires jq, which only reads AUR RPC answers; the curl stub answers none, so a host
    # without jq still runs these rows.
    printf '#!/bin/bash\nexit 1\n' > "$wf_bin/jq"
    cat > "$wf_bin/ssh" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == -G ]]; then
    host="${*: -1}"
    printf 'hostname %s\n' "${host#*@}"
    exit 0
fi
cmd="${*: -1}"
case "$cmd" in
    "git-upload-pack '/testpkg.git'"|"git-receive-pack '/testpkg.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE" ;;
    "git-upload-pack '/testpkg-git.git'"|"git-receive-pack '/testpkg-git.git'") exec "${cmd%% *}" "$AUR_FAKE_REMOTE_GIT" ;;
esac
exit 1
EOF
    # The aurgen a pasted workflow runs: it logs each call, never builds or installs (local), and
    # under WF_FAIL_GENERATION makes the aur and git generations fail after aur/ was cleaned.
    cat > "$wf_bin/aurgen" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$WF_LOG"
mode=
for arg in "$@"; do
    [[ "$arg" == -* ]] || { mode="$arg"; break; }
done
case "$mode" in
    local) exit 0 ;;
    aur|git) [[ -z "${WF_FAIL_GENERATION:-}" ]] || export WF_FAIL_SRCINFO=1 ;;
esac
exec "$WF_AURGEN" -n --no-wait "$@" </dev/null
EOF
    chmod +x "$wf_bin"/* || exit 1
    export PATH="$wf_bin:$PATH"

    # A tagged project whose GitHub URL is served by a local bare repository.
    wf_repo="$wf/project"
    git init -q --bare "$wf/github.git" || exit 1
    git -C "$wf" init -q -b master project || exit 1
    git -C "$wf_repo" config user.email "t@example.com"
    git -C "$wf_repo" config user.name "t"
    git -C "$wf_repo" remote add origin "https://github.com/testuser/testpkg.git"
    git -C "$wf_repo" config "url.$wf/github.git.insteadOf" "https://github.com/testuser/testpkg.git"
    printf 'all:\n\t@true\ncheck:\n\t@true\n' > "$wf_repo/Makefile"
    printf 'demo package\n' > "$wf_repo/README.md"
    printf '1.0.0\n' > "$wf_repo/VERSION"
    git -C "$wf_repo" add Makefile README.md VERSION
    git -C "$wf_repo" commit -q -m init
    git -C "$wf_repo" tag -a v1.0.0 -m v1.0.0
    git -C "$wf_repo" push -q origin master refs/tags/v1.0.0 || exit 1
    mkdir -p "$wf_repo/aur"
    # An empty, untracked directory of the project: aurgen resolves the Git root from there, and a
    # pasted workflow must resolve every path it reads the same way.
    wf_sub="$wf_repo/src/nested"
    mkdir -p "$wf_sub" || exit 1
    cat > "$wf_repo/aur/aurgen.install.yaml" <<EOF
package:
  name: testpkg
  description: demo package
aur_integration:
  aur_repo_dir: $wf/clones
  auto_push: true
  validate_before_push: false
  git_user_name: AURGen Test
  git_user_email: test@example.com
EOF

    wf_fail() {
        echo "$1"
        local name
        for name in sibling fail ok sub base fix rec1 rec2 rec3; do
            [[ -f "$wf/$name.out" ]] && { echo "--- workflow $name stdout ---"; cat "$wf/$name.out"; }
            [[ -f "$wf/$name.err" ]] && { echo "--- workflow $name stderr ---"; cat "$wf/$name.err"; }
        done
        [[ -f "$WF_LOG" ]] && { echo "--- aurgen calls ---"; cat "$WF_LOG"; }
        exit 1
    }
    # Write the fenced bash blocks under <heading> of <doc>, up to the next heading, to
    # <prefix>-<n>.sh and print their number. A '#' line inside a fence is a comment, not a heading.
    wf_blocks() {
        awk -v heading="$2" -v prefix="$3" '
            /^[[:space:]]*```/ {
                if (infence) { infence = 0; if (file != "") close(file); file = "" }
                else { infence = 1; if (inside && /```(bash|sh)[[:space:]]*$/) file = sprintf("%s-%d.sh", prefix, ++n) }
                next
            }
            infence { if (file != "") print > file; next }
            /^#/ { inside = ($0 == heading) }
            END { print n + 0 }
        ' "$1"
    }
    # The refs of both AUR remotes.
    wf_remotes() {
        git -C "$AUR_FAKE_REMOTE" for-each-ref --format='testpkg %(refname) %(objectname)' || return 1
        git -C "$AUR_FAKE_REMOTE_GIT" for-each-ref --format='testpkg-git %(refname) %(objectname)'
    }
    wf_pkgbase() {
        awk -F ' = ' '/^pkgbase = / { print $2; exit }' "$wf_repo/aur/.SRCINFO" 2>/dev/null
    }
    # Empty AUR remotes and no clones, with aur/ generated for the sibling package by <mode>.
    wf_reset() {
        rm -rf "$wf/clones" "$AUR_FAKE_REMOTE" "$AUR_FAKE_REMOTE_GIT" || return 1
        git init -q --bare -b master "$AUR_FAKE_REMOTE" || return 1
        git init -q --bare -b master "$AUR_FAKE_REMOTE_GIT" || return 1
        (cd "$wf_repo" && aurgen "$1") >|"$wf/sibling.out" 2>|"$wf/sibling.err"
    }
    # Run <block> as pasted into a shell: no errexit, so each line runs after the one before.
    # WF_CWD names the directory it is pasted in (default: the project root).
    wf_paste() {
        : >| "$WF_LOG"
        (cd "${WF_CWD:-$wf_repo}" && bash --noprofile --norc "$1") >|"$wf/$2.out" 2>|"$wf/$2.err"
    }
    # Succeed when the last workflow called aurgen with mode <mode>.
    wf_called() {
        awk -v want="$1" '{ for (i = 1; i <= NF; i++) if ($i !~ /^-/) { if ($i == want) found = 1; break } } END { exit !found }' "$WF_LOG"
    }

    ran=0
    for wf_case in "${wf_cases[@]}"; do
        IFS='|' read -r doc heading want_blocks intended <<< "$wf_case"
        if [[ ! -f "$ROOT/$doc" ]]; then
            printf 'SKIP: %s absent (trimmed source tree), %s workflow rows not run\n' "$doc" "$heading"
            continue
        fi
        if [[ "$intended" == testpkg-git ]]; then
            sibling=testpkg sibling_mode=aur intended_remote="$AUR_FAKE_REMOTE_GIT" sibling_remote="$AUR_FAKE_REMOTE"
        else
            sibling=testpkg-git sibling_mode=git intended_remote="$AUR_FAKE_REMOTE" sibling_remote="$AUR_FAKE_REMOTE_GIT"
        fi
        prefix="$wf/blocks/$(( ++ran ))"
        count=$(wf_blocks "$ROOT/$doc" "$heading" "$prefix") || exit 1
        [[ "$count" == "$want_blocks" ]] \
            || wf_fail "$doc: '$heading' has $count bash block(s), expected $want_blocks"
        for (( n = 1; n <= count; n++ )); do
            block="$prefix-$n.sh"
            label="$doc '$heading' block $n"
            wf_reset "$sibling_mode" || wf_fail "$label: aurgen $sibling_mode could not prepare the sibling output"
            [[ "$(wf_pkgbase)" == "$sibling" ]] || wf_fail "$label: aur/.SRCINFO does not name $sibling before the workflow"
            remotes_before=$(wf_remotes) || exit 1

            if WF_FAIL_GENERATION=1 wf_paste "$block" fail; then
                wf_fail "$label: a failed generation returned 0"
            fi
            { wf_called aur || wf_called git; } || wf_fail "$label: the workflow ran no aur or git generation"
            # The restored sibling output is what a standalone deploy would have published.
            grep -Fq 'failed before finishing packaging files; restored previous PKGBUILD/.SRCINFO state' "$wf/fail.out" \
                || wf_fail "$label: the generation did not fail after aur/ was cleaned"
            [[ "$(wf_pkgbase)" == "$sibling" ]] || wf_fail "$label: the failed generation did not restore the $sibling output"
            ! wf_called aur-deploy || wf_fail "$label: a failed generation still started aur-deploy"
            [[ "$(wf_remotes)" == "$remotes_before" ]] || wf_fail "$label: a failed generation changed an AUR remote"

            wf_paste "$block" ok || wf_fail "$label: the successful workflow returned nonzero"
            [[ "$(wf_pkgbase)" == "$intended" ]] || wf_fail "$label: the workflow did not generate $intended"
            published=$(git -C "$intended_remote" show master:PKGBUILD 2>/dev/null)
            grep -qx "pkgname=$intended" <<< "$published" || wf_fail "$label: the workflow did not publish $intended"
            [[ -z "$(git -C "$sibling_remote" for-each-ref)" ]] || wf_fail "$label: the workflow published $sibling"

            # The same workflow pasted in a subdirectory of the project publishes the same package.
            wf_reset "$sibling_mode" || wf_fail "$label: aurgen $sibling_mode could not prepare the sibling output"
            WF_CWD="$wf_sub" wf_paste "$block" sub || wf_fail "$label: the workflow returned nonzero from a subdirectory"
            [[ "$(wf_pkgbase)" == "$intended" ]] || wf_fail "$label: the workflow did not generate $intended from a subdirectory"
            published=$(git -C "$intended_remote" show master:PKGBUILD 2>/dev/null)
            grep -qx "pkgname=$intended" <<< "$published" \
                || wf_fail "$label: the workflow did not publish $intended from a subdirectory"
            [[ -z "$(git -C "$sibling_remote" for-each-ref)" ]] || wf_fail "$label: the workflow published $sibling from a subdirectory"
        done
    done

    # The synopsis block of the USAGE.md Quick Start cannot be run whole (it holds
    # 'aurgen [options] <mode>'), so check it statically: pasted into a shell, no deployment in it
    # may follow an aur or git generation whose line does not end in '&&'.
    if [[ -f "$ROOT/doc/USAGE.md" ]]; then
        label="doc/USAGE.md '## Quick Start'"
        prefix="$wf/blocks/quick-start"
        count=$(wf_blocks "$ROOT/doc/USAGE.md" "## Quick Start" "$prefix") || exit 1
        [[ "$count" == 1 ]] || wf_fail "$label: '## Quick Start' has $count bash block(s), expected 1"
        unguarded=
        while IFS= read -r line; do
            line="${line%%#*}"
            read -r -a words <<< "$line"
            [[ "${words[0]:-}" == aurgen ]] || continue
            mode=
            for word in "${words[@]:1}"; do
                [[ "$word" == -* ]] || { mode="$word"; break; }
            done
            if [[ "$mode" == aur-deploy || " ${words[*]} " == *" --deploy "* ]]; then
                [[ -z "$unguarded" ]] || wf_fail "$label: '$line' deploys after the unguarded '$unguarded'"
            fi
            if [[ "$mode" == aur || "$mode" == git ]] && [[ "${words[-1]}" != '&&' ]]; then
                unguarded="$line"
            fi
        done < "$prefix-1.sh"
    else
        printf 'SKIP: doc/USAGE.md absent (trimmed source tree), Quick Start guard row not run\n'
    fi

    # The standalone aur-deploy of USAGE.md stays for a maintainer who reviews and hand-edits aur/
    # after a successful generation: it publishes those edits, which a regenerating --deploy aur
    # would drop.
    if [[ -f "$ROOT/doc/USAGE.md" ]]; then
        label="doc/USAGE.md '### Deploying Reviewed Edits' aur-deploy"
        prefix="$wf/blocks/reviewed-edits"
        count=$(wf_blocks "$ROOT/doc/USAGE.md" "### Deploying Reviewed Edits" "$prefix") || exit 1
        [[ "$count" == 1 ]] || wf_fail "$label: '### Deploying Reviewed Edits' has $count bash block(s), expected 1"
        deploy_line=$(grep -E '^aurgen aur-deploy[[:space:]]+#' "$prefix-1.sh") \
            || wf_fail "$label: the guide no longer lists a standalone aurgen aur-deploy"
        [[ "$(grep -c '^aurgen ' "$prefix-1.sh")" == 1 ]] \
            || wf_fail "$label: the standalone aurgen aur-deploy shares its block with another aurgen command"
        grep -Fq 'only after aur or git exited 0' <<< "$deploy_line" \
            || wf_fail "$label: the standalone aurgen aur-deploy does not name its successful-generation prerequisite"
        printf '%s\n' "$deploy_line" > "$prefix-deploy.sh" || exit 1
        wf_reset aur || wf_fail "$label: aurgen aur could not prepare the release output"
        [[ "$(wf_pkgbase)" == testpkg ]] || wf_fail "$label: aur/.SRCINFO does not name testpkg"
        printf '# Reviewed and hand-edited by the maintainer.\n' >> "$wf_repo/aur/PKGBUILD" || exit 1
        wf_paste "$prefix-deploy.sh" ok
        wf_called aur-deploy || wf_fail "$label: the Quick Start line did not run aur-deploy"
        ! { wf_called aur || wf_called git; } || wf_fail "$label: the standalone deploy regenerated aur/"
        published=$(git -C "$AUR_FAKE_REMOTE" show master:PKGBUILD 2>/dev/null)
        grep -qx 'pkgname=testpkg' <<< "$published" || wf_fail "$label: aur-deploy did not publish testpkg"
        grep -Fqx '# Reviewed and hand-edited by the maintainer.' <<< "$published" \
            || wf_fail "$label: aur-deploy did not publish the hand edit in aur/PKGBUILD"
        [[ -z "$(git -C "$AUR_FAKE_REMOTE_GIT" for-each-ref)" ]] || wf_fail "$label: aur-deploy published testpkg-git"
    else
        printf 'SKIP: doc/USAGE.md absent (trimmed source tree), Quick Start aur-deploy row not run\n'
    fi

    # A hand-written PKGBUILD.0 (no stamp) with an explicit release pkgbase: Git mode renames
    # pkgname but keeps that line, and aur-deploy follows the regenerated pkgbase into the release
    # clone. Every documented VCS workflow must stop at its package-base check and publish nothing;
    # the documented correction then deploys the VCS recipe to its own clone only.
    if [[ -f "$ROOT/doc/USAGE.md" ]]; then
        fix_prefix="$wf/blocks/release-base-fix"
        count=$(wf_blocks "$ROOT/doc/USAGE.md" "#### Correcting a Release Package Base" "$fix_prefix") || exit 1
        [[ "$count" == 1 ]] \
            || wf_fail "doc/USAGE.md: '#### Correcting a Release Package Base' has $count bash block(s), expected 1"
        for wf_case in "${wf_cases[@]}"; do
            IFS='|' read -r doc heading want_blocks intended <<< "$wf_case"
            [[ "$intended" == testpkg-git && -f "$ROOT/$doc" ]] || continue
            prefix="$wf/blocks/release-base-$(( ++ran ))"
            count=$(wf_blocks "$ROOT/$doc" "$heading" "$prefix") || exit 1
            for (( n = 1; n <= count; n++ )); do
                # Pasted at the project root and in a subdirectory of it.
                for wf_cwd in "$wf_repo" "$wf_sub"; do
                    block="$prefix-$n.sh"
                    label="$doc '$heading' block $n with a release pkgbase, pasted in $wf_cwd"
                    rm -f "$wf_repo/aur/PKGBUILD.0" "$wf_repo/aur/.PKGBUILD.0.stamp" || exit 1
                    wf_reset aur || wf_fail "$label: aurgen aur could not prepare the release output"
                    awk '/^pkgname=/ && !done { print "pkgbase=testpkg"; done = 1 } { print }' \
                        "$wf_repo/aur/PKGBUILD.0" >| "$wf/PKGBUILD.0.base" || exit 1
                    grep -qx 'pkgbase=testpkg' "$wf/PKGBUILD.0.base" || wf_fail "$label: the template has no pkgname line"
                    mv -f "$wf/PKGBUILD.0.base" "$wf_repo/aur/PKGBUILD.0" || exit 1
                    rm -f "$wf_repo/aur/.PKGBUILD.0.stamp" || exit 1

                    if WF_CWD="$wf_cwd" wf_paste "$block" base; then
                        wf_fail "$label: the workflow returned 0 for a release package base"
                    fi
                    wf_called git || wf_fail "$label: the workflow ran no git generation"
                    ! wf_called aur-deploy || wf_fail "$label: the workflow deployed a release package base"
                    grep -qx 'pkgname = testpkg-git' "$wf_repo/aur/.SRCINFO" \
                        || wf_fail "$label: aurgen git did not generate testpkg-git"
                    [[ "$(wf_pkgbase)" == testpkg ]] || wf_fail "$label: aurgen git did not keep the release pkgbase"
                    [[ -z "$(git -C "$AUR_FAKE_REMOTE" for-each-ref)" ]] || wf_fail "$label: the workflow published to testpkg"
                    [[ -z "$(git -C "$AUR_FAKE_REMOTE_GIT" for-each-ref)" ]] || wf_fail "$label: the workflow published to testpkg-git"

                    WF_CWD="$wf_cwd" wf_paste "$fix_prefix-1.sh" fix || wf_fail "$label: the documented correction returned nonzero"
                    wf_called aur-deploy || wf_fail "$label: the correction did not run aur-deploy"
                    ! { wf_called aur || wf_called git; } || wf_fail "$label: the correction regenerated aur/"
                    published=$(git -C "$AUR_FAKE_REMOTE_GIT" show master:.SRCINFO 2>/dev/null)
                    grep -qx 'pkgbase = testpkg-git' <<< "$published" \
                        || wf_fail "$label: the correction did not publish pkgbase testpkg-git"
                    grep -qx 'pkgname = testpkg-git' <<< "$published" \
                        || wf_fail "$label: the correction did not publish pkgname testpkg-git"
                    [[ -z "$(git -C "$AUR_FAKE_REMOTE" for-each-ref)" ]] || wf_fail "$label: the correction published to testpkg"
                done
            done
        done
    else
        printf 'SKIP: doc/USAGE.md absent (trimmed source tree), release pkgbase rows not run\n'
    fi

    # A reviewed aur/PKGBUILD that moves the release generation to another package base, deployed on
    # its own into a clone a co-maintainer pushed past. The refusal keeps the reviewed PKGBUILD and the
    # saved .SRCINFO of the last generation; the documented recovery must publish the reviewed edits
    # into the refused clone on top of the co-maintainer's commit, never regenerate aur/, and leave
    # the clone the old .SRCINFO named as it was.
    if [[ -f "$ROOT/doc/USAGE.md" ]]; then
        label="doc/USAGE.md '### Recovering a Refused Reviewed Deploy'"
        rec_prefix="$wf/blocks/reviewed-recovery"
        count=$(wf_blocks "$ROOT/doc/USAGE.md" "### Recovering a Refused Reviewed Deploy" "$rec_prefix") || exit 1
        [[ "$count" == 3 ]] || wf_fail "$label has $count bash block(s), expected 3"
        rm -f "$wf_repo/aur/PKGBUILD.0" "$wf_repo/aur/.PKGBUILD.0.stamp" || exit 1
        wf_reset aur || wf_fail "$label: aurgen aur could not prepare the release output"
        [[ "$(wf_pkgbase)" == testpkg ]] || wf_fail "$label: aur/.SRCINFO does not name testpkg"
        release_clone="$wf/clones/testpkg" refused_clone="$wf/clones/testpkg-git"
        cp "$wf_repo/aur/PKGBUILD" "$wf/rec.PKGBUILD" || exit 1
        cp "$wf_repo/aur/.SRCINFO" "$wf/rec.SRCINFO" || exit 1
        # The maintainer's own deploys, outside the documented recovery.
        printf 'aurgen aur-deploy\n' >| "$wf/rec.deploy.sh" || exit 1
        # The release is published, and the other base already has a clone of its own.
        wf_paste "$wf/rec.deploy.sh" base || wf_fail "$label: the release deploy failed"
        [[ -d "$release_clone/.git" ]] || wf_fail "$label: the release deploy created no $release_clone"
        sed -i '0,/^pkgname=/s//pkgbase=testpkg-git\n&/' "$wf_repo/aur/PKGBUILD" || exit 1
        wf_paste "$wf/rec.deploy.sh" base || wf_fail "$label: the first testpkg-git deploy failed"
        [[ -d "$refused_clone/.git" ]] || wf_fail "$label: the first testpkg-git deploy created no $refused_clone"
        # aur-pull fetches only from the AUR itself, not through the insteadOf rule of the first clone.
        git -C "$refused_clone" remote set-url origin ssh://aur@aur.archlinux.org/testpkg-git.git || exit 1
        git -C "$release_clone" remote set-url origin ssh://aur@aur.archlinux.org/testpkg.git || exit 1
        cp "$wf/rec.PKGBUILD" "$wf_repo/aur/PKGBUILD" || exit 1
        cp "$wf/rec.SRCINFO" "$wf_repo/aur/.SRCINFO" || exit 1
        release_head=$(git -C "$release_clone" rev-parse HEAD) || exit 1
        release_refs=$(git -C "$AUR_FAKE_REMOTE" for-each-ref) || exit 1

        # A co-maintainer publishes pkgrel=5 of testpkg-git; our clone is behind.
        {
            git clone -q "$AUR_FAKE_REMOTE_GIT" "$wf/co" &&
            git -C "$wf/co" config user.email co@example.com &&
            git -C "$wf/co" config user.name "Co Maintainer" &&
            sed -i 's/^pkgrel=.*/pkgrel=5/' "$wf/co/PKGBUILD" &&
            sed -i 's/^\([[:space:]]*pkgrel = \).*/\15/' "$wf/co/.SRCINFO" &&
            git -C "$wf/co" commit -q -am "Co-maintainer release" &&
            git -C "$wf/co" push -q origin master
        } 2>"$wf/co.err" || { cat "$wf/co.err"; wf_fail "$label: the co-maintainer push failed"; }
        co_commit=$(git -C "$wf/co" rev-parse HEAD) || exit 1
        refused_head=$(git -C "$refused_clone" rev-parse HEAD) || exit 1

        # The maintainer reviews the generated release and moves it to testpkg-git.
        sed -i '0,/^pkgname=/s//pkgbase=testpkg-git\n&/' "$wf_repo/aur/PKGBUILD" || exit 1
        printf '# Reviewed for testpkg-git.\n' >> "$wf_repo/aur/PKGBUILD" || exit 1
        grep -qx 'pkgbase=testpkg-git' "$wf_repo/aur/PKGBUILD" || wf_fail "$label: the review set no pkgbase"
        cp "$wf_repo/aur/PKGBUILD" "$wf/rec.reviewed" || exit 1
        if wf_paste "$wf/rec.deploy.sh" fail; then
            wf_fail "$label: the deploy into a behind clone succeeded"
        fi
        grep -Fq "AUR clone $refused_clone is behind origin" "$wf/fail.err" \
            || wf_fail "$label: the deploy was not refused as behind"
        cmp -s "$wf/rec.reviewed" "$wf_repo/aur/PKGBUILD" || wf_fail "$label: the refusal changed the reviewed PKGBUILD"
        cmp -s "$wf/rec.SRCINFO" "$wf_repo/aur/.SRCINFO" || wf_fail "$label: the refusal replaced aur/.SRCINFO"

        wf_paste "$rec_prefix-1.sh" rec1 || wf_fail "$label: block 1 returned nonzero"
        ! { wf_called aur || wf_called git; } || wf_fail "$label: block 1 regenerated aur/"
        cmp -s "$wf/rec.reviewed" "$wf_repo/aur/PKGBUILD" || wf_fail "$label: block 1 changed the reviewed PKGBUILD"
        [[ "$(wf_pkgbase)" == testpkg-git ]] || wf_fail "$label: block 1 did not write the reviewed pkgbase into aur/.SRCINFO"
        grep -Fq "$refused_clone" "$wf/rec1.out" || wf_fail "$label: the pull preview did not name $refused_clone"
        ! grep -Fq "$release_clone " "$wf/rec1.out" || wf_fail "$label: the pull preview named $release_clone"
        [[ ! -e "$wf_repo/aur/.SRCINFO.reviewed" ]] || wf_fail "$label: block 1 left its temporary metadata"
        [[ "$(git -C "$refused_clone" rev-parse HEAD)" == "$refused_head" ]] || wf_fail "$label: the pull preview moved the clone"

        wf_paste "$rec_prefix-2.sh" rec2 || wf_fail "$label: block 2 returned nonzero"
        ! { wf_called aur || wf_called git; } || wf_fail "$label: block 2 regenerated aur/"
        [[ "$(git -C "$refused_clone" rev-parse HEAD)" == "$co_commit" ]] \
            || wf_fail "$label: the pull did not fast-forward $refused_clone to the co-maintainer's commit"

        # The documented reconciliation: origin publishes pkgrel=5, so the reviewed recipe goes above it.
        pulled_rel=$(git -C "$refused_clone" show HEAD:.SRCINFO | awk -F ' = ' '/^[[:space:]]*pkgrel = / { print $2; exit }')
        [[ "$pulled_rel" == 5 ]] || wf_fail "$label: the pulled clone publishes pkgrel [$pulled_rel], expected 5"
        grep -qx 'pkgrel=[1-5]' "$wf_repo/aur/PKGBUILD" || wf_fail "$label: the reviewed pkgrel is already above the pulled one"
        sed -i 's/^pkgrel=.*/pkgrel=6/' "$wf_repo/aur/PKGBUILD" || exit 1

        wf_paste "$rec_prefix-3.sh" rec3 || wf_fail "$label: block 3 returned nonzero"
        ! { wf_called aur || wf_called git; } || wf_fail "$label: block 3 regenerated aur/"
        published=$(git -C "$AUR_FAKE_REMOTE_GIT" show master:PKGBUILD 2>/dev/null)
        grep -Fqx '# Reviewed for testpkg-git.' <<< "$published" || wf_fail "$label: the recovery did not publish the reviewed edit"
        grep -qx 'pkgbase=testpkg-git' <<< "$published" || wf_fail "$label: the recovery did not publish the reviewed pkgbase"
        grep -qx 'pkgrel=6' <<< "$published" || wf_fail "$label: the recovery did not publish the reconciled pkgrel"
        published=$(git -C "$AUR_FAKE_REMOTE_GIT" show master:.SRCINFO 2>/dev/null)
        grep -qx 'pkgbase = testpkg-git' <<< "$published" || wf_fail "$label: the recovery published another pkgbase"
        git -C "$AUR_FAKE_REMOTE_GIT" merge-base --is-ancestor "$co_commit" master \
            || wf_fail "$label: the recovery did not publish on top of the co-maintainer's commit"
        [[ "$(git -C "$AUR_FAKE_REMOTE" for-each-ref)" == "$release_refs" ]] || wf_fail "$label: the recovery changed the testpkg remote"
        [[ "$(git -C "$release_clone" rev-parse HEAD)" == "$release_head" ]] || wf_fail "$label: the recovery moved $release_clone"
        [[ -z "$(git -C "$release_clone" status --porcelain --untracked-files=all)" ]] \
            || wf_fail "$label: the recovery changed the worktree of $release_clone"
    else
        printf 'SKIP: doc/USAGE.md absent (trimmed source tree), reviewed-deploy recovery row not run\n'
    fi
) || exit 1
