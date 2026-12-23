#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen git mode-specific logic

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

init_error_trap

if ! declare -F aurgen_source_dir >/dev/null; then
    _git_archive_dir="${LIB_INSTALL_DIR:-}"
    if [[ -z "$_git_archive_dir" || ! -f "$_git_archive_dir/aur-archive.sh" ]]; then
        _git_archive_dir="$(dirname -- "$(dirname -- "${BASH_SOURCE[0]}")")"
    fi
    # shellcheck source=../aur-archive.sh
    # shellcheck disable=SC1091
    . "$_git_archive_dir/aur-archive.sh" || return 1
    unset _git_archive_dir
fi

# Shared PKGBUILD quoting, comment-stripping and shell scanner awk helpers (requires -v sq="'").
_GIT_AWK_PKGBUILD_HELPERS="${_AWK_PKGBUILD_UNQUOTED}"'
    function strip_comment(s,    i, n, c, out, prev) {
        out = ""; prev = ""; n = length(s)
        for (i = 1; i <= n; i++) {
            c = substr(s, i, 1)
            if (c == sq) {
                out = out c
                for (i++; i <= n; i++) {
                    c = substr(s, i, 1); out = out c
                    if (c == sq) break
                }
                prev = "_"; continue
            }
            if (c == "\"") {
                out = out c
                for (i++; i <= n; i++) {
                    c = substr(s, i, 1); out = out c
                    if (c == "\\") { i++; if (i <= n) out = out substr(s, i, 1); continue }
                    if (c == "\"") break
                }
                prev = "_"; continue
            }
            if (c == "\\") {
                out = out c; i++
                if (i <= n) out = out substr(s, i, 1)
                prev = "_"; continue
            }
            if (c == "#" && (prev == "" || prev ~ /[[:space:]()]/)) break
            out = out c; prev = c
        }
        return out
    }
    function unquote(s,    n, a, b) {
        n = length(s)
        if (n >= 2) {
            a = substr(s, 1, 1); b = substr(s, n, 1)
            if ((a == sq && b == sq) || (a == "\"" && b == "\"")) return substr(s, 2, n - 2)
        }
        return s
    }
'"$_AURGEN_AWK_SHELL_SCANNER"

# Return 0 when a top-level depends=(...) array in $1 already lists git or git[<>=]...
_git_depends_has_git() {
    local src_pkgbuild="$1"
    LC_ALL=C awk -v sq="'" "${_GIT_AWK_PKGBUILD_HELPERS}"'
        function scan_body(s,    n, k, tok, v) {
            n = split(s, tok, /[[:space:]]+/)
            for (k = 1; k <= n; k++) {
                if (tok[k] == "") continue
                v = unquote(tok[k])
                if (v == "git" || v ~ /^git[<>=]/) found = 1
            }
        }
        { in_scope = scope_line($0); top_line = L_top }
        in_dep {
            line = strip_comment($0)
            closed = (unquoted($0) ~ /\)[[:space:]]*$/)
            if (closed) sub(/\)[[:space:]]*$/, "", line)
            scan_body(line)
            if (closed) in_dep = 0
            next
        }
        # Function bodies, heredocs and multi-line strings are not top-level metadata.
        in_scope || !top_line { next }
        /^[[:space:]]*depends[[:space:]]*=[[:space:]]*\(/ {
            line = strip_comment($0)
            sub(/^[[:space:]]*depends[[:space:]]*=[[:space:]]*\(/, "", line)
            closed = (unquoted($0) ~ /\)[[:space:]]*$/)
            if (closed) sub(/\)[[:space:]]*$/, "", line)
            else in_dep = 1
            scan_body(line)
            next
        }
        END { exit(found ? 0 : 1) }
    ' "$src_pkgbuild"
}

# Rewrite PKGBUILD.0 into a VCS (-git) PKGBUILD at $2.
# makepkg clones a git source into $srcdir/<repo>, not the archive tree.
# $pkgname keeps naming the release package, so that both packages install the same paths; only the
# license directory is per package.
_git_write_pkgbuild() {
    local src_pkgbuild="$1" dest="$2" pkgname_short="$3" repo_name="$4" default_branch="$5"
    local depends_has_git="$6" local_entries="" local_skips="" local_name base=1
    # package.local_sources follow the git source; their b2sums stay SKIP until pinned.
    for local_name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        local_entries+=" '$local_name'"
        local_skips+=' "SKIP"'
    done
    # A release package named <name>-git already uses the name this recipe gets.
    [[ "$(_git_pkgbuild_value "$src_pkgbuild" pkgname)" != *-git ]] || base=0
    LC_ALL=C awk -v gh_user="$GH_USER" -v pkgname_short="$pkgname_short" -v repo_name="$repo_name" \
        -v branch="$default_branch" -v depends_has_git="$depends_has_git" -v sq="'" \
        -v local_entries="$local_entries" -v local_skips="$local_skips" \
        -v base="$base" \
        "${_GIT_AWK_PKGBUILD_HELPERS}"'
        # Index after the path component at i. It ends at a character of <stop> outside an expansion.
        function comp_end(line, i, stop,    n, c, d) {
            n = length(line); d = 0
            for (; i <= n; i++) {
                c = substr(line, i, 1)
                if (c == "\\") { i++; continue }
                if (d == 0 && c ~ stop) break
                if (c == "{" && substr(line, i - 1, 1) == "$") d++
                else if (c == "}" && d > 0) d--
            }
            return i
        }
        # Split a cd into "$srcdir/..." or "${srcdir}/..." at the start of line into CD_PRE (through
        # the slash after srcdir), CD_COMP (its first component) and CD_REST.
        function cd_parts(line,    i) {
            if (match(line, /^[[:space:]]*cd "\$srcdir\//)) CD_BRACED = 0
            else if (match(line, /^[[:space:]]*cd "\$\{srcdir\}\//)) CD_BRACED = 1
            else return 0
            CD_PRE = substr(line, 1, RLENGTH)
            i = comp_end(line, RLENGTH + 1, "[/\"]")
            CD_COMP = substr(line, RLENGTH + 1, i - RLENGTH - 1)
            CD_REST = substr(line, i)
            return 1
        }
        # A primary archive root: the package or repo name, optionally followed by its version.
        function primary_root(comp,    t) {
            t = comp
            gsub(/\$\{_?pkgver[^}]*\}/, "$pkgver", t)
            gsub(/\$_pkgver/, "$pkgver", t)
            gsub(/\$\{(_?pkgname|pkgbase)\}/, "$pkgname", t)
            gsub(/\$(_pkgname|pkgbase)/, "$pkgname", t)
            if (match(t, /[-_]v?\$pkgver$/)) t = substr(t, 1, RSTART - 1)
            return (t == "$pkgname" || t == pkgname_short || t == repo_name)
        }
        # A cd into the source root. In a phase its first component names the version or the
        # package, as write_source_cd writes it; cd "$srcdir/vendor" is not one. A helper only
        # enters the primary package root, never a staging tree such as stage-$pkgver.
        function is_root_cd(line, phase) {
            if (!cd_parts(line)) return 0
            if (!phase) return primary_root(CD_COMP)
            return (CD_COMP ~ /pkgver/ || CD_COMP == "$pkgname" || CD_COMP == "${pkgname}")
        }
        # Split a cd into the relative release directory, such as cd "$pkgname-$pkgver", into the
        # CD_PRE and CD_REST of the matching cd "$srcdir/<repo>". Quotes are optional, and a path
        # below the directory stays in CD_REST.
        function rel_cd_parts(line) {
            if (!match(line, /^[[:space:]]*cd[[:space:]]+/)) return 0
            sc_comp(line, RLENGTH + 1)
            if (W_COMP !~ /pkgver/ || !primary_root(W_COMP)) return 0
            match(line, /^[[:space:]]*/)
            CD_PRE = substr(line, 1, RLENGTH) "cd \"$srcdir/"
            CD_REST = (W_INQ ? "" : "\"") substr(line, W_END)
            return 1
        }
        # Point every other phase word that names the relative release directory, such as
        # cmake -S "$pkgname-$pkgver", at the clone. The scanner picks the words (L_word). A cd that
        # starts the line is left to flush_func, and an unbraced $pkgname_ is another variable.
        function clone_words(line,    i, pre, n) {
            for (i = L_words; i >= 1; i--) {
                pre = substr(line, 1, L_word[i] - 1)
                if (pre ~ /^[[:space:]]*cd[[:space:]]+$/) continue
                sc_comp(line, L_word[i])
                if (W_COMP !~ /pkgver/ || W_COMP ~ /^\$(_?pkgname|pkgbase)_/ || !primary_root(W_COMP)) continue
                n = length(line)
                line = pre "\"$srcdir/" repo_name (W_INQ ? "" : "\"") substr(line, W_END)
                if (L_word[i] < L_close) L_close += length(line) - n
            }
            return line
        }
        # Point every path through the release directory, such as "$srcdir/$pkgname-$pkgver/LICENSE",
        # at the clone. A cd "$srcdir/..." that starts the line is left to flush_func.
        function clone_paths(line,    i, end, comp) {
            i = 1
            while (match(substr(line, i), /\$(srcdir|\{srcdir\})"?\/"?/)) {
                comp = substr(line, 1, i + RSTART - 2)
                i += RSTART + RLENGTH - 1
                if (comp ~ /^[[:space:]]*cd "$/) continue
                end = comp_end(line, i, "[/\"[:space:];&|()<>]")
                comp = substr(line, i, end - i)
                if (comp !~ /pkgver/ || !primary_root(comp)) continue
                line = substr(line, 1, i - 1) repo_name substr(line, end)
                if (i < L_close) L_close += length(repo_name) - length(comp)
            }
            return line
        }
        # A top-level line with $pkgname replaced by the name of the release package. In single quotes
        # and comments it is plain text, and before a word character it is another variable. An
        # expansion with an operator reads the name from a variable. <top> is the quote that is open
        # where the line starts.
        function base_name(s, top,    out, i, n, c, word) {
            if (top != sq && top != "\"") top = ""
            n = length(s)
            for (i = 1; i <= n; i++) {
                c = substr(s, i, 1)
                if (c == "\\" && top != sq) {
                    out = out c substr(s, ++i, 1)
                    continue
                }
                if (c == top) top = ""
                else if (top == "" && (c == sq || c == "\"")) top = c
                else if (top == "" && c == "#" && (i == 1 || substr(s, i - 1, 1) ~ /[[:space:]]/)) return out substr(s, i)
                else if (top != sq && match(substr(s, i), /^\$(pkgname|\{pkgname\})/)) {
                    word = substr(s, i, RLENGTH)
                    i += RLENGTH - 1
                    c = ((word ~ /\}$/ || substr(s, i + 1, 1) !~ /[A-Za-z0-9_]/) ? "${pkgname%-git}" : word)
                } else if (top != sq && substr(s, i) ~ "^" operator_form) {
                    c = (substr(s, i + 2, 1) == "#" ? "${#" : "${")
                    i += length(c) + 6
                    c = c "_release_name"
                }
                out = out c
            }
            return out
        }
        # True when a function line uses $pkgname as the name of the project, or spells the license
        # directory in a way of its own. "licenses/$pkgname" and a source directory that will be the
        # clone do not count.
        function names_project(s) {
            if (s ~ /^[[:space:]]*#/) return 0
            gsub(/\$\{pkgname%-git\}/, "", s)
            gsub(license_dir, "", s)
            gsub(/(^|[[:space:]]|\$(srcdir|\{srcdir\})\/)"?\$(pkgname|\{pkgname\})[-_]v?\$(pkgver|\{pkgver\})/, "", s)
            sub(/^[[:space:]]*cd "\$(srcdir|\{srcdir\})\/\$(pkgname|\{pkgname\})/, "", s)
            return (s ~ /licenses\/"?[$A-Za-z0-9_]|\$\{?[!#]?pkgname([^A-Za-z0-9_]|$)/)
        }
        # Archive and release PKGBUILDs cd elsewhere, or not at all. The clone is $srcdir/<repo>.
        # In a phase without a root-named cd, the leading cd "$srcdir/<dir>" of a hand-written
        # template (its first command) is the source cd; a later one is left alone. A braced
        # root cd only stands for the entry cd when it runs unconditionally at body level. The
        # same holds for a relative release cd, which is a root cd only as the first cd of a
        # phase: a bare cd "$srcdir" may precede it, but any other cd changes what it names. A cd
        # in a subshell or another nested block does so only until that block ends.
        # Helpers only get their root cds rewritten. <closer> is the text from the closing brace on.
        function flush_func(closer,    i, has_cd, insert_at, line, rw, moved) {
            has_cd = 0; moved = 0
            for (i = 1; i <= nbuf; i++) {
                if (bcode[i] && is_root_cd(buf[i], fphase)) {
                    rw[i] = 1
                    if (!CD_BRACED || (bdepth[i] == 1 && !bcond[i])) has_cd = 1
                }
            }
            for (i = 1; fphase && i <= nbuf; i++) {
                # moved is the depth of an earlier cd that still applies at that depth and below it.
                if (bdepth[i] < moved) moved = 0
                if (moved || !bcode[i] || buf[i] !~ /^[[:space:]]*cd([[:space:];&|]|$)/) continue
                if (buf[i] ~ /^[[:space:]]*cd[[:space:]]+"?\$(srcdir|\{srcdir\})"?\/?"?[[:space:]]*([;&|#]|$)/) continue
                if (rel_cd_parts(buf[i])) {
                    rw[i] = 1
                    if (bdepth[i] == 1 && !bcond[i]) has_cd = 1
                }
                moved = bdepth[i]
            }
            if (fphase && !has_cd) {
                for (i = (fopen ? fopen + 1 : 2); i <= nbuf; i++) {
                    if (buf[i] ~ /^[[:space:]]*(#.*)?$/) continue
                    if (bcode[i] && buf[i] ~ /^[[:space:]]*cd "\$srcdir\// && cd_parts(buf[i])) {
                        has_cd = 1
                        rw[i] = 1
                    }
                    break
                }
            }
            insert_at = (fphase ? (fopen ? fopen : 1) : 0)
            for (i = 1; i <= nbuf; i++) {
                line = buf[i]
                if (rw[i] && (cd_parts(line) || rel_cd_parts(line))) line = CD_PRE repo_name CD_REST
                # However the lines of package() spell the license directory, it is renamed at the end.
                if (named && licensed && fpackage && i == nbuf) {
                    line = substr(line, 1, length(line) - length(closer))
                    if (line ~ /[^[:space:]]/) print line
                    print "    # The license directory has the name of this package."
                    print "    [[ ! -d \"$pkgdir/usr/share/licenses/$pkgname\" ]] || mv -T \"$pkgdir/usr/share/licenses/$pkgname\"{,-git}"
                    line = closer
                }
                print line
                if (i == insert_at) {
                    if (named) print "    local pkgname=\"${pkgname%-git}\""
                    if (!has_cd) print "    cd \"$srcdir/" repo_name "\""
                }
            }
            nbuf = 0
            fopen = 0
            delete buf
            delete bcode
            delete bdepth
            delete bcond
        }
        # Buffer one function line with its scanner state.
        function buffer_line(line, code, depth, cond) {
            buf[++nbuf] = line
            bcode[nbuf] = code
            bdepth[nbuf] = depth
            bcond[nbuf] = cond
        }
        function arr_has_pkg(name,    i, body, n, k, tok, val) {
            for (i = 1; i <= nabuf; i++) {
                body = strip_comment(abuf[i])
                if (i == 1) {
                    sub(/^[[:space:]]*[^=]+=[[:space:]]*\(/, "", body)
                }
                if (i == nabuf) {
                    sub(/\)[[:space:]]*$/, "", body)
                }
                n = split(body, tok, /[[:space:]]+/)
                for (k = 1; k <= n; k++) {
                    if (tok[k] == "") continue
                    val = unquote(tok[k])
                    if (val == name || (name == "git" && val ~ /^git[<>=]/)) {
                        return 1
                    }
                }
            }
            return 0
        }
        function flush_arr(    i, indent, base) {
            if (!arr_has_pkg(arr_target)) {
                if (nabuf == 1) {
                    base = strip_comment(abuf[1])
                    if (unquoted(abuf[1]) ~ /=[[:space:]]*\([[:space:]]*\)[[:space:]]*$/) {
                        sub(/\([[:space:]]*\)[[:space:]]*$/, "(" arr_fmt ")", base)
                    } else {
                        sub(/\)[[:space:]]*$/, " " arr_fmt ")", base)
                    }
                    abuf[1] = base
                } else if (unquoted(abuf[nabuf]) ~ /^[[:space:]]*\)[[:space:]]*$/) {
                    indent = "  "
                    if (nabuf >= 2 && match(abuf[nabuf - 1], /^[[:space:]]+/)) {
                        indent = substr(abuf[nabuf - 1], RSTART, RLENGTH)
                    }
                    abuf[nabuf + 1] = abuf[nabuf]
                    abuf[nabuf] = indent arr_fmt
                    nabuf++
                } else {
                    base = strip_comment(abuf[nabuf])
                    sub(/\)[[:space:]]*$/, " " arr_fmt ")", base)
                    abuf[nabuf] = base
                }
            }
            for (i = 1; i <= nabuf; i++) {
                print abuf[i]
            }
            nabuf = 0
            in_arr = 0
            delete abuf
        }
        function start_arr(target, fmt) {
            in_arr = 1
            arr_target = target
            arr_fmt = fmt
            nabuf = 0
            delete abuf
            abuf[++nabuf] = $0
            if (unquoted($0) ~ /\)[[:space:]]*$/) {
                flush_arr()
            }
        }
        BEGIN {
            sums = "b2sums=(\"SKIP\"" local_skips ")"
            license_dir = "usr/share/licenses(/\"?|[$][{]pkgname:[+]/)[$](pkgname|[{]pkgname[}])"
            operator_form = "[$][{](pkgname[^A-Za-z0-9_}]|#pkgname[}])"
        }
        # Recognize function scope on both passes.
        FNR == 1 { scope_reset() }
        # Index top-level arrays first. A checksum can precede its matching source.
        NR == FNR {
            if (/licenses/) licensed = 1
            if (scope_line($0)) {
                if (base && names_project($0)) named = 1
                next
            }
            # A license directory that is named here stands for the release package.
            if (base && /^[^#]*licenses/) named = 1
            if (base && $0 ~ operator_form) derived = 1
            if (!L_top) next
            u = unquoted($0)
            if (u ~ /^[[:space:]]*(provides|conflicts|makedepends|source_[a-zA-Z0-9_]+\+?)[[:space:]]*=[[:space:]]*\(/) {
                match(u, /[a-zA-Z0-9_]+/)
                top_arrays[substr(u, RSTART, RLENGTH)] = 1
            }
            next
        }
        { open_quote = sc_top(); scope_line($0) }
        L_hdr { fphase = phase_name(L_name); fpackage = (L_name == "package") }
        L_fn && fphase { $0 = clone_words($0) }
        L_fn && L_code && !/^[[:space:]]*#/ { $0 = clone_paths($0) }
        # Buffer each function until its real closer. Phases enter the clone, and commands after
        # their opening brace become a line of their own, like the rest of the body. Helpers keep
        # their layout and only have their root cds translated.
        L_fn {
            line = substr($0, L_open + 1)
            if (L_open && fphase && line ~ /^[[:space:]]*[^[:space:]#]/) {
                buffer_line(substr($0, 1, L_open), 0, 0, 1)
                fopen = nbuf
                sub(/^[[:space:]]+/, "", line)
                buffer_line("    " line, 1, 1, 0)
            } else {
                buffer_line($0, L_code && !L_hdr, L_depth, L_cond)
                if (L_open) fopen = nbuf
            }
            if (L_close) flush_func(substr($0, L_close))
            next
        }
        # Outside the functions the name stands for the release package too, as in url and install.
        base && !/^pkg(name|base)=/ { $0 = base_name($0, open_quote) }
        # Skip all lines of a multi-line source=(...) array until its closing ")"
        in_source && unquoted($0) ~ /\)[[:space:]]*$/ { in_source=0; next }
        in_source { next }
        # Treat each checksum array and its continuation lines alike.
        in_sums {
            if (keep_sums) print
            if (unquoted($0) ~ /\)[[:space:]]*$/) in_sums = 0
            next
        }
        # Buffer continuation lines of provides/conflicts/makedepends arrays
        in_arr {
            abuf[++nabuf] = $0
            if (unquoted($0) ~ /\)[[:space:]]*$/) {
                flush_arr()
            }
            next
        }
        /^pkgname=/ {
            print "pkgname=" pkgname_short "-git"
            if (derived) print "_release_name=" pkgname_short
            if (!("provides" in top_arrays)) {
                print "provides=(" pkgname_short ")"
            }
            if (!("conflicts" in top_arrays)) {
                print "conflicts=(" pkgname_short ")"
            }
            if (!("makedepends" in top_arrays) && depends_has_git == 0) {
                print "makedepends=(git)"
            }
            next
        }
        # A one-line source=(...) already closed the array; skipping until ")" drops every function.
        /^source=\(/ {
            branch_spec = (branch != "" && branch != "HEAD") ? "#branch=" branch : ""
            print "source=(\"git+https://github.com/" gh_user "/" repo_name ".git" branch_spec "\"" local_entries ")";
            print sums;
            in_source=1;
            if (unquoted($0) ~ /\)[[:space:]]*$/) {
                in_source = 0
            }
            next
        }
        # Only retained architecture sources keep their original checksum arrays.
        /^[[:space:]]*[a-zA-Z0-9_]*sums(_[a-zA-Z0-9_]+\+?)?=/ {
            name = $0
            sub(/\+?=.*/, "", name)
            keep_sums = match(name, /sums_/) && (("source_" substr(name, RSTART + RLENGTH)) in top_arrays)
            if (keep_sums) print
            u = unquoted($0)
            if (u ~ /=[[:space:]]*\(/ && u !~ /\)[[:space:]]*$/) {
                in_sums = 1
            }
            next
        }
        /^[[:space:]]*provides[[:space:]]*=[[:space:]]*\(/ { start_arr(pkgname_short, sq pkgname_short sq); next }
        /^[[:space:]]*conflicts[[:space:]]*=[[:space:]]*\(/ { start_arr(pkgname_short, sq pkgname_short sq); next }
        /^[[:space:]]*makedepends[[:space:]]*=[[:space:]]*\(/ {
            if (depends_has_git == 0) {
                start_arr("git", "git")
                next
            }
        }
        { print }
        END {
            if (in_arr) flush_arr()
            if (nbuf) flush_func("")
        }
    ' "$src_pkgbuild" "$src_pkgbuild" >| "$dest"
}

# Insert pkgver() after source= when absent. No aurgen variables: makepkg does not set them.
_git_insert_pkgver() {
    local pkgbuild_git="$1" repo_name="$2"
    local pkgver_inserted=0 line
    grep -q '^pkgver()' "$pkgbuild_git" && return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        printf '%s\n' "$line"
        if [[ "$pkgver_inserted" -eq 0 && "$line" == source=* ]]; then
            printf '\n'
            printf 'pkgver() {\n'
            # shellcheck disable=SC2016 # $srcdir is for makepkg, not this shell
            printf '    cd "$srcdir/%s"\n' "$repo_name"
            cat <<'EOF'
    if ver=$(git describe --long --tags --match 'v[0-9]*' --match '[0-9]*' --exclude '*-*' 2>/dev/null); then
        printf '%s\n' "$ver" | sed 's/^v//;s/\([^-]*-g\)/r\1/;s/-/./g'
    else
        printf 'r%s.%s\n' "$(git rev-list --count HEAD)" "$(git rev-parse --short HEAD)"
    fi
}
EOF
            pkgver_inserted=1
        fi
    done < "$pkgbuild_git" >| "$pkgbuild_git.tmp"
    mv "$pkgbuild_git.tmp" "$pkgbuild_git"
}

_git_safe_url_parts() {
    local LC_ALL=C
    [[ "$1" =~ ^[A-Za-z0-9._/+-]*$ && "$2" =~ ^[A-Za-z0-9._-]+$ && "$3" =~ ^[a-z0-9@._+-]+$ && "$4" =~ ^[A-Za-z0-9@._+-]+$ ]]
}

_git_generate_srcinfo() {
    # Let CLI recovery restore the previous files if initial metadata generation fails.
    _AURGEN_ARTIFACTS_COMMITTED=0
    generate_srcinfo || return $?
    # shellcheck disable=SC2034 # Read by bin/aurgen failure recovery handler
    _AURGEN_ARTIFACTS_COMMITTED=1
}

_git_refresh_srcinfo() {
    local _git_status=0
    generate_srcinfo || _git_status=$?
    if (( _git_status != 0 )); then
        # Only let CLI recovery replace the restored pair when it has both prior files.
        if (( ${_AURGEN_CLEANUP_STARTED:-0} && ${_AURGEN_HAD_PKGBUILD:-0} && ${_AURGEN_HAD_SRCINFO:-0} )) &&
            [[ -n "${_AURGEN_RECOVERY_DIR:-}" && -f "$_AURGEN_RECOVERY_DIR/PKGBUILD" && -f "$_AURGEN_RECOVERY_DIR/.SRCINFO" ]]; then
            # shellcheck disable=SC2034 # Read by bin/aurgen failure recovery handler
            _AURGEN_ARTIFACTS_COMMITTED=0
        fi
        return "$_git_status"
    fi
    # shellcheck disable=SC2034 # Read by bin/aurgen failure recovery handler
    _AURGEN_ARTIFACTS_COMMITTED=1
}

_git_restore_pkgbuild() {
    local _git_backup="$1" _git_dest="$2"
    if ! mv -fT -- "$_git_backup" "$_git_dest"; then
        rm -f -- "$_git_backup"
        err "[git] Failed to restore $_git_dest after build or metadata failure."
        return 1
    fi
}

# The value of the first top-level <key>= line of a PKGBUILD, unquoted; empty when absent.
# Usage: _git_pkgbuild_value <pkgbuild> <key>
_git_pkgbuild_value() {
    local line
    line=$(awk -v key="$2" '$0 ~ "^[[:space:]]*" key "[[:space:]]*=" { sub(/^[^=]*=/, ""); print; exit }' "$1") || return 1
    [[ -n "$line" ]] || return 0
    _pkgbuild_trim_ws "$(_pkgbuild_unquote_pair "$(_pkgbuild_strip_comment "$line")")"
}

# Take pkgrel from the AUR clone <pkgbuild> deploys to, as aur mode does: at the published pkgver
# an unchanged recipe keeps the published pkgrel and a changed one, or any recipe under
# AURGEN_BUMP_PKGREL=1, gets the next; another pkgver starts at 1. A template pkgrel above that at
# the published pkgver is a hand-raised rebuild and stays. Without a clone that publishes a
# version, the template's pkgrel stays. Only the clone is read, never the AUR RPC, and the offline
# dry runs of test and golden skip it, so their output does not depend on the clones of the host
# they run on.
# Usage: _git_reconcile_pkgrel <pkgbuild>
_git_reconcile_pkgrel() {
    local recipe="$1" aur_name="" aur_clone old_pkgver="" old_pkgrel="" new_pkgver new_pkgrel template_pkgrel clone_rc=0
    [[ "${dry_run:-0}" == 1 && "${_AURGEN_OFFLINE_DRY_RUN:-0}" == 1 ]] && return 0
    [[ -f "${LIB_INSTALL_DIR:-}/aur-integration.sh" ]] || return 0
    # shellcheck disable=SC1091
    . "$LIB_INSTALL_DIR/aur-integration.sh" || return 1
    load_aur_repo_dir_config || return 1
    # The deploy publishes to the recipe's pkgbase, which a hand-written PKGBUILD.0 can set.
    aur_recipe_package_base "$recipe" aur_name || return 1
    aur_clone="$AUR_REPO_DIR/$aur_name"
    aur_clone_published_version "$aur_clone" old_pkgver old_pkgrel || clone_rc=$?
    # 2 is a refused version; a clone without a .SRCINFO is only unpublished.
    (( clone_rc != 2 )) || return 1
    if (( clone_rc != 0 )) || [[ -z "$old_pkgver" || -z "$old_pkgrel" ]]; then
        log "[git] pkgrel source: PKGBUILD.0 (no published version in AUR clone $aur_clone)"
        return 0
    fi
    new_pkgver=$(_git_pkgbuild_value "$recipe" pkgver) || return 1
    template_pkgrel=$(_git_pkgbuild_value "$recipe" pkgrel) || return 1
    new_pkgrel=$(aur_next_pkgrel "$old_pkgver" "$old_pkgrel" "$new_pkgver") || return 1
    if [[ "$old_pkgver" != "$new_pkgver" ]]; then
        log "[git] pkgrel source: AUR clone $aur_clone/.SRCINFO; pkgver changed ($old_pkgver -> $new_pkgver), setting pkgrel to 1"
    elif [[ "${AURGEN_BUMP_PKGREL:-0}" == 1 ]]; then
        log "[git] pkgrel source: AUR clone $aur_clone/.SRCINFO; AURGEN_BUMP_PKGREL=1: bumping pkgrel to $new_pkgrel although the PKGBUILD may be unchanged"
    elif aur_pkgbuild_unchanged "$recipe" "$aur_clone/PKGBUILD" "$old_pkgrel"; then
        new_pkgrel="$old_pkgrel"
        log "[git] pkgrel source: AUR clone $aur_clone/.SRCINFO; PKGBUILD unchanged since the published release, keeping pkgrel=$new_pkgrel"
    else
        log "[git] pkgrel source: AUR clone $aur_clone/.SRCINFO; pkgver unchanged ($new_pkgver), bumping pkgrel to $new_pkgrel"
    fi
    if [[ "$old_pkgver" == "$new_pkgver" ]] && _aur_pkgrel_lower "$new_pkgrel" "$template_pkgrel"; then
        log "[git] PKGBUILD.0 sets pkgrel=$template_pkgrel, above the $new_pkgrel the AUR clone gives; keeping pkgrel=$template_pkgrel"
        new_pkgrel="$template_pkgrel"
    fi
    aur_set_pkgrel "$recipe" "$new_pkgrel"
}

# [epoch:]pkgver-pkgrel as written in a PKGBUILD; prints nothing without pkgver or pkgrel.
# Usage: _git_written_version <pkgbuild>
_git_written_version() {
    local file="$1" key value epoch="" pkgver="" pkgrel=""
    for key in epoch pkgver pkgrel; do
        value=$(_git_pkgbuild_value "$file" "$key") || return 1
        printf -v "$key" '%s' "$value"
    done
    [[ -n "$pkgver" && -n "$pkgrel" ]] || return 0
    printf '%s' "${epoch:+${epoch}:}${pkgver}-${pkgrel}"
}

# The --json result document of a successful git run.
# Usage: _git_print_json <package> <version> <branch> <dry_run>
_git_print_json() {
    local dry_json="false"
    (( $4 )) && dry_json="true"
    printf '{"package":"%s","version":%s,"branch":%s,"dry_run":%s}\n' \
        "$(_aurgen_json_escape "$1")" "$(_aurgen_json_nullable_string "$2")" \
        "$(_aurgen_json_nullable_string "$3")" "$dry_json"
}

mode_git() {
    # Under --json, logs and build output go to stderr; the document goes to json_fd.
    local json_fd=""
    if (( ${AURGEN_JSON:-0} )); then
        exec {json_fd}>&1 1>&2
    fi
    log "[git] Prepare PKGBUILD for VCS (git) package. No tarball is created."
    # aurgen_init loads the generator for every git run; direct callers may bring only a template.
    if declare -F pkgbuild0_refuse_placeholder >/dev/null; then
        pkgbuild0_refuse_placeholder git || exit 1
    fi
    # origin/HEAD is the clone default; a local checkout may be on another branch.
    local default_branch pkgname_short repo_name
    local depends_has_git=0
    local out="${OUT_DIR:-$AUR_DIR}"
    pkgname_short="${PKGNAME%-git}"
    # Clone directory follows the remote repo, which may differ from pkgname.
    repo_name="${REPO_NAME:-$pkgname_short}"
    if [[ -n "${PKG_GIT_BRANCH:-}" ]]; then
        # package.git_branch overrides origin/HEAD; the remote is never contacted here.
        default_branch="$PKG_GIT_BRANCH"
        if ! git -C "$PROJECT_ROOT" show-ref --verify --quiet "refs/remotes/origin/$default_branch"; then
            warn "[git] package.git_branch '$default_branch' is not a known origin branch locally (refs/remotes/origin/$default_branch); writing it anyway."
        fi
    elif default_branch=$(git -C "$PROJECT_ROOT" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null); then
        default_branch="${default_branch#refs/remotes/origin/}"
    else
        default_branch=$(git -C "$PROJECT_ROOT" rev-parse --abbrev-ref HEAD)
        if [[ "$default_branch" == "HEAD" ]]; then
            warn "[git] Detached checkout (HEAD); leaving #branch= out of source to use remote default branch."
            default_branch=""
        fi
    fi
    # These land inside source=("...") in a file makepkg sources; git allows $() in ref names.
    if ! _git_safe_url_parts "$default_branch" "$GH_USER" "$pkgname_short" "$repo_name"; then
        err "[git] Refusing unsafe source URL parts: user '$GH_USER', repo '$repo_name', branch '$default_branch'"
        exit 1
    fi
    if _git_depends_has_git "$PKGBUILD0"; then
        depends_has_git=1
    fi
    local lock_fd="${_AURGEN_LOCK_FD:-}"
    _AURGEN_LOCK_FD=""
    if [[ -z "$lock_fd" ]]; then
        [[ -d "$out" ]] || mkdir -p "$out" || exit 1
        exec {lock_fd}>>"$out/.aurgen.lock"
        if ! aurgen_lock_output "$lock_fd" "$out/.aurgen.lock"; then
            exec {lock_fd}>&-
            err "[git] Another process is already updating PKGBUILD. Aborting."
            exit 1
        fi
    fi
    warn_dropped_sources git "$PKGBUILD0"
    _git_write_pkgbuild "$PKGBUILD0" "$out/PKGBUILD.git" "$pkgname_short" "$repo_name" \
        "$default_branch" "$depends_has_git" || { exec {lock_fd}>&-; exit 1; }
    write_validpgpkeys "$out/PKGBUILD.git" "" || { exec {lock_fd}>&-; exit 1; }
    if (( ! ${dry_run:-0} )); then
        # Hash package.local_sources from aur/ without cloning the git source.
        pin_local_source_sums "$out/PKGBUILD.git" || { exec {lock_fd}>&-; exit 1; }
    fi
    _git_insert_pkgver "$out/PKGBUILD.git" "$repo_name" || { exec {lock_fd}>&-; exit 1; }
    _git_reconcile_pkgrel "$out/PKGBUILD.git" || { exec {lock_fd}>&-; exit 1; }
    PKGBUILD_TEMPLATE="$out/PKGBUILD.git"
    cp -f "$PKGBUILD_TEMPLATE" "$PKGBUILD" || { exec {lock_fd}>&-; exit 1; }
    log "[git] PKGBUILD.git generated and copied to PKGBUILD."
    _git_generate_srcinfo || { exec {lock_fd}>&-; exit 1; }
    if [[ "${build_only:-0}" == 1 && "${dry_run:-0}" == 0 ]]; then
        local pkgbuild_dir saved_pkgbuild="" build_status=0 refresh_status=0
        pkgbuild_dir=$(dirname -- "$PKGBUILD") || { exec {lock_fd}>&-; exit 1; }
        saved_pkgbuild=$(mktemp -- "${pkgbuild_dir%/}/.aurgen-pkgbuild.XXXXXX") || { exec {lock_fd}>&-; exit 1; }
        if ! cp -pT -- "$PKGBUILD" "$saved_pkgbuild"; then
            rm -f -- "$saved_pkgbuild"
            exec {lock_fd}>&-
            exit 1
        fi
        # Defer the deployment hint until .SRCINFO reflects makepkg's final pkgver.
        (
            exec {lock_fd}>&-
            # shellcheck disable=SC2329 # Called by install_pkg on success.
            _install_pkg_next_command() { :; }
            install_pkg "git"
        ) || build_status=$?
        if (( build_status != 0 )); then
            _git_restore_pkgbuild "$saved_pkgbuild" "$PKGBUILD" || true
            exec {lock_fd}>&-
            exit "$build_status"
        fi
        _git_refresh_srcinfo || refresh_status=$?
        if (( refresh_status != 0 )); then
            _git_restore_pkgbuild "$saved_pkgbuild" "$PKGBUILD" || true
            exec {lock_fd}>&-
            exit "$refresh_status"
        fi
        rm -f -- "$saved_pkgbuild"
        exec {lock_fd}>&-
        _install_pkg_next_command git
    else
        exec {lock_fd}>&-
        install_pkg "git" || exit $?
    fi
    if [[ -n "$json_fd" ]]; then
        local written_version="" json_status=0
        written_version=$(_git_written_version "$PKGBUILD") || json_status=1
        if (( json_status == 0 )); then
            _git_print_json "${pkgname_short}-git" "$written_version" "$default_branch" "${dry_run:-0}" >&"$json_fd" || json_status=1
        fi
        exec 1>&"$json_fd" {json_fd}>&-
        return "$json_status"
    fi
}
