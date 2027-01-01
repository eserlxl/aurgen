#!/bin/bash
# Read-only manifest readers (pyproject.toml, package.json) shared by
# lib/project-metadata.sh and lib/detect-deps.sh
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

# A leaf library: it sources only tool-mapping.sh, so either caller may load it first.
_manifest_read_lib_dir="${LIB_INSTALL_DIR:-$(dirname "${BASH_SOURCE[0]}")}"
if [[ ! -f "$_manifest_read_lib_dir/tool-mapping.sh" ]]; then
    _manifest_read_lib_dir="$(dirname "${BASH_SOURCE[0]}")"
fi
if ! declare -F map_tool_to_package >/dev/null 2>&1; then
    # shellcheck source=lib/tool-mapping.sh
    # shellcheck disable=SC1091
    . "$_manifest_read_lib_dir/tool-mapping.sh"
fi
unset _manifest_read_lib_dir

pyproject_is_pep517() {
    local -x LC_ALL=C
    local file="$1"
    [[ -f "$file" ]] || return 1
    grep -Eq '^[[:space:]]*\[(build-system|project)\][[:space:]]*(#.*)?$' "$file"
}

# Print the repo-relative readme files a PEP 517 pyproject.toml under <root> names,
# one per line: [project] readme in the string form, the inline {file = "..."}
# table or a [project.readme] table's file key. For poetry-core, when [project]
# names no readme, [tool.poetry] readme is read instead, as a string or a list of
# strings. Only for build backends that abort when that file is missing
# (hatchling, flit-core, pdm-backend, poetry-core), so the release filter keeps
# it; other backends (setuptools only warns) print nothing, which leaves release
# tarballs they already built unchanged. Skips an absolute path or one
# containing "..".
# Usage: pyproject_readme_path <root>
pyproject_readme_path() {
    local -x LC_ALL=C
    local file="$1/pyproject.toml" path paths poetry=0
    pyproject_is_pep517 "$file" || return 0
    case "$(_toml_extract "$file" "build-system" "build-backend" "scalar")" in
        hatchling.build|flit_core.buildapi|pdm.backend) ;;
        poetry.core.masonry.api) poetry=1 ;;
        *) return 0 ;;
    esac
    paths=$(awk -v poetry="$poetry" '
        function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
        function unquote(s,   q) {
            q = substr(s, 1, 1)
            if (q != "\"" && q != "\047") return ""
            s = substr(s, 2)
            if (index(s, q) == 0) return ""
            return substr(s, 1, index(s, q) - 1)
        }
        # Collect the quoted strings of a [tool.poetry] readme list from s;
        # returns 1 once the closing bracket is seen.
        function scan_list(s,   c, rest) {
            while (s != "") {
                c = substr(s, 1, 1)
                if (c == "]") return 1
                if (c == "#") return 0
                if (c == "\"" || c == "\047") {
                    rest = substr(s, 2)
                    if (index(rest, c) == 0) return 0
                    poetry_paths[++npoetry] = substr(rest, 1, index(rest, c) - 1)
                    s = substr(rest, index(rest, c) + 1)
                    continue
                }
                s = substr(s, 2)
            }
            return 0
        }
        BEGIN { npoetry = 0; in_list = 0; found = 0; seen_poetry = 0 }
        {
            line = $0
            sub(/\r$/, "", line)
            t = trim(line)
            if (in_list) {
                if (scan_list(t)) in_list = 0
                next
            }
            if (substr(t, 1, 1) == "[") {
                hdr = t
                sub(/[ \t]*#.*$/, "", hdr)
                gsub(/[ \t]/, "", hdr)
                section = hdr
                next
            }
            pos = index(t, "=")
            if (pos == 0) next
            key = trim(substr(t, 1, pos - 1))
            val = trim(substr(t, pos + 1))
            if (section == "[project]" && key == "readme") {
                if (substr(val, 1, 1) == "{") {
                    if (match(val, /[{,][ \t]*file[ \t]*=[ \t]*/)) {
                        print unquote(substr(val, RSTART + RLENGTH))
                    }
                } else {
                    print unquote(val)
                }
                found = 1
                exit
            }
            if (section == "[project.readme]" && key == "file") {
                print unquote(val)
                found = 1
                exit
            }
            if (poetry && section == "[tool.poetry]" && key == "readme" && !seen_poetry) {
                seen_poetry = 1
                if (substr(val, 1, 1) == "[") {
                    if (!scan_list(substr(val, 2))) in_list = 1
                } else {
                    poetry_paths[++npoetry] = unquote(val)
                }
            }
        }
        # [project] readme wins over [tool.poetry] readme wherever either appears.
        END {
            if (found) exit
            for (i = 1; i <= npoetry; i++) print poetry_paths[i]
        }
    ' "$file" 2>/dev/null) || return 0
    while IFS= read -r path; do
        while [[ "$path" == ./* ]]; do
            path="${path#./}"
        done
        [[ -n "$path" && "$path" != /* && "$path" != *..* ]] || continue
        printf '%s\n' "$path"
    done <<< "$paths"
}

_toml_extract() {
    local -x LC_ALL=C
    local file="$1" sec="$2" key="$3" kind="$4"
    [[ -f "$file" ]] || return 0
    awk -v sec="$sec" -v key="$key" -v kind="$kind" -v dq='"' -v sq="'" '
        function trim(s) {
            gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s)
            return s
        }
        # Table header text with the trailing comment and the whitespace outside
        # quoted keys removed, so quoted or spaced headers still name a section.
        function header_name(t,    out, j, ch, q, e) {
            out = ""; q = ""; e = 0
            for (j = 1; j <= length(t); j++) {
                ch = substr(t, j, 1)
                if (q != "") {
                    out = out ch
                    if (e) e = 0
                    else if (q == dq && ch == "\\") e = 1
                    else if (ch == q) q = ""
                    continue
                }
                if (ch == "#") break
                if (ch == " " || ch == "\t") continue
                if (ch == dq || ch == sq) q = ch
                out = out ch
            }
            return out
        }
        function emit_item(val) {
            if (!cap) return
            if (kind == "scalar") {
                gsub(/[\r\n]+/, " ", val)
                val = trim(val)
                if (val != "") print val
                done = 1
                exit
            } else if (kind == "list" && bracket_depth > 0) {
                if (val != "") print val
            }
        }
        BEGIN {
            section = ""; in_ml = ""; in_dq = 0; in_sq = 0; esc = 0
            bracket_depth = 0; cap = 0; item = ""; done = 0
        }
        {
            line = $0
            sub(/\r$/, "", line)
            if (in_ml == "" && bracket_depth == 0 && !in_dq && !in_sq) {
                trimmed = trim(line)
                if (trimmed == "" || substr(trimmed, 1, 1) == "#") next
                # Every table header ends the previous section, including headers
                # with quoted keys or spaces that never match a requested section.
                if (substr(trimmed, 1, 2) == "[[") {
                    section = header_name(trimmed)
                    cap = 0
                    next
                }
                if (substr(trimmed, 1, 1) == "[") {
                    hdr = header_name(trimmed)
                    sub(/^\[/, "", hdr)
                    sub(/\]$/, "", hdr)
                    section = hdr
                    cap = 0
                    next
                }
                pos = index(line, "=")
                if (pos > 0) {
                    lhs = trim(substr(line, 1, pos - 1))
                    if (lhs ~ /^[A-Za-z0-9_-]+$/) {
                        cap = (section == sec && lhs == key) ? 1 : 0
                        s = substr(line, pos + 1)
                    } else {
                        next
                    }
                } else {
                    next
                }
            } else {
                s = line
            }

            n = length(s)
            i = 1
            while (i <= n) {
                c = substr(s, i, 1)
                if (in_ml == "dq3") {
                    if (esc) {
                        if (cap) item = item ((c == "n" || c == "t" || c == "r") ? " " : c)
                        esc = 0; i++; continue
                    }
                    if (c == "\\") {
                        esc = 1; i++; continue
                    }
                    if (substr(s, i, 3) == dq dq dq) {
                        in_ml = ""
                        emit_item(item)
                        if (done) exit
                        item = ""; i += 3; continue
                    }
                    if (cap) item = item c
                    i++; continue
                }
                if (in_ml == "sq3") {
                    if (substr(s, i, 3) == sq sq sq) {
                        in_ml = ""
                        emit_item(item)
                        if (done) exit
                        item = ""; i += 3; continue
                    }
                    if (cap) item = item c
                    i++; continue
                }
                if (in_dq) {
                    if (esc) {
                        if (cap) item = item ((c == "n" || c == "t" || c == "r") ? " " : c)
                        esc = 0; i++; continue
                    }
                    if (c == "\\") {
                        esc = 1; i++; continue
                    }
                    if (c == dq) {
                        in_dq = 0
                        emit_item(item)
                        if (done) exit
                        item = ""; i++; continue
                    }
                    if (cap) item = item c
                    i++; continue
                }
                if (in_sq) {
                    if (c == sq) {
                        in_sq = 0
                        emit_item(item)
                        if (done) exit
                        item = ""; i++; continue
                    }
                    if (cap) item = item c
                    i++; continue
                }
                if (c == "#") break
                if (substr(s, i, 3) == dq dq dq) {
                    in_ml = "dq3"; item = ""; i += 3; continue
                }
                if (substr(s, i, 3) == sq sq sq) {
                    in_ml = "sq3"; item = ""; i += 3; continue
                }
                if (c == dq) {
                    in_dq = 1; item = ""; i++; continue
                }
                if (c == sq) {
                    in_sq = 1; item = ""; i++; continue
                }
                if (c == "[") {
                    bracket_depth++
                } else if (c == "]") {
                    if (bracket_depth > 0) bracket_depth--
                    if (bracket_depth == 0) {
                        if (cap && kind == "list") {
                            done = 1; exit
                        }
                        cap = 0
                    }
                }
                i++
            }
            if ((in_ml == "dq3" || in_ml == "sq3") && cap && item != "") {
                item = item " "
            }
            if (in_dq || in_sq) {
                in_dq = 0; in_sq = 0; esc = 0; item = ""
            }
            if (in_ml == "" && bracket_depth == 0) {
                if (cap) exit
                cap = 0
            }
        }
    ' "$file"
}

_package_json_description() {
    local file="$1" raw=""
    [[ -f "$file" ]] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    raw=$(jq -er '.description | select(type == "string")' "$file" 2>/dev/null) || return 0
    raw="${raw//$'\r'/ }"
    raw="${raw//$'\n'/ }"
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    [[ -n "$raw" ]] && printf '%s\n' "$raw"
    return 0
}

_pyproject_marker_excludes_linux() {
    local marker="${1,,}" possible="" variable literal
    local variable_re='([a-z_]+)' literal_re="('[^']*'|\"[^\"]*\")"
    local comparator_re='[[:space:]]*(===?|!=|~=|[<>]=?|in|not[[:space:]]+in)[[:space:]]*'
    local comparison_re="^[[:space:]]*$variable_re$comparator_re$literal_re"
    local reversed_re="^[[:space:]]*$literal_re$comparator_re$variable_re"
    local operator_re='^[[:space:]]*(and|or|[()])'
    while [[ "$marker" == *[![:space:]]* ]]; do
        if [[ "$marker" =~ $comparison_re || "$marker" =~ $reversed_re ]]; then
            # The platform exclusions below use equality, so operand order is immaterial.
            if [[ "${BASH_REMATCH[1]}" == [\'\"]* ]]; then
                variable="${BASH_REMATCH[3]}" literal="${BASH_REMATCH[1]:1:-1}"
            else
                variable="${BASH_REMATCH[1]}" literal="${BASH_REMATCH[3]:1:-1}"
            fi
            case "$variable ${BASH_REMATCH[2]} $literal" in
                'sys_platform == win32'|'sys_platform == cygwin'|'sys_platform == darwin'|\
                'platform_system == windows'|'platform_system == darwin'|'os_name == nt') possible+=' 0' ;;
                *) possible+=' 1' ;; # Other comparisons may hold on Linux.
            esac
        elif [[ "$marker" =~ $operator_re ]]; then
            case "${BASH_REMATCH[1]}" in
                and) possible+=' &&' ;;
                or)  possible+=' ||' ;;
                '(') possible+=' (' ;;
                ')') possible+=' )' ;;
            esac
        else
            return 1
        fi
        marker="${marker:${#BASH_REMATCH[0]}}"
    done
    # Only generated tokens reach arithmetic evaluation. A syntax error keeps the requirement eligible.
    [[ -n "$possible" ]] && (( ! possible )) 2>/dev/null
}

_pyproject_pep508_name() {
    local -x LC_ALL=C
    local spec="$1" name marker
    if [[ "$spec" == *";"* ]]; then
        marker="${spec#*;}"
        spec="${spec%%;*}"
        if _pyproject_marker_excludes_linux "$marker"; then
            return 0
        fi
    fi
    name="${spec%%@*}"
    name="${name%%\[*}"
    name="${name%%[<>=!~[:space:]]*}"
    name="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]' | sed -E 's/[._-]+/-/g; s/^-+//; s/-+$//')"
    [[ "$name" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || return 0
    printf '%s\n' "$name"
}

_pyproject_backend_to_pkg() {
    local -x LC_ALL=C
    local raw="$1" mod
    mod="${raw%%:*}"
    mod="$(printf '%s' "$mod" | tr '[:upper:]' '[:lower:]' | sed -E 's/[._-]+/-/g; s/^-+//; s/-+$//')"
    # Only build-backend can name a submodule such as setuptools.build_meta.
    if [[ "${2:-}" == distribution ]]; then
        case "$mod" in
            setuptools|hatchling|flit-core|flit|poetry-core|poetry|pdm-backend|pdm-pep517|maturin|scikit-build-core|mesonpy|meson-python) ;;
            *) return 0 ;;
        esac
    fi
    case "$mod" in
        setuptools|setuptools-*) map_tool_to_package "python-setuptools" ;;
        hatchling|hatchling-*) map_tool_to_package "python-hatchling" ;;
        flit-core|flit-core-*|flit|flit-*) map_tool_to_package "python-flit-core" ;;
        poetry-core|poetry-core-*|poetry|poetry-*) map_tool_to_package "python-poetry-core" ;;
        pdm-backend|pdm-backend-*|pdm-pep517|pdm-pep517-*) map_tool_to_package "python-pdm-backend" ;;
        maturin|maturin-*) map_tool_to_package "maturin" ;;
        scikit-build-core|scikit-build-core-*) map_tool_to_package "python-scikit-build-core" ;;
        mesonpy|mesonpy-*|meson-python|meson-python-*) map_tool_to_package "meson-python" ;;
    esac
}

pyproject_is_compiled() {
    local -x LC_ALL=C
    local file="$1" backend req norm pkg
    pyproject_is_pep517 "$file" || return 1
    backend="$(_toml_extract "$file" "build-system" "build-backend" "scalar")"
    if [[ -n "$backend" ]]; then
        pkg="$(_pyproject_backend_to_pkg "$backend")"
        case "$pkg" in
            maturin|python-scikit-build-core|meson-python) return 0 ;;
        esac
    fi
    while IFS= read -r req; do
        [[ -n "$req" ]] || continue
        norm="$(_pyproject_pep508_name "$req")"
        [[ -n "$norm" ]] || continue
        pkg="$(_pyproject_backend_to_pkg "$norm" distribution)"
        case "$pkg" in
            maturin|python-scikit-build-core|meson-python) return 0 ;;
        esac
    done < <(_toml_extract "$file" "build-system" "requires" "list")
    return 1
}
