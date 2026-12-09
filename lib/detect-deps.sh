#!/bin/bash
# Detect build dependencies based on project files
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later

# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

set -euo pipefail

_detect_deps_lib_dir="$(realpath -- "$(dirname "${BASH_SOURCE[0]}")")"

# Source tool mapping functions
# shellcheck source=/dev/null
source "$_detect_deps_lib_dir/tool-mapping.sh"

# Source exclusion words functions
# shellcheck source=/dev/null
source "$_detect_deps_lib_dir/exclude-words.sh"

# Source shell command scanner functions
# shellcheck source=/dev/null
source "$_detect_deps_lib_dir/shell-scan.sh"

if ! declare -F aurgen_ls_files >/dev/null 2>&1; then
    # Same as lib/helpers.sh, for callers that source this file alone.
    aurgen_ls_files() { local root="$1"; shift; git -C "$root" ls-files -z "$@" | perl -0ne 'chomp; print "$_\n" unless /\n/'; }
fi

# Configuration
# Note: Using git ls-files with filter_pkgbuild_sources instead of find for better performance

# Detect dependencies from README.md files
# Usage: detect_readme_deps
# Returns: space-separated list of dependencies found in README
detect_readme_deps() {
    local -x LC_ALL=C
    local readme_deps=()
    local readme_file=""
    
    # Get exclusion words array
    local -a exclude_words
    readarray -t exclude_words <<< "$(get_exclude_words)"
    
    # Look for README files (case-insensitive)
    for readme in README.md README.txt README.rst README; do
        if [[ -f "$PROJECT_ROOT/$readme" ]]; then
            readme_file="$PROJECT_ROOT/$readme"
            break
        fi
    done
    
    if [[ -z "$readme_file" ]]; then
        return 0
    fi
    
    debug "[detect_readme_deps] Found README file: $readme_file" >&2
    
    # Extract dependencies from README content
    local content
    content=$(cat "$readme_file" 2>/dev/null || true)
    
    if [[ -z "$content" ]]; then
        return 0
    fi
    
    # Look for specific dependency patterns in the content
    # Focus on installation/requirements sections and package manager commands
    
    # Pacman -S package names. apt, yum, and brew names are not Arch packages.
    local pacman_deps
    pacman_deps=$(echo "$content" | grep -o -E 'pacman\s+-S\s+[a-zA-Z0-9_-]+(\s+[a-zA-Z0-9_-]+)*' | sed -E 's/pacman[[:space:]]+-S[[:space:]]*//' | tr ' ' '\n' | grep -v '^$' || true)
    
    # Sections that explicitly list packages. /regex/i is not a gawk flag.
    # The README awk scans run under LC_ALL=C: a Turkish LC_CTYPE makes tolower("I") a dotless i.
    local section_deps
    section_deps=$(echo "$content" | LC_ALL=C awk '
    BEGIN { in_deps_section = 0; deps = "" }
    tolower($0) ~ /^##?[[:space:]]*(installation|requirements|dependencies|prerequisites|build dependencies|make dependencies)/ { in_deps_section = 1; next }
    /^##?[[:space:]]*[^#]/ { in_deps_section = 0 }
    in_deps_section && /^\s*[-*+]\s*[a-zA-Z0-9_-]+/ { 
        gsub(/^\s*[-*+]\s*/, ""); 
        gsub(/\s*[:;].*$/, ""); 
        if ($0 ~ /^[a-zA-Z0-9_-]+$/) deps = deps " " $0 
    }
    END { print deps }
    ' | tr ' ' '\n' | grep -v '^$' || true)
    
    # 6. Backticked names on a Required: line, and on the single list line after it.
    # Optional names are not makedepends, including when that line follows Required.
    # Only inside a dependency section: an "Optional" doc-table row once pulled
    # the previous row's `lint` in as a makedepend. Every backtick on the line counts.
    local explicit_deps
    # shellcheck disable=SC2016 # literal backticks: Markdown code spans
    explicit_deps=$(echo "$content" | LC_ALL=C awk '
    tolower($0) ~ /^##?[[:space:]]*(installation|requirements|dependencies|prerequisites|build dependencies|make dependencies)/ { in_deps_section = 1; after_marker = 0; next }
    /^##?[[:space:]]*[^#]/ { in_deps_section = 0 }
    in_deps_section && (/Required/ || after_marker) && !/Optional/ { print }
    { after_marker = in_deps_section && /Required/ }
    ' | LC_ALL=C grep -oE '`[a-zA-Z0-9_-]+`' | tr -d '`' | tr '\n' ' ' || true)
    
    # 6.5. Look for AURGen's specific format: "Required: bash (v4+), getopt (GNU, from util-linux), makepkg, updpkgsums, curl, jq"
local aurgen_required_deps
aurgen_required_deps=$(echo "$content" | LC_ALL=C awk '
    BEGIN { in_required = 0; deps = "" }
    # Like step 6, a "Required:" marker counts only inside a dependency section.
    # Names on the marker line count: strip the label and parse the remainder.
    tolower($0) ~ /^##?[[:space:]]*(installation|requirements|dependencies|prerequisites|build dependencies|make dependencies)/ { in_deps_section = 1; in_required = 0; next }
    in_deps_section && /Required:/ { in_required = 1; sub(/^.*Required:[[:space:]]*/, "") }
    /Optional:/ { in_required = 0; next }
    /^##?\s*[^#]/ { in_deps_section = 0; in_required = 0; next }
    in_required && /[a-zA-Z0-9_-]+/ {
        # Extract package names from the line
        gsub(/[[:space:]]*\([^)]*\)/, "");  # Remove parenthetical descriptions
        gsub(/[[:space:]]*,[[:space:]]*/, " ");  # Replace commas with spaces
        gsub(/[[:space:]]+/, " ");  # Normalize spaces
        split($0, arr, " ");
        for (i in arr) {
            if (arr[i] ~ /^[a-zA-Z0-9_-]+$/) {
                deps = deps " " arr[i]
            }
        }
    }
    END { print deps }
    ' | tr ' ' '\n' | grep -v '^$' || true)
    
    # Install-section tool-name mentions are not scanned: they name runtime tools,
    # not makedepends, and awk gsub has no \1 backreference, so that scan only ever
    # kept a tool mentioned at the end of a line.

    # Combine all detected dependencies
    local all_deps
    all_deps=$(printf '%s\n%s\n%s\n%s' "$pacman_deps" "$section_deps" "$aurgen_required_deps" "$explicit_deps" | tr ' ' '\n' | LC_ALL=C tr '[:upper:]' '[:lower:]' | sort -u | grep -v '^$' || true)
    
    # Package names are lowercase, so "- Linux" must meet the lowercase exclusion list.
    # LC_ALL=C above keeps a Turkish locale from lowercasing I to a dotless i.
    # Filter for valid package names and add to dependencies
    while IFS= read -r dep; do
        if [[ -n "$dep" && "$dep" != -* && "$dep" =~ ^[a-zA-Z0-9_-]+$ && ${#dep} -gt 1 ]]; then
            # Check if dependency is in exclusion list
            local should_exclude=false
            for exclude_word in "${exclude_words[@]}"; do
                if [[ "$dep" == "$exclude_word" ]]; then
                    should_exclude=true
                    break
                fi
            done
            
            # Add dependency if not excluded
            if [[ "$should_exclude" == "false" ]]; then
                # Map tool names to their containing packages
                local mapped_dep
                mapped_dep=$(map_tool_to_package "$dep")
                readme_deps+=("$mapped_dep")
            fi
        fi
    done <<< "$all_deps"
    
    # Remove duplicates and return
    if (( ${#readme_deps[@]} > 0 )); then
        printf '%s\n' "${readme_deps[@]}" | sort -u | tr '\n' ' '
        debug "[detect_readme_deps] Found dependencies in README: ${readme_deps[*]}" >&2
    fi
}

# Detect makedepends based on project files
# Usage: detect_makedepends
# Returns: space-separated list of makedepends
detect_makedepends() {
    local -x LC_ALL=C
    local makedepends=()

    # Standalone callers may not have loaded the source filter; a caller's own
    # definition (a test stub) is kept.
    declare -F filter_pkgbuild_sources >/dev/null || _runtime_need_metadata || return 1

    # First, detect dependencies from README.md
    local readme_deps
    readme_deps=$(detect_readme_deps)
    if [[ -n "${readme_deps// }" ]]; then
        # Convert space-separated string to array
        readarray -t readme_deps_array <<< "$(echo "$readme_deps" | tr ' ' '\n')"
        makedepends+=("${readme_deps_array[@]}")
        debug "[detect_makedepends] Added README dependencies: $readme_deps" >&2
    fi
    
    # Check for CMake
    if [[ -f "$PROJECT_ROOT/CMakeLists.txt" ]]; then
        local mapped_cmake
        mapped_cmake=$(map_tool_to_package "cmake")
        makedepends+=("$mapped_cmake")
        local mapped_make
        mapped_make=$(map_tool_to_package "make")
        makedepends+=("$mapped_make")
    fi
    
    # Check for Makefile
    if [[ -f "$PROJECT_ROOT/Makefile" ]]; then
        local mapped_make
        mapped_make=$(map_tool_to_package "make")
        makedepends+=("$mapped_make")
    fi
    
    # Check for Python pyproject.toml (PEP 517/621) or legacy setup.py
    if pyproject_is_pep517 "$PROJECT_ROOT/pyproject.toml"; then
        local -a pep517_deps=()
        readarray -t pep517_deps < <(_pyproject_makedepends "$PROJECT_ROOT/pyproject.toml")
        if (( ${#pep517_deps[@]} )); then
            makedepends+=("${pep517_deps[@]}")
        fi
    elif [[ -f "$PROJECT_ROOT/setup.py" ]]; then
        local mapped_setuptools
        mapped_setuptools=$(map_tool_to_package "python-setuptools")
        makedepends+=("$mapped_setuptools")
    fi
    
    # Check for package.json (Node.js)
    if [[ -f "$PROJECT_ROOT/package.json" ]]; then
        local mapped_npm
        mapped_npm=$(map_tool_to_package "npm")
        makedepends+=("$mapped_npm")
    fi
    
    # Check for C++ files using filtered file list
    if aurgen_ls_files "$PROJECT_ROOT" | filter_pkgbuild_sources | grep -E '\.(cpp|cc|cxx|c\+\+)$' | grep . >/dev/null; then
        local mapped_gcc
        mapped_gcc=$(map_tool_to_package "gcc")
        makedepends+=("$mapped_gcc")
    fi
    
    # Check for C files using filtered file list
    if aurgen_ls_files "$PROJECT_ROOT" | filter_pkgbuild_sources | grep -E '\.c$' | grep . >/dev/null; then
        local mapped_gcc
        mapped_gcc=$(map_tool_to_package "gcc")
        makedepends+=("$mapped_gcc")
    fi
    
    # Check for Rust (Cargo.toml)
    if [[ -f "$PROJECT_ROOT/Cargo.toml" ]]; then
        local mapped_rust
        mapped_rust=$(map_tool_to_package "rust")
        makedepends+=("$mapped_rust")
        local mapped_cargo
        mapped_cargo=$(map_tool_to_package "cargo")
        makedepends+=("$mapped_cargo")
    fi
    
    # Check for Go (go.mod)
    if [[ -f "$PROJECT_ROOT/go.mod" ]]; then
        local mapped_go
        mapped_go=$(map_tool_to_package "go")
        makedepends+=("$mapped_go")
    fi
    
    # Check for Java (pom.xml or build.gradle)
    if [[ -f "$PROJECT_ROOT/pom.xml" ]]; then
        local mapped_maven
        mapped_maven=$(map_tool_to_package "maven")
        makedepends+=("$mapped_maven")
        local mapped_jdk
        mapped_jdk=$(map_tool_to_package "jdk-openjdk")
        makedepends+=("$mapped_jdk")
    fi
    
    if [[ -f "$PROJECT_ROOT/build.gradle" ]]; then
        local mapped_gradle
        mapped_gradle=$(map_tool_to_package "gradle")
        makedepends+=("$mapped_gradle")
        local mapped_jdk
        mapped_jdk=$(map_tool_to_package "jdk-openjdk")
        makedepends+=("$mapped_jdk")
    fi
    
    # Check for Meson
    if [[ -f "$PROJECT_ROOT/meson.build" ]]; then
        local mapped_meson
        mapped_meson=$(map_tool_to_package "meson")
        makedepends+=("$mapped_meson")
        local mapped_ninja
        mapped_ninja=$(map_tool_to_package "ninja")
        makedepends+=("$mapped_ninja")
    fi
    
    # Check for Autotools
    if [[ -f "$PROJECT_ROOT/configure.ac" ]] || [[ -f "$PROJECT_ROOT/configure.in" ]]; then
        local mapped_autoconf
        mapped_autoconf=$(map_tool_to_package "autoconf")
        makedepends+=("$mapped_autoconf")
        local mapped_automake
        mapped_automake=$(map_tool_to_package "automake")
        makedepends+=("$mapped_automake")
        local mapped_libtool
        mapped_libtool=$(map_tool_to_package "libtool")
        makedepends+=("$mapped_libtool")
        local mapped_make
        mapped_make=$(map_tool_to_package "make")
        makedepends+=("$mapped_make")
    fi
    
    # Use the Qt majors requested by CMake, falling back to Qt6 for qmake projects.
    # Bare Qt5/Qt6 lookups count wherever they appear. A component lookup such as
    # Qt6Core counts only when it is REQUIRED and outside any block: that lookup
    # fails configure without the package (QUIET only silences messages), so it is
    # never optional.
    local -a qt_majors=()
    if [[ -f "$PROJECT_ROOT/CMakeLists.txt" ]]; then
        mapfile -t qt_majors < <(perl -0777 -ne '
            print "$1\n" while /^\h*(?i:find_package)\s*\(\s*Qt([56])(?=[\s)])/mg;
            my %seen = map { $_ => 1 } /^\h*(?i:find_package)\s*\(\s*Qt([56])(?=[\s)])/mg;
            (my $src = $_) =~ s/#.*//g;
            my $depth = 0;
            while ($src =~ /\b([A-Za-z_]\w*)\s*(\((?:[^()]++|(?2))*\))/g) {
                my ($cmd, $args) = (lc $1, $2);
                if ($cmd =~ /^(?:if|foreach|while|function|macro)$/) {
                    $depth++;
                } elsif ($cmd =~ /^end(?:if|foreach|while|function|macro)$/) {
                    $depth-- if $depth;
                } elsif (!$depth && $cmd eq "find_package"
                         && $args =~ /^\(\s*Qt([56])[A-Z][A-Za-z0-9]*(?=[\s)])/) {
                    my $major = $1;
                    print "$major\n" if $args =~ /\bREQUIRED\b/
                        && !$seen{$major}++;
                }
            }
        ' "$PROJECT_ROOT/CMakeLists.txt")
    fi
    if (( ${#qt_majors[@]} == 0 )) && aurgen_ls_files "$PROJECT_ROOT" | filter_pkgbuild_sources | grep -E '\.pro$' | grep . >/dev/null; then
        qt_majors+=(6)
    fi
    local qt_major mapped_qt
    for qt_major in "${qt_majors[@]}"; do
        mapped_qt=$(map_tool_to_package "qt${qt_major}-base")
        makedepends+=("$mapped_qt")
    done
    
    # Check for Vala using filtered file list
    if aurgen_ls_files "$PROJECT_ROOT" | filter_pkgbuild_sources | grep -E '\.vala$' | grep . >/dev/null; then
        local mapped_vala
        mapped_vala=$(map_tool_to_package "vala")
        makedepends+=("$mapped_vala")
    fi
    
    # Check for TypeScript using filtered file list
    if aurgen_ls_files "$PROJECT_ROOT" | filter_pkgbuild_sources | grep -E '\.(ts|tsx)$' | grep . >/dev/null; then
        local mapped_typescript
        mapped_typescript=$(map_tool_to_package "typescript")
        makedepends+=("$mapped_typescript")
    fi
    
    # Check for SCSS/SASS using filtered file list
    if aurgen_ls_files "$PROJECT_ROOT" | filter_pkgbuild_sources | grep -E '\.(scss|sass)$' | grep . >/dev/null; then
        local mapped_sassc
        mapped_sassc=$(map_tool_to_package "sassc")
        makedepends+=("$mapped_sassc")
    fi
    
    # Check for pkg-config (common dependency) using filtered file list
    if aurgen_ls_files "$PROJECT_ROOT" | filter_pkgbuild_sources | grep -E '\.pc\.in$' | grep . >/dev/null; then
        local mapped_pkgconf
        mapped_pkgconf=$(map_tool_to_package "pkgconf")
        makedepends+=("$mapped_pkgconf")
    fi
    
    # Check for gettext (internationalization) using filtered file list
    if aurgen_ls_files "$PROJECT_ROOT" | filter_pkgbuild_sources | grep -E '\.(po|pot)$' | grep . >/dev/null; then
        local mapped_gettext
        mapped_gettext=$(map_tool_to_package "gettext")
        makedepends+=("$mapped_gettext")
    fi
    
    # Check for asciidoc documentation using filtered file list
    if aurgen_ls_files "$PROJECT_ROOT" | filter_pkgbuild_sources | grep -E '\.adoc$' | grep . >/dev/null; then
        local mapped_asciidoc
        mapped_asciidoc=$(map_tool_to_package "asciidoc")
        makedepends+=("$mapped_asciidoc")
    fi
    
    # Whole-repo greps for "gh ", "aur" and "git" matched ordinary words ("high" in a
    # LICENSE) and are not build evidence. git comes from signed-tag and git mode.

    # Remove duplicates and return
    printf '%s\n' "${makedepends[@]}" | sort -u | tr '\n' ' '
}

# Package name without a version operator.
pkg_dep_base() {
    local dep="$1"
    dep="${dep%%>=*}"
    dep="${dep%%<=*}"
    dep="${dep%%=*}"
    dep="${dep%%>*}"
    dep="${dep%%<*}"
    printf '%s' "$dep"
}

# Keep each distinct constraint, replacing a bare name in its original position.
_merge_dep_constraints() {
    local -n deps="$1"
    local -a kept=()
    local -A seen=() first_index=()
    local dep base index
    for dep in "${deps[@]}"; do
        [[ -z "$dep" || -n "${seen[$dep]:-}" ]] && continue
        base="$(pkg_dep_base "$dep")"
        [[ -n "$base" ]] || continue
        seen["$dep"]=1
        index="${first_index[$base]:-}"
        if [[ -z "$index" ]]; then
            first_index["$base"]=${#kept[@]}
        elif [[ "$dep" == "$base" ]]; then
            continue
        elif [[ "${kept[index]}" == "$base" ]]; then
            kept[index]="$dep"
            continue
        fi
        kept+=("$dep")
    done
    deps=("${kept[@]}")
}

# Interpreter token from a shebang line, or nothing.
_shebang_program() {
    local line="$1"
    local tok
    local -a toks=()
    [[ "$line" == '#!'* ]] || return 0
    line="${line#\#!}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" ]] && return 0
    read -ra toks <<< "$line"
    if [[ "${toks[0]}" == "env" || "${toks[0]}" == */env ]]; then
        for tok in "${toks[@]}"; do
            case "$tok" in
                env|*/env|-*) continue ;;
            esac
            printf '%s\n' "$tok"
            return 0
        done
        return 0
    fi
    printf '%s\n' "${toks[0]##*/}"
}

# Shebang interpreters that ship in a known package. sh is bash on Arch; the
# mapping table has no sh arm.
_interpreter_package() {
    case "$1" in
        bash) map_tool_to_package bash ;;
        sh) printf '%s\n' bash ;;
        python|python3) map_tool_to_package python3 ;;
        perl) map_tool_to_package perl ;;
        ruby) map_tool_to_package ruby ;;
        node) map_tool_to_package node ;;
    esac
}

# Package from an explicit tool-mapping.sh arm. The default arm echoes the
# tool unchanged, and a substring match would treat ip as mapped because of zip.
_resolved_package() {
    local -x LC_ALL=C
    local tool="$1"
    local map_file pkg
    [[ "$tool" =~ ^[A-Za-z0-9][A-Za-z0-9_+.-]*$ ]] || return 0
    if ! declare -p _TOOL_RESOLVED >/dev/null 2>&1; then
        declare -gA _TOOL_RESOLVED=()
    fi
    if [[ -n "${_TOOL_RESOLVED[$tool]+x}" ]]; then
        pkg="${_TOOL_RESOLVED[$tool]}"
        [[ -n "$pkg" ]] && printf '%s\n' "$pkg"
        return 0
    fi
    map_file="$_detect_deps_lib_dir/tool-mapping.sh"
    pkg=""
    if awk -v tool="$tool" 'BEGIN { found = 0 } $1 == tool ")" { found = 1; exit } END { exit (found ? 0 : 1) }' "$map_file"; then
        pkg="$(map_tool_to_package "$tool")"
    fi
    _TOOL_RESOLVED["$tool"]="$pkg"
    [[ -n "$pkg" ]] && printf '%s\n' "$pkg"
}

_is_python_stdlib() {
    case "$1" in
        __future__|abc|argparse|array|ast|asyncio|atexit|base64|binascii|bisect|builtins|bz2|calendar|cmath|cmd|code|codecs|collections|colorsys|compileall|concurrent|configparser|contextlib|contextvars|copy|copyreg|csv|ctypes|dataclasses|datetime|decimal|difflib|dis|doctest|email|enum|errno|faulthandler|fcntl|filecmp|fileinput|fnmatch|fractions|ftplib|functools|gc|getopt|getpass|gettext|glob|grp|gzip|hashlib|heapq|hmac|html|http|imaplib|importlib|inspect|io|ipaddress|itertools|json|keyword|linecache|locale|logging|lzma|mailbox|marshal|math|mimetypes|mmap|multiprocessing|netrc|numbers|operator|os|pathlib|pdb|pickle|pkgutil|platform|plistlib|poplib|posix|pprint|pwd|py_compile|pydoc|queue|quopri|random|re|readline|reprlib|resource|runpy|sched|secrets|select|selectors|shelve|shlex|shutil|signal|site|smtplib|socket|socketserver|sqlite3|ssl|stat|statistics|string|struct|subprocess|sys|sysconfig|syslog|tarfile|tempfile|termios|textwrap|threading|time|timeit|token|tokenize|trace|traceback|tracemalloc|tty|types|typing|unicodedata|unittest|urllib|uuid|venv|warnings|wave|weakref|webbrowser|wsgiref|xml|xmlrpc|zipfile|zipimport|zlib|zoneinfo)
            return 0
            ;;
    esac
    return 1
}

# Top-level import names, one per line.
_python_modules() {
    local LC_ALL=C
    local file="$1"
    local line rest part
    local -a parts=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]] ]] && continue
        [[ "$line" =~ ^# ]] && continue
        if [[ "$line" =~ ^import[[:space:]]+(.*)$ ]]; then
            rest="${BASH_REMATCH[1]}"
            rest="${rest%%#*}"
            IFS=',' read -ra parts <<< "$rest"
            for part in "${parts[@]}"; do
                part="${part#"${part%%[![:space:]]*}"}"
                part="${part%%[[:space:]]*}"
                part="${part%%.*}"
                [[ "$part" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
                printf '%s\n' "$part"
            done
        elif [[ "$line" =~ ^from[[:space:]]+([A-Za-z_][A-Za-z0-9_]*)([[:space:].]|$) ]]; then
            printf '%s\n' "${BASH_REMATCH[1]}"
        fi
    done < "$file"
}

pyproject_is_pep517() {
    local -x LC_ALL=C
    local file="$1"
    [[ -f "$file" ]] || return 1
    grep -Eq '^[[:space:]]*\[(build-system|project)\][[:space:]]*(#.*)?$' "$file"
}

# Print the repo-relative readme file a PEP 517 pyproject.toml under <root> names in
# [project] readme: the string form, the inline {file = "..."} table or a
# [project.readme] table's file key. Only for build backends that abort when that
# file is missing (hatchling, flit-core, pdm-backend), so the release filter keeps
# it; other backends (setuptools only warns) print nothing, which leaves release
# tarballs they already built unchanged. Prints nothing for an absolute path or
# one containing "..".
# Usage: pyproject_readme_path <root>
pyproject_readme_path() {
    local -x LC_ALL=C
    local file="$1/pyproject.toml" path
    pyproject_is_pep517 "$file" || return 0
    case "$(_toml_extract "$file" "build-system" "build-backend" "scalar")" in
        hatchling.build|flit_core.buildapi|pdm.backend) ;;
        *) return 0 ;;
    esac
    path=$(awk '
        function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
        function unquote(s,   q) {
            q = substr(s, 1, 1)
            if (q != "\"" && q != "\047") return ""
            s = substr(s, 2)
            if (index(s, q) == 0) return ""
            return substr(s, 1, index(s, q) - 1)
        }
        {
            line = $0
            sub(/\r$/, "", line)
            t = trim(line)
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
                exit
            }
            if (section == "[project.readme]" && key == "file") {
                print unquote(val)
                exit
            }
        }
    ' "$file" 2>/dev/null) || return 0
    while [[ "$path" == ./* ]]; do
        path="${path#./}"
    done
    [[ -n "$path" && "$path" != /* && "$path" != *..* && "$path" != *$'\n'* ]] || return 0
    printf '%s\n' "$path"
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
                if (substr(trimmed, 1, 2) == "[[") {
                    hdr = trimmed
                    sub(/#.*$/, "", hdr)
                    hdr = trim(hdr)
                    if (hdr ~ /^\[\[[ \t]*[A-Za-z0-9_.-]+[ \t]*\]\]$/) {
                        section = hdr
                        cap = 0
                    }
                    next
                }
                if (substr(trimmed, 1, 1) == "[") {
                    hdr = trimmed
                    sub(/#.*$/, "", hdr)
                    hdr = trim(hdr)
                    if (hdr ~ /^\[[ \t]*[A-Za-z0-9_.-]+[ \t]*\]$/) {
                        sub(/^\[[ \t]*/, "", hdr)
                        sub(/[ \t]*\]$/, "", hdr)
                        section = hdr
                        cap = 0
                    }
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

_node_is_buildsys() {
    local root="${1:-}"
    [[ -n "$root" && -f "$root/package.json" ]] || return 1
    [[ ! -f "$root/CMakeLists.txt" && ! -f "$root/Makefile" && ! -f "$root/setup.py" ]] || return 1
    ! pyproject_is_pep517 "$root/pyproject.toml"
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
        pkg="$(_pyproject_backend_to_pkg "$norm")"
        case "$pkg" in
            maturin|python-scikit-build-core|meson-python) return 0 ;;
        esac
    done < <(_toml_extract "$file" "build-system" "requires" "list")
    return 1
}

_pyproject_makedepends() {
    local -x LC_ALL=C
    local file="$1" backend req norm pkg backend_found=0
    local -A emitted=()
    for pkg in python-build python-installer python-wheel; do
        pkg="$(map_tool_to_package "$pkg")"
        if [[ -n "$pkg" && -z "${emitted[$pkg]:-}" ]]; then
            emitted["$pkg"]=1
            printf '%s\n' "$pkg"
        fi
    done
    backend="$(_toml_extract "$file" "build-system" "build-backend" "scalar")"
    if [[ -n "$backend" ]]; then
        pkg="$(_pyproject_backend_to_pkg "$backend")"
        if [[ -n "$pkg" ]]; then
            backend_found=1
            if [[ -z "${emitted[$pkg]:-}" ]]; then
                emitted["$pkg"]=1
                printf '%s\n' "$pkg"
            fi
        fi
    fi
    while IFS= read -r req; do
        [[ -n "$req" ]] || continue
        norm="$(_pyproject_pep508_name "$req")"
        [[ -n "$norm" ]] || continue
        pkg="$(_pyproject_backend_to_pkg "$norm")"
        if [[ -n "$pkg" ]]; then
            backend_found=1
        elif [[ "$norm" == "wheel" ]]; then
            continue
        else
            pkg="$(_resolved_package "python-$norm")"
            [[ -n "$pkg" ]] || pkg="$(_resolved_package "$norm")"
        fi
        if [[ -n "$pkg" && -z "${emitted[$pkg]:-}" ]]; then
            emitted["$pkg"]=1
            printf '%s\n' "$pkg"
        fi
    done < <(_toml_extract "$file" "build-system" "requires" "list")
    if (( ! backend_found )); then
        pkg="$(map_tool_to_package "python-setuptools")"
        if [[ -n "$pkg" && -z "${emitted[$pkg]:-}" ]]; then
            emitted["$pkg"]=1
            printf '%s\n' "$pkg"
        fi
    fi
    if [[ -n "${emitted[python-scikit-build-core]:-}" ]]; then
        for pkg in cmake ninja; do
            pkg="$(map_tool_to_package "$pkg")"
            if [[ -n "$pkg" && -z "${emitted[$pkg]:-}" ]]; then
                emitted["$pkg"]=1
                printf '%s\n' "$pkg"
            fi
        done
    fi
    if [[ -n "${emitted[meson-python]:-}" ]]; then
        for pkg in meson ninja; do
            pkg="$(map_tool_to_package "$pkg")"
            if [[ -n "$pkg" && -z "${emitted[$pkg]:-}" ]]; then
                emitted["$pkg"]=1
                printf '%s\n' "$pkg"
            fi
        done
    fi
}

# make install runs in a copy so the project tree is never the DESTDIR.
_runtime_install_cleanup() {
    local status=$?
    if [[ -n "${_RUNTIME_COPY:-}" ]]; then
        rm -rf "$_RUNTIME_COPY"
    fi
    if [[ -n "${_RUNTIME_DEST:-}" ]]; then
        rm -rf "$_RUNTIME_DEST"
    fi
    _RUNTIME_COPY=""
    _RUNTIME_DEST=""
    exit "$status"
}

_runtime_need_metadata() {
    if ! declare -F pkg_shipped_source_files >/dev/null; then
        # Standalone callers may not have loaded the packaging filter yet.
        # shellcheck source=/dev/null
        source "$_detect_deps_lib_dir/project-metadata.sh" || return 1
    fi
}

# Read newline-separated project paths on stdin; print, NUL-delimited, the files and
# symlinks whose directory is that same directory on disk. A tracked directory replaced
# by a symlink would otherwise lead the scan into whatever tree the link names.
_runtime_physical_entries() {
    perl -MCwd=abs_path -e '
        my $root = shift;
        my $real = abs_path($root);
        exit 0 unless defined $real;
        my %same;
        while (my $rel = <STDIN>) {
            chomp $rel;
            next if $rel eq "";
            if ($rel =~ m{^(.*)/}) {
                my $dir = $1;
                unless (exists $same{$dir}) {
                    my $path = abs_path("$root/$dir");
                    $same{$dir} = (defined $path && $path eq "$real/$dir") ? 1 : 0;
                }
                next unless $same{$dir};
            }
            print "$rel\0" if -l "$root/$rel" || -f "$root/$rel";
        }
    ' "$PROJECT_ROOT"
}

# The tracked entries the active source mode ships, selected once per scan.
_RUNTIME_PACKAGED=()
_RUNTIME_PACKAGED_READY=0
_runtime_packaged_load() {
    local rel
    _runtime_need_metadata || return 1
    _RUNTIME_PACKAGED=()
    while IFS= read -r -d '' rel; do
        _RUNTIME_PACKAGED+=("$rel")
    done < <(pkg_shipped_source_files 2>/dev/null | _runtime_physical_entries)
    _RUNTIME_PACKAGED_READY=1
}

# Emit the shipped working-tree entries, optionally only those under [prefix/], NUL-delimited.
_runtime_packaged_files() {
    local prefix="${1:-}" rel
    (( _RUNTIME_PACKAGED_READY )) || _runtime_packaged_load || return 1
    for rel in ${_RUNTIME_PACKAGED[@]+"${_RUNTIME_PACKAGED[@]}"}; do
        if [[ -z "$prefix" || "$rel" == "$prefix"* ]]; then
            printf '%s\0' "$rel"
        fi
    done
}

# The copy goes to <private mktemp dir>/src. That dir is never deleted and re-created,
# so no other user can slip a symlink into the path between the two steps.
_runtime_project_copy() {
    local work="$1"
    local dest="$work/src"
    mkdir "$dest" || return 1
    if [[ "$(git -C "$PROJECT_ROOT" rev-parse --is-inside-work-tree 2>/dev/null)" == true ]]; then
        _runtime_packaged_files |
            tar -C "$PROJECT_ROOT" --no-recursion --null --verbatim-files-from -T - -cf - 2>/dev/null |
            tar -C "$dest" -xf - 2>/dev/null
    else
        tar -C "$PROJECT_ROOT" --exclude=.git --exclude=aur -cf - . 2>/dev/null |
            tar -C "$dest" -xf - 2>/dev/null
    fi
}

_runtime_bwrap_usable() {
    bwrap --unshare-all --new-session --die-with-parent \
        --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp --tmpfs /run \
        true >/dev/null 2>&1
}

_runtime_try_install() {
    local -x LC_ALL=C
    local makefile="$PROJECT_ROOT/Makefile"
    local install_var path
    local -a make_args=()
    [[ -f "$makefile" ]] || return 1
    grep -E -q '^install:' "$makefile" || return 1
    # The project's Makefile runs at generation time, outside makepkg and fakeroot. Run it
    # only in a bubblewrap sandbox: read-only root, writable copy and DESTDIR, no network.
    if ! command -v bwrap >/dev/null 2>&1; then
        warn "[detect_runtime_deps] bwrap not found; skipping make install scan (install bubblewrap to enable it)" >&2
        return 1
    fi
    if ! _runtime_bwrap_usable; then
        warn "[detect_runtime_deps] bwrap sandbox unavailable; skipping make install scan" >&2
        return 1
    fi
    _RUNTIME_COPY="$(mktemp -d -t aurgen-rtdep-copy.XXXXXX)"
    _RUNTIME_DEST="$(mktemp -d -t aurgen-rtdep-dest.XXXXXX)"
    _runtime_project_copy "$_RUNTIME_COPY" || return 1
    make_args=(install "DESTDIR=$_RUNTIME_DEST" PREFIX=/usr)
    if declare -p PKG_INSTALL_VARS >/dev/null 2>&1; then
        for install_var in "${PKG_INSTALL_VARS[@]}"; do
            [[ -z "$install_var" ]] && continue
            if [[ ! "$install_var" =~ ^[A-Za-z_][A-Za-z0-9_]*=[A-Za-z0-9._/+-]+$ ]]; then
                warn "[detect_runtime_deps] skipping unsafe install variable" >&2
                continue
            fi
            make_args+=("$install_var")
        done
    fi
    # stdout would be captured as the depends list.
    # unshare-all: no network, and a PID namespace so nothing make starts outlives it.
    # new-session blocks terminal input injection. /run is masked because a read-only
    # bind still lets a process connect to D-Bus sockets there and run code outside.
    if ! bwrap --unshare-all --new-session --die-with-parent \
            --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp --tmpfs /run \
            --bind "$_RUNTIME_COPY" "$_RUNTIME_COPY" --bind "$_RUNTIME_DEST" "$_RUNTIME_DEST" \
            make -C "$_RUNTIME_COPY/src" "${make_args[@]}" >/dev/null; then
        warn "[detect_runtime_deps] make install failed" >&2
        return 1
    fi
    while IFS= read -r path; do
        [[ -n "$path" ]] && _RUNTIME_FILES+=("$path")
    done < <(find "$_RUNTIME_DEST" -type f -print)
    return 0
}

# Copy-rule sources are what package() installs when there is no install target.
_runtime_fill_copy_rules() {
    local rule src excludes exclude path in_work_tree root_real real prefix
    local found=0
    local -a rules=() exclude_array=() patterns=()
    declare -F get_copy_directories >/dev/null 2>&1 || return 1
    mapfile -t rules < <(get_copy_directories)
    (( ${#rules[@]} )) || return 1
    root_real=$(realpath -e -- "$PROJECT_ROOT" 2>/dev/null) || return 1
    in_work_tree=$(git -C "$PROJECT_ROOT" rev-parse --is-inside-work-tree 2>/dev/null) || in_work_tree=false
    for rule in "${rules[@]}"; do
        [[ -z "$rule" ]] && continue
        IFS=':' read -r src _ _ excludes <<< "$rule"
        [[ -n "$src" ]] || continue
        # A copy root may link to another project directory, whose tracked files are
        # listed under the target's path. A root resolving outside the project is not scanned.
        real=$(realpath -e -- "$PROJECT_ROOT/$src" 2>/dev/null) || continue
        [[ -d "$real" ]] || continue
        if [[ "$real" == "$root_real" ]]; then
            prefix=""
        elif [[ "$real" == "$root_real"/* ]]; then
            prefix="${real#"$root_real"/}/"
        else
            continue
        fi
        found=1
        patterns=()
        IFS=',' read -ra exclude_array <<< "$excludes"
        for exclude in "${exclude_array[@]}"; do
            exclude="${exclude#"${exclude%%[![:space:]]*}"}"
            exclude="${exclude%"${exclude##*[![:space:]]}"}"
            [[ -n "$exclude" ]] && patterns+=("$exclude")
        done
        while IFS= read -r -d '' path; do
            path="${path#./}"
            [[ -L "$PROJECT_ROOT/$path" ]] && continue
            for exclude in "${patterns[@]}"; do
                case "$path" in
                    "$prefix"$exclude/*) continue 2 ;;
                esac
            done
            _RUNTIME_FILES+=("$PROJECT_ROOT/$path")
        done < <(
            if [[ "$in_work_tree" == true ]]; then
                _runtime_packaged_files "$prefix"
            else
                cd -- "$PROJECT_ROOT" && find "./$prefix" -type f -print0
            fi
        )
    done
    (( found ))
}

_runtime_fill_tracked() {
    local file path real root_real full_checkout=0
    root_real=$(realpath -e -- "$PROJECT_ROOT" 2>/dev/null) || return 0
    [[ "$(pkg_source_mode)" == release ]] || full_checkout=1
    while IFS= read -r -d '' file; do
        case "$file" in
            tests/*|test/*|doc/*|docs/*) continue ;;
        esac
        # A full checkout also carries generated, CI, editor and build trees that are
        # not part of the program; the release filter already drops them.
        if (( full_checkout )) && pkg_checkout_path_is_unscanned "$file"; then
            continue
        fi
        path="$PROJECT_ROOT/$file"
        if [[ -L "$path" ]]; then
            real=$(realpath -e -- "$path" 2>/dev/null) || continue
            [[ "$real" == "$root_real"/* ]] || continue
        fi
        [[ -f "$path" && -r "$path" ]] || continue
        _RUNTIME_FILES+=("$path")
    done < <(_runtime_packaged_files)
}

_runtime_collect_files() {
    _RUNTIME_FILES=()
    # Select the shipped files here, so the subshells below share one selection.
    _RUNTIME_PACKAGED_READY=0
    if [[ "$(git -C "$PROJECT_ROOT" rev-parse --is-inside-work-tree 2>/dev/null)" == true ]]; then
        _runtime_packaged_load || return 1
    else
        _runtime_need_metadata || return 1
    fi
    if _runtime_try_install; then
        warn "[detect_runtime_deps] source: installed files" >&2
        return 0
    fi
    _RUNTIME_FILES=()
    if _runtime_fill_copy_rules; then
        warn "[detect_runtime_deps] source: copy rules" >&2
        return 0
    fi
    _RUNTIME_FILES=()
    warn "[detect_runtime_deps] source: tracked files" >&2
    _runtime_fill_tracked
}

_runtime_systemd_units() {
    local path unit scope kind
    local -a timers=() services=()
    [[ -n "${_RUNTIME_DEST:-}" ]] || return 0
    for path in "${_RUNTIME_FILES[@]}"; do
        unit="${path#"$_RUNTIME_DEST/"}"
        case "$unit" in
            usr/lib/systemd/system/*) scope=system; unit="${unit#usr/lib/systemd/system/}" ;;
            usr/lib/systemd/user/*) scope=user; unit="${unit#usr/lib/systemd/user/}" ;;
            *) continue ;;
        esac
        [[ "$unit" != */* ]] || continue
        kind="${unit##*.}"
        case "$kind" in
            timer) timers+=("$scope:$unit") ;;
            service) services+=("$scope:$unit") ;;
        esac
    done
    if (( ${#timers[@]} )); then
        printf '%s\n' "${timers[@]}" | sort -u
    elif (( ${#services[@]} )); then
        printf '%s\n' "${services[@]}" | sort -u
    fi
}

_runtime_script_kind() {
    local path="$1"
    local first="" prog="" kind=""
    IFS= read -r first < "$path" || true
    prog="$(_shebang_program "$first")"
    case "$prog" in
        bash|sh) kind=shell ;;
        python|python3) kind=python ;;
    esac
    case "$path" in
        *.sh|*.bash)
            [[ -z "$kind" ]] && kind=shell
            ;;
        *.py)
            kind=python
            ;;
    esac
    printf '%s\n' "$kind"
}

# depends for shipped scripts: shebang interpreter, mapped shell commands, and
# python-<module> only when that name is in the mapping table. An install
# target is scanned from the files it installs; otherwise copy-rule sources;
# otherwise tracked files except tests/, test/, doc/ and docs/. Each source mode scans
# the files it ships: release the filtered tree, archive and signed-tag the checkout,
# and only entries physically inside the project are opened. A presence check
# suggests an optdepend unless its missing branch fails. Unguarded calls still
# contribute depends. Configured PKG_DEPENDS are listed first.
# A !name entry in PKG_DEPENDS drops name from the detected set without
# being emitted itself, and a detected package named in PKG_OPTDEPENDS is left out.
# Space-separated, empty when there is nothing to emit.
_detect_runtime_deps_impl() {
    local -x LC_ALL=C
    local -a detected=()
    local -a merged=()
    local -A seen=()
    local -A dropped=()
    local -A suggestions=()
    local -A file_defined=()
    local -A unmapped=() own_names=() unmapped_py=() configured=()
    local path first prog kind pkg cmd usage mod base cfg

    trap _runtime_install_cleanup EXIT
    _RUNTIME_COPY=""
    _RUNTIME_DEST=""
    _runtime_collect_files

    # A package the config lists in optdepends stays optional: it is neither
    # suggested again nor added to depends below.
    local -A optional=()
    if declare -p PKG_OPTDEPENDS >/dev/null 2>&1; then
        for cfg in "${PKG_OPTDEPENDS[@]}"; do
            [[ -n "$cfg" ]] && optional["$(pkg_dep_base "${cfg%%:*}")"]=1
        done
    fi

    # Commands named after the project's own files (its bin/ scripts) are not missing packages.
    while IFS= read -r cmd; do
        [[ -n "$cmd" ]] || continue
        cmd="${cmd##*/}"
        own_names["$cmd"]=1
        # A dotfile such as .notes has no stem; an empty key is not a valid subscript.
        [[ -n "${cmd%.*}" ]] && own_names["${cmd%.*}"]=1
    done < <(aurgen_ls_files "$PROJECT_ROOT" 2>/dev/null)

    for path in "${_RUNTIME_FILES[@]}"; do
        [[ -f "$path" && -r "$path" ]] || continue
        first=""
        IFS= read -r first < "$path" || true
        prog="$(_shebang_program "$first")"
        kind="$(_runtime_script_kind "$path")"
        if [[ -n "$prog" ]]; then
            pkg="$(_interpreter_package "$prog")"
            if [[ -n "$pkg" && -z "${seen[$pkg]:-}" ]]; then
                seen["$pkg"]=1
                detected+=("$pkg")
            fi
        fi
        if [[ "$kind" == shell ]]; then
            file_defined=()
            while IFS= read -r cmd; do
                [[ -n "$cmd" ]] && file_defined["$cmd"]=1
            done < <(_shell_defined_functions "$path")
            while IFS=' ' read -r usage cmd; do
                case "$usage" in
                    optional) suggestions["${cmd##*/}"]=1; continue ;;
                    guarded) continue ;;
                esac
                [[ -n "${file_defined[$cmd]:-}" ]] && continue
                cmd="${cmd##*/}"
                pkg="$(_resolved_package "$cmd")"
                if [[ -z "$pkg" ]]; then
                    case "$(type -t -- "$cmd" 2>/dev/null)" in
                        builtin|keyword) ;;
                        *) [[ -n "${own_names[$cmd]:-}" ]] || unmapped["$cmd"]=1 ;;
                    esac
                    continue
                fi
                [[ -n "${seen[$pkg]:-}" ]] && continue
                seen["$pkg"]=1
                detected+=("$pkg")
            done < <(_shell_command_usage "$path")
        elif [[ "$kind" == python ]]; then
            while IFS= read -r mod; do
                [[ -z "$mod" ]] && continue
                _is_python_stdlib "$mod" && continue
                pkg="$(_resolved_package "python-$mod")"
                [[ -z "$pkg" || -n "${seen[$pkg]:-}" ]] && continue
                seen["$pkg"]=1
                detected+=("$pkg")
            done < <(_python_modules "$path")
        fi
    done

    for cmd in "${!suggestions[@]}"; do
        pkg="$(_resolved_package "$cmd")"
        [[ -z "$pkg" || -n "${optional[$(pkg_dep_base "$pkg")]:-}" ]] && continue
        warn "[detect_runtime_deps] optdepends suggestion: $pkg $cmd" >&2
    done

    if pyproject_is_pep517 "$PROJECT_ROOT/pyproject.toml"; then
        pkg="$(map_tool_to_package python)"
        if [[ -n "$pkg" && -z "${seen[$pkg]:-}" ]]; then
            seen["$pkg"]=1
            detected+=("$pkg")
        fi
        local req norm
        while IFS= read -r req; do
            [[ -n "$req" ]] || continue
            norm="$(_pyproject_pep508_name "$req")"
            [[ -n "$norm" ]] || continue
            pkg="$(_resolved_package "python-$norm")"
            if [[ -z "$pkg" ]]; then
                # Never guess a package name; name the requirement so the maintainer can add it.
                unmapped_py["$norm"]=1
                continue
            fi
            [[ -n "${seen[$pkg]:-}" ]] && continue
            seen["$pkg"]=1
            detected+=("$pkg")
        done < <(_toml_extract "$PROJECT_ROOT/pyproject.toml" "project" "dependencies" "list")
    elif _node_is_buildsys "${PROJECT_ROOT:-}"; then
        pkg="$(map_tool_to_package "nodejs")"
        if [[ -n "$pkg" && -z "${seen[$pkg]:-}" ]]; then
            seen["$pkg"]=1
            detected+=("$pkg")
        fi
    fi

    if declare -p PKG_DEPENDS >/dev/null 2>&1; then
        for cfg in "${PKG_DEPENDS[@]}"; do
            [[ -z "$cfg" ]] && continue
            if [[ "$cfg" == \!* ]]; then
                base="$(pkg_dep_base "${cfg#!}")"
                [[ -n "$base" ]] && dropped["$base"]=1
                continue
            fi
            base="$(pkg_dep_base "$cfg")"
            [[ -n "$base" ]] && configured["$base"]=1
            merged+=("$cfg")
        done
    fi
    if (( ${#detected[@]} )); then
        while IFS= read -r pkg; do
            [[ -z "$pkg" ]] && continue
            base="$(pkg_dep_base "$pkg")"
            [[ -z "$base" || -n "${optional[$base]:-}" || -n "${dropped[$base]:-}" ]] && continue
            merged+=("$pkg")
        done < <(printf '%s\n' "${detected[@]}" | sort -u)
    fi
    if (( ${#unmapped[@]} )); then
        warn "[detect_runtime_deps] no package mapping for: $(printf '%s\n' "${!unmapped[@]}" | sort | tr '\n' ' ')(add them to package.depends if needed)" >&2
    fi
    # A declared requirement the config already covers as python-<name> is not reported.
    # Only a generation scan (--units, as gen_pkgbuild0 and config detect ask) reports:
    # config_import calls with an empty PKG_DEPENDS while the hand PKGBUILD's depends
    # are not in it, so every requirement it already lists would be named.
    [[ "${1:-}" == --units ]] || unmapped_py=()
    for mod in "${!unmapped_py[@]}"; do
        base="python-$mod"
        [[ -n "${configured[$base]:-}" || -n "${optional[$base]:-}" || -n "${dropped[$base]:-}" ]] && unset 'unmapped_py[$mod]'
    done
    if (( ${#unmapped_py[@]} )); then
        warn "[detect_runtime_deps] no package mapping for pyproject dependencies: $(printf '%s\n' "${!unmapped_py[@]}" | sort | tr '\n' ' ')(add the Arch package for each to package.depends)" >&2
    fi
    _merge_dep_constraints merged
    if (( ${#merged[@]} )); then
        printf '%s\n' "${merged[@]}" | tr '\n' ' '
    fi
    if [[ "${1:-}" == --units ]]; then
        printf '\n'
        _runtime_systemd_units
    fi
}

detect_runtime_deps() {
    local result status=0
    if [[ -n "${PKG_INSTALL_VARS[*]-}" ]]; then
        (
            # Keep a standalone caller's package settings when config.sh initializes its defaults.
            local -a install_vars=("${PKG_INSTALL_VARS[@]}")
            if ! declare -F _check_install_var_keys >/dev/null; then
                # shellcheck source=/dev/null
                source "$_detect_deps_lib_dir/config.sh" || exit 1
            fi
            _check_install_var_keys "${install_vars[@]}"
        ) || return 1
    fi
    # The install tree lives in this subshell so its EXIT trap cannot replace the caller's.
    result="$(_detect_runtime_deps_impl "$@")" || status=$?
    printf '%s' "$result"
    return "$status"
}
