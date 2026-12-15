#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen test mode-specific logic

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

init_error_trap

if ! declare -F aurgen_validate_report_dirs >/dev/null; then
    # shellcheck source=/dev/null
    source "${BASH_SOURCE[0]%/*}/clean.sh" || return 1
fi

test_namcap_pkgbuild() {
    namcap_report "$1"
}

_test_print_json() {
    local ok_bool="$1" errors_count="$2" namcap_bool="$3"
    shift 3
    local -a mode_entries=("$@")
    local i
    printf '{"ok":%s,"errors":%s,"namcap_available":%s,"modes":[' "$ok_bool" "$errors_count" "$namcap_bool"
    for (( i = 0; i < ${#mode_entries[@]}; i++ )); do
        if (( i > 0 )); then
            printf ','
        fi
        printf '%s' "${mode_entries[$i]}"
    done
    printf ']}\n'
}

mode_test() {
    local report_dir relative_dir diff_file
    local -a reports=()
    aurgen_validate_report_dirs "$TEST_DIR" "$GOLDEN_DIR" || exit 1
    # Sourced callers can name a fresh directory for their reports. Claim it
    # exclusively; an existing directory (and aur/test itself) is shared.
    relative_dir=$(command -p realpath -m --relative-to="$AUR_DIR" -- "$TEST_DIR") || exit 1
    if [[ "$relative_dir" != test ]] && mkdir -m 700 -- "$TEST_DIR" 2>/dev/null; then
        report_dir="$TEST_DIR"
    else
        mkdir -p -- "$TEST_DIR" || exit 1
        report_dir=$(command -p mktemp -d -- "$TEST_DIR/run.XXXXXXXX") || exit 1
    fi
    log "${SILVER}[test] Running all modes in dry-run mode to check for errors.${RESET}"
    TEST_ERRORS=0
    namcap_available=0
    if command -v namcap >/dev/null 2>&1; then
        namcap_available=1
    elif [[ "${AURGEN_STRICT:-0}" == "1" ]]; then
        # --strict fails closed: a gate that skipped namcap must not pass.
        err "[test] namcap not found; --strict requires it. Install it with: sudo pacman -S namcap"
        TEST_ERRORS=$((TEST_ERRORS + 1))
    elif (( ${AURGEN_JSON:-0} )); then
        hint namcap test >&2
    else
        hint namcap test
    fi
    # Child --dry-run runs write aur/dry-run/. Published files stay in aur/.
    # Keep the existing .prev snapshots throughout the test.
    export AURGEN_KEEP_PREV=1
    # The children skip GitHub probes, so the gate does not depend on network or gh login.
    # golden sets the same marker, so both see the same pkgdesc and release tag, and neither
    # takes the published aur/PKGBUILD as the previous version when it resolves pkgrel.
    export _AURGEN_OFFLINE_DRY_RUN=1
    local -a TEST_JSON_MODES=() TEST_GOLDEN_SUMMARY=()
    for test_mode in local aur git; do
        local mode_errors_before="$TEST_ERRORS"
        log "${SILVER}--- Testing \"$test_mode\" mode ---${RESET}"
        GOLDEN_FILE="$GOLDEN_DIR/PKGBUILD.$test_mode.golden"
        # An existing golden counts as mismatched until diff proves a match, so a
        # child that fails before the comparison also reports mismatched.
        local golden_status="skipped_missing"
        if [[ -f "$GOLDEN_FILE" ]]; then
            golden_status="mismatched"
        fi
        TEST_LOG_FILE="$report_dir/test-$test_mode.log"
        reports+=("$TEST_LOG_FILE")
        _old_ci=${CI:-}
        export CI=1
        # Golden files hold the test key; a caller's GPG_KEY_ID would reach validpgpkeys.
        if GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN "$AURGEN_BIN" --dry-run "$test_mode" > "$TEST_LOG_FILE" 2>&1; then
            log "${GREEN}[test] ✓ $test_mode mode passed${RESET}"
            # --- Begin golden PKGBUILD diff ---
            GENERATED_PKG="$AUR_DIR/dry-run/PKGBUILD"
            if [[ -f "$GOLDEN_FILE" ]]; then
                diff_file="$report_dir/diff-$test_mode.log"
                reports+=("$diff_file")
                if ! diff -u <(tail -n +2 "$GOLDEN_FILE") "$GENERATED_PKG" > "$diff_file"; then
                    err "[test] ✗ $test_mode PKGBUILD does not match golden file! See \"$diff_file\""
                    cat "$diff_file" >&2
                    TEST_ERRORS=$((TEST_ERRORS + 1))
                else
                    golden_status="matched"
                    log "${GREEN}[test] ✓ $test_mode PKGBUILD matches golden file.${RESET}"
                fi
            elif [[ "${AURGEN_STRICT:-0}" == "1" ]]; then
                # --strict fails closed: a skipped regression comparison must not pass.
                err "[test] ✗ Golden file \"$GOLDEN_FILE\" not found; --strict requires it for \"$test_mode\". Run aurgen golden to create it."
                TEST_ERRORS=$((TEST_ERRORS + 1))
            else
                warn "[test] Golden file \"$GOLDEN_FILE\" not found. Skipping PKGBUILD diff for \"$test_mode\"."
            fi
            # --- End golden PKGBUILD diff ---
            if (( namcap_available )); then
                # E: lines already increment TEST_ERRORS; keep going after a failure.
                test_namcap_pkgbuild "$AUR_DIR/dry-run/PKGBUILD" || true
            fi
        else
            err "[test] ✗ $test_mode mode failed"
            TEST_ERRORS=$((TEST_ERRORS + 1))
            warn "Error output for $test_mode is in: \"$TEST_LOG_FILE\""
            cat "$TEST_LOG_FILE" >&2 || true
        fi
        if [[ -n $_old_ci ]]; then
            export CI="$_old_ci"
        else
            unset CI
        fi
        cat -- "$TEST_LOG_FILE" >> "$AURGEN_LOG"
        debug "[test] Log for $test_mode: $TEST_LOG_FILE"
        local mode_ok_json="true"
        if (( TEST_ERRORS > mode_errors_before )); then
            mode_ok_json="false"
        fi
        TEST_JSON_MODES+=("{\"mode\":\"$(_aurgen_json_escape "$test_mode")\",\"ok\":$mode_ok_json,\"golden_status\":\"$golden_status\"}")
        case "$golden_status" in
            matched) TEST_GOLDEN_SUMMARY+=("$test_mode: matched (ran)") ;;
            mismatched) TEST_GOLDEN_SUMMARY+=("$test_mode: mismatched (ran, or the mode failed first)") ;;
            *) TEST_GOLDEN_SUMMARY+=("$test_mode: skipped_missing (skipped, no golden file; run aurgen golden)") ;;
        esac
    done
    unset AURGEN_KEEP_PREV _AURGEN_OFFLINE_DRY_RUN
    # Additional: Test invalid/nonsense command-line arguments
    log "${SILVER}[test] Running invalid argument tests...${RESET}"
    INVALID_ARGS_LIST=(
        "-0"
        "-1"
        "--usagex"
        "-X"
        "-0 local"
        "-1 aur"
        "--usagex git"
        "-X lint"
        "-n -0 local"
        "-a --usagex aur"
        "-d -X test"
        "-n -a -1"
        "--no-color --usagex"
        "-n -a -X lint"
        "-d --usagex test"
    )
    for invalid_args_str in "${INVALID_ARGS_LIST[@]}"; do
        read -r -a invalid_args <<< "$invalid_args_str"
        TEST_LOG_FILE="$report_dir/test-invalid-$(echo "$invalid_args_str" | tr ' /' '__').log"
        reports+=("$TEST_LOG_FILE")
        debug "[test] Testing invalid args: $invalid_args_str"
        if "$AURGEN_BIN" "${invalid_args[@]}" >"$TEST_LOG_FILE" 2>&1; then
            err "[test] ✗ Invalid args '$invalid_args_str' did NOT fail as expected!"
            TEST_ERRORS=$((TEST_ERRORS + 1))
            cat "$TEST_LOG_FILE" >&2
        else
            log "${GREEN}[test] ✓ Invalid args '$invalid_args_str' failed as expected.${RESET}"
        fi
        cat -- "$TEST_LOG_FILE" >> "$AURGEN_LOG"
        debug "[test] Log for invalid args '$invalid_args_str': $TEST_LOG_FILE"
    done
    # Only a finished run's reports are eligible for aurgen clean.
    printf '%s\n' "${reports[@]##*/}" > "$report_dir/.reports.tmp" || exit 1
    mv -T -- "$report_dir/.reports.tmp" "$report_dir/.aurgen-reports" || exit 1
    if (( ${AURGEN_JSON:-0} )); then
        local test_ok_json="false"
        (( TEST_ERRORS == 0 )) && test_ok_json="true"
        local namcap_json="false"
        (( namcap_available )) && namcap_json="true"
        _test_print_json "$test_ok_json" "$TEST_ERRORS" "$namcap_json" "${TEST_JSON_MODES[@]}"
    fi
    # Say which checks ran, so a smoke pass is not read as regression coverage.
    local golden_line
    for golden_line in "${TEST_GOLDEN_SUMMARY[@]}"; do
        log "[test] Golden PKGBUILD $golden_line"
    done
    if (( namcap_available )); then
        log "[test] namcap: ran on each generated PKGBUILD"
    elif [[ "${AURGEN_STRICT:-0}" == "1" ]]; then
        log "[test] namcap: missing (not installed; an error under --strict)"
    else
        log "[test] namcap: skipped (not installed)"
    fi
    if [[ $TEST_ERRORS -eq 0 ]]; then
        log "${GREEN}[test] ✓ All test modes passed successfully!${RESET}"
    else
        err "[test] ✗ $TEST_ERRORS test mode(s) failed"
        exit 1
    fi
    exit 0
}
