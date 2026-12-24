#!/bin/bash
# Verify project-tailored aurgen config init starter configuration behavior.
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-config-init.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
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

# expect_next OUT EXPECTED: OUT holds exactly one Next: line, and it is EXPECTED.
expect_next() {
    local out="$1" expected="$2" lines
    lines="$(command grep -c '^Next:' "$out")"
    [[ "$lines" == 1 ]] || fail_with "expected one Next: line, found $lines" "$out"
    command grep -Fxq "$expected" "$out" || fail_with "expected '$expected'" "$out"
}

# expect_no_next OUT ERR: a refused or failed write names no next step.
expect_no_next() {
    if command grep -q 'Next:' "$1" "$2"; then
        fail_with "a refused or failed config write printed a Next: line" "$1" "$2"
    fi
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

# 1. config help documents init
"$ROOT/bin/aurgen" config help >|"$tmp/help.out" 2>|"$tmp/help.err" || fail_with "config help failed" "$tmp/help.err"
grep -Fq "  init " "$tmp/help.err" || fail_with "config help did not list init" "$tmp/help.err"

# 2. Copy-based repo: writes package.name + only existing copy sections; validates; refuses overwrite
copy_repo="$tmp/copy-repo"
mkdir -p "$copy_repo/bin"
git -C "$copy_repo" init -q -b main
git -C "$copy_repo" config user.name Tester
git -C "$copy_repo" config user.email test@example.com
git -C "$copy_repo" config commit.gpgsign false
git -C "$copy_repo" remote add origin "https://github.com/example/script-init.git"
printf '#!/bin/bash\necho ok\n' >| "$copy_repo/bin/script-init"
chmod +x "$copy_repo/bin/script-init"
printf '2.0.0\n' >| "$copy_repo/VERSION"
printf '# script-init\n\nTailored init demo.\n' >| "$copy_repo/README.md"
printf 'The MIT License (MIT)\n' >| "$copy_repo/LICENSE"
git -C "$copy_repo" add bin/script-init VERSION README.md LICENSE
git -C "$copy_repo" commit -q -m "init"

run_aurgen "$copy_repo" "$tmp/copy-init.out" "$tmp/copy-init.err" -n config init || \
    fail_with "config init failed on copy repo" "$tmp/copy-init.out" "$tmp/copy-init.err"
cfg="$copy_repo/aur/aurgen.install.yaml"
[[ -f "$cfg" ]] || fail_with "config init did not create aur/aurgen.install.yaml"
expect_next "$tmp/copy-init.out" "Next: aurgen -d local"
if command grep -q 'Next:' "$cfg" "$copy_repo/aur/.gitignore"; then
    fail_with "the Next: line leaked into a written file" "$cfg" "$copy_repo/aur/.gitignore"
fi
grep -Fxq '  # optdepends: []' "$cfg" || fail_with "a project with no optional tools should keep the optdepends placeholder" "$cfg"
grep -Fq '#   auto_push: true' "$cfg" || fail_with "config init hint does not show the auto_push default (true)" "$cfg"
grep -Fxq "  name: script-init" "$cfg" || fail_with "missing package.name in generated config" "$cfg"
grep -Fxq "executables:" "$cfg" || fail_with "missing active executables copy rule for existing bin/" "$cfg"
if grep -Eq '^(libraries|config|shared_data|headers|local_data|variable_data|optional_data):' "$cfg"; then
    fail_with "config init enabled non-existent copy directories" "$cfg"
fi

run_aurgen "$copy_repo" "$tmp/copy-val.out" "$tmp/copy-val.err" config validate || \
    fail_with "config validate rejected config init output" "$tmp/copy-val.out" "$tmp/copy-val.err"
run_aurgen "$copy_repo" "$tmp/copy-eff.out" "$tmp/copy-eff.err" config show effective || \
    fail_with "config show effective failed on config init output" "$tmp/copy-eff.out" "$tmp/copy-eff.err"
grep -Fxq "name: script-init" "$tmp/copy-eff.out" || fail_with "show effective missing package.name" "$tmp/copy-eff.out"

before_sum="$(cksum "$cfg")"
if run_aurgen "$copy_repo" "$tmp/copy-dup.out" "$tmp/copy-dup.err" config init; then
    fail_with "config init overwrote existing config" "$tmp/copy-dup.out" "$tmp/copy-dup.err"
fi
after_sum="$(cksum "$cfg")"
[[ "$before_sum" == "$after_sum" ]] || fail_with "existing config modified when config init failed"
expect_no_next "$tmp/copy-dup.out" "$tmp/copy-dup.err"

# Writing actions refused under --dry-run name no next step either.
mv "$cfg" "$tmp/copy-cfg.saved"
if run_aurgen "$copy_repo" "$tmp/copy-dry.out" "$tmp/copy-dry.err" -d config init; then
    fail_with "config init ran under --dry-run" "$tmp/copy-dry.out" "$tmp/copy-dry.err"
fi
expect_no_next "$tmp/copy-dry.out" "$tmp/copy-dry.err"
[[ ! -e "$cfg" ]] || fail_with "config init under --dry-run wrote the config"
mv "$tmp/copy-cfg.saved" "$cfg"
[[ ! -s "$trace" ]] || fail_with "config init invoked network/Arch tool" "$trace"

# 3. Build-system repo (Rust) + custom -c path: comments optional copy sections, leaves default path absent
rust_repo="$tmp/rust-repo"
mkdir -p "$rust_repo/src"
git -C "$rust_repo" init -q -b main
git -C "$rust_repo" config user.name Tester
git -C "$rust_repo" config user.email test@example.com
git -C "$rust_repo" config commit.gpgsign false
git -C "$rust_repo" remote add origin "https://github.com/example/rust-init.git"
cat >| "$rust_repo/Cargo.toml" <<'EOF'
[package]
name = "rust-init"
version = "0.1.0"
description = "Rust init sample"
EOF
printf 'fn main() {}\n' >| "$rust_repo/src/main.rs"
git -C "$rust_repo" add Cargo.toml src/main.rs
git -C "$rust_repo" commit -q -m "rust init"

run_aurgen "$rust_repo" "$tmp/rust-init.out" "$tmp/rust-init.err" -c custom/init.yaml config init || \
    fail_with "config init with -c failed on rust repo" "$tmp/rust-init.out" "$tmp/rust-init.err"
custom_cfg="$rust_repo/custom/init.yaml"
[[ -f "$custom_cfg" ]] || fail_with "custom -c init file not created"
expect_next "$tmp/rust-init.out" "Next: aurgen -c $(printf '%q' "$custom_cfg") -d local"
[[ ! -e "$rust_repo/aur/aurgen.install.yaml" ]] || fail_with "custom -c init unexpectedly wrote default config"
grep -Fxq "  name: rust-init" "$custom_cfg" || fail_with "custom init missing package.name" "$custom_cfg"
grep -Fq "Build system 'rust' handles installation" "$custom_cfg" || fail_with "custom init missing build system comment" "$custom_cfg"
if grep -Eq '^executables:' "$custom_cfg"; then
    fail_with "build-system init left copy sections uncommented" "$custom_cfg"
fi
run_aurgen "$rust_repo" "$tmp/rust-val.out" "$tmp/rust-val.err" -c custom/init.yaml config validate || \
    fail_with "config validate failed on custom init file" "$tmp/rust-val.out" "$tmp/rust-val.err"

# npm installs only what package.json declares, so init activates the sections that config detect
# previews, and the detected copy_dirs stay the same once the file exists.
node_repo="$tmp/node-repo"
mkdir -p "$node_repo"/{bin,lib,etc,share/man/man1}
git -C "$node_repo" init -q -b main
git -C "$node_repo" config user.name Tester
git -C "$node_repo" config user.email test@example.com
git -C "$node_repo" config commit.gpgsign false
git -C "$node_repo" remote add origin "https://github.com/example/node-init.git"
printf '{"name": "node-init", "version": "1.0.0", "bin": {"node-init": "bin/node-init.js"}}\n' >| "$node_repo/package.json"
touch "$node_repo"/{bin/node-init.js,lib/greet.js,etc/node-init.conf,share/man/man1/node-init.1}
git -C "$node_repo" add -A
git -C "$node_repo" commit -q -m "node init"
want='  copy_dirs: etc -> etc/$pkgname (644), share -> usr/share (644)'
for state in before after; do
    run_aurgen "$node_repo" "$tmp/node-$state.out" "$tmp/node-$state.err" config detect || \
        fail_with "config detect failed $state config init on a Node project" "$tmp/node-$state.out" "$tmp/node-$state.err"
    grep -Fxq "$want" "$tmp/node-$state.out" || fail_with "wrong copy_dirs $state config init on a Node project" "$tmp/node-$state.out"
    [[ "$state" == before ]] || break
    run_aurgen "$node_repo" "$tmp/node-init.out" "$tmp/node-init.err" config init || \
        fail_with "config init failed on a Node project" "$tmp/node-init.out" "$tmp/node-init.err"
done
node_cfg="$node_repo/aur/aurgen.install.yaml"
[[ "$(grep -E '^[a-z_]+:' "$node_cfg")" == $'package:\nconfig:\nshared_data:' ]] || fail_with "config init wrote the wrong sections for a Node project" "$node_cfg"
grep -Fxq '  backup: [etc/node-init/node-init.conf]' "$node_cfg" || fail_with "config init lists no backup file for the active etc rule" "$node_cfg"

# Importing a PKGBUILD reads it in the real bubblewrap sandbox.
sandbox=1
if ! fixture_bwrap_works; then
    sandbox=0
    echo "SKIP: config init and config import rows that read a PKGBUILD need bubblewrap (bwrap)"
fi

# 4. Existing aur/PKGBUILD is imported cleanly by default config init without modifying aur/PKGBUILD
if (( sandbox )); then
    import_repo="$tmp/import-repo"
    mkdir -p "$import_repo"
    cp -a "$ROOT/tests/fixtures/cleaner/." "$import_repo/"
    rm -f "$import_repo/aur/aurgen.install.yaml"
    cp "$import_repo/hand/PKGBUILD" "$import_repo/aur/PKGBUILD"
    git -C "$import_repo" init -q -b main
    git -C "$import_repo" config user.name Tester
    git -C "$import_repo" config user.email test@example.com
    git -C "$import_repo" config commit.gpgsign false
    git -C "$import_repo" remote add origin "https://github.com/example/linux-cleaner.git"
    git -C "$import_repo" add -A
    git -C "$import_repo" commit -q -m "with hand pkgbuild"

    pkg_before="$(cksum "$import_repo/aur/PKGBUILD")"
    run_aurgen "$import_repo" "$tmp/imp-init.out" "$tmp/imp-init.err" config init || \
        fail_with "config init failed when importing aur/PKGBUILD" "$tmp/imp-init.out" "$tmp/imp-init.err"
    pkg_after="$(cksum "$import_repo/aur/PKGBUILD")"
    [[ "$pkg_before" == "$pkg_after" ]] || fail_with "config init altered existing aur/PKGBUILD"
    [[ -f "$import_repo/aur/aurgen.install.yaml" ]] || fail_with "config init did not create imported config"
    expect_next "$tmp/imp-init.out" "Next: aurgen -d local"
    grep -Eq "^  name: '?linux-cleaner'?\$" "$import_repo/aur/aurgen.install.yaml" || \
        fail_with "imported config missing pkgname from aur/PKGBUILD" "$import_repo/aur/aurgen.install.yaml"
    run_aurgen "$import_repo" "$tmp/imp-val.out" "$tmp/imp-val.err" config validate || \
        fail_with "config validate failed after config init import" "$tmp/imp-val.out" "$tmp/imp-val.err"

    # 4b. Relative -c aur/aurgen.install.yaml config init still imports aur/PKGBUILD
    rel_import_repo="$tmp/rel-import-repo"
    mkdir -p "$rel_import_repo"
    cp -a "$ROOT/tests/fixtures/cleaner/." "$rel_import_repo/"
    rm -f "$rel_import_repo/aur/aurgen.install.yaml"
    cp "$rel_import_repo/hand/PKGBUILD" "$rel_import_repo/aur/PKGBUILD"
    git -C "$rel_import_repo" init -q -b main
    git -C "$rel_import_repo" config user.name Tester
    git -C "$rel_import_repo" config user.email test@example.com
    git -C "$rel_import_repo" config commit.gpgsign false
    git -C "$rel_import_repo" remote add origin "https://github.com/example/linux-cleaner.git"
    git -C "$rel_import_repo" add -A
    git -C "$rel_import_repo" commit -q -m "with hand pkgbuild"

    run_aurgen "$rel_import_repo" "$tmp/rel-imp.out" "$tmp/rel-imp.err" -c aur/aurgen.install.yaml config init || \
        fail_with "config init with relative default -c failed to import aur/PKGBUILD" "$tmp/rel-imp.out" "$tmp/rel-imp.err"
    grep -Eq "^  name: '?linux-cleaner'?\$" "$rel_import_repo/aur/aurgen.install.yaml" || \
        fail_with "relative -c config init did not import package.name from aur/PKGBUILD" "$rel_import_repo/aur/aurgen.install.yaml"
fi

# 4b2. A PKGBUILD aurgen generated (beside PKGBUILD.0 or its stamp) is not imported:
# config init writes a tailored starter config and never reaches config_import/bwrap.
gen_stub="$tmp/gen-stub-bin"
gen_trace="$tmp/gen-bwrap.log"
mkdir -p "$gen_stub"
cat >| "$gen_stub/bwrap" <<EOF
#!/bin/bash
printf 'forbidden bwrap %s\n' "\$*" >> "$gen_trace"
exit 99
EOF
chmod +x "$gen_stub/bwrap"
for marker in PKGBUILD.0 .PKGBUILD.0.stamp; do
    gen_repo="$tmp/gen-repo-${marker//./_}"
    mkdir -p "$gen_repo/bin" "$gen_repo/aur"
    git -C "$gen_repo" init -q -b main
    git -C "$gen_repo" remote add origin "https://github.com/example/script-init.git"
    printf '#!/bin/bash\necho ok\n' >| "$gen_repo/bin/script-init"
    chmod +x "$gen_repo/bin/script-init"
    printf '2.0.0\n' >| "$gen_repo/VERSION"
    cp "$ROOT/tests/fixtures/cleaner/hand/PKGBUILD" "$gen_repo/aur/PKGBUILD"
    cp "$gen_repo/aur/PKGBUILD" "$gen_repo/aur/$marker"
    : >| "$gen_trace"
    pkg_before="$(cksum "$gen_repo/aur/PKGBUILD")"
    (
        cd "$gen_repo" || exit 1
        PATH="$gen_stub:$stub:$PATH" "$ROOT/bin/aurgen" -n config init
    ) >|"$tmp/gen-init.out" 2>|"$tmp/gen-init.err" || \
        fail_with "config init failed beside a generated aur/PKGBUILD ($marker)" "$tmp/gen-init.out" "$tmp/gen-init.err"
    [[ ! -s "$gen_trace" ]] || fail_with "config init ran bwrap on a generated aur/PKGBUILD ($marker)" "$gen_trace"
    if command grep -Fq "importing into" "$tmp/gen-init.out" "$tmp/gen-init.err"; then
        fail_with "config init imported a generated aur/PKGBUILD ($marker)" "$tmp/gen-init.out" "$tmp/gen-init.err"
    fi
    command grep -Fq "Tailored configuration initialized" "$tmp/gen-init.err" || \
        fail_with "config init did not write a tailored config ($marker)" "$tmp/gen-init.out" "$tmp/gen-init.err"
    command grep -Fxq "  name: script-init" "$gen_repo/aur/aurgen.install.yaml" || \
        fail_with "config init did not take package.name from project detection ($marker)" "$gen_repo/aur/aurgen.install.yaml"
    [[ "$pkg_before" == "$(cksum "$gen_repo/aur/PKGBUILD")" ]] || \
        fail_with "config init altered the generated aur/PKGBUILD ($marker)"
done

# 4c. config import ends with the same Next: line, from aur/PKGBUILD or a given path;
# a failed import (no PKGBUILD, or a package: section already present) prints none.
cmd_import_repo="$tmp/cmd-import-repo"
mkdir -p "$cmd_import_repo"
cp -a "$ROOT/tests/fixtures/cleaner/." "$cmd_import_repo/"
rm -f "$cmd_import_repo/aur/aurgen.install.yaml" "$cmd_import_repo/aur/PKGBUILD"
git -C "$cmd_import_repo" init -q -b main
git -C "$cmd_import_repo" remote add origin "https://github.com/example/linux-cleaner.git"

if run_aurgen "$cmd_import_repo" "$tmp/cmd-imp-missing.out" "$tmp/cmd-imp-missing.err" config import; then
    fail_with "config import succeeded without aur/PKGBUILD" "$tmp/cmd-imp-missing.out" "$tmp/cmd-imp-missing.err"
fi
expect_no_next "$tmp/cmd-imp-missing.out" "$tmp/cmd-imp-missing.err"

if (( sandbox )); then
    run_aurgen "$cmd_import_repo" "$tmp/cmd-imp-path.out" "$tmp/cmd-imp-path.err" config import hand/PKGBUILD || \
        fail_with "config import of a given PKGBUILD path failed" "$tmp/cmd-imp-path.out" "$tmp/cmd-imp-path.err"
    expect_next "$tmp/cmd-imp-path.out" "Next: aurgen -d local"

    if run_aurgen "$cmd_import_repo" "$tmp/cmd-imp-again.out" "$tmp/cmd-imp-again.err" config import hand/PKGBUILD; then
        fail_with "config import over an existing package: section succeeded" "$tmp/cmd-imp-again.out" "$tmp/cmd-imp-again.err"
    fi
    expect_no_next "$tmp/cmd-imp-again.out" "$tmp/cmd-imp-again.err"

    rm -f "$cmd_import_repo/aur/aurgen.install.yaml"
    cp "$cmd_import_repo/hand/PKGBUILD" "$cmd_import_repo/aur/PKGBUILD"
    run_aurgen "$cmd_import_repo" "$tmp/cmd-imp-default.out" "$tmp/cmd-imp-default.err" config import || \
        fail_with "config import of aur/PKGBUILD failed" "$tmp/cmd-imp-default.out" "$tmp/cmd-imp-default.err"
    expect_next "$tmp/cmd-imp-default.out" "Next: aurgen -d local"
fi

# 5. Extra positional arg and read-only parent directory fail cleanly
if run_aurgen "$rust_repo" "$tmp/extra.out" "$tmp/extra.err" config init unexpected; then
    fail_with "config init accepted unexpected argument" "$tmp/extra.out" "$tmp/extra.err"
fi

ro_dir="$tmp/ro-parent"
mkdir -p "$ro_dir/aur"
git -C "$ro_dir" init -q -b main
git -C "$ro_dir" remote add origin "https://github.com/example/ro-init.git"
chmod 0555 "$ro_dir/aur"
if run_aurgen "$ro_dir" "$tmp/ro.out" "$tmp/ro.err" config init; then
    chmod 0755 "$ro_dir/aur"
    fail_with "config init succeeded in read-only aur/" "$tmp/ro.out" "$tmp/ro.err"
fi
chmod 0755 "$ro_dir/aur"
# It must fail on the write into aur/, not for an unrelated reason.
if ! grep -Fq "Cannot write $ro_dir/aur/.gitignore" "$tmp/ro.err"; then
    fail_with "config init in a read-only aur/ failed for another reason" "$tmp/ro.out" "$tmp/ro.err"
fi
if grep -Fq "[FATAL]" "$tmp/ro.err"; then
    fail_with "config init in a read-only aur/ died through the ERR trap" "$tmp/ro.err"
fi

# No section may call a network or Arch tool; the check after section 2 covers only 1-2.
[[ ! -s "$trace" ]] || fail_with "config init invoked network/Arch tool" "$trace"

# Detected optional tools are written as ready-to-uncomment optdepends lines.
opt_repo="$tmp/opt-repo"
mkdir -p "$opt_repo/bin"
git -C "$opt_repo" init -q -b main
git -C "$opt_repo" config user.name Tester
git -C "$opt_repo" config user.email test@example.com
git -C "$opt_repo" config commit.gpgsign false
git -C "$opt_repo" remote add origin "https://github.com/example/opt-init.git"
cat >| "$opt_repo/bin/opt-init" <<'EOF'
#!/bin/bash
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck "$0"
fi
echo ok
EOF
chmod +x "$opt_repo/bin/opt-init"
printf '1.0.0\n' >| "$opt_repo/VERSION"
git -C "$opt_repo" add bin/opt-init VERSION
git -C "$opt_repo" commit -q -m init
run_aurgen "$opt_repo" "$tmp/opt-init.out" "$tmp/opt-init.err" -n config init || \
    fail_with "config init failed on a repo with an optional tool" "$tmp/opt-init.out" "$tmp/opt-init.err"
grep -Fxq '  #   - "shellcheck"' "$opt_repo/aur/aurgen.install.yaml" || \
    fail_with "config init did not write the detected optdepends line" "$opt_repo/aur/aurgen.install.yaml"
run_aurgen "$opt_repo" "$tmp/opt-val.out" "$tmp/opt-val.err" config validate || \
    fail_with "config validate rejected config init output with optdepends lines" "$tmp/opt-val.out" "$tmp/opt-val.err"

# config init and config generate write system paths for FHS-mirroring lib, etc and share trees,
# also with untracked files beside them. A tracked loose file keeps the package directory.
fhs_repo="$tmp/fhs-repo"
mkdir -p "$fhs_repo/share/applications" "$fhs_repo/share/fhs-init" "$fhs_repo/etc/fhs-init" "$fhs_repo/lib/systemd/system"
git -C "$fhs_repo" init -q -b main
git -C "$fhs_repo" remote add origin "https://github.com/example/fhs-init.git"
touch "$fhs_repo/share/applications/x.desktop" "$fhs_repo/share/fhs-init/d.conf" \
    "$fhs_repo/etc/fhs-init/x.conf" "$fhs_repo/lib/systemd/system/x.service"
git -C "$fhs_repo" add share etc lib
touch "$fhs_repo/share/README.md" "$fhs_repo/share/notes.txt~"
fhs_cfg="$fhs_repo/aur/aurgen.install.yaml"
# shellcheck disable=SC2016 # $pkgname is literal YAML text
for share_dest in usr/share 'usr/share/$pkgname'; do
    [[ "$share_dest" == usr/share ]] || git -C "$fhs_repo" add share/README.md
    for action in init generate; do
        rm -f "$fhs_cfg"
        run_aurgen "$fhs_repo" "$tmp/fhs.out" "$tmp/fhs.err" config "$action" || \
            fail_with "config $action failed on an FHS layout" "$tmp/fhs.out" "$tmp/fhs.err"
        for pair in lib:usr/lib etc:etc "share:$share_dest"; do
            grep -Fx -A1 "  source: ${pair%%:*}" "$fhs_cfg" >| "$tmp/fhs-section.out"
            grep -Fxq "  destination: ${pair#*:}" "$tmp/fhs-section.out" || \
                fail_with "config $action wrote the wrong ${pair%%:*} destination" "$fhs_cfg"
        done
    done
done

# config generate and config reset comment every copy section out when the build system installs
# the project, only bin and lib when npm installs declared commands, and none for a project
# whose build system installs only a binary or nothing.
# The dependency scan reads the default roots in both cases: bin/ gives jq, scripts/ no curl, and
# the C file gives glibc.
# expect_sections COUNT LABEL: the number of active copy sections in $sec_cfg, which must load.
expect_sections() {
    local got
    got="$(grep -c '^  source: ' "$sec_cfg")"
    [[ "$got" == "$1" ]] || fail_with "$2: $got active copy sections, expected $1" "$sec_cfg"
    [[ "$(grep -Ec '^(# )?  source: (bin|lib|etc|share|include|local|var|opt)$' "$sec_cfg")" == 8 ]] || \
        fail_with "$2: a copy section is missing" "$sec_cfg"
    run_aurgen "$sec_repo" "$tmp/sec-val.out" "$tmp/sec-val.err" config validate || \
        fail_with "$2: config validate rejected the file" "$tmp/sec-val.err" "$sec_cfg"
    run_aurgen "$sec_repo" "$tmp/sec-det.out" "$tmp/sec-det.err" config detect || \
        fail_with "$2: config detect failed" "$tmp/sec-det.out" "$tmp/sec-det.err"
    grep -Eq '^  depends: bash glibc jq( nodejs)? \(scan: copy rules\)$' "$tmp/sec-det.out" || \
        fail_with "$2: the written file changed the scanned directories" "$tmp/sec-det.out" "$sec_cfg"
}
sec_repo="$tmp/sec-repo"
sec_cfg="$sec_repo/aur/aurgen.install.yaml"
mkdir -p "$sec_repo/lib" "$sec_repo/bin" "$sec_repo/scripts"
git -C "$sec_repo" init -q -b main
git -C "$sec_repo" config user.name Tester
git -C "$sec_repo" config user.email test@example.com
git -C "$sec_repo" config commit.gpgsign false
git -C "$sec_repo" remote add origin "https://github.com/example/sec-init.git"
touch "$sec_repo/lib/demo.c"
printf '#!/bin/bash\njq -n 1\n' >| "$sec_repo/bin/sec-init"
printf '#!/bin/bash\ncurl https://example.org\n' >| "$sec_repo/scripts/ci.sh"
for sec_case in CMakeLists.txt:0 configure.ac:0 package.json:6 Cargo.toml:8; do
    sec_file="${sec_case%%:*}"
    touch "$sec_repo/$sec_file"
    [[ "$sec_file" != package.json ]] || printf '{"bin": {"sec-init": "bin/sec-init"}}\n' >| "$sec_repo/$sec_file"
    git -C "$sec_repo" add lib bin scripts "$sec_file"
    rm -f "$sec_cfg"
    run_aurgen "$sec_repo" "$tmp/sec.out" "$tmp/sec.err" config generate || \
        fail_with "config generate failed for $sec_file" "$tmp/sec.out" "$tmp/sec.err"
    expect_sections "${sec_case#*:}" "config generate, $sec_file"
    # The keys of the file being reset say nothing about the new one: post_package switches the
    # Autotools steps off, and the new file does not set it.
    printf 'package:\n  post_package: [":"]\n' >| "$sec_cfg"
    git -C "$sec_repo" add -f aur/aurgen.install.yaml
    git -C "$sec_repo" commit -q -m "$sec_file"
    run_aurgen "$sec_repo" "$tmp/sec.out" "$tmp/sec.err" config reset || \
        fail_with "config reset failed for $sec_file" "$tmp/sec.out" "$tmp/sec.err"
    expect_sections "${sec_case#*:}" "config reset, $sec_file"
    if [[ "$sec_file" == package.json ]] && grep -Eq '^  source: (bin|lib)$' "$sec_cfg"; then
        fail_with "an active section repeats what npm installs" "$sec_cfg"
    fi
    git -C "$sec_repo" rm -qf "$sec_file" aur/aurgen.install.yaml
done

# config init lists the tracked regular files its etc rule installs under package.backup.
# new_etc_repo NAME: a repository named NAME; sets etc_repo and etc_cfg.
new_etc_repo() {
    etc_repo="$tmp/$1"
    etc_cfg="$etc_repo/aur/aurgen.install.yaml"
    mkdir -p "$etc_repo/bin" "$etc_repo/etc/$1"
    git -C "$etc_repo" init -q -b main
    git -C "$etc_repo" remote add origin "https://github.com/example/$1.git"
    printf '#!/bin/bash\necho ok\n' >| "$etc_repo/bin/$1"
    printf '1.0.0\n' >| "$etc_repo/VERSION"
}
init_etc_repo() {
    run_aurgen "$etc_repo" "$tmp/etc.out" "$tmp/etc.err" -n config init || \
        fail_with "config init failed on $etc_repo" "$tmp/etc.out" "$tmp/etc.err"
}

new_etc_repo svc7
printf 'a=1\n' >| "$etc_repo/etc/svc7/svc7.conf"
git -C "$etc_repo" add bin etc VERSION
init_etc_repo
grep -Fxq '  backup: [etc/svc7/svc7.conf]' "$etc_cfg" || \
    fail_with "config init did not list the etc file under package.backup" "$etc_cfg"
# The generated PKGBUILD carries the list, so pacman keeps a user's edits.
(
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$etc_repo" AUR_DIR="$etc_repo/aur"
    export PKGNAME=svc7 DESC="svc7 demo" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >|"$tmp/etc-gen.out" 2>|"$tmp/etc-gen.err" || \
    fail_with "generation failed after config init" "$tmp/etc-gen.out" "$tmp/etc-gen.err"
grep -Fxq "backup=('etc/svc7/svc7.conf')" "$etc_repo/aur/PKGBUILD.0" || \
    fail_with "the generated PKGBUILD lacks the backup array" "$etc_repo/aur/PKGBUILD.0"

# Names with YAML syntax survive the round trip. Symlinks, untracked files and key files, which
# the release package does not install, are not listed.
new_etc_repo odd7
odd_name="it's, a #1 [x].conf"
touch "$etc_repo/etc/odd7/$odd_name" "$etc_repo/etc/odd7/z.conf" "$etc_repo/etc/odd7/README.md" "$etc_repo/etc/odd7/z.key"
ln -s z.conf "$etc_repo/etc/odd7/link.conf"
git -C "$etc_repo" add bin etc VERSION
touch "$etc_repo/etc/odd7/untracked.conf"
init_etc_repo
run_aurgen "$etc_repo" "$tmp/etc-eff.out" "$tmp/etc-eff.err" config show effective || \
    fail_with "config show effective failed on a quoted backup list" "$tmp/etc-eff.err" "$etc_cfg"
printf '%s\n' "backup:" "  - etc/odd7/README.md" "  - etc/odd7/$odd_name" "  - etc/odd7/z.conf" >| "$tmp/etc-want.out"
sed -n '/^backup:$/,/^[^ b]/{/^backup:$/p;/^  - /p}' "$tmp/etc-eff.out" >| "$tmp/etc-got.out"
cmp -s "$tmp/etc-want.out" "$tmp/etc-got.out" || \
    fail_with "wrong package.backup for unusual etc files" "$tmp/etc-got.out" "$etc_cfg"

# A loose etc/ installs below etc/$pkgname; the list names the package, since backup=() is literal.
new_etc_repo loose7
touch "$etc_repo/etc/loose7.conf"
git -C "$etc_repo" add bin etc VERSION
init_etc_repo
# shellcheck disable=SC2016 # $pkgname is literal YAML text
grep -Fxq '  destination: etc/$pkgname' "$etc_cfg" || \
    fail_with "a loose etc/ did not keep its package directory" "$etc_cfg"
grep -Fxq '  backup: [etc/loose7/loose7.conf]' "$etc_cfg" || \
    fail_with "config init did not write the package name into package.backup" "$etc_cfg"

# A build system that installs the project, or no etc/, gets no backup key.
new_etc_repo make7
touch "$etc_repo/etc/make7/make7.conf"
printf 'install:\n\t@true\n' >| "$etc_repo/Makefile"
git -C "$etc_repo" add bin etc VERSION Makefile
init_etc_repo
for no_backup_cfg in "$etc_cfg" "$cfg"; do
    if grep -q 'backup:' "$no_backup_cfg"; then
        fail_with "config init wrote an unexpected package.backup" "$no_backup_cfg"
    fi
done

# aurgen writes nothing through a link out of the project: a cloned project could name any file with it.
# With aur/PKGBUILD the same command imports that recipe.
new_etc_repo link7
git -C "$etc_repo" add bin VERSION
mkdir -p "$etc_repo/aur"
ln -s "$tmp/elsewhere.yaml" "$etc_cfg"
# shellcheck disable=SC2016 # $pkgdir is recipe text
for action in init import; do
    [[ "$action" != import ]] || printf 'pkgname=link7\npkgver=1.0.0\npkgrel=1\npkgdesc=x\narch=(any)\npackage() {\n    make DESTDIR="$pkgdir" install\n}\n' > "$etc_repo/aur/PKGBUILD"
    if run_aurgen "$etc_repo" "$tmp/link.out" "$tmp/link.err" config init; then
        fail_with "config $action accepted a link to a missing file" "$tmp/link.out" "$tmp/link.err"
    fi
    [[ ! -e "$tmp/elsewhere.yaml" ]] || fail_with "config $action wrote through a link" "$tmp/elsewhere.yaml"
done
grep -Fq "'$etc_cfg' is a link to a missing file out of the project" "$tmp/link.err" || \
    fail_with "the refusal does not name the link" "$tmp/link.err"
mv "$etc_cfg" "$etc_repo/aur/.aurgen.lock"
if run_aurgen "$etc_repo" "$tmp/link.out" "$tmp/link.err" clean || [[ -e "$tmp/elsewhere.yaml" ]]; then
    fail_with "clean took its lock through a link" "$tmp/link.out" "$tmp/link.err"
fi
# An existing file out of the project changes only when the user names it.
rm "$etc_repo/aur/.aurgen.lock"
echo '# mine' > "$tmp/elsewhere.yaml"
ln -s "$tmp/elsewhere.yaml" "$etc_cfg"
if run_aurgen "$etc_repo" "$tmp/link.out" "$tmp/link.err" config import; then
    fail_with "config import changed a file out of the project" "$tmp/elsewhere.yaml"
fi
[[ "$(<"$tmp/elsewhere.yaml")" == '# mine' ]] || fail_with "config import wrote through a link" "$tmp/elsewhere.yaml"
if fixture_bwrap_works; then
    run_aurgen "$etc_repo" "$tmp/link.out" "$tmp/link.err" -c "$etc_cfg" config import || \
        fail_with "config import refused a link that the user names" "$tmp/link.out" "$tmp/link.err"
    grep -q '^package:' "$tmp/elsewhere.yaml" || fail_with "config import did not write to the named file" "$tmp/elsewhere.yaml"
fi

echo "PASS test-config-init.sh"
