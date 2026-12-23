#!/bin/bash
# Read-only project metadata, license, source-filter, and build-system detection for aurgen
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later

# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

set -euo pipefail

_project_metadata_lib_dir="${LIB_INSTALL_DIR:-$(dirname "${BASH_SOURCE[0]}")}"
if [[ ! -f "$_project_metadata_lib_dir/manifest-read.sh" ]]; then
    _project_metadata_lib_dir="$(dirname "${BASH_SOURCE[0]}")"
fi
if ! declare -F aurgen_ls_files >/dev/null 2>&1; then
    # Same as lib/helpers.sh, for callers that source this file alone.
    aurgen_ls_files() { local root="$1"; shift; git -C "$root" ls-files -z "$@" | perl -0ne 'chomp; print "$_\n" unless /\n/'; }
fi
if ! declare -F pyproject_is_pep517 >/dev/null 2>&1; then
    # The manifest readers live in a leaf library; lib/detect-deps.sh sources this
    # file, never the other way round.
    # shellcheck source=lib/manifest-read.sh
    # shellcheck disable=SC1091
    . "$_project_metadata_lib_dir/manifest-read.sh"
fi
unset _project_metadata_lib_dir

# Map a license file to an SPDX expression. An SPDX-License-Identifier line wins.
# Titles are ordered so AGPL/LGPL are not read as GPL, and BSD is not read as MIT
# (the BSD grant says "are permitted", which used to match a bare MIT search).
# Usage: detect_license_spdx <file>
detect_license_spdx() {
    local -x LC_ALL=C
    local file="$1"
    local expression

    if expression=$(awk '
        match(tolower($0), /spdx-license-identifier:[[:space:]]*/) {
            expr = substr($0, RSTART + RLENGTH)
            sub(/[[:space:]]*(\*\/|-->).*$/, "", expr)
            sub(/[[:space:]]+$/, "", expr)
            gsub(/\t/, " ", expr) # Tabs delimit detect_project_license fields.
            if (expr != "") { print expr; exit }
        }
    ' "$file") && [[ -n "$expression" ]]; then
        printf '%s\n' "$expression"
        return 0
    fi
    if grep -qF 'GNU AFFERO' "$file"; then
        printf '%s\n' 'AGPL-3.0-or-later'
        return 0
    fi
    if grep -qF 'GNU LESSER' "$file"; then
        if grep -qF 'Version 3' "$file"; then
            printf '%s\n' 'LGPL-3.0-or-later'
        elif grep -qF 'Version 2.1' "$file"; then
            printf '%s\n' 'LGPL-2.1-or-later'
        else
            printf '%s\n' 'custom'
        fi
        return 0
    fi
    if grep -qF 'GNU GENERAL PUBLIC LICENSE' "$file"; then
        if grep -qF 'Version 3' "$file"; then
            printf '%s\n' 'GPL-3.0-or-later'
        elif grep -qF 'Version 2' "$file"; then
            printf '%s\n' 'GPL-2.0-or-later'
        else
            printf '%s\n' 'custom'
        fi
        return 0
    fi
    if grep -qF 'Apache License' "$file" && grep -qF 'Version 2.0' "$file"; then
        printf '%s\n' 'Apache-2.0'
        return 0
    fi
    if grep -qF 'MIT License' "$file" || grep -qF 'Permission is hereby granted, free of charge' "$file"; then
        printf '%s\n' 'MIT'
        return 0
    fi
    if grep -qF 'Redistribution and use in source and binary forms' "$file"; then
        if grep -qF 'Neither the name' "$file"; then
            printf '%s\n' 'BSD-3-Clause'
        else
            printf '%s\n' 'BSD-2-Clause'
        fi
        return 0
    fi
    printf '%s\n' 'custom'
}

# Root-level license file names, in the order detection and package() try them.
# GitHub projects often use LICENSE.md, which the *.md exclusion below would drop.
LICENSE_FILE_NAMES=(LICENSE LICENSE.txt LICENSE.md LICENCE COPYING COPYING.md)

# Match exact kept paths or directory prefixes ending in a slash.
pkg_path_is_kept() {
    local file="$1"
    local name
    for name in ${PKG_KEEP[@]+"${PKG_KEEP[@]}"}; do
        if [[ "$file" == "$name" || ( "$name" == */ && "$file" == "$name"* ) ]]; then
            return 0
        fi
    done
    return 1
}

# Match exact excluded paths or directory prefixes ending in a slash.
pkg_path_is_excluded() {
    local file="$1"
    local name
    for name in ${PKG_EXCLUDE[@]+"${PKG_EXCLUDE[@]}"}; do
        if [[ "$file" == "$name" || ( "$name" == */ && "$file" == "$name"* ) ]]; then
            return 0
        fi
    done
    return 1
}

# Print the shell words on stdin, one per line with their quotes removed. Comments and
# here-document bodies are skipped; commands in $(...) and backticks are scanned too.
# A leading ./, $srcdir/ or source directory named after $pkgname or $pkgver is dropped, so
# a word that names a project file is its repo-relative path. The words of a make command are
# goals, not files (aur_check_make_targets refuses a goal the tarball lacks), except after -f.
# With phases, only words in the prepare(), build(), check() and package() (also
# package_<name>()) functions are printed.
# Usage: _recipe_shell_words [phases]
_recipe_shell_words() {
    LC_ALL=C awk -v phases="${1:+1}" -v sq="'" '
        function add(s) { word = word s; started = 1 }
        function is_phase(name) { return name ~ /^(prepare|build|check|package(_.*)?)$/ }
        function flush(    w) {
            if (!started) return
            w = word
            # Assignments and these keywords come before the command name.
            if (cmd == "" && w !~ /^([A-Za-z_][A-Za-z0-9_]*=|(if|then|elif|else|while|until|do|!|time|[{}])$)/) cmd = w
            if (!quoted && w == "{") { depth++; cmd = "" }
            else if (!quoted && w == "}") {
                if (depth > 0) depth--
                if (depth == 0) in_phase = 0
            }
            else if (phases && depth == 0 && prev == "function") in_phase = is_phase(w)
            else if ((!phases || in_phase) && w !~ /\n/ && (cmd != "make" || prev ~ /^(-f|--file|--makefile)$/)) {
                while (sub(/^\.\//, "", w)) continue
                sub(/^\$(srcdir|[{]srcdir[}])\//, "", w)
                sub(/^[^\/]*\$[{]?pkg(name|ver)[^\/]*\//, "", w)
                if (w != "") print w
            }
            prev = word; word = ""; started = 0; quoted = 0
        }
        # A nested command suspends the word around it.
        function push(k) {
            top++
            kind[top] = k; outer[top] = word; outer_started[top] = started; outer_cmd[top] = cmd
            arith[top] = arith[top - 1]
            word = ""; started = 0; quoted = 0; cmd = ""
        }
        function pop() {
            flush()
            word = outer[top]; started = outer_started[top]; cmd = outer_cmd[top]
            top--
        }
        # Position of the brace that closes the parameter expansion at i.
        function expansion_end(i,    d, two) {
            for (; i <= n; i++) {
                two = substr(text, i, 2)
                if (two == "${") { d++; i++ }
                else if (substr(two, 1, 1) == "\\") i++
                else if (substr(two, 1, 1) == "}") { d--; if (d == 0) return i }
            }
            return n
        }
        # Queue the here-document whose << is at i; return the last position read.
        function heredoc(i,    ch, d) {
            i += 2
            pending++
            strip[pending] = (substr(text, i, 1) == "-")
            if (strip[pending]) i++
            while (substr(text, i, 1) ~ /[ \t]/) i++
            for (; i <= n; i++) {
                ch = substr(text, i, 1)
                if (ch ~ /[ \t\n;&|<>()]/) break
                if (ch != sq && ch != "\"" && ch != "\\") d = d ch
            }
            delim[pending] = d
            return i - 1
        }
        # Skip the queued bodies after the newline at i; return the newline ending the last one.
        function skip_bodies(i,    h, e, line) {
            for (h = 1; h <= pending; h++) {
                while ((e = index(substr(text, i + 1), "\n")) > 0) {
                    line = substr(text, i + 1, e - 1)
                    i += e
                    if (strip[h]) sub(/^\t+/, "", line)
                    if (line == delim[h]) break
                }
            }
            pending = 0
            return i
        }
        { text = text $0 "\n" }
        END {
            n = length(text)
            for (i = 1; i <= n; i++) {
                c = substr(text, i, 1)
                after = substr(text, i + 1, 1)
                in_dq = (kind[top] == "\"")
                if (c == "\\") {
                    i++
                    if (after != "\n") {
                        # Inside double quotes a backslash escapes only these characters.
                        if (in_dq && index("\"$`\\", after) == 0) add(c)
                        add(after)
                        quoted = 1
                    }
                } else if (c == "$" && after == "{") {
                    j = expansion_end(i)
                    add(substr(text, i, j - i + 1))
                    i = j
                } else if (c == "$" && after == "(") {
                    add("$()")
                    push("(")
                    i++
                } else if (c == "`") {
                    if (kind[top] == "`") pop()
                    else { add("$()"); push("`") }
                } else if (in_dq) {
                    if (c == "\"") top--
                    else add(c)
                } else if (c == "\"") {
                    add("")
                    quoted = 1
                    top++
                    kind[top] = c; arith[top] = arith[top - 1]
                } else if (c == sq || (c == "$" && after == sq)) {
                    ansi = (c == "$")
                    if (ansi) i++
                    add("")
                    quoted = 1
                    for (i++; i <= n; i++) {
                        c = substr(text, i, 1)
                        if (c == sq) break
                        if (ansi && c == "\\") { i++; c = c substr(text, i, 1) }
                        add(c)
                    }
                } else if (c == "#" && !started) {
                    i += index(substr(text, i), "\n") - 2
                } else if (c == "(") {
                    if (phases && depth == 0 && substr(text, i) ~ /^\([ \t]*\)/) {
                        # A blank before the parentheses has already ended the name.
                        in_phase = is_phase(started ? word : prev)
                        word = ""; started = 0
                    }
                    flush()
                    push(c)
                    # << is a shift inside (( )) and $(( )).
                    if (substr(text, i - 1, 1) == "(") arith[top] = 1
                } else if (c == ")") {
                    flush()
                    # An unmatched ) ends a case pattern.
                    if (kind[top] == "(") pop()
                    else cmd = ""
                } else if (c == "<" && after == "<" && !arith[top]) {
                    flush()
                    if (substr(text, i + 2, 1) == "<") i += 2
                    else i = heredoc(i)
                } else if (c == "\n") {
                    flush()
                    prev = ""; cmd = ""
                    if (pending) i = skip_bodies(i)
                } else if (c ~ /[ \t;&|<>]/) {
                    flush()
                    if (c ~ /[;&|]/) cmd = ""
                } else {
                    add(c)
                }
            }
        }'
}

# Print the words of the recipe lines that can name project files: package.prepare, build,
# check and post_package, and the phase functions of a hand-written (stamp-less) PKGBUILD.0.
# pkg_recipe_scan=config leaves the template out, pkg_recipe_scan=none prints nothing.
_pkg_recipe_words() {
    local template="${PKGBUILD0:-${AUR_DIR:+$AUR_DIR/PKGBUILD.0}}" scan="${pkg_recipe_scan:-all}"
    local -a lines=(
        ${PKG_PREPARE[@]+"${PKG_PREPARE[@]}"} ${PKG_BUILD[@]+"${PKG_BUILD[@]}"}
        ${PKG_CHECK:+"$PKG_CHECK"} ${PKG_POST_PACKAGE[@]+"${PKG_POST_PACKAGE[@]}"}
    )
    [[ "$scan" != none ]] || return 0
    if (( ${#lines[@]} )); then
        printf '%s\n' "${lines[@]}" | _recipe_shell_words
    fi
    if [[ "$scan" == all && -f "$template" && ! -f "$(dirname -- "$template")/.PKGBUILD.0.stamp" ]]; then
        _recipe_shell_words phases < "$template"
    fi
}

# Print the paths on stdin that filter_pkgbuild_sources keeps only because a recipe line
# names them. The archive selection calls this once per tarball, so it also logs to stderr
# the files the filter keeps as Python package data.
# Usage: pkg_recipe_kept_files [gitlinks-file]
pkg_recipe_kept_files() {
    local name
    local -A named=()
    local -a paths=() selected=()
    mapfile -t selected
    (( ${#selected[@]} )) || return 0
    printf '%s\n' "${selected[@]}" \
        | pkg_recipe_scan=none pkg_log_package_data=1 filter_pkgbuild_sources "${1:-}" >/dev/null || true
    while IFS= read -r name; do
        named["$name"]=1
    done < <(_pkg_recipe_words)
    for name in "${selected[@]}"; do
        if [[ -n "$name" && -n "${named[$name]+x}" ]]; then
            paths+=("$name")
        fi
    done
    (( ${#paths[@]} )) || return 0
    named=()
    while IFS= read -r name; do
        named["$name"]=1
    done < <(printf '%s\n' "${paths[@]}" | pkg_recipe_scan=none filter_pkgbuild_sources "${1:-}")
    for name in "${paths[@]}"; do
        [[ -n "${named[$name]+x}" ]] || printf '%s\n' "$name"
    done
}

# Whether <path> lies in or below a directory filter_pkgbuild_sources put in package_dirs.
_pkg_in_python_package() {
    local dir="$1"
    while [[ "$dir" == */* ]]; do
        dir="${dir%/*}"
        [[ -z "${package_dirs[$dir]+x}" ]] || return 0
    done
    return 1
}

# Filter files for PKGBUILD source array, applying all recommended exclusions
# shellcheck disable=SC2120 # Archive selection passes an optional list of gitlinks.
filter_pkgbuild_sources() {
    local name file="" pattern_licenses=1 gitlinks_file="${1:-}" has_gitlinks=0 is_gitlink=0 dir_path="" buildsys
    local -a files=()
    local -A gitlinks=() readme_paths=() recipe_paths=() package_dirs=()
    mapfile -t files
    buildsys="$(detect_buildsys "${PROJECT_ROOT:-.}")"
    # The readmes a PEP 517 manifest names ship unless package.exclude names them:
    # the build backend aborts without them. Only when the generated build runs
    # that backend; a Makefile or CMake build never reads the manifest.
    if [[ "$buildsys" == python-pep517 ]]; then
        while IFS= read -r name; do
            if [[ -n "$name" ]]; then
                readme_paths["$name"]=1
            fi
        done < <(pyproject_readme_path "${PROJECT_ROOT:-.}")
    fi
    # So do the files a configured line or a hand-written template names: the recipe
    # fails without them.
    while IFS= read -r name; do
        recipe_paths["$name"]=1
    done < <(_pkg_recipe_words)
    # A Python build can install the data files inside a package directory (one holding a
    # tracked __init__.py, below the root), and the program fails at run time without them.
    # The input may be a few paths only, so the index names package directories too.
    if [[ "$buildsys" == python-pep517 || "$buildsys" == python ]]; then
        while IFS= read -r name; do
            if [[ "$name" == */__init__.py ]]; then
                package_dirs["${name%/*}"]=1
            fi
        done < <(
            printf '%s\n' ${files[@]+"${files[@]}"}
            aurgen_ls_files "${PROJECT_ROOT:-.}" ':(glob)**/__init__.py' 2>/dev/null || true
        )
    fi
    # Git lists gitlinks (mode 160000) without a trailing slash; match them as
    # directories against slash-terminated keep/exclude and built-in directory
    # rules without applying directory rules to regular files or file-only rules
    # to gitlinks.
    if [[ -s "$gitlinks_file" ]]; then
        while IFS= read -r name || [[ -n "$name" ]]; do
            [[ -n "$name" ]] || continue
            gitlinks["$name"]=1
            has_gitlinks=1
        done < "$gitlinks_file"
    fi
    # LICENSE-*/COPYING-* files are the license only when no standard name exists,
    # as in detect_project_license; otherwise the usual rules apply to them.
    for name in "${LICENSE_FILE_NAMES[@]}"; do
        if [[ -f "${PROJECT_ROOT:-.}/$name" ]]; then
            pattern_licenses=0
            break
        fi
    done
    for file in ${files[@]+"${files[@]}"}; do
        is_gitlink=0
        dir_path="$file"
        if (( has_gitlinks )) && [[ -n "$file" && -n "${gitlinks[$file]+x}" ]]; then
            is_gitlink=1
            dir_path="$file/"
        fi
        if pkg_path_is_kept "$file" || { (( is_gitlink )) && pkg_path_is_kept "$dir_path"; }; then
            printf '%s\n' "$file"
            continue
        fi
        if (( ! is_gitlink )); then
            for name in "${LICENSE_FILE_NAMES[@]}"; do
                [[ "$file" == "$name" ]] && { printf '%s\n' "$file"; continue 2; }
            done
            case "$file" in
                LICENSE-*|COPYING-*|LICENCE-*)
                    if (( pattern_licenses )) && [[ "$file" != */* ]]; then
                        printf '%s\n' "$file"
                        continue
                    fi
                    ;;
            esac
        fi
        if pkg_path_is_excluded "$file" || { (( is_gitlink )) && pkg_path_is_excluded "$dir_path"; }; then
            continue
        fi
        if (( ! is_gitlink )) && [[ -n "$file" && -n "${readme_paths[$file]+x}${recipe_paths[$file]+x}" ]]; then
            printf '%s\n' "$file"
            continue
        fi
        # Exclude directories
        if [[ "$dir_path" == .git/* || "$dir_path" == aur/* || "$dir_path" == doc/* || "$dir_path" == build/* || "$dir_path" == dist/* || "$dir_path" == out/* || "$dir_path" == target/* || "$dir_path" == node_modules/* || "$dir_path" == coverage/* || "$dir_path" == .tox/* || "$dir_path" == .pytest_cache/* || "$dir_path" == .mypy_cache/* || "$dir_path" == .cache/* || "$dir_path" == .eggs/* || "$dir_path" == .gradle/* || "$dir_path" == .idea/* || "$dir_path" == .vscode/* || "$dir_path" == docs/_build/* || "$dir_path" == doc/_build/* ]]; then
            continue
        fi
        # Exclude dotfiles and files in dot-directories
        if [[ "$file" == .* || "$file" == */.* ]]; then
            continue
        fi
        if (( ! is_gitlink )); then
            # Exclude compiled artifacts and private keys
            case "$file" in
                *.o|*.so|*.so.*|*.a|*.dll|*.exe|*.out|*.class|*.jar|*.war|*.ear|*.pyo|*.pyc|*.pyd|*.egg-info|*.dist-info|*.dSYM|*.key|*.pem) continue ;;
            esac
            # Exclude secret/config files
            case "$file" in
                .env|.env.*|secrets.*|*.token|*.secret|*.password|*.passwd|*.credentials|*.pem|*.crt|*.csr|*.pfx|*.p12|*.jks|*.keystore|*.asc|*.gpg|*.age|*.enc|*.dec) continue ;;
            esac
            # Exclude version files
            case "$file" in
                VERSION|version|VERSION.txt|version.txt) continue ;;
            esac
            # Exclude the other file patterns, except data files of a Python package
            case "$file" in
                go.mod|*/go.mod) ;;
                *.bin|*.log|*.tmp|*.temp|*~|*.bak|*.orig|*.sublime-*|*.iml|*.DS_Store|*.swo|*.mod|*.cmd|*.pdf|*.html|*.project|*.classpath|*.swp|*.md|*.csv|*.tsv|*.xlsx|*.xls|*.doc|*.docx|*.ppt|*.pptx|*.rtf|*.dmg|*.iso|*.img|*.zip|*.tar|*.tar.gz|*.tgz|*.tar.bz2|*.tbz2|*.tar.xz|*.txz|*.7z|*.rar|*.gz|*.bz2|*.xz|*.lz|*.lzma|*.zst|*.rpm|*.deb|*.apk|*.app|*.msi|*.cab|*.psd|*.xcf|*.svgz)
                    _pkg_in_python_package "$file" || continue
                    if [[ -n "${pkg_log_package_data:-}" ]]; then
                        # mode is the caller's (aurgen_select_archive_files).
                        printf '%sKeeping %s in the tarball because it is in a Python package directory; list it in package.exclude to drop it.\n' \
                            "${mode:+[$mode] }" "$file" >&2
                    fi
                    ;;
            esac
        fi
        printf '%s\n' "$file"
    done
}

# Write the index's gitlink (mode 160000) paths to <file>, one per line, for
# filter_pkgbuild_sources. Outside a git work tree, or when git fails, <file> is empty.
# Usage: pkg_write_gitlinks <file>
pkg_write_gitlinks() {
    { git -C "${PROJECT_ROOT:-.}" ls-files --stage -z 2>/dev/null \
        | perl -0ne 'chomp; print "$1\n" if /\A160000 [0-9a-f]+ [0-3]\t([^\n]+)\z/' || true; } >| "$1"
}

# The source a generated PKGBUILD builds from: release (the default), archive or signed-tag.
pkg_source_mode() {
    case "${PKG_SOURCE:-}" in
        archive|signed-tag) printf '%s\n' "$PKG_SOURCE" ;;
        *) printf 'release\n' ;;
    esac
}

# The GitHub repository archive and signed-tag sources download from when GH_USER names an
# owner other than origin's: https://github.com/<GH_USER>/<repo>, without .git. Prints
# nothing without GH_USER, when it matches the origin owner, or when origin is not a GitHub
# repository; the source then keeps $url and the tag check keeps origin. The owner is not
# validated here; the template writer checks it before writing it.
# Usage: aurgen_owner_override_url
aurgen_owner_override_url() {
    local origin
    [[ -n "${GH_USER:-}" ]] || return 0
    # Read without tracing and without userinfo: aur reaches this after set -x under DEBUG_LEVEL=2.
    origin=$(_import_origin_url git -C "${PROJECT_ROOT:-.}") || return 0
    aurgen_is_github_remote "$origin" && [[ "$origin" =~ github\.com[:/]([^/]+)/[^/]+$ ]] || return 0
    # GitHub owner names are case-insensitive. Fold ASCII only: under a Turkish locale I
    # would fold to a dotless i and miss the origin owner.
    local LC_ALL=C owner="${BASH_REMATCH[1]}"
    [[ "${GH_USER,,}" != "${owner,,}" ]] || return 0
    printf 'https://github.com/%s/%s\n' "$GH_USER" "${REPO_NAME:-${PKGNAME:-}}"
}

# Tracked files the active source mode ships, one per line. A release tarball holds the
# filtered local files. archive and signed-tag build from a full checkout of the tag; its
# aur/ holds generated output, left out unless kept so regenerating it changes nothing.
# package.exclude paths stay out of dependency detection in every mode.
# [gitlinks-file] lists submodule paths, matched as directories (see filter_pkgbuild_sources).
# Usage: pkg_shipped_source_files [gitlinks-file]
pkg_shipped_source_files() {
    local file gitlinks_file="${1:-}" dir_path name
    if [[ "$(pkg_source_mode)" == release ]]; then
        aurgen_ls_files "$PROJECT_ROOT" | filter_pkgbuild_sources "$gitlinks_file"
        return
    fi
    local -A gitlinks=()
    if [[ -s "$gitlinks_file" ]]; then
        while IFS= read -r name || [[ -n "$name" ]]; do
            [[ -n "$name" ]] && gitlinks["$name"]=1
        done < "$gitlinks_file"
    fi
    aurgen_ls_files "$PROJECT_ROOT" | while IFS= read -r file; do
        dir_path="$file"
        if [[ -n "$file" && -n "${gitlinks[$file]+x}" ]]; then
            dir_path="$file/"
        fi
        # A gitlink matches a rule by its bare path or as a directory (trailing slash).
        if ! { pkg_path_is_kept "$file" || { [[ "$dir_path" != "$file" ]] && pkg_path_is_kept "$dir_path"; }; } \
            && { [[ "$file" == aur/* ]] || pkg_path_is_excluded "$file" \
                || { [[ "$dir_path" != "$file" ]] && pkg_path_is_excluded "$dir_path"; }; }; then
            continue
        fi
        printf '%s\n' "$file"
    done
}

# Whether the tracked-file dependency scan of a full checkout skips <path>: tests and docs
# in every mode, and, unless kept, dot-paths and build or vendor trees, which the release
# filter drops too. Usage: pkg_checkout_path_is_unscanned <repo-path>
pkg_checkout_path_is_unscanned() {
    case "$1" in
        tests/*|test/*|doc/*|docs/*) return 0 ;;
    esac
    pkg_path_is_kept "$1" && return 1
    case "$1" in
        aur/*|.*|*/.*|build/*|dist/*|out/*|target/*|node_modules/*|coverage/*) return 0 ;;
    esac
    return 1
}

# The files a PKGBUILD.0 stamp covers: the release filter's output, or in a checkout mode
# the shipped files the dependency scan reads, so edits to tests, docs, CI or dotfiles
# (aurgen rewrites .gitattributes itself) leave PKGBUILD.0 current. The copy-rule scan
# reads every shipped file under a copy root, so those stay even in an unscanned tree
# such as dist/; the root resolution and exclusions follow _runtime_fill_copy_rules
# (lib/detect-deps.sh).
# Usage: pkgbuild0_stamp_files [gitlinks-file]
pkgbuild0_stamp_files() {
    local file rule src excludes exclude real root_real i
    local -a rules=() prefixes=() prefix_excludes=() patterns=()
    if [[ "$(pkg_source_mode)" == release ]]; then
        pkg_shipped_source_files "${1:-}"
        return
    fi
    if declare -F get_copy_directories >/dev/null 2>&1 \
        && root_real=$(realpath -e -- "$PROJECT_ROOT" 2>/dev/null); then
        mapfile -t rules < <(get_copy_directories 2>/dev/null)
        for rule in ${rules[@]+"${rules[@]}"}; do
            IFS=':' read -r src _ _ excludes <<< "$rule"
            [[ -n "$src" ]] || continue
            # A root linking to another project directory lists its files under the target.
            real=$(realpath -e -- "$PROJECT_ROOT/$src" 2>/dev/null) || continue
            [[ -d "$real" ]] || continue
            if [[ "$real" == "$root_real" ]]; then
                prefixes+=("")
            elif [[ "$real" == "$root_real"/* ]]; then
                prefixes+=("${real#"$root_real"/}/")
            else
                continue
            fi
            prefix_excludes+=("$excludes")
        done
    fi
    pkg_shipped_source_files "${1:-}" | while IFS= read -r file; do
        if ! pkg_checkout_path_is_unscanned "$file"; then
            printf '%s\n' "$file"
            continue
        fi
        for i in "${!prefixes[@]}"; do
            [[ "$file" == "${prefixes[i]}"* ]] || continue
            IFS=',' read -ra patterns <<< "${prefix_excludes[i]}"
            for exclude in ${patterns[@]+"${patterns[@]}"}; do
                exclude="${exclude#"${exclude%%[![:space:]]*}"}"
                exclude="${exclude%"${exclude##*[![:space:]]}"}"
                # Copy-rule exclusions are glob patterns, so $exclude stays unquoted.
                [[ -n "$exclude" && "$file" == "${prefixes[i]}"$exclude/* ]] && continue 2
            done
            printf '%s\n' "$file"
            continue 2
        done
    done
}

# Print <repo-path> as a .gitattributes pattern that matches only that path: anchored with
# a leading /, glob characters escaped (git reads every line as a wildmatch pattern, while
# filter_pkgbuild_sources compares literal paths), then C-quoted when it holds a space,
# tab, quote or backslash. [glob-suffix] (for example ** for a directory) stays unescaped.
_gitattr_pattern() {
    local p="$1" suffix="${2:-}"
    p="${p//\\/\\\\}"
    p="${p//\*/\\*}"
    p="${p//\?/\\?}"
    p="${p//\[/\\[}"
    p="/$p$suffix"
    if [[ "$p" == *[[:space:]\"\\]* ]]; then
        p="${p//\\/\\\\}"
        p="${p//\"/\\\"}"
        printf '"%s"' "$p"
    else
        printf '%s' "$p"
    fi
}

# Emit the markers and rules collected by generate_gitattributes_from_filter.
_gitattr_write_block() {
    local rule
    for rule in "$begin_marker" ${block_lines[@]+"${block_lines[@]}"} "$end_marker"; do
        printf '%s\n' "$rule" || return 1
    done
}

_gitattr_write_contents() {
    local line in_block=0 wrote_block=0
    # Keep the user's last rule even when it has no trailing newline.
    while IFS= read -r line || [[ -n "$line" ]]; do
        if (( in_block )); then
            if [[ "$line" == "$end_marker" ]]; then
                in_block=0
            fi
        elif [[ "$line" == "$begin_marker" ]]; then
            in_block=1
            _gitattr_write_block || return 1
            wrote_block=1
        elif (( has_block )) || [[ -z "$line" || ( -z "${block_set[$line]+x}" && -z "${legacy_set[$line]+x}" ) ]]; then
            printf '%s\n' "$line" || return 1
        fi
    done
    if (( ! wrote_block )); then
        _gitattr_write_block
    fi
}

# Generate or merge .gitattributes to mark excluded files as export-ignore
# Usage: generate_gitattributes_from_filter
# This ensures that only filtered files are included in source tarballs and VCS-based AUR packages

generate_gitattributes_from_filter() {
    (( ${dry_run:-0} == 0 )) || return 0
    local GITATTR_FILE="$PROJECT_ROOT/.gitattributes"
    # Only a project that keeps a regular .gitattributes gets it updated. Creating one
    # would add an untracked file, export-ignore lines would strip tests from the GitHub
    # archive an archive-source PKGBUILD builds and checks, and symlinks stay untouched.
    [[ ! -L "$GITATTR_FILE" && -f "$GITATTR_FILE" ]] || return 0

    local begin_marker="# BEGIN aurgen export-ignore"
    local end_marker="# END aurgen export-ignore"
    # A BEGIN without its END would swallow the user's lines after it, so leave such a file alone.
    local n_begin n_end
    n_begin=$(grep -cFx -- "$begin_marker" "$GITATTR_FILE" || true)
    n_end=$(grep -cFx -- "$end_marker" "$GITATTR_FILE" || true)
    local first_begin first_end
    first_begin=$(grep -nFx -m1 -- "$begin_marker" "$GITATTR_FILE" | cut -d: -f1 || true)
    first_end=$(grep -nFx -m1 -- "$end_marker" "$GITATTR_FILE" | cut -d: -f1 || true)
    if [[ "$n_begin" != "$n_end" ]] || (( n_begin > 1 )) || (( n_begin == 1 && first_end < first_begin )); then
        echo -e "${YELLOW:-}[gitattributes] Warning: unbalanced '$begin_marker' markers in $GITATTR_FILE; leaving it unchanged.${RESET:-}" >&2
        return 0
    fi
    local has_block=0
    if (( n_begin == 1 )); then
        has_block=1
    fi

    local all_files filtered_files gitlinks_file
    all_files=$(aurgen_ls_files "$PROJECT_ROOT") || return 1
    # Submodules excluded by a slash-terminated rule get export-ignore too.
    gitlinks_file=$(mktemp "${TMPDIR:-/tmp}/aurgen-gitlinks.XXXXXX") || return 1
    pkg_write_gitlinks "$gitlinks_file"
    if ! filtered_files=$(filter_pkgbuild_sources "$gitlinks_file" <<< "$all_files"); then
        rm -f -- "$gitlinks_file"
        return 1
    fi
    rm -f -- "$gitlinks_file"
    # Compute files to ignore
    declare -A kept_files=()
    local f
    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        kept_files["$f"]=1
    done <<< "$filtered_files"
    local block_lines=()
    declare -A block_set=() legacy_set=()
    local line
    while IFS= read -r f; do
        if [[ -n "$f" && -z "${kept_files[$f]+x}" ]]; then
            # Only unmarked files migrate the unanchored form older aurgen versions wrote.
            if (( ! has_block )); then
                legacy_set["$f export-ignore"]=1
            fi
            line="$(_gitattr_pattern "$f") export-ignore"
            if [[ -z "${block_set[$line]+x}" ]]; then
                block_set["$line"]=1
                block_lines+=("$line")
            fi
        fi
    done <<< "$all_files"
    # A leading slash anchors the override to the repository root, as the filter is.
    local suffix
    for f in ${PKG_KEEP[@]+"${PKG_KEEP[@]}"}; do
        suffix=""
        [[ "$f" == */ ]] && suffix='**'
        line="$(_gitattr_pattern "$f" "$suffix") -export-ignore"
        if [[ -z "${block_set[$line]+x}" ]]; then
            block_set["$line"]=1
            block_lines+=("$line")
        fi
    done

    # shellcheck disable=SC2094 # Both commands read the existing file.
    if _gitattr_write_contents < "$GITATTR_FILE" | cmp -s -- "$GITATTR_FILE" -; then
        return 0
    fi
    local TMP_GITATTR
    if ! TMP_GITATTR=$(mktemp -- "$GITATTR_FILE.XXXXXX" 2>/dev/null); then
        err "[gen-pkgbuild0] Cannot write $GITATTR_FILE"
        return 1
    fi
    if ! chmod --reference="$GITATTR_FILE" -- "$TMP_GITATTR" 2>/dev/null ||
        ! _gitattr_write_contents < "$GITATTR_FILE" >| "$TMP_GITATTR" ||
        ! mv -fT -- "$TMP_GITATTR" "$GITATTR_FILE" 2>/dev/null; then
        rm -f -- "$TMP_GITATTR"
        err "[gen-pkgbuild0] Cannot write $GITATTR_FILE"
        return 1
    fi
}

# Whether Git tracks an Autotools input file in the project root.
# Usage: has_autotools_input <project_root>
has_autotools_input() {
    local root="$1" name
    for name in configure.ac configure.in; do
        if [[ -f "$root/$name" ]] && project_lock_file_tracked "$root" "$name"; then
            return 0
        fi
    done
    return 1
}

# The build system a project's marker file names, first match wins. Prints
# nothing when none exists; gen_pkgbuild0 then tells no-build from unknown.
# A configured package.build or package.post_package owns the build and install steps of
# an Autotools project (an out-of-tree build has no root Makefile), so none is named then.
detect_buildsys() {
    local root="$1"
    local pyproject="$root/pyproject.toml"
    local pyproject_pep517=0 pyproject_compiled=0
    if pyproject_is_pep517 "$pyproject"; then
        pyproject_pep517=1
        if pyproject_is_compiled "$pyproject"; then
            pyproject_compiled=1
        fi
    fi
    local autotools=0
    if [[ -z "${PKG_BUILD[*]+set}${PKG_POST_PACKAGE[*]+set}" ]] && has_autotools_input "$root"; then
        autotools=1
    fi
    if [[ -f "$root/CMakeLists.txt" ]]; then
        if (( pyproject_compiled )); then
            echo python-pep517
        else
            echo cmake
        fi
    # Beside configure.ac, an untracked Makefile is what a local ./configure wrote: it never ships,
    # also when a configured key keeps the autotools flag off.
    elif [[ -f "$root/Makefile" ]] && { ! has_autotools_input "$root" || project_lock_file_tracked "$root" Makefile; }; then
        echo make
    elif (( pyproject_pep517 )); then
        echo python-pep517
    elif [[ -f "$root/setup.py" ]]; then
        echo python
    elif [[ -f "$root/package.json" ]]; then
        echo node
    elif [[ -f "$root/Cargo.toml" ]]; then
        echo rust
    elif [[ -f "$root/go.mod" ]]; then
        echo go
    elif [[ -f "$root/meson.build" ]]; then
        echo meson
    elif (( autotools )); then
        echo autotools
    fi
}
# Print "none" for a project without a build system whose files are scripts, configs, docs or
# data (installed as they are), else "unknown" (placeholder build steps). A helper script such
# as autogen.sh does not make a project with compiled sources a no-build one, but a script
# or data project stays no-build when its only compiled sources are test, example, contrib or
# doc files.
# gen_pkgbuild0, doctor and config detect all use it, so they agree.
# Usage: nobuild_kind <project_root> <aur_dir>
# Usage: _nobuild_has <root> <aur_dir> <find tests...>
_nobuild_has() {
    local root="$1" aur_dir="$2"
    shift 2
    # Only the output counts: find also exits non-zero for an unreadable directory.
    [[ -n "$(find "$root" -maxdepth 5 \( -path "$root/.git" -o -path "$aur_dir" \) -prune -o \
        -type f \( "$@" \) -print -quit 2>/dev/null)" ]]
}

nobuild_kind() {
    local root="$1" aur_dir="$2"
    if project_compiles "$root"; then
        printf 'unknown\n'
    elif _nobuild_has "$root" "$aur_dir" \( -executable -name "*.sh" \) -o -name "*.py" -o -name "*.pl" -o -name "*.rb" -o -name "*.js" \
        || _nobuild_has "$root" "$aur_dir" -name "*.conf" -o -name "*.cfg" -o -name "*.ini" -o -name "*.json" -o -name "*.yaml" -o -name "*.yml" -o -name "*.toml" \
        || _nobuild_has "$root" "$aur_dir" -name "*.md" -o -name "*.txt" -o -name "*.rst" -o -name "*.html" \
        || _nobuild_has "$root" "$aur_dir" -name "*.dat" -o -name "*.csv" -o -name "*.xml" -o -name "*.sql"; then
        printf 'none\n'
    else
        printf 'unknown\n'
    fi
}

# Whether <path> lies below a test, example, contrib or documentation directory, in any case.
_is_side_path() {
    # Fold ASCII only: a Turkish locale would turn the I of FIXTURES into a dotless i.
    local LC_ALL=C
    case "/${1,,}" in
        */test/*|*/tests/*|*/testdata/*|*/fixture/*|*/fixtures/*|*/example/*|*/examples/*) return 0 ;;
        */sample/*|*/samples/*|*/demo/*|*/demos/*|*/contrib/*|*/doc/*|*/docs/*) return 0 ;;
    esac
    return 1
}

# Whether the packaged tracked files include a C, C++, Rust, Go or Vala source outside such
# side directories.
# Usage: _has_compiled_source <root>
_has_compiled_source() {
    local root="$1" tracked
    git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
    while IFS= read -r tracked; do
        case "$tracked" in
            *.c|*.cc|*.cpp|*.cxx|*.c++|*.rs|*.go|*.vala) ;;
            *) continue ;;
        esac
        _is_side_path "$tracked" && continue
        return 0
    done < <(aurgen_ls_files "$root" | filter_pkgbuild_sources)
    return 1
}

# A Makefile can drive a shell project. arch=any unless a compiler is involved:
# a compiled build system, or a tracked C, C++, Rust, Go or Vala source that is not a test,
# example, contrib or doc file. nobuild_kind asks the same, so arch and build system agree.
project_compiles() {
    local root="${1:-${PROJECT_ROOT:-}}"
    local buildsys
    [[ -n "$root" ]] || return 1
    buildsys="$(detect_buildsys "$root")"
    case "$buildsys" in
        cmake|rust|go|meson|autotools) return 0 ;;
        python-pep517) pyproject_is_compiled "$root/pyproject.toml" && return 0 ;;
    esac
    _has_compiled_source "$root"
}

# Whether a root-level lock file (or build file, such as configure) reaches the
# build: release tarballs and tag archives carry tracked files only, so in a Git
# work tree the file must be in the index (committed or staged); a leftover
# ignored file does not count.
# Outside a work tree plain existence decides.
project_lock_file_tracked() {
    local root="$1" name="$2"
    if git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        git -C "$root" ls-files --error-unmatch -- "$name" >/dev/null 2>&1
    else
        [[ -f "$root/$name" ]]
    fi
}

# The check() command generation writes when package.check is empty or true.
# For Make only a ^check: rule counts: check is the GNU self-test target, while
# test is not standard and often a developer suite that needs git, network or
# the host. make itself is not run to discover the target.
default_check_command() {
    local buildsys="$1" root="$2"
    case "$buildsys" in
        make)
            if [[ -f "$root/Makefile" ]] && grep -E -q '^check:' "$root/Makefile"; then
                echo 'make check'
            fi
            ;;
        cmake)
            echo 'ctest --test-dir build'
            ;;
        rust)
            if project_lock_file_tracked "$root" Cargo.lock; then
                echo 'cargo test --release --locked'
            else
                echo 'cargo test --release'
            fi
            ;;
        go)
            echo 'go test ./...'
            ;;
        meson)
            echo 'meson test -C build'
            ;;
        autotools)
            # Automake always writes a check target; a hand-written Makefile.in may have none.
            if [[ -f "$root/Makefile.am" || ! -f "$root/Makefile.in" ]] || grep -E -q '^check:' "$root/Makefile.in"; then
                echo 'make check'
            fi
            ;;
    esac
    return 0
}

# An existing package.install is supplied from aur/ even when generating a preview.
pkgbuild0_has_configured_install() {
    [[ -n "${AUR_DIR:-}" && -n "${PKG_INSTALL:-}" && "$PKG_INSTALL" != */* && "$PKG_INSTALL" != .* && -f "$AUR_DIR/$PKG_INSTALL" ]]
}

# Checksums of the files baked into PKGBUILD.0, one per line.
# A missing file is a blank line so creating it later still mismatches.
# VERSION is included because, without a tag, it is pkgver.
# The index records of the files the source mode scans cover staged or committed changes.
# The latest tag (pkgver) and the aurgen version (generator output) follow,
# so a new release tag or an aurgen upgrade regenerates PKGBUILD.0.
# Usage: pkgbuild0_input_stamp [config_file] [header_file]
pkgbuild0_input_stamp() {
    local config_file="${1:-}" header_file="${2:-}"
    if [[ -z "$config_file" ]]; then
        if [[ -n "${AURGEN_CONFIG_FILE:-}" ]]; then
            config_file="$AURGEN_CONFIG_FILE"
        else
            config_file="$AUR_DIR/aurgen.install.yaml"
            if [[ ! -f "$config_file" ]] && (( ${dry_run:-0} == 1 )) && [[ -n "${OUT_DIR:-}" && "$OUT_DIR" != "$AUR_DIR" && -f "$OUT_DIR/aurgen.install.yaml" ]]; then
                config_file="$OUT_DIR/aurgen.install.yaml"
            fi
        fi
    fi
    if [[ -z "$header_file" ]]; then
        header_file="$AUR_DIR/PKGBUILD.HEADER"
        if [[ ! -f "$header_file" ]] && (( ${dry_run:-0} == 1 )) && [[ -n "${OUT_DIR:-}" && "$OUT_DIR" != "$AUR_DIR" && -f "$OUT_DIR/PKGBUILD.HEADER" ]]; then
            header_file="$OUT_DIR/PKGBUILD.HEADER"
        fi
    fi
    local file sum scanned="" gitlinks_file=""
    # Only a generated template has a stamp, and its text is output, not input. Otherwise
    # its first stamp, written before the stamp file exists, would scan it as hand-written.
    # shellcheck disable=SC2034 # Read by _pkg_recipe_words
    local pkg_recipe_scan=config
    for file in "$config_file" "$header_file" "$PROJECT_ROOT/VERSION" "$PROJECT_ROOT/Makefile" "$PROJECT_ROOT/README.md"; do
        if [[ -f "$file" ]]; then
            sum=$(sha256sum -- "$file")
            printf '%s\n' "${sum%% *}"
        else
            printf '\n'
        fi
    done
    # Outside a git work tree there are no index records; the stamp then hashes an empty list.
    # core.quotePath=off: a quoted non-ASCII name would match nothing in the second call.
    # The gitlink list lets a slash-terminated exclusion drop a submodule's recorded commit.
    if gitlinks_file=$(mktemp "${TMPDIR:-/tmp}/aurgen-gitlinks.XXXXXX" 2>/dev/null); then
        pkg_write_gitlinks "$gitlinks_file"
    else
        gitlinks_file=""
    fi
    scanned=$(pkgbuild0_stamp_files "$gitlinks_file" 2>/dev/null \
        | xargs -r -d '\n' git -c core.quotePath=off --literal-pathspecs -C "$PROJECT_ROOT" ls-files -s -- 2>/dev/null) || scanned=""
    # makedepends detection looks at the names the release filter selects (a first .c,
    # .vala, .po or .adoc file, in tests/ or docs/ too). A checkout stamp leaves those trees
    # out, so their names count here while edits to their contents still do not.
    if [[ "$(pkg_source_mode)" != release ]]; then
        scanned+=$'\n'$({ aurgen_ls_files "$PROJECT_ROOT" | filter_pkgbuild_sources; } 2>/dev/null || true)
    fi
    sum=$(printf '%s' "$scanned" | sha256sum)
    printf '%s\n' "${sum%% *}"
    # The index records miss an edit that is not staged yet, which local mode still packages;
    # the worktree diff of the same files covers it and is empty, so cheap, on a clean tree.
    scanned=$(pkgbuild0_stamp_files "$gitlinks_file" 2>/dev/null \
        | xargs -r -d '\n' git -c core.quotePath=off --literal-pathspecs -C "$PROJECT_ROOT" diff --no-ext-diff --no-color --binary -- 2>/dev/null) || scanned=""
    [[ -z "$gitlinks_file" ]] || rm -f -- "$gitlinks_file"
    sum=$(printf '%s' "$scanned" | sha256sum)
    printf '%s\n' "${sum%% *}"
    printf '%s\n' "$(git -C "${PROJECT_ROOT:-.}" describe --tags --abbrev=0 "${AURGEN_VERSION_TAG_MATCH[@]}" 2>/dev/null || true)"
    printf '%s\n' "${AURGEN_VERSION:-}"
    # Hash the full origin so every change invalidates the template without storing credentials.
    sum=$({ git -C "${PROJECT_ROOT:-.}" config --get remote.origin.url 2>/dev/null || true; } | sha256sum) || return 1
    printf '%s\n' "${sum%% *}"
    # archive and signed-tag sources name an overriding GH_USER's repository. The line is
    # absent without an override, so templates written without one keep their stamps.
    if [[ "$(pkg_source_mode)" != release ]]; then
        sum=$(aurgen_owner_override_url) || return 1
        [[ -z "$sum" ]] || printf 'source-repo %s\n' "$sum"
    fi
    if pkgbuild0_has_configured_install; then
        printf '1\n'
    else
        printf '0\n'
    fi
}

# Makefile lines that can hold a rule, an assignment or a directive, one per line:
# continued lines are joined, comments and outer blanks are stripped, and recipe
# lines and `define ... endef` blocks (text, never rules) are left out.
_makefile_statements() {
    local LC_ALL=C
    local file="$1"
    local line
    local define_depth=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == $'\t'* ]] && continue
        if (( define_depth > 0 )); then
            # As in GNU Make, a body line nests or ends the block only when its
            # first word is a bare `define` or `endef`; prefixes do not count.
            line="${line#"${line%%[![:blank:]]*}"}"
            if [[ "$line" =~ ^define([[:blank:]]|$) ]]; then
                define_depth=$((define_depth + 1))
            elif [[ "$line" =~ ^endef([[:blank:]]|$) ]]; then
                define_depth=$((define_depth - 1))
            fi
            continue
        fi
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" ]] && continue
        # `define NAME [op]` opens a block; `define := x` assigns a variable named define.
        if [[ "$line" =~ ^((export|override|private)[[:space:]]+)*define([[:space:]]|$) &&
            ! "$line" =~ ^((export|override|private)[[:space:]]+)*define[[:space:]]*[:?+!]*= ]]; then
            define_depth=1
            continue
        fi
        printf '%s\n' "$line"
    done < <(LC_ALL=C sed -E ':a; s/\r$//; /(^|[^\\])(\\\\)*\\$/{N; s/\\\n/ /; ba}' -- "$file")
}

# Return 0 when the Makefile has an explicit rule with `install` among its targets
# (`install:`, `install::`, `all install: deps`). An assignment and a target-specific
# variable (`install: export X := y`) define no rule. Make is not executed.
# Usage: makefile_has_install_rule <file>
makefile_has_install_rule() {
    local LC_ALL=C
    local file="$1"
    local line targets rest found=0
    local assign_re='^[[:space:]]*((export|unexport|override|private)[[:space:]]+)*[^[:space:]:=]*[[:space:]]*(:{0,3}|[?+!])='
    local directive_re='^(export|unexport|vpath|-?include|sinclude|ifn?eq|ifn?def|else)[[:space:]]'
    [[ -f "$file" ]] || return 1
    while IFS= read -r line; do
        [[ "$line" == *install*:* ]] || continue
        # A variable reference can hold colons, blanks and `=`: $(SRC:.c=.o).
        while [[ "$line" =~ \$(\([^()]*\)|\{[^{}]*\}) ]]; do
            line="${line/"${BASH_REMATCH[0]}"/_}"
        done
        [[ "$line" == *:* ]] || continue
        [[ "$line" =~ $assign_re || "$line" =~ $directive_re ]] && continue
        targets="${line%%:*}"
        # `install all &:` is a grouped target list.
        targets="${targets%&}"
        [[ "$targets" =~ (^|[[:space:]])install([[:space:]]|$) ]] || continue
        rest="${line#*:}"
        rest="${rest#:}"
        # Text after `;` is a recipe, where NAME=value is shell.
        [[ "${rest%%;*}" =~ $assign_re ]] && continue
        found=1
    done < <(_makefile_statements "$file")
    (( found ))
}

# Goal a bare `make` would run. .DEFAULT_GOAL wins; otherwise the first rule
# target that does not start with "." and contains neither % nor =.
# Make is not executed: an install-only Makefile must not be run in build().
makefile_default_goal() {
    local LC_ALL=C
    local file="$1"
    local line target default_goal="" first_goal=""
    [[ -f "$file" ]] || return 0
    while IFS= read -r line; do
        while [[ "$line" =~ ^(export|override|private)[[:space:]]+(.*)$ ]]; do
            line="${BASH_REMATCH[2]}"
        done
        if [[ "$line" =~ ^\.DEFAULT_GOAL[[:space:]]*[:?+!]*=[[:space:]]*([^[:space:]]+) ]]; then
            default_goal="${BASH_REMATCH[1]}"
            continue
        fi
        if [[ -n "$first_goal" ]]; then
            continue
        fi
        # Assignments (PREFIX ?= /usr) are not rules. := ?= += != ::= included.
        if [[ "$line" =~ ^[A-Za-z0-9_.-]+[[:space:]]*[:?+!]*= ]]; then
            continue
        fi
        if [[ "$line" =~ ^([^:]+)[[:space:]]*: ]]; then
            # `all install:` — only the first target is the default goal.
            target="${BASH_REMATCH[1]}"
            target="${target%%[[:space:]]*}"
            if [[ "$target" == .* || "$target" == *%* || "$target" == *=* ]]; then
                continue
            fi
            first_goal="$target"
        fi
    done < <(_makefile_statements "$file")
    if [[ -n "$default_goal" ]]; then
        printf '%s\n' "$default_goal"
    else
        printf '%s\n' "$first_goal"
    fi
}

# Only a version-shaped tag gives pkgver: a digit, optionally after v, and no
# hyphen (pkgver cannot hold one), so nightly or v2.0.0-rc1 fall back to an older tag.
AURGEN_VERSION_TAG_MATCH=(--match 'v[0-9]*' --match '[0-9]*' --exclude '*-*')

# Read-only metadata helpers shared by gen_pkgbuild0 and doctor mode.
# Usage: detect_project_version [project_root]
# Prints "<source>\t<pkgver>" where source is tag|version-file|empty-version-file|fallback.
detect_project_version() {
    local root="${1:-${PROJECT_ROOT:-}}"
    local pkgver="" ver_src="fallback"
    pkgver=$(git -C "$root" describe --tags --abbrev=0 "${AURGEN_VERSION_TAG_MATCH[@]}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}" | sed 's/^v//') || true
    if [[ -n "${pkgver:-}" ]]; then
        ver_src="tag"
    elif [[ -f "$root/VERSION" ]]; then
        pkgver=$(tr -d '[:space:]' < "$root/VERSION")
        if [[ -n "${pkgver:-}" ]]; then
            ver_src="version-file"
        else
            pkgver="1.0.0"
            ver_src="empty-version-file"
        fi
    else
        pkgver="1.0.0"
    fi
    printf '%s\t%s\n' "$ver_src" "$pkgver"
}

# Usage: detect_project_description [project_root] [fallback_pkgname] [online=1]
# Prints two lines: "<source>" then "<description>".
detect_project_description() {
    local root="${1:-${PROJECT_ROOT:-}}"
    local fallback="${2:-${PKGNAME:-}}"
    local online="${3:-1}"
    local desc="" desc_src="" gh_desc=""
    if (( online )) && command -v gh >/dev/null 2>&1 && [[ -n "$root" && -d "$root" ]]; then
        # gh resolves the repository from the working directory, so stay in "$root".
        gh_desc=$(cd "$root" && gh repo view --json description -q .description 2>>"${AURGEN_ERROR_LOG:-/dev/null}" || true)
        if [[ -n "${gh_desc// }" ]]; then
            desc="$gh_desc"
            desc_src="github"
        fi
    fi
    if [[ -z "${desc// }" ]] && pyproject_is_pep517 "$root/pyproject.toml"; then
        desc="$(_toml_extract "$root/pyproject.toml" "project" "description" "scalar" || true)"
        [[ -n "${desc// }" ]] && desc_src="pyproject.toml"
    fi
    if [[ -z "${desc// }" && -f "$root/Cargo.toml" ]]; then
        desc="$(_toml_extract "$root/Cargo.toml" "package" "description" "scalar" || true)"
        [[ -n "${desc// }" ]] && desc_src="Cargo.toml"
    fi
    if [[ -z "${desc// }" && -f "$root/package.json" ]]; then
        desc="$(_package_json_description "$root/package.json" || true)"
        [[ -n "${desc// }" ]] && desc_src="package.json"
    fi
    if [[ -z "${desc// }" && -f "$root/README.md" ]]; then
        # First prose line. A setext title is held until the next line proves it is not an underline.
        desc=$(awk '
            function trim(s) {
                gsub(/^[ \t\r]+|[ \t\r]+$/, "", s)
                return s
            }
            function prose(s) {
                s = trim(s)
                gsub(/^[*_]+|[*_]+$/, "", s)
                return trim(s)
            }
            function emit() {
                if (hold != "") {
                    print hold
                    # exit still runs END, which must not print it again.
                    hold = ""
                    exit
                }
            }
            BEGIN { fence = 0; hold = "" }
            {
                line = trim($0)
                if (line ~ /^```/ || line ~ /^~~~/) {
                    emit()
                    fence = !fence
                    next
                }
                if (fence) next
                if (line ~ /^={3,}$/ || line ~ /^-{3,}$/) {
                    hold = ""
                    next
                }
                if (line == "" || line ~ /^#/ || line ~ /^\[!/ || line ~ /^!\[/ || line ~ /^</) {
                    emit()
                    next
                }
                text = prose(line)
                if (text == "") {
                    emit()
                    next
                }
                if (hold != "") emit()
                hold = text
            }
            END { if (hold != "") print hold }
        ' "$root/README.md")
        [[ -n "${desc// }" ]] && desc_src="README.md"
    fi
    if [[ -z "${desc// }" ]]; then
        desc="$fallback"
        desc_src="fallback"
    fi
    printf '%s\n%s\n' "$desc_src" "${desc//$'\n'/}"
}

# Root-level tracked license files matching LICENSE-*, COPYING-*, or LICENCE-*, sorted.
_project_pattern_license_files() {
    local -x LC_ALL=C
    local root="${1:-${PROJECT_ROOT:-}}"
    local f
    [[ -n "$root" ]] || return 0
    git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
    while IFS= read -r f; do
        [[ "$f" != */* && -f "$root/$f" ]] || continue
        case "$f" in
            LICENSE-*|COPYING-*|LICENCE-*) printf '%s\n' "$f" ;;
        esac
    done < <(aurgen_ls_files "$root" | LC_ALL=C sort)
}

# Usage: detect_project_license [project_root]
# Prints "<found>\t<spdx_expression>\t<filename>". Both come from the
# first recognized file in LICENSE_FILE_NAMES order (or, when none of those
# exists, tracked root-level LICENSE-*/COPYING-*/LICENCE-* files in sorted
# order), so package() can install that text; with none recognized, the first
# existing file (id custom).
detect_project_license() {
    local root="${1:-${PROJECT_ROOT:-}}"
    local license="custom" found=0 found_file="" detected="" f
    local -a candidates=()
    for f in "${LICENSE_FILE_NAMES[@]}"; do
        [[ -f "$root/$f" ]] && candidates+=("$f")
    done
    if (( ! ${#candidates[@]} )); then
        mapfile -t candidates < <(_project_pattern_license_files "$root")
    fi
    for f in "${candidates[@]}"; do
        [[ -n "$f" ]] || continue
        if (( ! found )); then
            found=1
            found_file="$f"
        fi
        detected=$(detect_license_spdx "$root/$f")
        if [[ "$detected" != custom ]]; then
            license="$detected"
            found_file="$f"
            break
        fi
    done
    printf '%s\t%s\t%s\n' "$found" "$license" "$found_file"
}

# Check if a package name belongs to Arch's base-devel group.
# makepkg assumes base-devel is present, and Arch guidelines omit its members from makedepends.
is_base_devel_package() {
    case "${1:-}" in
        archlinux-keyring|autoconf|automake|binutils|bison|debugedit|fakeroot|file|findutils|flex|gawk|gcc|gettext|grep|groff|gzip|libtool|m4|make|pacman|patch|pkgconf|sed|sudo|texinfo|which)
            return 0
            ;;
    esac
    return 1
}
