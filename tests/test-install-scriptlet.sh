#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -euo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-install-scriptlet.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache" AURGEN_LOG="$tmp/aurgen.log"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
unset RELEASE AURGEN_LIB_DIR _AURGEN_RECOVERY_DIR

fail() {
    echo "$1" >&2
    exit 1
}

export LIB_INSTALL_DIR="$ROOT/lib"
export PROJECT_ROOT="$tmp/project"
export AUR_DIR="$PROJECT_ROOT/aur"
export OUT_DIR="$tmp/output"
export AURGEN_ERROR_LOG="$tmp/error.log"
export color_enabled=0
mkdir -p "$AUR_DIR" "$OUT_DIR"
printf 'install:\n\t@true\n' > "$PROJECT_ROOT/Makefile"
printf 'package:\n  source: archive\n' > "$AUR_DIR/aurgen.install.yaml"
: > "$AUR_DIR/aurgen.install.yaml.example"
: > "$AUR_DIR/PKGBUILD.HEADER"
cd "$PROJECT_ROOT"

# shellcheck source=../lib/gen-pkgbuild0.sh
source "$ROOT/lib/gen-pkgbuild0.sh"
set -o noclobber

# Keep metadata and the install operation local; exercise the real scan/report path.
git() {
    # gen_pkgbuild0 calls git -C <root> ...; match the subcommand wherever it sits.
    case "$*" in
        *'config --get remote.origin.url') printf '%s\n' https://github.com/example/demo.git ;;
        *'describe --tags --abbrev=0'*) printf '%s\n' v1.0 ;;
        *) return 1 ;;
    esac
}
gh() { :; }
generate_gitattributes_from_filter() { :; }
detect_makedepends() { :; }
unit_paths=(usr/lib/systemd/system/demo.timer usr/lib/systemd/user/watch.timer
    usr/lib/systemd/system/demo.service usr/lib/systemd/user/watch.service
    usr/lib/systemd/system/nested/ignored.timer usr/share/ignored.timer)
_runtime_try_install() {
    local path
    # Called as an if condition, so set -e is off here and a failed mktemp must stop it.
    _RUNTIME_DEST="$(mktemp -d "$tmp/installed.XXXXXX")" || return 1
    printf 'scan\n' >> "$tmp/scans"
    for path in "${unit_paths[@]}"; do
        mkdir -p "$_RUNTIME_DEST/$(dirname "$path")"
        : > "$_RUNTIME_DEST/$path"
        _RUNTIME_FILES+=("$_RUNTIME_DEST/$path")
    done
}

generate() {
    load_aurgen_config
    # shellcheck disable=SC2034 # gen_pkgbuild0 consumes PKGNAME
    PKGNAME=demo
    gen_pkgbuild0 >| "$tmp/generate.out" 2>| "$tmp/generate.err"
    bash -n "$AUR_DIR/PKGBUILD.0"
    grep -Fxq 'pkgver=1.0' "$AUR_DIR/PKGBUILD.0"
}

# Generated next to PKGBUILD.0, like the template it belongs to.
scriptlet="$AUR_DIR/demo.install"
run_hook() {
    bash -n "$scriptlet"
    (
        cd "$tmp"
        systemctl() { fail 'scriptlet ran systemctl'; }
        sudo() { fail 'scriptlet ran sudo'; }
        # shellcheck disable=SC1090
        source "$scriptlet"
        # Printed into the compared output, so a failing hook never matches.
        "$1" || echo "hook $1 exited $?"
    )
}

generate
grep -Fxq "install='demo.install'" "$AUR_DIR/PKGBUILD.0" || fail 'missing install='
[[ "$(wc -l < "$tmp/scans")" -eq 1 ]] || fail 'install scanned more than once'
[[ "$(run_hook post_install)" == $'==> demo: nothing was enabled.\nsudo systemctl enable --now demo.timer\nsystemctl --user enable --now watch.timer' ]] || fail 'automatic timer enable hints'
[[ "$(run_hook pre_remove)" == $'==> demo: disable the units you enabled before removing:\nsudo systemctl disable --now demo.timer\nsystemctl --user disable --now watch.timer' ]] || fail 'automatic timer disable hints'

# Services are used only when no timer is shipped.
unit_paths=(usr/lib/systemd/system/demo.service usr/lib/systemd/user/watch.service)
generate
[[ "$(run_hook post_install)" == $'==> demo: nothing was enabled.\nsudo systemctl enable --now demo.service\nsystemctl --user enable --now watch.service' ]] || fail 'service fallback'

cat >| "$AUR_DIR/aurgen.install.yaml" <<'EOF'
package:
  source: archive
  install_messages:
    post_install:
      - '  literal, with: spaces  '
      - '$(touch x)'
      - 'AURGEN_MESSAGES'
      - 'AURGEN_MESSAGES_'
      - ''
      - 'last line'
    post_upgrade:
      - 'upgrade $HOME `touch x`'
    pre_remove:
      - 'remove only after review'
  depends:
    - bash
EOF
generate
[[ "${PKG_DEPENDS[*]}" == bash ]] || fail 'message mapping swallowed adjacent metadata'
[[ "$(run_hook post_install)" == $'  literal, with: spaces  \n$(touch x)\nAURGEN_MESSAGES\nAURGEN_MESSAGES_\n\nlast line' ]] || fail 'configured lines changed or auto hints retained'
[[ "$(run_hook post_upgrade)" == 'upgrade $HOME `touch x`' ]] || fail 'upgrade text expanded'
[[ "$(run_hook pre_remove)" == 'remove only after review' ]] || fail 'remove override'
[[ ! -e "$tmp/x" && ! -e "$PROJECT_ROOT/x" ]] || fail 'message executed a command'

# Configured messages also generate a scriptlet without any installed units.
unit_paths=()
generate
[[ "$(run_hook pre_remove)" == 'remove only after review' ]] || fail 'messages require units'

# A missing hand file can be replaced by generated messages. They never take its name: the next
# run would keep that file as hand-written and miss later messages.
printf '\n  install: missing.install\n' >> "$AUR_DIR/aurgen.install.yaml"
generate
grep -Fxq "install='demo.install'" "$AUR_DIR/PKGBUILD.0" || fail 'missing file blocked generation'
[[ ! -e "$AUR_DIR/missing.install" ]] || fail 'generated under the name of the hand file'

# An explicit existing file wins and must not be rewritten.
printf '\n  install: hand.install\n' >> "$AUR_DIR/aurgen.install.yaml"
printf '%s\n' 'post_install() { echo hand; }' > "$AUR_DIR/hand.install"
rm "$scriptlet"
generate
grep -Fxq "install='hand.install'" "$AUR_DIR/PKGBUILD.0" || fail 'existing file not referenced'
[[ "$(cat "$AUR_DIR/hand.install")" == 'post_install() { echo hand; }' ]] || fail 'hand scriptlet changed'
[[ ! -e "$scriptlet" ]] || fail 'generated file despite existing install'

printf 'package:\n  install_messages:\n    post_install: echo unsafe\n' >| "$AUR_DIR/aurgen.install.yaml"
if load_aurgen_config 2>| "$tmp/invalid.err"; then
    fail 'non-list message accepted'
fi

# A hook name outside post_install/post_upgrade/pre_remove is rejected, not dropped.
for bad_hook in post_remove post_instal; do
    printf 'package:\n  install_messages:\n    %s:\n      - notice\n' "$bad_hook" >| "$AUR_DIR/aurgen.install.yaml"
    if load_aurgen_config 2>| "$tmp/hook.err"; then
        fail "unknown install_messages hook $bad_hook accepted"
    fi
    grep -Fxq "[config] Unknown install_messages hook: $bad_hook" "$tmp/hook.err" || fail "unknown hook $bad_hook not named"
    [[ ${#PKG_POST_INSTALL[@]} == 0 && ${#PKG_POST_UPGRADE[@]} == 0 && ${#PKG_PRE_REMOVE[@]} == 0 ]] || fail "unknown hook $bad_hook filled a message field"
done

# An unrelated package gets no scriptlet, and parsing resets all message fields.
printf 'package:\n  source: archive\n' >| "$AUR_DIR/aurgen.install.yaml"
generate
[[ "$PKG_INSTALL_MESSAGES" == 0 && ${#PKG_POST_INSTALL[@]} == 0 && ${#PKG_POST_UPGRADE[@]} == 0 && ${#PKG_PRE_REMOVE[@]} == 0 ]] || fail 'message fields were not reset'
if grep -q '^install=' "$AUR_DIR/PKGBUILD.0"; then
    fail 'install= on unrelated package'
fi

# A unit-less package with only post_upgrade configured writes no post_install hook.
cat >| "$AUR_DIR/aurgen.install.yaml" <<'EOF'
package:
  source: archive
  install_messages:
    post_upgrade:
      - 'upgrade notice'
EOF
unit_paths=()
rm -f "$scriptlet"
generate
grep -Fxq "install='demo.install'" "$AUR_DIR/PKGBUILD.0" || fail 'missing install='
[[ "$(run_hook post_upgrade)" == 'upgrade notice' ]] || fail 'post_upgrade hook'
grep -Fq 'post_upgrade()' "$scriptlet" || fail 'post_upgrade missing from scriptlet'
if grep -q 'post_install' "$scriptlet"; then
    fail 'unexpected post_install hook'
fi

# Template generation must replace linked .PKGBUILD.0.stamp files via a fresh sibling.
for link_kind in symlink hardlink; do
    ext_stamp="$tmp/ext-direct-stamp-$link_kind"
    printf 'external direct stamp %s\n' "$link_kind" >| "$ext_stamp"
    rm -f -- "$AUR_DIR/.PKGBUILD.0.stamp"
    if [[ "$link_kind" == symlink ]]; then
        ln -s -- "$ext_stamp" "$AUR_DIR/.PKGBUILD.0.stamp"
    else
        ln -- "$ext_stamp" "$AUR_DIR/.PKGBUILD.0.stamp"
    fi
    generate
    cmp -s "$ext_stamp" <(printf 'external direct stamp %s\n' "$link_kind") || fail "gen_pkgbuild0 wrote through $link_kind stamp"
    [[ -f "$AUR_DIR/.PKGBUILD.0.stamp" && ! -L "$AUR_DIR/.PKGBUILD.0.stamp" ]] || fail "gen_pkgbuild0 left $link_kind stamp linked"
    [[ "$(stat -c %h "$AUR_DIR/.PKGBUILD.0.stamp")" == 1 ]] || fail "gen_pkgbuild0 left $link_kind stamp hard-linked"
    [[ "$(<"$AUR_DIR/.PKGBUILD.0.stamp")" == "$(pkgbuild0_input_stamp)" ]] || fail "gen_pkgbuild0 wrote unexpected stamp content"
    if compgen -G "$AUR_DIR/.PKGBUILD.0.stamp.*" >/dev/null; then
        fail 'gen_pkgbuild0 left temporary stamp sibling behind'
    fi
done
rm -f -- "$AUR_DIR/.PKGBUILD.0.stamp"
ln -s -- "$tmp/ext-direct-stamp-dangling" "$AUR_DIR/.PKGBUILD.0.stamp"
generate
[[ ! -e "$tmp/ext-direct-stamp-dangling" ]] || fail 'gen_pkgbuild0 created target through dangling stamp symlink'
[[ -f "$AUR_DIR/.PKGBUILD.0.stamp" && ! -L "$AUR_DIR/.PKGBUILD.0.stamp" ]] || fail 'gen_pkgbuild0 left dangling stamp symlink'

# Scriptlet generation must replace linked destinations via a fresh sibling without writing through them.
for link_kind in symlink hardlink; do
    ext_hook="$tmp/ext-direct-hook-$link_kind"
    printf 'external direct hook %s\n' "$link_kind" >| "$ext_hook"
    rm -f -- "$scriptlet"
    if [[ "$link_kind" == symlink ]]; then
        ln -s -- "$ext_hook" "$scriptlet"
    else
        ln -- "$ext_hook" "$scriptlet"
    fi
    generate
    cmp -s "$ext_hook" <(printf 'external direct hook %s\n' "$link_kind") || fail "generate_install_scriptlet wrote through $link_kind hook"
    [[ -f "$scriptlet" && ! -L "$scriptlet" ]] || fail "generate_install_scriptlet left $link_kind hook linked"
    [[ "$(stat -c %h "$scriptlet")" == 1 ]] || fail "generate_install_scriptlet left $link_kind hook hard-linked"
    [[ "$(run_hook post_upgrade)" == 'upgrade notice' ]] || fail "generate_install_scriptlet wrote wrong content over $link_kind"
    if compgen -G "$AUR_DIR/.demo.install.*" >/dev/null; then
        fail 'generate_install_scriptlet left temporary hook sibling behind'
    fi
done
rm -f -- "$scriptlet"
ln -s -- "$tmp/ext-direct-hook-dangling" "$scriptlet"
generate
[[ ! -e "$tmp/ext-direct-hook-dangling" ]] || fail 'generate_install_scriptlet created target through dangling symlink'
[[ -f "$scriptlet" && ! -L "$scriptlet" ]] || fail 'generate_install_scriptlet left dangling hook symlink'

# New and link-replacing scriptlets get 0666 & ~umask, not mktemp's 0600; a regular file keeps its mode.
mode_preview="$tmp/mode-preview"
mkdir -p "$mode_preview"
printf "pkgname=demo\ninstall='demo.install'\n" >| "$mode_preview/PKGBUILD"
for umask_case in 022:644 027:640; do
    rm -f -- "$scriptlet"
    (umask "${umask_case%%:*}"; generate)
    [[ "$(stat -c %a "$scriptlet")" == "${umask_case#*:}" ]] || fail "new scriptlet under umask ${umask_case%%:*} has mode $(stat -c %a "$scriptlet")"
    rm -f -- "$mode_preview/demo.install"
    # shellcheck disable=SC2034 # PKGBUILD0 and PKG_INSTALL are read by copy_install_for_makepkg
    (OUT_DIR="$mode_preview" PKGBUILD0="" PKG_INSTALL=""; copy_install_for_makepkg "$mode_preview/PKGBUILD") || fail 'preview copy of the scriptlet failed'
    [[ "$(stat -c %a "$mode_preview/demo.install")" == "${umask_case#*:}" ]] || fail "preview scriptlet under umask ${umask_case%%:*} has mode $(stat -c %a "$mode_preview/demo.install")"
done
ext_mode_hook="$tmp/ext-mode-hook"
printf 'external mode hook\n' >| "$ext_mode_hook"
chmod 0600 "$ext_mode_hook"
rm -f -- "$scriptlet"
ln -s -- "$ext_mode_hook" "$scriptlet"
(umask 022; generate)
[[ "$(stat -c %a "$scriptlet")" == 644 ]] || fail "scriptlet replacing a symlink has mode $(stat -c %a "$scriptlet")"
[[ "$(stat -c %a "$ext_mode_hook")" == 600 ]] || fail 'symlink target mode changed'
cmp -s "$ext_mode_hook" <(printf 'external mode hook\n') || fail 'symlink target content changed'
chmod 0754 "$scriptlet"
(umask 022; generate)
[[ "$(stat -c %a "$scriptlet")" == 754 ]] || fail "regenerated scriptlet lost its custom mode: $(stat -c %a "$scriptlet")"
rm -f -- "$scriptlet"
chmod 0604 "$ext_mode_hook"
ln -- "$ext_mode_hook" "$scriptlet"
(umask 077; generate)
[[ "$(stat -c %a "$scriptlet")" == 604 && "$(stat -c %h "$scriptlet")" == 1 ]] || fail 'scriptlet replacing a hard link lost its mode or stayed linked'
[[ "$(stat -c %a "$ext_mode_hook")" == 604 ]] || fail 'hard link target mode changed'
cmp -s "$ext_mode_hook" <(printf 'external mode hook\n') || fail 'hard link target content changed'
if compgen -G "$AUR_DIR/.demo.install.*" >/dev/null; then
    fail 'scriptlet mode handling left temporary sibling behind'
fi
# A real run moves the old hook into the recovery dir before regenerating it.
generate_with_recovery() {
    local recovery
    recovery="$(mktemp -d "$tmp/recovery-mode.XXXXXX")" || exit 1
    mkdir -p -- "$recovery/assets"
    (umask 022; _AURGEN_RECOVERY_DIR="$recovery" _AURGEN_RUN_ARTIFACTS=(); generate)
    printf '%s\n' "$recovery"
}
rm -f -- "$scriptlet"
generate
chmod 0640 "$scriptlet"
recovery_dir="$(generate_with_recovery)"
[[ -f "$recovery_dir/assets/demo.install" ]] || fail 'real regeneration did not move the old hook into the recovery dir'
[[ "$(stat -c %a "$scriptlet")" == 640 ]] || fail "real regeneration lost the custom scriptlet mode: $(stat -c %a "$scriptlet")"
rm -f -- "$scriptlet"
chmod 0600 "$ext_mode_hook"
ln -s -- "$ext_mode_hook" "$scriptlet"
recovery_dir="$(generate_with_recovery)"
[[ -L "$recovery_dir/assets/demo.install" ]] || fail 'real regeneration did not move the symlinked hook into the recovery dir'
[[ "$(stat -c %a "$scriptlet")" == 644 ]] || fail "real regeneration took the mode through a symlinked hook: $(stat -c %a "$scriptlet")"
[[ "$(stat -c %a "$ext_mode_hook")" == 600 ]] || fail 'real regeneration changed the symlink target mode'
rm -f -- "$scriptlet"
recovery_dir="$(generate_with_recovery)"
[[ ! -e "$recovery_dir/assets/demo.install" ]] || fail 'first generation left a hook in the recovery dir'
[[ "$(stat -c %a "$scriptlet")" == 644 ]] || fail "first real generation has mode $(stat -c %a "$scriptlet")"

# Early write failures inside generate_install_scriptlet and write_install_messages must fail
# instead of being masked by later commands, and must keep the previous complete hook intact.
printf 'previous complete hook\n' >| "$scriptlet"
if (
    PKG_INSTALL_MESSAGES=1
    PKG_POST_INSTALL=('first message')
    PKG_POST_UPGRADE=('second message')
    PKG_PRE_REMOVE=('third message')
    write_install_messages() {
        if [[ "$1" == post_install ]]; then
            printf 'partial\n'
            return 1
        fi
        printf '%s() { :; }\n' "$1"
        return 0
    }
    generate_install_scriptlet "$scriptlet" demo
); then
    fail 'generate_install_scriptlet masked an early write_install_messages failure'
fi
cmp -s "$scriptlet" <(printf 'previous complete hook\n') || fail 'early hook write failure overwrote previous hook'
if compgen -G "$AUR_DIR/.demo.install.*" >/dev/null; then
    fail 'failed hook write left temporary sibling behind'
fi

if (
    PKG_INSTALL_MESSAGES=1
    PKG_POST_INSTALL=('first message')
    PKG_POST_UPGRADE=()
    PKG_PRE_REMOVE=()
    printf_calls=0
    printf() {
        printf_calls=$((printf_calls + 1))
        if (( printf_calls == 1 )); then
            builtin printf 'partial\n'
            return 1
        fi
        # shellcheck disable=SC2059 # Forwarding printf wrapper arguments verbatim
        builtin printf "$@"
    }
    generate_install_scriptlet "$scriptlet" demo
); then
    fail 'write_install_messages masked an early printf failure'
fi
cmp -s "$scriptlet" <(printf 'previous complete hook\n') || fail 'early printf failure overwrote previous hook'
if compgen -G "$AUR_DIR/.demo.install.*" >/dev/null; then
    fail 'failed printf hook write left temporary sibling behind'
fi

if (
    PKG_INSTALL_MESSAGES=1
    PKG_POST_INSTALL=('first message')
    PKG_POST_UPGRADE=()
    PKG_PRE_REMOVE=()
    mv() { return 1; }
    generate_install_scriptlet "$scriptlet" demo
); then
    fail 'generate_install_scriptlet ignored a rename failure'
fi
cmp -s "$scriptlet" <(printf 'previous complete hook\n') || fail 'failed rename overwrote previous hook'
if compgen -G "$AUR_DIR/.demo.install.*" >/dev/null; then
    fail 'failed rename left temporary sibling behind'
fi
rm -f "$scriptlet"

# Preview deployment finds the generated file beside PKGBUILD, before AUR_DIR.
# shellcheck source=../lib/aur-integration.sh
source "$ROOT/lib/aur-integration.sh"
PKGBUILD="$OUT_DIR/PKGBUILD"
SRCINFO="$OUT_DIR/.SRCINFO"
printf 'pkgbase=demo\npkgname=demo\npkgver=1.0\npkgrel=1\ninstall="${pkgbase}.install"\n' > "$PKGBUILD"
printf 'pkgbase = demo\n\tpkgver = 1.0\n\tpkgrel = 1\n\tinstall = demo.install\n\npkgname = demo\n' > "$SRCINFO"
printf 'output scriptlet\n' > "$OUT_DIR/demo.install"
printf 'stale scriptlet\n' > "$AUR_DIR/demo.install"
export AUR_REPO_DIR="$tmp/checkout"
export AUR_COMMIT_MESSAGE='Update to version {version}'
export dry_run=1
deploy_to_aur demo > "$tmp/deploy.out"
grep -Fxq '+output scriptlet' "$tmp/deploy.out" || fail 'deploy missed output scriptlet'
if grep -Fq '+stale scriptlet' "$tmp/deploy.out"; then
    fail 'deploy used stale scriptlet'
fi
rm "$OUT_DIR/demo.install"
deploy_to_aur demo >| "$tmp/deploy.out"
grep -Fxq '+stale scriptlet' "$tmp/deploy.out" || fail 'deploy lost existing file fallback'

# install= may name the file through $pkgname, as hand-written PKGBUILDs often do.
for value in '$pkgname.install' '"${pkgname}.install"' "'demo.install'"; do
    printf 'pkgname=demo\ninstall=%s\n' "$value" >| "$tmp/PKGBUILD.var"
    got=$(pkgbuild_install_file "$tmp/PKGBUILD.var")
    [[ "$got" == demo.install ]] || fail "install=$value resolved to [$got]"
done
printf 'pkgname=demo\n' >| "$tmp/PKGBUILD.var"
[[ -z "$(pkgbuild_install_file "$tmp/PKGBUILD.var")" ]] || fail 'no install= should print nothing'

# install= may also name the file through $pkgbase; makepkg defaults pkgbase to pkgname.
for value in '"${pkgbase}.install"' '$pkgbase.install'; do
    printf 'pkgbase=demo\npkgname=demo-bin\ninstall=%s\n' "$value" >| "$tmp/PKGBUILD.base"
    got=$(pkgbuild_install_file "$tmp/PKGBUILD.base")
    [[ "$got" == demo.install ]] || fail "install=$value with pkgbase resolved to [$got]"
    printf 'pkgname=demo\ninstall=%s\n' "$value" >| "$tmp/PKGBUILD.base"
    got=$(pkgbuild_install_file "$tmp/PKGBUILD.base")
    [[ "$got" == demo.install ]] || fail "install=$value without pkgbase resolved to [$got]"
done
printf 'pkgname=demo\npkgbase="${pkgname}-core"\ninstall="${pkgbase}.install"\n' >| "$tmp/PKGBUILD.base"
got=$(pkgbuild_install_file "$tmp/PKGBUILD.base")
[[ "$got" == demo-core.install ]] || fail "pkgbase naming \$pkgname resolved to [$got]"

# The hook baseline is recorded for a ${pkgbase}.install recipe, not deleted.
# shellcheck source=../lib/modes/aur.sh
(source "$ROOT/lib/modes/aur.sh"
 base_dir="$tmp/baseline"
 mkdir -p "$base_dir"
 printf 'pkgbase=demo\npkgname=demo\npkgver=1.0\npkgrel=1\ninstall="${pkgbase}.install"\n' >| "$base_dir/PKGBUILD"
 printf 'post_install() { :; }\n' >| "$base_dir/demo.install"
 aur_save_install_baseline "$base_dir" || fail 'aur_save_install_baseline failed for ${pkgbase}.install'
 [[ -s "$base_dir/.aurgen-install.sha256" ]] || fail 'aur_save_install_baseline did not record the ${pkgbase}.install hook'
) || fail 'hook baseline check for ${pkgbase}.install failed'

printf 'pkgname=demo # (pkg)\ninstall=demo.install # (scriptlet)\n' >| "$tmp/PKGBUILD.comment"
got=$(pkgbuild_install_file "$tmp/PKGBUILD.comment")
[[ "$got" == demo.install ]] || fail "commented install= resolved to [$got]"

printf "pkgname='demo' # pkg\ninstall='\$pkgname.install' # inline note\n" >| "$tmp/PKGBUILD.comment-q"
got=$(pkgbuild_install_file "$tmp/PKGBUILD.comment-q")
[[ "$got" == demo.install ]] || fail "commented quoted install= resolved to [$got]"

printf 'pkgname="demo" # note\ninstall="${pkgname}#1.install" # trailing comment\n' >| "$tmp/PKGBUILD.hash"
got=$(pkgbuild_install_file "$tmp/PKGBUILD.hash")
[[ "$got" == 'demo#1.install' ]] || fail "quoted hash install= resolved to [$got]"

printf 'pkgname=demo\ninstall= # empty\n' >| "$tmp/PKGBUILD.empty-comment"
[[ -z "$(pkgbuild_install_file "$tmp/PKGBUILD.empty-comment")" ]] || fail 'empty commented install= should print nothing'

# A generated scriptlet (install_messages) in the dry-run output is never replaced from aur/;
# a hand-written one (package.install) always is, whatever the mtimes.
cp_dir="$tmp/cp-install"
mkdir -p "$cp_dir/aur/dry-run"
printf "pkgname=x\ninstall='x.install'\n" >| "$cp_dir/aur/dry-run/PKGBUILD"
printf 'old aur copy\n' >| "$cp_dir/aur/x.install"
printf 'generated this run\n' >| "$cp_dir/aur/dry-run/x.install"
touch -d '2030-01-01' "$cp_dir/aur/x.install"
# shellcheck disable=SC2034 # PKGBUILD0 and PKG_* are read by copy_install_for_makepkg
(AUR_DIR="$cp_dir/aur" OUT_DIR="$cp_dir/aur/dry-run" PKGBUILD0="$cp_dir/aur/dry-run/PKGBUILD.0" PKG_POST_INSTALL=("hello"); copy_install_for_makepkg "$cp_dir/aur/dry-run/PKGBUILD") || fail "copy_install_for_makepkg failed"
grep -Fxq 'generated this run' "$cp_dir/aur/dry-run/x.install" || fail "aur/ replaced a generated dry-run scriptlet" "$cp_dir/aur/dry-run/x.install"
# A dry run that reuses aur/PKGBUILD.0 generates no scriptlet of its own: copy it from aur/.
rm -f -- "$cp_dir/aur/dry-run/x.install"
# shellcheck disable=SC2034 # PKGBUILD0 and PKG_* are read by copy_install_for_makepkg
(AUR_DIR="$cp_dir/aur" OUT_DIR="$cp_dir/aur/dry-run" PKGBUILD0="$cp_dir/aur/PKGBUILD.0" PKG_POST_INSTALL=("hello"); copy_install_for_makepkg "$cp_dir/aur/dry-run/PKGBUILD") || fail "copy_install_for_makepkg failed"
grep -Fxq 'old aur copy' "$cp_dir/aur/dry-run/x.install" || fail "a dry run reusing aur/PKGBUILD.0 did not get the aur/ scriptlet" "$cp_dir/aur/dry-run/x.install"
printf 'edited by hand\n' >| "$cp_dir/aur/x.install"
touch -d '2001-01-01' "$cp_dir/aur/x.install"
(AUR_DIR="$cp_dir/aur" OUT_DIR="$cp_dir/aur/dry-run" PKG_POST_INSTALL=() PKG_POST_UPGRADE=() PKG_PRE_REMOVE=(); copy_install_for_makepkg "$cp_dir/aur/dry-run/PKGBUILD") || fail "copy_install_for_makepkg failed"
grep -Fxq 'edited by hand' "$cp_dir/aur/dry-run/x.install" || fail "an older hand-written aur/ scriptlet did not reach the dry run" "$cp_dir/aur/dry-run/x.install"

# A scriptlet derived solely from systemd units beside the active preview PKGBUILD.0 must survive.
printf 'stale published systemd hook\n' >| "$cp_dir/aur/x.install"
printf 'fresh systemd preview hook\n' >| "$cp_dir/aur/dry-run/x.install"
# shellcheck disable=SC2034 # PKGBUILD0, PKG_INSTALL and PKG_* are read by copy_install_for_makepkg
(AUR_DIR="$cp_dir/aur" OUT_DIR="$cp_dir/aur/dry-run" PKGBUILD0="$cp_dir/aur/dry-run/PKGBUILD.0" PKG_INSTALL="" PKG_POST_INSTALL=() PKG_POST_UPGRADE=() PKG_PRE_REMOVE=(); copy_install_for_makepkg "$cp_dir/aur/dry-run/PKGBUILD") || fail "copy_install_for_makepkg failed for systemd-only hook"
grep -Fxq 'fresh systemd preview hook' "$cp_dir/aur/dry-run/x.install" || fail "aur/ replaced a systemd-only generated dry-run scriptlet" "$cp_dir/aur/dry-run/x.install"

# A configured hand-written package.install still refreshes the preview copy even with a dry-run PKGBUILD.0.
printf 'updated hand package.install\n' >| "$cp_dir/aur/x.install"
# shellcheck disable=SC2034 # PKGBUILD0, PKG_INSTALL and PKG_* are read by copy_install_for_makepkg
(AUR_DIR="$cp_dir/aur" OUT_DIR="$cp_dir/aur/dry-run" PKGBUILD0="$cp_dir/aur/dry-run/PKGBUILD.0" PKG_INSTALL="x.install" PKG_POST_INSTALL=() PKG_POST_UPGRADE=() PKG_PRE_REMOVE=(); copy_install_for_makepkg "$cp_dir/aur/dry-run/PKGBUILD") || fail "copy_install_for_makepkg failed for configured package.install"
grep -Fxq 'updated hand package.install' "$cp_dir/aur/dry-run/x.install" || fail "configured package.install did not refresh the preview hook" "$cp_dir/aur/dry-run/x.install"

# Refreshing a linked preview destination must replace the link via a sibling and keep external targets intact.
for link_kind in symlink hardlink; do
    ext_cp="$tmp/ext-cp-hook-$link_kind"
    printf 'external preview target %s\n' "$link_kind" >| "$ext_cp"
    rm -f -- "$cp_dir/aur/dry-run/x.install"
    if [[ "$link_kind" == symlink ]]; then
        ln -s -- "$ext_cp" "$cp_dir/aur/dry-run/x.install"
    else
        ln -- "$ext_cp" "$cp_dir/aur/dry-run/x.install"
    fi
    # shellcheck disable=SC2034 # PKGBUILD0 is read by copy_install_for_makepkg
    (AUR_DIR="$cp_dir/aur" OUT_DIR="$cp_dir/aur/dry-run" PKGBUILD0="$cp_dir/aur/PKGBUILD.0" PKG_INSTALL=""; copy_install_for_makepkg "$cp_dir/aur/dry-run/PKGBUILD") || fail "copy_install_for_makepkg failed for $link_kind"
    cmp -s "$ext_cp" <(printf 'external preview target %s\n' "$link_kind") || fail "copy_install_for_makepkg wrote through $link_kind"
    [[ -f "$cp_dir/aur/dry-run/x.install" && ! -L "$cp_dir/aur/dry-run/x.install" ]] || fail "copy_install_for_makepkg left $link_kind linked"
    [[ "$(stat -c %h "$cp_dir/aur/dry-run/x.install")" == 1 ]] || fail "copy_install_for_makepkg left $link_kind hard-linked"
    grep -Fxq 'updated hand package.install' "$cp_dir/aur/dry-run/x.install" || fail "copy_install_for_makepkg wrote wrong content for $link_kind"
    if compgen -G "$cp_dir/aur/dry-run/.x.install.*" >/dev/null; then
        fail "copy_install_for_makepkg left temporary sibling behind for $link_kind"
    fi
done
rm -f -- "$cp_dir/aur/dry-run/x.install"
ln -s -- "$tmp/ext-cp-hook-dangling" "$cp_dir/aur/dry-run/x.install"
# shellcheck disable=SC2034 # PKGBUILD0 is read by copy_install_for_makepkg
(AUR_DIR="$cp_dir/aur" OUT_DIR="$cp_dir/aur/dry-run" PKGBUILD0="$cp_dir/aur/PKGBUILD.0" PKG_INSTALL=""; copy_install_for_makepkg "$cp_dir/aur/dry-run/PKGBUILD") || fail "copy_install_for_makepkg failed for dangling symlink"
[[ ! -e "$tmp/ext-cp-hook-dangling" ]] || fail "copy_install_for_makepkg created target through dangling symlink"
[[ -f "$cp_dir/aur/dry-run/x.install" && ! -L "$cp_dir/aur/dry-run/x.install" ]] || fail "copy_install_for_makepkg left dangling symlink"

# A failed copy in copy_install_for_makepkg must preserve the previous preview hook and clean its temp file.
printf 'previous preview hook\n' >| "$cp_dir/aur/dry-run/x.install"
if (
    # shellcheck disable=SC2034 # PKGBUILD0 and PKG_INSTALL are read by copy_install_for_makepkg
    AUR_DIR="$cp_dir/aur" OUT_DIR="$cp_dir/aur/dry-run" PKGBUILD0="$cp_dir/aur/PKGBUILD.0" PKG_INSTALL=""
    cp() {
        printf 'truncated\n' >| "${@: -1}"
        return 1
    }
    copy_install_for_makepkg "$cp_dir/aur/dry-run/PKGBUILD"
); then
    fail 'copy_install_for_makepkg succeeded despite cp failure'
fi
cmp -s "$cp_dir/aur/dry-run/x.install" <(printf 'previous preview hook\n') || fail 'failed copy_install_for_makepkg overwrote previous preview hook'
if compgen -G "$cp_dir/aur/dry-run/.x.install.*" >/dev/null; then
    fail 'failed copy_install_for_makepkg left temporary sibling behind'
fi

# Exercise CLI recovery with a fresh template, then with an already published hook.
unset -f git
unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG GIT_CONFIG_PARAMETERS STUB_SRCINFO_RC STUB_RELINK_STAMP
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
git init -q "$tmp/recovery"
cd "$tmp/recovery"
scriptlet="$PWD/aur/demo.install"
git remote add origin https://github.com/example/demo.git
git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
mkdir aur "$tmp/published"
makepkg() {
    [[ "$1" == --printsrcinfo ]] || return 1
    if [[ -n "${STUB_RELINK_STAMP:-}" ]]; then
        local kind="${STUB_RELINK_STAMP%%:*}" target="${STUB_RELINK_STAMP#*:}"
        rm -f -- .PKGBUILD.0.stamp
        if [[ "$kind" == symlink ]]; then
            ln -s -- "$target" .PKGBUILD.0.stamp
        else
            ln -- "$target" .PKGBUILD.0.stamp
        fi
    fi
    sed -nE "s/^(pkgdesc|install)='(.*)'$/\t\1 = \2/p" PKGBUILD
    return "${STUB_SRCINFO_RC:-0}"
}
export -f gh makepkg
set_notice() {
    printf 'package:\n  source: archive\n  description: %s\n  install_messages:\n    post_install:\n      - %s\n' "$1" "$1" >| aur/aurgen.install.yaml
}
run_git_mode() {
    "$ROOT/bin/aurgen" "$@" git </dev/null >| "$tmp/recovery.log" 2>&1
}
expect_recovery() {
    local file
    if run_git_mode || ! grep -Fq "$1" "$tmp/recovery.log"; then
        cat "$tmp/recovery.log" >&2
        fail "expected git mode to fail with '$1'"
    fi
    for file in PKGBUILD .SRCINFO demo.install; do
        if [[ -f "$tmp/published/$file" ]]; then
            cmp -s "$tmp/published/$file" "aur/$file" || fail "failed run changed the published $file"
        else
            [[ ! -e "aur/$file" ]] || fail "failed run left a new $file"
        fi
    done
}
set_notice 'first notice'
STUB_SRCINFO_RC=1 expect_recovery 'makepkg --printsrcinfo failed'
run_git_mode || { cat "$tmp/recovery.log" >&2; fail 'first retry failed'; }
[[ "$(run_hook post_install)" == 'first notice' ]] || fail 'first retry lost the generated hook'
cp -- aur/{PKGBUILD,.SRCINFO,demo.install} "$tmp/published/"

# A preview can reuse the published template while its generated hook is present.
published_files=(aur/PKGBUILD.0 aur/.PKGBUILD.0.stamp aur/PKGBUILD aur/.SRCINFO)
published_before=$(sha256sum "${published_files[@]}")
run_git_mode --dry-run || { cat "$tmp/recovery.log" >&2; fail 'preview with an intact hook failed'; }
[[ ! -e aur/dry-run/PKGBUILD.0 ]] || fail 'preview regenerated an intact published template'
cmp -s "$scriptlet" aur/dry-run/demo.install || fail 'preview did not copy the published hook'

# Lose the published hook, then the hook beside the stamped preview template.
for missing_hook in "$scriptlet" aur/dry-run/demo.install; do
    rm -- "$missing_hook"
    run_git_mode --dry-run || { cat "$tmp/recovery.log" >&2; fail "preview after removing $missing_hook failed"; }
    [[ -f aur/dry-run/PKGBUILD.0 ]] || fail 'preview reused a published template with a missing hook'
    cmp -s "$tmp/published/demo.install" aur/dry-run/demo.install || fail "preview did not repair $missing_hook in aur/dry-run"
    [[ ! -e "$scriptlet" ]] || fail 'preview wrote the hook to aur/'
done
[[ "$published_before" == "$(sha256sum "${published_files[@]}")" ]] || fail 'preview changed the published packaging files'
run_git_mode || { cat "$tmp/recovery.log" >&2; fail 'git mode with a missing hook failed'; }
cmp -s "$tmp/published/demo.install" "$scriptlet" || fail 'git mode did not recreate the published hook'
rm -f -- aur/PKGBUILD.0.bak
run_git_mode || { cat "$tmp/recovery.log" >&2; fail 'git mode with a repaired hook failed'; }
[[ ! -e aur/PKGBUILD.0.bak ]] || fail 'git mode regenerated an intact template after repairing the hook'

set_notice 'second notice'
GH_USER=bad/owner expect_recovery 'Invalid GitHub owner'
STUB_SRCINFO_RC=1 expect_recovery 'makepkg --printsrcinfo failed'
run_git_mode || { cat "$tmp/recovery.log" >&2; fail 'retry with updated messages failed'; }
grep -Fxq "pkgdesc='second notice'" aur/PKGBUILD || fail 'retry published the old recipe'
grep -Fxq $'\tpkgdesc = second notice' aur/.SRCINFO || fail 'retry published the old metadata'
grep -Fxq $'\tinstall = demo.install' aur/.SRCINFO || fail 'retry lost the install reference'
[[ "$(run_hook post_install)" == 'second notice' ]] || fail 'retry published the wrong install message'

# Linked .PKGBUILD.0.stamp targets must retain their bytes through template generation and forced rollback.
cp -- aur/{PKGBUILD,.SRCINFO,demo.install} "$tmp/published/"
for link_kind in symlink hardlink; do
    ext_gen_stamp="$tmp/ext-cli-gen-stamp-$link_kind"
    ext_rb_stamp="$tmp/ext-cli-rb-stamp-$link_kind"
    ext_ok_stamp="$tmp/ext-cli-ok-stamp-$link_kind"
    printf 'external cli gen stamp %s\n' "$link_kind" >| "$ext_gen_stamp"
    printf 'external cli rb stamp %s\n' "$link_kind" >| "$ext_rb_stamp"
    printf 'external cli ok stamp %s\n' "$link_kind" >| "$ext_ok_stamp"

    set_notice "linked notice $link_kind"
    rm -f -- aur/.PKGBUILD.0.stamp
    if [[ "$link_kind" == symlink ]]; then
        ln -s -- "$ext_gen_stamp" aur/.PKGBUILD.0.stamp
    else
        ln -- "$ext_gen_stamp" aur/.PKGBUILD.0.stamp
    fi
    STUB_SRCINFO_RC=1 STUB_RELINK_STAMP="$link_kind:$ext_rb_stamp" expect_recovery 'makepkg --printsrcinfo failed'
    cmp -s "$ext_gen_stamp" <(printf 'external cli gen stamp %s\n' "$link_kind") || fail "CLI template generation wrote through $link_kind stamp"
    cmp -s "$ext_rb_stamp" <(printf 'external cli rb stamp %s\n' "$link_kind") || fail "CLI rollback truncated through $link_kind stamp"
    [[ -f aur/.PKGBUILD.0.stamp && ! -L aur/.PKGBUILD.0.stamp && "$(stat -c %h aur/.PKGBUILD.0.stamp)" == 1 && ! -s aur/.PKGBUILD.0.stamp ]] ||
        fail "CLI rollback did not replace $link_kind stamp with a detached empty file"
    if compgen -G 'aur/.PKGBUILD.0.stamp.*' >/dev/null; then
        fail 'CLI rollback left temporary stamp sibling behind'
    fi

    rm -f -- aur/.PKGBUILD.0.stamp
    if [[ "$link_kind" == symlink ]]; then
        ln -s -- "$ext_ok_stamp" aur/.PKGBUILD.0.stamp
    else
        ln -- "$ext_ok_stamp" aur/.PKGBUILD.0.stamp
    fi
    run_git_mode || { cat "$tmp/recovery.log" >&2; fail "retry with $link_kind stamp failed"; }
    cmp -s "$ext_ok_stamp" <(printf 'external cli ok stamp %s\n' "$link_kind") || fail "CLI retry wrote through $link_kind stamp"
    [[ -f aur/.PKGBUILD.0.stamp && ! -L aur/.PKGBUILD.0.stamp && "$(stat -c %h aur/.PKGBUILD.0.stamp)" == 1 && -s aur/.PKGBUILD.0.stamp ]] ||
        fail "CLI retry did not replace $link_kind stamp with a detached file"
    grep -Fxq "pkgdesc='linked notice $link_kind'" aur/PKGBUILD || fail "retry with $link_kind stamp published wrong recipe"
    grep -Fxq $'\t'"pkgdesc = linked notice $link_kind" aur/.SRCINFO || fail "retry with $link_kind stamp published wrong metadata"
    [[ "$(run_hook post_install)" == "linked notice $link_kind" ]] || fail "retry with $link_kind stamp published wrong hook"
    cp -- aur/{PKGBUILD,.SRCINFO,demo.install} "$tmp/published/"
done

set_notice 'alternate message'
mv aur/aurgen.install.yaml alternate.yaml
printf 'package:\n  install: demo.install\n' > aur/aurgen.install.yaml
printf 'post_install() { echo manual; }\n' >| "$scriptlet"
run_git_mode || fail "could not select a maintained hook"
if run_git_mode -c alternate.yaml || ! grep -Fq 'demo.install' "$tmp/recovery.log"; then
    fail "alternate generation did not refuse the maintained hook"
fi
[[ "$(run_hook post_install)" == manual ]] || fail "alternate generation replaced the default hook"

echo 'install scriptlet tests passed'
