#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen initialization: color setup, env vars, traps, and early checks

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

# Source helpers for logging and info output
# shellcheck disable=SC1091
. "$LIB_INSTALL_DIR/helpers.sh"
# Source color setup
# shellcheck disable=SC1091
. "$LIB_INSTALL_DIR/colors.sh"

# Call color initialization
init_colors

# Tool-to-package mapping for Arch Linux hints (declared on source so pre-init require() hints work)
if ! declare -p PKG_HINT >/dev/null 2>&1; then
    # shellcheck disable=SC2034 # Used externally by sourced scripts
    declare -gAr PKG_HINT=(
        [updpkgsums]=pacman-contrib
        [makepkg]=base-devel
        [curl]=curl
        [gpg]=gnupg
        [gh]=github-cli
        [flock]=util-linux
        [awk]=gawk
        [git]=git
        [jq]=jq
        [shellcheck]=shellcheck
        [namcap]=namcap
    )
fi

# True when aurgen_init should initialize $AUR_DIR and its .gitignore.
_init_needs_aur_dir() {
    local aur_dir="$1"
    # Read-only modes inspect aur/ but never create it or rewrite aur/.gitignore.
    # recover only puts back the backups it finds in an existing aur/.
    case "${AURGEN_MODE:-}" in
        aur-status|doctor|recover) return 1 ;;
        aur-deploy)
            if (( ${dry_run:-0} && ${AURGEN_ROLLBACK:-0} )); then
                return 1
            fi
            ;;
    esac
    [[ "${AURGEN_MODE:-}" != "config" ]] && return 0
    case "${AURGEN_CONFIG_ACTION:-}" in
        generate|gen|g|edit|e|reset|r|import|i|init) ;;
        *) return 1 ;;
    esac
    _init_config_in_aur_dir "$aur_dir"
}

# True when the mode may run the first-run import of an existing aur/PKGBUILD.
# lint, clean, config, test and the read-only modes never import. An unset or unknown mode
# imports, so a mode missing from this list stays in the importing class and a direct
# aurgen_init caller (tests) keeps the full run.
_init_mode_imports_recipe() {
    case "${AURGEN_MODE:-}" in
        lint|clean|config|test|aur-status|doctor|recover) return 1 ;;
    esac
    return 0
}

# True when the mode generates PKGBUILD.0 and .gitattributes: the importing modes minus the
# AUR clone modes, which only read the generated files. Unset or unknown modes generate.
_init_mode_generates_pkgbuild0() {
    _init_mode_imports_recipe || return 1
    case "${AURGEN_MODE:-}" in
        aur-init|aur-deploy|aur-push|aur-pull) return 1 ;;
    esac
    return 0
}

# True when the selected configuration file lives inside $1 (the default one always does).
_init_config_in_aur_dir() {
    [[ -z "${AURGEN_CONFIG_FILE:-}" ]] && return 0
    local cfg_real aur_real
    cfg_real="$(realpath -m -- "$AURGEN_CONFIG_FILE")"
    aur_real="$(realpath -m -- "$1")"
    [[ "$cfg_real" == "${aur_real%/}/"* ]]
}

# Print package.install from a configuration file without touching the caller's globals.
_init_config_hook() (
    load_aurgen_config "$1" >/dev/null 2>&1 || exit 1
    printf '%s' "${PKG_INSTALL:-}"
)

# Sync aur/.gitignore with the saved project configuration. The selected file
# ($1) stands in only while aur/aurgen.install.yaml does not exist. An invalid
# source keeps the current rules.
aurgen_refresh_aur_gitignore() {
    local selected="${1:-}" source="" hook=""
    if [[ -f "$AUR_DIR/aurgen.install.yaml" ]]; then
        source="$AUR_DIR/aurgen.install.yaml"
    elif [[ -n "$selected" && -f "$selected" ]]; then
        source="$selected"
    fi
    if [[ -n "$source" ]]; then
        hook=$(_init_config_hook "$source") || return 0
    fi
    _init_update_aur_gitignore "$AUR_DIR/.gitignore" "$hook"
}

# Refresh only complete aurgen templates. Extra project rules make the file custom.
_init_update_aur_gitignore() {
    local file="$1" hook="$2" current=""
    local defaults=$'*\n!.gitignore\n!aurgen.install.yaml'
    local begin="$defaults"$'\n# BEGIN aurgen package.install'
    local end=$'\n# END aurgen package.install'
    if [[ -e "$file" || -L "$file" ]]; then
        [[ -f "$file" && ! -L "$file" ]] || return 0
        # Read to EOF so trailing blank lines survive the comparison. A NUL is custom.
        IFS= read -r -d '' current < "$file" && return 0
        current="${current%$'\n'}"
        local rule=$'\n!/[^/\n]+'
        if [[ "$current" != "$defaults" && ! "$current" =~ ^"$begin"($rule)?"$end"$ ]]; then
            return 0
        fi
    fi

    local wanted="$begin"
    if [[ -n "$hook" && "$hook" != .* && "$hook" != */* && "$hook" != *$'\n'* ]]; then
        hook="${hook//\\/\\\\}"
        hook="${hook//\*/\\*}"
        hook="${hook//\?/\\?}"
        hook="${hook//\[/\\[}"
        wanted+=$'\n!/'"$hook"
    fi
    wanted+="$end"
    [[ "$current" != "$wanted" ]] || return 0
    if ! printf '%s\n' "$wanted" 2>/dev/null >| "$file"; then
        err "[aurgen] Cannot write $file"
        return 1
    fi
}

# First line of a staged import preview, followed by the SHA-256 of the rest.
_INIT_IMPORT_PREVIEW_TAG='# aurgen import preview, removed once the recipe is gone; sha256'

# Replace the previous preview only after validating a fresh import. The tag
# lets a later dry run tell this file from a generated or hand-edited config.
_init_import_preview() (
    local pkgbuild="$1" config_file="$2" staging sum
    staging="$(mktemp -d -- "${config_file%/*}/.aurgen-import.XXXXXX")" || return 1
    trap 'rm -rf -- "$staging"' EXIT
    config_import "$pkgbuild" "$staging/import.yaml" || return 1
    sum=$(sha256sum < "$staging/import.yaml") || return 1
    { printf '%s %s\n' "$_INIT_IMPORT_PREVIEW_TAG" "${sum%% *}" &&
        cat -- "$staging/import.yaml"; } >| "$staging/aurgen.install.yaml" || return 1
    mv -fT -- "$staging/aurgen.install.yaml" "$config_file"
)

# True when <file> is an import preview exactly as _init_import_preview wrote it.
_init_is_import_preview() {
    local file="$1" first sum
    [[ -f "$file" && ! -L "$file" ]] || return 1
    IFS= read -r first < "$file" || return 1
    [[ "$first" == "$_INIT_IMPORT_PREVIEW_TAG "* ]] || return 1
    sum=$(tail -n +2 -- "$file" | sha256sum) || return 1
    [[ "${first#"$_INIT_IMPORT_PREVIEW_TAG "}" == "${sum%% *}" ]]
}

# True when <file> is byte for byte the default config a dry run without a
# recipe generates.
_init_is_generated_default() (
    local file="$1" staging
    [[ -f "$file" && ! -L "$file" ]] || return 1
    staging="$(mktemp -d -- "${file%/*}/.aurgen-import.XXXXXX")" || return 1
    trap 'rm -rf -- "$staging"' EXIT
    generate_default_config "$staging/default.yaml" >/dev/null 2>&1 || return 1
    cmp -s -- "$staging/default.yaml" "$file"
)

# Old stamps have no template checksum. The writer finished PKGBUILD.0 first.
_init_legacy_template_edited() {
    local stamp="$1/.PKGBUILD.0.stamp" stored
    [[ -s "$stamp" && "$1/PKGBUILD.0" -nt "$stamp" ]] || return 1
    stored=$(<"$stamp") || return 1
    [[ "${stored%$'\noffline'}" == *$'\n'[01] ]]
}

# A valid unstamped template is hand-written. A generated one needs both its
# original inputs and any install scriptlet it generated beside PKGBUILD.0.
# An offline dry-run stamp only satisfies another offline dry run.
_init_pkgbuild0_current() {
    local dir="$1" config_file="$2" header_file="$3" stamp stored install_file
    [[ -f "$dir/.PKGBUILD.0.stamp" ]] || return 0
    _init_legacy_template_edited "$dir" && return 0
    stamp=$(pkgbuild0_input_stamp "$config_file" "$header_file") || return 1
    stored=$(<"$dir/.PKGBUILD.0.stamp") || return 1
    if [[ "$stored" != "$stamp" ]]; then
        if [[ "${dry_run:-0}" == 1 && "${_AURGEN_OFFLINE_DRY_RUN:-0}" == 1 ]]; then
            [[ "$stored" == "$stamp"$'\noffline' ]] || return 1
        else
            return 1
        fi
    fi

    pkgbuild0_has_configured_install && return 0
    # Generated metadata starts at column one. A package() command can assign
    # an indented install variable of its own.
    grep -q '^install=' "$dir/PKGBUILD.0" || return 0
    install_file=$(pkgbuild_install_file "$dir/PKGBUILD.0") || return 1
    [[ -z "$install_file" || ( "$install_file" != */* && "$install_file" != .* && -f "$dir/$install_file" && ! -L "$dir/$install_file" ) ]]
}

# Copy an invalid hand-written PKGBUILD.0 (<src>) into <dir> under a name template
# regeneration never writes: PKGBUILD.0.handwritten, else the first free numbered one.
# An existing copy is never overwritten; a byte-identical one is reused. Prints the name.
_init_keep_handwritten_pkgbuild0() {
    local src="$1" dir="$2" name="PKGBUILD.0.handwritten" n=0
    while [[ -e "$dir/$name" || -L "$dir/$name" ]]; do
        if [[ -f "$dir/$name" && ! -L "$dir/$name" ]] && cmp -s -- "$src" "$dir/$name"; then
            printf '%s\n' "$name"
            return 0
        fi
        n=$((n + 1))
        name="PKGBUILD.0.handwritten.$n"
    done
    cp -p -- "$src" "$dir/$name" || return 1
    printf '%s\n' "$name"
}

# Name the checks <file> failed, from check_pkgbuild0's warnings in <messages>.
_init_pkgbuild0_failed_checks() {
    local file="$1" messages="$2" line rest field failed=""
    while IFS= read -r line; do
        rest=${line#*"$file"}
        if [[ "$rest" =~ ^\ (missing\ or\ invalid\ ([a-z]+)\ field|([a-z]+)\ field\ is\ empty) ]]; then
            field="${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
            [[ "$rest" == *"is empty"* ]] && field="empty $field"
        elif [[ "$rest" == *"has a syntax error"* ]]; then
            field="bash syntax"
        else
            continue
        fi
        failed+="${failed:+, }$field"
    done <<<"$messages"
    printf '%s\n' "${failed:-see the check-pkgbuild0 warnings above}"
}

# shellcheck disable=SC1091
# --- Directory Setup ---
# aurgen_init [on_output_locked [origin_url]]

aurgen_init() {
    # Pin C locale so [a-z]/[A-Za-z] validation and child AWK/grep helpers keep ASCII semantics.
    local -x LC_ALL=C
    # Namerefs (4.3) and mapfile -d (4.4) appear below, starting with the PKGBUILD import.
    if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
        err "Bash ≥ 4.4 required" >&2
        exit 1
    fi
    if git_root=$(git rev-parse --show-toplevel 2>>"$AURGEN_ERROR_LOG"); then
        PROJECT_ROOT="$git_root"
    else
        echo "[aurgen] ERROR: This script must be run inside a git repository (no .git found)." >&2
        exit 1
    fi
    declare -gr PROJECT_ROOT
    declare -gr AUR_DIR="$PROJECT_ROOT/aur"
    # A newline in a tracked name splits it in every line-based file list (sources,
    # export-ignore, tarballs), so no packaging mode runs on such a repository.
    case "${AURGEN_MODE:-}" in
        local|aur|git|golden|test)
            if [[ "$(git -C "$PROJECT_ROOT" ls-files -z 2>/dev/null | tr -cd '\n' | wc -c)" != 0 ]]; then
                err "[aurgen] A tracked file name contains a newline; aurgen cannot package this repository safely."
                exit 1
            fi
            ;;
    esac
    GOLDEN_DIR="$PROJECT_ROOT/aur/golden"
    TEST_DIR="$PROJECT_ROOT/aur/test"
    if [[ -n "${AURGEN_CONFIG_FILE:-}" ]]; then
        if [[ -d "$AURGEN_CONFIG_FILE" ]]; then
            err "[aurgen] Configuration path is a directory: $AURGEN_CONFIG_FILE"
            exit 1
        fi
        local allow_missing_cfg=0
        if [[ "${AURGEN_MODE:-}" == "config" ]]; then
            case "${AURGEN_CONFIG_ACTION:-}" in
                generate|gen|g|init|edit|e|reset|r|import|i|help|h|--help|-h|"")
                    allow_missing_cfg=1
                    ;;
            esac
        fi
        if (( ! allow_missing_cfg )) && [[ ! -f "$AURGEN_CONFIG_FILE" ]]; then
            err "[aurgen] Configuration file not found: $AURGEN_CONFIG_FILE"
            exit 1
        fi
    fi
    # Dry runs write generated files under aur/dry-run/. Published files stay in aur/.
    # Golden keeps its template and generated hook in aur/dry-run/ too, leaving aur/ intact.
    local out_dir="$AUR_DIR" dry_isolated=0
    local template_out="$AUR_DIR" template_isolated=0
    local -a scratch_dirs=()
    if (( ${dry_run:-0} == 1 )); then
        case "${AURGEN_MODE:-}" in
            local|aur|git)
                out_dir="$AUR_DIR/dry-run"
                dry_isolated=1
                template_out="$out_dir"
                template_isolated=1
                scratch_dirs+=("$out_dir")
                ;;
        esac
    fi
    case "${AURGEN_MODE:-}" in
        clean|test) scratch_dirs+=("$AUR_DIR/dry-run" "$TEST_DIR" "$GOLDEN_DIR") ;;
        golden)
            template_out="$AUR_DIR/dry-run"
            template_isolated=1
            scratch_dirs+=("$template_out" "$GOLDEN_DIR")
            ;;
    esac
    local ignore_file=""
    if _init_needs_aur_dir "$AUR_DIR"; then
        aurgen_validate_output_dirs ${scratch_dirs[@]+"${scratch_dirs[@]}"} || exit 1
        if ! mkdir -p "$AUR_DIR" 2>/dev/null; then
            err "[aurgen] Cannot create $AUR_DIR"
            exit 1
        fi
        ignore_file="$AUR_DIR/.gitignore"
    fi

    # --- Environment and Trap Setup ---
    local lock_output=0 lock_output_ro=0 lock_path="$out_dir/.aurgen.lock"
    case "${AURGEN_MODE:-}" in
        local|aur|git|golden) lock_output=1 ;;
        aur-deploy)
            # Deploy regenerates .SRCINFO. Rollback uses its published name to select the clone.
            if (( ! ${dry_run:-0} )); then
                lock_output=1
            elif (( ${AURGEN_ROLLBACK:-0} )); then
                lock_output=1
                lock_output_ro=1
            fi
            ;;
    esac
    if (( lock_output )); then
        if (( lock_output_ro )); then
            # Honor an existing output lock without creating one for a rollback preview.
            if [[ -e "$lock_path" ]]; then
                exec {_AURGEN_LOCK_FD}<"$lock_path" || exit 1
            else
                lock_output=0
            fi
        else
            mkdir -p -- "$out_dir" || exit 1
            exec {_AURGEN_LOCK_FD}>>"$lock_path" || exit 1
        fi
    fi
    if (( lock_output )); then
        if ! aurgen_lock_output "$_AURGEN_LOCK_FD" "$lock_path"; then
            err "Another process is already updating PKGBUILD. Aborting."
            exit 1
        fi
    fi
    declare -g PKGBUILD0="$AUR_DIR/PKGBUILD.0"
    declare -gr OUT_DIR="$out_dir"
    declare -gr PKGBUILD="$OUT_DIR/PKGBUILD"
    declare -gr SRCINFO="$OUT_DIR/.SRCINFO"
    declare -gr GOLDEN_DIR
    export PKGBUILD0 PKGBUILD SRCINFO GOLDEN_DIR TEST_DIR AUR_DIR OUT_DIR

    # Let the CLI start recovery under the output lock before template generation can replace a hook.
    if (( lock_output )) && [[ -n "${1:-}" ]]; then
        "$1" || exit 1
    fi

    set -E
    set -o errtrace
    trap 'err "[FATAL] ${BASH_SOURCE[0]}:$LINENO: $BASH_COMMAND"' ERR

    # --- Constants ---
    # REPO_NAME keeps the remote's spelling for GitHub URLs. pkgname is
    # package.name when that is set, otherwise the lowercased repo name.
    if git_root=$(git rev-parse --show-toplevel 2>>"$AURGEN_ERROR_LOG"); then
        # The CLI passes its validated origin. Direct callers default to the checkout's origin.
        local repo_url
        repo_url="${2-$(git -C "$PROJECT_ROOT" config --get remote.origin.url || true)}"
        if [[ -n "$repo_url" ]]; then
            if ! aurgen_remote_has_plain_path "$repo_url"; then
                err "[aurgen] Cannot derive package metadata from an origin with a query, fragment or remote helper."
                exit 1
            fi
            repo_url=$(aurgen_display_remote_url "$repo_url")
            REPO_NAME=$(basename -- "${repo_url%.git}")
        else
            REPO_NAME=$(basename "$git_root")
        fi
    else
        echo "[aurgen] ERROR: This script must be run inside a git repository (no .git found)." >&2
        exit 1
    fi
    declare -grx REPO_NAME

    # shellcheck source=../lib/config.sh
    # shellcheck disable=SC1091
    . "$LIB_INSTALL_DIR/config.sh"
    # Import before load_aurgen_config fixes PKGNAME. After that the name is
    # readonly, so a hand-written pkgname would be replaced by the repo name.
    # config mode skips it: its generate and import actions decide what is written.
    # A PKGBUILD beside PKGBUILD.0 or its stamp is aurgen's own output, never imported.
    local config_file
    config_file="$(aurgen_config_file)"
    if ! declare -F _import_recipe_unimported >/dev/null 2>&1; then
        # shellcheck source=../lib/config-import.sh
        # shellcheck disable=SC1091
        . "$LIB_INSTALL_DIR/config-import.sh"
    fi
    # The AUR modes read their settings (aur_repo_dir, and for aur-init,
    # aur-push and aur-pull the clone name) from the config the real run's import writes, so
    # their dry runs stage that import under aur/dry-run/ too and fail when it
    # fails. A rollback preview creates nothing under aur/.
    # AURGEN_IMPORT_PREVIEW_CONFIG names the staged file for load_aur_integration_config.
    AURGEN_IMPORT_PREVIEW_CONFIG=""
    local import_preview=0 import_previewed=0
    if (( ${dry_run:-0} )); then
        case "${AURGEN_MODE:-}" in
            aur-init|aur-push|aur-pull) import_preview=1 ;;
            aur-deploy) (( ${AURGEN_ROLLBACK:-0} )) || import_preview=1 ;;
        esac
    fi
    if (( dry_isolated || import_preview || ${dry_run:-0} == 0 )) &&
        [[ -z "${AURGEN_CONFIG_FILE:-}" && ! -f "$config_file" && -f "$AUR_DIR/PKGBUILD" ]] &&
        _init_mode_imports_recipe &&
        _import_recipe_unimported "$config_file" "$AUR_DIR"; then
        local import_status=0 import_kept=0
        if (( template_isolated || import_preview )); then
            local preview_dir="$AUR_DIR/dry-run"
            (( template_isolated )) && preview_dir="$template_out"
            aurgen_validate_output_dirs "$preview_dir" || exit 1
            mkdir -p -- "$preview_dir" || exit 1
            config_file="$preview_dir/aurgen.install.yaml"
            AURGEN_IMPORT_PREVIEW_CONFIG="$config_file"
            import_previewed=1
            # Only a config aurgen wrote and nobody edited may be replaced.
            if [[ -f "$config_file" ]] && ! _init_is_import_preview "$config_file" &&
                ! _init_is_generated_default "$config_file"; then
                import_kept=1
            else
                _init_import_preview "$AUR_DIR/PKGBUILD" "$config_file" || import_status=$?
            fi
        else
            config_import "$AUR_DIR/PKGBUILD" "$config_file" || import_status=$?
        fi
        if (( import_status )); then
            err "[aurgen] Could not import $AUR_DIR/PKGBUILD; fix the PKGBUILD so it imports, or move it out of $AUR_DIR, or stage it and, when present, $AUR_DIR/.SRCINFO with 'git add -f', commit them to Git and leave both unmodified, before writing aur/aurgen.install.yaml with 'aurgen config generate', which does not adopt the recipe."
            exit "$import_status"
        fi
        if (( import_kept )); then
            log "[aurgen] Using the edited $config_file; $AUR_DIR/PKGBUILD is not imported again. Delete that file to import the recipe afresh."
        else
            log "[aurgen] Imported $AUR_DIR/PKGBUILD into $config_file"
        fi
    fi
    # An unedited import preview this run did not stage is left over from an
    # earlier dry run whose recipe is gone or now marked as aurgen's own
    # output, so the real run would generate the default config. Remove it
    # rather than skip it: the stamp fallbacks probe the same path. A generated
    # default, or a preview the maintainer edited, carries no matching tag and
    # is still adopted below.
    if (( template_isolated && ! import_previewed )) &&
        [[ -z "${AURGEN_CONFIG_FILE:-}" && ! -f "$config_file" ]] &&
        _init_is_import_preview "$template_out/aurgen.install.yaml"; then
        rm -f -- "$template_out/aurgen.install.yaml" || exit 1
        log "[aurgen] Removed the import preview $template_out/aurgen.install.yaml left by an earlier dry run; no hand-written recipe is imported now."
    fi
    if (( template_isolated )) && [[ -z "${AURGEN_CONFIG_FILE:-}" && ! -f "$config_file" && -f "$template_out/aurgen.install.yaml" ]]; then
        config_file="$template_out/aurgen.install.yaml"
        # shellcheck disable=SC2034 # read by load_aur_integration_config
        AURGEN_IMPORT_PREVIEW_CONFIG="$config_file"
    fi
    # A config without package: (from config generate/edit, or a -c file) skips
    # the import above, and a real build would then move a hand-written recipe
    # to the single .prev slot and its scriptlet to the recovery directory.
    # Refuse before anything is generated, unless Git can restore the recipe
    # unchanged (a fresh clone that tracks its generated PKGBUILD).
    if (( ${dry_run:-0} == 0 )); then
        case "${AURGEN_MODE:-}" in
            local|aur|git)
                if _import_recipe_unimported "$config_file" "$AUR_DIR" && ! _import_recipe_in_git "$AUR_DIR"; then
                    err "[aurgen] $AUR_DIR/PKGBUILD is a hand-written recipe that $(basename -- "$config_file") does not import (it has no package: section); this run would overwrite it. Run '$(aurgen_next_cmd) config import' to adopt the recipe, or stage $AUR_DIR/PKGBUILD and, when present, $AUR_DIR/.SRCINFO with 'git add -f', commit them to Git and leave both unmodified to let aurgen replace them."
                    exit 1
                fi
                ;;
        esac
    fi
    # config edit/reset/validate are how an invalid file gets repaired, so that
    # mode must not die on the load that every other mode still requires.
    local config_loaded=0
    if load_aurgen_config "$config_file"; then
        config_loaded=1
    elif [[ "${AURGEN_MODE:-}" == "config" ]]; then
        warn "[aurgen] $(basename "$config_file") is invalid; config mode continues so you can fix it"
    else
        exit 1
    fi
    if [[ -n "$ignore_file" ]]; then
        if (( template_isolated || import_previewed )); then
            # A preview's hook (alternate or imported config) never reaches the
            # project's rules. A preview of the saved config syncs them with it,
            # as a real run would; otherwise only a missing file is seeded.
            local saved_config="$AUR_DIR/aurgen.install.yaml"
            if [[ -f "$saved_config" ]] && { [[ -z "${AURGEN_CONFIG_FILE:-}" ]] ||
                    [[ "$(realpath -m -- "$AURGEN_CONFIG_FILE")" == "$(realpath -m -- "$saved_config")" ]]; }; then
                aurgen_refresh_aur_gitignore || exit 1
            elif [[ ! -e "$ignore_file" && ! -L "$ignore_file" ]]; then
                aurgen_refresh_aur_gitignore || exit 1
            fi
        elif [[ "${AURGEN_MODE:-}" == "config" ]]; then
            # The action may still change the config; mode_config refreshes after saving.
            aurgen_refresh_aur_gitignore "$config_file" ||
                warn "[aurgen] Cannot update $ignore_file; config mode continues"
        else
            _init_update_aur_gitignore "$ignore_file" "${PKG_INSTALL:-}" || exit 1
        fi
    fi
    # Checked before PKGBUILD.0 generation asks for a signing key: a release
    # source uploads its tarball and signature before any build could run.
    if [[ "${build_only:-0}" == 1 && "${AURGEN_MODE:-}" == "aur" && "${PKG_SOURCE:-release}" == "release" ]]; then
        err "[aur] --build-only is not supported with package.source=release: release assets are uploaded before building. Use archive or signed-tag."
        exit 1
    fi
    if [[ -n "${PKG_NAME:-}" ]]; then
        PKGNAME="$PKG_NAME"
    else
        # ${REPO_NAME,,} follows LC_CTYPE; a Turkish locale folds I to a dotless i.
        PKGNAME="$(printf '%s' "$REPO_NAME" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
    fi
    # Both names end up in file paths (tarballs, the AUR clone dir) and URLs; package.name
    # comes from YAML, so refuse anything but makepkg's charset and a leading dot or hyphen.
    if [[ ! "$PKGNAME" =~ ^[a-z0-9@_+][a-z0-9@._+-]*$ ]]; then
        if [[ "${AURGEN_MODE:-}" == "config" ]]; then
            warn "[aurgen] Invalid package name '$PKGNAME'; config mode continues so you can fix it"
        else
            echo "[aurgen] ERROR: Invalid package name '$PKGNAME' (lowercase letters, digits and @._+- only; no leading dot or hyphen)." >&2
            exit 1
        fi
    fi
    if [[ ! "$REPO_NAME" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; then
        echo "[aurgen] ERROR: Invalid repository name '$REPO_NAME'." >&2
        exit 1
    fi
    # shellcheck disable=SC2034 # Read by the mode scripts sourced after init
    declare -gr PKGNAME

    # Skip PKGBUILD.0 and GH_USER logic for the modes that never read them (see
    # _init_mode_generates_pkgbuild0), so those never write aur/ files or .gitattributes (and for
    # non-isolated dry runs whose mode reads aur/ directly).
    if [[ "$config_loaded" -eq 1 ]] && _init_mode_generates_pkgbuild0 && (( dry_isolated || ${dry_run:-0} == 0 )); then
        # Source PKGBUILD.0 checker
        # shellcheck source=../lib/check-pkgbuild0.sh
        . "$LIB_INSTALL_DIR/check-pkgbuild0.sh"
        # shellcheck source=../lib/gen-pkgbuild0.sh
        . "$LIB_INSTALL_DIR/gen-pkgbuild0.sh"

        # Archive rules depend on excluded tracked paths even when the template is current.
        if (( ! template_isolated )); then
            generate_gitattributes_from_filter || exit 1
        fi

        local use_aur_pkgbuild0=0
        local target_dir="$AUR_DIR"
        local stamp_header="$AUR_DIR/PKGBUILD.HEADER"
        if (( template_isolated )); then
            if [[ -f "$PKGBUILD0" ]] && check_pkgbuild0 "$PKGBUILD0" &&
                _init_pkgbuild0_current "$AUR_DIR" "$config_file" "$stamp_header"; then
                use_aur_pkgbuild0=1
            else
                target_dir="$template_out"
                PKGBUILD0="$template_out/PKGBUILD.0"
                [[ -f "$stamp_header" ]] || stamp_header="$template_out/PKGBUILD.HEADER"
            fi
        fi

        if (( ! use_aur_pkgbuild0 )); then
            local bak_label="PKGBUILD.0.bak" label_dir="" check_out kept_name
            [[ "$target_dir" != "$AUR_DIR" ]] && label_dir="$target_dir/" && bak_label="$target_dir/PKGBUILD.0.bak"
            if ! check_out=$(check_pkgbuild0 "$PKGBUILD0" 2>&1); then
                [[ -z "$check_out" ]] || printf '%s\n' "$check_out" >&2
                if _init_legacy_template_edited "$target_dir"; then
                    err "[aurgen] $PKGBUILD0 failed validation and is newer than its old stamp. Fix the template before running again."
                    exit 1
                elif [[ -s "$PKGBUILD0" && ! -f "$target_dir/.PKGBUILD.0.stamp" ]]; then
                    # A hand-written file has no other copy: the next stamp-driven
                    # regeneration would overwrite PKGBUILD.0.bak with a generated one.
                    kept_name=$(_init_keep_handwritten_pkgbuild0 "$PKGBUILD0" "$target_dir") || exit 1
                    warn "[aurgen] The hand-written PKGBUILD.0 (no .PKGBUILD.0.stamp) failed validation ($(_init_pkgbuild0_failed_checks "$PKGBUILD0" "$check_out")) and will be replaced by a generated template. It has been saved as ${label_dir}${kept_name}, which aurgen never overwrites."
                elif [[ -f "$PKGBUILD0" ]]; then
                    cp -fT --remove-destination "$PKGBUILD0" "$target_dir/PKGBUILD.0.bak" || exit 1
                    warn "[aurgen] PKGBUILD.0 is invalid and will be regenerated. The previous file has been backed up as ${bak_label}."
                fi
                _pkgbuild0_write_template "$target_dir" || exit 1
                if ! check_pkgbuild0 "$PKGBUILD0"; then
                    err "[aurgen] ERROR: Failed to generate a valid PKGBUILD.0." >&2
                    exit 1
                else
                    log "[aurgen] Created new PKGBUILD.0 in $PKGBUILD0"
                fi
            elif ! _init_pkgbuild0_current "$target_dir" "$config_file" "$stamp_header"; then
                cp -fT --remove-destination "$PKGBUILD0" "$target_dir/PKGBUILD.0.bak" || exit 1
                warn "[aurgen] aurgen.install.yaml, PKGBUILD.HEADER, VERSION, Makefile, README.md, the configured install file, scanned source files, the tool mapping, the latest tag or the aurgen version changed since PKGBUILD.0 was generated, or its install scriptlet is missing. The previous file has been backed up as ${bak_label}."
                _pkgbuild0_write_template "$target_dir" || exit 1
                if ! check_pkgbuild0 "$PKGBUILD0"; then
                    err "[aurgen] ERROR: Failed to generate a valid PKGBUILD.0." >&2
                    exit 1
                fi
            fi
        fi

        # A fork can keep the upstream homepage in its recipe.
        if [[ -z "${GH_USER:-}" ]]; then
            if aurgen_is_github_remote "$repo_url" && [[ "$repo_url" =~ github\.com[:/]([^/]+)/[^/]+$ ]]; then
                GH_USER="${BASH_REMATCH[1]}"
            else
                err "[aurgen] Cannot determine the GitHub owner from remote.origin.url. Set GH_USER or configure a GitHub origin."
                exit 1
            fi
        fi
        # GH_USER lands in double-quoted source= URLs, so only GitHub's owner characters pass.
        if ! (LC_ALL=C; [[ "$GH_USER" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]]); then
            err "[aurgen] Invalid GitHub owner '$GH_USER' (letters, digits and inner hyphens only). Check GH_USER and remote.origin.url."
            exit 1
        fi
        declare -gr GH_USER
    fi

    # Enable debug tracing if DEBUG_LEVEL is set to a value greater than 1
    if (( ${DEBUG_LEVEL:-0} > 1 )); then
        set -x
    fi

    if GPG_TTY=$(tty 2>/dev/null); then
        export GPG_TTY
    fi

    set -euo pipefail
    set -o noclobber
}
