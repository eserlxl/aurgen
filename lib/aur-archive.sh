#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Archive creation and source selection: the staged artifact writer, the maintainer
# file names a release must not overwrite, the tracked-file selector shared by aur and
# local mode, the directory a template expects its tarball to unpack into, the shell scanner
# that finds it, and the release tarball builder. A leaf library sourced by lib/modes/aur.sh,
# lib/modes/local.sh and lib/modes/git.sh (for the scanner); it reads the caller's dynamic
# scope (PROJECT_ROOT, ARCHIVE_MTIME, AURGEN_ERROR_LOG, PKGNAME, PKGVER) and never publishes
# anything.

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

# Shell scanner awk functions shared with modes/git.sh (requires -v sq="'").
# shellcheck disable=SC2016 # awk code that matches makepkg variables
_AURGEN_AWK_SHELL_SCANNER='
    # Shell scope scanner: feed every physical line to scope_line(), which returns L_fn and sets
    #   L_fn    1 when the line belongs to a function (header, body or closer)
    #   L_hdr   1 on a function header line (its name in L_name)
    #   L_open  1 when the function body opens on this line, L_close 1 when it closes
    #   L_top   1 when the line starts a top-level command
    #   L_code  1 when the line starts in shell code, not in a heredoc body or a quoted string
    #   L_quote the single or double quote the line starts in, "" in shell code, "h" elsewhere
    #   L_depth nesting depth at line start inside a function (1 is the body level)
    #   L_cond  1 when the line starts inside a compound command or continues a list
    #   L_words number of words on the line that can name a path relative to $srcdir, with the
    #           start of each in L_word[1..L_words] (see sc_start)
    # The context stack holds { group, ( subshell or substitution, r array, a arithmetic,
    # c case, p parameter expansion, and the quote kinds sq, ", A (ANSI-C) and B (backquote).
    function scope_reset() {
        sc_stk = ""; sc_fn = 0; sc_kw = 0; sc_cont = 0; sc_hd_n = 0; sc_hd_i = 0; sc_fnkw = 0
        sc_bs = 0; L_words = 0
    }
    function sc_top() { return substr(sc_stk, length(sc_stk)) }
    function sc_push(c,    d) {
        d = sc_subshells()
        sc_stk = sc_stk c
        # A subshell starts in the directory of its parent, and its own cd ends with it.
        if (c == "(") sc_moved[d + 1] = sc_moved[d]
        sc_name[length(sc_stk)] = ""
        sc_prev[length(sc_stk)] = ""
    }
    function sc_subshells(    t) { t = sc_stk; return gsub(/\(/, "", t) }
    function sc_pop(    c) {
        c = sc_top()
        sc_stk = substr(sc_stk, 1, length(sc_stk) - 1)
        if (sc_fn == 2 && length(sc_stk) == 0 && (c == "{" || c == "(")) {
            sc_fn = 0
            L_close = 1
        }
    }
    function sc_open(c) {
        if (sc_fn == 1 && sc_stk == "") {
            sc_fn = 2
            L_open = 1
        }
        sc_push(c)
    }
    # Consume a $-expansion starting at i; return the index of its last consumed character.
    function sc_dollar(s, i,    c, n) {
        c = substr(s, i + 1, 1)
        if (c == "(" && substr(s, i + 2, 1) == "(") { sc_push("a"); return i + 2 }
        if (c == "(") { sc_push("("); sc_cmd = 1; return i + 1 }
        if (c == "{") { sc_push("p"); return i + 1 }
        if (c == sq) { sc_push("A"); return i + 1 }
        if (c == "\"") { sc_push("\""); return i + 1 }
        if (c ~ /[@*#?$!0-9-]/) return i + 1
        n = length(s)
        while (i < n && substr(s, i + 1, 1) ~ /[A-Za-z0-9_]/) i++
        return i
    }
    # Record a heredoc delimiter whose operator << starts at i; return the last consumed index.
    function sc_heredoc(s, i,    j, n, c, d, strip) {
        n = length(s); j = i + 2; strip = 0; d = ""
        if (substr(s, j, 1) == "-") { strip = 1; j++ }
        while (j <= n && substr(s, j, 1) ~ /[[:space:]]/) j++
        for (; j <= n; j++) {
            c = substr(s, j, 1)
            if (c == sq) {
                for (j++; j <= n && substr(s, j, 1) != sq; j++) d = d substr(s, j, 1)
            } else if (c == "\"") {
                for (j++; j <= n && substr(s, j, 1) != "\""; j++) {
                    if (substr(s, j, 1) == "\\") j++
                    d = d substr(s, j, 1)
                }
            } else if (c == "\\") {
                j++; d = d substr(s, j, 1)
            } else if (c ~ /[[:space:];&|()<>]/) {
                break
            } else {
                d = d c
            }
        }
        if (d != "") {
            sc_hd_d[++sc_hd_n] = d
            sc_hd_t[sc_hd_n] = strip
        }
        return j - 1
    }
    function sc_word(w) {
        if (sc_top() == "c" && sc_casein && w == "in") { sc_casein = 0; sc_cmd = 1; return }
        # The name after "function" is followed by a body, so a command starts after it.
        if (sc_fnkw) { sc_fnkw = 0; sc_cmd = 1; return }
        if (!sc_cmd) return
        sc_cmd = 0
        if (w == "function") sc_fnkw = 1
        else if (w == "{") { sc_open("{"); sc_cmd = 1 }
        else if (w == "}") { if (sc_top() == "{") sc_pop() }
        else if (w ~ /^(if|while|until)$/) { sc_kw++; sc_cmd = 1 }
        else if (w ~ /^(for|select)$/) sc_kw++
        else if (w ~ /^(fi|done)$/) { if (sc_kw > 0) sc_kw-- }
        else if (w ~ /^(then|do|else|elif|!|time)$/) sc_cmd = 1
        else if (w == "case") { sc_push("c"); sc_casein = 1 }
        else if (w == "esac") { if (sc_top() == "c") sc_pop() }
    }
    # Read the first path component of the word at i, without its quotes and with expansions kept
    # whole, into W_COMP. W_END is the index after it; W_INQ is 1 when a double quote is open there.
    function sc_comp(s, i,    n, c, d) {
        n = length(s); d = 0; W_INQ = 0; W_COMP = ""
        for (; i <= n; i++) {
            c = substr(s, i, 1)
            if (c == "\"") { W_INQ = !W_INQ; continue }
            if (d == 0 && (c == "/" || (!W_INQ && c ~ /[[:space:];&|()<>]/))) break
            if (c == "{" && substr(s, i - 1, 1) == "$") d++
            else if (c == "}" && d > 0) d--
            W_COMP = W_COMP c
        }
        W_END = i
    }
    # Record the word at i in L_word when it can be a path relative to $srcdir, where makepkg starts
    # each phase: no cd to another directory ran before it, and it is not mere text (a printed
    # message, a link target, a case word, a here-string or a compared string).
    function sc_start(s, i,    k, d, name, prev) {
        k = length(sc_stk); d = sc_subshells()
        sc_comp(s, i)
        # The first word names the command, after any VAR=value prefix.
        if (sc_cmd || sc_name[k] ~ /^[A-Za-z_][A-Za-z0-9_]*\+?=/) { sc_name[k] = W_COMP; sc_prev[k] = "" }
        name = sc_name[k]; prev = sc_prev[k]
        sc_prev[k] = W_COMP
        if (!sc_moved[d] && !(sc_top() == "c" && sc_casein) &&
            name !~ /^(echo|printf|msg2?|plain|plainerr|warning|error|ln)$/ &&
            (name !~ /^(test|\[|\[\[)$/ || prev ~ /^-[^nz]$/) && prev !~ /^(=|==|!=|=~)$/ &&
            substr(s, 1, i - 1) !~ /<<<[[:space:]]*$/) L_word[++L_words] = i
        # After a cd, only a bare $srcdir is the directory the phase started in.
        if (name ~ /^(cd|pushd)$/ && prev == name)
            sc_moved[d] = !(W_COMP ~ /^\$(srcdir|\{srcdir\})$/ && substr(s, W_END) ~ /^\/?"?([[:space:];&|)]|$)/)
    }
    function sc_lex(s, i,    n, c, top, w, j, lastop) {
        n = length(s); lastop = 0; sc_bs = 0
        for (; i <= n; i++) {
            c = substr(s, i, 1)
            top = sc_top()
            if (top == sq) { if (c == sq) sc_pop(); continue }
            if (top == "A" || top == "B") {
                if (c == "\\") i++
                else if ((top == "A" && c == sq) || (top == "B" && c == bq)) sc_pop()
                continue
            }
            if (top == "\"" || top == "p") {
                if (c == "\\") i++
                else if (top == "\"" && c == "\"") sc_pop()
                else if (top == "p" && c == "}") sc_pop()
                else if (top == "p" && c == "\"") sc_push("\"")
                else if (top == "p" && c == sq && substr(sc_stk, length(sc_stk) - 1, 1) != "\"") sc_push(sq)
                else if (c == bq) sc_push("B")
                # Inside double quotes, a $ before a single or double quote is a literal $.
                else if (c == "$" && !(top == "\"" && (substr(s, i + 1, 1) == "\"" || substr(s, i + 1, 1) == sq))) i = sc_dollar(s, i)
                continue
            }
            # Shell code: top-level, group, subshell, substitution, array, arithmetic or case.
            if (c ~ /[[:space:]]/) continue
            if (c !~ /[;&|()<>#\\]/ && top != "a" && (i == 1 || substr(s, i - 1, 1) ~ /[[:space:];&|(<>]/)) sc_start(s, i)
            if (c == "\\") {
                if (i == n) { lastop = 1; sc_bs = 1 }
                else { i++; sc_cmd = 0; lastop = 0 }
                continue
            }
            if (c == "#" && top != "a" && (i == 1 || substr(s, i - 1, 1) ~ /[[:space:];&|()]/)) break
            lastop = 0
            if (c == sq) { sc_push(sq); sc_cmd = 0; continue }
            if (c == "\"") { sc_push("\""); sc_cmd = 0; continue }
            if (c == bq) { sc_push("B"); sc_cmd = 0; continue }
            if (c == "$") { i = sc_dollar(s, i); sc_cmd = 0; continue }
            if (c == "(") {
                if (i > 1 && substr(s, i - 1, 1) == "=") sc_push("r")
                else if (top == "c" && sc_cmd) { }
                else if (sc_cmd && substr(s, i + 1, 1) == "(") { sc_push("a"); i++ }
                else { sc_open("("); sc_cmd = 1; continue }
                sc_cmd = 0
                continue
            }
            if (c == ")") {
                # An empty () pair after a word is a function header; its body starts a command.
                if (top == "(" && sc_emptypair(s, i)) { sc_pop(); sc_cmd = 1; continue }
                if (top == "(" || top == "r") sc_pop()
                else if (top == "a" && substr(s, i + 1, 1) == ")") { sc_pop(); i++ }
                else if (top == "c") { sc_cmd = 1; continue }
                sc_cmd = 0
                continue
            }
            if (c == ";") {
                if (substr(s, i + 1, 1) ~ /[;&]/) i++
                if (substr(s, i + 1, 1) == "&") i++
                sc_cmd = 1
                continue
            }
            if (c == "&" || c == "|") {
                if (c == "&" && substr(s, i + 1, 1) == ">") { i++; continue }
                if (substr(s, i + 1, 1) ~ /[&|]/) i++
                sc_cmd = 1; lastop = 1
                continue
            }
            if (c == "<" || c == ">") {
                if (substr(s, i + 1, 1) == "(") { i++; sc_push("("); sc_cmd = 1; continue }
                if (c == "<" && substr(s, i, 3) == "<<<") { i += 2; continue }
                if (c == "<" && substr(s, i + 1, 1) == "<" && top != "a") { i = sc_heredoc(s, i); continue }
                continue
            }
            for (j = i; j <= n && substr(s, j, 1) !~ /[[:space:];&|()<>"$\\]/ && substr(s, j, 1) != sq && substr(s, j, 1) != bq; j++) { }
            w = substr(s, i, j - i)
            if (j > n || substr(s, j, 1) ~ /[[:space:];&|()<>]/) sc_word(w)
            else sc_cmd = 0
            i = j - 1
        }
        sc_cont = (lastop && !sc_quoted())
    }
    # True when the ) at i closes an empty ( pair opened by a plain word, not by $( <( or >(.
    function sc_emptypair(s, i,    j) {
        for (j = i - 1; j >= 1 && substr(s, j, 1) ~ /[[:space:]]/; j--) { }
        if (j < 2 || substr(s, j, 1) != "(") return 0
        if (substr(s, j - 1, 1) ~ /[$<>]/) return 0
        for (j--; j >= 1 && substr(s, j, 1) ~ /[[:space:]]/; j--) { }
        return (j >= 1 && substr(s, j, 1) !~ /[;&|()]/)
    }
    # True when a function name (L_name) is a phase, including the package_<name> of a split package.
    function phase_name(name) {
        return (name ~ /^(prepare|build|check|package(_.+)?)$/)
    }
    # True when the scanner sits inside a quoted string or a parameter expansion.
    function sc_quoted(    t) {
        t = sc_top()
        return (t == sq || t == "\"" || t == "A" || t == "B" || t == "p")
    }
    function scope_line(s,    t, top, start, name_re) {
        if (bq == "") bq = sprintf("%c", 96)
        L_hdr = 0; L_open = 0; L_close = 0; L_name = ""; L_words = 0
        L_depth = length(sc_stk)
        L_top = 0
        L_cond = 1
        if (sc_hd_i > 0) {
            L_fn = (sc_fn > 0); L_code = 0; L_quote = "h"
            t = s
            if (sc_hd_t[sc_hd_i]) sub(/^\t+/, "", t)
            if (t == sc_hd_d[sc_hd_i] && ++sc_hd_i > sc_hd_n) { sc_hd_i = 0; sc_hd_n = 0 }
            return L_fn
        }
        top = sc_top()
        L_code = (top == "" || top ~ /[{(rac]/)
        L_quote = (L_code ? "" : ((top == sq || top == "\"") ? top : "h"))
        L_cond = (sc_kw > 0 || sc_cont || index(sc_stk, "c") > 0)
        L_fn = (sc_fn > 0)
        start = 1
        # After a trailing backslash the line continues the same command.
        if (!sc_bs) sc_cmd = (L_code && top != "r" && top != "a")
        if (sc_fn == 0 && sc_stk == "") {
            L_top = 1
            name_re = "][:space:]|&;()<>$\"\\\\={}" sq bq
            name_re = "[^" name_re "#][^" name_re "]*"
            if (match(s, "^[[:space:]]*function[[:space:]]+" name_re "([[:space:]]*\\([[:space:]]*\\))?") ||
                match(s, "^[[:space:]]*" name_re "[[:space:]]*\\([[:space:]]*\\)")) {
                L_name = substr(s, RSTART, RLENGTH)
                start = RSTART + RLENGTH
                sub(/^[[:space:]]*(function[[:space:]]+)?/, "", L_name)
                sub(/[[:space:]]*(\([[:space:]]*\))?$/, "", L_name)
                L_hdr = 1; L_fn = 1; L_top = 0
                sc_fn = 1; sc_kw = 0; sc_cmd = 1; sc_moved[0] = 0
            }
        }
        sc_lex(s, start)
        if (sc_hd_n > 0 && !sc_quoted()) sc_hd_i = 1
        return L_fn
    }
'

# The writer takes its output path first. Recovery owns only newly installed paths.
aurgen_write_artifact() {
    local destination="$1" writer="$2" existed=0
    shift 2
    [[ -e "$destination" || -L "$destination" ]] && existed=1
    (
        local staged
        staged=$(mktemp -- "$(dirname -- "$destination")/.aurgen-artifact.XXXXXX") || exit 1
        trap 'rm -f -- "$staged"' EXIT
        "$writer" "$staged" "$@" || exit $?
        mv -fT -- "$staged" "$destination" || exit $?
        trap - EXIT
    ) || return $?
    if (( ! existed )); then
        # shellcheck disable=SC2034 # Read by _aurgen_on_mode_exit in bin/aurgen
        declare -ga _AURGEN_RUN_ARTIFACTS
        _AURGEN_RUN_ARTIFACTS+=("$destination")
    fi
}

# Print aur_integration.extra_files, one name per line, without changing the caller's AUR_* settings.
# Cleanup and the release collision check need that list alone, so the rest of the
# aur_integration section is not validated here: a bad deploy-only value (auto_push, ssh_key,
# keywords) must not stop local or git runs. The modes that deploy still validate every key
# through load_aur_integration_config.
_aurgen_configured_extra_files() (
    local lib_dir
    # The aur_integration parser needs the YAML helpers from config.sh. For either library, a
    # LIB_INSTALL_DIR without it (a test stub directory) falls back to this library's own.
    if ! declare -F _yaml_trim >/dev/null 2>&1; then
        lib_dir="${LIB_INSTALL_DIR:-}"
        if [[ -z "$lib_dir" || ! -f "$lib_dir/config.sh" ]]; then
            lib_dir="$(dirname -- "${BASH_SOURCE[0]}")"
        fi
        # shellcheck source=config.sh
        # shellcheck disable=SC1091
        . "$lib_dir/config.sh" || exit 1
    fi
    if ! declare -F load_aur_extra_files_config >/dev/null 2>&1; then
        lib_dir="${LIB_INSTALL_DIR:-}"
        if [[ -z "$lib_dir" || ! -f "$lib_dir/aur-integration.sh" ]]; then
            lib_dir="$(dirname -- "${BASH_SOURCE[0]}")"
        fi
        # shellcheck source=aur-integration.sh
        # shellcheck disable=SC1091
        . "$lib_dir/aur-integration.sh" || exit 1
    fi
    load_aur_extra_files_config >/dev/null || exit 1
    if (( ${#AUR_EXTRA_FILES[@]} )); then
        printf '%s\n' "${AUR_EXTRA_FILES[@]}"
    fi
)

# Fill the named associative array with the maintainer files kept in aur/, each name
# mapped to the key that lists it: package.local_sources or aur_integration.extra_files.
# With 'loaded', the extra files come from the AUR_EXTRA_FILES that mode_aur already
# loaded instead of a fresh read of aur_integration.
# Usage: _aurgen_maintainer_files <assoc name> [loaded]
# shellcheck disable=SC2004 # _maintainer names an associative array; $name is a key, not arithmetic
_aurgen_maintainer_files() {
    local name extra_list=""
    local -n _maintainer="$1"
    _maintainer=()
    if [[ "${2:-}" == loaded ]]; then
        for name in "${AUR_EXTRA_FILES[@]+"${AUR_EXTRA_FILES[@]}"}"; do
            extra_list+="$name"$'\n'
        done
    else
        extra_list=$(_aurgen_configured_extra_files) || return 1
    fi
    for name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        _maintainer[$name]=package.local_sources
    done
    while IFS= read -r name; do
        [[ -z "$name" || -n "${_maintainer[$name]:-}" ]] || _maintainer[$name]=aur_integration.extra_files
    done <<<"$extra_list"
}

# Fill the named associative array with every file in <dir> that cleanup keeps as maintainer
# data, so a release must never write over it: the configured package.local_sources and
# aur_integration.extra_files, the names the default aur/aurgen.install.yaml lists when -c
# selects another config and <dir> is aur/ itself, and every file in <dir> a configured
# symlink passes through. Each value says why the name is kept: the listing key, that key
# prefixed with "default:" for a default-config entry, or "symlink:<entry>" for a file the
# configured symlink <entry> resolves through. With 'loaded', the extra files come from the
# AUR_EXTRA_FILES that mode_aur already loaded. A list that cannot be read is reported as
# "<tag> Could not read ...; <refusal>." and returns 1.
# Usage: aurgen_protected_maintainer_files <dir> <assoc name> <tag> <refusal> [loaded]
aurgen_protected_maintainer_files() {
    local dir="$1" tag="$3" refusal="$4"
    _aurgen_maintainer_files "$2" "${5:-}" || {
        err "$tag Could not read aur_integration.extra_files; $refusal."
        return 1
    }
    _aurgen_default_maintainer_files "$dir" "$2" || {
        err "$tag Could not read the maintainer files in $AUR_DIR/aurgen.install.yaml; $refusal."
        return 1
    }
    _aurgen_protect_symlink_chains "$dir" "$2"
}

# Add to the named maintainer set the package.local_sources and aur_integration.extra_files
# of the project's default aur/aurgen.install.yaml when an alternate config (-c) is active
# and <dir> is aur/ itself: maintainer files stay in aur/ whichever config a run selects,
# so a name only the default config lists must survive cleanup and release writes too. Only
# those two lists are read, so the caller's PKG_* and AUR_* settings stay as loaded and a
# part of the default config the run does not use (an unfinished copy rule) does not block it.
# Usage: _aurgen_default_maintainer_files <dir> <assoc name>
# shellcheck disable=SC2004 # _default_maintainer names an associative array; keys are file names
_aurgen_default_maintainer_files() {
    local dir="$1" default key name listed
    local -n _default_maintainer="$2"
    [[ -n "${AURGEN_CONFIG_FILE:-}" && -n "${AUR_DIR:-}" && "$dir" -ef "$AUR_DIR" ]] || return 0
    default="$AUR_DIR/aurgen.install.yaml"
    [[ -f "$default" ]] || return 0
    [[ "$AURGEN_CONFIG_FILE" == "$default" || "$AURGEN_CONFIG_FILE" -ef "$default" ]] && return 0
    listed=$(_aurgen_read_maintainer_lists "$default") || return 1
    while IFS=$'\t' read -r key name; do
        [[ -z "$name" || -n "${_default_maintainer[$name]:-}" ]] || _default_maintainer[$name]="default:$key"
    done <<<"$listed"
}

# Print the package.local_sources and aur_integration.extra_files entries of <config>, one
# "<key><TAB><name>" line each, checked by the same rules as a full load. Every other
# section and key is skipped. Runs in a subshell, so no PKG_* or AUR_* setting changes.
# Usage: _aurgen_read_maintainer_lists <config>
_aurgen_read_maintainer_lists() (
    local config="$1" lib_dir line section="" key="" value name
    local -a extra=()
    if ! declare -F _pkg_set_inline >/dev/null 2>&1 || ! declare -F _aur_parse_extra_files >/dev/null 2>&1; then
        lib_dir="${LIB_INSTALL_DIR:-}"
        if [[ -z "$lib_dir" || ! -f "$lib_dir/config.sh" || ! -f "$lib_dir/aur-integration.sh" ]]; then
            lib_dir="$(dirname -- "${BASH_SOURCE[0]}")"
        fi
        # shellcheck disable=SC1091
        . "$lib_dir/config.sh" || exit 1
        # shellcheck disable=SC1091
        . "$lib_dir/aur-integration.sh" || exit 1
    fi
    local LC_ALL=C
    if [[ ! -r "$config" ]]; then
        err "[config] Configuration file is not readable: $config"
        exit 1
    fi
    PKG_LOCAL_SOURCES=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        line="$(_yaml_strip_comment "$line")"
        [[ -z "${line//[[:space:]]}" ]] && continue
        if [[ "$line" != [[:space:]]* ]]; then
            section=""
            key=""
            [[ "$line" =~ ^([a-zA-Z_][a-zA-Z0-9_]*):[[:space:]]*$ ]] && section="${BASH_REMATCH[1]}"
            continue
        fi
        [[ "$section" == package || "$section" == aur_integration ]] || continue
        # A block-list item belongs to the last key header.
        if [[ "$line" =~ ^[[:space:]]*-[[:space:]]*(.*)$ ]]; then
            value="$(_yaml_trim "$(_yaml_unquote "$(_yaml_trim "${BASH_REMATCH[1]}")")")"
            [[ -n "$value" ]] || continue
            case "$section:$key" in
                package:local_sources) _pkg_add local_sources "$value" || exit 1 ;;
                aur_integration:extra_files)
                    _aur_parse_extra_files "$value" || exit 1
                    extra+=("${AUR_EXTRA_FILES[@]+"${AUR_EXTRA_FILES[@]}"}")
                    ;;
            esac
            continue
        fi
        if [[ ! "$line" =~ ^[[:space:]]+([^:]+):[[:space:]]*(.*)$ ]]; then
            key=""
            continue
        fi
        key="$(_yaml_trim "${BASH_REMATCH[1]}")"
        value="$(_yaml_trim "${BASH_REMATCH[2]}")"
        case "$section:$key" in
            package:local_sources) _pkg_set_inline local_sources "$value" || exit 1 ;;
            aur_integration:extra_files)
                value="$(_yaml_trim "$(_yaml_unquote "$value")")"
                [[ -n "$value" ]] || continue
                _aur_parse_extra_files "$value" || exit 1
                extra+=("${AUR_EXTRA_FILES[@]+"${AUR_EXTRA_FILES[@]}"}")
                ;;
        esac
    done < "$config" || exit 1
    for name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        printf 'package.local_sources\t%s\n' "$name"
    done
    for name in "${extra[@]+"${extra[@]}"}"; do
        printf 'aur_integration.extra_files\t%s\n' "$name"
    done
)

# Add to the named maintainer set every file directly in <dir> that a configured
# maintainer symlink passes through: each intermediate link and the final target.
# Removing or replacing any of them would leave the configured entry dangling or changed,
# and nothing backs them up. The walk is bounded, so a symlink cycle cannot hang it; a
# broken or external link simply ends it, and later validation still reports the entry.
# Usage: _aurgen_protect_symlink_chains <dir> <assoc name>
# shellcheck disable=SC2004 # _chain_maintainer names an associative array; keys are file names
_aurgen_protect_symlink_chains() {
    local dir="$1" physical name path link parent base hops
    local -n _chain_maintainer="$2"
    local -a names=("${!_chain_maintainer[@]}")
    physical=$(realpath -e -- "$dir" 2>/dev/null) || return 0
    for name in "${names[@]+"${names[@]}"}"; do
        path="$dir/$name"
        for (( hops = 0; hops < 40; hops++ )); do
            [[ -L "$path" ]] || break
            link=$(readlink -- "$path") || break
            # A relative target resolves against the physical directory holding the link.
            parent=$(realpath -e -- "${path%/*}" 2>/dev/null) || break
            [[ "$link" == /* ]] || link="${parent%/}/$link"
            path="$link"
            base="${path##*/}"
            [[ -n "$base" && "$base" != . && "$base" != .. ]] || break
            parent=$(realpath -e -- "${path%/*}" 2>/dev/null) || break
            if [[ "$parent" == "$physical" && -z "${_chain_maintainer[$base]:-}" ]]; then
                _chain_maintainer[$base]="symlink:$name"
            fi
        done
    done
}

# Refuse a release whose tarball name, or a detached signature name aurgen writes for
# it (.sig or .asc), is a file aurgen_protected_maintainer_files keeps in <dir>: cleanup
# and failure recovery keep that file, so writing the release artifact into <dir> would
# overwrite it for good.
# Usage: aurgen_check_release_collisions <mode> <dir> <tarball name> [loaded]
aurgen_check_release_collisions() {
    local mode="$1" dir="$2" tarball="$3" name why
    local -A maintainer=()
    aurgen_protected_maintainer_files "$dir" maintainer "[$mode]" "refusing to write release files" "${4:-}" || return 1
    for name in "$tarball" "$tarball.sig" "$tarball.asc"; do
        why="${maintainer[$name]:-}"
        case "$why" in
            '') continue ;;
            default:*)
                err "[$mode] $name is listed in ${why#default:} of $AUR_DIR/aurgen.install.yaml, which keeps it in aur/ under any config, but aurgen writes a release file of that name; rename the file in aur/ and that ${why#default:} entry."
                ;;
            symlink:*)
                err "[$mode] $name is a file the maintainer symlink $dir/${why#symlink:} resolves through, but aurgen writes a release file of that name; rename the file in aur/ and repoint the link."
                ;;
            *)
                err "[$mode] $name is listed in $why, but aurgen writes a release file of that name; rename the file in aur/ and its $why entry."
                ;;
        esac
        return 1
    done
}

# Print the directory <template> expects its tarball to unpack into, or nothing for a flat
# tarball. Archive, signed-tag and some hand-written functions cd into $srcdir/<dir>, or name the
# relative $pkgname-$pkgver in a cd or another word, which a flat tarball leaves missing. local
# and aur mode both take their layout from here.
# Usage: aurgen_template_source_dir <template>
aurgen_template_source_dir() {
    local template="$1" cd_line="" source_dir="" stamped=0 release_awk
    [[ -f "$template" ]] || return 0
    [[ ! -f "${template%/*}/.PKGBUILD.0.stamp" ]] || stamped=1
    # The package() of a generated (stamped) release template never changes directory, so its
    # tarball is flat: any cd there is a configured line that enters a project subdirectory.
    if (( stamped )) && [[ "${PKG_SOURCE:-release}" == release ]]; then
        return 0
    fi
    # A cd into the source root counts (its first component names the version or the
    # package); in a generated archive or signed-tag template the first one comes from
    # write_source_cd. Else the relative release cd of a hand-written template counts, then any
    # other phase word that names that directory (cmake -S "$pkgname-$pkgver"), then build()'s
    # own leading cd "$srcdir/<dir>"; a prepare() line such as cd "$srcdir/vendor" does not.
    # shellcheck disable=SC2016 # $srcdir is the makepkg variable written by write_source_cd
    cd_line=$(grep -m1 -E '^[[:space:]]*cd[[:space:]]+"\$srcdir/([^"/]*pkgver[^"/]*|\$pkgname|\$\{pkgname\})(/[^"]*)?"' "$template" || true)
    if [[ -z "$cd_line" ]] && (( ! stamped )); then
        # makepkg starts each phase in $srcdir, so only the first cd of a phase, or the one after
        # a bare cd "$srcdir", is relative to it. git mode reads the same form (rel_cd_parts in
        # modes/git.sh). A match is printed in the "$srcdir/<dir>" form resolved below.
        # shellcheck disable=SC2016 # awk code that matches makepkg variables
        release_awk='
            # Print a path component when it is the package name followed by $pkgver.
            function release_dir(comp,    base) {
                base = comp
                if (!sub(/[-_]v?\$(pkgver|\{pkgver\})$/, "", base)) return 0
                # An unbraced $pkgname_ is another variable.
                if (base != pkgname && base != "${pkgname}" && (base != "$pkgname" || comp ~ /^\$pkgname_/)) return 0
                print "cd \"$srcdir/" comp "\""
                return 1
            }
        '
        cd_line=$(awk -v pkgname="$PKGNAME" "$release_awk$_AWK_PKGBUILD_HEADERS"'
            function release_cd(line) {
                sub(/^[[:space:]]*cd[[:space:]]+/, "", line)
                gsub(/"/, "", line)
                sub(/[\/[:space:];&|()<>].*/, "", line)
                return release_dir(line)
            }
            phase_header($0) {
                in_phase = 1
                one_line = ($0 ~ /\}[[:space:]]*$/)
                $0 = substr($0, RLENGTH + 1)
                sub(/^[[:space:]]*\{?/, "")
            }
            /^\}/ { in_phase = 0 }
            !in_phase { next }
            /^[[:space:]]*cd([[:space:];&|]|$)/ &&
            !/^[[:space:]]*cd[[:space:]]+"?\$(srcdir|\{srcdir\})"?\/?"?[[:space:]]*([;&|#]|$)/ {
                if (release_cd($0)) exit
                in_phase = 0
            }
            one_line { in_phase = 0; one_line = 0 }
        ' "$template") || return 1
        # git mode rewrites the same words (clone_words in modes/git.sh).
        [[ -n "$cd_line" ]] || cd_line=$(LC_ALL=C awk -v pkgname="$PKGNAME" -v sq="'" \
            "$release_awk$_AURGEN_AWK_SHELL_SCANNER"'
            BEGIN { scope_reset() }
            { scope_line($0) }
            L_hdr { in_phase = phase_name(L_name) }
            L_fn && in_phase {
                for (i = 1; i <= L_words; i++) {
                    sc_comp($0, L_word[i])
                    if (release_dir(W_COMP)) exit
                }
            }
        ' "$template") || return 1
    fi
    if [[ -z "$cd_line" ]] && (( ! stamped )); then
        cd_line=$(awk "$_AWK_PKGBUILD_HEADERS"'
            /^build/ && phase_header($0) { in_build = 1; next }
            in_build && /^}/ { exit }
            in_build && /^[[:space:]]*(#.*)?$/ { next }
            in_build && /^[[:space:]]*\{[[:space:]]*$/ { next }
            in_build {
                if ($0 ~ /^[[:space:]]*cd[[:space:]]+"\$srcdir\/[^"]+"/) print
                exit
            }
        ' "$template") || return 1
    fi
    [[ -n "$cd_line" ]] || return 0
    source_dir=${cd_line#*\"\$srcdir/}
    source_dir=${source_dir%%[\"/]*}
    source_dir=${source_dir//\$\{pkgver\}/$PKGVER}
    source_dir=${source_dir//\$pkgver/$PKGVER}
    source_dir=${source_dir//\$\{pkgname\}/$PKGNAME}
    source_dir=${source_dir//\$pkgname/$PKGNAME}
    # $srcdir itself and its parent are not directories a tarball may create.
    [[ "$source_dir" != . && "$source_dir" != .. ]] || return 0
    printf '%s\n' "$source_dir"
}

# Archive of one git ref: the published asset must be that ref, not the working tree.
# It is flat unless a source directory (aurgen_template_source_dir) is given to hold every member.
# Usage: aur_create_tarball <ref> <output> [source dir]
aur_create_tarball() {
    aurgen_write_artifact "$2" _aur_write_tarball "$1" "${3:-}"
}

# Define filter_pkgbuild_sources when this file is sourced without the metadata helpers.
_aur_load_source_filter() {
    local _meta_dir
    declare -F filter_pkgbuild_sources >/dev/null 2>&1 && return 0
    _meta_dir="${LIB_INSTALL_DIR:-}"
    if [[ -z "$_meta_dir" || ! -f "$_meta_dir/project-metadata.sh" ]]; then
        _meta_dir="$(dirname -- "${BASH_SOURCE[0]}")"
    fi
    # shellcheck source=project-metadata.sh
    # shellcheck disable=SC1091
    . "$_meta_dir/project-metadata.sh"
}

# ls-files --stage and ls-tree -r both put the mode first and a tab before the raw path.
aurgen_select_archive_files() (
    set -o pipefail
    local mode="$1" selected="$2" scratch submodules file
    shift 2
    _aur_load_source_filter || exit 1
    scratch=$(mktemp -d) || exit 1
    trap 'rm -rf -- "$scratch"' EXIT
    submodules="$scratch/submodules"
    if ! git -C "$PROJECT_ROOT" "$@" |
        LC_ALL=C awk -v RS='\0' -v mode="$mode" '
            /\n/ {
                print "[" mode "] A tracked file name contains a newline; refusing to build the archive." > "/dev/stderr"
                exit 1
            }
            {
                path = substr($0, index($0, "\t") + 1)
                if ($1 == "160000") print path > "/dev/fd/3"
                print path
            }' 3>| "$submodules" > "$scratch/paths" ||
        ! filter_pkgbuild_sources "$submodules" < "$scratch/paths" >| "$selected"; then
        err "[$mode] Failed to list project files"
        exit 1
    fi
    # An archive or signed-tag aur run only checks the selection; it builds no tarball from it.
    if [[ "$mode" == local || "${PKG_SOURCE:-release}" == release ]] &&
        declare -F pkg_recipe_kept_files >/dev/null 2>&1; then
        while IFS= read -r file; do
            log "[$mode] Keeping $file in the tarball because a recipe line names it; list it in package.exclude to drop it."
        done < <(pkg_recipe_kept_files "$submodules" < "$selected")
    fi

    [[ -s "$submodules" ]] || exit 0
    LC_ALL=C awk -v mode="$mode" '
        NR == FNR { links[$0] = 1; next }
        $0 in links {
            printf "[%s] Cannot archive selected submodule \"%s\".\n", mode, $0 > "/dev/stderr"
            exit 1
        }' "$submodules" "$selected"
)

# Check whether passing all selected paths to git archive fits within execve argv limits.
_aur_paths_fit_argv() {
    local LC_ALL=C
    local selected="$1" mtime="$2" object_id="$3"
    local stack_kb arg_max path_bytes max_path env_bytes fixed
    stack_kb=$(ulimit -s 2>/dev/null || true)
    arg_max=131072
    if [[ "$stack_kb" =~ ^[0-9]+$ ]]; then
        arg_max=$(( stack_kb * 256 ))
        (( arg_max < 131072 )) && arg_max=131072
        (( arg_max > 2097152 )) && arg_max=2097152
    elif [[ "$stack_kb" == unlimited ]]; then
        arg_max=2097152
    fi
    IFS=' ' read -r path_bytes max_path env_bytes < <(
        LC_ALL=C awk '
            BEGIN { for (k in ENVIRON) env += length(k) + length(ENVIRON[k]) + 10 }
            { len = length($0); bytes += len + 9; if (len > max) max = len }
            END { printf "%d %d %d\n", bytes + 0, max + 0, env + 0 }
        ' "$selected"
    ) || return 1
    fixed=$(( 16384 + ${#PROJECT_ROOT} + ${#mtime} + ${#object_id} ))
    (( max_path < 131000 && path_bytes + env_bytes + fixed < arg_max ))
}

# Build a private gitdir whose info/attributes marks unselected paths and unreachable
# directories export-ignore so Git excludes them before expanding attributes.
_aur_build_archive_exclusions() {
    local object_id="$1" selected="$2" scratch="$3" priv="$4"
    local -n _excl_status="$5" _excl_obj_dir="$6"
    local rev_out repo_git_dir="" repo_common_dir="" repo_obj_dir="" repo_attr_path=""
    rev_out=$(git -C "$PROJECT_ROOT" rev-parse --path-format=absolute \
        --git-dir --git-common-dir --git-path objects --git-path info/attributes) || return 1
    {
        IFS= read -r repo_git_dir
        IFS= read -r repo_common_dir
        IFS= read -r repo_obj_dir
        IFS= read -r repo_attr_path
    } <<< "$rev_out"
    [[ -n "$repo_git_dir" && -n "$repo_common_dir" && -n "$repo_obj_dir" && -n "$repo_attr_path" ]] || return 1
    # shellcheck disable=SC2034 # Written through nameref _excl_obj_dir
    _excl_obj_dir="$repo_obj_dir"

    local ignored_dirs="$scratch/ignored-dirs"
    : >| "$ignored_dirs"
    # Match git archive's directory check by querying candidate ancestors with a trailing slash.
    perl -C0 -e '
        use strict;
        use warnings;
        open my $fh, "<:raw", $ARGV[0] or die $!;
        binmode STDOUT, ":raw";
        my %seen;
        while (my $line = <$fh>) {
            chomp $line;
            while ($line =~ s{/[^/]+$}{}) {
                last if $seen{$line}++;
                print "$line/\0";
            }
        }
        close $fh or die $!;
    ' "$selected" |
        git -C "$PROJECT_ROOT" check-attr --source="$object_id" --stdin -z export-ignore |
        perl -C0 -e '
            use strict;
            use warnings;
            binmode STDIN, ":raw";
            binmode STDOUT, ":raw";
            local $/ = "\0";
            while (defined(my $path = <STDIN>)) {
                my $attr = <STDIN>;
                my $val  = <STDIN>;
                die "truncated check-attr output\n" unless defined $attr && defined $val;
                chomp($path, $attr, $val);
                if ($val eq "set") {
                    $path =~ s{/$}{};
                    print "$path\n";
                }
            }
        ' >| "$ignored_dirs" || return 1

    # shellcheck disable=SC2034 # Written through nameref _excl_status
    _excl_status=$(
        git -C "$PROJECT_ROOT" ls-tree -r -t -z "$object_id" |
            perl -C0 -e '
                use strict;
                use warnings;
                binmode STDIN, ":raw";
                binmode STDOUT, ":raw";
                my ($selected_file, $ignored_file, $git_dir, $common_dir, $obj_dir, $attr_path, $priv) = @ARGV;

                my %selected;
                open my $sfh, "<:raw", $selected_file or die $!;
                while (my $line = <$sfh>) {
                    chomp $line;
                    $selected{$line} = 1;
                }
                close $sfh or die $!;

                my %ignored_dir;
                open my $ifh, "<:raw", $ignored_file or die $!;
                while (my $line = <$ifh>) {
                    chomp $line;
                    $ignored_dir{$line} = 1;
                }
                close $ifh or die $!;

                my %reachable = ("" => 1);
                for my $path (keys %selected) {
                    my @parts = split m{/}, $path, -1;
                    pop @parts;
                    my @anc;
                    my $cur = "";
                    my $pruned = 0;
                    for my $part (@parts) {
                        $cur = $cur eq "" ? $part : "$cur/$part";
                        if ($ignored_dir{$cur}) {
                            $pruned = 1;
                            last;
                        }
                        push @anc, $cur;
                    }
                    if (!$pruned) {
                        $reachable{$_} = 1 for @anc;
                    }
                }

                my ($attr_fh, $attr_bytes) = (undef, 0);
                my ($has_rules, $overflow) = (0, 0);
                my $max_line = 2047;
                my $max_file = 100 * 1024 * 1024;

                my $init_priv = sub {
                    return if defined $attr_fh;
                    mkdir $priv, 0700 or die "mkdir $priv: $!";
                    mkdir "$priv/info", 0700 or die "mkdir $priv/info: $!";
                    opendir my $cdh, $common_dir or die "opendir $common_dir: $!";
                    my %skip = map { $_ => 1 } (".", "..", "info", "HEAD", "index", "worktrees", "commondir", "config.worktree", "objects");
                    while (defined(my $name = readdir $cdh)) {
                        next if $skip{$name};
                        symlink "$common_dir/$name", "$priv/$name" or die "symlink $name: $!";
                    }
                    closedir $cdh or die $!;
                    symlink $obj_dir, "$priv/objects" or die "symlink objects: $!";
                    if (-e "$git_dir/config.worktree") {
                        symlink "$git_dir/config.worktree", "$priv/config.worktree" or die "symlink config.worktree: $!";
                    }
                    open my $hsrc, "<:raw", "$git_dir/HEAD" or die "open HEAD: $!";
                    open my $hdst, ">:raw", "$priv/HEAD" or die "write HEAD: $!";
                    while (read $hsrc, my $buf, 8192) {
                        print $hdst $buf or die $!;
                    }
                    close $hsrc or die $!;
                    close $hdst or die $!;
                    if (-d "$common_dir/info") {
                        opendir my $idh, "$common_dir/info" or die "opendir $common_dir/info: $!";
                        while (defined(my $name = readdir $idh)) {
                            next if $name eq "." || $name eq ".." || $name eq "attributes";
                            symlink "$common_dir/info/$name", "$priv/info/$name" or die "symlink info/$name: $!";
                        }
                        closedir $idh or die $!;
                    }
                    open $attr_fh, ">:raw", "$priv/info/attributes" or die "write info/attributes: $!";
                    if (-f $attr_path) {
                        open my $asrc, "<:raw", $attr_path or die "open $attr_path: $!";
                        my $last = "";
                        while (read $asrc, my $buf, 65536) {
                            print $attr_fh $buf or die $!;
                            $attr_bytes += length($buf);
                            $last = substr($buf, -1);
                        }
                        close $asrc or die $!;
                        if ($attr_bytes > 0 && $last ne "\n") {
                            print $attr_fh "\n" or die $!;
                            $attr_bytes += 1;
                        }
                    }
                };

                my $emit_rule = sub {
                    my ($path) = @_;
                    my $w = "/" . $path;
                    $w =~ s/([\\*?\[])/\\$1/g;
                    $w =~ s/\\/\\\\/g;
                    $w =~ s/"/\\"/g;
                    $w =~ s/([\x00-\x1f\x7f])/sprintf("\\%03o", ord($1))/ge;
                    my $rule = "\"$w\" export-ignore\n";
                    $init_priv->();
                    if (length($rule) > $max_line || $attr_bytes + length($rule) > $max_file) {
                        $overflow = 1;
                        return;
                    }
                    print $attr_fh $rule or die $!;
                    $attr_bytes += length($rule);
                    $has_rules = 1;
                };

                local $/ = "\0";
                while (my $rec = <STDIN>) {
                    chomp $rec;
                    my ($meta, $path) = split /\t/, $rec, 2;
                    die "malformed ls-tree record\n" unless defined $path;
                    my (undef, $type) = split / /, $meta, 3;
                    my $parent = $path =~ m{^(.*)/[^/]+$}s ? $1 : "";
                    if ($type eq "tree") {
                        if (!$reachable{$path} && $reachable{$parent} && !$ignored_dir{$path}) {
                            $emit_rule->($path);
                        }
                    } else {
                        if (!$selected{$path} && $reachable{$parent}) {
                            $emit_rule->($path);
                        }
                    }
                }

                if (defined $attr_fh) {
                    close $attr_fh or die $!;
                }
                if ($overflow) {
                    print "overflow\n";
                } elsif ($has_rules) {
                    print "rules\n";
                } else {
                    print "none\n";
                }
            ' "$selected" "$ignored_dirs" "$repo_git_dir" "$repo_common_dir" "$repo_obj_dir" "$repo_attr_path" "$priv"
    ) || return 1
}

_aur_write_tarball() {
    local out="$1" ref="$2" prefix="${3:+$3/}"
    (
        set -euo pipefail
        unset CI TAR_OPTIONS PERL_UNICODE GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS GIT_LITERAL_PATHSPECS
        trap '' ERR
        local scratch typeflag object_id="" excl_status="" obj_dir="" priv=""
        local -a paths=()
        scratch=$(mktemp -d) || exit 1
        trap 'rm -rf -- "$scratch"' EXIT
        # Pin a symbolic ref once so path selection and archiving read the same revision.
        if ! object_id=$(git -C "$PROJECT_ROOT" rev-parse -q --verify --end-of-options "${ref}^{commit}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$object_id" ]]; then
            if ! object_id=$(git -C "$PROJECT_ROOT" rev-parse -q --verify --end-of-options "${ref}^{tree}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$object_id" ]]; then
                err "[aur] Failed to resolve git revision \"$ref\""
                exit 1
            fi
        fi
        aurgen_select_archive_files aur "$scratch/selected" ls-tree -r -z "$object_id" || exit 1
        # shellcheck disable=SC2154 # mode_aur sets this from SOURCE_DATE_EPOCH or the ref commit time
        local mtime="$ARCHIVE_MTIME"
        local -a archive_args=(--format=tar "$mtime")
        [[ -z "$prefix" ]] || archive_args+=("--prefix=$prefix")
        if [[ ! -s "$scratch/selected" ]]; then
            tar "$mtime" -cf - --files-from=/dev/null | gzip -n >| "$out"
            exit $?
        fi
        if _aur_paths_fit_argv "$scratch/selected" "$mtime" "$object_id"; then
            mapfile -t paths < "$scratch/selected"
            git --literal-pathspecs -C "$PROJECT_ROOT" archive "${archive_args[@]}" "$object_id" -- "${paths[@]}" | gzip -n >| "$out"
            exit $?
        fi
        priv="$scratch/gitdir"
        _aur_build_archive_exclusions "$object_id" "$scratch/selected" "$scratch" "$priv" excl_status obj_dir || exit 1
        if [[ "$excl_status" == none ]]; then
            git -C "$PROJECT_ROOT" archive "${archive_args[@]}" "$object_id" | gzip -n >| "$out"
            exit $?
        fi
        if [[ "$excl_status" == rules ]]; then
            (
                unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE
                GIT_OBJECT_DIRECTORY="$obj_dir" \
                    git -C "$PROJECT_ROOT" --bare --git-dir="$priv" archive "${archive_args[@]}" "$object_id"
            ) | gzip -n >| "$out"
            exit $?
        fi
        (
            unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE
            GIT_OBJECT_DIRECTORY="$obj_dir" \
                git -C "$PROJECT_ROOT" --bare --git-dir="$priv" archive "${archive_args[@]}" "$object_id"
        ) > "$scratch/archive" || exit 1
        # Fallback for exclusion rules exceeding Git's attributes line or file size limit.
        tar --quoting-style=literal -tf "$scratch/archive" |
            LC_ALL=C ARCHIVE_PREFIX="$prefix" awk 'FILENAME == "-" { drop[$0] = 1; next }
            {
                path = ENVIRON["ARCHIVE_PREFIX"] $0
                delete drop[path]
                delete drop[path "/"]
                while (sub(/\/[^/]+$/, "", path) && (path "/" in drop)) delete drop[path "/"]
            }
            END { for (path in drop) printf "%s%c", path, 0 }' - "$scratch/selected" > "$scratch/remove" || exit 1
        if [[ ! -s "$scratch/remove" ]]; then
            gzip -n < "$scratch/archive" >| "$out"
            exit $?
        fi
        # GNU tar drops the global pax header (type 'g' at byte 156). Pass Git's
        # header and its single payload block through, then restore its 10 KiB padding.
        typeflag=$(head -c 157 "$scratch/archive" | tail -c 1) || exit 1
        {
            if [[ "$typeflag" == g ]]; then
                head -c 1024 || exit 1
            fi
            tar --delete -b1 -f - --no-recursion --no-wildcards --null -T "$scratch/remove"
        } < "$scratch/archive" | perl -C0 -pe '
            BEGIN { binmode STDIN, ":raw"; binmode STDOUT, ":raw"; $/ = \10240 }
            $size += length($_);
            END { print "\0" x (-$size % 10240) }
        ' | gzip -n >| "$out"
    )
}
