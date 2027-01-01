#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen doctor mode-specific read-only preflight diagnostics

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

_doctor_pkg_hint() {
    local tool="$1"
    if declare -p PKG_HINT >/dev/null 2>&1 && [[ -v "PKG_HINT[$tool]" ]]; then
        printf '%s\n' "${PKG_HINT[$tool]}"
        return 0
    fi
    case "$tool" in
        getopt) printf 'util-linux\n' ;;
        updpkgsums) printf 'pacman-contrib\n' ;;
        makepkg) printf 'base-devel\n' ;;
        gpg) printf 'gnupg\n' ;;
        gh) printf 'github-cli\n' ;;
        bwrap) printf 'bubblewrap\n' ;;
        *) printf '%s\n' "$tool" ;;
    esac
}

_doctor_source_helpers() {
    if ! declare -F load_aurgen_config >/dev/null 2>&1; then
        # shellcheck source=../config.sh
        # shellcheck disable=SC1091
        . "$LIB_INSTALL_DIR/config.sh"
    fi
    if ! declare -F load_aur_integration_config >/dev/null 2>&1; then
        # shellcheck source=../aur-integration.sh
        # shellcheck disable=SC1091
        . "$LIB_INSTALL_DIR/aur-integration.sh"
    fi
    if ! declare -F pkgbuild0_check_body >/dev/null 2>&1; then
        # shellcheck source=../gen-pkgbuild0.sh
        # shellcheck disable=SC1091
        . "$LIB_INSTALL_DIR/gen-pkgbuild0.sh"
    fi
    if ! declare -F check_pkgbuild0 >/dev/null 2>&1; then
        # shellcheck source=../check-pkgbuild0.sh
        # shellcheck disable=SC1091
        . "$LIB_INSTALL_DIR/check-pkgbuild0.sh"
    fi
    if ! declare -F _import_recipe_unimported >/dev/null 2>&1; then
        # shellcheck source=../config-import.sh
        # shellcheck disable=SC1091
        . "$LIB_INSTALL_DIR/config-import.sh"
    fi
    set +e +u
    set +o pipefail
}

_doctor_check_environment() {
    _doctor_section "Environment & Tools" 1
    if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
        _doctor_emit PASS "Bash" "${BASH_VERSION}"
    else
        _doctor_emit FAIL "Bash" "${BASH_VERSION} (Bash >= 4.4 required)"
    fi

    if command -v getopt >/dev/null 2>&1; then
        local getopt_probe=0
        getopt -T >/dev/null 2>&1 || getopt_probe=$?
        if (( getopt_probe == 4 )); then
            _doctor_emit PASS "GNU getopt" "util-linux getopt available"
        else
            _doctor_emit FAIL "GNU getopt" "non-GNU getopt detected"
            _doctor_hint "Install GNU getopt: sudo pacman -S util-linux"
        fi
    else
        _doctor_emit FAIL "GNU getopt" "missing"
        _doctor_hint "Install: sudo pacman -S util-linux"
    fi

    local tool pkg
    for tool in git makepkg updpkgsums curl jq; do
        if command -v "$tool" >/dev/null 2>&1; then
            _doctor_emit PASS "$tool" "found"
        else
            pkg="$(_doctor_pkg_hint "$tool")"
            _doctor_emit FAIL "$tool" "missing (required for packaging/AUR workflows)"
            _doctor_hint "Install: sudo pacman -S $pkg"
        fi
    done

    if command -v gpg >/dev/null 2>&1; then
        _doctor_emit PASS "gpg" "found"
    else
        _doctor_emit WARN "gpg" "not installed (required for 'aur' mode release signing)"
        _doctor_hint "Install: sudo pacman -S $(_doctor_pkg_hint gpg)"
    fi

    local opt_desc=""
    have_gh=0
    for tool in gh shellcheck namcap bwrap; do
        case "$tool" in
            gh) opt_desc="optional (release uploads & GitHub description lookup)" ;;
            shellcheck) opt_desc="optional (static analysis in 'aurgen lint')" ;;
            namcap) opt_desc="optional (PKGBUILD/package lint in 'aurgen test'/'local')" ;;
            bwrap) opt_desc="optional (PKGBUILD import and sandboxed 'make install' dependency scan)" ;;
        esac
        if command -v "$tool" >/dev/null 2>&1; then
            [[ "$tool" == "gh" ]] && have_gh=1
            _doctor_emit PASS "$tool" "found"
        else
            _doctor_emit INFO "$tool" "not installed — $opt_desc (sudo pacman -S $(_doctor_pkg_hint "$tool"))"
        fi
    done

    if [[ "${AURGEN_DOCTOR_ONLINE:-0}" == "1" ]]; then
        if (( ! have_gh )); then
            _doctor_emit INFO "GitHub auth" "skipped: gh not installed"
        elif gh auth status --hostname github.com >/dev/null 2>&1; then
            _doctor_emit PASS "GitHub auth" "logged in to github.com"
        else
            _doctor_emit WARN "GitHub auth" "gh is not logged in to github.com"
            _doctor_hint "run: gh auth login --hostname github.com"
        fi
    fi
}

_doctor_check_git() {
    _doctor_section "Git & Remote"
    local display_url="" repo_path git_name="" git_email=""
    if command -v git >/dev/null 2>&1; then
        git_root=$(git rev-parse --show-toplevel 2>/dev/null || true)
    fi

    if [[ -z "$git_root" ]]; then
        _doctor_emit FAIL "Git repository" "not inside a git repository"
        _doctor_hint "Run: git init && git remote add origin https://github.com/<user>/<repo>.git"
    else
        _doctor_emit PASS "Git repository" "$git_root"
        PROJECT_ROOT="$git_root"
        AUR_DIR="$PROJECT_ROOT/aur"

        repo_url=$(git -C "$PROJECT_ROOT" config --get remote.origin.url 2>/dev/null || true)
        if [[ -z "$repo_url" ]]; then
            _doctor_emit FAIL "GitHub origin" "no remote 'origin' configured"
            _doctor_hint "Run: git remote add origin https://github.com/<user>/<repo>.git"
        else
            display_url=$(aurgen_display_remote_url "$repo_url")
            if aurgen_is_github_remote "$repo_url"; then
                local origin_owner="" effective_owner=""
                if [[ "$display_url" =~ github\.com[:/]([^/]+)/[^/]+$ ]]; then
                    origin_owner="${BASH_REMATCH[1]}"
                fi
                effective_owner="${GH_USER:-$origin_owner}"
                if ! aurgen_valid_github_owner "$effective_owner"; then
                    _doctor_emit FAIL "GitHub origin" "invalid GitHub owner '$effective_owner' (letters, digits and inner hyphens only)"
                    _doctor_hint "Check GH_USER and remote.origin.url"
                else
                    _doctor_emit PASS "GitHub origin" "$display_url"
                fi
            elif aurgen_is_github_remote "$display_url"; then
                _doctor_emit FAIL "GitHub origin" "use a plain GitHub origin URL such as $display_url"
            else
                _doctor_emit FAIL "GitHub origin" "non-GitHub URL: ${display_url:-<redacted>}"
                _doctor_hint "Set origin to github.com (https://github.com/<user>/<repo>.git or git@github.com:<user>/<repo>.git)"
            fi
        fi
        repo_path="${display_url%.git}"
        REPO_NAME=$(basename -- "${repo_path:-$PROJECT_ROOT}")

        git_name=$(git -C "$PROJECT_ROOT" config --get user.name 2>/dev/null || true)
        git_email=$(git -C "$PROJECT_ROOT" config --get user.email 2>/dev/null || true)
        if [[ -n "$git_name" && -n "$git_email" ]]; then
            _doctor_emit PASS "Git identity" "$git_name <$git_email>"
        else
            _doctor_emit WARN "Git identity" "missing user.name or user.email (PKGBUILD.HEADER falls back to Unknown User)"
            _doctor_hint "Run: git config user.name \"Your Name\" && git config user.email \"you@example.com\""
        fi
    fi
}

_doctor_check_config() {
    if [[ -z "$git_root" ]]; then
        return 0
    fi
    _doctor_section "Configuration & Packaging"
    _doctor_source_helpers
    MAXDEPTH="${MAXDEPTH:-5}"

    local config_file="" cfg_err=""
    config_ok=0
    config_file="$(aurgen_config_file)"
    if [[ -n "${AURGEN_CONFIG_FILE:-}" && ! -f "$config_file" ]]; then
        load_aurgen_config "$config_file" >/dev/null 2>&1 || true
        _doctor_emit FAIL "Configuration" "file not found: $config_file"
        _doctor_hint "Create the config file or pass an existing file to -c/--config"
    elif [[ -z "${AURGEN_CONFIG_FILE:-}" && ! -f "$config_file" ]] && _import_recipe_unimported "$config_file" "$AUR_DIR"; then
        load_aurgen_config "$config_file" >/dev/null 2>&1 || true
        _doctor_emit WARN "Configuration" "unimported aur/PKGBUILD found without aur/aurgen.install.yaml"
        _doctor_hint "Run 'aurgen config import' before 'aurgen config generate' or build modes"
    elif [[ -z "${AURGEN_CONFIG_FILE:-}" && ! -f "$config_file" && -f "$AUR_DIR/PKGBUILD" ]]; then
        # PKGBUILD.0 or its stamp marks aur/PKGBUILD as aurgen's own output
        # (for example generated with another -c config): nothing to import.
        load_aurgen_config "$config_file" >/dev/null 2>&1 || true
        _doctor_emit INFO "Configuration" "generated default (no $config_file; aur/PKGBUILD is aurgen's output, built-in defaults apply)"
        _doctor_hint "Pass the config it was generated with via -c/--config to check that one instead"
    elif [[ ! -f "$config_file" ]]; then
        load_aurgen_config "$config_file" >/dev/null 2>&1 || true
        _doctor_emit WARN "Configuration" "missing ($config_file); built-in defaults apply"
        _doctor_hint "Run 'aurgen config init' for a project-tailored aur/aurgen.install.yaml (or 'aurgen config generate' for the full template)"
    else
        if load_aurgen_config "$config_file" >/dev/null 2>&1 &&
           validate_config >/dev/null 2>&1 &&
           load_aur_integration_config >/dev/null 2>&1; then
            config_ok=1
            _doctor_emit PASS "Configuration" "valid ($config_file)"
        else
            cfg_err=$( { load_aurgen_config "$config_file" && validate_config && load_aur_integration_config; } 2>&1 || true )
            # The first non-debug line: with DEBUG_LEVEL > 0 the loader prints [DEBUG] lines
            # first, and parser messages ("[config] ...") carry no [ERROR] prefix.
            local cfg_first="${cfg_err%%$'\n'*}"
            cfg_err="$(grep -m1 -v -F '[DEBUG]' <<< "$cfg_err" || true)"
            [[ -n "$cfg_err" ]] || cfg_err="$cfg_first"
            _doctor_emit FAIL "Configuration" "invalid ($config_file)"
            [[ -n "$cfg_err" ]] && _doctor_hint "$cfg_err"
            _doctor_hint "Run '$(aurgen_next_cmd) config validate' for details"
        fi
    fi

    pkgname_val=""
    if [[ -n "${PKG_NAME:-}" ]]; then
        pkgname_val="$PKG_NAME"
    else
        pkgname_val="$(printf '%s' "$REPO_NAME" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
    fi
    # shellcheck disable=SC2034 # Used by sourced metadata/config helpers
    PKGNAME="$pkgname_val"
    if _aur_validate_package_name "$pkgname_val" 2>/dev/null; then
        _doctor_emit PASS "Package name" "$pkgname_val"
    else
        _doctor_emit FAIL "Package name" "invalid '$pkgname_val' (expected [a-z0-9@._+-], no leading dot or hyphen)"
        _doctor_hint "Set a valid package.name in $config_file"
    fi

    if [[ ! "$REPO_NAME" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; then
        _doctor_emit FAIL "Repository name" "invalid '$REPO_NAME'"
    fi

    if [[ -n "${PKG_INSTALL:-}" ]]; then
        local install_out=""
        if [[ "$PKG_INSTALL" == */* || "$PKG_INSTALL" == .* ]]; then
            _doctor_emit FAIL "Install scriptlet" "package.install must be a filename in aur/: $PKG_INSTALL"
        elif [[ ! -e "$AUR_DIR/$PKG_INSTALL" && ! -L "$AUR_DIR/$PKG_INSTALL" ]]; then
            local -a _doc_scan_lines=()
            local _doc_template="${PKGBUILD0:-$AUR_DIR/PKGBUILD.0}"
            mapfile -t _doc_scan_lines < <(detect_runtime_deps --units 2>/dev/null || true)
            # A run keeps a valid PKGBUILD.0 without a stamp, so it generates no scriptlet either.
            if [[ -f "$_doc_template" && ! -f "${_doc_template%/*}/.PKGBUILD.0.stamp" ]] &&
                check_pkgbuild0 "$_doc_template" >/dev/null 2>&1; then
                _doctor_emit FAIL "Install scriptlet" "file not found: $AUR_DIR/$PKG_INSTALL"
            elif (( ${#_doc_scan_lines[@]} > 1 || ${PKG_INSTALL_MESSAGES:-0} )); then
                _doctor_emit PASS "Install scriptlet" "$AUR_DIR/$PKG_INSTALL is missing; aurgen generates $PKGNAME.install"
            else
                _doctor_emit FAIL "Install scriptlet" "file not found: $AUR_DIR/$PKG_INSTALL"
            fi
        # aur-deploy refuses a scriptlet that resolves outside the project (a symlink
        # out of aur/), so check with its own resolver and report its refusal.
        elif ! install_out="$(
            # shellcheck disable=SC2034 # Filled through the resolver's nameref
            project="" resolved=""
            IFS= read -r -d '' project < <(realpath -ez -- "$PROJECT_ROOT") || exit 1
            RED='' RESET='' _aur_resolve_install_source "$AUR_DIR/$PKG_INSTALL" "$project" resolved 2>&1 >/dev/null
        )"; then
            install_out="${install_out%%$'\n'*}"
            install_out="${install_out#"[ERROR] "}"
            install_out="${install_out#"[aur-integration] "}"
            _doctor_emit FAIL "Install scriptlet" "${install_out:-cannot resolve $AUR_DIR/$PKG_INSTALL}"
        else
            _doctor_emit PASS "Install scriptlet" "$AUR_DIR/$PKG_INSTALL"
        fi
    fi

    if [[ -n "${AURGEN_CONFIG_FILE:-}" && ! -f "$config_file" ]]; then
        _doctor_emit INFO "Copy directories" "skipped (configuration file not found)"
    elif [[ -f "$config_file" ]] && (( ! config_ok )); then
        _doctor_emit INFO "Copy directories" "skipped (invalid configuration)"
    else
        local -a active_dirs=() absent_dirs=()
        local copy_out="" rule src_dir="" copy_rc=0
        copy_out="$(get_copy_directories 2>/dev/null)" || copy_rc=$?
        if (( copy_rc != 0 )); then
            _doctor_emit INFO "Copy directories" "skipped (invalid configuration)"
        elif [[ -z "$copy_out" ]]; then
            _doctor_emit INFO "Copy directories" "none configured"
        else
            while IFS= read -r rule; do
                IFS=':' read -r src_dir _ <<< "$rule"
                [[ -n "$src_dir" ]] || continue
                if [[ -d "$PROJECT_ROOT/$src_dir" ]]; then
                    active_dirs+=("$src_dir")
                else
                    absent_dirs+=("$src_dir")
                fi
            done <<< "$copy_out"
            _doctor_emit INFO "Copy directories" "present: ${active_dirs[*]:-none}; absent: ${absent_dirs[*]:-none}"
        fi
    fi

    local ver_src="" pkgver=""
    IFS=$'\t' read -r ver_src pkgver < <(detect_project_version "$PROJECT_ROOT")
    case "$ver_src" in
        tag|version-file)
            # The tag wins over VERSION, so a bump whose tag was never created packages the old version.
            local file_ver=""
            # gen_pkgbuild0 refuses any other pkgver character, so report it before a build does.
            if [[ ! "$pkgver" =~ ^[A-Za-z0-9._+]+$ ]]; then
                _doctor_emit FAIL "Version" "$pkgver ($ver_src) is not a valid pkgver (letters, digits, '.', '_' and '+' only)"
                _doctor_hint "Use a version such as 1.0.1rc1: makepkg's pkgver allows no '-', '/' or spaces"
                pkgver=""
            fi
            if [[ "$ver_src" == tag && -f "$PROJECT_ROOT/VERSION" ]]; then
                file_ver="$(tr -d '[:space:]' < "$PROJECT_ROOT/VERSION")"
            fi
            if [[ -z "$pkgver" ]]; then
                :
            elif [[ -n "$file_ver" && "$file_ver" != "$pkgver" ]] && command -v vercmp >/dev/null 2>&1 &&
                [[ "$file_ver" =~ ^[0-9][A-Za-z0-9._+-]*-[A-Za-z0-9._+]+$ ]] &&
                aurgen_pkgver_newer "${file_ver//-/}" "$pkgver"; then
                _doctor_emit WARN "Version" "$pkgver (tag); VERSION says $file_ver, which contains '-' (invalid in makepkg pkgver, so hyphenated tags are skipped)"
                _doctor_hint "Set VERSION to ${file_ver//-/} and tag v${file_ver//-/}: git tag -a v${file_ver//-/} -m 'v${file_ver//-/}'"
            elif [[ -n "$file_ver" && "$file_ver" != "$pkgver" ]] && command -v vercmp >/dev/null 2>&1 &&
                aurgen_pkgver_newer "$file_ver" "$pkgver"; then
                _doctor_emit WARN "Version" "$pkgver (tag); VERSION says $file_ver"
                _doctor_hint "Tag the new version: git tag -a v$file_ver -m 'v$file_ver'"
            else
                _doctor_emit PASS "Version" "$pkgver ($ver_src)"
            fi
            ;;
        empty-version-file)
            _doctor_emit WARN "Version" "VERSION file is empty (fallback: $pkgver)"
            _doctor_hint "Write a version into VERSION or create a git tag (git tag -a v0.1.0 -m 'v0.1.0')"
            ;;
        *)
            _doctor_emit WARN "Version" "no git tag or VERSION file (fallback: $pkgver)"
            _doctor_hint "Create a VERSION file or annotated tag: git tag -a v0.1.0 -m 'v0.1.0'"
            ;;
    esac

    if [[ -n "${PKG_DESCRIPTION:-}" ]]; then
        _doctor_emit PASS "Description" "configured (package.description)"
    else
        local desc_src=""
        {
            IFS= read -r desc_src || true
            IFS= read -r _ || true
        } < <(detect_project_description "$PROJECT_ROOT" "$pkgname_val" 0)
        if [[ "$desc_src" == "fallback" || -z "$desc_src" ]]; then
            _doctor_emit WARN "Description" "no manifest or README summary found (fallback: $pkgname_val)"
            _doctor_hint "Add a README.md summary or set package.description"
        else
            _doctor_emit PASS "Description" "detected from $desc_src"
        fi
    fi

    # shellcheck disable=SC2154 # PKG_LICENSE may be populated by load_aurgen_config
    if (( ${#PKG_LICENSE[@]} )); then
        _doctor_emit PASS "License" "${PKG_LICENSE[*]} (configured)"
    else
        local lic_found=0 lic_id="" lic_file=""
        IFS=$'\t' read -r lic_found lic_id lic_file < <(detect_project_license "$PROJECT_ROOT")
        if (( lic_found )); then
            _doctor_emit PASS "License" "$lic_id ($lic_file)"
        else
            _doctor_emit WARN "License" "no LICENSE file found (fallback: LicenseRef-custom)"
            _doctor_hint "Add a LICENSE file in repository root"
        fi
    fi

    # aur refuses a check() whose make target the release's Makefile lacks; say so up front.
    local pkgbuild0_file="${PKGBUILD0:-$AUR_DIR/PKGBUILD.0}" target_out="" target_rc=0
    local buildsys=""
    buildsys="$(detect_buildsys "$PROJECT_ROOT")"
    if [[ -n "$pkgver" ]] && declare -F aur_check_make_targets >/dev/null 2>&1; then
        local -a check_args=()
        local check_dir="$REPO_NAME"
        if [[ ! -f "$pkgbuild0_file" || -f "${pkgbuild0_file%/*}/.PKGBUILD.0.stamp" ]]; then
            # A signed-tag build runs in the checkout, which is not named after the repository.
            [[ "${PKG_SOURCE:-}" != signed-tag ]] || check_dir=$(pkg_vcs_clone_name "$PKGNAME") || check_dir="$PKGNAME"
            check_args=("" "" "$(pkgbuild0_check_body "$buildsys" "${PKG_SOURCE:-release}" "$check_dir")")
        fi
        target_out="$(PKGVER="$pkgver" PKGBUILD0="$pkgbuild0_file" color_enabled=0 aur_check_make_targets "${check_args[@]}" 2>&1)" || target_rc=$?
        target_out="${target_out##*check() runs }"
        if (( target_rc != 0 )); then
            _doctor_emit FAIL "Check target" "check() runs ${target_out%%. Tag a release*}"
            _doctor_hint "Add the target to the Makefile and tag a release that contains it, or change package.check"
        elif [[ "$target_out" == *"may come from an included file"* ]]; then
            _doctor_emit WARN "Check target" "check() runs ${target_out%%. Tag a release*} (it may come from an included file)"
        fi
    fi

    if [[ -n "$buildsys" ]]; then
        _doctor_emit PASS "Build system" "$buildsys"
    else
        # The same rule gen_pkgbuild0 applies, so doctor never promises a no-build package
        # the generator then fills with placeholder build steps.
        if [[ "$(nobuild_kind "$PROJECT_ROOT" "$AUR_DIR")" == none ]]; then
            _doctor_emit PASS "Build system" "none (no-build project)"
        elif project_compiles "$PROJECT_ROOT"; then
            # The facts pkgbuild0_refuse_placeholder decides from, read before a template exists.
            # A run keeps a stamp-less PKGBUILD.0 only when it passes check_pkgbuild0.
            local unknown_build="unknown (compiled sources found, but no build system detected)"
            if has_autotools_input "$PROJECT_ROOT"; then
                unknown_build="unknown (package.build or package.post_package replaces all generated Autotools steps)"
            fi
            if [[ -f "$pkgbuild0_file" && ! -f "${pkgbuild0_file%/*}/.PKGBUILD.0.stamp" ]] &&
                check_pkgbuild0 "$pkgbuild0_file" >/dev/null 2>&1; then
                _doctor_emit WARN "Build system" "$unknown_build; the hand-written PKGBUILD.0 is used as it is"
            elif (( ${#PKG_POST_PACKAGE[@]} )); then
                _doctor_emit WARN "Build system" "$unknown_build; package.post_package is the install step"
            else
                _doctor_emit FAIL "Build system" "$unknown_build; a real aur or git run refuses the placeholder package()"
                _doctor_hint "Set package.build and package.post_package in aurgen.install.yaml; otherwise placeholder build() and package() steps apply"
                _doctor_hint "When the copy rules already install everything, confirm it with post_package: [\":\"]"
            fi
        else
            _doctor_emit WARN "Build system" "unknown (no manifest or payload files found)"
            _doctor_hint "Add source/script files or build manifest; otherwise placeholder build() steps apply"
        fi
    fi
}

# Print the first official repository (core, extra, multilib) whose sync database has a
# package named exactly <name>; return 1 when none does, pacman is missing, or a database
# cannot be read. Third-party repositories are not consulted.
# Usage: _doctor_official_repo_of <name>
_doctor_official_repo_of() {
    local name="$1" repo="" list=""
    command -v pacman >/dev/null 2>&1 || return 1
    for repo in core extra multilib; do
        list="$(LC_ALL=C pacman -Sl "$repo" 2>/dev/null)" || continue
        # Compare the second column as a string (the "" forces it), never as a number or regex.
        if awk -v n="$name" '$2 "" == n "" { found = 1; exit } END { exit !found }' <<< "$list"; then
            printf '%s\n' "$repo"
            return 0
        fi
    done
    return 1
}

# Online only: is the AUR package name free, ours, orphaned, or another account's?
# Never FAIL, so the exit code does not depend on the network.
# Usage: _doctor_check_aur_package <name>  (reads AUR_SSH_PROBE)
_doctor_check_aur_package() {
    local name="$1" maintainer="" rpc_rc=0 repos="" repo="" listed=0
    if ! _aur_validate_package_name "$name" 2>/dev/null; then
        _doctor_emit INFO "AUR package" "skipped (invalid package name)"
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        _doctor_emit INFO "AUR package" "skipped (curl or jq not installed)"
        return 0
    fi
    maintainer="$(aur_rpc_maintainer "$name")" || rpc_rc=$?
    if (( rpc_rc == 2 )); then
        # The AUR refuses a name an official repository already provides; the local sync
        # database answers that without network or root.
        if repo="$(_doctor_official_repo_of "$name")"; then
            _doctor_emit WARN "AUR package" "$name is not on the AUR, but [$repo] already has a package with that name; the AUR refuses such a push"
            _doctor_hint "Set another package.name in the aurgen config"
            return 0
        fi
        _doctor_emit INFO "AUR package" "$name not published yet; the first push creates it"
        return 0
    elif (( rpc_rc != 0 )); then
        _doctor_emit INFO "AUR package" "skipped (AUR RPC unavailable)"
        return 0
    fi
    if [[ -z "$maintainer" ]]; then
        _doctor_emit WARN "AUR package" "$name is orphaned"
        _doctor_hint "Adopt it before pushing: ssh aur@aur.archlinux.org adopt $name"
        return 0
    fi
    if [[ "${AUR_SSH_PROBE:-}" != ok ]]; then
        _doctor_emit INFO "AUR package" "skipped (AUR SSH auth ${AUR_SSH_PROBE:-not run}); $name is maintained by $maintainer"
        return 0
    fi
    if ! repos="$(aur_list_repos)"; then
        _doctor_emit INFO "AUR package" "skipped (ssh list-repos failed); $name is maintained by $maintainer"
        return 0
    fi
    while IFS= read -r repo; do
        if [[ "$repo" == "$name" ]]; then
            listed=1
            break
        fi
    done <<< "$repos"
    if (( listed )); then
        _doctor_emit PASS "AUR package" "$name is maintained by your account"
    else
        _doctor_emit WARN "AUR package" "$name is maintained by $maintainer; a push is refused unless you are a co-maintainer"
        _doctor_hint "Ask $maintainer to add your account as a co-maintainer, or choose another package name"
    fi
}

# A run killed before its EXIT recovery (or whose restore failed) leaves its backups in
# aur/.aurgen-recovery.*, and an interrupted aur-init reinitialize leaves the old clone in
# <aur_repo_dir>/.aur-init-backup.*; clean skips both, so report them here.
# Usage: _doctor_check_leftover_backups <aur_repo_dir>
_doctor_check_leftover_backups() {
    local aur_repo_root="$1" backup_dir="" entry="" lock_fd="" run_active=0
    local -a parts=() names=()
    # A live local/aur/git run holds aur/.aurgen.lock; its recovery directory is in use.
    # Open the lock read-only so doctor never creates it.
    if [[ -f "$AUR_DIR/.aurgen.lock" ]] && command -v flock >/dev/null 2>&1 &&
        { exec {lock_fd}<"$AUR_DIR/.aurgen.lock"; } 2>/dev/null; then
        flock -n "$lock_fd" || run_active=1
        exec {lock_fd}<&-
    fi
    for backup_dir in "$AUR_DIR"/.aurgen-recovery.*; do
        [[ -d "$backup_dir" && ! -L "$backup_dir" ]] || continue
        parts=()
        [[ ! -f "$backup_dir/PKGBUILD" ]] || parts+=("PKGBUILD")
        [[ ! -f "$backup_dir/.SRCINFO" ]] || parts+=(".SRCINFO")
        names=()
        for entry in "$backup_dir/prev/"*.prev "$backup_dir/prev/".*.prev; do
            [[ -f "$entry" ]] && names+=("${entry##*/}")
        done
        (( ! ${#names[@]} )) || parts+=("prev/ (${names[*]})")
        names=()
        for entry in "$backup_dir/assets/"* "$backup_dir/assets/".[!.]*; do
            [[ -f "$entry" || -L "$entry" ]] && names+=("${entry##*/}")
        done
        (( ! ${#names[@]} )) || parts+=("assets/ (${names[*]})")
        local holds="nothing"
        if (( ${#parts[@]} )); then
            printf -v holds '%s, ' "${parts[@]}"
            holds="${holds%, }"
        fi
        if (( run_active )); then
            _doctor_emit INFO "Leftover backups" "$backup_dir is in use by a running aurgen run (holds $holds)"
        else
            _doctor_emit WARN "Leftover backups" "$backup_dir holds $holds from an interrupted run"
            _doctor_hint "Compare these files with aur/ and restore any you still need (such as a signed release tarball), then remove $backup_dir"
        fi
    done
    for backup_dir in "$aur_repo_root"/.aur-init-backup.*; do
        [[ -d "$backup_dir" && ! -L "$backup_dir" ]] || continue
        names=()
        for entry in "$backup_dir/"* "$backup_dir/".[!.]*; do
            [[ -e "$entry" || -L "$entry" ]] && names+=("${entry##*/}")
        done
        if (( ${#names[@]} )); then
            _doctor_emit WARN "Leftover backups" "$backup_dir holds the old AUR clone ${names[*]} from an interrupted aur-init"
        else
            _doctor_emit WARN "Leftover backups" "$backup_dir is empty, left by an interrupted aur-init"
        fi
        _doctor_hint "Compare it with the clone in $aur_repo_root and keep any unpushed commits you still need, then remove $backup_dir"
    done
}

_doctor_check_signing() {
    if [[ -z "$git_root" ]]; then
        return 0
    fi
    _doctor_section "Signing & AUR Integration"
    if (( ! config_ok )); then
        load_aur_integration_config >/dev/null 2>&1 || true
    fi
    local source_kind="${PKG_SOURCE:-release}"
    # archive and signed-tag build from the version tag; release creates its own.
    if [[ "$source_kind" == archive || "$source_kind" == signed-tag ]]; then
        local tag_pkgver="" release_tag="" tag_oid="" verify_rc=0
        IFS=$'\t' read -r _ tag_pkgver < <(detect_project_version "$PROJECT_ROOT")
        if tag_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/v${tag_pkgver}" 2>/dev/null); then
            release_tag="v${tag_pkgver}"
        elif tag_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/${tag_pkgver}" 2>/dev/null); then
            release_tag="${tag_pkgver}"
        fi
        if [[ -n "$release_tag" && "$source_kind" == signed-tag ]]; then
            aur_verify_tag_object --offline "$tag_oid" >/dev/null || verify_rc=$?
        fi
        if [[ -z "$release_tag" ]]; then
            _doctor_emit WARN "Release tag" "no local tag v${tag_pkgver} (package.source=$source_kind builds from it)"
            if [[ "$source_kind" == signed-tag ]]; then
                _doctor_hint "Create a signed tag: git tag -s v${tag_pkgver} -m 'v${tag_pkgver}'"
            else
                _doctor_hint "Create a tag: git tag -a v${tag_pkgver} -m 'v${tag_pkgver}'"
            fi
        elif (( verify_rc == 2 )); then
            _doctor_emit FAIL "Release tag" "$release_tag is not signed (package.source=signed-tag needs a signed tag)"
            _doctor_hint "Replace it with a signed tag: git tag -d $release_tag && git tag -s $release_tag -m '$release_tag'"
        elif (( verify_rc != 0 )); then
            _doctor_emit FAIL "Release tag" "$release_tag signature verification failed"
            _doctor_hint "Run git verify-tag refs/tags/$release_tag with the signer's public key in your local keyring"
        else
            _doctor_emit PASS "Release tag" "$release_tag"
            # archive and signed-tag download the tag from GitHub, so it must be pushed, to
            # GH_USER's repository when it overrides the origin owner (as aur checks it).
            # A hand-written PKGBUILD.0 (no stamp) whose source does not name that repository
            # is never regenerated, so aur keeps origin for it and so does this check.
            if [[ "${AURGEN_DOCTOR_ONLINE:-0}" == "1" ]]; then
                local remote_rc=0 tag_remote=origin tag_remote_name=origin override_url="" names_rc=0
                local tag_pkgbuild0="${PKGBUILD0:-$AUR_DIR/PKGBUILD.0}"
                override_url=$(aurgen_owner_override_url 2>/dev/null) || override_url=""
                if [[ -n "$override_url" && ! -f "$(dirname -- "$tag_pkgbuild0")/.PKGBUILD.0.stamp" ]]; then
                    PKGVER="$tag_pkgver" _aur_recipe_names_repo "$tag_pkgbuild0" "$override_url" || names_rc=$?
                    (( names_rc != 1 )) || override_url=""
                fi
                if [[ -n "$override_url" ]]; then
                    tag_remote="$override_url.git"
                    tag_remote_name="$override_url"
                fi
                timeout 15 git -C "$PROJECT_ROOT" ls-remote --exit-code --tags "$tag_remote" "refs/tags/$release_tag" >/dev/null 2>&1 || remote_rc=$?
                case "$remote_rc" in
                    0) _doctor_emit PASS "Remote tag" "$release_tag is on $tag_remote_name" ;;
                    2)
                        _doctor_emit WARN "Remote tag" "$release_tag is not on $tag_remote_name"
                        _doctor_hint "Push it: git push $tag_remote $release_tag"
                        ;;
                    *) _doctor_emit WARN "Remote tag" "could not check $tag_remote_name for $release_tag" ;;
                esac
            fi
        fi
    fi
    if ! aurgen_source_needs_release_key "$source_kind"; then
        if [[ "$source_kind" == "archive" || "$source_kind" == "signed-tag" ]]; then
            _doctor_emit PASS "GPG signing" "not required (package.source=$source_kind)"
        else
            _doctor_emit INFO "GPG signing" "skipped (invalid package.source: $source_kind)"
        fi
    else
        local sig_status="" sig_val=""
        aurgen_resolve_signing_key --release --check-keyring --no-dry-run sig_status sig_val || true
        case "$sig_status" in
            placeholder-err)
                _doctor_emit FAIL "GPG signing" "GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN cannot sign a release"
                _doctor_hint "Unset GPG_KEY_ID, set a real signing key, or use --dry-run"
                ;;
            no-gpg)
                if [[ -n "$sig_val" ]]; then
                    _doctor_emit FAIL "GPG signing" "signing key requested, but 'gpg' is missing"
                    _doctor_hint "Install: sudo pacman -S $(_doctor_pkg_hint gpg)"
                else
                    _doctor_emit INFO "GPG signing" "skipped (gpg unavailable; required for 'aur' release mode)"
                fi
                ;;
            matched-env)
                _doctor_emit PASS "GPG signing" "GPG_KEY_ID matched usable secret key"
                ;;
            unmatched-env)
                _doctor_emit FAIL "GPG signing" "GPG_KEY_ID '${sig_val}' does not match exactly one usable GPG signing key"
                ;;
            matched-config)
                _doctor_emit PASS "GPG signing" "package.gpg_key matched ($sig_val)"
                ;;
            unmatched-config)
                _doctor_emit FAIL "GPG signing" "package.gpg_key '${sig_val}' does not match exactly one usable GPG signing key"
                ;;
            no-keys)
                _doctor_emit WARN "GPG signing" "no usable GPG signing key found (required for 'aur' mode release signing)"
                _doctor_hint "Run 'gpg --full-generate-key' or set package.source: archive"
                ;;
            single-key)
                _doctor_emit PASS "GPG signing" "1 usable key ($sig_val)"
                ;;
            multiple-keys)
                _doctor_emit PASS "GPG signing" "$sig_val usable keys available"
                _doctor_hint "Set package.gpg_key or GPG_KEY_ID for non-interactive 'aur' signing"
                ;;
        esac
    fi

    if [[ -n "${AUR_SSH_KEY:-}" ]]; then
        local resolved_ssh="" expected_ssh=""
        if aur_resolve_ssh_key --quiet resolved_ssh expected_ssh; then
            _doctor_emit PASS "AUR SSH key" "$resolved_ssh"
        else
            _doctor_emit WARN "AUR SSH key" "configured file not found: $expected_ssh (will fall back to ~/.ssh/config)"
            # Quote the path so a key name with spaces can be pasted as is.
            local quoted_ssh=""
            printf -v quoted_ssh '%q' "$expected_ssh"
            _doctor_hint "Create it with: ssh-keygen -t ed25519 -f $quoted_ssh, then add $quoted_ssh.pub at https://aur.archlinux.org/account (or remove aur_integration.ssh_key)"
        fi
    fi

    # aur-deploy refuses an extra file it cannot resolve, after 'aurgen aur' has already
    # published the release; check with deploy's own resolver so the two cannot disagree.
    # An invalid config is reported once, under Configuration. The resolver stops at the
    # first failure, so each name is resolved on its own to list every file deploy refuses.
    # package.local_sources are staged by the same resolver, and gen_pkgbuild0 refuses the same files.
    local local_source_count=${#PKG_LOCAL_SOURCES[@]}
    if (( config_ok )) && (( ${#AUR_EXTRA_FILES[@]} + local_source_count )); then
        local extra_out="" extra_line=""
        local -A extra_seen=()
        if extra_out="$(
            declare -a extra_names=() extra_all=() extra_each=()
            # shellcheck disable=SC2034 # Filled through the resolver's nameref
            declare -A extra_sources=()
            extra_failed=0
            for extra_name in "${AUR_EXTRA_FILES[@]+"${AUR_EXTRA_FILES[@]}"}"; do
                extra_each+=("extra:$extra_name")
            done
            for extra_name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
                extra_each+=("local:$extra_name")
            done
            for extra_name in "${extra_each[@]}"; do
                AUR_EXTRA_FILES=()
                PKG_LOCAL_SOURCES=()
                if [[ "$extra_name" == extra:* ]]; then
                    AUR_EXTRA_FILES=("${extra_name#extra:}")
                else
                    PKG_LOCAL_SOURCES=("${extra_name#local:}")
                fi
                if RED='' RESET='' _aur_extra_sources extra_names extra_sources 2>&1 >/dev/null; then
                    extra_all+=("${extra_names[@]}")
                else
                    extra_failed=1
                fi
            done
            (( ! extra_failed )) || exit 1
            printf '%s' "${extra_all[*]}"
        )"; then
            _doctor_emit PASS "AUR extra files" "$extra_out"
        else
            while IFS= read -r extra_line; do
                [[ -n "$extra_line" ]] || continue
                extra_line="${extra_line#"[ERROR] "}"
                extra_line="${extra_line#"[aur-integration] "}"
                # A failure shared by every name (no aur/ directory) is reported once.
                [[ -z "${extra_seen[$extra_line]:-}" ]] || continue
                extra_seen[$extra_line]=1
                _doctor_emit FAIL "AUR extra files" "$extra_line"
            done <<< "${extra_out:-cannot resolve aur_integration.extra_files}"
            if (( local_source_count )); then
                _doctor_hint "Add each listed file to aur/ (git add -f), or remove it from aur_integration.extra_files or package.local_sources"
            else
                _doctor_hint "Add each listed file to aur/ (git add -f), or remove it from aur_integration.extra_files"
            fi
        fi
    fi

    if [[ "${AURGEN_DOCTOR_ONLINE:-0}" == "1" ]]; then
        AUR_SSH_PROBE=""
        aur_probe_ssh >/dev/null 2>&1 || true
        case "${AUR_SSH_PROBE:-}" in
            ok)
                _doctor_emit PASS "AUR SSH auth" "ok"
                ;;
            denied)
                _doctor_emit WARN "AUR SSH auth" "permission denied"
                _doctor_hint "$(aur_ssh_denied_hint)"
                ;;
            hostkey)
                _doctor_emit WARN "AUR SSH auth" "host key verification failed"
                _doctor_hint "connect once with ssh aur@aur.archlinux.org to verify the key"
                ;;
            *)
                _doctor_emit WARN "AUR SSH auth" "unreachable"
                _doctor_hint "check network access or run: ssh aur@aur.archlinux.org help"
                ;;
        esac
    fi

    local aur_pkg_name="$pkgname_val"
    if [[ -f "$AUR_DIR/.SRCINFO" ]]; then
        local srcinfo_pkg=""
        if srcinfo_pkg="$(aur_package_name "$AUR_DIR/.SRCINFO" 2>/dev/null)"; then
            aur_pkg_name="$srcinfo_pkg"
        else
            _doctor_emit WARN "AUR artifacts" "aur/.SRCINFO is missing valid pkgbase/pkgname. Falling back to '$pkgname_val'."
        fi
    fi
    local aur_repo_root="${AUR_REPO_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/aurgen/aur}"
    local aur_repo_path="$aur_repo_root/$aur_pkg_name"
    if [[ "${AURGEN_DOCTOR_ONLINE:-0}" == "1" ]]; then
        _doctor_check_aur_package "$aur_pkg_name"
    fi
    if ! _aur_validate_package_name "$aur_pkg_name" 2>/dev/null; then
        _doctor_emit INFO "AUR clone" "skipped (invalid package name)"
    elif [[ -L "$aur_repo_path" ]]; then
        _doctor_emit FAIL "AUR clone" "symlink blocks the clone location at $aur_repo_path"
        _doctor_hint "Run '$(aurgen_next_cmd) aur-init' to replace the symlink with a clone"
    elif [[ ! -e "$aur_repo_path" ]]; then
        _doctor_emit INFO "AUR clone" "not initialized ($aur_repo_path); run '$(aurgen_next_cmd) aur-init' before '$(aurgen_next_cmd) aur-deploy'"
    elif [[ ! -e "$aur_repo_path/.git" && ! -L "$aur_repo_path/.git" ]]; then
        _doctor_emit FAIL "AUR clone" "non-git path blocks clone location: $aur_repo_path"
        _doctor_hint "Move or remove $aur_repo_path, then run '$(aurgen_next_cmd) aur-init'"
    elif ! aur_is_clone_root "$aur_repo_path"; then
        _doctor_emit FAIL "AUR clone" "broken git repository at $aur_repo_path"
        _doctor_hint "Reinitialize or inspect $aur_repo_path with '$(aurgen_next_cmd) aur-init'"
    else
        local aur_dirty="" aur_ahead="" aur_op="" aur_rollback_hint=1
        # An interrupted rebase or merge is finished with git's own --abort or --continue. The
        # rollback's reset --hard still clears a merge, cherry-pick or revert on the branch, but
        # cannot end a rebase (HEAD is detached, without @{u}) or a git am.
        aur_op="$(aur_clone_operation "$aur_repo_path")" || aur_op=""
        if [[ "$aur_op" == rebase || "$aur_op" == am ]]; then
            aur_rollback_hint=0
        fi
        aur_dirty="$(_aur_clone_git "$aur_repo_path" status --porcelain 2>/dev/null || true)"
        # aur-push publishes origin/master..HEAD whatever the branch tracks; fall back to
        # the upstream when origin's master is not fetched, as aur-status does. A first commit
        # to an empty AUR repository has neither, yet aur-push still publishes its HEAD.
        if ! aur_ahead="$(aur_publish_ahead_count "$aur_repo_path" || aur_ahead_count "$aur_repo_path" 2>/dev/null)"; then
            # Every commit reachable from HEAD goes out with that first push.
            aur_ahead="$(_aur_clone_git "$aur_repo_path" rev-list --count HEAD 2>/dev/null)" || aur_ahead=""
        fi
        if [[ -n "$aur_dirty" ]]; then
            local dirty_msg="working tree has uncommitted changes at $aur_repo_path"
            if [[ "$aur_ahead" =~ ^[0-9]+$ ]] && (( aur_ahead > 0 )); then
                dirty_msg="$dirty_msg ($aur_ahead unpushed commit(s))"
            fi
            _doctor_emit WARN "AUR clone" "$dirty_msg"
            if (( aur_rollback_hint )); then
                _doctor_hint "Inspect or reset unpushed clone state with '$(aurgen_next_cmd) aur-deploy --rollback$(_aur_sibling_package_option "$aur_pkg_name")'"
            fi
        elif [[ "$aur_ahead" =~ ^[0-9]+$ ]] && (( aur_ahead > 0 )); then
            _doctor_emit INFO "AUR clone" "present at $aur_repo_path ($aur_ahead unpushed commit(s))"
            if (( aur_rollback_hint )); then
                _doctor_hint "Run '$(aurgen_next_cmd) aur-push$(_aur_sibling_package_option "$aur_pkg_name")' to publish or '$(aurgen_next_cmd) aur-deploy --rollback$(_aur_sibling_package_option "$aur_pkg_name")' to revert"
            fi
        else
            _doctor_emit PASS "AUR clone" "present at $aur_repo_path"
        fi
        # aur-deploy and aur-push refuse both, so a ready report must not hide them.
        local aur_lock="" aur_push_url="" aur_dest_err="" aur_dest_line=""
        local aur_set_url_hint
        aur_set_url_hint="Run: git -C $(printf '%q' "$aur_repo_path") remote set-url --push origin ssh://aur@aur.archlinux.org/$aur_pkg_name.git"
        if aur_lock="$(aur_index_lock "$aur_repo_path")"; then
            _doctor_emit FAIL "AUR clone lock" "$aur_lock is left over from an interrupted git command"
            _doctor_hint "If no git process is running in $aur_repo_path, remove $aur_lock"
        fi
        if [[ -n "$aur_op" ]]; then
            local aur_op_hint
            aur_op_hint="$(aur_clone_operation_hint "$aur_repo_path" "$aur_op")"
            _doctor_emit WARN "AUR clone operation" "$aur_op in progress at $aur_repo_path"
            _doctor_hint "${aur_op_hint^}"
        fi
        if aur_push_url="$(aur_https_push_url "$aur_repo_path")"; then
            aur_push_url=$(aurgen_display_remote_url "$aur_push_url")
            _doctor_emit FAIL "AUR push URL" "${aur_push_url:-<redacted>} does not accept pushes"
            _doctor_hint "$aur_set_url_hint"
        elif ! aur_dest_err="$(RED='' RESET='' aur_verify_push_destination "$aur_repo_path" "$aur_pkg_name" 2>&1 >/dev/null)"; then
            # The same destination rule aur-push applies; its messages already redact the URL.
            while IFS= read -r aur_dest_line; do
                [[ -n "$aur_dest_line" ]] || continue
                aur_dest_line="${aur_dest_line#"[ERROR] "}"
                aur_dest_line="${aur_dest_line#"[aur-integration] "}"
                _doctor_emit FAIL "AUR push URL" "${aur_dest_line%%; point every push URL*}"
            done <<< "${aur_dest_err:-AUR clone $aur_repo_path has no push URL on the AUR repository of $aur_pkg_name}"
            _doctor_hint "$aur_set_url_hint"
        fi
    fi

    _doctor_check_leftover_backups "$aur_repo_root"

    if (( config_ok )) && [[ -f "$AUR_DIR/PKGBUILD" && ! -f "$AUR_DIR/.SRCINFO" ]]; then
        _doctor_emit WARN "AUR artifacts" "aur/PKGBUILD exists without aur/.SRCINFO"
        _doctor_hint "Run '$(aurgen_next_cmd) local', '$(aurgen_next_cmd) aur', or '$(aurgen_next_cmd) git' to regenerate complete packaging artifacts"
    fi
}

_doctor_report() {
    rc=0
    local result_text="ready" ready_json="true"
    if (( fail_count > 0 )); then
        rc=1
        result_text="not ready"
        ready_json="false"
    elif (( warn_count > 0 )); then
        result_text="ready with warnings"
    fi

    # The next command on the way to a first package, once nothing blocks it.
    local next_cmd="" next_json="null"
    if (( fail_count == 0 )); then
        if ! declare -F _import_recipe_unimported >/dev/null 2>&1 && [[ -f "${LIB_INSTALL_DIR:-}/config-import.sh" ]]; then
            # shellcheck source=../config-import.sh
            # shellcheck disable=SC1091
            . "$LIB_INSTALL_DIR/config-import.sh"
        fi
        # A hand-written aur/PKGBUILD under a config without package: has not
        # been imported; a local run would overwrite it. A PKGBUILD aurgen
        # generated itself (PKGBUILD.0 beside it) needs no import.
        if _import_recipe_unimported "$(aurgen_config_file)" "${AUR_DIR:-aur}"; then
            next_cmd="$(aurgen_next_cmd) config import"
        elif [[ -f "$(aurgen_config_file)" || -f "${AUR_DIR:-aur}/PKGBUILD" ]]; then
            next_cmd="$(aurgen_next_cmd) -d local"
        else
            next_cmd="$(aurgen_next_cmd) config init"
        fi
        next_json="\"$(_aurgen_json_escape "$next_cmd")\""
    fi

    if (( json_mode )); then
        local i j offset hcount
        printf '{'
        printf '"ready": %s, ' "$ready_json"
        printf '"next": %s, ' "$next_json"
        printf '"result": "%s", ' "$(_aurgen_json_escape "$result_text")"
        printf '"summary": {"passed": %d, "warnings": %d, "failures": %d}, ' "$pass_count" "$warn_count" "$fail_count"
        printf '"checks": ['
        for i in "${!_doc_labels[@]}"; do
            (( i > 0 )) && printf ', '
            printf '{"section": "%s", "level": "%s", "label": "%s", "detail": "%s", "hints": [' \
                "$(_aurgen_json_escape "${_doc_sections[$i]}")" \
                "$(_aurgen_json_escape "${_doc_levels[$i]}")" \
                "$(_aurgen_json_escape "${_doc_labels[$i]}")" \
                "$(_aurgen_json_escape "${_doc_details[$i]}")"
            offset=${_doc_hint_offsets[$i]}
            hcount=${_doc_hint_counts[$i]}
            for (( j = 0; j < hcount; j++ )); do
                (( j > 0 )) && printf ', '
                printf '"%s"' "$(_aurgen_json_escape "${_doc_hints[$((offset + j))]}")"
            done
            printf ']}'
        done
        printf ']}\n'
    else
        printf '\nSummary: %d passed, %d warning(s), %d failure(s)\n' "$pass_count" "$warn_count" "$fail_count"
        if (( fail_count > 0 )); then
            printf 'Result: not ready — resolve [FAIL] check(s) above.\n'
        elif (( warn_count > 0 )); then
            printf 'Result: ready with warnings.\n'
        else
            printf 'Result: ready.\n'
        fi
        [[ -z "$next_cmd" ]] || printf 'Next: %s\n' "$next_cmd"
    fi
}

mode_doctor() {
    local -x LC_ALL=C GIT_OPTIONAL_LOCKS=0
    local _had_e=0 _had_u=0 _had_pipefail=0
    [[ $- == *e* ]] && _had_e=1
    [[ $- == *u* ]] && _had_u=1
    shopt -qo pipefail && _had_pipefail=1
    set +e +u
    set +o pipefail

    local pass_count=0 warn_count=0 fail_count=0 rc=0
    local json_mode="${AURGEN_JSON:-0}"
    local current_section=""
    local -a _doc_sections=() _doc_levels=() _doc_labels=() _doc_details=()
    local -a _doc_hint_offsets=() _doc_hint_counts=() _doc_hints=()
    # Section helpers share these locals through bash dynamic scope.
    local have_gh=0
    local git_root="" repo_url=""
    local config_ok=0
    local pkgname_val=""
    local rc=0

    _doctor_section() {
        current_section="$1"
        (( json_mode )) && return 0
        if (( ${2:-0} )); then
            printf '=== %s ===\n' "$1"
        else
            printf '\n=== %s ===\n' "$1"
        fi
    }

    _doctor_emit() {
        local level="$1" label="$2" detail="$3" color="" tag=""
        case "$level" in
            PASS) pass_count=$((pass_count + 1)); tag="[PASS]"; color="${GREEN:-}" ;;
            WARN) warn_count=$((warn_count + 1)); tag="[WARN]"; color="${YELLOW:-}" ;;
            FAIL) fail_count=$((fail_count + 1)); tag="[FAIL]"; color="${RED:-}" ;;
            INFO) tag="[INFO]"; color="${CYAN:-}" ;;
        esac
        if (( json_mode )); then
            _doc_sections+=("$current_section")
            _doc_levels+=("$level")
            _doc_labels+=("$label")
            _doc_details+=("$detail")
            _doc_hint_offsets+=("${#_doc_hints[@]}")
            _doc_hint_counts+=(0)
            return 0
        fi
        if (( ${color_enabled:-0} )); then
            printf '  %b%-6s%b %-20s %s\n' "$color" "$tag" "${RESET:-}" "$label:" "$detail"
        else
            printf '  %-6s %-20s %s\n' "$tag" "$label:" "$detail"
        fi
    }

    _doctor_hint() {
        if (( json_mode )); then
            local last_idx=$(( ${#_doc_hint_counts[@]} - 1 ))
            if (( last_idx >= 0 )); then
                _doc_hints+=("$1")
                _doc_hint_counts[last_idx]=$(( _doc_hint_counts[last_idx] + 1 ))
            fi
            return 0
        fi
        printf '         -> %s\n' "$1"
    }

    _doctor_check_environment
    _doctor_check_git
    _doctor_check_config
    _doctor_check_signing
    _doctor_report

    (( _had_e )) && set -e
    (( _had_u )) && set -u
    (( _had_pipefail )) && set -o pipefail
    return "$rc"
}
