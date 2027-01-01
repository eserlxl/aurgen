#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# AURGen helpers library: error handling, logging, prompts, validation, and utility functions

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

# --- Error and Logging Helpers ---
# Set color_enabled=1 by default if not set
: "${color_enabled:=1}"
err() {
    # Print error message in red to stderr; the message is printed literally, so
    # backslashes in paths and printf %q-quoted commands are kept.
    printf '%b[ERROR] %s%b\n' "${RED:-}" "$*" "${RESET:-}" >&2
}
init_error_trap() {
    set -E
    set -o errtrace
    trap 'if (( ${DEBUG_LEVEL:-0} > 0 )); then err "[FATAL] ${BASH_SOURCE[0]}:$LINENO: $BASH_COMMAND"; else err "[FATAL] ${BASH_SOURCE[0]}:$LINENO: $BASH_COMMAND"; exit 1; fi' ERR
}
warn() {
    if (( ${AURGEN_JSON:-0} )); then
        (( color_enabled )) && printf '%b%s%b\n' "${YELLOW:-}" "$*" "${RESET:-}" >&2 || printf '%s\n' "$*" >&2
    else
        (( color_enabled )) && printf '%b%s%b\n' "${YELLOW:-}" "$*" "${RESET:-}" || printf '%s\n' "$*"
    fi
}
log() {
    # The message is printed literally: backslashes are not interpreted as escapes.
    if (( ${AURGEN_JSON:-0} )); then
        printf '%s\n' "$*" >&2
    else
        printf '%s\n' "$*"
    fi
}
debug() {
    if (( ${DEBUG_LEVEL:-0} > 0 )); then
        if (( ${AURGEN_JSON:-0} )); then
            (( color_enabled )) && printf '%b[DEBUG] %s%b\n' "${CYAN:-}" "$*" "${RESET:-}" >&2 || printf '[DEBUG] %s\n' "$*" >&2
        else
            (( color_enabled )) && printf '%b[DEBUG] %s%b\n' "${CYAN:-}" "$*" "${RESET:-}" || printf '[DEBUG] %s\n' "$*"
        fi
    fi
}

# Fill <array> with the NUL-terminated records a command prints, and return 1 with an empty
# array when the command fails. mapfile does not report the command's status, and waiting for
# a process substitution can fail with 127 although it succeeded, so the status travels as
# the last record. Only that one is read as the status; equal records before it are data.
# Usage: aurgen_read_records <array> <command> [arg ...]
aurgen_read_records() {
    local -n _aurgen_records_out="$1"
    shift
    _aurgen_records_out=()
    mapfile -d '' -t _aurgen_records_out < <(
        if "$@"; then printf 'ok\0'; else printf 'failed\0'; fi
    )
    local _aurgen_records_last=$(( ${#_aurgen_records_out[@]} - 1 ))
    if (( _aurgen_records_last < 0 )) || [[ "${_aurgen_records_out[_aurgen_records_last]}" != ok ]]; then
        _aurgen_records_out=()
        return 1
    fi
    unset "_aurgen_records_out[$_aurgen_records_last]"
}

# Stage on the same filesystem, outside the recovery directory when making a backup.
_aurgen_replace_file_from() {
    local src="$1" dest="$2" dir='.' name="$2" staged
    [[ -n "$dest" ]] || return 1
    if [[ "$dest" == */* ]]; then
        dir="${dest%/*}"
        name="${dest##*/}"
        [[ -n "$dir" ]] || dir='/'
    fi
    [[ -n "$name" && "$name" != . && "$name" != .. ]] || return 1
    staged=$(mktemp -- "${3:-${dir%/}}/.${name#.}.XXXXXX") || return 1
    if ! cp -pT -- "$src" "$staged" || ! mv -fT -- "$staged" "$dest"; then
        rm -f -- "$staged"
        return 1
    fi
}

# Never rotate a saved copy. Reuse an identical one on a retry.
aurgen_keep_copy() {
    local src="$1" dest="$2" n=0
    [[ -f "$src" || -L "$src" ]] || return 1
    while [[ -e "$dest" || -L "$dest" ]]; do
        if [[ -f "$dest" && ! -L "$dest" && ! -L "$src" ]] && cmp -s -- "$src" "$dest"; then
            printf '%s\n' "${dest##*/}"
            return 0
        fi
        n=$((n + 1))
        dest="$2.$n"
    done
    if [[ -f "$src" ]]; then
        cp -pT -- "$src" "$dest" || return 1
    else
        cp -pPT -- "$src" "$dest" || return 1
    fi
    printf '%s\n' "${dest##*/}"
}

# The first line holds the tag and the checksum of the remaining lines.
aurgen_checksum_matches() {
    local file="$1" tag="$2" first sum
    [[ -f "$file" && ! -L "$file" ]] || return 1
    IFS= read -r first < "$file" || return 1
    [[ "$first" == "$tag "* ]] || return 1
    sum=$(tail -n +2 -- "$file" | sha256sum) || return 1
    [[ "${first#"$tag "}" == "${sum%% *}" ]]
}

# A name alone cannot distinguish generated files from local edits.
aurgen_record_outputs() (
    cd -- "$1" || return 1
    local record=".aurgen-$2.sha256" staged hashes sum
    shift 2
    if [[ -e "$record" || -L "$record" ]] && ! aurgen_checksum_matches "$record" '# aurgen outputs'; then
        warn "[aurgen] Leaving $PWD/$record untouched. Unrecognized outputs will be saved."
        return 0
    fi
    hashes=$(sha256sum -- "$@") || return 1
    sum=$(sha256sum <<< "$hashes") || return 1
    staged=$(mktemp -- "$record.XXXXXX") || return 1
    if ! printf '# aurgen outputs %s\n%s\n' "${sum%% *}" "$hashes" >| "$staged" ||
        ! mv -fT -- "$staged" "$record"; then
        rm -f -- "$staged"
        return 1
    fi
)

aurgen_keep_changed() {
    local dir="$1" record="$1/.aurgen-$2.sha256" prefix="$3" name sum saved
    shift 3
    aurgen_checksum_matches "$record" '# aurgen outputs' || record=""
    for name in "$@"; do
        [[ -e "$dir/$name" || -L "$dir/$name" ]] || continue
        if [[ -n "$record" && -f "$dir/$name" && ! -L "$dir/$name" ]] &&
            sum=$(cd -- "$dir" && sha256sum -- "$name") && grep -Fxq -- "$sum" "$record"; then
            continue
        fi
        if ! saved=$(aurgen_keep_copy "$dir/$name" "$prefix${name#.}.saved"); then
            err "[aurgen] Cannot save $dir/$name. Move it aside before retrying."
            return 1
        fi
        warn "[aurgen] Saved $dir/$name as ${prefix%/*}/$saved."
    done
}

# --- Tool Hint and Requirement Helpers ---
hint() {
    local tool="$1"
    local mode="${2:-}"
    
    # Try to get package from comprehensive tool mapping first
    local package
    if command -v map_tool_to_package >/dev/null 2>&1; then
        package=$(map_tool_to_package "$tool")
    fi
    
    # Fallback to PKG_HINT if available and mapping didn't find anything useful
    if [[ -z "$package" || "$package" == "$tool" ]]; then
        if declare -p PKG_HINT >/dev/null 2>&1 && [[ -v "PKG_HINT[$tool]" ]]; then
            package="${PKG_HINT[$tool]}"
        fi
    fi
    
    # Under --json stdout carries only the JSON document, as for log and warn.
    local hint_fd=1
    (( ${AURGEN_JSON:-0} )) && hint_fd=2
    # Provide mode-specific context
    local mode_context=""
    case "$mode" in
        local)
            mode_context=" (required for local package building and testing)"
            ;;
        aur)
            mode_context=" (required for AUR package creation and signing)"
            ;;
        git)
            mode_context=" (required for AUR git package creation)"
            ;;
        lint)
            mode_context=" (required for code linting and validation)"
            ;;
        golden)
            mode_context=" (required for golden file generation)"
            ;;
    esac
    
    # Generate installation hint with colors
    if [[ -n "$package" && "$package" != "$tool" ]]; then
        if (( color_enabled )); then
            printf '%b[AURGen] Hint: Install %b%s%b with: %bsudo pacman -S %s%b%s%b%b\n' \
                "${YELLOW:-}" "${CYAN:-}" "$tool" "${YELLOW:-}" "${GREEN:-}" "$package" "${YELLOW:-}" "${SILVER:-}" "$mode_context" "${RESET:-}" >&"$hint_fd"
        else
            warn "[AURGen] Hint: Install '$tool' with: sudo pacman -S $package$mode_context"
        fi
    else
        # Try to provide a more helpful message based on common patterns
        local suggestion=""
        case "$tool" in
            getopt)
                suggestion=" (GNU getopt from util-linux package)"
                ;;
            updpkgsums)
                suggestion=" (from pacman-contrib package)"
                ;;
            makepkg)
                suggestion=" (from base-devel package group)"
                ;;
            gpg)
                suggestion=" (from gnupg package)"
                ;;
            gh)
                suggestion=" (from github-cli package)"
                ;;
            shellcheck)
                suggestion=" (from shellcheck package)"
                ;;
            jq)
                suggestion=" (from jq package)"
                ;;
            curl)
                suggestion=" (from curl package)"
                ;;
            *)
                suggestion=" (package name may be the same as tool name)"
                ;;
        esac
        if (( color_enabled )); then
            printf '%b[AURGen] Hint: Install %b%s%b%s%s%b\n' \
                "${YELLOW:-}" "${CYAN:-}" "$tool" "${YELLOW:-}" "${SILVER:-}" "$suggestion$mode_context" "${RESET:-}" >&"$hint_fd"
        else
            warn "[AURGen] Hint: Install '$tool'$suggestion$mode_context"
        fi
    fi
}

# Clean can unlink a lock after a contender opens it but before it acquires it.
aurgen_lock_output() {
    local fd="$1" path="$2"
    flock -n "$fd" && [[ "$path" -ef "/proc/self/fd/$fd" ]]
}

aurgen_is_git_root() {
    [[ -e "$1/.git" || -L "$1/.git" || ( -f "$1/HEAD" && -d "$1/objects" && -d "$1/refs" ) ]]
}

# Resolve missing output directories too, so initialization can check them before mkdir.
aurgen_validate_output_dirs() {
    local project published dir resolved
    project=$(realpath -e -- "$PROJECT_ROOT") || return 1
    published=$(realpath -m -- "$AUR_DIR") || return 1
    if [[ -L "$AUR_DIR" || "$published" != "${project%/}/aur" || ( -e "$AUR_DIR" && ! -d "$AUR_DIR" ) ]]; then
        err "[aurgen] Unsafe published output directory '$AUR_DIR'. Expected a non-symlink directory at '${project%/}/aur'."
        return 1
    fi
    for dir in "$AUR_DIR" "$@"; do
        if aurgen_is_git_root "$dir"; then
            err "[aurgen] Refusing to use the Git repository at '$dir' as an output directory."
            return 1
        fi
        [[ "$dir" == "$AUR_DIR" ]] && continue
        resolved=$(realpath -m -- "$dir") || return 1
        if [[ -L "$dir" || "$resolved" != "$published/"* || ( -e "$dir" && ! -d "$dir" ) ]]; then
            err "[aurgen] Unsafe scratch output directory '$dir'. Expected a non-symlink directory below '$AUR_DIR'."
            return 1
        fi
    done
    # A cloned project can bring a link to any file, and a new file is written through one to a missing file.
    while IFS= read -r -d '' dir; do
        resolved=$(realpath -m -- "$dir") && [[ "$resolved" == "${project%/}/"* ]] && continue
        err "[aurgen] '$dir' is a link to a missing file out of the project. Remove it."
        return 1
    done < <(find "$AUR_DIR" "$@" -maxdepth 1 -xtype l -print0 2>/dev/null || :)
}

require() {
    local missing=()
    local mode="${AURGEN_MODE:-}"
    
    for tool in "$@"; do
        if ! command -v "$tool" > /dev/null 2>>"$AURGEN_ERROR_LOG"; then
            missing+=("$tool")
        fi
    done
    
    if (( ${#missing[@]} )); then
        if (( color_enabled )); then
            printf '%bMissing required tool(s) for %b%s%b mode: %b%s%b\n' \
                "${RED:-}" "${CYAN:-}" "$mode" "${RED:-}" "${CYAN:-}" "${missing[*]}" "${RESET:-}" >&2
            printf '%b\n' "${RED:-}" >&2
        else
            err "Missing required tool(s) for '$mode' mode: ${missing[*]}"
            err ""
        fi
        
        for tool in "${missing[@]}"; do
            hint "$tool" "$mode"
        done
        
        if (( color_enabled )); then
            printf '%b\n' "${RED:-}" >&2
            printf '%bPlease install the missing tools and try again.%b\n' "${RED:-}" "${RESET:-}" >&2
            printf '%bFor more information, see the documentation at %b%s%b\n' "${RED:-}" "${CYAN:-}" "doc/AUR.md (installed as /usr/share/doc/aurgen/AUR.md)" "${RESET:-}" >&2
        else
            err ""
            err "Please install the missing tools and try again."
            err "For more information, see the documentation at doc/AUR.md (installed as /usr/share/doc/aurgen/AUR.md)"
        fi
        return 1
    fi
}

# --- Prompt and Validation Helpers ---
prompt() {
    local msg="$1"; local __resultvar="$2"; local default="${3-}"; local input
    if have_tty; then
        read -r -p "$msg" input
        if [[ -z "$input" && -n "$default" ]]; then
            input="$default"
        fi
        printf -v "$__resultvar" '%s' "$input"
    else
        printf -v "$__resultvar" '%s' "$default"
    fi
}
have_tty() {
    [[ "${AURGEN_NON_INTERACTIVE:-0}" != "1" && -t 0 ]]
}

# Escape a string for embedding inside JSON double quotes.
_aurgen_json_escape() {
    local LC_ALL=C s="$1" control escaped
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\b'/\\b}
    s=${s//$'\f'/\\f}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    # Use Unicode escapes for the remaining control bytes.
    while [[ $s =~ [$'\x01'-$'\x1f'] ]]; do
        control=${BASH_REMATCH[0]}
        printf -v escaped '\\u%04x' "'$control"
        s=${s//"$control"/"$escaped"}
    done
    printf '%s' "$s"
}

# Emit a JSON double-quoted escaped string, or null when empty/unset.
_aurgen_json_nullable_string() {
    local val="${1-}"
    if [[ -n "$val" ]]; then
        printf '"%s"' "$(_aurgen_json_escape "$val")"
    else
        printf 'null'
    fi
}
# --- Usage and Help ---
help() {
    usage
    printf '\n'
    printf 'If a required tool is missing, a hint will be printed with an installation suggestion (e.g., pacman -S pacman-contrib for updpkgsums).\n'
    printf '\n'
    printf 'The lint mode runs shellcheck and bash -n on the project'\''s bash files (aur/ is skipped).\n'
    printf '\n'
    printf 'First run: start with aurgen doctor, then follow the Next: line each step prints:\n'
    printf '  config init (or config import beside an existing aur/PKGBUILD) -> -d local -> local -> aur -> aur-init -> aur-deploy\n'
}

# --- PKGBUILD and Install Helpers ---
# Shared AWK helper stripping quoted spans, escapes, and unquoted trailing comments (requires -v sq="'").
# shellcheck disable=SC2034 # Used across sourced library modules
_AWK_PKGBUILD_UNQUOTED='
    function unquoted(s,    i, n, c, out, prev) {
        out = ""; prev = ""; n = length(s)
        for (i = 1; i <= n; i++) {
            c = substr(s, i, 1)
            if (c == sq) {
                for (i++; i <= n && substr(s, i, 1) != sq; i++) {}
                out = out "_"; prev = "_"; continue
            }
            if (c == "\"") {
                for (i++; i <= n; i++) {
                    c = substr(s, i, 1)
                    if (c == "\\") { i++; continue }
                    if (c == "\"") break
                }
                out = out "_"; prev = "_"; continue
            }
            if (c == "\\") { i++; out = out "_"; prev = "_"; continue }
            if (c == "#" && (prev == "" || prev ~ /[[:space:]()]/)) break
            out = out c; prev = c
        }
        return out
    }
'

# Shared AWK helpers matching the header line of a makepkg function, written name() or name ().
# RLENGTH is then the length of the header through its closing parenthesis.
# shellcheck disable=SC2034 # Used across sourced library modules
_AWK_PKGBUILD_HEADERS='
    # A phase, including the package_<name>() of a split package.
    function phase_header(s) {
        return match(s, /^(prepare|build|check|package(_[^[:space:]()]+)?)[[:space:]]*\([[:space:]]*\)/)
    }
    # A phase or pkgver().
    function makepkg_header(s) {
        return phase_header(s) || match(s, /^pkgver[[:space:]]*\([[:space:]]*\)/)
    }
'

set_signature_ext() {
    if [[ ${ascii_armor:-0} -eq 1 ]]; then
        SIGNATURE_EXT=".asc"
        GPG_ARMOR_OPT="--armor"
    else
        SIGNATURE_EXT=".sig"
        GPG_ARMOR_OPT=""
    fi
    export SIGNATURE_EXT
    export GPG_ARMOR_OPT
}

version_tag_name() {
    if git -C "$PROJECT_ROOT" show-ref --verify --quiet "refs/tags/v${PKGVER}"; then
        printf 'v%s\n' "$PKGVER"
    elif git -C "$PROJECT_ROOT" show-ref --verify --quiet "refs/tags/${PKGVER}"; then
        printf '%s\n' "$PKGVER"
    else
        printf 'v%s\n' "$PKGVER"
    fi
}

# True when <v1> and <v2> are valid makepkg pkgver strings and vercmp ranks <v1> newer.
aurgen_pkgver_newer() {
    local LC_ALL=C v1="$1" v2="$2" cmp=""
    [[ "$v1" =~ ^[A-Za-z0-9._+]+$ && "$v2" =~ ^[A-Za-z0-9._+]+$ ]] || return 1
    cmp=$(vercmp "$v1" "$v2" 2>/dev/null) || return 1
    [[ "$cmp" =~ ^-?[0-9]+$ ]] && (( cmp > 0 ))
}

# GitHub user and organization names allow ASCII letters, digits and inner hyphens.
aurgen_valid_github_owner() {
    local LC_ALL=C
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]]
}

# Package metadata needs a plain repository path. Remote helpers own their address syntax.
aurgen_remote_has_plain_path() {
    [[ "$1" != *[?#]* && ! "$1" =~ ^[[:alnum:]+._-]+:: ]]
}

# The host must be github.com itself, optionally with its www or ssh subdomain.
aurgen_is_github_remote() {
    local LC_ALL=C
    local github_remote_re='^([[:alnum:]+.-]+://([^/@]+@)?|[^/:@]+@)?((www|ssh)\.)?github\.com[:/][^/]+/[^/]+$'
    aurgen_remote_has_plain_path "$1" && [[ "$1" =~ $github_remote_re ]]
}

# Format a Git remote for diagnostics. An opaque helper address has no display URL.
aurgen_display_remote_url() {
    local url="${1%%[?#]*}" helper=""
    # A transport can embed another scheme in its address instead of using helper::url.
    [[ "$url" != *://*://* ]] || return 0
    if ! aurgen_remote_has_plain_path "$url"; then
        helper="${url%%::*}::"
        url="${url#*::}"
        # A helper can take a nested URI or arbitrary arguments, including credentials.
        local nested_uri='^[[:alnum:]+.-]+://([^/[:space:]]*@)?([[:alnum:]._-]+|\[[[:xdigit:]:.]+\])(:[0-9]+)?(/[^[:space:]]*)?$'
        [[ "$url" =~ $nested_uri ]] || return 0
    fi
    local uri_with_user='^([[:alnum:]+.-]+://)[^/?#]*@(.*)$'
    local scp_with_user='^[^/:]+@([^/:]+[:/].*)$'
    if [[ "$url" =~ $uri_with_user ]]; then
        url="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
    elif [[ "$url" =~ $scp_with_user ]]; then
        url="${BASH_REMATCH[1]}"
    elif [[ "$url" =~ ^[^/:]+:[^/]*@ ]]; then
        # A password before an scp-style host is ambiguous with part of its path.
        return 0
    fi
    printf '%s%s\n' "$helper" "$url"
}

# Drop the userinfo, which can hold a password or token, from a scheme URL.
_import_public_url() {
    local LC_ALL=C url="$1"
    if [[ "$url" =~ ^([A-Za-z][A-Za-z0-9+.-]*://)[^/]*@(.*)$ ]]; then
        url="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
    fi
    printf '%s\n' "$url"
}

# Print the credential-free remote.origin.url of the checkout that the Git
# command "$@" addresses. Tracing stays off while the raw value is in scope,
# so a DEBUG_LEVEL=2 run never writes the host's token to stderr. Shared by
# config import and aur-status.
_import_origin_url() {
    { local restore=""; [[ "$-" != *x* ]] || restore=1; set +x; } 2>/dev/null
    local value status=0
    if value="$("$@" config --get remote.origin.url 2>/dev/null)"; then
        _import_public_url "$value"
    else
        status=1
    fi
    [[ -z "$restore" ]] || set -x
    return "$status"
}

aurgen_ls_files() {
    local root="$1"
    shift
    # -z gives raw names: quotePath=off still C-quotes names with a quote, backslash or control byte.
    # A name containing a newline cannot be one line, so it is dropped rather than split.
    git -C "$root" ls-files -z "$@" | perl -0ne 'chomp; print "$_\n" unless /\n/'
}

# HEAD probe of one release URL. 0 present, 1 missing, 2 unknown.
# curl -f exits 22 on every HTTP error, so only a final 404 after redirects
# means missing. A 403, a 5xx or a transport failure leaves the state unknown.
asset_head_status() {
    local url="$1"
    local status=0 output="" code=""
    # --max-time: a network that drops packets must not stall the caller for minutes.
    output=$(curl -I -L -f --silent --max-time 15 -w '\n%{http_code}' "$url" 2>>"$AURGEN_ERROR_LOG") || status=$?
    [[ "$output" != *$'\n'* ]] || code="${output##*$'\n'}"
    [[ -z "$output" ]] || printf '%s\n' "$output" >> "$AURGEN_LOG"
    if (( status == 0 )); then return 0; fi
    # Real curl always writes the code (000 without a response), so only a
    # final 404 counts as missing; exit 22 without a code proves nothing.
    if (( status == 22 )) && [[ "$code" == 404 ]]; then return 1; fi
    return 2
}

asset_exists() {
    local url="$1"
    local pkgver="$2"
    local tarball="$3"
    local repo_info=""
    local gh_status=0
    local head_status=0
    local names=""

    # gh exits 0 when the release exists but omits this asset, so match the name.
    # A failed gh is not a missing asset: the HEAD request distinguishes 404 from
    # a probe that never reached GitHub or got another HTTP error. The same
    # HEAD probe covers a URL this parser does not recognize and a host without gh.
    if [[ "$url" =~ https://github\.com/([^/]+/[^/]+)/releases/download ]]; then
        repo_info="${BASH_REMATCH[1]}"
        # gh would read a tag that begins with "-" as an option.
        if [[ "$pkgver" != -* ]] && command -v gh > /dev/null 2>>"$AURGEN_ERROR_LOG"; then
            # A timed-out gh falls through to the HEAD probe like any other gh failure.
            names=$(timeout 15 gh release view "$pkgver" --repo "$repo_info" --json assets -q '.assets[].name' 2>>"$AURGEN_ERROR_LOG") || gh_status=$?
            if (( gh_status == 0 )); then
                if printf '%s\n' "$names" | grep -Fxq -- "$tarball"; then
                    return 0
                fi
                return 1
            fi
        fi
    fi
    asset_head_status "$url" || head_status=$?
    return "$head_status"
}
# True when every source entry is a VCS URL. b2sums=SKIP is valid only then.
sources_are_vcs_only() {
    local file="$1"
    local block token found=0
    block=$(awk '
        /^[[:space:]]*source[[:space:]]*=/ { capture = 1 }
        capture { print }
        capture && /\)/ { exit }
    ' "$file")
    [[ -n "$block" ]] || return 1
    while [[ "$block" =~ [\"\']([^\"\']+)[\"\'] ]]; do
        token="${BASH_REMATCH[1]}"
        found=1
        case "$token" in
            git+*|svn+*|hg+*|bzr+*) ;;
            *) return 1 ;;
        esac
        block="${block#*"${BASH_REMATCH[0]}"}"
    done
    (( found == 1 ))
}
# True when source= lists a detached signature (.sig or .asc).
source_lists_signature() {
    local file="$1"
    local block token
    block=$(awk '
        /^[[:space:]]*source[[:space:]]*=/ { capture = 1 }
        capture { print }
        capture && /\)/ { exit }
    ' "$file")
    while [[ "$block" =~ [\"\']([^\"\']+)[\"\'] ]]; do
        token="${BASH_REMATCH[1]}"
        case "$token" in
            *.sig|*.asc) return 0 ;;
        esac
        block="${block#*"${BASH_REMATCH[0]}"}"
    done
    return 1
}
# The install= file a PKGBUILD names, quotes stripped and $pkgname, ${pkgname} and
# ${pkgname%-git} replaced as makepkg does it. Prints nothing without install=.
# Usage: pkgbuild_install_file <pkgbuild>
_pkgbuild_trim_ws() {
    local s="${1:-}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

_pkgbuild_strip_comment() {
    local raw
    raw=$(_pkgbuild_trim_ws "${1:-}")
    local out="" prev="" ch=""
    local in_sq=0 in_dq=0 escaped=0
    local i n=${#raw}
    for (( i = 0; i < n; i++ )); do
        ch="${raw:i:1}"
        if (( escaped )); then
            out+="$ch"
            escaped=0
            prev="$ch"
            continue
        fi
        if (( in_sq )); then
            out+="$ch"
            [[ "$ch" == "'" ]] && in_sq=0
            prev="$ch"
            continue
        fi
        if (( in_dq )); then
            if [[ "$ch" == "\\" ]]; then
                escaped=1
            elif [[ "$ch" == '"' ]]; then
                in_dq=0
            fi
            out+="$ch"
            prev="$ch"
            continue
        fi
        if [[ "$ch" == '#' ]] && [[ -z "$prev" || "$prev" =~ [[:space:]] ]]; then
            break
        elif [[ "$ch" == "'" ]]; then
            in_sq=1
        elif [[ "$ch" == '"' ]]; then
            in_dq=1
        elif [[ "$ch" == "\\" ]]; then
            escaped=1
        fi
        out+="$ch"
        prev="$ch"
    done
    _pkgbuild_trim_ws "$out"
}

_pkgbuild_unquote_pair() {
    local val="${1:-}"
    if [[ ${#val} -ge 2 ]]; then
        if [[ "$val" == \'*\' && "${val:1:${#val}-2}" != *\'* ]]; then
            val="${val:1:${#val}-2}"
        elif [[ "$val" == \"*\" ]]; then
            val="${val:1:${#val}-2}"
        fi
    fi
    printf '%s' "$val"
}

pkgbuild_install_file() {
    local pkg="$1" install_file="" name="" base="" line
    [[ -f "$pkg" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*install=(.*)$ ]] || continue
        install_file=$(_pkgbuild_strip_comment "${BASH_REMATCH[1]}")
        install_file=$(_pkgbuild_unquote_pair "$install_file")
        break
    done < "$pkg"
    [[ -n "$install_file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*pkgname=(.*)$ ]] || continue
        name=$(_pkgbuild_strip_comment "${BASH_REMATCH[1]}")
        name=$(_pkgbuild_unquote_pair "$name")
        break
    done < "$pkg"
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*pkgbase=(.*)$ ]] || continue
        base=$(_pkgbuild_strip_comment "${BASH_REMATCH[1]}")
        base=$(_pkgbuild_unquote_pair "$base")
        break
    done < "$pkg"
    # makepkg defaults an unset or empty pkgbase to pkgname; a set one may name $pkgname.
    base="${base//\$\{pkgname\}/$name}"
    base="${base//\$pkgname/$name}"
    [[ -n "$base" ]] || base="$name"
    install_file="${install_file//\$\{pkgname%-git\}/${name%-git}}"
    install_file="${install_file//\$\{pkgname\}/$name}"
    install_file="${install_file//\$pkgname/$name}"
    install_file="${install_file//\$\{pkgbase\}/$base}"
    install_file="${install_file//\$pkgbase/$base}"
    printf '%s\n' "$install_file"
}

# package.local_sources live in AUR_DIR and must resolve to regular files within the project.
# Usage: local_source_path <name> <path-var>
local_source_path() {
    # Prefixed locals: the caller's variable name must not resolve to one of them.
    local _lsp_file="${AUR_DIR:-}/$1" _lsp_project _lsp_target
    local -n _local_source_path="$2"
    if [[ -z "${AUR_DIR:-}" ]]; then
        err "[aurgen] package.local_sources needs the aur/ directory, but AUR_DIR is not set"
        return 1
    fi
    if [[ ! -e "$_lsp_file" && ! -L "$_lsp_file" ]]; then
        err "[aurgen] local source not found: $_lsp_file (listed in package.local_sources)"
        return 1
    fi
    IFS= read -r -d '' _lsp_project < <(realpath -ez -- "${PROJECT_ROOT:-$AUR_DIR}") || return 1
    if IFS= read -r -d '' _lsp_target < <(realpath -eqz -- "$_lsp_file") \
        && [[ -f "$_lsp_target" && "$_lsp_target" == "${_lsp_project%/}/"* ]]; then
        _local_source_path="$_lsp_target"
        return 0
    fi
    err "[aurgen] package.local_sources entry must resolve to a regular file within the project: $_lsp_file"
    return 1
}

# The package.local_sources a PKGBUILD's source= array lists, one per line, in source order.
# Usage: pkgbuild_listed_local_sources <pkgbuild>
pkgbuild_listed_local_sources() {
    local file="$1" block token name
    local -a configured=("${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}")
    (( ${#configured[@]} )) || return 0
    block=$(awk '
        /^[[:space:]]*source[[:space:]]*=/ { capture = 1 }
        capture { print }
        capture && /\)/ { exit }
    ' "$file") || return 1
    while [[ "$block" =~ [\"\']([^\"\']+)[\"\'] ]]; do
        token="${BASH_REMATCH[1]}"
        for name in "${configured[@]}"; do
            if [[ "$token" == "$name" ]]; then
                printf '%s\n' "$name"
                break
            fi
        done
        block="${block#*"${BASH_REMATCH[0]}"}"
    done
}

# Every entry of a PKGBUILD's source= array, one per line.
# Usage: _pkgbuild_source_entries <pkgbuild>
_pkgbuild_source_entries() {
    local block
    block=$(awk '
        /^[[:space:]]*source[[:space:]]*=/ { capture = 1 }
        capture { print }
        capture && /\)/ { exit }
    ' "$1") || return 1
    while [[ "$block" =~ [\"\']([^\"\']+)[\"\'] ]]; do
        printf '%s\n' "${BASH_REMATCH[1]}"
        block="${block#*"${BASH_REMATCH[0]}"}"
    done
}

# Pin package.local_sources in b2sums= from the files in aur/; every other entry stays SKIP.
# For VCS-primary recipes (git, signed-tag): nothing is downloaded or cloned.
# Usage: pin_local_source_sums <pkgbuild>
pin_local_source_sums() {
    local pkg="$1" entry name path sum sums=""
    local -a entries=() listed=()
    mapfile -t listed < <(pkgbuild_listed_local_sources "$pkg") || return 1
    (( ${#listed[@]} )) || return 0
    mapfile -t entries < <(_pkgbuild_source_entries "$pkg") || return 1
    for entry in "${entries[@]}"; do
        sum=SKIP
        for name in "${listed[@]}"; do
            [[ "$entry" == "$name" ]] || continue
            local_source_path "$name" path || return 1
            sum=$(b2sum < "$path") || { err "[aurgen] b2sum failed for $path"; return 1; }
            sum="${sum%% *}"
            break
        done
        sums+="${sums:+ }'$sum'"
    done
    # Replace the top-level b2sums= array (one or more lines) with the pinned one.
    LC_ALL=C awk -v sums_line="b2sums=($sums)" -v sq="'" "$_AWK_PKGBUILD_UNQUOTED$_AWK_PKGBUILD_HEADERS"'
        # A one-line function has already closed.
        makepkg_header($0) { in_func = (unquoted($0) !~ /\{.*\}[[:space:]]*;?[[:space:]]*$/) }
        in_func {
            print
            if (/^}[[:space:]]*$/) { in_func = 0 }
            next
        }
        in_sums && unquoted($0) ~ /\)[[:space:]]*$/ { in_sums = 0; next }
        in_sums { next }
        /^[[:space:]]*b2sums=/ {
            if (!emitted) {
                print sums_line
                emitted = 1
            }
            u = unquoted($0)
            if (u ~ /=[[:space:]]*\(/ && u !~ /\)[[:space:]]*$/) {
                in_sums = 1
            }
            next
        }
        { print }
        END {
            if (!emitted) {
                print sums_line
            }
        }
    ' "$pkg" >| "$pkg.tmp" || { rm -f -- "$pkg.tmp"; return 1; }
    mv -f -- "$pkg.tmp" "$pkg" || return 1
    log "[AURGen] Pinned b2sums for local sources: ${listed[*]}"
}

# makepkg reads local sources next to the PKGBUILD. A dry run writes that PKGBUILD
# under OUT_DIR, so the files in AUR_DIR are copied across; AUR_DIR keeps its own.
# Usage: copy_local_sources_for_makepkg <dest-dir>
copy_local_sources_for_makepkg() {
    local dest="$1" name path staged
    for name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        local_source_path "$name" path || return 1
        staged=$(mktemp -- "${dest%/}/.${name}.XXXXXX") || return 1
        if ! cp -pT -- "$path" "$staged" || ! mv -fT -- "$staged" "$dest/$name"; then
            rm -f -- "$staged"
            return 1
        fi
    done
}

# An extracted directory or a stale source cache need not be a Git checkout.
# Never let makepkg discover the project above the recipe directory.
_in_makepkg_env() (
    local dir
    dir=$(pwd -P) || return 1
    if [[ "$dir" == *:* || "${AUR_DIR:-}" == *:* ]]; then
        err "[makepkg] Git cannot limit repository discovery in a path containing ':'. Use a checkout path without colons."
        return 1
    fi
    unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY
    export GIT_CEILING_DIRECTORIES="${dir%/*}${AUR_DIR:+:$AUR_DIR}${GIT_CEILING_DIRECTORIES:+:$GIT_CEILING_DIRECTORIES}"
    "$@"
)

# makepkg resolves install= next to the PKGBUILD. A dry run writes that PKGBUILD
# under OUT_DIR, so the hand-written file stays in AUR_DIR and is copied across.
copy_install_for_makepkg() {
    local pkg="${1:-${PKGBUILD:-}}"
    local out dest install_file pkgbuild0_dir staged
    out="${OUT_DIR:-${AUR_DIR:-}}"
    [[ -n "$out" && -n "${AUR_DIR:-}" && "$out" != "$AUR_DIR" && ! "$out" -ef "$AUR_DIR" ]] || return 0
    [[ -f "$pkg" ]] || return 0
    dest=$(dirname -- "$pkg") || return 1
    [[ "$dest" == "$AUR_DIR" || "$dest" -ef "$AUR_DIR" ]] && return 0
    copy_local_sources_for_makepkg "$dest" || return 1
    install_file=$(pkgbuild_install_file "$pkg") || return 1
    [[ -n "$install_file" && "$install_file" != */* && "$install_file" != .* ]] || return 0
    [[ -f "$AUR_DIR/$install_file" ]] || return 0
    # A preview that generated its own PKGBUILD.0 also wrote any generated scriptlet
    # (from install_messages or detected systemd units) next to it, and that copy is
    # authoritative. Otherwise (a configured package.install in aur/, or a dry run
    # reusing aur/PKGBUILD.0) copy the file from aur/.
    if [[ -n "${PKGBUILD0:-}" && -f "$dest/$install_file" && ! -L "$dest/$install_file" \
        && "${PKG_INSTALL:-}" != "$install_file" ]]; then
        pkgbuild0_dir=$(dirname -- "$PKGBUILD0") || return 1
        if [[ "$pkgbuild0_dir" == "$dest" || "$pkgbuild0_dir" -ef "$dest" ]]; then
            return 0
        fi
    fi
    staged=$(mktemp -- "${dest%/}/.${install_file#.}.XXXXXX") || return 1
    if ! cp -pT -- "$AUR_DIR/$install_file" "$staged" || ! mv -fT -- "$staged" "$dest/$install_file"; then
        rm -f -- "$staged"
        return 1
    fi
}
update_checksums() {
    # updpkgsums rewrites ./PKGBUILD. That file is OUT_DIR/PKGBUILD on a dry run.
    cd "$(dirname "$PKGBUILD")" || exit 1
    : "${dry_run:=0}"
    if (( dry_run )); then
        # In dry-run mode, use a consistent test checksum instead of downloading the tarball.
        # A signature entry stays SKIP as well so the array length matches source=.
        local skip_line='b2sums=("SKIP")' local_listed
        local -a source_entries=()
        if source_lists_signature "$PKGBUILD"; then
            skip_line='b2sums=("SKIP" "SKIP")'
        fi
        local_listed=$(pkgbuild_listed_local_sources "$PKGBUILD") || return 1
        if [[ -n "$local_listed" ]]; then
            # package.local_sources: one SKIP per source= entry, local files included.
            mapfile -t source_entries < <(_pkgbuild_source_entries "$PKGBUILD")
            skip_line="b2sums=($(printf '"SKIP" %.0s' "${source_entries[@]}")"
            skip_line="${skip_line% })"
        fi
        LC_ALL=C awk -v skip_line="$skip_line" -v sq="'" "$_AWK_PKGBUILD_UNQUOTED$_AWK_PKGBUILD_HEADERS"'
            # A one-line function has already closed.
            makepkg_header($0) { in_func = (unquoted($0) !~ /\{.*\}[[:space:]]*;?[[:space:]]*$/) }
            in_func {
                print
                if (/^}[[:space:]]*$/) { in_func = 0 }
                next
            }
            in_sums && unquoted($0) ~ /\)[[:space:]]*$/ { in_sums = 0; next }
            in_sums { next }
            /^[[:space:]]*[a-zA-Z0-9_]*sums(_[a-zA-Z0-9_]+)?=/ {
                if (!emitted) {
                    print skip_line
                    emitted = 1
                }
                u = unquoted($0)
                if (u ~ /=[[:space:]]*\(/ && u !~ /\)[[:space:]]*$/) {
                    in_sums = 1
                }
                next
            }
            { print }
            END {
                if (!emitted) {
                    print skip_line
                }
            }
        ' "$PKGBUILD" >| "$PKGBUILD.tmp" || return 1
        mv "$PKGBUILD.tmp" "$PKGBUILD" || return 1
        log "[AURGen] Dry-run mode: Set b2sums=('SKIP') for consistent testing."
        return 0
    fi
    if sources_are_vcs_only "$PKGBUILD"; then
        if ! grep -q '^b2sums=' "$PKGBUILD"; then
            printf "b2sums=('SKIP')\n" >> "$PKGBUILD" || return 1
        fi
        log "[AURGen] VCS source: keeping b2sums=('SKIP')."
        return 0
    fi
    if ! _in_makepkg_env updpkgsums; then
        err "[AURGen] updpkgsums failed."
        return 1
    fi
}
generate_srcinfo() {
    # makepkg --printsrcinfo reads ./PKGBUILD in the working directory.
    cd -- "$(dirname -- "${PKGBUILD:-}")" || return 1
    copy_install_for_makepkg || return 1
    local _srcinfo_dir='.' _srcinfo_name="${SRCINFO:-}" _srcinfo_tmp _srcinfo_mask _srcinfo_mode _srcinfo_status=0
    [[ -n "$_srcinfo_name" ]] || return 1
    if [[ "$_srcinfo_name" == */* ]]; then
        _srcinfo_dir="${_srcinfo_name%/*}"
        _srcinfo_name="${_srcinfo_name##*/}"
        [[ -n "$_srcinfo_dir" ]] || _srcinfo_dir='/'
    fi
    [[ -n "$_srcinfo_name" && "$_srcinfo_name" != . && "$_srcinfo_name" != .. ]] || return 1
    _srcinfo_tmp=$(mktemp -- "${_srcinfo_dir%/}/.aurgen-srcinfo.XXXXXX") || return 1
    _in_makepkg_env makepkg --printsrcinfo >| "$_srcinfo_tmp" || _srcinfo_status=$?
    if (( _srcinfo_status != 0 )); then
        err "[AURGen] makepkg --printsrcinfo failed."
        rm -f -- "$_srcinfo_tmp"
        return "$_srcinfo_status"
    fi
    if [[ -f "$SRCINFO" && ! -L "$SRCINFO" ]]; then
        chmod --reference="$SRCINFO" -- "$_srcinfo_tmp" || { rm -f -- "$_srcinfo_tmp"; return 1; }
    else
        _srcinfo_mask=$(umask) || { rm -f -- "$_srcinfo_tmp"; return 1; }
        printf -v _srcinfo_mode '%04o' $(( 0666 & ~8#$_srcinfo_mask ))
        chmod "$_srcinfo_mode" -- "$_srcinfo_tmp" || { rm -f -- "$_srcinfo_tmp"; return 1; }
    fi
    if ! mv -fT -- "$_srcinfo_tmp" "$SRCINFO"; then
        rm -f -- "$_srcinfo_tmp"
        return 1
    fi
    if [[ "${AURGEN_MODE:-}" == @(local|aur|git) && -n "${OUT_DIR:-}" && "$PKGBUILD" == "$OUT_DIR/PKGBUILD" ]]; then
        local -a outputs=(PKGBUILD .SRCINFO)
        [[ "$AURGEN_MODE" != git ]] || outputs+=(PKGBUILD.git)
        [[ ! -f "$OUT_DIR/PKGBUILD.prev" || -L "$OUT_DIR/PKGBUILD.prev" ]] || outputs+=(PKGBUILD.prev)
        [[ ! -f "$OUT_DIR/.SRCINFO.prev" || -L "$OUT_DIR/.SRCINFO.prev" ]] || outputs+=(.SRCINFO.prev)
        aurgen_record_outputs "$OUT_DIR" recipe "${outputs[@]}" || warn "[aurgen] Could not record the generated recipe checksums."
    fi
}
# E: lines fail the caller. W: lines are warnings only.
# Appends namcap's output to TEST_LOG_FILE when that path is set.
namcap_report() {
    local file="$1"
    local output line errors=0 findings=0 status=0
    output="$(namcap "$file" 2>&1)" || status=$?
    if [[ -n "$output" && -n "${TEST_LOG_FILE:-}" ]]; then
        printf '%s\n' "$output" >> "$TEST_LOG_FILE"
    fi
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        case "$line" in
            *" E: "*)
                err "[namcap] $line"
                # Test mode counts these; local mode only needs the failure status.
                if [[ -v TEST_ERRORS ]]; then
                    TEST_ERRORS=$((TEST_ERRORS + 1))
                fi
                errors=$((errors + 1))
                findings=1
                ;;
            *" W: "*)
                warn "[namcap] $line"
                findings=1
                ;;
        esac
    done <<< "$output"
    # A non-zero exit with no finding line means namcap itself failed (a crash, an
    # unreadable package), so the package was never checked.
    if (( status != 0 && findings == 0 )); then
        err "[namcap] namcap failed (exit $status): ${output%%$'\n'*}"
        if [[ -v TEST_ERRORS ]]; then
            TEST_ERRORS=$((TEST_ERRORS + 1))
        fi
        return 1
    fi
    if (( errors > 0 )); then
        return 1
    fi
}
_makepkg_flag_conflicts_with_build_only() {
    local flag="$1" action
    if [[ "$flag" == --* ]]; then
        # makepkg accepts unambiguous prefixes of long options.
        for action in --allsource --geninteg --help --install --noarchive --nobuild \
                      --packagelist --printsrcinfo --repackage --source --verifysource --version; do
            [[ "$action" == "$flag"* ]] && return 0
        done
        return 1
    fi
    # Short options can be clustered. After -D or -p the remainder is an argument.
    [[ "${flag%%[Dp]*}" == *[FghioRSV]* ]]
}

_validate_and_collect_makepkg_flags() {
    local -n _target="$1"
    _target=()
    local f existing duplicate
    if [[ "${nocheck:-0}" == 1 || "${AURGEN_NOCHECK:-0}" == 1 ]]; then
        _target+=(--nocheck)
    fi
    local raw="${AURGEN_MAKEPKG_FLAGS:-}"
    [[ -n "$raw" ]] || return 0
    if [[ "$raw" == *$'\n'* || "$raw" == *$'\r'* ]]; then
        err "[install_pkg] Invalid AURGEN_MAKEPKG_FLAGS: newlines are not allowed."
        return 1
    fi
    local LC_ALL=C
    local -a tokens=()
    IFS=$' \t' read -r -a tokens <<< "$raw"
    for f in ${tokens[@]+"${tokens[@]}"}; do
        if [[ ! "$f" =~ ^-[A-Za-z0-9-]+$ || "$f" == "-" || "$f" == "--" ]]; then
            err "[install_pkg] Invalid AURGEN_MAKEPKG_FLAGS token: $f"
            return 1
        fi
        if [[ "${build_only:-0}" == 1 ]] && _makepkg_flag_conflicts_with_build_only "$f"; then
            err "[install_pkg] --build-only refuses AURGEN_MAKEPKG_FLAGS token: $f"
            return 1
        fi
        # The deploy verification build only builds, like --build-only.
        if [[ "${AURGEN_VERIFY_BUILD:-0}" == 1 ]] && _makepkg_flag_conflicts_with_build_only "$f"; then
            err "[install_pkg] --verify-build refuses AURGEN_MAKEPKG_FLAGS token: $f"
            return 1
        fi
        # makepkg accepts unambiguous prefixes of --check.
        if [[ "${nocheck:-0}" == 1 && "$f" == --ch* && --check == "$f"* ]]; then
            continue
        fi
        duplicate=0
        for existing in ${_target[@]+"${_target[@]}"}; do
            if [[ "$existing" == "$f" ]]; then
                duplicate=1
                break
            fi
        done
        (( duplicate )) || _target+=("$f")
    done
}

# The aurgen command to suggest next: it keeps a -c config, so the command run as
# printed uses the config of the run that printed it.
aurgen_next_cmd() {
    if [[ -n "${AURGEN_CONFIG_FILE:-}" ]]; then
        printf 'aurgen -c %q' "$AURGEN_CONFIG_FILE"
    else
        printf 'aurgen'
    fi
}

_install_pkg_next_command() {
    local mode="$1"
    if (( ${AURGEN_JSON:-0} )); then
        return 0
    fi
    : "${dry_run:=0}"
    if [[ "$mode" == "local" ]]; then
        if (( dry_run )); then
            printf 'Next: %s local\n' "$(aurgen_next_cmd)"
        else
            printf 'Next: %s aur\n' "$(aurgen_next_cmd)"
        fi
        return 0
    fi
    if [[ "$mode" != "aur" && "$mode" != "git" ]]; then
        return 0
    fi
    if (( ${deploy:-0} )); then
        return 0
    fi
    # After a dry run the next step is the real run of the same mode.
    if (( dry_run )); then
        printf 'Next: %s %s\n' "$(aurgen_next_cmd)" "$mode"
        return 0
    fi
    if ! declare -F check_aur_repo_exists >/dev/null 2>&1 && [[ -f "${LIB_INSTALL_DIR:-}/aur-integration.sh" ]]; then
        # shellcheck source=aur-integration.sh
        # shellcheck disable=SC1091
        . "$LIB_INSTALL_DIR/aur-integration.sh"
    fi
    if [[ -z "${AUR_REPO_DIR:-}" ]]; then
        if declare -F load_aur_integration_config >/dev/null 2>&1; then
            load_aur_integration_config >/dev/null 2>&1 || true
        fi
        : "${AUR_REPO_DIR:=${XDG_DATA_HOME:-$HOME/.local/share}/aurgen/aur}"
    fi
    local aur_target="${PKGNAME:-}"
    if declare -F aur_package_name >/dev/null 2>&1; then
        aur_target="$(aur_package_name 2>/dev/null)" || aur_target="${PKGNAME:-}"
    fi
    if [[ "$mode" == "git" && -n "$aur_target" && "$aur_target" != *-git ]]; then
        aur_target="${aur_target}-git"
    fi
    local has_clone=0
    if [[ -n "$aur_target" ]]; then
        if declare -F check_aur_repo_exists >/dev/null 2>&1; then
            check_aur_repo_exists "$aur_target" && has_clone=1
        elif [[ -d "$AUR_REPO_DIR/$aur_target/.git" ]]; then
            has_clone=1
        fi
    fi
    if (( has_clone )); then
        printf 'Next: %s aur-deploy\n' "$(aurgen_next_cmd)"
    else
        printf 'Next: %s aur-init\n' "$(aurgen_next_cmd)"
    fi
}

# Whether <file> is makepkg's own <pkgbase>-debug package. It is listed even when stripping finds
# no debug symbols, and namcap calls each of its links into the main package dangling.
# Usage: _makepkg_is_debug_package <file> [makepkg flags...]
_makepkg_is_debug_package() {
    local filename="${1##*/}" metadata line pkgbase=""
    shift
    # The final three hyphen-separated fields are pkgver, pkgrel and arch.
    [[ "$filename" =~ ^(.+-debug)-[^-]+-[^-]+-[^-]+$ ]] || return 1
    local name="${BASH_REMATCH[1]}"
    metadata=$(_in_makepkg_env makepkg --printsrcinfo "$@") || return 1
    while IFS= read -r line; do
        case "$line" in
            "pkgbase = "*) pkgbase="${line#pkgbase = }" ;;
            "pkgname = $name") return 1 ;; # Explicit split packages are required.
        esac
    done <<< "$metadata"
    [[ "$name" == "${pkgbase}-debug" ]]
}

# Keep ownership records beside the recipe, outside the extracted sources.
aurgen_build_record_prefix() {
    local out="$1" parent="$2" scope=root
    [[ "$parent" != "$out" ]] && scope=src
    printf '%s/.aurgen-build.%s.%s=' "$out" "$scope" "$PKGNAME"
}

aurgen_build_dir_id() {
    local id
    id=$(LC_ALL=C TZ=UTC0 stat -c 'aurgen %d:%i:%w' -- "$1") || return 1
    # On filesystems without birth times, a changed directory needs fresh evidence.
    if [[ "$id" == *:- ]]; then
        LC_ALL=C TZ=UTC0 stat -c 'aurgen %d:%i:%z' -- "$1"
    else
        printf '%s\n' "$id"
    fi
}

aurgen_read_build_record() {
    local id
    [[ -f "$1" && ! -L "$1" ]] || return 1
    id=$(<"$1") || return 1
    [[ "$id" =~ ^aurgen\ [0-9]+:[0-9]+:[0-9] && "$id" != *$'\n'* ]] || return 1
    printf '%s\n' "$id"
}

# Only claim a directory first created by this build, or one we already own.
_run_package_build() {
    local out="${OUT_DIR:-${AUR_DIR:-}}" name="${PKGNAME:-}-${PKGVER:-}" parent dir record recorded id tmp status=0
    local -a parents=()
    if [[ "$1" == makepkg ]]; then
        local flag clean=1
        for flag in "${@:2}"; do
            # Respect source reuse, including clustered short options and long abbreviations.
            case "$flag" in
                --noe*|--re*|--cleanb*) clean=0 ;;
                --*) ;;
                *) [[ "${flag%%[Dp]*}" == *[CeR]* ]] && clean=0 ;;
            esac
        done
        (( ! clean )) || set -- "$@" -C
    fi
    if [[ -n "$out" && "$out" -ef . && ! -L "$out" && -n "${PKGNAME:-}" && -n "${PKGVER:-}" && "$name" != */* ]]; then
        out=$(pwd -P) || return 1
        for parent in "$out" "$out/src"; do
            [[ ! -L "$parent" ]] || continue
            dir="$parent/$name"
            if [[ -e "$dir" || -L "$dir" ]]; then
                record="$(aurgen_build_record_prefix "$out" "$parent")$PKGVER"
                [[ -d "$dir" && ! -L "$dir" ]] || continue
                recorded=$(aurgen_read_build_record "$record") || continue
                id=$(aurgen_build_dir_id "$dir") || return 1
                [[ "$recorded" == "$id" ]] || continue
            fi
            parents+=("$parent")
        done
    fi
    "$@" || status=$?
    for parent in "${parents[@]}"; do
        dir="$parent/$name"
        [[ ! -L "$out" && ! -L "$parent" && -d "$dir" && ! -L "$dir" ]] || continue
        record="$(aurgen_build_record_prefix "$out" "$parent")$PKGVER"
        if [[ -e "$record" || -L "$record" ]]; then
            aurgen_read_build_record "$record" >/dev/null || continue
        fi
        tmp=$(mktemp -- "$out/.aurgen-build.XXXXXX") || return 1
        if ! aurgen_build_dir_id "$dir" >| "$tmp" || ! mv -fT -- "$tmp" "$record"; then
            rm -f -- "$tmp"
            return 1
        fi
    done
    return "$status"
}

_aurgen_stat() {
    if command -v stat >/dev/null 2>&1; then
        LC_ALL=C TZ=UTC0 stat "$@"
    else
        LC_ALL=C TZ=UTC0 command -p stat "$@"
    fi
}

_aurgen_canonical_pkg_path() {
    local pkg="$1" pkg_dir="." pkg_base="$1" real_dir
    if [[ "$pkg" == */* ]]; then
        pkg_dir="${pkg%/*}"
        [[ -n "$pkg_dir" ]] || pkg_dir='/'
        pkg_base="${pkg##*/}"
    fi
    if real_dir=$(cd -- "$pkg_dir" 2>/dev/null && pwd -P); then
        printf '%s/%s\n' "${real_dir%/}" "$pkg_base"
    else
        printf '%s\n' "$pkg"
    fi
}

# Resolve the effective PKGDEST directory that makepkg/makechrootpkg writes to.
_makepkg_output_dir() {
    local startdir="$PWD" makepkg_conf="" flag rest
    local -a args=("$@")
    local i=0
    while (( i < ${#args[@]} )); do
        flag="${args[$i]}"
        if [[ "$flag" == --* ]]; then
            case "$flag" in
                --d|--di|--dir)
                    if (( i + 1 < ${#args[@]} )); then
                        i=$((i + 1))
                        startdir="${args[$i]}"
                    fi
                    ;;
                --co|--con|--conf|--confi|--config)
                    if (( i + 1 < ${#args[@]} )); then
                        i=$((i + 1))
                        makepkg_conf="${args[$i]}"
                    fi
                    ;;
                --k|--ke|--key)
                    if (( i + 1 < ${#args[@]} )); then
                        i=$((i + 1))
                    fi
                    ;;
            esac
        elif [[ "$flag" == -* ]]; then
            rest="${flag#-}"
            while [[ -n "$rest" ]]; do
                case "${rest:0:1}" in
                    D)
                        rest="${rest:1}"
                        if [[ -n "$rest" ]]; then
                            startdir="$rest"
                        elif (( i + 1 < ${#args[@]} )); then
                            i=$((i + 1))
                            startdir="${args[$i]}"
                        fi
                        break
                        ;;
                    p)
                        rest="${rest:1}"
                        if [[ -z "$rest" && $((i + 1)) -lt ${#args[@]} ]]; then
                            i=$((i + 1))
                        fi
                        break
                        ;;
                    *)
                        rest="${rest:1}"
                        ;;
                esac
            done
        fi
        i=$((i + 1))
    done
    if [[ "$startdir" != /* ]]; then
        startdir="${PWD%/}/$startdir"
    fi
    local real_startdir
    if real_startdir=$(cd -- "$startdir" 2>/dev/null && pwd -P); then
        startdir="$real_startdir"
    fi
    local pkgdest=""
    if [[ -v PKGDEST ]]; then
        pkgdest="$PKGDEST"
    else
        pkgdest=$(
            set +E +e +u +C
            trap - ERR
            shopt -s nullglob
            shopt -u failglob
            cd -- "$startdir" 2>/dev/null || true
            unset PKGDEST
            local _aurgen_conf="${makepkg_conf:-${MAKEPKG_CONF:-/etc/makepkg.conf}}"
            local _aurgen_dropin _aurgen_user_conf=""
            if [[ -r "$_aurgen_conf" ]]; then
                # shellcheck disable=SC1090
                source "$_aurgen_conf" >/dev/null 2>&1
                # makepkg reads "<config>.d/*.conf" drop-ins for any readable config path.
                for _aurgen_dropin in "${_aurgen_conf}.d"/*.conf; do
                    if [[ -r "$_aurgen_dropin" ]]; then
                        # shellcheck disable=SC1090
                        source "$_aurgen_dropin" >/dev/null 2>&1
                    fi
                done
            fi
            if [[ "$_aurgen_conf" == "/etc/makepkg.conf" ]]; then
                if [[ -n "${XDG_CONFIG_HOME:-}" ]]; then
                    _aurgen_user_conf="$XDG_CONFIG_HOME/pacman/makepkg.conf"
                elif [[ -n "${HOME:-}" ]]; then
                    _aurgen_user_conf="$HOME/.config/pacman/makepkg.conf"
                fi
                if [[ -n "$_aurgen_user_conf" && -r "$_aurgen_user_conf" ]]; then
                    # shellcheck disable=SC1090
                    source "$_aurgen_user_conf" >/dev/null 2>&1
                elif [[ -n "${HOME:-}" && -r "$HOME/.makepkg.conf" ]]; then
                    # shellcheck disable=SC1091
                    source "$HOME/.makepkg.conf" >/dev/null 2>&1
                fi
            fi
            printf '%s\n' "${PKGDEST:-}"
        ) || pkgdest=""
    fi
    if [[ -n "$pkgdest" ]]; then
        if [[ "$pkgdest" != /* ]]; then
            pkgdest="${startdir%/}/$pkgdest"
        fi
        printf '%s\n' "$pkgdest"
    else
        printf '%s\n' "$startdir"
    fi
}

# Record device, inode and change time for existing package files before building.
_aurgen_snapshot_pkg_dir() {
    local -n _aurgen_pkg_snapshot="$1"
    local dir="$2"
    _aurgen_pkg_snapshot=()
    [[ -n "$dir" && -d "$dir" ]] || return 0
    local real_dir
    real_dir=$(cd -- "$dir" 2>/dev/null && pwd -P) || return 0
    local -a candidates=() files=()
    local had_nullglob=0 had_failglob=0 f id path
    if shopt -q nullglob; then
        had_nullglob=1
    fi
    if shopt -q failglob; then
        had_failglob=1
    fi
    shopt -u failglob
    shopt -s nullglob
    candidates=("${real_dir%/}"/*.pkg.tar*)
    if (( ! had_nullglob )); then
        shopt -u nullglob
    fi
    if (( had_failglob )); then
        shopt -s failglob
    fi
    if (( ${#candidates[@]} == 0 )); then
        return 0
    fi
    for f in "${candidates[@]}"; do
        if [[ "$f" == *.sig || "$f" == *.asc ]]; then
            continue
        fi
        if [[ -f "$f" ]]; then
            files+=("$f")
        fi
    done
    if (( ${#files[@]} == 0 )); then
        return 0
    fi
    local offset=0 chunk_size=500
    while (( offset < ${#files[@]} )); do
        while IFS= read -r -d '' id && IFS= read -r -d '' path; do
            _aurgen_pkg_snapshot["$path"]="$id"
        done < <(_aurgen_stat -L --printf='%d:%i:%z\0%n\0' -- "${files[@]:offset:chunk_size}" 2>/dev/null || true)
        offset=$((offset + chunk_size))
    done
}

# Refuse a chroot build before it starts when the chroot or makechrootpkg is missing.
# Usage: _aurgen_check_chroot_build <tag>
_aurgen_check_chroot_build() {
    local tag="$1"
    if [[ ! -d "$AURGEN_CHROOT_DIR/root" ]]; then
        err "$tag Chroot root directory missing: $AURGEN_CHROOT_DIR/root"
        return 1
    fi
    if ! command -v makechrootpkg >/dev/null 2>&1; then
        err "$tag makechrootpkg is required for chroot builds (install devtools)."
        return 1
    fi
}

# Build the PKGBUILD in the current directory without installing it: makechrootpkg -c in
# AURGEN_CHROOT_DIR when that is set, else makepkg -sf. Every package --packagelist names must
# be freshly built, and namcap (when installed) must report no E: line on any of them.
# <flags-var> names the array _validate_and_collect_makepkg_flags filled. With <list-with-flags>
# set to 1 those flags also reach --packagelist, since -p and -D change which files it lists.
# Usage: _aurgen_build_and_check_pkgs <tag> <flags-var> <list-with-flags> <makepkg-message>
_aurgen_build_and_check_pkgs() {
    local tag="$1" list_with_flags="$3" makepkg_message="$4"
    local -n _aurgen_bc_flags="$2"
    local -a list_flags=() pkgs=()
    local -A pre_pkg_state=()
    local pkg_output_dir list pkg pkg_key pkg_id failed=0
    if (( list_with_flags )); then
        list_flags=(${_aurgen_bc_flags[@]+"${_aurgen_bc_flags[@]}"})
    fi
    if [[ -n "${AURGEN_CHROOT_DIR:-}" ]]; then
        _aurgen_check_chroot_build "$tag" || return 1
    fi
    pkg_output_dir=$(_makepkg_output_dir ${list_flags[@]+"${list_flags[@]}"})
    _aurgen_snapshot_pkg_dir pre_pkg_state "$pkg_output_dir"
    if [[ -n "${AURGEN_CHROOT_DIR:-}" ]]; then
        warn "$tag Building in chroot: $AURGEN_CHROOT_DIR"
        if (( ${#_aurgen_bc_flags[@]} > 0 )); then
            _in_makepkg_env _run_package_build makechrootpkg -c -r "$AURGEN_CHROOT_DIR" -- "${_aurgen_bc_flags[@]}" || return $?
        else
            _in_makepkg_env _run_package_build makechrootpkg -c -r "$AURGEN_CHROOT_DIR" || return $?
        fi
    else
        warn "$makepkg_message"
        _in_makepkg_env _run_package_build makepkg -sf ${_aurgen_bc_flags[@]+"${_aurgen_bc_flags[@]}"} || return $?
    fi
    # --packagelist honours PKGDEST and lists this pkgver-pkgrel, so a
    # stale package left in the build directory is not checked.
    list=$(_in_makepkg_env makepkg --packagelist ${list_flags[@]+"${list_flags[@]}"}) || {
        err "$tag makepkg --packagelist failed."
        return 1
    }
    while IFS= read -r pkg; do
        [[ -n "$pkg" ]] || continue
        if [[ ! -f "$pkg" ]]; then
            if [[ ! -e "$pkg" && ! -L "$pkg" ]] && _makepkg_is_debug_package "$pkg" ${list_flags[@]+"${list_flags[@]}"}; then
                continue
            fi
            err "$tag Missing expected package file: $pkg"
            return 1
        fi
        pkg_key=$(_aurgen_canonical_pkg_path "$pkg")
        if [[ -n "${pre_pkg_state[$pkg_key]+x}" ]]; then
            pkg_id=$(_aurgen_stat -L -c '%d:%i:%z' -- "$pkg") || {
                err "$tag Failed to inspect expected package file: $pkg"
                return 1
            }
            if [[ "$pkg_id" == "${pre_pkg_state[$pkg_key]}" ]]; then
                err "$tag Stale expected package file was not rebuilt: $pkg"
                return 1
            fi
        fi
        pkgs+=("$pkg")
    done <<< "$list"
    if (( ${#pkgs[@]} == 0 )); then
        err "$tag makepkg --packagelist returned no packages."
        return 1
    fi
    if command -v namcap >/dev/null 2>&1; then
        for pkg in "${pkgs[@]}"; do
            _makepkg_is_debug_package "$pkg" ${list_flags[@]+"${list_flags[@]}"} || namcap_report "$pkg" || failed=1
        done
        if (( failed )); then
            err "$tag namcap found errors in the built package. A package it names as \"detected and not included\" belongs in depends (package.depends in aur/aurgen.install.yaml)."
            return 1
        fi
    fi
}

install_pkg() {
    local mode="$1"
    local orig_mode="$mode"
    : "${dry_run:=0}"
    if (( dry_run )); then
        warn "[install_pkg] Dry run: skipping install for mode $mode."
        _install_pkg_next_command "$orig_mode"
        return 0
    fi
    if [[ "$mode" == "aur" || "$mode" == "git" ]] && [[ "${build_only:-0}" == 1 ]]; then
        cd "${OUT_DIR:-$AUR_DIR}" || return $?
        mode=local
    fi
    case "$mode" in
        local)
            local -a extra_build_flags=()
            local list_with_flags=0 makepkg_message="[install_pkg] Running makepkg -s, namcap, then makepkg -i."
            _validate_and_collect_makepkg_flags extra_build_flags || return 1
            if [[ "${build_only:-0}" == 1 ]]; then
                # Options such as -p and -D also determine which outputs to list.
                list_with_flags=1
                makepkg_message="[install_pkg] --build-only: running makepkg -sf."
            elif ! command -v namcap >/dev/null 2>&1; then
                # Nothing to check before installing: build and install in one step.
                if [[ -n "${AURGEN_CHROOT_DIR:-}" ]]; then
                    _aurgen_check_chroot_build "[install_pkg]" || return 1
                    warn "[install_pkg] Building in chroot: $AURGEN_CHROOT_DIR"
                    if (( ${#extra_build_flags[@]} > 0 )); then
                        _in_makepkg_env _run_package_build makechrootpkg -c -r "$AURGEN_CHROOT_DIR" -- "${extra_build_flags[@]}" || return $?
                    else
                        _in_makepkg_env _run_package_build makechrootpkg -c -r "$AURGEN_CHROOT_DIR" || return $?
                    fi
                else
                    warn "[install_pkg] Running makepkg -sif for local install."
                    # -f: a package kept from an earlier build (PKGDEST) would stop or replace this one.
                    _in_makepkg_env _run_package_build makepkg -sif ${extra_build_flags[@]+"${extra_build_flags[@]}"} || return $?
                fi
                _install_pkg_next_command "$orig_mode"
                return 0
            fi
            _aurgen_build_and_check_pkgs "[install_pkg]" extra_build_flags "$list_with_flags" "$makepkg_message" || return $?
            if [[ -n "${AURGEN_CHROOT_DIR:-}" || "${build_only:-0}" == 1 ]]; then
                _install_pkg_next_command "$orig_mode"
                return 0
            fi
            local -a install_flags=()
            local f
            for f in ${extra_build_flags[@]+"${extra_build_flags[@]}"}; do
                if [[ "$f" == "--noconfirm" ]]; then
                    install_flags+=(--noconfirm)
                    break
                fi
            done
            _in_makepkg_env makepkg -i ${install_flags[@]+"${install_flags[@]}"} || return $?
            _install_pkg_next_command "$orig_mode"
            ;;
        aur|git)
            log "${GREEN}[install_pkg] PKGBUILD and .SRCINFO are ready for AUR upload.${RESET}"
            _install_pkg_next_command "$orig_mode"
            ;;
        *)
            err "[install_pkg] Unknown mode: $mode"
            ;;
    esac
}

# Name the source= entries of a hand-written (stamp-less) template that the rewritten array leaves
# out: it holds the release source and package.local_sources only.
# Usage: warn_dropped_sources <mode> <template>
warn_dropped_sources() {
    local mode="$1" template="$2" entry upstream="" dropped=""
    [[ -f "$template" && ! -f "${template%/*}/.PKGBUILD.0.stamp" ]] || return 0
    while IFS= read -r entry; do
        [[ "$entry" != *.@(sig|asc|sign) ]] || continue
        if [[ -z "$upstream" && "$entry" == @(*://*|*.tar.*|*.tgz|*.zip) ]]; then
            upstream="$entry"
        elif [[ " ${PKG_LOCAL_SOURCES[*]-} " != *" $entry "* ]]; then
            dropped+="${dropped:+, }$entry"
        fi
    done < <(cd "${template%/*}" && _in_makepkg_env makepkg --printsrcinfo -p "${template##*/}" 2>/dev/null | sed -n 's/^[[:space:]]*source = //p' || :)
    [[ -z "$dropped" ]] ||
        warn "[$mode] aurgen writes source= of $template anew, without: $dropped. List a file in $(dirname -- "$template") under package.local_sources to keep it."
}

# --- PKGBUILD Source Array Helper ---
# Replace the source array with the tarball URL and, when sig_url is set, the detached
# signature makepkg verifies. updpkgsums rewrites b2sums for both entries afterwards.
update_source_array_in_pkgbuild() {
    local pkgbuild_file="$1"
    local tarball_url="$2"
    local sig_url="${3:-}"
    
    copy_install_for_makepkg "$pkgbuild_file" || return 1
    # package.local_sources follow the tarball (and signature) as single-quoted names.
    # shellcheck disable=SC2034 # local_path is filled through the resolver's nameref; only the check matters.
    local local_entries="" local_name local_path
    for local_name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        local_source_path "$local_name" local_path || return 1
        local_entries+=" '$local_name'"
    done
    # Keep the original until makepkg accepts the rewritten source array.
    local backup staged
    backup=$(mktemp -- "$pkgbuild_file.backup.XXXXXX") || return 1
    if ! cp -pT -- "$pkgbuild_file" "$backup" || ! staged=$(mktemp -- "$pkgbuild_file.XXXXXX"); then
        rm -f -- "$backup"
        return 1
    fi

    if ! awk -v newurl="$tarball_url" -v sigurl="$sig_url" -v locals="$local_entries" -v sq="'" "$_AWK_PKGBUILD_UNQUOTED"'
        BEGIN {
            in_source = 0
        }
        /^[[:space:]]*source[[:space:]]*=[[:space:]]*\(/ {
            replaced = 1
            in_source = 1
            if (sigurl != "") {
                print "source=(\"" newurl "\" \"" sigurl "\"" locals ")"
            } else {
                print "source=(\"" newurl "\"" locals ")"
            }
            # Check if this line also contains the closing parenthesis (single-line array)
            if (unquoted($0) ~ /\)[[:space:]]*$/) {
                in_source = 0
            }
            next
        }
        # The array may close on its own line or on its last element: "fix.patch")
        in_source && unquoted($0) ~ /\)[[:space:]]*$/ {
            in_source = 0
            next
        }
        in_source {
            next
        }
        {
            print $0
        }
        END { if (!replaced || in_source) exit 1 }
    ' "$pkgbuild_file" >| "$staged" || ! chmod --reference="$backup" "$staged" || ! mv -fT -- "$staged" "$pkgbuild_file"; then
        rm -f -- "$staged" "$backup"
        err "Error: Failed to update source array in PKGBUILD."
        return 1
    fi

    # Verify the file is still valid using makepkg --printsrcinfo
    local pkgbuild_dir
    local pkgbuild_name
    pkgbuild_dir=$(dirname "$pkgbuild_file")
    pkgbuild_name=$(basename "$pkgbuild_file")
    if ! (cd "$pkgbuild_dir" && _in_makepkg_env makepkg --printsrcinfo -p "$pkgbuild_name" &>/dev/null); then
        # Restore from backup if makepkg check fails
        if ! mv -fT -- "$backup" "$pkgbuild_file"; then
            err "Error: Failed to restore $pkgbuild_file. Backup kept at $backup."
            return 1
        fi
        err "Error: Failed to update source array in PKGBUILD (makepkg check failed). File restored from backup."
        return 1
    fi
    
    # Remove backup if successful
    rm -f -- "$backup"
}

# --- PKGBUILD Data Extraction Helper ---
extract_pkgbuild_data() {
    # 1. Extract pkgver from PKGBUILD.0
    if [[ ! -f "$PKGBUILD0" ]]; then
        err "Error: $PKGBUILD0 not found. Please create it from your original PKGBUILD."
        return 1
    fi
    PKGVER_LINE=$(awk '/^[[:space:]]*pkgver[[:space:]]*=/ { line=$0; sub(/^[^=]*=/, "", line); print line; exit }' "$PKGBUILD0")
    PKGVER_LINE=$(_pkgbuild_strip_comment "$PKGVER_LINE")
    if [[ -z "$PKGVER_LINE" ]]; then
        warn "[aur] Could not find a static pkgver assignment in $PKGBUILD0. Printing file contents for debugging:"
        cat "$PKGBUILD0" >&2
        err "Error: Could not extract pkgver line from $PKGBUILD0. Ensure it contains a line like 'pkgver=1.2.3' with no shell expansion."
        return 1
    fi
    if [[ "$PKGVER_LINE" =~ [\$\`\(\)] ]]; then
        warn "[aur] Extracted pkgver line: '$PKGVER_LINE'"
        cat "$PKGBUILD0" >&2
        err "Dynamic pkgver assignment detected in $PKGBUILD0. Only static assignments are supported."
        return 1
    fi
    PKGVER=$(_pkgbuild_trim_ws "$(_pkgbuild_unquote_pair "$PKGVER_LINE")")
    if [[ -z "$PKGVER" ]]; then
        warn "[aur] PKGVER_LINE was: '$PKGVER_LINE'"
        cat "$PKGBUILD0" >&2
        err "Error: Could not extract static pkgver from $PKGBUILD0"
        return 1
    fi
}

_gpg_key_uid_label() {
    local key="$1" key_uid=""
    key_uid=$(gpg --list-secret-keys "$key" 2>/dev/null | awk '
        !found && /uid/ {
            if (!sub(/.*\] /, "")) sub(/^[[:space:]]*uid[[:space:]]+/, "")
            print
            found = 1
        }
    ') || key_uid=""
    printf '%s\n' "${key_uid:-unknown}"
}

# Only package.source=release creates a detached tarball signature via select_gpg_key.
# Usage: aurgen_source_needs_release_key [source-kind]
aurgen_source_needs_release_key() {
    [[ "${1:-release}" == "release" ]]
}

# Emit usable signing keyblocks from gpg --list-secret-keys --with-colons:
#   P:<primary-fpr>
#   S:<subkey-fpr>:<primary-fpr>
# Field 15 is '#' on an offline stub; field 12 holds lowercase 's' only when that key signs.
_gpg_collect_signing_keys() {
    gpg --list-secret-keys --with-colons 2>/dev/null | LC_ALL=C awk -F: '
        function flush_block(    i) {
            if (pfpr != "" && (sec_sign || n_ssb > 0)) {
                printf "P:%s\n", pfpr
                for (i = 1; i <= n_ssb; i++) {
                    printf "S:%s:%s\n", ssb_fprs[i], pfpr
                }
            }
            pfpr = ""; sec_valid = 0; sec_sign = 0; want = ""
            n_ssb = 0; split("", ssb_fprs)
        }
        $1 == "sec" {
            flush_block()
            sec_valid = ($2 !~ /^[erdi]$/)
            sec_sign = (sec_valid && $12 ~ /s/ && $15 != "#")
            if (sec_valid) want = "sec"
            next
        }
        $1 == "ssb" {
            want = (sec_valid && $2 !~ /^[erdi]$/ && $12 ~ /s/ && $15 != "#") ? "ssb" : ""
            next
        }
        $1 == "fpr" && $10 ~ /^[0-9A-Fa-f]{40}$/ {
            if (want == "sec") {
                pfpr = $10
                want = ""
            } else if (want == "ssb" && pfpr != "") {
                ssb_fprs[++n_ssb] = $10
                want = ""
            }
            next
        }
        $1 == "uid" || $1 == "uat" {
            want = ""
            next
        }
        END { flush_block() }
    '
}

# List 40-hex primary fingerprints of usable signing secret keys (skipping expired,
# revoked, disabled, invalid, certify-only, or offline-without-signing-subkey entries).
# Usage: _gpg_list_usable_secret_keys <array-name>
_gpg_list_usable_secret_keys() {
    local -n _aurgen_gpg_keys_out="$1"
    local _rec
    _aurgen_gpg_keys_out=()
    while IFS= read -r _rec; do
        [[ "$_rec" == P:* ]] && _aurgen_gpg_keys_out+=("${_rec#P:}")
    done < <(_gpg_collect_signing_keys)
}

# Resolve non-interactive GPG signing eligibility without prompting or modifying GPG_KEY_ID.
# <value-var> receives the 40-hex primary fingerprint for validpgpkeys; optional [signer-var]
# receives the gpg -u specifier: a chosen subkey gets a trailing '!', for a primary gpg picks the key.
# Options:
#   --release        Apply release-signing rules (reject TEST_KEY_FOR_DRY_RUN when not dry-run).
#   --check-keyring  Verify 40-hex GPG_KEY_ID against usable keyring entries too.
#   --no-dry-run     Ignore dry_run / test-mode bypasses (for readiness diagnostics).
# Usage: aurgen_resolve_signing_key [options...] <status-var> <value-var> [keys-array-var] [signer-var]
aurgen_resolve_signing_key() {
    local _release_mode=0 _check_keyring=0 _allow_dry_run=1
    while (( $# > 0 )); do
        case "$1" in
            --release) _release_mode=1; shift ;;
            --check-keyring) _check_keyring=1; shift ;;
            --no-dry-run) _allow_dry_run=0; shift ;;
            *) break ;;
        esac
    done
    local -n _aurgen_sig_status="$1"
    local -n _aurgen_sig_value="$2"
    local _keys_var="${3:-}" _signer_var="${4:-}"
    local -a _local_keys=() _records=()
    _aurgen_sig_status=""
    _aurgen_sig_value=""
    if [[ -n "$_signer_var" ]]; then
        local -n _aurgen_sig_signer="$_signer_var"
        _aurgen_sig_signer=""
    fi

    # Dry runs and test-mode metadata keep a preset key without consulting the keyring.
    if (( _allow_dry_run )) && [[ "${dry_run:-0}" -eq 1 || ( "${AURGEN_MODE:-}" == "test" && _release_mode -eq 0 ) ]]; then
        _aurgen_sig_status="dry-run"
        _aurgen_sig_value="${GPG_KEY_ID:-}"
        [[ -z "$_signer_var" ]] || _aurgen_sig_signer="${GPG_KEY_ID:-}"
        return 0
    fi

    if [[ "${GPG_KEY_ID:-}" == "TEST_KEY_FOR_DRY_RUN" ]]; then
        # PKGBUILD.0 generation can carry the placeholder until publication.
        if (( _release_mode )); then
            _aurgen_sig_status="placeholder-err"
            _aurgen_sig_value="$GPG_KEY_ID"
            return 1
        fi
        _aurgen_sig_status="placeholder-ok"
        _aurgen_sig_value="$GPG_KEY_ID"
        [[ -z "$_signer_var" ]] || _aurgen_sig_signer="$GPG_KEY_ID"
        return 0
    fi

    if ! command -v gpg >/dev/null 2>&1; then
        if (( ! _check_keyring )) && [[ "${GPG_KEY_ID:-}" =~ ^[[:xdigit:]]{40}$ ]]; then
            _aurgen_sig_status="preset-fpr"
            _aurgen_sig_value="$GPG_KEY_ID"
            [[ -z "$_signer_var" ]] || _aurgen_sig_signer="$GPG_KEY_ID"
            return 0
        fi
        _aurgen_sig_status="no-gpg"
        if [[ -n "${GPG_KEY_ID:-}" ]]; then
            _aurgen_sig_value="GPG_KEY_ID"
        elif [[ -n "${PKG_GPG_KEY:-}" ]]; then
            _aurgen_sig_value="package.gpg_key"
        fi
        return 1
    fi

    mapfile -t _records < <(_gpg_collect_signing_keys)
    local _rec _pfpr _sfpr
    for _rec in "${_records[@]}"; do
        [[ "$_rec" != P:* ]] || _local_keys+=("${_rec#P:}")
    done
    if [[ -n "$_keys_var" ]]; then
        local -n _aurgen_sig_keys="$_keys_var"
        _aurgen_sig_keys=("${_local_keys[@]}")
    fi

    # GPG_KEY_ID or package.gpg_key: a 40-hex fingerprint, or a 16+ hex suffix of exactly
    # one usable primary or signing subkey fingerprint. A preset GPG_KEY_ID wins over package.gpg_key.
    local _key_src="" _key_want=""
    if [[ -n "${GPG_KEY_ID:-}" ]]; then
        _key_src="env" _key_want="$GPG_KEY_ID"
    elif [[ -n "${PKG_GPG_KEY:-}" ]]; then
        _key_src="config" _key_want="$PKG_GPG_KEY"
    fi
    if [[ -n "$_key_src" ]]; then
        local _want="${_key_want^^}" _match="" _match_signer="" _matches=0
        _want="${_want#0X}"
        if [[ "$_want" =~ ^[[:xdigit:]]{16,40}$ ]]; then
            for _rec in "${_records[@]}"; do
                if [[ "$_rec" == P:* ]]; then
                    _pfpr="${_rec#P:}"
                    if [[ "${_pfpr^^}" == *"$_want" ]]; then
                        _match="$_pfpr"
                        if [[ "$_key_src" == "env" && -n "${GPG_SIGNING_KEY:-}" && "${_GPG_SIGNING_OWNER:-}" == "$_pfpr" && "${_pfpr^^}" == "$_want" ]]; then
                            _match_signer="$GPG_SIGNING_KEY"
                        else
                            _match_signer="$_pfpr"
                        fi
                        _matches=$((_matches + 1))
                    fi
                elif [[ "$_rec" == S:* ]]; then
                    IFS=: read -r _ _sfpr _pfpr <<< "$_rec"
                    if [[ "${_sfpr^^}" == *"$_want" ]]; then
                        _match="$_pfpr"
                        _match_signer="${_sfpr}!"
                        _matches=$((_matches + 1))
                    fi
                fi
            done
        fi
        if (( _matches == 1 )); then
            _aurgen_sig_status="matched-$_key_src"
            _aurgen_sig_value="$_match"
            [[ -z "$_signer_var" ]] || _aurgen_sig_signer="$_match_signer"
            return 0
        fi
        if (( _matches == 0 && ! _check_keyring )) && [[ "$_key_src" == "env" && "${GPG_KEY_ID:-}" =~ ^[[:xdigit:]]{40}$ ]]; then
            _aurgen_sig_status="preset-fpr"
            _aurgen_sig_value="$GPG_KEY_ID"
            [[ -z "$_signer_var" ]] || _aurgen_sig_signer="$GPG_KEY_ID"
            return 0
        fi
        if (( ! _check_keyring && ${#_local_keys[@]} == 0 )); then
            _aurgen_sig_status="no-keys"
            return 1
        fi
        _aurgen_sig_status="unmatched-$_key_src"
        _aurgen_sig_value="$_key_want"
        return 1
    fi

    if (( ${#_local_keys[@]} == 0 )); then
        _aurgen_sig_status="no-keys"
        return 1
    fi
    if (( ${#_local_keys[@]} == 1 )); then
        _aurgen_sig_status="single-key"
        _aurgen_sig_value="${_local_keys[0]}"
        [[ -z "$_signer_var" ]] || _aurgen_sig_signer="${_local_keys[0]}"
        return 0
    fi
    _aurgen_sig_status="multiple-keys"
    _aurgen_sig_value="${#_local_keys[@]}"
    return 2
}

# --- GPG Key Selection Helper ---
# Pass --release when selecting the key for a detached release signature.
select_gpg_key() {
    local -a KEYS=() resolve_args=()
    local sig_status="" sig_val="" sig_signer="" key_uid="" i choice=""
    [[ "${1:-}" == --release ]] && resolve_args+=(--release)

    aurgen_resolve_signing_key ${resolve_args[@]+"${resolve_args[@]}"} sig_status sig_val KEYS sig_signer || true
    case "$sig_status" in
        dry-run)
            if [[ -z "$sig_val" ]]; then
                warn "Dry-run mode detected: using test GPG key to avoid signing issues" >&2
                export GPG_KEY_ID="TEST_KEY_FOR_DRY_RUN"
                export GPG_SIGNING_KEY="TEST_KEY_FOR_DRY_RUN"
                export _GPG_SIGNING_OWNER="TEST_KEY_FOR_DRY_RUN"
            fi
            return 0
            ;;
        placeholder-ok|preset-fpr)
            export GPG_SIGNING_KEY="${sig_signer:-$GPG_KEY_ID}"
            export _GPG_SIGNING_OWNER="$GPG_KEY_ID"
            return 0
            ;;
        placeholder-err)
            err "GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN cannot sign a release. Stopping before upload and updpkgsums. Set a signing key or use --dry-run."
            GPG_KEY_ID=""
            GPG_SIGNING_KEY=""
            _GPG_SIGNING_OWNER=""
            return 1
            ;;
        no-gpg|no-keys)
            err "No usable GPG signing key found (expired, revoked or certify-only keys are skipped). Create one with: gpg --full-generate-key"
            GPG_KEY_ID=""
            GPG_SIGNING_KEY=""
            _GPG_SIGNING_OWNER=""
            return 1
            ;;
        matched-env)
            warn "Using GPG key from GPG_KEY_ID: $sig_val" >&2
            GPG_KEY_ID="$sig_val"
            GPG_SIGNING_KEY="$sig_signer"
            _GPG_SIGNING_OWNER="$sig_val"
            export GPG_KEY_ID GPG_SIGNING_KEY _GPG_SIGNING_OWNER
            return 0
            ;;
        matched-config)
            warn "Using GPG key from package.gpg_key: $sig_val" >&2
            GPG_KEY_ID="$sig_val"
            GPG_SIGNING_KEY="$sig_signer"
            _GPG_SIGNING_OWNER="$sig_val"
            export GPG_KEY_ID GPG_SIGNING_KEY _GPG_SIGNING_OWNER
            return 0
            ;;
        unmatched-env)
            err "GPG_KEY_ID '$sig_val' does not match exactly one GPG secret key fingerprint."
            GPG_KEY_ID=""
            GPG_SIGNING_KEY=""
            _GPG_SIGNING_OWNER=""
            return 1
            ;;
        unmatched-config)
            err "package.gpg_key '$sig_val' does not match exactly one GPG secret key fingerprint."
            GPG_KEY_ID=""
            GPG_SIGNING_KEY=""
            _GPG_SIGNING_OWNER=""
            return 1
            ;;
        single-key)
            key_uid=$(_gpg_key_uid_label "$sig_val")
            warn "Only one GPG key found. Auto-selecting: $sig_val ($key_uid)" >&2
            GPG_KEY_ID="$sig_val"
            GPG_SIGNING_KEY="$sig_signer"
            _GPG_SIGNING_OWNER="$sig_val"
            export GPG_KEY_ID GPG_SIGNING_KEY _GPG_SIGNING_OWNER
            return 0
            ;;
        multiple-keys)
            ;;
        *)
            GPG_KEY_ID=""
            GPG_SIGNING_KEY=""
            _GPG_SIGNING_OWNER=""
            return 1
            ;;
    esac
    
    # Multiple keys: show all and prompt with timeout
    warn "Available GPG secret keys:" >&2
    for i in "${!KEYS[@]}"; do
        key_uid=$(_gpg_key_uid_label "${KEYS[$i]}")
        warn "$((i+1)). ${KEYS[$i]} ($key_uid)" >&2
    done
    if ! have_tty; then
        err "No interactive terminal: please set GPG_KEY_ID in headless mode."
        GPG_KEY_ID=""
        GPG_SIGNING_KEY=""
        _GPG_SIGNING_OWNER=""
        return 1
    fi
    
    warn "Multiple GPG keys found. Auto-selecting the first key in 10 seconds..." >&2
    warn "Press Enter to select now, or wait for auto-selection." >&2
    
    # Use read with timeout for user input
    if read -t 10 -r choice; then
        # User provided input
        if [[ -z "$choice" ]]; then
            # User just pressed Enter, select first key
            choice=1
        fi
    else
        # Timeout occurred, auto-select first key
        choice=1
        warn "Timeout reached. Auto-selecting the first GPG key." >&2
    fi
    
    # 10# keeps a typed 08 from being read as octal.
    if [[ ! "$choice" =~ ^[0-9]+$ ]] || (( 10#$choice < 1 || 10#$choice > ${#KEYS[@]} )); then
        err "Invalid selection."
        GPG_KEY_ID=""
        GPG_SIGNING_KEY=""
        _GPG_SIGNING_OWNER=""
        return 1
    fi
    
    choice=$((10#$choice))
    key_uid=$(_gpg_key_uid_label "${KEYS[$((choice-1))]}")
    GPG_KEY_ID="${KEYS[$((choice-1))]}"
    GPG_SIGNING_KEY="$GPG_KEY_ID"
    _GPG_SIGNING_OWNER="$GPG_KEY_ID"
    warn "Selected GPG key: ${KEYS[$((choice-1))]} ($key_uid)" >&2
    export GPG_KEY_ID GPG_SIGNING_KEY _GPG_SIGNING_OWNER
}

# Replace every validpgpkeys array with one line. When absent, insert it
# immediately after license= (falling back to EOF only if license= is missing).
# An empty key removes them (unsigned local/archive tarballs and VCS packages
# have no detached signature to check).
write_validpgpkeys() {
    local pkgbuild_file="$1"
    local key="${2:-}"
    local tmp="${pkgbuild_file}.tmp"
    LC_ALL=C awk -v key="$key" -v sq="'" "$_AWK_PKGBUILD_UNQUOTED"'
        function function_line(u) {
            if (!in_fn) {
                if (u ~ /^(function[[:space:]]+|[A-Za-z_][A-Za-z0-9_.+-]*[[:space:]]*\([[:space:]]*\))/) {
                    in_fn = (u !~ /\{.*\}[[:space:]]*;?[[:space:]]*$/)
                    return 1
                }
                return 0
            }
            if (u ~ /^}[[:space:]]*;?[[:space:]]*$/) in_fn = 0
            return 1
        }
        BEGIN { has_keys = 0 }
        FNR == 1 {
            in_fn = 0
            in_keys = 0
            in_license = 0
            written = 0
        }
        NR == FNR {
            u = unquoted($0)
            if (in_keys) {
                if (u ~ /\)[[:space:]]*$/) in_keys = 0
                next
            }
            if (function_line(u)) next
            if ($0 ~ /^[[:space:]]*validpgpkeys[[:space:]]*=/) {
                has_keys = 1
                in_keys = (u ~ /=[[:space:]]*\(/ && u !~ /\)[[:space:]]*$/)
            }
            next
        }
        in_keys {
            if (unquoted($0) ~ /\)[[:space:]]*$/) in_keys = 0
            next
        }
        in_license {
            print
            if (unquoted($0) ~ /\)[[:space:]]*$/) {
                in_license = 0
                if (key != "" && !has_keys && written == 0) {
                    print "validpgpkeys=(" sq key sq ")"
                    written = 1
                }
            }
            next
        }
        function_line(unquoted($0)) { print; next }
        /^[[:space:]]*validpgpkeys[[:space:]]*=/ {
            u = unquoted($0)
            in_keys = (u ~ /=[[:space:]]*\(/ && u !~ /\)[[:space:]]*$/)
            if (key != "" && written == 0) {
                print "validpgpkeys=(" sq key sq ")"
                written = 1
            }
            next
        }
        /^[[:space:]]*license[[:space:]]*=/ {
            print
            u = unquoted($0)
            if (u ~ /=[[:space:]]*\(/ && u !~ /\)[[:space:]]*$/) {
                in_license = 1
            } else if (key != "" && !has_keys && written == 0) {
                print "validpgpkeys=(" sq key sq ")"
                written = 1
            }
            next
        }
        { print }
        END {
            if (key != "" && written == 0) {
                print "validpgpkeys=(" sq key sq ")"
            }
        }
    ' "$pkgbuild_file" "$pkgbuild_file" >| "$tmp" || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$pkgbuild_file"
}
