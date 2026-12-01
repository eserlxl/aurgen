#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -euo pipefail

tests_dir="$(dirname "$(realpath "$0")")"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

mkdir "$tmp"/{bin,empty,passing,failing}
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/gpgconf"
chmod +x "$tmp/bin/gpgconf"
export PATH="$tmp/bin:$PATH" TMPDIR="$tmp"

printf 'exit 0\n' > "$tmp/passing/test-pass.sh"
cp -- "$tmp/passing/test-pass.sh" "$tmp/failing/"
printf 'exit 1\n' > "$tmp/failing/test-fail.sh"

check_suite() {
    local suite="$1" expected_result="$2" summary="$3"
    local output result=success
    cp -- "$tests_dir/run.sh" "$tmp/$suite/run.sh"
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
