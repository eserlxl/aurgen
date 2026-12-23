#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-config.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
mkdir -p "$HOME"
unset AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

repo="$tmp/repo"
stub="$tmp/bin"
mkdir -p "$stub" "$repo"
cat > "$stub/nano" <<'EOF'
#!/bin/bash
printf '%s\n' "$1" > "${AURGEN_EDITOR_LOG:?}"
EOF
chmod +x "$stub/nano"

if ! (
    cd "$repo"
    unset EDITOR
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export AUR_DIR="$repo/aur"
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export DEBUG_LEVEL=0
    export color_enabled=0
    # shellcheck source=../lib/colors.sh
    source "$ROOT/lib/colors.sh"
    init_colors
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/modes/config.sh
    source "$ROOT/lib/modes/config.sh"
    mode_config generate
) >"$tmp/gen.out" 2>"$tmp/gen.err"; then
    echo "config generate failed"
    cat "$tmp/gen.err"
    exit 1
fi

if [[ ! -f "$repo/aur/aurgen.install.yaml" ]]; then
    echo "aur/aurgen.install.yaml was not created"
    exit 1
fi
if [[ -e "$repo/generate" || -e "$repo/aur/generate" ]]; then
    echo "config generate wrote a file named generate"
    exit 1
fi

if ! (
    cd "$repo"
    unset EDITOR
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export AUR_DIR="$repo/aur"
    export AURGEN_EDITOR_LOG="$tmp/editor.log"
    export AURGEN_ERROR_LOG="$tmp/err-edit.log"
    export AURGEN_MODE=test
    export DEBUG_LEVEL=0
    export color_enabled=0
    # shellcheck source=../lib/colors.sh
    source "$ROOT/lib/colors.sh"
    init_colors
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/modes/config.sh
    source "$ROOT/lib/modes/config.sh"
    mode_config edit
) >"$tmp/edit.out" 2>"$tmp/edit.err"; then
    echo "config edit failed with EDITOR unset"
    cat "$tmp/edit.err"
    exit 1
fi
if [[ ! -f "$tmp/editor.log" ]]; then
    echo "config edit did not open an editor with EDITOR unset"
    cat "$tmp/edit.err"
    exit 1
fi
if [[ "$(cat "$tmp/editor.log")" != "$repo/aur/aurgen.install.yaml" ]]; then
    echo "config edit opened the wrong file: $(cat "$tmp/editor.log")"
    exit 1
fi

mkdir -p "$tmp/noeol"
printf 'package:\n  name: demo-noeol' > "$tmp/noeol/aurgen.install.yaml"
if ! (
    export LIB_INSTALL_DIR="$ROOT/lib"
    export AUR_DIR="$tmp/noeol"
    export AURGEN_ERROR_LOG="$tmp/err-noeol.log"
    export AURGEN_MODE=test
    export DEBUG_LEVEL=0
    export color_enabled=0
    # shellcheck source=../lib/colors.sh
    source "$ROOT/lib/colors.sh"
    init_colors
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    load_aurgen_config || exit 1
    # shellcheck disable=SC2153 # PKG_NAME is set by load_aurgen_config
    [[ "$PKG_NAME" == "demo-noeol" ]] || exit 1
) >"$tmp/noeol.out" 2>"$tmp/noeol.err"; then
    echo "unterminated last config line was dropped"
    cat "$tmp/noeol.err"
    exit 1
fi

# Invalid copy rules must fail without emitting defaults or diagnostics on stdout.
mkdir -p "$tmp/rules/aur"
cat > "$tmp/rules/aur/aurgen.install.yaml" <<'EOF2'
executables:
  source: bin
  destination: usr/bin
  permissions: rwx
  exclude: []
EOF2
if (
    export AUR_DIR="$tmp/rules/aur"
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export DEBUG_LEVEL=1
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    get_copy_directories
) >"$tmp/rules.out" 2>"$tmp/rules.err"; then
    echo "get_copy_directories accepted invalid permissions"
    exit 1
fi
if [[ -s "$tmp/rules.out" ]]; then
    echo "get_copy_directories emitted output for an invalid rule"
    cat "$tmp/rules.out"
    exit 1
fi
if ! grep -q "Invalid permissions 'rwx' for bin" "$tmp/rules.err"; then
    echo "an invalid copy rule should report the rule on stderr"
    cat "$tmp/rules.err"
    exit 1
fi

# Four-digit octal permissions are as valid as three-digit ones.
sed -i 's/permissions: rwx/permissions: 0755/' "$tmp/rules/aur/aurgen.install.yaml"
if ! (
    export AUR_DIR="$tmp/rules/aur"
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export DEBUG_LEVEL=0
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    get_copy_directories
) >"$tmp/rules4.out" 2>"$tmp/rules4.err"; then
    echo "get_copy_directories failed for 0755"
    cat "$tmp/rules4.err"
    exit 1
fi
if ! grep -qE '^bin:usr/bin:0755:?$' "$tmp/rules4.out"; then
    echo "a 0755 copy rule should survive validation unchanged"
    cat "$tmp/rules4.out" "$tmp/rules4.err"
    exit 1
fi

# A source outside the eight fixed names is a copy rule. All sources stay
# in config order. data is not
# the last section (saved when the next header starts); scripts/hooks is last
# (saved when the file ends).
mkdir -p "$tmp/extra/aur"
cat > "$tmp/extra/aur/aurgen.install.yaml" <<'EOF'
payload:
  source: data
  destination: usr/share/demo
  permissions: read-only
  exclude: []
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: []
libraries:
  source: lib
  destination: usr/lib/demo
  permissions: read-only
  exclude: []
config_files:
  source: etc
  destination: etc/demo
  permissions: read-only
  exclude: []
shared_data:
  source: share
  destination: usr/share/demo-share
  permissions: read-only
  exclude: []
headers:
  source: include
  destination: usr/include/demo
  permissions: read-only
  exclude: []
local_data:
  source: local
  destination: usr/local/demo
  permissions: read-only
  exclude: []
variable_data:
  source: var
  destination: var/demo
  permissions: read-only
  exclude: []
optional_data:
  source: opt
  destination: opt/demo
  permissions: read-only
  exclude: []
hooks:
  source: scripts/hooks
  destination: usr/lib/demo
  permissions: 755
  exclude: []
EOF
if ! (
    export AUR_DIR="$tmp/extra/aur"
    export AURGEN_ERROR_LOG="$tmp/err-extra.log"
    export DEBUG_LEVEL=0
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    get_copy_directories
) >"$tmp/extra.out" 2>"$tmp/extra.err"; then
    echo "get_copy_directories failed for a data source"
    cat "$tmp/extra.err"
    exit 1
fi
cat > "$tmp/extra.expected" <<'EOF'
data:usr/share/demo:644
bin:usr/bin:755
lib:usr/lib/demo:644
etc:etc/demo:644
share:usr/share/demo-share:644
include:usr/include/demo:644
local:usr/local/demo:644
var:var/demo:644
opt:opt/demo:644
scripts/hooks:usr/lib/demo:755
EOF
if ! cmp -s "$tmp/extra.out" "$tmp/extra.expected"; then
    echo "extra copy source was dropped or a fixed source changed"
    echo "--- got ---"
    cat "$tmp/extra.out"
    echo "--- expected ---"
    cat "$tmp/extra.expected"
    cat "$tmp/extra.err"
    exit 1
fi

# Only an extra source: the eight defaults must not come back. After the file
# is removed, a second read must keep the in-memory rule. Empty fixed rules
# are not "configuration not loaded" while an extra rule is set.
mkdir -p "$tmp/dataonly/aur"
cat > "$tmp/dataonly/aur/aurgen.install.yaml" <<'EOF'
payload:
  source: data
  destination: usr/share/demo
  permissions: read-only
  exclude: []
EOF
if ! (
    export AUR_DIR="$tmp/dataonly/aur"
    export AURGEN_ERROR_LOG="$tmp/err-dataonly.log"
    export DEBUG_LEVEL=0
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    get_copy_directories >"$tmp/dataonly.out"
    rm -f "$AUR_DIR/aurgen.install.yaml"
    get_copy_directories
) >"$tmp/dataonly-kept.out" 2>"$tmp/dataonly.err"; then
    echo "a data-only copy rule failed to load"
    cat "$tmp/dataonly.err"
    exit 1
fi
if [[ "$(cat "$tmp/dataonly.out")" != "data:usr/share/demo:644" ]]; then
    echo "a data-only copy rule was dropped or replaced by the defaults"
    cat "$tmp/dataonly.out"
    cat "$tmp/dataonly.err"
    exit 1
fi
if [[ "$(cat "$tmp/dataonly-kept.out")" != "data:usr/share/demo:644" ]]; then
    echo "an in-memory extra copy rule was discarded when the fixed rules were empty"
    cat "$tmp/dataonly-kept.out"
    cat "$tmp/dataonly.err"
    exit 1
fi

# A loaded config with package: only has no copy rules. get_copy_directories
# must not take the empty rules for "nothing loaded" and reload the defaults
# from the absent aur/aurgen.install.yaml (a dry run reads the import preview
# under aur/dry-run/). A no-argument load reads that staged preview, as the
# real run reads the config its import writes; with neither file present the
# eight defaults still apply.
mkdir -p "$tmp/pkgonly/aur/dry-run"
cat > "$tmp/pkgonly/aur/dry-run/aurgen.install.yaml" <<'EOF'
package:
  name: demo
EOF
if ! (
    export AUR_DIR="$tmp/pkgonly/aur"
    export AURGEN_ERROR_LOG="$tmp/err-pkgonly.log"
    export DEBUG_LEVEL=0
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    load_aurgen_config "$AUR_DIR/dry-run/aurgen.install.yaml" || exit 1
    get_copy_directories >"$tmp/pkgonly-path.out" || exit 1
    get_copy_directories --install-vars >"$tmp/pkgonly-vars.out" || exit 1
    # shellcheck disable=SC2034 # read by load_aurgen_config
    AURGEN_IMPORT_PREVIEW_CONFIG="$AUR_DIR/dry-run/aurgen.install.yaml"
    load_aurgen_config || exit 1
    get_copy_directories >"$tmp/pkgonly-preview.out" || exit 1
    unset AURGEN_IMPORT_PREVIEW_CONFIG
    load_aurgen_config || exit 1
    get_copy_directories
) >"$tmp/pkgonly-defaults.out" 2>"$tmp/pkgonly.err"; then
    echo "a package:-only config failed to load"
    cat "$tmp/pkgonly.err"
    exit 1
fi
if [[ -s "$tmp/pkgonly-path.out" ]]; then
    echo "get_copy_directories restored the default copy rules after a package:-only config was loaded"
    cat "$tmp/pkgonly-path.out"
    exit 1
fi
if [[ "$(cat "$tmp/pkgonly-vars.out")" != "" ]]; then
    echo "get_copy_directories --install-vars emitted copy rules for a package:-only config"
    cat "$tmp/pkgonly-vars.out"
    exit 1
fi
if [[ -s "$tmp/pkgonly-preview.out" ]]; then
    echo "load_aurgen_config ignored the staged import preview and loaded the default copy rules"
    cat "$tmp/pkgonly-preview.out"
    exit 1
fi
if [[ "$(wc -l < "$tmp/pkgonly-defaults.out")" -ne 8 ]]; then
    echo "a missing config no longer falls back to the eight default copy rules"
    cat "$tmp/pkgonly-defaults.out"
    cat "$tmp/pkgonly.err"
    exit 1
fi

# ../x is not the last section, so the in-loop save must refuse it.
mkdir -p "$tmp/dotdot/aur"
cat > "$tmp/dotdot/aur/aurgen.install.yaml" <<'EOF'
bad:
  source: ../x
  destination: usr/share/x
  permissions: read-only
  exclude: []
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: []
EOF
if (
    export AUR_DIR="$tmp/dotdot/aur"
    export AURGEN_ERROR_LOG="$tmp/err-dotdot.log"
    export DEBUG_LEVEL=0
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    load_aurgen_config
) >"$tmp/dotdot.out" 2>"$tmp/dotdot.err"; then
    echo "source ../x was accepted"
    exit 1
fi
if ! grep -q "Invalid copy source: ../x" "$tmp/dotdot.err"; then
    echo "source ../x was not reported"
    cat "$tmp/dotdot.err"
    exit 1
fi

# /abs is the last section, so the end-of-file save must refuse it.
mkdir -p "$tmp/abs/aur"
cat > "$tmp/abs/aur/aurgen.install.yaml" <<'EOF'
bad:
  source: /abs
  destination: usr/share/abs
  permissions: read-only
  exclude: []
EOF
if (
    export AUR_DIR="$tmp/abs/aur"
    export AURGEN_ERROR_LOG="$tmp/err-abs.log"
    export DEBUG_LEVEL=0
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    load_aurgen_config
) >"$tmp/abs.out" 2>"$tmp/abs.err"; then
    echo "source /abs was accepted"
    exit 1
fi
if ! grep -q "Invalid copy source: /abs" "$tmp/abs.err"; then
    echo "source /abs was not reported"
    cat "$tmp/abs.err"
    exit 1
fi

# Trailing comments are dropped; a # inside quotes or inside a word is kept.
mkdir -p "$tmp/comments/aur"
cat > "$tmp/comments/aur/aurgen.install.yaml" <<'EOF'
executables:
  source: bin
  destination: usr/bin # where it goes
  permissions: executable # note
package:
  arch: [any] # all
  description: "Fix #12 and don't panic" # trailing
  check: "make \"x\" #1" # escaped double quote
  install: 'don''t # panic' # doubled single quote
aur_integration:
  commit_message: "Release #{version}" # note
  validate_before_push: false # check first
EOF
if ! (
    export AUR_DIR="$tmp/comments/aur"
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export DEBUG_LEVEL=0
    export color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    # shellcheck source=../lib/aur-integration.sh
    source "$ROOT/lib/aur-integration.sh"
    load_aurgen_config || exit 1
    [[ "${PKG_ARCH[*]}" == any ]] || { echo "arch: [${PKG_ARCH[*]}]"; exit 1; }
    [[ "$PKG_DESCRIPTION" == "Fix #12 and don't panic" ]] || { echo "description: [$PKG_DESCRIPTION]"; exit 1; }
    [[ "$COPY_RULES_BIN" == usr/bin:executable: ]] || { echo "bin rule: [$COPY_RULES_BIN]"; exit 1; }
    [[ "$PKG_CHECK" == 'make "x" #1' ]] || { echo "check: [$PKG_CHECK]"; exit 1; }
    [[ "$PKG_INSTALL" == "don't # panic" ]] || { echo "install: [$PKG_INSTALL]"; exit 1; }
    load_aur_integration_config >/dev/null 2>&1 || exit 1
    [[ "$AUR_COMMIT_MESSAGE" == 'Release #{version}' ]] || { echo "commit_message: [$AUR_COMMIT_MESSAGE]"; exit 1; }
    [[ "$AUR_VALIDATE_BEFORE_PUSH" == false ]] || { echo "validate_before_push: [$AUR_VALIDATE_BEFORE_PUSH]"; exit 1; }
) >"$tmp/comments.out" 2>&1; then
    echo "trailing YAML comments were kept in values"
    cat "$tmp/comments.out"
    exit 1
fi

# A block-list exclude gives the same rule as the inline form, before or after destination.
for order in after before; do
    mkdir -p "$tmp/block-$order/aur"
    if [[ "$order" == after ]]; then
        printf 'executables:\n  source: bin\n  destination: usr/bin\n  permissions: executable\n  exclude:\n    - test\n    - "tmp"\n' > "$tmp/block-$order/aur/aurgen.install.yaml"
    else
        printf 'executables:\n  source: bin\n  exclude:\n    - test\n    - "tmp"\n  destination: usr/bin\n  permissions: executable\n' > "$tmp/block-$order/aur/aurgen.install.yaml"
    fi
    got="$(
        export AUR_DIR="$tmp/block-$order/aur"
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export DEBUG_LEVEL=0
        export color_enabled=0
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/config.sh
        source "$ROOT/lib/config.sh"
        load_aurgen_config >/dev/null 2>&1 || exit 1
        printf '%s' "$COPY_RULES_BIN"
    )"
    if [[ "$got" != 'usr/bin:executable:test, "tmp"' ]]; then
        echo "block-list exclude ($order destination) gave: [$got]"
        exit 1
    fi
done

# Exercise the same invalid rules through loading, config mode and generation.
repair_repo="$tmp/repair"
mkdir -p "$repair_repo/aur" "$repair_repo/data"
printf 'demo project\n' >| "$repair_repo/README.md"
printf 'payload\n' >| "$repair_repo/data/payload.txt"
git -C "$repair_repo" init -q
git -C "$repair_repo" remote add origin https://github.com/example/demo.git
git -C "$repair_repo" add README.md data/payload.txt
printf '#!/bin/bash\nexit 1\n' >| "$stub/gh"
chmod +x "$stub/gh"

copy_rule_action() (
    cd "$repair_repo" || exit 1
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repair_repo"
    export AUR_DIR="$repair_repo/aur"
    export AURGEN_ERROR_LOG="$tmp/repair.err.log"
    export AURGEN_MODE=test
    export PKGNAME=demo
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export DEBUG_LEVEL=0
    export color_enabled=0
    export LC_ALL=C
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    # shellcheck source=../lib/modes/config.sh
    source "$ROOT/lib/modes/config.sh"
    case "$1" in
        load) load_aurgen_config ;;
        rules) get_copy_directories ;;
        validate) mode_config validate ;;
        effective) mode_config show effective ;;
        generate) gen_pkgbuild0 ;;
    esac
)

# Repeated fixed sources stay in config order alongside other sources.
cat >| "$repair_repo/aur/aurgen.install.yaml" <<'EOF'
config:
  source: etc
  destination: etc/demo
  permissions: read-only
config_with_exclusions:
  source: etc
  destination: usr/share/demo/config
  permissions: 0644
  exclude: [test]
shared_data:
  source: share
  destination: usr/share/demo
  permissions: read-only
EOF
if ! copy_rule_action rules >| "$tmp/repeated.out" 2>| "$tmp/repeated.err"; then
    echo "get_copy_directories failed for repeated fixed sources"
    cat "$tmp/repeated.err"
    exit 1
fi
if [[ "$(cat "$tmp/repeated.out")" != $'etc:etc/demo:644\netc:usr/share/demo/config:0644:test\nshare:usr/share/demo:644' ]]; then
    echo "copy rules did not retain config order"
    cat "$tmp/repeated.out"
    exit 1
fi
if ! copy_rule_action validate >| "$tmp/repeated-validate.out" 2>| "$tmp/repeated-validate.err"; then
    echo "config validate rejected repeated fixed sources"
    cat "$tmp/repeated-validate.err"
    exit 1
fi
if [[ "$(cat "$tmp/repeated-validate.out")" != $'  etc: etc/demo (644)\n  etc: usr/share/demo/config (0644)\n  share: usr/share/demo (644)' ]]; then
    echo "config validate did not list all three rules in config order"
    cat "$tmp/repeated-validate.out"
    exit 1
fi

for bad_rule in traversal absolute permissions; do
    case "$bad_rule" in
        traversal) copy_source=../x; copy_perms=read-only; diagnostic='Invalid copy source: ../x' ;;
        absolute) copy_source=/abs; copy_perms=read-only; diagnostic='Invalid copy source: /abs' ;;
        permissions) copy_source=data; copy_perms=rwx; diagnostic="Invalid permissions 'rwx' for data" ;;
    esac
    cat >| "$repair_repo/aur/aurgen.install.yaml" <<EOF
payload:
  source: $copy_source
  destination: usr/share/demo
  permissions: $copy_perms
EOF
    for action in rules validate effective generate; do
        if copy_rule_action "$action" >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
            echo "$action accepted an invalid $bad_rule copy rule"
            exit 1
        fi
        if ! grep -Fq "$diagnostic" "$tmp/repair.err"; then
            echo "$action did not name the invalid $bad_rule copy rule"
            cat "$tmp/repair.err"
            exit 1
        fi
        if [[ "$action" == rules && -s "$tmp/repair.out" ]]; then
            echo "invalid extra copy rules emitted defaults"
            exit 1
        fi
    done
    if [[ "$bad_rule" != permissions ]] && copy_rule_action load >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
        echo "load_aurgen_config accepted an invalid $bad_rule source"
        exit 1
    fi
    if [[ -e "$repair_repo/aur/PKGBUILD.0" ]]; then
        echo "invalid extra copy rules left a partial PKGBUILD.0"
        exit 1
    fi
done

# An install target must not bypass copy-rule validation.
printf 'install:\n\t:\n' >| "$repair_repo/Makefile"
if copy_rule_action generate >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
    echo "a Makefile install target bypassed invalid copy rules"
    exit 1
fi
if ! grep -Fq "Invalid permissions 'rwx' for data" "$tmp/repair.err" || [[ -e "$repair_repo/aur/PKGBUILD.0" ]]; then
    echo "Makefile generation did not reject the invalid rule cleanly"
    cat "$tmp/repair.err"
    exit 1
fi
rm -f "$repair_repo/Makefile"

# Incomplete copy sections fail both when the next section starts and at EOF.
for missing_field in destination permissions; do
    for position in middle last; do
        cat >| "$repair_repo/aur/aurgen.install.yaml" <<'EOF'
executables:
  source: bin
  destination: usr/bin
  permissions: executable
payload:
  source: data
EOF
        if [[ "$missing_field" == destination ]]; then
            printf '  permissions: read-only\n' >> "$repair_repo/aur/aurgen.install.yaml"
        else
            printf '  destination: usr/share/demo\n' >> "$repair_repo/aur/aurgen.install.yaml"
        fi
        if [[ "$position" == middle ]]; then
            printf 'package:\n  name: demo\n' >> "$repair_repo/aur/aurgen.install.yaml"
        fi
        for action in load generate; do
            if copy_rule_action "$action" >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
                echo "$action accepted a $position copy section missing $missing_field"
                exit 1
            fi
            if ! grep -Fq "Copy section 'payload' (source 'data'): missing $missing_field" "$tmp/repair.err"; then
                echo "$action did not name the $position section, source and missing $missing_field"
                cat "$tmp/repair.err"
                exit 1
            fi
            if [[ -e "$repair_repo/aur/PKGBUILD.0" ]]; then
                echo "an incomplete copy section left a partial PKGBUILD.0"
                exit 1
            fi
        done
    done
done

# Copy sections missing source fail both before another section and at EOF.
for position in middle last; do
    cat >| "$repair_repo/aur/aurgen.install.yaml" <<'EOF'
executables:
  source: bin
  destination: usr/bin
  permissions: executable
payload:
  destination: usr/share/demo
  permissions: read-only
EOF
    if [[ "$position" == middle ]]; then
        printf 'package:\n  name: demo\n' >> "$repair_repo/aur/aurgen.install.yaml"
    fi
    for action in load validate effective generate; do
        if copy_rule_action "$action" >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
            echo "$action accepted a $position copy section missing source"
            exit 1
        fi
        if ! grep -Fq "Copy section 'payload': missing source" "$tmp/repair.err"; then
            echo "$action did not report missing source for $position copy section"
            cat "$tmp/repair.err"
            exit 1
        fi
        if [[ -e "$repair_repo/aur/PKGBUILD.0" ]]; then
            echo "a copy section missing source left a partial PKGBUILD.0"
            exit 1
        fi
    done
done

# Unknown and malformed copy-section keys fail with the known-keys diagnostic.
for unknown_case in inline_excludes block_excludes hyphen_key; do
    case "$unknown_case" in
        inline_excludes)
            bad_key="excludes"
            extra_lines=$'  excludes: [secret]'
            ;;
        block_excludes)
            bad_key="excludes"
            extra_lines=$'  excludes:\n    - secret'
            ;;
        hyphen_key)
            bad_key="exclude-files"
            extra_lines=$'  exclude-files: [secret]'
            ;;
    esac
    cat >| "$repair_repo/aur/aurgen.install.yaml" <<EOF
payload:
  source: data
  destination: usr/share/demo
  permissions: read-only
$extra_lines
EOF
    expected_diag="Unknown copy key '$bad_key' in $repair_repo/aur/aurgen.install.yaml:5; known keys: source, destination, permissions, exclude"
    for action in load validate effective generate; do
        if copy_rule_action "$action" >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
            echo "$action accepted unknown copy key case $unknown_case"
            exit 1
        fi
        if ! grep -Fq "$expected_diag" "$tmp/repair.err"; then
            echo "$action did not emit expected unknown copy key diagnostic for $unknown_case"
            cat "$tmp/repair.err"
            exit 1
        fi
        if [[ -e "$repair_repo/aur/PKGBUILD.0" ]]; then
            echo "unknown copy key case $unknown_case left a partial PKGBUILD.0"
            exit 1
        fi
    done
done

# Stray top-level lines and orphan list items fail across all config entry points.
for stray_case in top_level copy_orphan package_orphan; do
    case "$stray_case" in
        top_level)
            cat >| "$repair_repo/aur/aurgen.install.yaml" <<'EOF'
name: demo
executables:
  source: bin
  destination: usr/bin
  permissions: executable
EOF
            expected_diag="Invalid configuration line in $repair_repo/aur/aurgen.install.yaml:1: name: demo"
            ;;
        copy_orphan)
            cat >| "$repair_repo/aur/aurgen.install.yaml" <<'EOF'
payload:
  source: data
  destination: usr/share/demo
  permissions: read-only
  - secret
EOF
            expected_diag="Invalid configuration line in $repair_repo/aur/aurgen.install.yaml:5: - secret"
            ;;
        package_orphan)
            cat >| "$repair_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  name: demo
  - bash
EOF
            expected_diag="Invalid configuration line in $repair_repo/aur/aurgen.install.yaml:3: - bash"
            ;;
    esac
    for action in load validate effective generate; do
        if copy_rule_action "$action" >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
            echo "$action accepted stray YAML case $stray_case"
            exit 1
        fi
        if ! grep -Fq "$expected_diag" "$tmp/repair.err"; then
            echo "$action did not emit expected stray-line diagnostic for $stray_case"
            cat "$tmp/repair.err"
            exit 1
        fi
        if [[ -e "$repair_repo/aur/PKGBUILD.0" ]]; then
            echo "stray YAML case $stray_case left a partial PKGBUILD.0"
            exit 1
        fi
    done
done

# Missing fields in extra entries use the same validation as fixed rules.
for incomplete_rule in 'data::read-only:' 'data:usr/share/demo::'; do
    if (
        export AUR_DIR="$repair_repo/aur"
        export color_enabled=0
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/config.sh
        source "$ROOT/lib/config.sh"
        # shellcheck disable=SC2034 # read by validate_config
        COPY_RULES_EXTRA=("$incomplete_rule")
        validate_config
    ) >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
        echo "validate_config accepted an incomplete extra rule"
        exit 1
    fi
    if ! grep -Fq 'Invalid configuration rule for data: missing destination or permissions' "$tmp/repair.err"; then
        echo "an incomplete extra rule was not named"
        cat "$tmp/repair.err"
        exit 1
    fi
done

# Only $pkgname may expand in copy destinations.
cat >| "$repair_repo/aur/aurgen.install.yaml" <<'EOF'
payload:
  source: data
  destination: usr/lib/$HOME
  permissions: 0644
EOF
for action in validate generate; do
    if copy_rule_action "$action" >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
        echo "$action accepted a destination containing \$HOME"
        exit 1
    fi
    if ! grep -Fq 'Unsafe copy rule for data' "$tmp/repair.err"; then
        echo "$action did not report the unsafe destination"
        cat "$tmp/repair.err"
        exit 1
    fi
done

cat >| "$repair_repo/aur/aurgen.install.yaml" <<'EOF'
payload:
  source: data
  destination: usr/share/$pkgname
  permissions: 0644
EOF
if ! copy_rule_action validate >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
    echo "config validate rejected a valid extra rule"
    cat "$tmp/repair.err"
    exit 1
fi
if ! grep -Fxq '  data: usr/share/$pkgname (0644)' "$tmp/repair.out"; then
    echo "config validate did not list the extra rule"
    cat "$tmp/repair.out"
    exit 1
fi
if ! copy_rule_action generate >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
    echo "generation rejected a valid extra rule"
    cat "$tmp/repair.err"
    exit 1
fi
if ! grep -Fxq '    copy_tree "data" "usr/share/$pkgname" "0644"' "$repair_repo/aur/PKGBUILD.0"; then
    echo "generation changed the valid extra rule"
    exit 1
fi
if [[ "$(grep -c '^    copy_tree "' "$repair_repo/aur/PKGBUILD.0")" -ne 1 ]]; then
    echo "generation added default copy rules to a valid extra-only config"
    exit 1
fi

# Copy-section scalars use _yaml_unquote (unescaping '' and keeping mismatched quotes).
cat >| "$repair_repo/aur/aurgen.install.yaml" <<'EOF'
payload:
  source: "data"  # inline comment
  destination: 'usr/share/$pkgname'
  permissions: '0644'
  exclude: 'don''t'
EOF
if ! copy_rule_action rules >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
    echo "get_copy_directories rejected valid quoted copy rule"
    cat "$tmp/repair.err"
    exit 1
fi
if ! grep -Fxq "data:usr/share/\$pkgname:0644:don't" "$tmp/repair.out"; then
    echo "copy-section did not trim inline comment or unescape ''"
    cat "$tmp/repair.out"
    exit 1
fi

cat >| "$repair_repo/aur/aurgen.install.yaml" <<'EOF'
payload:
  source: data
  destination: 'usr/share/don''t/$pkgname'
  permissions: 0644
EOF
if copy_rule_action validate >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
    echo "validate accepted apostrophe inside copy destination"
    exit 1
fi
if ! grep -Fq "Unsafe copy rule for data: 'usr/share/don't/\$pkgname:0644'" "$tmp/repair.err"; then
    echo "copy-section destination did not unescape '' with _yaml_unquote"
    cat "$tmp/repair.err"
    exit 1
fi

cat >| "$repair_repo/aur/aurgen.install.yaml" <<'EOF'
payload:
  source: "data'
  destination: usr/share/$pkgname
  permissions: 0644
EOF
if copy_rule_action load >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
    echo "load accepted mismatched quotes in copy source"
    exit 1
fi
if ! grep -Fq "Invalid copy source: \"data'" "$tmp/repair.err"; then
    echo "mismatched copy source quotes were stripped instead of preserved"
    cat "$tmp/repair.err"
    exit 1
fi

cat >| "$repair_repo/aur/aurgen.install.yaml" <<'EOF'
payload:
  source: data
  destination: usr/share/$pkgname
  permissions: "0644'
EOF
if copy_rule_action validate >| "$tmp/repair.out" 2>| "$tmp/repair.err"; then
    echo "config validate accepted mismatched quotes in copy permissions"
    exit 1
fi
if ! grep -Fq "Invalid permissions '\"0644'' for data" "$tmp/repair.err"; then
    echo "mismatched permissions quotes were stripped"
    cat "$tmp/repair.err"
    exit 1
fi

# AURGEN_CONFIG_FILE resolution across config loader, PKGBUILD.0 stamp, and AUR config loader
alt_repo="$tmp/alt-cfg-repo"
mkdir -p "$alt_repo/aur" "$alt_repo/bin" "$alt_repo/custom"
cat > "$alt_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  name: default-pkg
bin:
  source: bin
  destination: usr/bin
  permissions: executable
EOF
cat > "$alt_repo/custom/alt.yaml" <<'EOF'
package:
  name: alt-override-pkg
aur_integration:
  auto_push: true
  commit_message: "Custom AUR message"
bin:
  source: bin
  destination: usr/bin
  permissions: executable
EOF

if ! (
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$alt_repo"
    export AUR_DIR="$alt_repo/aur"
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export DEBUG_LEVEL=0
    export REPO_NAME=alt-cfg-repo
    # shellcheck source=../lib/colors.sh
    source "$ROOT/lib/colors.sh"
    init_colors
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/shell-scan.sh
    source "$ROOT/lib/shell-scan.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    # shellcheck source=../lib/aur-integration.sh
    source "$ROOT/lib/aur-integration.sh"

    [[ "$(aurgen_config_file)" == "$alt_repo/aur/aurgen.install.yaml" ]] || exit 2
    export AURGEN_CONFIG_FILE="$alt_repo/custom/alt.yaml"
    [[ "$(aurgen_config_file)" == "$alt_repo/custom/alt.yaml" ]] || exit 3

    load_aurgen_config || exit 4
    # shellcheck disable=SC2154 # PKG_NAME is populated by load_aurgen_config
    [[ "$PKG_NAME" == "alt-override-pkg" ]] || exit 5

    load_aur_integration_config || exit 6
    [[ "$AUR_AUTO_PUSH" == "true" && "$AUR_COMMIT_MESSAGE" == "Custom AUR message" ]] || exit 7

    stamp_before="$(pkgbuild0_input_stamp)"
    printf '  description: Updated stamp check\n' >> "$alt_repo/custom/alt.yaml"
    stamp_after="$(pkgbuild0_input_stamp)"
    [[ -n "$stamp_before" && "$stamp_before" != "$stamp_after" ]] || exit 8
) >|"$tmp/alt.out" 2>|"$tmp/alt.err"; then
    echo "AURGEN_CONFIG_FILE helper/stamp test failed"
    cat "$tmp/alt.err"
    exit 1
fi

if ! (
    set -euo pipefail
    export LIB_INSTALL_DIR="$ROOT/lib"
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export DEBUG_LEVEL=0
    export color_enabled=0
    # shellcheck source=../lib/colors.sh
    source "$ROOT/lib/colors.sh"
    init_colors
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    [[ "${PKG_URL}" == "" && "${PKG_EPOCH}" == "" ]] || exit 1
    [[ "${#PKG_REPLACES[@]}" -eq 0 && "${#PKG_OPTIONS[@]}" -eq 0 ]] || exit 1
    validate_config
) >|"$tmp/preload-val.out" 2>|"$tmp/preload-val.err"; then
    echo "pre-load validate_config failed under set -euo pipefail"
    cat "$tmp/preload-val.err"
    exit 1
fi

# A comma inside a quoted inline item stays in that item. An unquoted list still splits.
mkdir -p "$tmp/inline-comma"
cat > "$tmp/inline-comma/aurgen.install.yaml" <<'EOF'
package:
  name: demo-inline
  optdepends: ["python: for scripting, docs"]
  depends: [a, b]
EOF
if ! (
    export LIB_INSTALL_DIR="$ROOT/lib"
    export AUR_DIR="$tmp/inline-comma"
    export AURGEN_ERROR_LOG="$tmp/err-inline.log"
    export AURGEN_MODE=test
    export DEBUG_LEVEL=0
    export color_enabled=0
    # shellcheck source=../lib/colors.sh
    source "$ROOT/lib/colors.sh"
    init_colors
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    load_aurgen_config || exit 1
    # shellcheck disable=SC2153,SC2154 # set by load_aurgen_config
    if [[ "${#PKG_OPTDEPENDS[@]}" -ne 1 || "${PKG_OPTDEPENDS[0]}" != "python: for scripting, docs" ]]; then
        printf 'optdepends count=%s item=%s\n' "${#PKG_OPTDEPENDS[@]}" "${PKG_OPTDEPENDS[0]:-}" >&2
        exit 1
    fi
    if [[ "${#PKG_DEPENDS[@]}" -ne 2 || "${PKG_DEPENDS[0]}" != "a" || "${PKG_DEPENDS[1]}" != "b" ]]; then
        printf 'depends count=%s items=%s | %s\n' "${#PKG_DEPENDS[@]}" "${PKG_DEPENDS[0]:-}" "${PKG_DEPENDS[1]:-}" >&2
        exit 1
    fi
) >"$tmp/inline-comma.out" 2>"$tmp/inline-comma.err"; then
    echo "quoted comma in inline optdepends was split, or unquoted [a, b] did not stay two items"
    cat "$tmp/inline-comma.err"
    exit 1
fi

# A flow list split across lines is refused with a hint naming the cause and the fix.
split_dir="$(mktemp -d "$tmp/split-flow.XXXXXX")" || exit 1
mkdir -p "$split_dir/aur"
printf 'package:\n  name: demo\n  depends: [a, b,\n    c]\n' > "$split_dir/aur/aurgen.install.yaml"
if split_err="$(
    export PROJECT_ROOT="$split_dir" AUR_DIR="$split_dir/aur" color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    load_aurgen_config 2>&1
)"; then
    echo "a split flow list was accepted"
    exit 1
fi
grep -Fq 'must fit on one line' <<< "$split_err" || { echo "split flow list error lacks the hint: $split_err"; exit 1; }

# lib, etc and share default to their FHS parent only when they mirror the system tree:
# package-named or standard directories only, at least one of them the package's or
# system-wide, and no build system that installs the project itself.
# shellcheck disable=SC2016 # $pkgname is literal rule and YAML text
if ! (
    export PROJECT_ROOT="$tmp/fhs-rule" AUR_DIR="$tmp/fhs-rule/aur" AURGEN_ERROR_LOG="$tmp/err-fhs.log" color_enabled=0
    unset PKGNAME
    REPO_NAME=FhsDemo
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/config.sh
    source "$ROOT/lib/config.sh"
    # expect_dest <tree> <destination> [entry...]: "name/" is a directory, "name@" a
    # symlink to a directory, any other entry a file. A non-empty build_file ("name=content",
    # printf escapes) is added to the project root.
    build_file=""
    expect_dest() {
        local tree="$1" want="$2" entry got rule="COPY_RULES_${1^^}"
        shift 2
        rm -rf "$PROJECT_ROOT"
        mkdir -p "$PROJECT_ROOT/target"
        for entry in "$@"; do
            mkdir -p "$PROJECT_ROOT/$tree"
            case "$entry" in
                */) mkdir "$PROJECT_ROOT/$tree/$entry" ;;
                *@) ln -s ../target "$PROJECT_ROOT/$tree/${entry%@}" ;;
                *) : > "$PROJECT_ROOT/$tree/$entry" ;;
            esac
        done
        if [[ -n "$build_file" ]]; then
            printf '%b' "${build_file#*=}" > "$PROJECT_ROOT/${build_file%%=*}"
        fi
        load_aurgen_config || exit 1
        # A project its build system installs has no active default rule; its sources stay
        # listed for the dependency scan.
        if (( installs )); then
            if [[ -n "${!rule}" || -n "$(get_copy_directories)" ]]; then
                echo "${build_file%%=*}: a default copy rule is active" >&2
                exit 1
            fi
            got="$(get_copy_directories --scan-roots | cut -d: -f1 | tr '\n' ' ')"
            if [[ "$got" != "bin lib etc share include local var opt " ]]; then
                echo "${build_file%%=*}: wrong scan roots: $got" >&2
                exit 1
            fi
            got="$(_default_copy_destination "$tree"):read-only:"
        else
            got="${!rule}"
        fi
        if [[ "$got" != "$want:read-only:" ]]; then
            echo "$tree [$*] ${build_file%%=*}: expected $want, got $got" >&2
            exit 1
        fi
    }
    installs=0
    expect_dest share 'usr/share/$pkgname'
    expect_dest share 'usr/share/$pkgname' defaults.conf
    expect_dest share 'usr/share/$pkgname' themes/ icons/
    expect_dest share 'usr/share/$pkgname' applications/ zz-loose.conf
    expect_dest share 'usr/share/$pkgname' applications/ .hidden
    expect_dest share 'usr/share/$pkgname' applications/ linked@
    expect_dest share 'usr/share/$pkgname' man@
    expect_dest lib 'usr/lib/$pkgname' applications/
    expect_dest etc 'etc/$pkgname' systemd/
    for name in applications man metainfo bash-completion zsh fish dbus-1 polkit-1 mime fhsdemo; do
        expect_dest share usr/share "$name/" themes/
    done
    for name in systemd udev sysusers.d tmpfiles.d fhsdemo; do
        expect_dest lib usr/lib "$name/"
    done
    for name in xdg profile.d udev sudoers.d fhsdemo; do
        expect_dest etc etc "$name/"
    done

    # A private directory beside a system one keeps the whole tree under $pkgname.
    expect_dest share 'usr/share/$pkgname' man/ examples/
    expect_dest share 'usr/share/$pkgname' applications/ data/
    expect_dest share 'usr/share/$pkgname' fhsdemo/ examples/
    expect_dest share 'usr/share/$pkgname' man/ doc/ doc/README
    expect_dest share 'usr/share/$pkgname' man/ doc/ doc/other/
    expect_dest lib 'usr/lib/$pkgname' fhsdemo/ third_party/
    expect_dest etc 'etc/$pkgname' xdg/ private/
    expect_dest share usr/share man/ doc/ doc/fhsdemo/ licenses/ licenses/fhsdemo/ icons/ locale/
    expect_dest lib usr/lib systemd/ modules-load.d/
    expect_dest etc etc fhsdemo/ default/

    # A build system that installs the project writes the system paths itself.
    for build_file in 'pyproject.toml=[build-system]\nrequires = ["hatchling"]\nbuild-backend = "hatchling.build"\n' \
        setup.py= CMakeLists.txt= meson.build= package.json= 'Makefile=install:\n\ttrue\n'; do
        # npm installs only the package, so a Node project keeps its default rules.
        installs=1
        [[ "$build_file" != package.json= ]] || installs=0
        expect_dest share 'usr/share/$pkgname' applications/ fhsdemo/
        expect_dest lib 'usr/lib/$pkgname' systemd/
        expect_dest etc 'etc/$pkgname' fhsdemo/
    done
    build_file=configure.ac=
    expect_dest share usr/share applications/ fhsdemo/
    installs=0
    for build_file in 'Makefile=all:\n\ttrue\n' Cargo.toml= go.mod=; do
        expect_dest share usr/share applications/ fhsdemo/
    done
    build_file=""

    # In a Git work tree every tracked file counts, also one the release tarball
    # leaves out: git, archive and signed-tag builds install it.
    # expect_git_dest <destination> <label>: the share destination of the current tree.
    expect_git_dest() {
        load_aurgen_config || exit 1
        if [[ "$COPY_RULES_SHARE" != "$1:read-only:" ]]; then
            echo "share in a Git work tree, $2: expected $1, got $COPY_RULES_SHARE" >&2
            exit 1
        fi
    }
    rm -rf "$PROJECT_ROOT"
    share="$PROJECT_ROOT/share"
    mkdir -p "$share/applications" "$share/fhsdemo" "$share/doc/fhsdemo" "$share/private"
    git -C "$PROJECT_ROOT" init -q -b main
    touch "$share/applications/x.desktop" "$share/fhsdemo/data" "$share/doc/fhsdemo/notes.txt"
    expect_git_dest 'usr/share/$pkgname' "nothing tracked"
    git -C "$PROJECT_ROOT" add share
    expect_git_dest usr/share "tracked FHS layout"
    touch "$share/notes.txt~" "$share/fhsdemo.conf" "$share/private/x" "$share/doc/loose" \
        "$share/README.md" "$share/.hidden"
    expect_git_dest usr/share "untracked entries"
    printf 'share/README.md\n' > "$PROJECT_ROOT/.gitignore"
    expect_git_dest usr/share "ignored entry"
    rm "$PROJECT_ROOT/.gitignore"
    for entry in README.md .hidden fhsdemo.conf private/x doc/loose; do
        git -C "$PROJECT_ROOT" add "share/$entry"
        expect_git_dest 'usr/share/$pkgname' "tracked $entry"
        git -C "$PROJECT_ROOT" rm -q --cached "share/$entry"
        expect_git_dest usr/share "$entry no longer tracked"
    done
    touch "$share/.gitkeep" "$share/.keep"
    git -C "$PROJECT_ROOT" add share/.gitkeep share/.keep
    expect_git_dest usr/share "tracked placeholders"
    ln -s ../target "$share/man"
    git -C "$PROJECT_ROOT" add share/man
    expect_git_dest 'usr/share/$pkgname' "tracked symlink"
    git -C "$PROJECT_ROOT" rm -q --cached share/man
    # A linked share/ is judged by the files of its target.
    git -C "$PROJECT_ROOT" rm -rq --cached share
    mv "$share" "$PROJECT_ROOT/data"
    ln -s data "$share"
    git -C "$PROJECT_ROOT" add share data/applications data/fhsdemo
    expect_git_dest usr/share "linked share/"
    rm -rf "$PROJECT_ROOT"

    # A configured destination is never changed.
    mkdir -p "$AUR_DIR" "$PROJECT_ROOT/share/applications"
    printf 'data:\n  source: share\n  destination: usr/share/$pkgname\n  permissions: read-only\n' > "$AUR_DIR/aurgen.install.yaml"
    load_aurgen_config || exit 1
    if [[ "$COPY_RULES_SHARE" != 'usr/share/$pkgname:read-only:' ]]; then
        echo "configured share destination changed: $COPY_RULES_SHARE" >&2
        exit 1
    fi

    # Dependency detection reads the default sources of a project its build system installs
    # whatever the configuration file lists; other projects have only the active rules.
    # expect_scan_roots <roots> <label>
    expect_scan_roots() {
        local got
        load_aurgen_config || exit 1
        got="$(get_copy_directories --scan-roots | cut -d: -f1 | tr '\n' ' ')"
        if [[ "$got" != "$1" ]]; then
            echo "$2: expected scan roots '$1', got '$got'" >&2
            exit 1
        fi
    }
    cfg="$AUR_DIR/aurgen.install.yaml"
    printf 'package:\n  name: fhsdemo\n' > "$cfg"
    expect_scan_roots "" "package: only, no build system"
    touch "$PROJECT_ROOT/CMakeLists.txt"
    expect_scan_roots "bin lib etc share include local var opt " "package: only, CMake"
    rm "$cfg"
    YELLOW="" RESET="" generate_default_config "$cfg" >/dev/null || exit 1
    expect_scan_roots "bin lib etc share include local var opt " "generated file"
    printf 'package:\n  post_package: [":"]\n' >> "$cfg"
    expect_scan_roots "bin lib etc share include local var opt " "generated file with package: keys"
    sed -i '/^# shared_data:/,/^#   exclude/s/^# //' "$cfg"
    expect_scan_roots "share bin lib etc include local var opt " "one section uncommented"
    if [[ "$(get_copy_directories | cut -d: -f1)" != share ]]; then
        echo "scan roots are copied beside the uncommented section" >&2
        exit 1
    fi

    # npm installs the commands package.json declares and the modules they load, so only the
    # bin and lib rules are off; without a declared command every default rule stays.
    # expect_node_rules <active sources> <package.json>
    expect_node_rules() {
        local got
        printf '%s\n' "$2" > "$PROJECT_ROOT/package.json"
        load_aurgen_config || exit 1
        got="$(get_copy_directories | cut -d: -f1 | tr '\n' ' ')"
        if [[ "$got" != "$1" ]]; then
            echo "$2: expected copy sources '$1', got '$got'" >&2
            exit 1
        fi
    }
    rm "$cfg" "$PROJECT_ROOT/CMakeLists.txt"
    for node_json in '{"bin": {"tool": "bin/cli.js"}}' '{"bin": "cli.js"}' '{"directories": {"bin": "bin"}}'; do
        expect_node_rules "etc share include local var opt " "$node_json"
        if [[ -n "$COPY_RULES_BIN$COPY_RULES_LIB" ]]; then
            echo "$node_json: the bin or lib rule is still set" >&2
            exit 1
        fi
        expect_scan_roots "etc share include local var opt bin lib " "$node_json"
    done
    for node_json in '{"name": "tool"}' '{"bin": {}}' '{"bin": ""}' '{"bin": null, "directories": {"lib": "lib"}}' \
        '{"directories": "bin"}' '{"bin": '; do
        expect_node_rules "bin lib etc share include local var opt " "$node_json"
    done
    printf 'executables:\n  source: bin\n  destination: usr/bin\n  permissions: executable\n' > "$cfg"
    expect_node_rules "bin " '{"bin": {"tool": "bin/cli.js"}}'

    # config mode and doctor take this function for the whole loaded generator.
    if declare -F detect_buildsys >/dev/null; then
        echo "loading a configuration left project-metadata.sh loaded" >&2
        exit 1
    fi
) >|"$tmp/fhs-rule.out" 2>|"$tmp/fhs-rule.err"; then
    echo "wrong default destination for a lib, etc or share layout"
    cat "$tmp/fhs-rule.err"
    exit 1
fi
