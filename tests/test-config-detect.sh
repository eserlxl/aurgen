#!/bin/bash
# Verify read-only aurgen config detect project inspection behavior.
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-config-detect.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home"
export XDG_CONFIG_HOME="$tmp/config"
export XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
export GNUPGHOME="$tmp/gnupg"
export AURGEN_LOG="$tmp/aurgen.log"
export AURGEN_ERROR_LOG="$tmp/aurgen-error.log"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
mkdir -m 700 "$GNUPGHOME"

unset GIT_CONFIG GIT_CONFIG_SYSTEM GIT_CONFIG_PARAMETERS SSH_AUTH_SOCK SSH_AGENT_PID GPG_TTY GPG_AGENT_INFO \
      RELEASE AURGEN_LIB_DIR AURGEN_MODE AURGEN_PUSH_TAG AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV \
      AURGEN_CHROOT_DIR AURGEN_NOCHECK AURGEN_MAKEPKG_FLAGS AURGEN_CONFIG_FILE \
      AURGEN_CONFIG_ACTION AURGEN_JSON AURGEN_STATUS_DIFF AURGEN_TEST_DESC AURGEN_TEST_GH_DESC \
      GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
      ALLOW_DIRTY DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH nocheck build_only \
      OUT_DIR AUR_DIR PROJECT_ROOT PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO \
      PKG_NAME PKG_DESCRIPTION PKG_URL PKG_EPOCH PKG_GPG_KEY PKG_INSTALL PKG_CHECK \
      PKG_SOURCE PKG_DEPENDS PKG_OPTDEPENDS PKG_MAKEDEPENDS PKG_CHECKDEPENDS PKG_CONFLICTS \
      PKG_PROVIDES PKG_REPLACES PKG_OPTIONS PKG_BACKUP PKG_ARCH PKG_LICENSE \
      PKG_INSTALL_VARS PKG_POST_PACKAGE PKG_KEEP COLOR NO_COLOR CI DEBUG_LEVEL

export NO_COLOR=1

stub="$tmp/stub-bin"
trace="$tmp/forbidden.log"
mkdir -p "$stub"
: >| "$trace"
for tool in gh pacman curl makepkg; do
    cat >| "$stub/$tool" <<EOF
#!/bin/bash
printf 'forbidden %s %s\n' "$tool" "\$*" >> "$trace"
exit 99
EOF
    chmod +x "$stub/$tool"
done

run_aurgen() {
    local repo="$1" out="$2" err="$3"
    shift 3
    (
        cd "$repo" || exit 1
        PATH="$stub:$PATH" "$ROOT/bin/aurgen" "$@"
    ) >|"$out" 2>|"$err"
}

fail_with() {
    echo "$1" >&2
    shift
    local f
    for f in "$@"; do
        [[ -e "$f" ]] || continue
        echo "--- $f ---" >&2
        cat "$f" >&2
    done
    exit 1
}

# 1. config help documents detect
"$ROOT/bin/aurgen" config help >|"$tmp/help.out" 2>|"$tmp/help.err" || fail_with "config help failed" "$tmp/help.err"
grep -Fq "detect" "$tmp/help.err" || fail_with "config help did not list detect" "$tmp/help.err"

# 2. Empty 0-commit repo: non-mutating (aur/ absent), clean fallback detection
empty_repo="$tmp/empty-repo"
mkdir -p "$empty_repo"
git -C "$empty_repo" init -q -b main
git -C "$empty_repo" remote add origin "https://github.com/example/empty-demo.git"

run_aurgen "$empty_repo" "$tmp/empty.out" "$tmp/empty.err" config detect || \
    fail_with "config detect failed on empty 0-commit repo" "$tmp/empty.out" "$tmp/empty.err"
[[ ! -e "$empty_repo/aur" ]] || fail_with "config detect created aur/ on empty repo"
grep -Fxq "  pkgname: empty-demo" "$tmp/empty.out" || fail_with "missing pkgname on empty repo" "$tmp/empty.out"
grep -Fxq "  version: 1.0.0 (source: fallback)" "$tmp/empty.out" || fail_with "missing fallback version" "$tmp/empty.out"
grep -Fxq "  aur_pkgbuild: absent" "$tmp/empty.out" || fail_with "unexpected aur_pkgbuild on empty repo" "$tmp/empty.out"
grep -Fq "aurgen config init" "$tmp/empty.out" || fail_with "missing config init recommendation" "$tmp/empty.out"
# -n is --no-color; the dry-run hint must name -d, or users run a real build and install.
grep -Fq "'aurgen -d local' to dry-run" "$tmp/empty.out" || fail_with "dry-run hint does not name -d" "$tmp/empty.out"
! grep -Fq "aurgen -n local" "$tmp/empty.out" || fail_with "dry-run hint names -n (--no-color)" "$tmp/empty.out"
[[ ! -s "$trace" ]] || fail_with "config detect invoked network/Arch tool on empty repo" "$trace"

# 3. Copy-based shell repo: detects version, description, license, copy_dirs, depends, optdepends, filters base-devel
script_repo="$tmp/script-repo"
mkdir -p "$script_repo/bin" "$script_repo/lib"
git -C "$script_repo" init -q -b main
git -C "$script_repo" config user.name Tester
git -C "$script_repo" config user.email test@example.com
git -C "$script_repo" config commit.gpgsign false
git -C "$script_repo" remote add origin "https://github.com/example/script-demo.git"

cat >| "$script_repo/bin/script-demo" <<'EOF'
#!/bin/bash
set -euo pipefail
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck "$0"
fi
jq -n '{}'
EOF
chmod +x "$script_repo/bin/script-demo"
printf 'printf "helper\\n"\n' >| "$script_repo/lib/util.sh"
printf '1.2.3\n' >| "$script_repo/VERSION"
cat >| "$script_repo/LICENSE" <<'EOF'
Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:
The MIT License (MIT)
EOF
cat >| "$script_repo/README.md" <<'EOF'
# script-demo

Fast offline script demo tool.

## Build Dependencies

Required: `make`, `cmake`
EOF
git -C "$script_repo" add bin/script-demo lib/util.sh VERSION LICENSE README.md
git -C "$script_repo" commit -q -m "init"

run_aurgen "$script_repo" "$tmp/script.out" "$tmp/script.err" -n config detect || \
    fail_with "config detect failed on script repo" "$tmp/script.out" "$tmp/script.err"
[[ ! -e "$script_repo/aur" ]] || fail_with "config detect created aur/ on script repo"
grep -Fxq "  version: 1.2.3 (source: version-file)" "$tmp/script.out" || fail_with "wrong version" "$tmp/script.out"
grep -Fxq "  description: Fast offline script demo tool. (source: README.md)" "$tmp/script.out" || fail_with "wrong description" "$tmp/script.out"
grep -Fxq "  license: MIT (file: LICENSE)" "$tmp/script.out" || fail_with "wrong license" "$tmp/script.out"
grep -Fxq "  build_system: none" "$tmp/script.out" || fail_with "wrong build_system" "$tmp/script.out"
grep -Fxq "  install_mode: copy-rules" "$tmp/script.out" || fail_with "wrong install_mode" "$tmp/script.out"
grep -Fxq "  arch: any (script/data)" "$tmp/script.out" || fail_with "wrong arch" "$tmp/script.out"
grep -Eq '^  depends: .*bash.*jq|^  depends: .*jq.*bash' "$tmp/script.out" || fail_with "missing bash/jq runtime depends" "$tmp/script.out"
grep -Fq "optdepends_suggestions: shellcheck (shellcheck)" "$tmp/script.out" || fail_with "missing shellcheck optdepends suggestion" "$tmp/script.out"
grep -Fxq "  makedepends: cmake" "$tmp/script.out" || fail_with "base-devel make should be filtered leaving cmake" "$tmp/script.out"
grep -Fq "bin -> usr/bin (755), lib -> usr/lib/\$pkgname (644)" "$tmp/script.out" || fail_with "missing matching copy_dirs" "$tmp/script.out"
[[ ! -s "$trace" ]] || fail_with "config detect invoked network/Arch tool on script repo" "$trace"

# 4. Compiled build-system repo (Rust)
rust_repo="$tmp/rust-repo"
mkdir -p "$rust_repo/src"
git -C "$rust_repo" init -q -b main
git -C "$rust_repo" config user.name Tester
git -C "$rust_repo" config user.email test@example.com
git -C "$rust_repo" config commit.gpgsign false
git -C "$rust_repo" remote add origin "https://github.com/example/rust-demo.git"
cat >| "$rust_repo/Cargo.toml" <<'EOF'
[package]
name = "rust-demo"
version = "0.4.0"
description = "Small Rust CLI helper"
EOF
printf 'fn main() {}\n' >| "$rust_repo/src/main.rs"
git -C "$rust_repo" add Cargo.toml src/main.rs
git -C "$rust_repo" commit -q -m "rust init"

run_aurgen "$rust_repo" "$tmp/rust.out" "$tmp/rust.err" config detect || \
    fail_with "config detect failed on rust repo" "$tmp/rust.out" "$tmp/rust.err"
grep -Fxq "  build_system: rust" "$tmp/rust.out" || fail_with "expected rust build_system" "$tmp/rust.out"
grep -Fxq "  install_mode: build-system" "$tmp/rust.out" || fail_with "expected build-system install_mode" "$tmp/rust.out"
grep -Fxq "  arch: x86_64 aarch64 (compiled)" "$tmp/rust.out" || fail_with "expected x86_64 aarch64 arch" "$tmp/rust.out"
grep -Fxq "  description: Small Rust CLI helper (source: Cargo.toml)" "$tmp/rust.out" || fail_with "expected Cargo.toml description" "$tmp/rust.out"
grep -Fxq "  check: cargo test --release" "$tmp/rust.out" || fail_with "expected cargo test check command" "$tmp/rust.out"
grep -Fxq "  makedepends: rust" "$tmp/rust.out" || fail_with "expected rust makedepends" "$tmp/rust.out"
grep -Fxq "  copy_dirs: none" "$tmp/rust.out" || fail_with "expected copy_dirs: none" "$tmp/rust.out"

# 5. Unimported aur/PKGBUILD notice + non-modification
mkdir -p "$script_repo/aur"
cat >| "$script_repo/aur/PKGBUILD" <<'EOF'
pkgname=custom-script-demo
pkgver=1.2.3
pkgrel=1
EOF
pkg_before="$(cksum "$script_repo/aur/PKGBUILD")"
run_aurgen "$script_repo" "$tmp/import-hint.out" "$tmp/import-hint.err" config detect || \
    fail_with "config detect failed with aur/PKGBUILD" "$tmp/import-hint.out" "$tmp/import-hint.err"
pkg_after="$(cksum "$script_repo/aur/PKGBUILD")"
[[ "$pkg_before" == "$pkg_after" ]] || fail_with "config detect modified aur/PKGBUILD"
[[ ! -e "$script_repo/aur/aurgen.install.yaml" ]] || fail_with "config detect created aurgen.install.yaml"
grep -Fxq "  aur_pkgbuild: present (unimported)" "$tmp/import-hint.out" || fail_with "missing unimported PKGBUILD status" "$tmp/import-hint.out"
grep -Fq "aurgen config import" "$tmp/import-hint.out" || fail_with "missing config import guidance" "$tmp/import-hint.out"

# 5b. aurgen's own output: a build run writes the default config (package: commented
# out) and leaves PKGBUILD.0 and its stamp beside aur/PKGBUILD; that is not a recipe
# to import.
run_aurgen "$script_repo" "$tmp/gen-config.out" "$tmp/gen-config.err" -n config generate || \
    fail_with "config generate failed" "$tmp/gen-config.out" "$tmp/gen-config.err"
if grep -Eq '^package:' "$script_repo/aur/aurgen.install.yaml"; then
    fail_with "the default config should keep package: commented out" "$script_repo/aur/aurgen.install.yaml"
fi
for marker in PKGBUILD.0 .PKGBUILD.0.stamp; do
    : >| "$script_repo/aur/$marker"
    run_aurgen "$script_repo" "$tmp/generated.out" "$tmp/generated.err" config detect || \
        fail_with "config detect failed with a generated aur/PKGBUILD" "$tmp/generated.out" "$tmp/generated.err"
    grep -Fxq "  aur_pkgbuild: present (generated)" "$tmp/generated.out" || \
        fail_with "a generated aur/PKGBUILD ($marker) should be reported as generated" "$tmp/generated.out"
    if grep -Fq "aurgen config import" "$tmp/generated.out"; then
        fail_with "a generated aur/PKGBUILD ($marker) should not get the import hint" "$tmp/generated.out"
    fi
    rm -f -- "$script_repo/aur/$marker"
done
rm -f -- "$script_repo/aur/aurgen.install.yaml" "$script_repo/aur/aurgen.install.yaml.example" "$script_repo/aur/.gitignore"

# 6. -c missing.yaml fails; -c custom.yaml reflects configured overrides; extra arg fails
if run_aurgen "$script_repo" "$tmp/miss.out" "$tmp/miss.err" -c custom/missing.yaml config detect; then
    fail_with "config detect succeeded on missing -c file" "$tmp/miss.out" "$tmp/miss.err"
fi
grep -Fq "Configuration file not found" "$tmp/miss.err" || fail_with "missing config error mismatch" "$tmp/miss.err"

mkdir -p "$script_repo/custom"
cat >| "$script_repo/custom/override.yaml" <<'EOF'
package:
  name: custom-demo
  description: Override description
  arch: [x86_64]
EOF
run_aurgen "$script_repo" "$tmp/custom.out" "$tmp/custom.err" -c custom/override.yaml config detect || \
    fail_with "config detect failed with custom -c file" "$tmp/custom.out" "$tmp/custom.err"
grep -Fxq "  pkgname: custom-demo" "$tmp/custom.out" || fail_with "-c override pkgname missing" "$tmp/custom.out"
grep -Fxq "  arch: x86_64 (configured)" "$tmp/custom.out" || fail_with "-c override arch missing" "$tmp/custom.out"
grep -Fq "; configured: Override description" "$tmp/custom.out" || fail_with "-c override description missing" "$tmp/custom.out"

if run_aurgen "$script_repo" "$tmp/extra.out" "$tmp/extra.err" config detect unexpected; then
    fail_with "config detect accepted unexpected positional argument" "$tmp/extra.out" "$tmp/extra.err"
fi

# 7. --json config detect emits valid structured JSON without mutating repo and keeps RELEASE=0 banners on stderr
(
    cd "$empty_repo" || exit 1
    RELEASE=0 PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json config detect
) >|"$tmp/json-empty.out" 2>|"$tmp/json-empty.err" || fail_with "--json config detect failed on empty repo" "$tmp/json-empty.out" "$tmp/json-empty.err"
[[ ! -e "$empty_repo/aur" ]] || fail_with "--json config detect created aur/ on empty repo"
grep -Fq 'DEVELOPMENT mode' "$tmp/json-empty.err" || fail_with "--json config detect leaked/omitted dev info on stderr" "$tmp/json-empty.err"
python3 - "$tmp/json-empty.out" <<'PY' || fail_with "--json config detect empty output invalid" "$tmp/json-empty.out"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d["pkgname"] == "empty-demo", d
assert d["config"]["exists"] is False, d
assert d["version"] == {"value": "1.0.0", "source": "fallback"}, d
assert d["aur_pkgbuild"] == "absent", d
assert d["copy_rules"] == [], d
PY

(
    cd "$script_repo" || exit 1
    RELEASE=0 PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json config detect
) >|"$tmp/json-script.out" 2>|"$tmp/json-script.err" || fail_with "--json config detect failed on script repo" "$tmp/json-script.out" "$tmp/json-script.err"
python3 - "$tmp/json-script.out" <<'PY' || fail_with "--json config detect script output invalid" "$tmp/json-script.out"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d["pkgname"] == "script-demo", d
assert d["config"]["exists"] is False, d
assert d["aur_pkgbuild"] == "present (unimported)", d
assert d["description"]["configured"] is None, d
assert d["license"]["value"] == "MIT", d
assert d["license"]["found"] is True, d
assert d["build_system"] == "none", d
assert d["install_mode"] == "copy-rules", d
assert d["arch"] == {"value": "any", "source": "script/data"}, d
assert "bash" in d["depends"]["packages"] and "jq" in d["depends"]["packages"], d
assert any("shellcheck" in s for s in d["optdepends_suggestions"]), d
assert d["makedepends"]["packages"] == ["cmake"], d
srcs = {r["source"]: r for r in d["copy_rules"]}
assert srcs["bin"]["permissions"] == "755" and srcs["bin"]["destination"] == "usr/bin", srcs
assert srcs["lib"]["permissions"] == "644", srcs
PY

# A !name in package.makedepends drops that detected dependency from detect too, and
# a !name that matches nothing detected is reported.
mkdir -p "$script_repo/custom"
printf 'package:\n  makedepends: ["!cmake", "!nosuch"]\n' >| "$script_repo/custom/md-drop.yaml"
run_aurgen "$script_repo" "$tmp/md-drop.out" "$tmp/md-drop.err" -n -c custom/md-drop.yaml config detect || \
    fail_with "config detect failed with makedepends drops" "$tmp/md-drop.out" "$tmp/md-drop.err"
if grep -Eq '^  makedepends: ([^;]* )?cmake( |;|$)' "$tmp/md-drop.out"; then
    fail_with "config detect still lists a dropped makedepend" "$tmp/md-drop.out"
fi
grep -Fq "package.makedepends !nosuch matches no detected build dependency" "$tmp/md-drop.out" || \
    fail_with "config detect did not report an unmatched !name" "$tmp/md-drop.out" "$tmp/md-drop.err"
if grep -Fq "!cmake matches no" "$tmp/md-drop.out"; then
    fail_with "config detect reported a !name that matched" "$tmp/md-drop.out"
fi
(
    cd "$script_repo" || exit 1
    RELEASE=0 PATH="$stub:$PATH" "$ROOT/bin/aurgen" -c custom/md-drop.yaml --json config detect
) >|"$tmp/md-drop-json.out" 2>|"$tmp/md-drop-json.err" || fail_with "--json config detect failed with makedepends drops" "$tmp/md-drop-json.out" "$tmp/md-drop-json.err"
python3 - "$tmp/md-drop-json.out" <<'PY' || fail_with "--json config detect kept a dropped makedepend" "$tmp/md-drop-json.out"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["makedepends"]["packages"] == [], d
PY
rm -f "$script_repo/custom/md-drop.yaml"

(
    cd "$script_repo" || exit 1
    RELEASE=0 PATH="$stub:$PATH" "$ROOT/bin/aurgen" -c custom/override.yaml --json config detect
) >|"$tmp/json-override.out" 2>|"$tmp/json-override.err" || fail_with "--json config detect failed with -c override" "$tmp/json-override.out" "$tmp/json-override.err"
python3 - "$tmp/json-override.out" <<'PY' || fail_with "--json config detect override output invalid" "$tmp/json-override.out"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d["pkgname"] == "custom-demo", d
assert d["config"]["exists"] is True, d
assert d["aur_pkgbuild"] == "present (configured)", d
assert d["description"]["configured"] == "Override description", d
assert d["arch"] == {"value": "x86_64", "source": "configured"}, d
assert d["copy_rules"] == [], d
PY

if run_aurgen "$script_repo" "$tmp/json-extra.out" "$tmp/json-extra.err" --json config detect unexpected; then
    fail_with "--json config detect accepted unexpected positional argument" "$tmp/json-extra.out" "$tmp/json-extra.err"
fi

# 8. Compiled C project: assert both arches in text and --json output
c_repo="$tmp/c-repo"
mkdir -p "$c_repo"
git -C "$c_repo" init -q -b main
git -C "$c_repo" config user.name Tester
git -C "$c_repo" config user.email test@example.com
git -C "$c_repo" config commit.gpgsign false
git -C "$c_repo" remote add origin "https://github.com/example/c-demo.git"
cat >| "$c_repo/Makefile" <<'EOF'
all:
	cc -o c-demo main.c
EOF
cat >| "$c_repo/main.c" <<'EOF'
int main(void) { return 0; }
EOF
git -C "$c_repo" add Makefile main.c
git -C "$c_repo" commit -q -m "c init"

run_aurgen "$c_repo" "$tmp/c.out" "$tmp/c.err" config detect || \
    fail_with "config detect failed on C repo" "$tmp/c.out" "$tmp/c.err"
grep -Fxq "  arch: x86_64 aarch64 (compiled)" "$tmp/c.out" || fail_with "expected x86_64 aarch64 arch in C text output" "$tmp/c.out"
[[ ! -s "$trace" ]] || fail_with "config detect invoked network/Arch tool on C repo" "$trace"

(
    cd "$c_repo" || exit 1
    RELEASE=0 PATH="$stub:$PATH" "$ROOT/bin/aurgen" --json config detect
) >|"$tmp/json-c.out" 2>|"$tmp/json-c.err" || fail_with "--json config detect failed on C repo" "$tmp/json-c.out" "$tmp/json-c.err"
python3 - "$tmp/json-c.out" <<'PY' || fail_with "--json config detect C output invalid" "$tmp/json-c.out"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d["arch"] == {"value": "x86_64 aarch64", "source": "compiled"}, d
PY

# 9. A Makefile rule listing several targets counts as an install rule; a
# target-specific variable on the same targets does not.
printf 'all:\n\tcc -o c-demo main.c\ninstall uninstall check-paths:\n\t@true\n' >| "$c_repo/Makefile"
run_aurgen "$c_repo" "$tmp/multi.out" "$tmp/multi.err" config detect || \
    fail_with "config detect failed on a multi-target install rule" "$tmp/multi.out" "$tmp/multi.err"
grep -Fxq "  install_mode: build-system" "$tmp/multi.out" || fail_with "multi-target install rule not reported" "$tmp/multi.out"
printf 'all:\n\tcc -o c-demo main.c\ninstall uninstall: export X := y\n' >| "$c_repo/Makefile"
run_aurgen "$c_repo" "$tmp/tsv.out" "$tmp/tsv.err" config detect || \
    fail_with "config detect failed on a target-specific variable" "$tmp/tsv.out" "$tmp/tsv.err"
grep -Fxq "  install_mode: copy-rules" "$tmp/tsv.out" || fail_with "target-specific variable reported as an install rule" "$tmp/tsv.out"

# 10. Compiled sources without a detected build system get placeholder steps from
# gen_pkgbuild0, so detect must not present the project as no-build.
src_repo="$tmp/src-repo"
mkdir -p "$src_repo/src"
git -C "$src_repo" init -q -b main
git -C "$src_repo" remote add origin "https://github.com/example/src-demo.git"
printf 'int main(void) { return 0; }\n' >| "$src_repo/src/main.c"
printf '# src-demo\n' >| "$src_repo/README.md"
git -C "$src_repo" add src/main.c README.md
run_aurgen "$src_repo" "$tmp/src.out" "$tmp/src.err" config detect || \
    fail_with "config detect failed on compiled sources without a build system" "$tmp/src.out" "$tmp/src.err"
grep -Fxq "  build_system: unknown" "$tmp/src.out" || fail_with "expected unknown build_system" "$tmp/src.out"
grep -Fxq "  install_mode: placeholder" "$tmp/src.out" || fail_with "expected placeholder install_mode" "$tmp/src.out"
run_aurgen "$src_repo" "$tmp/json-src.out" "$tmp/json-src.err" --json config detect || \
    fail_with "--json config detect failed on compiled sources without a build system" "$tmp/json-src.out" "$tmp/json-src.err"
python3 - "$tmp/json-src.out" <<'PY' || fail_with "--json config detect output invalid for an unknown build system" "$tmp/json-src.out"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d["build_system"] == "unknown", d
assert d["install_mode"] == "placeholder", d
PY
# A helper script beside the sources changes nothing.
mkdir -p "$src_repo/tools"
printf 'print("x")\n' >| "$src_repo/tools/gen.py"
git -C "$src_repo" add tools/gen.py
run_aurgen "$src_repo" "$tmp/src-helper.out" "$tmp/src-helper.err" config detect || \
    fail_with "config detect failed on compiled sources with a helper script" "$tmp/src-helper.out" "$tmp/src-helper.err"
grep -Fxq "  build_system: unknown" "$tmp/src-helper.out" || fail_with "tools/gen.py hid the compiled sources" "$tmp/src-helper.out"
grep -Fxq "  install_mode: placeholder" "$tmp/src-helper.out" || fail_with "tools/gen.py changed the placeholder install_mode" "$tmp/src-helper.out"
# A script project whose only compiled source is a test fixture stays no-build.
mkdir -p "$src_repo/tests/fixtures"
git -C "$src_repo" mv src/main.c tests/fixtures/sample.c
run_aurgen "$src_repo" "$tmp/src-fixture.out" "$tmp/src-fixture.err" config detect || \
    fail_with "config detect failed on a script project with a C fixture" "$tmp/src-fixture.out" "$tmp/src-fixture.err"
grep -Fxq "  build_system: none" "$tmp/src-fixture.out" || fail_with "a C fixture made the script project compiled" "$tmp/src-fixture.out"
grep -Fxq "  install_mode: copy-rules" "$tmp/src-fixture.out" || fail_with "a C fixture changed the copy-rules install_mode" "$tmp/src-fixture.out"
grep -Fxq "  arch: any (script/data)" "$tmp/src-fixture.out" || fail_with "a C fixture made the script project arch-specific" "$tmp/src-fixture.out"
# A Makefile that drives the same scripts does not change arch; the same file under src/ does.
printf 'all:\n\t@true\n' >| "$src_repo/Makefile"
git -C "$src_repo" add Makefile
run_aurgen "$src_repo" "$tmp/make-fixture.out" "$tmp/make-fixture.err" config detect || \
    fail_with "config detect failed on a Makefile project with a C fixture" "$tmp/make-fixture.out" "$tmp/make-fixture.err"
grep -Fxq "  build_system: make" "$tmp/make-fixture.out" || fail_with "expected the make build_system" "$tmp/make-fixture.out"
grep -Fxq "  arch: any (script/data)" "$tmp/make-fixture.out" || fail_with "a C fixture made the Makefile project arch-specific" "$tmp/make-fixture.out"
mkdir -p "$src_repo/src"
git -C "$src_repo" mv tests/fixtures/sample.c src/sample.c
run_aurgen "$src_repo" "$tmp/make-src.out" "$tmp/make-src.err" config detect || \
    fail_with "config detect failed on a Makefile project with a C source" "$tmp/make-src.out" "$tmp/make-src.err"
grep -Fxq "  arch: x86_64 aarch64 (compiled)" "$tmp/make-src.out" || fail_with "src/sample.c is not a compiled source" "$tmp/make-src.out"
# One example source does not turn a data project into an undetected build system.
data_repo="$tmp/data-repo"
mkdir -p "$data_repo/share/data-demo/themes" "$data_repo/examples"
git -C "$data_repo" init -q -b main
git -C "$data_repo" remote add origin "https://github.com/example/data-demo.git"
printf 'color: red\n' >| "$data_repo/share/data-demo/themes/red.yaml"
printf '# data-demo\n' >| "$data_repo/README.md"
printf 'int main(void) { return 0; }\n' >| "$data_repo/examples/demo.c"
git -C "$data_repo" add share README.md examples
run_aurgen "$data_repo" "$tmp/data.out" "$tmp/data.err" config detect || \
    fail_with "config detect failed on a data project with a C example" "$tmp/data.out" "$tmp/data.err"
grep -Fxq "  build_system: none" "$tmp/data.out" || fail_with "a C example hid the data project" "$tmp/data.out"
grep -Fxq "  install_mode: copy-rules" "$tmp/data.out" || fail_with "a C example changed the copy-rules install_mode" "$tmp/data.out"
grep -Fxq "  arch: any (script/data)" "$tmp/data.out" || fail_with "a C example made the data project arch-specific" "$tmp/data.out"

# 11. FHS-mirroring lib, etc and share trees are reported at their system paths, by detect
# and by config show without a configuration file. A share/ of loose files is not.
fhs_repo="$tmp/fhs-repo"
mkdir -p "$fhs_repo/share/applications" "$fhs_repo/share/fhs-demo" "$fhs_repo/etc/fhs-demo" "$fhs_repo/lib/systemd/system"
git -C "$fhs_repo" init -q -b main
git -C "$fhs_repo" remote add origin "https://github.com/example/fhs-demo.git"
touch "$fhs_repo/share/applications/x.desktop" "$fhs_repo/share/fhs-demo/d.conf" \
    "$fhs_repo/etc/fhs-demo/x.conf" "$fhs_repo/lib/systemd/system/x.service"
git -C "$fhs_repo" add share etc lib
run_aurgen "$fhs_repo" "$tmp/fhs.out" "$tmp/fhs.err" config detect || \
    fail_with "config detect failed on an FHS layout" "$tmp/fhs.out" "$tmp/fhs.err"
grep -Fxq "  copy_dirs: lib -> usr/lib (644), etc -> etc (644), share -> usr/share (644)" "$tmp/fhs.out" || \
    fail_with "FHS trees not reported at their system paths" "$tmp/fhs.out"
run_aurgen "$fhs_repo" "$tmp/fhs-show.out" "$tmp/fhs-show.err" config show || \
    fail_with "config show failed on an FHS layout" "$tmp/fhs-show.out" "$tmp/fhs-show.err"
for line in "lib: usr/lib (read-only)" "etc: etc (read-only)" "share: usr/share (read-only)"; do
    grep -Fxq "$line" "$tmp/fhs-show.out" || fail_with "config show lacks '$line'" "$tmp/fhs-show.out"
done
# Untracked files change nothing.
touch "$fhs_repo/share/notes.txt~" "$fhs_repo/share/README.md"
run_aurgen "$fhs_repo" "$tmp/fhs-stray.out" "$tmp/fhs-stray.err" config detect || \
    fail_with "config detect failed with untracked files in share/" "$tmp/fhs-stray.out" "$tmp/fhs-stray.err"
grep -Fxq "  copy_dirs: lib -> usr/lib (644), etc -> etc (644), share -> usr/share (644)" "$tmp/fhs-stray.out" || \
    fail_with "untracked files changed the detected destination" "$tmp/fhs-stray.out"
# A tracked loose file counts.
git -C "$fhs_repo" add share/README.md
run_aurgen "$fhs_repo" "$tmp/fhs-readme.out" "$tmp/fhs-readme.err" config detect || \
    fail_with "config detect failed with a tracked share/README.md" "$tmp/fhs-readme.out" "$tmp/fhs-readme.err"
grep -Fxq "  copy_dirs: lib -> usr/lib (644), etc -> etc (644), share -> usr/share/\$pkgname (644)" "$tmp/fhs-readme.out" || \
    fail_with "a tracked share/README.md did not keep share under its package directory" "$tmp/fhs-readme.out"
loose_repo="$tmp/loose-repo"
mkdir -p "$loose_repo/share"
git -C "$loose_repo" init -q -b main
git -C "$loose_repo" remote add origin "https://github.com/example/loose-demo.git"
touch "$loose_repo/share/defaults.conf"
git -C "$loose_repo" add share
run_aurgen "$loose_repo" "$tmp/loose.out" "$tmp/loose.err" config detect || \
    fail_with "config detect failed on a share/ of loose files" "$tmp/loose.out" "$tmp/loose.err"
grep -Fxq "  copy_dirs: share -> usr/share/\$pkgname (644)" "$tmp/loose.out" || \
    fail_with "loose share/ files lost their package directory" "$tmp/loose.out"

# 11b. detect lists the directories package() copies: none by default when the build system
# installs the project, the configured ones for CMake, and none beside make install.
# assert_copy_dirs LABEL EXPECTED [aurgen options]
inst_repo="$tmp/inst-repo"
mkdir -p "$inst_repo/bin" "$inst_repo/lib" "$inst_repo/custom"
git -C "$inst_repo" init -q -b main
git -C "$inst_repo" remote add origin "https://github.com/example/inst-demo.git"
printf '#!/bin/bash\njq -n 1\n' >| "$inst_repo/bin/inst-demo"
touch "$inst_repo/lib/demo.c"
git -C "$inst_repo" add bin lib
printf 'libraries:\n  source: lib\n  destination: usr/lib/x\n  permissions: read-only\n' >| "$inst_repo/custom/lib.yaml"
assert_copy_dirs() {
    local label="$1" expected="$2"
    shift 2
    run_aurgen "$inst_repo" "$tmp/inst.out" "$tmp/inst.err" "$@" config detect || \
        fail_with "config detect failed: $label" "$tmp/inst.out" "$tmp/inst.err"
    grep -Fxq "  copy_dirs: $expected" "$tmp/inst.out" || \
        fail_with "expected copy_dirs: $expected ($label)" "$tmp/inst.out"
}
touch "$inst_repo/CMakeLists.txt"
assert_copy_dirs "CMake" none
grep -Eq '^  depends: bash glibc jq \(scan: copy rules\)$' "$tmp/inst.out" || \
    fail_with "the default roots of a CMake project were not scanned" "$tmp/inst.out"
assert_copy_dirs "CMake with a configured section" "lib -> usr/lib/x (644)" -c custom/lib.yaml
run_aurgen "$inst_repo" "$tmp/inst-show.out" "$tmp/inst-show.err" config show || \
    fail_with "config show failed on a CMake project" "$tmp/inst-show.out" "$tmp/inst-show.err"
grep -Fxq "none (the build system installs the project)" "$tmp/inst-show.out" || \
    fail_with "config show lists default copy directories for a CMake project" "$tmp/inst-show.out"
rm "$inst_repo/CMakeLists.txt"
printf 'install:\n\t@true\n' >| "$inst_repo/Makefile"
assert_copy_dirs "make install" none
assert_copy_dirs "make install with a configured section" none -c custom/lib.yaml
rm "$inst_repo/Makefile"
# A Python build installs its packages from anywhere, so they are scanned beside the default roots.
mkdir -p "$inst_repo/src/demo" "$inst_repo/tests" "$inst_repo/scripts"
printf 'import requests\n' >| "$inst_repo/src/demo/__init__.py"
printf 'import numpy\n' >| "$inst_repo/tests/test_demo.py"
printf '#!/bin/bash\ncurl https://example.org\n' >| "$inst_repo/scripts/ci.sh"
touch "$inst_repo/setup.py"
git -C "$inst_repo" add src tests scripts setup.py
assert_copy_dirs "Python" none
grep -Eq '^  depends: bash glibc jq python-requests \(scan: copy rules\)$' "$tmp/inst.out" || \
    fail_with "the packages of a Python project were not scanned" "$tmp/inst.out"
git -C "$inst_repo" rm -rqf src tests scripts setup.py
touch "$inst_repo/Cargo.toml"
# shellcheck disable=SC2016 # $pkgname is literal rule text
assert_copy_dirs "Rust" 'bin -> usr/bin (755), lib -> usr/lib/$pkgname (644)'
rm "$inst_repo/Cargo.toml"
printf '{"bin": {"inst-demo": "bin/inst-demo"}}\n' >| "$inst_repo/package.json"
assert_copy_dirs "Node with a declared command" none
printf '{"devDependencies": {"prettier": "3"}}\n' >| "$inst_repo/package.json"
# shellcheck disable=SC2016 # $pkgname is literal rule text
assert_copy_dirs "Node without a declared command" 'bin -> usr/bin (755), lib -> usr/lib/$pkgname (644)'

# 12. Names the runtime scan cannot map to a package are shown, so depends does not look complete.
py_repo="$tmp/py-repo"
mkdir -p "$py_repo/bin" "$py_repo/custom"
git -C "$py_repo" init -q -b main
git -C "$py_repo" remote add origin "https://github.com/example/py-demo.git"
cat >| "$py_repo/pyproject.toml" <<'EOF'
[build-system]
requires = ["setuptools"]
build-backend = "setuptools.build_meta"

[project]
name = "py-demo"
version = "0.1.0"
dependencies = ["requests>=2", "click", "tomli; python_version < '3.11'"]
EOF
git -C "$py_repo" add pyproject.toml

# assert_unmapped LABEL TEXT COMMANDS PYPROJECT [aurgen options]: check the text line and the JSON lists.
assert_unmapped() {
    local label="$1" text="$2" commands="$3" pyproject="$4"
    shift 4
    run_aurgen "$py_repo" "$tmp/unmapped.out" "$tmp/unmapped.err" "$@" config detect || \
        fail_with "config detect failed: $label" "$tmp/unmapped.out" "$tmp/unmapped.err"
    [[ "$(grep -A1 '^  depends: ' "$tmp/unmapped.out" | tail -n 1)" == "  unmapped: $text" ]] || \
        fail_with "expected 'unmapped: $text' under depends: $label" "$tmp/unmapped.out"
    run_aurgen "$py_repo" "$tmp/unmapped.json" "$tmp/unmapped.err" --json "$@" config detect || \
        fail_with "--json config detect failed: $label" "$tmp/unmapped.json" "$tmp/unmapped.err"
    python3 - "$tmp/unmapped.json" "$commands" "$pyproject" <<'PY' || fail_with "wrong depends.unmapped: $label" "$tmp/unmapped.json"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d["depends"]["unmapped"] == {"commands": sys.argv[2].split(), "pyproject": sys.argv[3].split()}, d
assert "python-requests" in d["depends"]["packages"], d
PY
}
assert_unmapped "pyproject" "click tomli (pyproject dependencies)" "" "click tomli"

printf 'package:\n  depends: [python-click]\n' >| "$py_repo/custom/covered.yaml"
assert_unmapped "configured depends" "tomli (pyproject dependencies)" "" "tomli" -c custom/covered.yaml
printf 'package:\n  depends: ["!python-tomli"]\n  optdepends: ["python-click: CLI"]\n' >| "$py_repo/custom/covered.yaml"
assert_unmapped "optdepends and !name" "none" "" "" -c custom/covered.yaml

printf '#!/bin/bash\nxdotool key a\ninotifywait .\n' >| "$py_repo/bin/py-demo"
chmod +x "$py_repo/bin/py-demo"
git -C "$py_repo" add bin/py-demo
assert_unmapped "commands and pyproject" "inotifywait xdotool (commands); click tomli (pyproject dependencies)" \
    "inotifywait xdotool" "click tomli"
[[ ! -e "$py_repo/aur" ]] || fail_with "config detect created aur/ on a pyproject repo"

# 13. The files the etc copy rule installs below etc/ are listed for package.backup, without
# those under its excludes. A configured backup, another destination and a build system that
# installs the project print no list.
etc_repo="$tmp/etc-repo"
mkdir -p "$etc_repo/etc/svc7/test" "$etc_repo/custom"
git -C "$etc_repo" init -q -b main
git -C "$etc_repo" remote add origin "https://github.com/example/svc7.git"
touch "$etc_repo/etc/svc7/svc7.conf" "$etc_repo/etc/svc7/test/t.conf"
git -C "$etc_repo" add etc

# assert_backup LABEL EXPECTED [aurgen options]: check the text line and the JSON list; an
# empty EXPECTED means neither is printed.
assert_backup() {
    local label="$1" expected="$2"
    shift 2
    run_aurgen "$etc_repo" "$tmp/backup.out" "$tmp/backup.err" "$@" config detect || \
        fail_with "config detect failed: $label" "$tmp/backup.out" "$tmp/backup.err"
    [[ "$(grep '^  backup: ' "$tmp/backup.out")" == "${expected:+  backup: $expected}" ]] || \
        fail_with "expected backup list '$expected': $label" "$tmp/backup.out"
    run_aurgen "$etc_repo" "$tmp/backup.json" "$tmp/backup.err" --json "$@" config detect || \
        fail_with "--json config detect failed: $label" "$tmp/backup.json" "$tmp/backup.err"
    python3 - "$tmp/backup.json" "$expected" <<'PY' || fail_with "wrong backup in --json: $label" "$tmp/backup.json"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    d = json.load(fh)
assert d.get("backup") == (sys.argv[2].split(", ") if sys.argv[2] else None), d
PY
}

# etc_config DESTINATION EXCLUDE [BACKUP]: write custom/etc.yaml with a single etc rule.
etc_config() {
    printf 'package:\n  name: svc7\n  backup: %s\nconfig:\n  source: etc\n  destination: %s\n  permissions: read-only\n  exclude: %s\n' \
        "${3:-[]}" "$1" "$2" >| "$etc_repo/custom/etc.yaml"
}

assert_backup "no configuration" "etc/svc7/svc7.conf, etc/svc7/test/t.conf"
# A file the copy rule does not install gets no entry: a placeholder, and a page directly below
# the source of an executable rule.
touch "$etc_repo/etc/svc7/.gitkeep" "$etc_repo/etc/svc7/README.md"
git -C "$etc_repo" add -f etc
assert_backup "a placeholder and a page" "etc/svc7/README.md, etc/svc7/svc7.conf, etc/svc7/test/t.conf"
touch "$etc_repo/etc/README.md"
git -C "$etc_repo" add -f etc
etc_config etc "[]"
assert_backup "a page in the source root" "etc/README.md, etc/svc7/README.md, etc/svc7/svc7.conf, etc/svc7/test/t.conf" -c custom/etc.yaml
sed -i 's|read-only$|executable|' "$etc_repo/custom/etc.yaml"
assert_backup "an executable rule" "etc/svc7/README.md, etc/svc7/svc7.conf, etc/svc7/test/t.conf" -c custom/etc.yaml
git -C "$etc_repo" rm -q -f --cached etc/README.md etc/svc7/.gitkeep etc/svc7/README.md
etc_config etc "[svc7/test]"
assert_backup "excluded directory" "etc/svc7/svc7.conf" -c custom/etc.yaml
etc_config "/etc/./x//" '[svc7/te*, "Design notes"]'
assert_backup "literal star and extra slashes" "etc/x/svc7/svc7.conf, etc/x/svc7/test/t.conf" -c custom/etc.yaml
python3 - "$tmp/backup.json" <<'PYTHON' || fail_with "wrong copy exclusions" "$tmp/backup.json"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    assert json.load(fh)["copy_rules"][0]["excludes"] == ["svc7/te*", "Design notes"]
PYTHON
etc_config etc "[]" "[etc/svc7/other.conf]"
assert_backup "configured backup" "" -c custom/etc.yaml
etc_config usr/share/svc7 "[]"
assert_backup "destination outside etc" "" -c custom/etc.yaml
printf 'install:\n\t@true\n' >| "$etc_repo/Makefile"
assert_backup "make install" ""

echo "PASS test-config-detect.sh"
