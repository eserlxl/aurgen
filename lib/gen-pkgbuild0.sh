#!/bin/bash
# Generate a basic PKGBUILD.0 for the current GitHub project
# Supports CMake, Make, Autotools, Python, Node.js (auto-detects)
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later

# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen PKGBUILD generation logic

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

set -euo pipefail


# shellcheck source=lib/colors.sh
# shellcheck disable=SC1091
. "$LIB_INSTALL_DIR/colors.sh"
# shellcheck source=lib/helpers.sh
# shellcheck disable=SC1091
. "$LIB_INSTALL_DIR/helpers.sh"
# shellcheck source=lib/detect-deps.sh
# shellcheck disable=SC1091
. "$LIB_INSTALL_DIR/detect-deps.sh"
# shellcheck source=lib/config.sh
# shellcheck disable=SC1091
. "$LIB_INSTALL_DIR/config.sh"
_gen_pkgbuild0_dir="${LIB_INSTALL_DIR:-$(dirname "${BASH_SOURCE[0]}")}"
if [[ ! -f "$_gen_pkgbuild0_dir/project-metadata.sh" ]]; then
    _gen_pkgbuild0_dir="$(dirname "${BASH_SOURCE[0]}")"
fi
# shellcheck source=lib/project-metadata.sh
# shellcheck disable=SC1091
. "$_gen_pkgbuild0_dir/project-metadata.sh"
unset _gen_pkgbuild0_dir
init_colors

# Check whether a value is a well-formed single-line SPDX license expression.
_is_valid_spdx_expression() {
    local LC_ALL=C
    local expr="${1:-}"
    local id_re='[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?'
    local chars_re='^[A-Za-z0-9.+: ()-]+$'
    local simple_id_re="^${id_re}\\+?$"
    local lic_ref_re="^(DocumentRef-${id_re}:)?LicenseRef-${id_re}$"
    local exc_id_re="^${id_re}$"
    local add_ref_re="^(DocumentRef-${id_re}:)?AdditionRef-${id_re}$"

    [[ -n "$expr" ]] || return 1
    [[ "$expr" != *$'\n'* && "$expr" != *$'\r'* ]] || return 1
    [[ "$expr" != ' '* && "$expr" != *' ' ]] || return 1
    [[ "$expr" =~ $chars_re ]] || return 1

    local -a words=()
    IFS=' ' read -r -a words <<< "$expr" || return 1
    (( ${#words[@]} > 0 )) || return 1

    local state=operand depth=0 word core close_count
    for word in "${words[@]}"; do
        core="$word"
        while [[ "$core" == '('* ]]; do
            [[ "$state" == operand ]] || return 1
            depth=$((depth + 1))
            core="${core#(}"
        done

        close_count=0
        while [[ "$core" == *')' ]]; do
            close_count=$((close_count + 1))
            core="${core%)}"
        done

        if [[ -n "$core" ]]; then
            case "$state" in
                operand)
                    case "$core" in
                        AND|OR|WITH|custom|AND+|OR+|WITH+|custom+)
                            return 1
                            ;;
                        DocumentRef-*|LicenseRef-*)
                            [[ "$core" =~ $lic_ref_re ]] || return 1
                            ;;
                        AdditionRef-*)
                            return 1
                            ;;
                        *)
                            [[ "$core" =~ $simple_id_re ]] || return 1
                            ;;
                    esac
                    state=simple
                    ;;
                simple|compound)
                    case "$core" in
                        AND|OR)
                            state=operand
                            ;;
                        WITH)
                            [[ "$state" == simple ]] || return 1
                            state=exception
                            ;;
                        *)
                            return 1
                            ;;
                    esac
                    ;;
                exception)
                    case "$core" in
                        AND|OR|WITH|custom)
                            return 1
                            ;;
                        DocumentRef-*|AdditionRef-*)
                            [[ "$core" =~ $add_ref_re ]] || return 1
                            ;;
                        LicenseRef-*)
                            return 1
                            ;;
                        *)
                            [[ "$core" =~ $exc_id_re ]] || return 1
                            ;;
                    esac
                    state=compound
                    ;;
            esac
        fi

        while (( close_count > 0 )); do
            [[ "$state" == simple || "$state" == compound ]] || return 1
            (( depth > 0 )) || return 1
            depth=$((depth - 1))
            state=compound
            close_count=$((close_count - 1))
        done
    done

    (( depth == 0 )) && [[ "$state" == simple || "$state" == compound ]]
}

# Generate PKGBUILD.HEADER if it does not exist, using project metadata and license info
# Usage: gen_pkgbuild_header <USER_NAME> <GH_USER_EMAIL> <PROJECT_NAME> <LICENSE_TYPE> [header_file]
gen_pkgbuild_header() {
    local USER_NAME="$1" GH_USER_EMAIL="$2" PROJECT_NAME="$3" LICENSE_TYPE="$4"
    local HEADER_FILE="${5:-$AUR_DIR/PKGBUILD.HEADER}"
    if [[ -f "$HEADER_FILE" ]]; then
        return 0
    fi
    case "$LICENSE_TYPE" in
        GPL3|GPLv3|GPL-3.0|GPL-3.0-or-later)
            cat > "$HEADER_FILE" <<EOF
# Copyright © $(date +%Y) $USER_NAME <$GH_USER_EMAIL>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of $PROJECT_NAME and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Maintainer: $USER_NAME <$GH_USER_EMAIL>
EOF
            ;;
        MIT)
            cat > "$HEADER_FILE" <<EOF
# Copyright © $(date +%Y) $USER_NAME <$GH_USER_EMAIL>
# SPDX-License-Identifier: MIT
#
# This file is part of $PROJECT_NAME and is licensed under
# the MIT License. See the LICENSE file in the project root for details.

# Maintainer: $USER_NAME <$GH_USER_EMAIL>
EOF
            ;;
        Apache-2.0)
            cat > "$HEADER_FILE" <<EOF
# Copyright © $(date +%Y) $USER_NAME <$GH_USER_EMAIL>
# SPDX-License-Identifier: Apache-2.0
#
# This file is part of $PROJECT_NAME and is licensed under
# the Apache License 2.0. See the LICENSE file in the project root for details.

# Maintainer: $USER_NAME <$GH_USER_EMAIL>
EOF
            ;;
        *)
            local HEADER_LICENSE=Custom
            if _is_valid_spdx_expression "$LICENSE_TYPE"; then
                HEADER_LICENSE="$LICENSE_TYPE"
            fi
            cat > "$HEADER_FILE" <<EOF
# Copyright © $(date +%Y) $USER_NAME <$GH_USER_EMAIL>
# SPDX-License-Identifier: $HEADER_LICENSE
#
# This file is part of $PROJECT_NAME. See the LICENSE file in the project root for details.

# Maintainer: $USER_NAME <$GH_USER_EMAIL>
EOF
            ;;
    esac
}

# Single-quote a value for a PKGBUILD field. Embedded quotes use the '\'' form
# so makepkg sources the text as data.
pkgbuild_squote() {
    local value="$1"
    value=${value//\'/\'\\\'\'}
    printf "'%s'" "$value"
}

# Emit the Node workspace detection shared by build() and package(); the caller
# declares workspace_count. With more than one selected workspace npm skips the root.
write_node_workspace_count() {
    cat <<'EOB'
    # npm returns the root name as a string and selected workspaces as a map.
    workspace_count=$(set -o pipefail && npm pkg get name --json | node -p 'const n = JSON.parse(require("fs").readFileSync(0, "utf8")); typeof n === "string" ? 0 : Object.keys(n).length') || return 1
EOB
}

# Write name=( 'a' 'b' ). An empty list is omitted so unset metadata stays out of the PKGBUILD.
pkgbuild_write_array() {
    local name="$1"
    shift
    (( $# )) || return 0
    local item line="$name=("
    for item in "$@"; do
        line+="$(pkgbuild_squote "$item") "
    done
    printf '%s)\n' "${line% }"
}

# Archive extracts to <repo>-<pkgver> (GitHub drops the leading v). A named git
# source clones into $srcdir/<alias>. A release tarball unpacks into $pkgname-$pkgver.
# aurgen_source_dir in lib/aur-archive.sh names the same directories: keep the two in step.
# shellcheck disable=SC2016 # $srcdir, $pkgver and $pkgname are for makepkg
write_source_cd() {
    local kind="$1"
    local repo="${2:-}"
    case "$kind" in
        archive)
            printf '    cd "$srcdir/%s-$pkgver"\n' "$repo"
            ;;
        signed-tag)
            printf '    cd "$srcdir/%s"\n' "$repo"
            ;;
        release)
            printf '    cd "$srcdir/$pkgname-$pkgver"\n'
            ;;
    esac
}

write_install_messages() {
    local hook="$1" delimiter=AURGEN_MESSAGES line collision=1
    shift
    # A message may itself contain the delimiter, including shell-looking text after it.
    while (( collision )); do
        collision=0
        for line in "$@"; do
            if [[ "$line" == "$delimiter" ]]; then
                delimiter+=_
                collision=1
                break
            fi
        done
    done
    printf "%s() {\n    cat <<'%s'\n" "$hook" "$delimiter" || return 1
    printf '%s\n' "$@" || return 1
    printf '%s\n}\n\n' "$delimiter" || return 1
}

generate_install_scriptlet() {
    local output="$1" name="$2" unit command
    shift 2
    local -a enable=() disable=() post=() pre=()
    (( $# || ${PKG_INSTALL_MESSAGES:-0} )) || return 0
    for unit in "$@"; do
        case "$unit" in
            system:*) command='sudo systemctl' ;;
            user:*) command='systemctl --user' ;;
            *) continue ;;
        esac
        unit="${unit#*:}"
        enable+=("$command enable --now $unit")
        disable+=("$command disable --now $unit")
    done
    # Configured lines are printed verbatim; without them the hint is built from the units.
    post=("${PKG_POST_INSTALL[@]}")
    pre=("${PKG_PRE_REMOVE[@]}")
    if (( ! ${#post[@]} && ${#enable[@]} )); then
        post=("==> $name: nothing was enabled." "${enable[@]}")
    fi
    if (( ! ${#pre[@]} && ${#disable[@]} )); then
        pre=("==> $name: disable the units you enabled before removing:" "${disable[@]}")
    fi
    local dir='.' base="$output" staged mask mode mode_source
    [[ -n "$output" ]] || return 1
    if [[ "$output" == */* ]]; then
        dir="${output%/*}"
        base="${output##*/}"
        [[ -n "$dir" ]] || dir='/'
    fi
    [[ -n "$base" && "$base" != . && "$base" != .. ]] || return 1
    mkdir -p -- "$dir" || return 1
    staged=$(mktemp -- "${dir%/}/.${base#.}.XXXXXX") || return 1
    if ! {
        { (( ! ${#post[@]} )) || write_install_messages post_install "${post[@]}"; } &&
        { (( ! ${#PKG_POST_UPGRADE[@]} )) || write_install_messages post_upgrade "${PKG_POST_UPGRADE[@]}"; } &&
        { (( ! ${#pre[@]} )) || write_install_messages pre_remove "${pre[@]}"; }
    } >| "$staged"; then
        rm -f -- "$staged"
        return 1
    fi
    # mktemp creates 0600: keep a regular file's mode, else give a new file the umask default.
    # A real run first moves the old hook into the recovery dir; its regular copy keeps the mode.
    mode_source="$output"
    if [[ ! -e "$output" && ! -L "$output" && -n "${_AURGEN_RECOVERY_DIR:-}" ]]; then
        mode_source="$_AURGEN_RECOVERY_DIR/assets/$base"
    fi
    if [[ -f "$mode_source" && ! -L "$mode_source" ]]; then
        chmod --reference="$mode_source" -- "$staged" || { rm -f -- "$staged"; return 1; }
    else
        mask=$(umask) || { rm -f -- "$staged"; return 1; }
        printf -v mode '%04o' $(( 0666 & ~8#$mask ))
        chmod "$mode" -- "$staged" || { rm -f -- "$staged"; return 1; }
    fi
    if ! mv -fT -- "$staged" "$output"; then
        rm -f -- "$staged"
        return 1
    fi
}

# Validate the effective GitHub owner (and repository name when origin is set) before any file write.
_pkgbuild0_validate_owner() {
    local override="${GH_USER:-}" repo_url="" owner="" repo_part=""
    if [[ -n "$override" ]]; then
        if ! aurgen_valid_github_owner "$override"; then
            err "[gen-pkgbuild0] Invalid GitHub owner '$override' (letters, digits and inner hyphens only). Check GH_USER and remote.origin.url."
            return 1
        fi
    fi
    repo_url=$(_import_origin_url git -C "$PROJECT_ROOT" || true)
    if [[ -n "$repo_url" ]]; then
        owner=$(basename "$(dirname "$repo_url")")
        repo_part=$(basename -- "${repo_url%.git}")
        if [[ "$repo_url" =~ github\.com[:/]([^/]+)/([^/]+)$ ]]; then
            owner="${BASH_REMATCH[1]}"
            repo_part="${BASH_REMATCH[2]%.git}"
        fi
        if [[ -z "$override" ]] && ! aurgen_valid_github_owner "$owner"; then
            err "[gen-pkgbuild0] Invalid GitHub owner '$owner' (letters, digits and inner hyphens only). Check GH_USER and remote.origin.url."
            return 1
        fi
        if [[ ! "$repo_part" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; then
            err "[gen-pkgbuild0] Invalid repository name '$repo_part'."
            return 1
        fi
    fi
    if [[ -n "${REPO_NAME:-}" && ! "$REPO_NAME" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; then
        err "[gen-pkgbuild0] Invalid repository name '$REPO_NAME'."
        return 1
    fi
}

# Resolve repository, version, description, license, source mode, GPG key, build system,
# and dependency metadata into the template writer's local variables.
_pkgbuild0_resolve_metadata() {
    local REPO_URL _ver_src="" LICENSE_FOUND=0 select_gpg_key_status=0
    REPO_URL=$(_import_origin_url git -C "$PROJECT_ROOT" || true)
    # basename(dirname) is the owner only for https://github.com/owner/repo.
    # SSH is git@github.com:owner/repo.git, so the same github.com[:/] split
    # used for the VCS URL supplies both owner and repo.
    GH_USER=""
    GH_REPO=""
    if [[ -n "$REPO_URL" ]]; then
        GH_USER=$(basename "$(dirname "$REPO_URL")")
        # Dots belong to the repository name (my.tool). Only a trailing .git is the VCS suffix.
        if [[ "$REPO_URL" =~ github\.com[:/]([^/]+)/([^/]+)$ ]]; then
            GH_USER="${BASH_REMATCH[1]}"
            GH_REPO="${BASH_REMATCH[2]%.git}"
        fi
    fi
    if [[ -n "${caller_gh_user:-}" ]] && { [[ -z "$GH_USER" ]] || ! aurgen_valid_github_owner "$GH_USER"; }; then
        GH_USER="$caller_gh_user"
    fi
    if [[ -n "$GH_USER" ]] && ! aurgen_valid_github_owner "$GH_USER"; then
        err "[gen-pkgbuild0] Invalid GitHub owner '$GH_USER' (letters, digits and inner hyphens only). Check GH_USER and remote.origin.url."
        return 1
    fi
    if [[ -n "$GH_REPO" && ! "$GH_REPO" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; then
        err "[gen-pkgbuild0] Invalid repository name '$GH_REPO'."
        return 1
    fi

    # Try to extract version from git tag, then VERSION file, then fallback
    IFS=$'\t' read -r _ver_src PKGVER < <(detect_project_version "$PROJECT_ROOT")
    case "$_ver_src" in
        tag)
            debug "[gen-pkgbuild0] Success: Found git tag $PKGVER." >&2
            ;;
        version-file)
            debug "[gen-pkgbuild0] Success: Found version $PKGVER in VERSION file." >&2
            ;;
        empty-version-file)
            echo -e "${YELLOW:-}[gen-pkgbuild0] Warning: VERSION file exists but is empty. Using fallback version $PKGVER.${RESET:-}" >&2
            ;;
        *)
            echo -e "${YELLOW:-}[gen-pkgbuild0] Warning: No git tag found and no VERSION file. Using fallback version $PKGVER.${RESET:-}" >&2
            ;;
    esac
    PKGREL=1

    # Try to extract description from GitHub, then manifest/README, then fallback to PKGNAME
    DESC=""
    local desc_online=1
    if pkgbuild0_offline; then
        desc_online=0
    elif ! command -v gh >/dev/null 2>&1; then
        echo -e "${YELLOW:-}[gen-pkgbuild0] Warning: GitHub CLI (gh) is required for fetching repo description but not found. Falling back to README or PKGNAME.${RESET:-}" >&2
    fi
    {
        IFS= read -r _ || true
        IFS= read -r DESC || true
    } < <(detect_project_description "$PROJECT_ROOT" "$PKGNAME" "$desc_online")
    DESC=${DESC:-"$PKGNAME"}

    # Detect the license from the first recognized license file; package()
    # installs that same file (LICENSE_FILE_DETECTED).
    IFS=$'\t' read -r LICENSE_FOUND LICENSE LICENSE_FILE_DETECTED < <(detect_project_license "$PROJECT_ROOT")
    if [[ $LICENSE_FOUND -eq 1 ]]; then
        log "[gen-pkgbuild0] Detected license: $LICENSE"
    else
        echo -e "${YELLOW:-}[gen-pkgbuild0] Warning: No license file found in project root. Setting license to 'LicenseRef-custom'. Please add a LICENSE file for proper packaging.${RESET:-}" >&2
    fi
    # Configured text replaces detection. The header template takes one license id.
    if [[ -n "${PKG_DESCRIPTION:-}" ]]; then
        DESC="$PKG_DESCRIPTION"
    fi
    if (( ${#PKG_LICENSE[@]} )); then
        LICENSE="${PKG_LICENSE[0]}"
    fi

    # Empty package.source is today's release asset. archive and signed-tag are opt-in.
    source_kind="${PKG_SOURCE:-}"
    if [[ -z "$source_kind" ]]; then
        source_kind=release
    fi
    case "$source_kind" in
        release|archive|signed-tag) ;;
        *)
            err "[gen-pkgbuild0] Unknown package.source: $source_kind"
            return 1
            ;;
    esac
    archive_repo="${GH_REPO:-${REPO_NAME:-$PKGNAME}}"
    if [[ "$source_kind" == "archive" && ! "$archive_repo" =~ ^[A-Za-z0-9._+-]+$ ]]; then
        err "[gen-pkgbuild0] Invalid repository name for archive source: $archive_repo"
        return 1
    fi
    if [[ "$source_kind" == "archive" || "$source_kind" == "signed-tag" ]] && [[ "$(version_tag_name)" == "$PKGVER" ]]; then
        source_tag="\$pkgver"
        log "[gen-pkgbuild0] Using bare version tag ${PKGVER}"
    fi

    # A signed release needs a key only in aur mode. test mode keeps its dry-run
    # key. Other modes omit validpgpkeys unless the caller already chose one.
    # Signed-tag aur mode writes the verified tag signer later.
    if [[ "$source_kind" == "release" && ( "${AURGEN_MODE:-}" == "aur" || "${AURGEN_MODE:-}" == "test" || -n "${GPG_KEY_ID:-}" ) ]]; then
        # Temporarily disable set -e to handle GPG key selection gracefully
        set +e
        select_gpg_key
        select_gpg_key_status=$?
        set -e
        if [[ $select_gpg_key_status -ne 0 ]]; then
            if [[ "${AURGEN_MODE:-}" == "test" ]]; then
                warn "[gen-pkgbuild0] No GPG key found, but running in test mode. Forcing dry_run=1 and using test GPG key."
                dry_run=1
                GPG_KEY_ID="TEST_KEY_FOR_DRY_RUN"
                export dry_run
                export GPG_KEY_ID
            else
                err "[gen-pkgbuild0] Error: No GPG key found and not in test mode. Aborting."
                exit 1
            fi
        fi
    fi

    # Detect build system
    BUILDSYS="$(detect_buildsys "$PROJECT_ROOT")"
    if [[ -z "$BUILDSYS" ]]; then
        # Scripts, configs, docs or data and no compiled sources: no build. doctor asks the same.
        BUILDSYS="$(nobuild_kind "$PROJECT_ROOT" "$AUR_DIR")"
    fi

    # Log build system detection
    if [[ "$BUILDSYS" == "none" ]]; then
        log "[gen-pkgbuild0] Detected no-build project (scripts/configs/data)"
    elif [[ "$BUILDSYS" == "unknown" ]]; then
        # shellcheck disable=SC2153 # load_aurgen_config sets PKG_BUILD
        if (( ${#PKG_BUILD[@]} )); then
            echo -e "${YELLOW:-}[gen-pkgbuild0] Warning: Could not detect build system. Using package.build for build(); package() keeps placeholder install steps.${RESET:-}" >&2
        else
            echo -e "${YELLOW:-}[gen-pkgbuild0] Warning: Could not detect build system. Using placeholder build steps.${RESET:-}" >&2
        fi
    else
        log "[gen-pkgbuild0] Detected build system: $BUILDSYS"
    fi
    # With a tracked configure.ac, detect_buildsys names no build system only for these keys.
    if [[ "$BUILDSYS" == none || "$BUILDSYS" == unknown ]] && has_autotools_input "$PROJECT_ROOT"; then
        echo -e "${YELLOW:-}[gen-pkgbuild0] Warning: package.build or package.post_package replaces all generated Autotools steps; together they must build and install the project.${RESET:-}" >&2
    fi

    # Detect makedepends
    MAKEDEPENDS=$(detect_makedepends)
    if [[ -n "${MAKEDEPENDS// }" ]]; then
        log "[gen-pkgbuild0] Detected makedepends: $MAKEDEPENDS"
    else
        log "[gen-pkgbuild0] No specific makedepends detected"
    fi

    local runtime_scan
    runtime_scan=$(detect_runtime_deps --units) || return 1
    mapfile -t scan_lines <<< "$runtime_scan"
    RUNTIME_DEPENDS="${scan_lines[0]:-}"
    if [[ -n "${RUNTIME_DEPENDS// }" ]]; then
        log "[gen-pkgbuild0] Detected depends: $RUNTIME_DEPENDS"
    fi
}

# Write PKGBUILD.HEADER, collect filtered sources, validate pkgname/pkgver, and emit core fields.
_pkgbuild0_emit_header() {
    local header_src="$AUR_DIR/PKGBUILD.HEADER" file
    rm -f "$PKGBUILD0" || exit 1
    # --- Write PKGBUILD.0 ---
    # Use PKGBUILD.HEADER if it exists and is readable. If it exists but cannot be read (e.g., permission denied), warn and continue with empty header. If it does not exist, try to generate it from project metadata.
    if [[ ! -f "$header_src" && "$template_dir" != "$AUR_DIR" && -f "$template_dir/PKGBUILD.HEADER" ]]; then
        header_src="$template_dir/PKGBUILD.HEADER"
    fi
    if [[ -f "$header_src" ]]; then
        if [[ ! -r "$header_src" ]]; then
            warn "[gen-pkgbuild0] Warning: $header_src exists but cannot be read (permission denied or unreadable). Continuing with empty header."
            : > "$PKGBUILD0" || { echo -e "${YELLOW:-}[gen-pkgbuild0] Error: Failed to write empty header to $PKGBUILD0 (write error).${RESET:-}" >&2; exit 1; }
            echo >> "$PKGBUILD0"
        else
            cat "$header_src" > "$PKGBUILD0" || { echo -e "${YELLOW:-}[gen-pkgbuild0] Error: Failed to write header to $PKGBUILD0 (write error).${RESET:-}" >&2; exit 1; }
            echo >> "$PKGBUILD0"
        fi
    else
        # Try to generate PKGBUILD.HEADER from project metadata
        GH_USER_EMAIL=$(git -C "$PROJECT_ROOT" config user.email || echo "nobody@example.com")
        USER_NAME=$(git -C "$PROJECT_ROOT" config user.name || echo "Unknown User")
        gen_pkgbuild_header "$USER_NAME" "$GH_USER_EMAIL" "$PKGNAME" "$LICENSE" "$template_dir/PKGBUILD.HEADER"
        if [[ -f "$template_dir/PKGBUILD.HEADER" && -r "$template_dir/PKGBUILD.HEADER" ]]; then
            cat "$template_dir/PKGBUILD.HEADER" > "$PKGBUILD0" || { echo -e "${YELLOW:-}[gen-pkgbuild0] Error: Failed to write generated header to $PKGBUILD0 (write error).${RESET:-}" >&2; exit 1; }
            echo >> "$PKGBUILD0"
        else
            echo "# Maintainer: $USER_NAME <$GH_USER_EMAIL>" > "$PKGBUILD0" || { echo -e "${YELLOW:-}[gen-pkgbuild0] Error: Failed to write default header to $PKGBUILD0 (write error).${RESET:-}" >&2; exit 1; }
            echo >> "$PKGBUILD0"
        fi
    fi

    # --- Collect source files using git ls-files, with exclusions ---
    # SOURCE_FILES stays populated for callers. Release source= is one tarball name.
    SOURCE_FILES=()
    if git -C "$PROJECT_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        while IFS= read -r file; do
            SOURCE_FILES+=("$file")
        done < <(aurgen_ls_files "$PROJECT_ROOT" | filter_shipped_sources)
        if [[ ${#SOURCE_FILES[@]} -eq 0 ]]; then
            echo -e "${YELLOW:-}[gen-pkgbuild0] Warning: git ls-files returned no files after exclusions.${RESET:-}" >&2
        fi
    else
        echo -e "${YELLOW:-}[gen-pkgbuild0] Warning: Not a git repository.${RESET:-}" >&2
    fi

    # A Makefile can drive a shell project. arch=any unless a compiler is involved.
    local compiled=0 arch_item arch_field
    if project_compiles "$PROJECT_ROOT"; then
        compiled=1
    fi
    arch_field="arch=('any')"
    if (( ${#PKG_ARCH[@]} )); then
        arch_field="arch=("
        for arch_item in "${PKG_ARCH[@]}"; do
            arch_field+="$(pkgbuild_squote "$arch_item") "
        done
        arch_field="${arch_field% })"
    elif (( compiled )); then
        arch_field="arch=('x86_64' 'aarch64')"
    fi

    # Write PKGBUILD.0 main fields. printf, not an unquoted heredoc: the quoted
    # text may itself contain $() or backticks and must not be expanded again.
    DESC=${DESC//$'\n'/}
    # pkgname/pkgver are written unquoted, so allow only the characters makepkg accepts.
    if [[ ! "$PKGNAME" =~ ^[a-z0-9@._+-]+$ ]]; then
        err "[gen-pkgbuild0] Invalid pkgname: $PKGNAME"
        rm -f "$PKGBUILD0"
        return 1
    fi
    if [[ ! "$PKGVER" =~ ^[A-Za-z0-9._+]+$ ]]; then
        err "[gen-pkgbuild0] Invalid pkgver: $PKGVER"
        rm -f "$PKGBUILD0"
        return 1
    fi
    local pkg_url="${PKG_URL:-$gh_repo_url}"
    {
        printf 'pkgname=%s\n' "$PKGNAME"
        printf 'pkgver=%s\n' "$PKGVER"
        printf 'pkgrel=%s\n' "$PKGREL"
        if [[ -n "${PKG_EPOCH:-}" ]]; then
            printf 'epoch=%s\n' "$PKG_EPOCH"
        fi
        printf 'pkgdesc=%s\n' "$(pkgbuild_squote "$DESC")"
        printf '%s\n' "$arch_field"
        # Callers that only set PKGNAME (tests, older entry points) still name the remote.
        printf 'url=%s\n' "$(pkgbuild_squote "$pkg_url")"
        if (( ${#PKG_LICENSE[@]} )); then
            pkgbuild_write_array license "${PKG_LICENSE[@]}"
        else
            printf 'license=(%s)\n' "$(pkgbuild_squote "$LICENSE")"
        fi
    } >> "$PKGBUILD0"
    # Only release sources use the selected signing key.
    if [[ -n "${GPG_KEY_ID:-}" && "$source_kind" == "release" ]]; then
        printf 'validpgpkeys=(%s)\n' "$(pkgbuild_squote "$GPG_KEY_ID")" >> "$PKGBUILD0"
    fi
}

# A real -c run shares its output directory with the default config.
_pkgbuild0_check_hook() {
    local dir="$1" hook="$PKGNAME.install" default="$AUR_DIR/aurgen.install.yaml" maintained
    [[ -e "$dir/$hook" || -L "$dir/$hook" ]] || return 0
    if [[ "$dir" == "$AUR_DIR" && -n "${AURGEN_CONFIG_FILE:-}" && -f "$default" && ! "$default" -ef "$AURGEN_CONFIG_FILE" ]]; then
        if ! maintained=$(_init_config_hook "$default"); then
            err "[gen-pkgbuild0] Cannot read package.install in $default. Refusing to replace $dir/$hook."
            return 1
        fi
        if [[ "$maintained" == "$hook" || "$AUR_DIR/$maintained" -ef "$dir/$hook" ]]; then
            err "[gen-pkgbuild0] Refusing to replace $dir/$hook. It is the package.install scriptlet in $default."
            return 1
        fi
    fi
    aurgen_keep_changed "$dir" template "$dir/" "$hook"
}

# Deduplicate dependency arrays and write depends/makedepends/metadata arrays, install=, source=, and b2sums=.
_pkgbuild0_emit_depends_and_sources() {
    # install= is a filename, not a path the PKGBUILD looks up later.
    local install_file="${PKG_INSTALL:-}"
    if [[ -n "$install_file" && ( "$install_file" == */* || "$install_file" == .* ) ]]; then
        err "[gen-pkgbuild0] install must name a file in $AUR_DIR: ${PKG_INSTALL:-}"
        rm -f "$PKGBUILD0"
        return 1
    fi
    if [[ -z "$install_file" || ! -f "$AUR_DIR/$install_file" ]]; then
        if (( ${#scan_lines[@]} > 1 || ${PKG_INSTALL_MESSAGES:-0} )); then
            # Not the configured name: the next run would take that file for a hand-written one.
            install_file="$PKGNAME.install"
            local hook="$template_dir/$install_file"
            if [[ -n "${_AURGEN_RECOVERY_DIR:-}" ]]; then
                if [[ -f "$hook" || -L "$hook" ]]; then
                    mv -- "$hook" "$_AURGEN_RECOVERY_DIR/assets/" || return 1
                elif [[ -e "$hook" ]]; then
                    err "[gen-pkgbuild0] Cannot replace install scriptlet at $hook"
                    return 1
                fi
                _AURGEN_RUN_ARTIFACTS+=("$hook")
            fi
            if ! generate_install_scriptlet "$hook" "$PKGNAME" "${scan_lines[@]:1}"; then
                rm -f "$PKGBUILD0"
                return 1
            fi
        elif [[ -n "$install_file" ]]; then
            err "[gen-pkgbuild0] install file not found: $AUR_DIR/$install_file"
            rm -f "$PKGBUILD0"
            return 1
        fi
    fi

    # Detected makedepends stay first; configured names are added once.
    # Runtime packages cover unversioned build requirements, but not constraints.
    local -a md_items=()
    local -a dep_items=()
    local -a md_kept=()
    # A !name in package.makedepends drops that detected build dependency.
    local -A md_dropped=()
    local -A runtime_bases=()
    local -A optional_bases=()
    local dep rt base
    # A tool the config lists in optdepends is optional at run time; a script that
    # mentions it does not make it a build dependency.
    for dep in "${PKG_OPTDEPENDS[@]}"; do
        [[ -n "$dep" ]] && optional_bases["$(pkg_dep_base "${dep%%:*}")"]=1
    done
    if [[ -n "${MAKEDEPENDS// }" ]]; then
        local -a detected=()
        read -ra detected <<< "$MAKEDEPENDS"
        for dep in "${detected[@]}"; do
            [[ -z "$dep" ]] && continue
            # makepkg assumes base-devel, and Arch guidelines say not to list its members.
            if is_base_devel_package "$dep"; then
                continue
            fi
            [[ -n "${optional_bases[$(pkg_dep_base "$dep")]:-}" ]] && continue
            md_items+=("$dep")
        done
    fi
    if [[ "$BUILDSYS" == rust ]]; then
        # The Rust recipe uses jq to read Cargo's executable artifacts.
        md_items+=(jq)
    fi
    for dep in "${PKG_MAKEDEPENDS[@]}"; do
        [[ "$dep" == \!* ]] && md_dropped["$(pkg_dep_base "${dep#!}")"]=1
    done
    for dep in "${md_items[@]}" "${PKG_MAKEDEPENDS[@]}"; do
        [[ -z "$dep" || "$dep" == \!* ]] && continue
        base="$(pkg_dep_base "$dep")"
        [[ -n "${md_dropped[$base]:-}" ]] && continue
        md_kept+=("$dep")
    done
    # makepkg clones a signed tag with git, which has to be a makedepend.
    if [[ "$source_kind" == "signed-tag" ]]; then
        md_kept+=(git)
    fi
    _merge_dep_constraints md_kept
    if [[ -n "${RUNTIME_DEPENDS// }" ]]; then
        local -a detected_rt=()
        read -ra detected_rt <<< "$RUNTIME_DEPENDS"
        for rt in "${detected_rt[@]}"; do
            [[ -z "$rt" ]] && continue
            dep_items+=("$rt")
            runtime_bases["$(pkg_dep_base "$rt")"]=1
        done
    fi
    md_items=()
    for dep in "${md_kept[@]}"; do
        [[ -n "${runtime_bases[$dep]:-}" ]] && continue
        md_items+=("$dep")
    done

    {
        pkgbuild_write_array groups "${PKG_GROUPS[@]}"
        pkgbuild_write_array depends "${dep_items[@]}"
        pkgbuild_write_array makedepends "${md_items[@]}"
        pkgbuild_write_array checkdepends "${PKG_CHECKDEPENDS[@]}"
        pkgbuild_write_array optdepends "${PKG_OPTDEPENDS[@]}"
        pkgbuild_write_array conflicts "${PKG_CONFLICTS[@]}"
        pkgbuild_write_array provides "${PKG_PROVIDES[@]}"
        pkgbuild_write_array replaces "${PKG_REPLACES[@]}"
        pkgbuild_write_array options "${PKG_OPTIONS[@]}"
        pkgbuild_write_array backup "${PKG_BACKUP[@]}"
        if [[ -n "$install_file" ]]; then
            printf 'install=%s\n' "$(pkgbuild_squote "$install_file")"
        fi
    } >> "$PKGBUILD0"

    # shellcheck disable=SC2016 # $url and source lines hold makepkg variables when PKG_URL is unset
    local source_repo_url='$url' override_url=""
    if [[ -n "${PKG_URL:-}" ]]; then
        source_repo_url="$gh_repo_url"
    fi
    # An exported GH_USER that differs from the origin owner names the repository the
    # source downloads from; url= keeps the origin repository or package.url.
    if [[ "$source_kind" == "archive" || "$source_kind" == "signed-tag" ]]; then
        override_url=$(GH_USER="$caller_gh_user" aurgen_owner_override_url) || { rm -f "$PKGBUILD0"; return 1; }
        if [[ -n "$override_url" ]]; then
            # The owner lands in a double-quoted source= entry: only GitHub's owner characters pass.
            if ! aurgen_valid_github_owner "$caller_gh_user"; then
                err "[gen-pkgbuild0] Invalid GitHub owner '$caller_gh_user' (letters, digits and inner hyphens only). Check GH_USER and remote.origin.url."
                # Leave no truncated template: a rerun would take it for the previous recipe.
                rm -f "$PKGBUILD0"
                return 1
            fi
            source_repo_url="$override_url"
        fi
    fi
    # package.local_sources follow the upstream source; each must be a regular file in aur/.
    # shellcheck disable=SC2034 # local_path is filled through the resolver's nameref; only the check matters.
    local local_entries="" local_skips="" local_name local_path
    for local_name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        if ! local_source_path "$local_name" local_path; then
            rm -f "$PKGBUILD0"
            return 1
        fi
        local_entries+=" $(pkgbuild_squote "$local_name")"
        local_skips+=" 'SKIP'"
    done
    # shellcheck disable=SC2016 # the source lines hold makepkg variables
    if [[ "$source_kind" == "archive" ]]; then
        printf 'source=("$pkgname-$pkgver.tar.gz::%s/archive/refs/tags/%s.tar.gz"%s)\n' "$source_repo_url" "$source_tag" "$local_entries" >> "$PKGBUILD0"
    elif [[ "$source_kind" == "signed-tag" ]]; then
        archive_repo=$(pkg_vcs_clone_name "$PKGNAME" "$install_file") || return 1
        archive_repo="\$pkgname${archive_repo#"$PKGNAME"}"
        printf 'source=("%s::git+%s.git#tag=%s?signed"%s)\n' "$archive_repo" "$source_repo_url" "$source_tag" "$local_entries" >> "$PKGBUILD0"
    else
        # One tarball name. local and aur replace this line; git writes its own.
        printf 'source=("$pkgname-$pkgver.tar.gz"%s)\n' "$local_entries" >> "$PKGBUILD0"
    fi
    printf "b2sums=('SKIP'%s)\n\n" "$local_skips" >> "$PKGBUILD0"
}

# Emit build() and check() sections into PKGBUILD.0.
_pkgbuild0_emit_build_and_check() {
    # package.prepare: patches and source fixes run once, in the source tree, before build().
    if (( ${#PKG_PREPARE[@]} )); then
        local prepare_line
        {
            printf 'prepare() {\n'
            write_source_cd "$source_kind" "$archive_repo"
            for prepare_line in "${PKG_PREPARE[@]}"; do
                printf '    %s\n' "$prepare_line"
            done
            printf '}\n\n'
        } >> "$PKGBUILD0"
    fi
    # package.build: configured lines replace the generated build() body.
    # The generated package() and check() still expect the detected system's output.
    if (( ${#PKG_BUILD[@]} )); then
        if [[ "$BUILDSYS" == "rust" ]]; then
            # package() reads a marker that only the generated cargo build() writes.
            err "[gen-pkgbuild0] package.build is not supported for Cargo projects: the generated package() needs the binary path the generated build() records"
            rm -f "$PKGBUILD0"
            return 1
        fi
        local build_line
        {
            printf 'build() {\n'
            write_source_cd "$source_kind" "$archive_repo"
            for build_line in "${PKG_BUILD[@]}"; do
                printf '    %s\n' "$build_line"
            done
            # Keep the spacing of the generated body this replaces.
            if [[ "$BUILDSYS" == "none" ]]; then
                printf '}\n\n'
            else
                printf '}\n'
            fi
        } >> "$PKGBUILD0"
    # Handle build function based on build system
    elif [[ "$BUILDSYS" == "none" ]]; then
        # For no-build projects, create a build function with a no-op command
        {
            printf 'build() {\n'
            write_source_cd "$source_kind" "$archive_repo"
            printf '    # No build steps required\n    :\n}\n\n'
        } >> "$PKGBUILD0"
    else
        # For projects that need building, create the standard build function
        cat >> "$PKGBUILD0" <<'EOF'
build() {
EOF
        write_source_cd "$source_kind" "$archive_repo" >> "$PKGBUILD0"

        case "$BUILDSYS" in
            cmake)
                local cmake_configure='cmake -B build -S .'
                local cmake_arg cmake_has_type=0 cmake_has_prefix=0
                for cmake_arg in "${PKG_CMAKE_ARGS[@]}"; do
                    [[ "$cmake_arg" == -DCMAKE_BUILD_TYPE[:=]* ]] && cmake_has_type=1
                    [[ "$cmake_arg" == -DCMAKE_INSTALL_PREFIX[:=]* ]] && cmake_has_prefix=1
                done
                # Arch's CMake package guidelines: install under /usr (CMake's default is
                # /usr/local) and let makepkg's flags choose optimisation (build type None).
                (( cmake_has_type )) || cmake_configure+=' -DCMAKE_BUILD_TYPE=None'
                (( cmake_has_prefix )) || cmake_configure+=' -DCMAKE_INSTALL_PREFIX=/usr'
                for cmake_arg in "${PKG_CMAKE_ARGS[@]}"; do
                    if [[ ! "$cmake_arg" =~ ^-D[A-Za-z0-9_]+(:[A-Z]+)?=[A-Za-z0-9_./+=,-]*$ ]]; then
                        err "[gen-pkgbuild0] Unsafe cmake argument in package.cmake_args: '$cmake_arg'"
                        rm -f "$PKGBUILD0"
                        return 1
                    fi
                    cmake_configure+=" $(pkgbuild_squote "$cmake_arg")"
                done
                printf '    %s\n    cmake --build build\n' "$cmake_configure" >> "$PKGBUILD0"
                ;;
            make)
                # install/test/clean as the default goal builds nothing; package()
                # runs make install. Any other goal (all, a binary) still builds.
                local goal
                goal="$(makefile_default_goal "$PROJECT_ROOT/Makefile")"
                case "$goal" in
                    ""|install|uninstall|test|check|clean|help|lint)
                        printf '    # No build steps required\n    :\n' >> "$PKGBUILD0"
                        ;;
                    *)
                        # package.build_vars: validated NAME=value words appended to make.
                        local make_build='make' build_var prefix_vars
                        prefix_vars="$(makefile_prefix_vars "$PROJECT_ROOT/Makefile" build)"
                        make_build+="${prefix_vars:+ $prefix_vars}"
                        for build_var in "${PKG_BUILD_VARS[@]+"${PKG_BUILD_VARS[@]}"}"; do
                            if [[ "$build_var" == DESTDIR=* ]] || ! _valid_make_var "$build_var"; then
                                err "[gen-pkgbuild0] Unsafe build variable in package.build_vars: '$build_var'"
                                rm -f "$PKGBUILD0"
                                return 1
                            fi
                            [[ " $make_build " == *" $build_var "* ]] || make_build+=" $build_var"
                        done
                        printf '    %s\n' "$make_build" >> "$PKGBUILD0"
                        ;;
                esac
                ;;
            python-pep517)
                cat >> "$PKGBUILD0" <<'EOB'
    # package() installs dist/*.whl: a wheel of another version there would stop it.
    rm -f dist/*.whl
    python -m build --wheel --no-isolation
EOB
                ;;
            python)
                cat >> "$PKGBUILD0" <<'EOB'
    python setup.py build
EOB
                ;;
            node)
                local npm_install='npm install'
                if project_lock_file_tracked "$PROJECT_ROOT" package-lock.json ||
                    project_lock_file_tracked "$PROJECT_ROOT" npm-shrinkwrap.json; then
                    npm_install='npm ci'
                fi
                # shellcheck disable=SC2016 # $workspace_root is for makepkg
                {
                    printf '    local workspace_count\n    local -a workspace_root=()\n'
                    write_node_workspace_count
                    # package() packs the root then, so install and build it too.
                    cat <<'EOB'
    if (( workspace_count > 1 )); then
        workspace_root=(--include-workspace-root)
    fi
EOB
                    printf '    %s "${workspace_root[@]}" || return 1\n' "$npm_install"
                    printf '    npm run build --if-present "${workspace_root[@]}"\n'
                } >> "$PKGBUILD0"
                ;;
            rust)
                local cargo_build='cargo build --release'
                if project_lock_file_tracked "$PROJECT_ROOT" Cargo.lock; then
                    cargo_build+=' --locked'
                fi
                cat >> "$PKGBUILD0" <<EOB
    local executable marker staged
    executable=\$(
        set -o pipefail
        $cargo_build --message-format=json-render-diagnostics |
            jq -ner --arg name "\${pkgname%-git}" '
                [inputs | select(.reason == "compiler-artifact" and .target.kind == ["bin"] and .executable)]
                | unique_by(.package_id, .executable)
                | map(select(.target.name == \$name)) as \$matches
                | if (\$matches | length) == 1 then \$matches[0].executable
                  elif length == 1 then .[0].executable
                  else error("Expected exactly one Cargo binary, found \(length)") end'
    ) || return 1
    # makepkg runs package() in a separate shell; replace the marker via a sibling so links are not followed.
    [[ -n "\${srcdir:-}" ]] || return 1
    marker="\${srcdir%/}/.aurgen-cargo-executable"
    staged=\$(mktemp -- "\${marker}.XXXXXX") || return 1
    if ! printf '%s\n' "\$executable" >| "\$staged" || ! mv -fT -- "\$staged" "\$marker"; then
        rm -f -- "\$staged"
        return 1
    fi
EOB
                ;;
            go)
                cat >> "$PKGBUILD0" <<'EOB'
    local packages name import_path
    local -a main_packages=() named=()
    # With -e, a module root without Go files yields an empty name.
    name=$(go list -e -f '{{.Name}}' .) || return 1
    if [[ "$name" == main ]]; then
        main_packages=(.)
    else
        packages=$(go list -f '{{.Name}} {{.ImportPath}}' ./...) || return 1
        while IFS=' ' read -r name import_path; do
            [[ "$name" == main ]] || continue
            main_packages+=("$import_path")
            [[ "${import_path##*/}" != "${pkgname%-git}" ]] || named+=("$import_path")
        done <<< "$packages"
        # Of several programs, package the one named like the package.
        (( ${#named[@]} != 1 )) || main_packages=("${named[@]}")
    fi
    if (( ${#main_packages[@]} == 0 )); then
        echo 'No Go main package found' >&2
        return 1
    elif (( ${#main_packages[@]} > 1 )); then
        echo 'Multiple Go main packages found:' >&2
        printf '  %s\n' "${main_packages[@]}" >&2
        return 1
    fi
    go build -o "${pkgname%-git}" "${main_packages[0]}"
EOB
                ;;
            meson)
                # package.meson_args: validated tokens, single-quoted, appended to
                # meson setup. A --prefix= token replaces the default /usr prefix.
                local meson_setup='meson setup' meson_arg meson_has_prefix=0
                for meson_arg in "${PKG_MESON_ARGS[@]+"${PKG_MESON_ARGS[@]}"}"; do
                    [[ "$meson_arg" == --prefix=* ]] && meson_has_prefix=1
                done
                (( meson_has_prefix )) || meson_setup+=' --prefix=/usr'
                meson_setup+=' build'
                for meson_arg in "${PKG_MESON_ARGS[@]+"${PKG_MESON_ARGS[@]}"}"; do
                    if ! _valid_meson_arg "$meson_arg"; then
                        err "[gen-pkgbuild0] Unsafe meson argument in package.meson_args: '$meson_arg'"
                        rm -f "$PKGBUILD0"
                        return 1
                    fi
                    meson_setup+=" $(pkgbuild_squote "$meson_arg")"
                done
                printf '    %s\n    meson compile -C build\n' "$meson_setup" >> "$PKGBUILD0"
                ;;
            autotools)
                # A committed configure script is used as it is.
                if ! project_lock_file_tracked "$PROJECT_ROOT" configure; then
                    printf '    autoreconf -fi\n' >> "$PKGBUILD0"
                fi
                printf '    ./configure --prefix=/usr\n    make\n' >> "$PKGBUILD0"
                ;;
            *)
                cat >> "$PKGBUILD0" <<'EOB'
    # Add your build steps here
    :
EOB
                ;;
        esac

        cat >> "$PKGBUILD0" <<'EOF'
}
EOF
    fi

    local check_body
    check_body=$(pkgbuild0_check_body "$BUILDSYS" "$source_kind" "$archive_repo") || return 1
    if [[ -n "$check_body" ]]; then
        printf '\ncheck() {\n%s\n}\n' "$check_body" >> "$PKGBUILD0"
    fi
}

# Doctor checks the same commands before the template exists.
pkgbuild0_check_body() {
    local check_cmd="${PKG_CHECK:-}"
    case "$check_cmd" in
        false) return 0 ;;
        true|'') check_cmd=$(default_check_command "$1" "$PROJECT_ROOT") || return 1 ;;
    esac
    [[ -n "$check_cmd" ]] || return 0
    write_source_cd "$2" "$3"
    printf '    %s\n' "$check_cmd"
}

# Return 0 when rel is a root-level license file (standard or LICENSE-*/COPYING-*/LICENCE-*).
_is_project_license_file() {
    local rel="$1" license_name
    [[ "$rel" != */* ]] || return 1
    for license_name in "${LICENSE_FILE_NAMES[@]}"; do
        [[ "$rel" == "$license_name" ]] && return 0
    done
    case "$rel" in
        LICENSE-*|COPYING-*|LICENCE-*)
            return 0
            ;;
    esac
    return 1
}

# Return 0 when rel is a root-level documentation file rather than an installable payload.
_is_root_doc_file() {
    local LC_ALL=C
    local rel="$1" lower
    [[ "$rel" != */* ]] || return 1
    lower="${rel,,}"
    case "$lower" in
        readme|readme.txt|changelog|changelog.txt|changes|changes.txt| \
        news|news.txt|authors|authors.txt|contributors|contributors.txt| \
        contributing|contributing.txt|install|install.txt|notice|notice.txt| \
        credits|credits.txt|thanks|thanks.txt|todo|todo.txt|history|history.txt| \
        hacking|hacking.txt|security|security.txt|maintainers|maintainers.txt| \
        code_of_conduct|code_of_conduct.txt|patents|patents.txt|bugs|bugs.txt| \
        faq|faq.txt|unlicense|unlicense.txt|copying.txt|licence.txt| \
        *.md|*.markdown|*.rst|*.adoc|*.asciidoc|*.org)
            return 0
            ;;
    esac
    return 1
}

# Return 0 when rel/path is a regular script file (by extension or shebang).
_is_script_payload_file() {
    local LC_ALL=C
    local rel="$1" path="$2" first_line=""
    case "$rel" in
        *.sh|*.bash|*.zsh|*.fish|*.ksh|*.py|*.pl|*.rb|*.js|*.mjs|*.cjs|*.lua|*.awk)
            return 0
            ;;
    esac
    [[ -r "$path" ]] || return 1
    IFS= read -r -n 256 first_line < "$path" || true
    first_line="${first_line%$'\r'}"
    [[ "$first_line" =~ ^#![[:space:]]*/ ]] && [[ -n "$(_shebang_program "$first_line")" ]]
}

# Return 0 when the project contains shipped payload files.
# mode=script checks only script files (by extension or shebang).
# mode=any also counts non-script regular payload files (configs, data, themes, systemd
# units, udev rules, completions) while skipping licenses, tests/docs, Makefiles, and
# root documentation files so metapackages and doc/license-only repos stay exempt.
_project_has_payload() {
    local -x LC_ALL=C
    local mode="${1:-any}" root="${2:-${PROJECT_ROOT:-}}" aur_dir="${3:-${AUR_DIR:-}}"
    [[ -n "$root" && -d "$root" ]] || return 1

    local abs_root abs_aur="" aur_rel=""
    abs_root="$(realpath -e -- "$root" 2>/dev/null || printf '%s' "$root")"
    abs_root="${abs_root%/}"
    if [[ -n "$aur_dir" ]]; then
        abs_aur="$(realpath -m -- "$aur_dir" 2>/dev/null || printf '%s' "$aur_dir")"
        abs_aur="${abs_aur%/}"
        if [[ "$abs_aur" == "$abs_root/"* ]]; then
            aur_rel="${abs_aur#"$abs_root"/}"
        fi
    fi

    local pr_decl="" set_filter_root=0
    pr_decl="$(declare -p PROJECT_ROOT 2>/dev/null || true)"
    if [[ "${PROJECT_ROOT:-}" != "$root" && ! "$pr_decl" =~ ^declare\ -[A-Za-z]*r[A-Za-z]*\  ]]; then
        set_filter_root=1
    fi

    local -a candidates=()
    mapfile -t candidates < <(
        if [[ "$(git -C "$root" rev-parse --is-inside-work-tree 2>/dev/null || true)" == true ]]; then
            aurgen_ls_files "$root" --cached --others --exclude-standard
        else
            local -a prune_args=(
                -name '.git' -o -name '.*' -o -path './aur'
                -o -path './build' -o -path './dist' -o -path './out'
                -o -path './target' -o -path './node_modules'
            )
            if [[ -n "$aur_rel" ]]; then
                prune_args+=(-o -path "./$aur_rel")
            fi
            (
                cd -- "$root" || exit 0
                find . -mindepth 1 -maxdepth 5 \( "${prune_args[@]}" \) -prune \
                    -o -type f -print 2>/dev/null || true
            ) | sed 's|^\./||'
        fi | if (( set_filter_root )); then
            PROJECT_ROOT="$root" filter_pkgbuild_sources
        else
            filter_pkgbuild_sources
        fi
    )

    (( ${#candidates[@]} )) || return 1

    local rel path
    for rel in "${candidates[@]}"; do
        [[ -n "$rel" ]] || continue
        case "$rel" in
            tests/*|test/*|doc/*|docs/*|Makefile|*/Makefile|makefile|*/makefile|GNUmakefile|*/GNUmakefile)
                continue
                ;;
        esac
        if [[ -n "$aur_rel" && ( "$rel" == "$aur_rel" || "$rel" == "$aur_rel/"* ) ]]; then
            continue
        fi
        path="${root%/}/$rel"
        [[ -f "$path" && ! -L "$path" ]] || continue
        if _is_script_payload_file "$rel" "$path"; then
            return 0
        fi
        if [[ "$mode" == any ]]; then
            if _is_project_license_file "$rel" || _is_root_doc_file "$rel"; then
                continue
            fi
            return 0
        fi
    done
    return 1
}

# Emit optional copy_tree() helper and package() function into PKGBUILD.0.
_pkgbuild0_emit_package() {
    # A Makefile install target owns the layout; copy rules would install the same files twice.
    # The Makefile that ./configure writes is taken to have one.
    local use_make_install=0
    if [[ "$BUILDSYS" == autotools ]] ||
        { [[ "$BUILDSYS" == make ]] && makefile_has_install_rule "$PROJECT_ROOT/Makefile"; }; then
        use_make_install=1
    fi

    # A dependency-only metapackage has no files to install.
    local require_payload=1
    case "$BUILDSYS" in
        none|unknown|make)
            if (( ! use_make_install )) && ! project_compiles "$PROJECT_ROOT" &&
                ! _project_has_payload any "$PROJECT_ROOT" "$AUR_DIR"; then
                require_payload=0
            fi
            ;;
    esac

    # Generate copy commands.
    # Destinations stay double-quoted so $pkgname still expands at package time.
    local dir_rule="" src_dir="" dest_dir="" permissions="" excludes="" pattern=""
    local -a exclude_array=() copy_rules=("$@") copy_sources=()
    local copy_calls=""
    (( use_make_install )) || for dir_rule in "${copy_rules[@]}"; do
        [[ -z "$dir_rule" ]] && continue
        IFS=':' read -r src_dir dest_dir permissions excludes <<< "$dir_rule"
        copy_sources+=("$src_dir")
        if ! _valid_copy_destination "$dest_dir" || [[ ! "$permissions" =~ ^[0-7]{3,4}$ ]]; then
            err "[gen-pkgbuild0] Unsafe copy rule for $src_dir: '$dest_dir:$permissions'"
            rm -f "$PKGBUILD0"
            return 1
        fi
        # A separate status check preserves errexit inside copy_tree when makepkg enables it.
        copy_calls+="$({
            printf '    copy_tree "%s" "%s" "%s"' "$src_dir" "$dest_dir" "$permissions"
            if [[ -n "$excludes" ]]; then
                exclude_array=()
                IFS=',' read -ra exclude_array <<< "$excludes"
                for pattern in "${exclude_array[@]}"; do
                    pattern="$(_yaml_trim "$pattern")"
                    [[ -z "$pattern" ]] && continue
                    printf ' %s' "$(pkgbuild_squote "$pattern")"
                done
            fi
        })"$'\n    copy_status=$?\n    (( copy_status == 0 )) || return "$copy_status"\n'
    done

    # Generate package() function based on build system.
    # copy_tree() is emitted only when a copy rule calls it.
    if [[ -n "$copy_calls" ]]; then
        cat >> "$PKGBUILD0" <<'EOF'
# Helper function to copy and rebase paths with optional exclusions
copy_tree() {
    local src="$1" destbase="$2" mode="$3"
    shift 3
    [[ -d "$src" ]] || return 0

    # Each `wait` ends the helper before the next file test: when both ask fakeroot at once, it prints
    # "libfakeroot internal error".
    local rel_src
    # realpath prints an absolute path for a source outside --relative-base.
    IFS= read -r -d '' rel_src < <(realpath -ez --relative-base="$project_root" -- "$src") || return 1
    wait "$!" 2>/dev/null || :
    if [[ "$rel_src" == /* ]]; then
        printf 'Copy source %s resolves outside the project to %s\n' "$src" "$rel_src" >&2
        return 1
    fi
    local abs_src="$project_root"
    if [[ "$rel_src" != . ]]; then
        abs_src="${project_root%/}/$rel_src"
    fi

    if [[ -z "${pkgdir:-}" ]]; then
        printf 'pkgdir is unset\n' >&2
        return 1
    fi
    if [[ ! -e "$pkgdir" && ! -L "$pkgdir" ]]; then
        mkdir -p -- "$pkgdir" || return 1
    fi
    local pkg_root
    IFS= read -r -d '' pkg_root < <(realpath -ez -- "$pkgdir") || return 1
    wait "$!" 2>/dev/null || :
    if [[ ! -d "$pkg_root" ]]; then
        printf 'Package root %s is not a directory\n' "$pkgdir" >&2
        return 1
    fi

    local -a files=()
    mapfile -d '' -t files < <(find "$abs_src" \( -type f -o -type l \) -print0) || return 0
    wait "$!" 2>/dev/null || :

    local file relpath exclude rest part cur dest link_target file_mode i last
    local -a parts=()
    for file in "${files[@]}"; do
        # find starts at $abs_src, so every name begins with it.
        relpath="${file#"${abs_src%/}/"}"
        for exclude in "$@"; do
            [[ "$relpath" == "$exclude"/* ]] && continue 2
        done
        # An executable rule installs programs, not the notes and leftovers beside them. Files in
        # a subdirectory are data that a program can need.
        if (( 8#$mode & 8#111 )); then
            case "$relpath" in
                .*) continue ;;
                */*) ;;
                README|README.*|*.md|*~|*.bak|*.orig|*.sw[op]) continue ;;
            esac
        fi
        rest="$destbase/$relpath"
        parts=()
        while [[ -n "$rest" ]]; do
            if [[ "$rest" == */* ]]; then
                part="${rest%%/*}"
                rest="${rest#*/}"
            else
                part="$rest"
                rest=""
            fi
            case "$part" in
                ''|.) continue ;;
                ..)
                    printf 'Copy destination %s/%s escapes pkgdir\n' "$destbase" "$relpath" >&2
                    return 1
                    ;;
            esac
            parts+=("$part")
        done
        if (( ${#parts[@]} == 0 )); then
            printf 'Copy destination %s/%s resolves to pkgdir\n' "$destbase" "$relpath" >&2
            return 1
        fi
        cur="$pkg_root"
        last=$(( ${#parts[@]} - 1 ))
        for (( i = 0; i < last; i++ )); do
            cur="${cur%/}/${parts[i]}"
            if [[ -L "$cur" ]]; then
                printf 'Copy destination %s/%s traverses symlink %s\n' "$destbase" "$relpath" "$cur" >&2
                return 1
            fi
            if [[ -e "$cur" ]]; then
                if [[ ! -d "$cur" ]]; then
                    printf 'Copy destination %s/%s has non-directory parent %s\n' "$destbase" "$relpath" "$cur" >&2
                    return 1
                fi
            else
                mkdir -m755 -- "$cur" || return 1
            fi
        done
        # Git keeps no empty directory, so a placeholder stands for its directory.
        [[ "${parts[last]}" != .gitkeep && "${parts[last]}" != .keep ]] || continue
        dest="${cur%/}/${parts[last]}"
        if [[ -L "$dest" || -d "$dest" ]]; then
            printf 'Copy destination %s/%s targets existing symlink or directory %s\n' "$destbase" "$relpath" "$dest" >&2
            return 1
        fi
        if [[ -L "$file" ]]; then
            IFS= read -r -d '' link_target < <(readlink -z -- "$file") || return 1
            wait "$!" 2>/dev/null || :
            ln -sT -- "$link_target" "$dest" || return 1
        else
            # A read-only rule leaves a helper program executable.
            file_mode="$mode"
            [[ "$mode" != 644 || ! -x "$file" ]] || file_mode=755
            install -m"$file_mode" -T -- "$file" "$dest" || return 1
        fi
    done
}
EOF
    fi
    # shellcheck disable=SC2016 # $srcdir is for makepkg
    printf '\npackage() {\n    [[ -n "${srcdir:-}" ]] || return 1\n%s || return 1\n' \
        "$(write_source_cd "$source_kind" "$archive_repo")" >> "$PKGBUILD0"
    cat >> "$PKGBUILD0" <<'EOF'
    local project_root src_root
    IFS= read -r -d '' project_root < <(realpath -ez .) || return 1
    wait "$!" 2>/dev/null || :
    IFS= read -r -d '' src_root < <(realpath -ez -- "$srcdir") || return 1
    wait "$!" 2>/dev/null || :
    if [[ "$project_root" != "$src_root" && "$project_root" != "${src_root%/}/"* ]]; then
        printf 'Source root %s resolves outside srcdir %s\n' "$project_root" "$src_root" >&2
        return 1
    fi
EOF
    # The loop installs the first existing name. When the license id came from a
    # later file (an earlier one is a pointer or another license), try that file first.
    # When no standard name exists, install every tracked LICENSE-*/COPYING-*/LICENCE-* file.
    local -a license_names=("${LICENSE_FILE_NAMES[@]}") pattern_licenses=()
    local license_name
    case "${LICENSE_FILE_DETECTED:-}" in
        LICENSE-*|COPYING-*|LICENCE-*) mapfile -t pattern_licenses < <(_project_pattern_license_files "$PROJECT_ROOT") ;;
    esac
    if (( ${#pattern_licenses[@]} )); then
        local -a quoted_licenses=()
        for license_name in "${pattern_licenses[@]}"; do
            if [[ "$license_name" =~ ^[A-Za-z0-9._+-]+$ ]]; then
                quoted_licenses+=("$license_name")
            else
                quoted_licenses+=("$(pkgbuild_squote "$license_name")")
            fi
        done
        # shellcheck disable=SC2016 # $name, $pkgdir and $pkgname are for makepkg
        printf '    # Install license file\n    for name in %s; do\n        if [[ -f "$name" ]]; then\n            install -Dm644 "$name" "$pkgdir/usr/share/licenses/$pkgname/$name" || return 1\n        fi\n    done\n' \
            "${quoted_licenses[*]}" >> "$PKGBUILD0"
    elif [[ -n "${LICENSE_FILE_DETECTED:-}" ]] || ! git -C "$PROJECT_ROOT" rev-parse --verify HEAD >/dev/null 2>&1; then
        if [[ -n "${LICENSE_FILE_DETECTED:-}" && "$LICENSE_FILE_DETECTED" != "${license_names[0]}" ]]; then
            license_names=("$LICENSE_FILE_DETECTED")
            for license_name in "${LICENSE_FILE_NAMES[@]}"; do
                [[ "$license_name" == "$LICENSE_FILE_DETECTED" ]] || license_names+=("$license_name")
            done
        fi
        # shellcheck disable=SC2016,SC2154 # $name and $pkgdir are for makepkg; LICENSE_FILE_NAMES from project-metadata.sh
        printf '    # Install license file\n    for name in %s; do\n        if [[ -f "$name" ]]; then\n            install -Dm644 "$name" "$pkgdir/usr/share/licenses/$pkgname/LICENSE" || return 1\n            break\n        fi\n    done\n' \
            "${license_names[*]}" >> "$PKGBUILD0"
    fi
    if [[ -n "$copy_calls" ]]; then
        cat >> "$PKGBUILD0" <<'EOF'

    # Copy sections based on configuration
    local copy_status
EOF
        printf '%s' "$copy_calls" >> "$PKGBUILD0"
    fi

    # Add build system specific installation
    case "$BUILDSYS" in
        cmake)
            cat >> "$PKGBUILD0" <<'EOB'
    # Install CMake build artifacts
    DESTDIR="$pkgdir" cmake --install build
EOB
            ;;
        make|autotools)
            # Makefiles default PREFIX to /usr/local. Arch packages install under
            # /usr, with install_vars appended. No install target means the
            # copy_tree rules above are the install step; make is not run to
            # discover the target (see makefile_has_install_rule). An Autotools
            # Makefile already has its prefix from ./configure.
            if (( use_make_install )); then
                # shellcheck disable=SC2016 # $pkgdir is for makepkg, not this shell
                local make_install='make DESTDIR="$pkgdir" install'
                if [[ "$BUILDSYS" == make ]]; then
                    make_install="make install DESTDIR=\"\$pkgdir\" $(makefile_prefix_vars "$PROJECT_ROOT/Makefile")"
                fi
                local install_var
                for install_var in "${PKG_INSTALL_VARS[@]}"; do
                    if [[ ! "$install_var" =~ ^[A-Za-z_][A-Za-z0-9_]*=[A-Za-z0-9._/+-]+$ ]]; then
                        err "[gen-pkgbuild0] Unsafe install variable: '$install_var'"
                        rm -f "$PKGBUILD0"
                        return 1
                    fi
                    [[ " $make_install " == *" $install_var "* ]] || make_install+=" $install_var"
                done
                printf '    # Install Make build artifacts\n    %s\n' "$make_install" >> "$PKGBUILD0"
            fi
            ;;
        python-pep517)
            cat >> "$PKGBUILD0" <<'EOB'
    # Install Python PEP 517 package
    python -m installer --destdir="$pkgdir" dist/*.whl
EOB
            ;;
        python)
            cat >> "$PKGBUILD0" <<'EOB'
    # Install Python package
    python setup.py install --root="$pkgdir" --optimize=1 --skip-build
EOB
            ;;
        node)
            printf '    local workspace_count tarball pack_dir\n    local -a pack_target=()\n' >> "$PKGBUILD0"
            write_node_workspace_count >> "$PKGBUILD0"
            # The tarball is packed outside $pkgdir: a staged file or symlink of
            # the same name must not be overwritten, written through or removed.
            cat >> "$PKGBUILD0" <<'EOB'
    if (( workspace_count > 1 )); then
        pack_target=("$PWD")
    fi
    # A global install cannot resolve the links npm created for local dependencies.
    node -e '
        const fs = require("fs")
        const pkg = require("./package.json")
        const bundled = pkg.bundleDependencies ?? pkg.bundledDependencies
        if (!pkg.workspaces || bundled === true) process.exit(0)
        const linked = Object.keys({...pkg.dependencies, ...pkg.optionalDependencies})
            .filter(name => fs.lstatSync("node_modules/" + name, {throwIfNoEntry: false})?.isSymbolicLink())
        if (linked.length) {
            pkg.bundleDependencies = [...new Set([...(bundled || []), ...linked])]
            fs.writeFileSync("package.json", JSON.stringify(pkg, null, 2) + "\n")
        }
    ' || return 1
    # npm leaves out what a .gitignore lists, such as the build output, unless an .npmignore is beside it.
    find . -name node_modules -prune -o -name .gitignore -exec rm -f -- {} + || return 1
    pack_dir=$(mktemp -d -- "$srcdir/.aurgen-npm-pack.XXXXXX") || return 1
    tarball=$(npm pack "${pack_target[@]}" --pack-destination "$pack_dir" --no-json --foreground-scripts=false) ||
        { rm -rf -- "$pack_dir"; return 1; }
    if [[ "$tarball" != *.tgz || "$tarball" == */* || "$tarball" == *$'\n'* || ! -f "$pack_dir/$tarball" ]]; then
        echo "Expected npm pack to produce a single tarball in $pack_dir" >&2
        rm -rf -- "$pack_dir"
        return 1
    fi
    npm install -g --prefix "$pkgdir/usr" "$pack_dir/$tarball" || { rm -rf -- "$pack_dir"; return 1; }
    rm -rf -- "$pack_dir"
EOB
            ;;
        rust)
            cat >> "$PKGBUILD0" <<'EOB'
    local executable
    executable=$(<"$srcdir/.aurgen-cargo-executable") || return 1
    install -Dm755 "$executable" "$pkgdir/usr/bin/${pkgname%-git}" || return 1
EOB
            ;;
        go)
            cat >> "$PKGBUILD0" <<'EOB'
    # Install Go binary
    install -Dm755 "${pkgname%-git}" "$pkgdir/usr/bin/${pkgname%-git}"
EOB
            ;;
        meson)
            cat >> "$PKGBUILD0" <<'EOB'
    # Install Meson build artifacts
    DESTDIR="$pkgdir" meson install -C build
EOB
            ;;
        none) ;;
        *)
            # pkgbuild0_refuse_placeholder finds this template by its first comment line.
            cat >> "$PKGBUILD0" <<'EOB'
    # Add your installation steps here
    # Example:
    # install -Dm755 $pkgname "$pkgdir/usr/bin/$pkgname"
    # install -Dm644 README.md "$pkgdir/usr/share/doc/$pkgname/README.md"
    :
EOB
            ;;
    esac

    # post_package is shell code, written like a custom check command.
    if (( ${#PKG_POST_PACKAGE[@]} )); then
        local post_line
        for post_line in "${PKG_POST_PACKAGE[@]}"; do
            printf '    %s\n' "$post_line" >> "$PKGBUILD0"
        done
    fi

    if (( require_payload )); then
        local payload_msg
        payload_msg="No package payload was installed outside usr/share/licenses/. Check the copy rule sources (${copy_sources[*]:-none}) or package.post_package in aurgen.install.yaml."
        if [[ "$BUILDSYS" == make && "$use_make_install" == 0 ]]; then
            payload_msg+=" The Makefile has no install rule. Add an install target."
        elif [[ "$BUILDSYS" == cmake ]]; then
            payload_msg+=" Check the install() rules in CMakeLists.txt."
        fi
        cat >> "$PKGBUILD0" <<'EOB'
    local _aurgen_post_status=$?
    (( _aurgen_post_status == 0 )) || return "$_aurgen_post_status"
    local _aurgen_pkg_root="" _aurgen_staged="" _aurgen_rel="" _aurgen_has_payload=0
    local _aurgen_license_dir="usr/share/licenses"
    if [[ -n "${pkgdir:-}" && -d "$pkgdir" ]]; then
        IFS= read -r -d '' _aurgen_pkg_root < <(realpath -ez -- "$pkgdir") || return 1
        wait "$!" 2>/dev/null || :
        while IFS= read -r -d '' _aurgen_staged; do
            if (( ! _aurgen_has_payload )); then
                _aurgen_rel="${_aurgen_staged#"${_aurgen_pkg_root%/}/"}"
                if [[ "$_aurgen_rel" != "$_aurgen_license_dir" && "$_aurgen_rel" != "${_aurgen_license_dir}/"* ]]; then
                    _aurgen_has_payload=1
                fi
            fi
        done < <(find "$_aurgen_pkg_root" \( -type f -o -type l \) -print0)
    fi
    if (( ! _aurgen_has_payload )); then
EOB
        printf '        echo %s >&2\n        return 1\n    fi\n' "$(pkgbuild_squote "$payload_msg")" >> "$PKGBUILD0"
    fi

    cat >> "$PKGBUILD0" <<'EOF'
}
EOF
}

# Fail a real aur or git run whose generated template still has the placeholder install steps
# of a compiled project: the published package would hold only its license. Dry runs, stamp-less
# hand-written templates and projects without compiled sources (metapackages) pass.
# doctor's Build system check predicts this refusal: keep the two in step.
# Usage: pkgbuild0_refuse_placeholder <mode>
pkgbuild0_refuse_placeholder() {
    (( ! ${dry_run:-0} )) || return 0
    [[ -f "${PKGBUILD0%/*}/.PKGBUILD.0.stamp" ]] || return 0
    (( ! ${#PKG_POST_PACKAGE[@]} )) || return 0
    grep -Fxq '    # Add your installation steps here' "$PKGBUILD0" || return 0
    project_compiles "$PROJECT_ROOT" || return 0
    err "[$1] No build system was detected for this compiled project, so package() in PKGBUILD.0 has only placeholder install steps. Set package.build (compile) and package.post_package (install) in aurgen.install.yaml, or write PKGBUILD.0 by hand and delete aur/.PKGBUILD.0.stamp."
    return 1
}

# Replace .PKGBUILD.0.stamp via a fresh sibling so links never route writes outside.
_aurgen_write_pkgbuild0_stamp() {
    local dir="$1" mode="${2:-current}" dest staged stamp_cfg="" stamp_hdr=""
    [[ -n "$dir" ]] || return 1
    dest="${dir%/}/.PKGBUILD.0.stamp"
    if [[ "$mode" != empty && -n "${AUR_DIR:-}" && "$dir" != "$AUR_DIR" ]]; then
        if [[ -z "${AURGEN_CONFIG_FILE:-}" && ! -f "$AUR_DIR/aurgen.install.yaml" && -f "$dir/aurgen.install.yaml" ]]; then
            stamp_cfg="$dir/aurgen.install.yaml"
        fi
        if [[ ! -f "$AUR_DIR/PKGBUILD.HEADER" && -f "$dir/PKGBUILD.HEADER" ]]; then
            stamp_hdr="$dir/PKGBUILD.HEADER"
        fi
    fi
    staged=$(mktemp -- "${dir%/}/.PKGBUILD.0.stamp.XXXXXX") || return 1
    if [[ "$mode" != empty ]]; then
        if ! pkgbuild0_input_stamp "$stamp_cfg" "$stamp_hdr" >| "$staged"; then
            rm -f -- "$staged"
            return 1
        fi
    fi
    if ! mv -fT -- "$staged" "$dest"; then
        rm -f -- "$staged"
        return 1
    fi
}

gen_pkgbuild0() {
    local -x LC_ALL=C
    _pkgbuild0_validate_owner || return 1
    _check_install_var_keys "${PKG_INSTALL_VARS[@]}" || return 1
    generate_gitattributes_from_filter || return 1
    _pkgbuild0_write_template
}

_pkgbuild0_write_template() {
    local template_dir="${1:-}" template_backup="${2:-}"
    _pkgbuild0_validate_owner || return 1
    if [[ -z "$template_dir" ]]; then
        template_dir="$AUR_DIR"
        if (( ${dry_run:-0} == 1 )) && [[ -n "${OUT_DIR:-}" && "$OUT_DIR" != "$AUR_DIR" ]]; then
            template_dir="$OUT_DIR"
        fi
    fi
    mkdir -p "$template_dir"

    # Generate default configuration file if it doesn't exist
    if [[ -z "${AURGEN_CONFIG_FILE:-}" && ! -f "$AUR_DIR/aurgen.install.yaml" && ! -f "$template_dir/aurgen.install.yaml" ]]; then
        generate_default_config "$template_dir/aurgen.install.yaml" || return 1
    fi

    # Generate example configuration file if it doesn't exist
    if [[ ! -f "$AUR_DIR/aurgen.install.yaml.example" && ! -f "$template_dir/aurgen.install.yaml.example" ]]; then
        generate_example_config "$template_dir/aurgen.install.yaml.example" || return 1
    fi

    # The metadata below refills GH_USER from origin; keep the caller's override for source=.
    local caller_gh_user="${GH_USER:-}"
    local PKGBUILD0 GH_USER GH_REPO PKGVER PKGREL DESC LICENSE LICENSE_FILE_DETECTED BUILDSYS
    local MAKEDEPENDS RUNTIME_DEPENDS USER_NAME GH_USER_EMAIL
    local source_kind archive_repo source_tag="v\$pkgver"
    local -a scan_lines=() SOURCE_FILES=()

    if [[ "$template_dir" != "$AUR_DIR" ]]; then
        PKGBUILD0="$template_dir/PKGBUILD.0"
    else
        PKGBUILD0="${PKGBUILD0:-$AUR_DIR/PKGBUILD.0}"
    fi

    local install_config
    install_config=$(get_copy_directories --install-vars) || return 1
    local -a PKG_INSTALL_VARS=() copy_rules=()
    {
        IFS=' ' read -ra PKG_INSTALL_VARS
        mapfile -t copy_rules
    } <<< "$install_config"
    # The configuration file keeps the destination that fitted when it was written.
    local rule tree dest fitting
    for rule in "${copy_rules[@]}"; do
        IFS=: read -r tree dest _ <<< "$rule"
        [[ "$tree:$dest" == @(lib:usr/lib|etc:etc|share:usr/share)/\$pkgname ]] || continue
        fitting=$(_default_copy_destination "$tree")
        [[ "$fitting" == "$dest" ]] ||
            warn "[gen-pkgbuild0] $tree/ mirrors the system tree now, but the configuration still installs it below $dest. Set its destination to $fitting." >&2
    done

    _pkgbuild0_resolve_metadata || return 1
    local gh_repo_url="https://github.com/${GH_USER:-}/${REPO_NAME:-$PKGNAME}"

    local -a outputs=(PKGBUILD.0)
    if ! pkgbuild0_has_configured_install && (( ${#scan_lines[@]} > 1 || ${PKG_INSTALL_MESSAGES:-0} )); then
        _pkgbuild0_check_hook "$template_dir" || return 1
        outputs+=("$PKGNAME.install")
    fi

    if [[ -n "$template_backup" ]]; then
        aurgen_keep_changed "$template_dir" template "$template_dir/" "$template_backup" PKGBUILD.0 || return 1
        _aurgen_replace_file_from "$PKGBUILD0" "$template_dir/$template_backup" || return 1
        outputs+=("$template_backup")
    fi
    # An interrupted write must never look like a hand-written template.
    _aurgen_write_pkgbuild0_stamp "$template_dir" empty || return 1
    _pkgbuild0_emit_header || return 1
    _pkgbuild0_emit_depends_and_sources || return 1
    _pkgbuild0_emit_build_and_check || return 1
    _pkgbuild0_emit_package "${copy_rules[@]}" || return 1

    if [[ "$BUILDSYS" == "none" ]]; then
        log "${GREEN:-}[gen-pkgbuild0] Generated $PKGBUILD0 for $PKGNAME (no-build project)${RESET:-}"
    else
        log "${GREEN:-}[gen-pkgbuild0] Generated $PKGBUILD0 for $PKGNAME ($BUILDSYS)${RESET:-}"
    fi
    aurgen_record_outputs "$template_dir" template "${outputs[@]}" || return 1
    # The stamp records the caller's owner override, as the next run's check sees it.
    GH_USER="$caller_gh_user" _aurgen_write_pkgbuild0_stamp "$template_dir" || return 1
}
