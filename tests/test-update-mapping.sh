#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Exercise mapping updates in temporary checkouts.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# .gitattributes export-ignores scripts/update-mapping, so an exported source tree cannot run these rows.
if [[ ! -f "$ROOT/scripts/update-mapping" ]]; then
    printf 'SKIP: scripts/update-mapping absent (exported source tree), update-mapping rows not run\n'
    exit 0
fi
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-update-mapping.XXXXXX")" || exit 1
trap 'rm -rf "$tmp"' EXIT

fail() {
    printf '%s\n' "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat "$2"
    fi
    exit 1
}

repo="$tmp/repo"
stub="$tmp/bin"
export HOME="$tmp/home" TMPDIR="$tmp"
export XDG_CONFIG_HOME="$HOME/config" XDG_CACHE_HOME="$HOME/cache"
export XDG_DATA_HOME="$HOME/data" XDG_STATE_HOME="$HOME/state"
export PATH="$stub:$PATH"
mkdir -p "$repo/scripts" "$repo/lib" "$stub" "$HOME"
cp -p "$ROOT/scripts/update-mapping" "$repo/scripts/"
cp -p "$ROOT/lib/"{expand-mapping,tool-mapping}.sh "$repo/lib/"

# Supply package ownership data for the temporary checkouts.
cat > "$stub/pacman" << 'EOF'
#!/bin/bash
printf '/usr/bin/%s is owned by core/%s 1.0-1\n' "${2##*/}" "${TEST_OWNER:-dryrun-pkg}"
EOF
cat > "$stub/expac" << 'EOF'
#!/bin/bash
printf 'dryrun-pkg\n'
EOF
# Reject network requests during expansion.
cat > "$stub/curl" << 'EOF'
#!/bin/bash
echo "curl stub: $*" >&2
exit 1
EOF
chmod +x "$stub/pacman" "$stub/expac" "$stub/curl"

mapping="$repo/lib/tool-mapping.sh"
before="$tmp/before"
cp "$mapping" "$before"

run_dry() {
    local command="$1"
    if ! "$repo/scripts/update-mapping" --dry-run "$command" >"$tmp/out" 2>"$tmp/err"; then
        fail "dry-run $command failed" "$tmp/err"
    fi
    if ! grep -q 'DRY RUN' "$tmp/out"; then
        fail "dry-run $command did not say what it would run" "$tmp/out"
    fi
    # Both commands rewrite the tracked mapping, so the preview must name it.
    if ! grep -Fq 'lib/tool-mapping.sh' "$tmp/out"; then
        fail "dry-run $command did not name lib/tool-mapping.sh" "$tmp/out"
    fi
    if ! cmp -s "$before" "$mapping"; then
        fail "dry-run $command modified lib/tool-mapping.sh"
    fi
}

run_dry expand
run_dry workflow

if "$repo/scripts/update-mapping" clean >| "$tmp/out" 2>| "$tmp/err"; then
    fail "clean was accepted as a command" "$tmp/out"
fi
grep -q '^Unknown option: clean$' "$tmp/err" || fail "clean was not rejected as unknown" "$tmp/err"

if "$repo/scripts/update-mapping" -v >| "$tmp/out" 2>| "$tmp/err"; then
    fail "-v was accepted as an option" "$tmp/out"
fi
grep -q '^Unknown option: -v$' "$tmp/err" || fail "-v was not rejected as unknown" "$tmp/err"

if "$repo/scripts/update-mapping" --verbose expand >| "$tmp/out" 2>| "$tmp/err"; then
    fail "--verbose was accepted as an option" "$tmp/out"
fi
grep -q '^Unknown option: --verbose$' "$tmp/err" || fail "--verbose was not rejected as unknown" "$tmp/err"

if ! "$repo/scripts/update-mapping" --help >"$tmp/help" 2>"$tmp/err"; then
    fail "help failed" "$tmp/err"
fi
if grep -q -- '--force' "$tmp/help"; then
    fail "usage still documents --force"
fi
if grep -q -- '--verbose' "$tmp/help"; then
    fail "usage still documents --verbose"
fi
if grep -E -qi 'expand[[:space:]]*→[[:space:]]*clean|clean unnecessary|AUR packages' "$tmp/help"; then
    fail "usage still advertises the removed clean step or AUR queries" "$tmp/help"
fi
grep -Fq 'pacman -Qo' "$tmp/help" || fail "usage did not describe pacman -Qo expansion" "$tmp/help"
# expand applies to the tracked mapping like workflow does; its help row must not read as a preview.
help_expand=$(grep -E '^[[:space:]]+expand[[:space:]]' "$tmp/help")
[[ -n "$help_expand" ]] || fail "usage has no expand command row" "$tmp/help"
if ! grep -qi 'apply' <<< "$help_expand" || ! grep -Fq 'lib/tool-mapping.sh' <<< "$help_expand" ||
    grep -qiw 'only' <<< "$help_expand"; then
    fail "usage does not say expand applies to lib/tool-mapping.sh" "$tmp/help"
fi
if grep -E -qi 'expand( tool)?( mappings)? only' "$ROOT/doc/MAPPING-SYSTEM.md"; then
    fail "doc/MAPPING-SYSTEM.md still describes expand as expansion only"
fi
# Every Contributing step that runs expand must say it rewrites the tracked mapping.
contrib_expand=$(awk '/^## /{in_sec=($0=="## Contributing")} in_sec && /^[0-9]+\./ && /expand/' "$ROOT/doc/MAPPING-SYSTEM.md")
[[ -n "$contrib_expand" ]] || fail "doc/MAPPING-SYSTEM.md Contributing has no expand step"
while IFS= read -r step; do
    grep -Fq 'lib/tool-mapping.sh' <<< "$step" ||
        fail "doc/MAPPING-SYSTEM.md Contributing step runs expand without naming lib/tool-mapping.sh: $step"
done <<< "$contrib_expand"

if ! "$repo/scripts/update-mapping" check >| "$tmp/check" 2>| "$tmp/err"; then
    fail "check failed" "$tmp/err"
fi
if grep -E -qi 'AUR packages|Will be removed|Mapping Cleaning' "$tmp/check"; then
    fail "check output still advertises removed cleaning or AUR queries" "$tmp/check"
fi
grep -Fq 'Existing and self-mappings: Preserved' "$tmp/check" || fail "check output did not state existing/self-mappings are preserved" "$tmp/check"

if ! "$repo/scripts/update-mapping" --dry-run workflow >| "$tmp/dry-wf" 2>| "$tmp/err"; then
    fail "dry-run workflow failed" "$tmp/err"
fi
if grep -E -qi 'Clean unnecessary|AUR, and system' "$tmp/dry-wf"; then
    fail "dry-run workflow still advertises removed clean step or AUR queries" "$tmp/dry-wf"
fi
grep -Fq 'Apply new mappings to lib/tool-mapping.sh' "$tmp/dry-wf" || fail "dry-run workflow did not describe applying mappings" "$tmp/dry-wf"

root_tmp="$(realpath "$tmp")"
if compgen -G "$tmp/aurgen-mapping*" >/dev/null; then
    fail "read-only commands created files or directories in TMPDIR"
fi

# Two checkouts share TMPDIR but have different original mappings and package owners.
declare -A writers
for command in workflow expand; do
    checkout="$tmp/$command"
    cp -a "$repo" "$checkout"
    cat >| "$checkout/lib/tool-mapping.sh" <<EOF
map_tool_to_package() {
    case "\$1" in
        checkout) echo "$command" ;;
        *) echo "\$1" ;;
    esac
}
EOF
    chmod 751 "$checkout/lib/tool-mapping.sh"
    ln "$checkout/lib/tool-mapping.sh" "$checkout/original"
    TEST_OWNER="$command" "$checkout/scripts/update-mapping" "$command" >"$checkout/out" 2>&1 &
    writers[$command]=$!
done
failed=
for command in workflow expand; do
    wait "${writers[$command]}" || failed="$command"
done
[[ -z "$failed" ]] || fail "concurrent $failed failed" "$tmp/$failed/out"

for command in workflow expand; do
    checkout="$tmp/$command"
    live="$checkout/lib/tool-mapping.sh"
    backup=$(sed -n 's/^.*Backup saved to: //p' "$checkout/out")
    run_dir=${backup%/*}
    [[ ${run_dir%/*} -ef "$root_tmp" && "${run_dir##*/}" == aurgen-mapping.* && $(stat -c %a "$run_dir") == 700 ]] ||
        fail "$command did not report a private per-run directory under $root_tmp" "$checkout/out"
    cmp -s "$checkout/original" "$backup" || fail "$command lost its original backup"
    [[ -s "$run_dir/workflow.log" && -s "$run_dir/analysis.log" ]] || fail "$command lost its logs"
    grep -Fxq "getopt:$command" "$run_dir/expanded-mapping.txt" || fail "$command lost its expansion"
    [[ ! "$live" -ef "$checkout/original" ]] || fail "$command rewrote the live inode"
    [[ $(stat -c %a "$live") == 751 ]] || fail "$command changed the library permissions"
    for tool in checkout getopt; do
        got=$(bash -c 'source "$1"; map_tool_to_package "$2"' _ "$live" "$tool") ||
            fail "could not use the $command library"
        [[ "$got" == "$command" ]] || fail "$command mapped $tool to [$got]"
    done
done

# bootctl and kernel-install ship in systemd and ukify in systemd-ukify; Arch has no systemd-boot.
for pair in bootctl:systemd kernel-install:systemd ukify:systemd-ukify; do
    got=$(bash -c 'source "$1/lib/tool-mapping.sh"; map_tool_to_package "$2"' _ "$repo" "${pair%%:*}") ||
        fail "map_tool_to_package ${pair%%:*} failed"
    [[ "$got" == "${pair#*:}" ]] || fail "${pair%%:*} maps to [$got], want ${pair#*:}"
done

# Applying an expanded list keeps tool names with +; the apply works on the copied repo.
if ! (
    export TMPDIR="$tmp/apply-tmp"
    mkdir -p "$TMPDIR"
    # shellcheck source=/dev/null
    source "$repo/lib/expand-mapping.sh" || exit 1
    printf '%s\n' 'g++:gcc' 'clang++:clang' >| "$MAPPING_OUTPUT"
    apply_expanded_mapping
) >"$tmp/apply.out" 2>&1; then
    fail "apply_expanded_mapping failed" "$tmp/apply.out"
fi
grep -q '^ *g++) echo "gcc" ;;' "$repo/lib/tool-mapping.sh" || fail "apply dropped the g++ arm"
grep -q '^ *clang++) echo "clang" ;;' "$repo/lib/tool-mapping.sh" || fail "apply dropped the clang++ arm"

# The standalone entrypoint and direct library sourcing must keep ASCII i and I in
# existing and new mapping names and pin C locale for pacman -Qo under Turkish LC_ALL.
tr_loc="$(LC_ALL=C grep -im1 '^tr_TR\.utf-\?8$' < <(locale -a 2>/dev/null) || true)"
if [[ -n "$tr_loc" ]]; then
    mkdir -p "$tmp/tr-home" "$tmp/tr-tmp" "$tmp/tr-direct-tmp" "$tmp/tr-bin"
    cat >| "$tmp/tr-bin/pacman" << 'EOF'
#!/bin/bash
if [[ "${LC_ALL:-}" == C ]]; then
    printf '/usr/bin/%s is owned by core/git 2.47.0-1\n' "${2##*/}"
else
    printf '/usr/bin/%s, git 2.47.0-1 paketine ait.\n' "${2##*/}"
fi
EOF
    chmod +x "$tmp/tr-bin/pacman"
    sed -i '/^[[:space:]]*\*)[[:space:]]*echo/i\        existing-i) echo "orig-i" ;;\n        EXISTING-I) echo "ORIG-I" ;;' "$mapping"
    if ! HOME="$tmp/tr-home" TMPDIR="$tmp/tr-tmp" LC_ALL="$tr_loc" bash -c '
        source "$1/scripts/update-mapping" --dry-run expand || exit 1
        start_mapping_update || exit 1
        printf "%s\n" "aurgen-i:pkg-i" "aurgen-I:pkg-I" >| "$MAPPING_OUTPUT"
        apply_expanded_mapping
    ' _ "$repo" >| "$tmp/tr.out" 2>&1; then
        fail "update-mapping failed under Turkish LC_ALL" "$tmp/tr.out"
    fi
    if ! PATH="$tmp/tr-bin:$PATH" HOME="$tmp/tr-home" TMPDIR="$tmp/tr-direct-tmp" LC_ALL="$tr_loc" bash -c '
        source "$1/lib/expand-mapping.sh" || exit 1
        : >| "$MAPPING_OUTPUT"
        analyze_system_provides
        grep -Fxq "git:git" "$MAPPING_OUTPUT" || exit 1
        ! grep -Fq ":ait." "$MAPPING_OUTPUT" || exit 1
        printf "%s\n" "aurgen-direct-i:pkg-direct-i" "aurgen-direct-I:pkg-direct-I" >> "$MAPPING_OUTPUT"
        apply_expanded_mapping
    ' _ "$repo" >| "$tmp/tr-direct.out" 2>&1; then
        fail "direct expand-mapping.sh failed under Turkish LC_ALL" "$tmp/tr-direct.out"
    fi
    grep -q '^ *existing-i) echo "orig-i" ;;' "$mapping" || fail "Turkish LC_ALL dropped existing lowercase i mapping"
    grep -q '^ *EXISTING-I) echo "ORIG-I" ;;' "$mapping" || fail "Turkish LC_ALL dropped existing uppercase I mapping"
    grep -q '^ *aurgen-i) echo "pkg-i" ;;' "$mapping" || fail "Turkish LC_ALL dropped the i mapping"
    grep -q '^ *aurgen-I) echo "pkg-I" ;;' "$mapping" || fail "Turkish LC_ALL dropped the I mapping"
    grep -q '^ *aurgen-direct-i) echo "pkg-direct-i" ;;' "$mapping" || fail "direct Turkish LC_ALL dropped the i mapping"
    grep -q '^ *aurgen-direct-I) echo "pkg-direct-I" ;;' "$mapping" || fail "direct Turkish LC_ALL dropped the I mapping"
else
    printf '%s\n' 'SKIP: tr_TR.UTF-8 is unavailable'
fi

# A planted ${TMPDIR}/aurgen-mapping symlink neither blocks read-only/writing commands nor is written through.
planted="$tmp/planted"
target="$tmp/planted-target"
planted_repo="$tmp/planted-repo"
mkdir -p "$planted" "$target"
cp -a "$repo" "$planted_repo"
ln -s "$target" "$planted/aurgen-mapping"
for ro_args in "--help" "status" "check" "--dry-run expand"; do
    # shellcheck disable=SC2086
    if ! (
        export PATH="$stub:$PATH"
        export TMPDIR="$planted"
        "$planted_repo/scripts/update-mapping" $ro_args
    ) >"$tmp/planted.out" 2>&1; then
        fail "read-only update-mapping '$ro_args' failed beside a planted aurgen-mapping symlink" "$tmp/planted.out"
    fi
    if compgen -G "$planted/aurgen-mapping.*" >/dev/null; then
        fail "read-only update-mapping '$ro_args' created a temp directory in TMPDIR"
    fi
done
if ! (
    export PATH="$stub:$PATH"
    export TMPDIR="$planted"
    "$planted_repo/scripts/update-mapping" expand
) >"$tmp/planted-write.out" 2>&1; then
    fail "writing update-mapping expand failed beside a planted aurgen-mapping symlink" "$tmp/planted-write.out"
fi
[[ -z "$(ls -A "$target")" ]] || fail "update-mapping wrote into the symlink target"

# Statistics include punctuation in tool names, ignore comments/default arms, and handle empty mappings.
cat >| "$mapping" << 'EOF'
# Comment mentioning cmake gcc npm getopt qmake gtk sqlite3 ffmpeg gpg
map_tool_to_package() {
    local make_tmp="$1"
    case "$make_tmp" in
        g++) echo "gcc" ;;
        clang++) echo "clang" ;;
        tool.name) echo "pkg" ;;
        *) echo "cmake gcc ffmpeg" ;;
    esac
}
EOF
if ! "$repo/scripts/update-mapping" status >| "$tmp/stats" 2>| "$tmp/err"; then
    fail "mapping statistics failed" "$tmp/err"
fi
grep -qx '  Total mappings: 3' "$tmp/stats" || fail "statistics missed punctuation in tool names" "$tmp/stats"
grep -qx '  Compilers/Languages: 2' "$tmp/stats" || fail "compiler statistics missed mappings" "$tmp/stats"
grep -qx '  Build tools: 0' "$tmp/stats" || fail "empty/commented category did not report zero" "$tmp/stats"
grep -qx '  Media tools: 0' "$tmp/stats" || fail "default arm polluted Media tools count" "$tmp/stats"
if grep -qx '0' "$tmp/stats"; then
    fail "empty categories printed an extra zero" "$tmp/stats"
fi

: >| "$mapping"
if ! "$repo/scripts/update-mapping" status >| "$tmp/empty-stats" 2>| "$tmp/err"; then
    fail "mapping statistics failed on empty mapping file" "$tmp/err"
fi
grep -qx '  Total mappings: 0' "$tmp/empty-stats" || fail "empty mapping file did not report Total mappings: 0" "$tmp/empty-stats"

# analyze_arch_packages maps 7z to 7zip and contains no duplicate entries.
if ! dedup_list=$(
    export TMPDIR="$tmp/dedup-tmp"
    mkdir -p "$TMPDIR"
    # shellcheck source=/dev/null
    source "$repo/lib/expand-mapping.sh" || exit 1
    : >| "$MAPPING_OUTPUT"
    analyze_arch_packages >| "$tmp/dedup.out" 2>&1 || exit 1
    printf '%s\n' "$MAPPING_OUTPUT"
); then
    fail "analyze_arch_packages failed" "$tmp/dedup.out"
fi
grep -Fxq '7z:7zip' "$dedup_list" || fail "analyze_arch_packages did not map 7z to 7zip" "$dedup_list"
if grep -Fq 'p7zip' "$dedup_list"; then
    fail "analyze_arch_packages still maps 7z to p7zip" "$dedup_list"
fi
dups="$(sort "$dedup_list" | uniq -d)"
[[ -z "$dups" ]] || fail "analyze_arch_packages still emits duplicate entries: $dups"

# Interrupt the install copy or give the syntax check an incomplete library.
cp "$tmp/expand/original" "$mapping"
if ! (
    # shellcheck source=/dev/null
    source "$repo/lib/expand-mapping.sh" || exit 1
    live="$repo/lib/tool-mapping.sh"
    printf '%s\n' 'new-tool:new-package' >| "$MAPPING_OUTPUT"
    cp() {
        local src=${*: -2:1} dest=${!#}
        if [[ $src == */new-tool-mapping.sh ]]; then
            printf 'map_tool_to_package() {\n' >| "$dest"
            if [[ $fault == interrupted ]]; then
                kill -TERM "$BASHPID"
            fi
        else
            command cp "$@"
        fi
    }
    previous_backup=
    for fault in interrupted invalid; do
        if apply_expanded_mapping; then
            fail "applied an $fault copy"
        fi
        cmp -s "$tmp/expand/original" "$live" || fail "an $fault copy damaged the live library"
        backup="$TEMP_DIR/tool-mapping.sh.backup"
        [[ $backup != "$previous_backup" ]] || fail "retry reused the previous recovery copy"
        cmp -s "$live" "$backup" || fail "an $fault copy lost its backup"
        previous_backup="$backup"
        if compgen -G "$repo/lib/.tool-mapping.sh.*" >/dev/null; then
            fail "an $fault copy left a staged library in the checkout"
        fi
    done
) >| "$tmp/fault.out" 2>&1; then
    fail "failed install or retry damaged the checkout" "$tmp/fault.out"
fi

wait_for_file() {
    local path="$1" tries="${2:-100}" i
    for (( i = 0; i < tries; i++ )); do
        [[ -e "$path" ]] && return 0
        sleep 0.05
    done
    return 1
}

# Two overlapping updates to one checkout serialize and retain both sets of additions.
overlap="$tmp/overlap"
cp -a "$repo" "$overlap"
cat >| "$overlap/lib/tool-mapping.sh" <<'EOF'
#!/bin/bash
map_tool_to_package() {
    case "$1" in
        base-tool) echo "base-pkg" ;;
        *) echo "$1" ;;
    esac
}
EOF
chmod 751 "$overlap/lib/tool-mapping.sh"
mkdir -p "$overlap/tmp-a" "$overlap/tmp-b"

(
    export TMPDIR="$overlap/tmp-a"
    # shellcheck source=/dev/null
    source "$overlap/lib/expand-mapping.sh" || exit 1
    printf '%s\n' 'overlap-a:pkg-a' >| "$MAPPING_OUTPUT"
    cp() {
        command cp "$@" || return 1
        if [[ ${!#} == */tool-mapping.sh.backup ]]; then
            : >| "$overlap/a-backed-up"
            wait_for_file "$overlap/release-a" 100 || return 1
        fi
    }
    apply_expanded_mapping
) >| "$overlap/a.out" 2>&1 &
pid_a=$!

if ! wait_for_file "$overlap/a-backed-up" 100; then
    : >| "$overlap/release-a"
    wait "$pid_a" 2>/dev/null || true
    fail "first overlapping update did not create its backup" "$overlap/a.out"
fi

(
    export TMPDIR="$overlap/tmp-b"
    # shellcheck source=/dev/null
    source "$overlap/lib/expand-mapping.sh" || exit 1
    printf '%s\n' 'overlap-b:pkg-b' >| "$MAPPING_OUTPUT"
    cp() {
        command cp "$@" || return 1
        if [[ ${!#} == */tool-mapping.sh.backup ]]; then
            : >| "$overlap/b-backed-up"
        fi
    }
    : >| "$overlap/b-ready"
    apply_expanded_mapping
) >| "$overlap/b.out" 2>&1 &
pid_b=$!

if ! wait_for_file "$overlap/b-ready" 100; then
    : >| "$overlap/release-a"
    wait "$pid_a" "$pid_b" 2>/dev/null || true
    fail "second overlapping update did not start" "$overlap/b.out"
fi
early_backup=0
if wait_for_file "$overlap/b-backed-up" 10; then
    early_backup=1
fi
: >| "$overlap/release-a"
failed=
wait "$pid_a" || failed=a
wait "$pid_b" || failed="${failed:+$failed,}b"
[[ -z "$failed" ]] || fail "overlapping update ($failed) failed" "$overlap/${failed%%,*}.out"
(( early_backup == 0 )) || fail "second overlapping update copied its backup before the first finished" "$overlap/b.out"
b_backup=$(sed -n 's/^.*Backup saved to: //p' "$overlap/b.out")
grep -q '^ *overlap-a) echo "pkg-a" ;;' "$b_backup" || fail "second overlapping update did not back up the first update's additions" "$b_backup"

[[ $(stat -c %a "$overlap/lib/tool-mapping.sh") == 751 ]] || fail "overlapping updates changed library permissions"
for pair in base-tool:base-pkg overlap-a:pkg-a overlap-b:pkg-b; do
    got=$(bash -c 'source "$1"; map_tool_to_package "$2"' _ "$overlap/lib/tool-mapping.sh" "${pair%%:*}") ||
        fail "could not use library after overlapping updates"
    [[ "$got" == "${pair#*:}" ]] || fail "overlapping updates mapped ${pair%%:*} to [$got], want ${pair#*:}"
done
if compgen -G "$overlap/lib/.tool-mapping.sh.*" >/dev/null; then
    fail "overlapping updates left a staged library in the checkout"
fi

# Existing custom mappings survive when sed is unavailable to the mapping reader.
no_sed="$tmp/no-sed"
cp -a "$repo" "$no_sed"
mkdir -p "$no_sed/bin" "$no_sed/tmp"
cat >| "$no_sed/lib/tool-mapping.sh" <<'EOF'
#!/bin/bash
map_tool_to_package() {
    case "$1" in
        custom-tool) echo "custom-pkg" ;;
        custom.tool+1) echo "custom-pkg+1" ;;
        *) echo "$1" ;;
    esac
}
EOF
cat >| "$no_sed/bin/sed" <<'EOF'
#!/bin/bash
: >| "${0}.called"
echo "sed is unavailable" >&2
exit 127
EOF
chmod +x "$no_sed/bin/sed"
if ! (
    export PATH="$no_sed/bin:$PATH"
    export TMPDIR="$no_sed/tmp"
    # shellcheck source=/dev/null
    source "$no_sed/lib/expand-mapping.sh" || exit 1
    printf '%s\n' 'added-tool:added-pkg' >| "$MAPPING_OUTPUT"
    apply_expanded_mapping
) >| "$no_sed/out" 2>&1; then
    fail "apply_expanded_mapping failed when sed was unavailable" "$no_sed/out"
fi
[[ ! -e "$no_sed/bin/sed.called" ]] || fail "mapping reader invoked sed" "$no_sed/out"
for pair in custom-tool:custom-pkg custom.tool+1:custom-pkg+1 added-tool:added-pkg; do
    got=$(bash -c 'source "$1"; map_tool_to_package "$2"' _ "$no_sed/lib/tool-mapping.sh" "${pair%%:*}") ||
        fail "could not use library updated without sed"
    [[ "$got" == "${pair#*:}" ]] || fail "update without sed mapped ${pair%%:*} to [$got], want ${pair#*:}"
done

# Updating through an in-checkout symlink preserves its link text, stages beside the
# target, and keeps the target's owner, group, mode and named ACL.
sym_checkout="$tmp/sym-checkout"
cp -a "$repo" "$sym_checkout"
mkdir -p "$sym_checkout/shared" "$sym_checkout/tmp" "$sym_checkout/bin"
sym_target="$sym_checkout/shared/tool-mapping.real.sh"
cat >| "$sym_target" <<'EOF'
#!/bin/bash
map_tool_to_package() {
    case "$1" in
        sym-tool) echo "sym-pkg" ;;
        *) echo "$1" ;;
    esac
}
EOF
sym_uid="$(id -u)"
sym_gid="$(id -g)"
for candidate_gid in $(id -G); do
    if [[ "$candidate_gid" != "$sym_gid" ]] && chgrp "$candidate_gid" -- "$sym_target" 2>/dev/null; then
        break
    fi
done
chmod 2750 "$sym_target" || fail "could not set mode on symlinked mapping target"
setfacl -m "u:${sym_uid}:r--,g:${sym_gid}:r-x,g::---,m::r-x" "$sym_target" ||
    fail "could not set named ACL on symlinked mapping target"
ln "$sym_target" "$sym_checkout/original-target"
rm -f "$sym_checkout/lib/tool-mapping.sh"
ln -s '../shared/tool-mapping.real.sh' "$sym_checkout/lib/tool-mapping.sh"
sym_target_real="$(realpath -e -- "$sym_target")"
sym_meta_before="$(stat -c '%u:%g %04a' -- "$sym_target")"
sym_acl_before="$(getfacl -pncE -- "$sym_target")"
real_chown="$(command -v chown)"
cat >| "$sym_checkout/bin/chown" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$sym_checkout/chown.log"
exec "$real_chown" "\$@"
EOF
chmod +x "$sym_checkout/bin/chown"
if ! PATH="$sym_checkout/bin:$PATH" TMPDIR="$sym_checkout/tmp" TEST_OWNER="sym-owner" \
    "$sym_checkout/scripts/update-mapping" expand >| "$sym_checkout/out" 2>&1; then
    fail "update-mapping failed through an in-checkout symlink" "$sym_checkout/out"
fi
[[ -L "$sym_checkout/lib/tool-mapping.sh" ]] || fail "updating destroyed the mapping symlink"
[[ "$(readlink -- "$sym_checkout/lib/tool-mapping.sh")" == '../shared/tool-mapping.real.sh' ]] ||
    fail "updating changed the mapping symlink text"
[[ ! "$sym_target" -ef "$sym_checkout/original-target" ]] ||
    fail "updating through symlink rewrote the target inode in place"
[[ "$(stat -c '%u:%g %04a' -- "$sym_target")" == "$sym_meta_before" ]] ||
    fail "updating through symlink changed target owner, group, or mode"
[[ "$(getfacl -pncE -- "$sym_target")" == "$sym_acl_before" ]] ||
    fail "updating through symlink changed target named ACL"
grep -Fq -- "--reference=$sym_target_real -- ${sym_target_real%/*}/.tool-mapping.real.sh." "$sym_checkout/chown.log" ||
    fail "updater did not stage beside the resolved target and preserve ownership" "$sym_checkout/chown.log"
if compgen -G "$sym_checkout/shared/.tool-mapping.real.sh.*" >/dev/null ||
    compgen -G "$sym_checkout/lib/.tool-mapping.sh.*" >/dev/null; then
    fail "updating through symlink left a staged library behind"
fi
for pair in sym-tool:sym-pkg getopt:sym-owner; do
    got=$(bash -c 'source "$1"; map_tool_to_package "$2"' _ "$sym_checkout/lib/tool-mapping.sh" "${pair%%:*}") ||
        fail "could not use mapping library through symlink"
    [[ "$got" == "${pair#*:}" ]] || fail "symlinked update mapped ${pair%%:*} to [$got], want ${pair#*:}"
done

# A directory default ACL does not leak an extended ACL onto a target that has none.
setfacl -d -m "u:${sym_uid}:rwx" "$sym_checkout/shared" || fail "could not set default ACL on shared dir"
setfacl -b "$sym_target" || fail "could not strip ACL on target"
chmod 0750 "$sym_target" || fail "could not reset mode on target"
plain_acl_before="$(getfacl -pncE -- "$sym_target")"
if ! (
    export TMPDIR="$sym_checkout/tmp-plain"
    mkdir -p "$TMPDIR"
    # shellcheck source=/dev/null
    source "$sym_checkout/lib/expand-mapping.sh" || exit 1
    printf '%s\n' 'plain-tool:plain-pkg' >| "$MAPPING_OUTPUT"
    apply_expanded_mapping
) >| "$sym_checkout/plain.out" 2>&1; then
    fail "updating target in a default-ACL directory failed" "$sym_checkout/plain.out"
fi
[[ "$(getfacl -pncE -- "$sym_target")" == "$plain_acl_before" ]] ||
    fail "directory default ACL leaked onto updated mapping target"
[[ "$(readlink -- "$sym_checkout/lib/tool-mapping.sh")" == '../shared/tool-mapping.real.sh' ]] ||
    fail "second symlinked update changed the mapping symlink text"

# A symlink target outside the checkout (including a sibling sharing a path prefix) is refused.
ext_checkout="$tmp/ext-checkout"
ext_outside="$tmp/ext-checkout-outside"
cp -a "$repo" "$ext_checkout"
mkdir -p "$ext_outside" "$ext_checkout/tmp"
ext_target="$ext_outside/tool-mapping.sh"
cat >| "$ext_target" <<'EOF'
#!/bin/bash
map_tool_to_package() {
    case "$1" in
        ext-tool) echo "ext-pkg" ;;
        *) echo "$1" ;;
    esac
}
EOF
cp "$ext_target" "$tmp/ext-target.want"
ln "$ext_target" "$tmp/ext-target.orig"
rm -f "$ext_checkout/lib/tool-mapping.sh"
ln -s '../../ext-checkout-outside/tool-mapping.sh' "$ext_checkout/lib/tool-mapping.sh"
if TMPDIR="$ext_checkout/tmp" "$ext_checkout/scripts/update-mapping" expand >| "$ext_checkout/out" 2>&1; then
    fail "update-mapping accepted an external symlink target" "$ext_checkout/out"
fi
grep -Fq 'outside checkout' "$ext_checkout/out" ||
    fail "external symlink refusal did not explain the checkout boundary" "$ext_checkout/out"
[[ -L "$ext_checkout/lib/tool-mapping.sh" && "$(readlink -- "$ext_checkout/lib/tool-mapping.sh")" == '../../ext-checkout-outside/tool-mapping.sh' ]] ||
    fail "external symlink was modified during refusal"
cmp -s "$tmp/ext-target.want" "$ext_target" || fail "external symlink target content was modified"
[[ "$ext_target" -ef "$tmp/ext-target.orig" ]] || fail "external symlink target inode was replaced"
if compgen -G "$ext_outside/.tool-mapping.sh.*" >/dev/null || compgen -G "$ext_checkout/lib/.tool-mapping.sh.*" >/dev/null; then
    fail "refused external target left a staged library behind"
fi

# Failing to preserve ownership, mode, or ACL stops before replacement and cleans up.
attr_checkout="$tmp/attr-fail"
cp -a "$repo" "$attr_checkout"
mkdir -p "$attr_checkout/shared" "$attr_checkout/tmp"
attr_target="$attr_checkout/shared/tool-mapping.real.sh"
cat >| "$attr_target" <<'EOF'
#!/bin/bash
map_tool_to_package() {
    case "$1" in
        attr-tool) echo "attr-pkg" ;;
        *) echo "$1" ;;
    esac
}
EOF
chmod 0750 "$attr_target" || fail "could not set mode on attribute-failure target"
setfacl -m "u:${sym_uid}:r--" "$attr_target" || fail "could not set ACL on attribute-failure target"
cp "$attr_target" "$attr_checkout/want"
ln "$attr_target" "$attr_checkout/orig"
rm -f "$attr_checkout/lib/tool-mapping.sh"
ln -s '../shared/tool-mapping.real.sh' "$attr_checkout/lib/tool-mapping.sh"
attr_meta_before="$(stat -c '%u:%g %04a' -- "$attr_target")"
attr_acl_before="$(getfacl -pncE -- "$attr_target")"
for failed_tool in chown chmod setfacl getfacl; do
    if (
        export TMPDIR="$attr_checkout/tmp-$failed_tool"
        mkdir -p "$TMPDIR"
        # shellcheck source=/dev/null
        source "$attr_checkout/lib/expand-mapping.sh" || exit 1
        printf '%s\n' 'blocked-tool:blocked-pkg' >| "$MAPPING_OUTPUT"
        eval "${failed_tool}() { return 1; }"
        apply_expanded_mapping
    ) >| "$attr_checkout/$failed_tool.out" 2>&1; then
        fail "apply_expanded_mapping succeeded when $failed_tool failed" "$attr_checkout/$failed_tool.out"
    fi
    [[ -L "$attr_checkout/lib/tool-mapping.sh" && "$(readlink -- "$attr_checkout/lib/tool-mapping.sh")" == '../shared/tool-mapping.real.sh' ]] ||
        fail "$failed_tool failure damaged the mapping symlink"
    cmp -s "$attr_checkout/want" "$attr_target" || fail "$failed_tool failure modified target content"
    [[ "$attr_target" -ef "$attr_checkout/orig" ]] || fail "$failed_tool failure replaced the target inode"
    [[ "$(stat -c '%u:%g %04a' -- "$attr_target")" == "$attr_meta_before" ]] || fail "$failed_tool failure changed target metadata"
    [[ "$(getfacl -pncE -- "$attr_target")" == "$attr_acl_before" ]] || fail "$failed_tool failure changed target ACL"
    if compgen -G "$attr_checkout/shared/.tool-mapping.real.sh.*" >/dev/null ||
        compgen -G "$attr_checkout/lib/.tool-mapping.sh.*" >/dev/null; then
        fail "$failed_tool failure left a staged library behind"
    fi
done

# Both mapping guides document per-run backups and restore the selected checkout's exact pre-update
# bytes when two checkouts share TMPDIR alongside a stale backup at the legacy shared path.
restore_tmp="$tmp/restore-guide"
mkdir -p "$restore_tmp"
mkdir -m 700 "$restore_tmp/aurgen-mapping"
cat >| "$restore_tmp/aurgen-mapping/tool-mapping.sh.backup" <<'EOF'
#!/bin/bash
# Stale legacy backup left at the shared path by an older checkout.
map_tool_to_package() {
    case "$1" in
        stale-tool) echo "stale-pkg" ;;
        *) echo "$1" ;;
    esac
}
EOF
cp "$restore_tmp/aurgen-mapping/tool-mapping.sh.backup" "$restore_tmp/stale.backup"

for name in checkout-wf checkout-exp; do
    cp -a "$repo" "$restore_tmp/$name"
    cat >| "$restore_tmp/$name/lib/tool-mapping.sh" <<EOF
#!/bin/bash
# Original pre-update bytes for $name
map_tool_to_package() {
    case "\$1" in
        ${name}-tool) echo "${name}-pkg" ;;
        *) echo "\$1" ;;
    esac
}
EOF
    cp "$restore_tmp/$name/lib/tool-mapping.sh" "$restore_tmp/$name.orig"
done

if ! TMPDIR="$restore_tmp" TEST_OWNER="wf-owner" \
    "$restore_tmp/checkout-wf/scripts/update-mapping" workflow >| "$restore_tmp/checkout-wf.out" 2>&1; then
    fail "workflow failed with shared TMPDIR and stale legacy backup" "$restore_tmp/checkout-wf.out"
fi
if ! TMPDIR="$restore_tmp" TEST_OWNER="exp-owner" \
    "$restore_tmp/checkout-exp/scripts/update-mapping" expand >| "$restore_tmp/checkout-exp.out" 2>&1; then
    fail "expand failed with shared TMPDIR and stale legacy backup" "$restore_tmp/checkout-exp.out"
fi

cmp -s "$restore_tmp/stale.backup" "$restore_tmp/aurgen-mapping/tool-mapping.sh.backup" ||
    fail "mapping updates overwrote the legacy backup path"
for name in checkout-wf checkout-exp; do
    if cmp -s "$restore_tmp/$name.orig" "$restore_tmp/$name/lib/tool-mapping.sh"; then
        fail "$name update did not change lib/tool-mapping.sh" "$restore_tmp/$name.out"
    fi
    cp "$restore_tmp/$name/lib/tool-mapping.sh" "$restore_tmp/$name.updated"
done

restore_scratch="$(realpath "$restore_tmp")"
wf_restore_cmd=$(awk '/^To restore from backup:$/ { getline; print; exit }' "$restore_tmp/checkout-wf.out")
[[ "$wf_restore_cmd" == *'cp -- '* && "$wf_restore_cmd" == *'/aurgen-mapping.'*'/tool-mapping.sh.backup'* ]] ||
    fail "workflow did not print a per-run restore command" "$restore_tmp/checkout-wf.out"
exp_backup=$(sed -n 's/^.*Backup saved to: //p' "$restore_tmp/checkout-exp.out")
exp_run_dir="${exp_backup%/*}"
[[ -f "$exp_backup" && "${exp_run_dir%/*}" -ef "$restore_scratch" && "${exp_run_dir##*/}" == aurgen-mapping.* ]] ||
    fail "expand did not print a per-run backup path" "$restore_tmp/checkout-exp.out"
wf_backup=$(sed -n 's/^.*Backup saved to: //p' "$restore_tmp/checkout-wf.out")
wf_run_dir="${wf_backup%/*}"
[[ -f "$wf_backup" && "${wf_run_dir%/*}" -ef "$restore_scratch" && "${wf_run_dir##*/}" == aurgen-mapping.* && "$wf_backup" != "$exp_backup" ]] ||
    fail "checkouts sharing TMPDIR did not isolate their per-run backups" "$restore_tmp/checkout-wf.out"

output_files_section=$(awk '
    /^## Output Files$/ { in_sec = 1; next }
    in_sec && /^## / { exit }
    in_sec { print }
' "$ROOT/doc/MAPPING-EXPANSION.md")
grep -Fq 'aurgen-mapping.XXXXXX' <<< "$output_files_section" ||
    fail "doc/MAPPING-EXPANSION.md Output Files does not identify the per-run aurgen-mapping.XXXXXX directory"
grep -qi 'per-run' <<< "$output_files_section" ||
    fail "doc/MAPPING-EXPANSION.md Output Files does not identify the per-run directory"

restore_placeholder='${RESTORE_BACKUP}'
for guide in "$ROOT/doc/MAPPING-EXPANSION.md" "$ROOT/doc/MAPPING-SYSTEM.md"; do
    guide_name="${guide#"$ROOT"/}"
    if grep -Fq 'aurgen-mapping/tool-mapping.sh.backup' "$guide"; then
        fail "$guide_name still references the legacy shared backup path"
    fi
    restore_section=$(awk '
        /^### Restore from Backup$/ { in_sec = 1; next }
        in_sec && /^##/ { exit }
        in_sec { print }
    ' "$guide")
    [[ -n "$restore_section" ]] || fail "$guide_name is missing the Restore from Backup section"
    if ! grep -Fq 'workflow' <<< "$restore_section" ||
        ! grep -Fq 'To restore from backup:' <<< "$restore_section"; then
        fail "$guide_name Restore from Backup does not point to workflow's printed restore command"
    fi
    if ! grep -Fq 'expand' <<< "$restore_section" ||
        ! grep -Fq 'Backup saved to:' <<< "$restore_section"; then
        fail "$guide_name Restore from Backup does not point to expand's printed backup path"
    fi

    guide_cp_cmd=$(awk '
        /^```bash$/ { in_code = 1; next }
        in_code && /^```$/ { exit }
        in_code && $0 !~ /^[[:space:]]*(#|$)/ { print; exit }
    ' <<< "$restore_section")
    [[ -n "$guide_cp_cmd" ]] ||
        fail "$guide_name Restore from Backup has no restore command example"

    cp "$restore_tmp/checkout-wf.updated" "$restore_tmp/checkout-wf/lib/tool-mapping.sh"
    cp "$restore_tmp/checkout-exp.updated" "$restore_tmp/checkout-exp/lib/tool-mapping.sh"

    if ! (
        cd "$restore_tmp" || exit 1
        export TMPDIR="$restore_tmp"
        bash -c "$wf_restore_cmd"
    ) >| "$restore_tmp/restore-wf.out" 2>&1; then
        fail "workflow restore command from $guide_name failed" "$restore_tmp/restore-wf.out"
    fi
    cmp -s "$restore_tmp/checkout-wf.orig" "$restore_tmp/checkout-wf/lib/tool-mapping.sh" ||
        fail "following $guide_name for workflow did not restore checkout-wf's exact pre-update bytes"
    cmp -s "$restore_tmp/checkout-exp.updated" "$restore_tmp/checkout-exp/lib/tool-mapping.sh" ||
        fail "restoring checkout-wf modified checkout-exp"

    run_expand_restore="${guide_cp_cmd//<backup-path>/$restore_placeholder}"
    if ! (
        cd "$restore_tmp/checkout-exp" || exit 1
        export TMPDIR="$restore_tmp" RESTORE_BACKUP="$exp_backup"
        bash -c "$run_expand_restore"
    ) >| "$restore_tmp/restore-exp.out" 2>&1; then
        fail "expand restore command from $guide_name failed" "$restore_tmp/restore-exp.out"
    fi
    cmp -s "$restore_tmp/checkout-exp.orig" "$restore_tmp/checkout-exp/lib/tool-mapping.sh" ||
        fail "following $guide_name for expand did not restore checkout-exp's exact pre-update bytes"
    cmp -s "$restore_tmp/checkout-wf.orig" "$restore_tmp/checkout-wf/lib/tool-mapping.sh" ||
        fail "restoring checkout-exp modified checkout-wf"
done

# A case arm outside the one-line `name) echo "pkg" ;;` form stops the update before anything is
# staged, since the rebuilt file would drop it; the one-line rewrite of the same arm then applies.
arm_checkout="$tmp/arm-checkout"
cp -a "$repo" "$arm_checkout"
arm_live="$arm_checkout/lib/tool-mapping.sh"
arm_rows=(
    "alternation|py|py3) echo \"python\" ;;"
    "single-quoted|py) echo 'python' ;;"
    "changed default|*) echo \"lib\$1\" ;;"
    "empty default|*) ;;"
)
for row in "${arm_rows[@]}"; do
    arm_name="${row%%|*}"
    arm_line="${row#*|}"
    cat >| "$arm_live" <<EOF
#!/bin/bash
# Hand-edited mapping
map_tool_to_package() {
    case "\$1" in
        kept-tool) echo "kept-pkg" ;;
        $arm_line
        *) echo "\$1" ;;
    esac
}
EOF
    cp "$arm_live" "$arm_checkout/arm.want"
    rm -f "$arm_checkout/arm.orig"
    ln "$arm_live" "$arm_checkout/arm.orig"
    for entry in apply expand; do
        arm_out="$arm_checkout/$arm_name-$entry.out"
        if [[ "$entry" == apply ]]; then
            (
                export TMPDIR="$arm_checkout/tmp-$arm_name"
                mkdir -p "$TMPDIR"
                # shellcheck source=/dev/null
                source "$arm_checkout/lib/expand-mapping.sh" || exit 1
                printf '%s\n' 'added-tool:added-pkg' >| "$MAPPING_OUTPUT"
                apply_expanded_mapping
            ) >| "$arm_out" 2>&1
        else
            TMPDIR="$arm_checkout/tmp-$arm_name" "$arm_checkout/scripts/update-mapping" expand >| "$arm_out" 2>&1
        fi
        arm_rc=$?
        (( arm_rc != 0 )) || fail "$entry accepted a mapping with an $arm_name arm" "$arm_out"
        grep -Fq "tool-mapping.sh:6: unsupported case arm: $arm_line" "$arm_out" ||
            fail "$entry did not name the $arm_name arm" "$arm_out"
        if grep -Fq 'Updated lib/tool-mapping.sh' "$arm_out"; then
            fail "$entry reported an update for an $arm_name arm" "$arm_out"
        fi
        cmp -s "$arm_checkout/arm.want" "$arm_live" || fail "$entry changed the mapping with an $arm_name arm"
        [[ "$arm_live" -ef "$arm_checkout/arm.orig" ]] || fail "$entry replaced the mapping inode for an $arm_name arm"
        if compgen -G "$arm_checkout/lib/.tool-mapping.sh.*" >/dev/null; then
            fail "$entry left a staged library behind for an $arm_name arm"
        fi
    done
done
cat >| "$arm_live" <<'EOF'
#!/bin/bash
map_tool_to_package() {
    case "$1" in
        kept-tool) echo "kept-pkg" ;;
        py) echo "python" ;; # rewritten in the one-line form
        py3) echo "python" ;;
        *) echo "$1" ;;
    esac
}
EOF
mkdir -p "$arm_checkout/tmp-rewritten"
if ! TMPDIR="$arm_checkout/tmp-rewritten" TEST_OWNER="arm-owner" \
    "$arm_checkout/scripts/update-mapping" expand >| "$arm_checkout/rewritten.out" 2>&1; then
    fail "expand refused the one-line rewrite of the arm" "$arm_checkout/rewritten.out"
fi
for pair in kept-tool:kept-pkg py:python py3:python getopt:arm-owner; do
    got=$(bash -c 'source "$1"; map_tool_to_package "$2"' _ "$arm_live" "${pair%%:*}") ||
        fail "could not use the library after the one-line rewrite"
    [[ "$got" == "${pair#*:}" ]] || fail "after the one-line rewrite ${pair%%:*} mapped to [$got], want ${pair#*:}"
done

# Two arms for one name with different packages stop the update before anything is staged: the
# rebuilt file is sorted, so the dead arm could come first and silently revert the mapping.
dup_checkout="$tmp/dup-checkout"
cp -a "$repo" "$dup_checkout"
dup_live="$dup_checkout/lib/tool-mapping.sh"
cat >| "$dup_live" <<'EOF'
#!/bin/bash
# Hand-edited mapping
map_tool_to_package() {
    case "$1" in
        kept-tool) echo "kept-pkg" ;;
        dup-tool) echo "pkg-new" ;;
        dup-tool) echo "pkg-old" ;;
        *) echo "$1" ;;
    esac
}
EOF
cp "$dup_live" "$dup_checkout/dup.want"
ln "$dup_live" "$dup_checkout/dup.orig"
for entry in apply expand; do
    dup_out="$dup_checkout/dup-$entry.out"
    mkdir -p "$dup_checkout/tmp-dup-$entry"
    if [[ "$entry" == apply ]]; then
        (
            export TMPDIR="$dup_checkout/tmp-dup-$entry"
            # shellcheck source=/dev/null
            source "$dup_checkout/lib/expand-mapping.sh" || exit 1
            printf '%s\n' 'added-tool:added-pkg' >| "$MAPPING_OUTPUT"
            apply_expanded_mapping
        ) >| "$dup_out" 2>&1
    else
        TMPDIR="$dup_checkout/tmp-dup-$entry" "$dup_checkout/scripts/update-mapping" expand >| "$dup_out" 2>&1
    fi
    dup_rc=$?
    (( dup_rc != 0 )) || fail "$entry accepted a mapping with two arms for dup-tool" "$dup_out"
    grep -Fq "tool-mapping.sh:7: duplicate case arm for dup-tool (first arm at line 6)" "$dup_out" ||
        fail "$entry did not name both dup-tool arms" "$dup_out"
    if grep -Fq 'Updated lib/tool-mapping.sh' "$dup_out"; then
        fail "$entry reported an update for a duplicate arm" "$dup_out"
    fi
    cmp -s "$dup_checkout/dup.want" "$dup_live" || fail "$entry changed the mapping with a duplicate arm"
    [[ "$dup_live" -ef "$dup_checkout/dup.orig" ]] || fail "$entry replaced the mapping inode for a duplicate arm"
    if compgen -G "$dup_checkout/lib/.tool-mapping.sh.*" >/dev/null; then
        fail "$entry left a staged library behind for a duplicate arm"
    fi
done
# An exact repeat changes nothing and collapses to one arm; removing the dead arm then applies.
for dup_variant in repeat removed; do
    if [[ "$dup_variant" == repeat ]]; then
        dup_second='dup-tool) echo "pkg-new" ;;'
    else
        dup_second=''
    fi
    cat >| "$dup_live" <<EOF
#!/bin/bash
map_tool_to_package() {
    case "\$1" in
        kept-tool) echo "kept-pkg" ;;
        dup-tool) echo "pkg-new" ;;
        $dup_second
        *) echo "\$1" ;;
    esac
}
EOF
    mkdir -p "$dup_checkout/tmp-$dup_variant"
    if ! TMPDIR="$dup_checkout/tmp-$dup_variant" TEST_OWNER="dup-owner" \
        "$dup_checkout/scripts/update-mapping" expand >| "$dup_checkout/$dup_variant.out" 2>&1; then
        fail "expand refused the mapping after the dead arm was $dup_variant" "$dup_checkout/$dup_variant.out"
    fi
    dup_arms=$(command grep -c '^[[:space:]]*dup-tool)' "$dup_live") || true
    [[ "$dup_arms" == 1 ]] || fail "after the $dup_variant update dup-tool has $dup_arms arms, want 1"
    for pair in kept-tool:kept-pkg dup-tool:pkg-new getopt:dup-owner; do
        got=$(bash -c 'source "$1"; map_tool_to_package "$2"' _ "$dup_live" "${pair%%:*}") ||
            fail "could not use the library after the $dup_variant update"
        [[ "$got" == "${pair#*:}" ]] || fail "after the $dup_variant update ${pair%%:*} mapped to [$got], want ${pair#*:}"
    done
done

# update-mapping runs under set -euo pipefail and exits non-zero when tool-mapping.sh is missing.
grep -Fxq 'set -euo pipefail' "$repo/scripts/update-mapping" || fail "scripts/update-mapping is not in set -euo pipefail mode"
rm -f "$mapping"
if "$repo/scripts/update-mapping" status >| "$tmp/missing-map.out" 2>| "$tmp/missing-map.err"; then
    fail "update-mapping status succeeded with missing tool-mapping.sh" "$tmp/missing-map.out"
fi
