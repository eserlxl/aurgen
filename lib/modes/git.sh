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

# Shared PKGBUILD quoting and comment-stripping awk helpers (requires -v sq="'").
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
    # Shell scope scanner: feed every physical line to scope_line(), which returns L_fn and sets
    #   L_fn    1 when the line belongs to a function (header, body or closer)
    #   L_hdr   1 on a function header line (its name in L_name)
    #   L_open  1 when the function body opens on this line, L_close 1 when it closes
    #   L_top   1 when the line starts a top-level command
    #   L_code  1 when the line starts in shell code, not in a heredoc body or a quoted string
    #   L_quote the single or double quote the line starts in, "" in shell code, "h" elsewhere
    #   L_depth nesting depth at line start inside a function (1 is the body level)
    #   L_cond  1 when the line starts inside a compound command or continues a list
    # The context stack holds { group, ( subshell or substitution, r array, a arithmetic,
    # c case, p parameter expansion, and the quote kinds sq, ", A (ANSI-C) and B (backquote).
    function scope_reset() {
        sc_stk = ""; sc_fn = 0; sc_kw = 0; sc_cont = 0; sc_hd_n = 0; sc_hd_i = 0; sc_fnkw = 0
    }
    function sc_top() { return substr(sc_stk, length(sc_stk)) }
    function sc_push(c) { sc_stk = sc_stk c }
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
    function sc_lex(s, i,    n, c, top, w, j, lastop) {
        n = length(s); lastop = 0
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
            if (c == "\\") {
                if (i == n) lastop = 1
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
    # True when the scanner sits inside a quoted string or a parameter expansion.
    function sc_quoted(    t) {
        t = sc_top()
        return (t == sq || t == "\"" || t == "A" || t == "B" || t == "p")
    }
    function scope_line(s,    t, top, start, name_re) {
        if (bq == "") bq = sprintf("%c", 96)
        L_hdr = 0; L_open = 0; L_close = 0; L_name = ""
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
        sc_cmd = (L_code && top != "r" && top != "a")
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
                sc_fn = 1; sc_kw = 0; sc_cmd = 1
            }
        }
        sc_lex(s, start)
        if (sc_hd_n > 0 && !sc_quoted()) sc_hd_i = 1
        return L_fn
    }
'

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

# Return 0 when the template has a copy rule below $pkgname and a line of its own, configured
# (prepare, build, check, post_package) or added by hand, that names $pkgname too. Such a line may
# use the files the rule installs. ${pkgname%-git}, the license directory and a source directory
# below $srcdir never name the directory of a copy rule in the -git package.
# Usage: _git_own_line_names_package <pkgbuild>
_git_own_line_names_package() {
    LC_ALL=C awk -v sq="'" "${_GIT_AWK_PKGBUILD_HELPERS}"'
        function names_package(s) {
            gsub(/\$\{pkgname%-git\}/, "", s)
            gsub(/usr\/share\/licenses(\/\$pkgname|\/\$\{pkgname\}|\$\{pkgname:\+\/\$pkgname\})/, "", s)
            gsub(/\$(srcdir|\{srcdir\})\/\$(pkgname|\{pkgname\})/, "", s)
            return (s ~ /\$\{?[!#]?pkg(name|base)([^A-Za-z0-9_]|$)/)
        }
        { in_scope = scope_line($0) }
        # The status line after a copy_tree call marks one the generator wrote for a copy rule.
        # Only its destination moves (see base_copy_dest): a source or an exclude is no copy rule path.
        held != "" {
            if ($0 != "    copy_status=$?") { if (names_package(held)) own = 1 }
            else if (names_package(held_dest)) rule = 1
            held = ""
        }
        !in_scope || /^[[:space:]]*#/ { next }
        match($0, /^    copy_tree "[^"]*" "/) {
            held = $0
            held_dest = substr($0, RLENGTH + 1)
            sub(/".*/, "", held_dest)
            next
        }
        names_package($0) { own = 1 }
        END { exit((rule && own) ? 0 : 1) }
    ' "$1"
}

# Rewrite PKGBUILD.0 into a VCS (-git) PKGBUILD at $2.
# makepkg clones a git source into $srcdir/<repo>, not the archive tree.
_git_write_pkgbuild() {
    local src_pkgbuild="$1" dest="$2" pkgname_short="$3" repo_name="$4" default_branch="$5"
    local depends_has_git="$6" local_entries="" local_skips="" local_names="" local_name flat=0 base_dest=0 bare_lines
    # package.local_sources follow the git source; their b2sums stay SKIP until pinned.
    for local_name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        local_entries+=" '$local_name'"
        local_skips+=' "SKIP"'
        local_names+=" $local_name"
    done
    # The tarball of a generated (stamped) release template is flat, see aurgen_template_source_dir:
    # a configured "$srcdir/<path>" names a project file, which the clone holds in $srcdir/<repo>.
    if [[ -f "${src_pkgbuild%/*}/.PKGBUILD.0.stamp" && "${PKG_SOURCE:-release}" == release ]]; then
        flat=1
    fi
    # The copy rules of any generated template install where the release package does. A release
    # package that is itself named <name>-git already uses the name this recipe gets.
    if [[ -f "${src_pkgbuild%/*}/.PKGBUILD.0.stamp" && "$(_git_pkgbuild_value "$src_pkgbuild" pkgname)" != *-git ]]; then
        base_dest=1
        # Moving only the copied files would leave such a line with a path that does not exist.
        if _git_own_line_names_package "$src_pkgbuild"; then
            base_dest=0
            warn "[git] A prepare, build, check or post_package line names \$pkgname, so the copy rules keep installing below $pkgname_short-git in the -git package. Write \${pkgname%-git} in those lines to install to the paths of the release package."
        fi
    fi
    # map_srcdir reports each line whose bare $srcdir it moved away from the local sources on fd 3.
    bare_lines=$(LC_ALL=C awk -v gh_user="$GH_USER" -v pkgname_short="$pkgname_short" -v repo_name="$repo_name" \
        -v branch="$default_branch" -v depends_has_git="$depends_has_git" -v sq="'" \
        -v local_entries="$local_entries" -v local_skips="$local_skips" \
        -v local_names="$local_names" -v flat="$flat" -v base_dest="$base_dest" \
        "${_GIT_AWK_PKGBUILD_HELPERS}"'
        # Split a cd into "$srcdir/..." or "${srcdir}/..." at the start of line into CD_PRE (through
        # the slash after srcdir), CD_COMP (its first component, expansions kept whole) and CD_REST.
        function cd_parts(line,    p, i, n, c, d) {
            if (match(line, /^[[:space:]]*cd "\$srcdir\//)) CD_BRACED = 0
            else if (match(line, /^[[:space:]]*cd "\$\{srcdir\}\//)) CD_BRACED = 1
            else return 0
            p = RLENGTH
            CD_PRE = substr(line, 1, p)
            n = length(line); d = 0
            for (i = p + 1; i <= n; i++) {
                c = substr(line, i, 1)
                if (c == "\\") { i++; continue }
                if (d == 0 && (c == "/" || c == "\"")) break
                if (c == "{" && substr(line, i - 1, 1) == "$") d++
                else if (c == "}" && d > 0) d--
            }
            CD_COMP = substr(line, p + 1, i - p - 1)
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
        function rel_cd_parts(line,    i, n, c, d, inq, comp) {
            if (!match(line, /^[[:space:]]*cd[[:space:]]+/)) return 0
            n = length(line); d = 0; inq = 0; comp = ""
            for (i = RLENGTH + 1; i <= n; i++) {
                c = substr(line, i, 1)
                if (c == "\"") { inq = !inq; continue }
                if (d == 0 && (c == "/" || (!inq && c ~ /[[:space:];&|()<>]/))) break
                if (c == "{" && substr(line, i - 1, 1) == "$") d++
                else if (c == "}" && d > 0) d--
                comp = comp c
            }
            if (comp !~ /pkgver/ || !primary_root(comp)) return 0
            match(line, /^[[:space:]]*/)
            CD_PRE = substr(line, 1, RLENGTH) "cd \"$srcdir/"
            CD_REST = (inq ? "" : "\"") substr(line, i)
            return 1
        }
        # True when a path component, its expansions and globs matching anything, can name one of
        # package.local_sources. makepkg puts those in $srcdir itself, beside the clone.
        function is_local_source(comp,    i, n, names) {
            gsub(/\$\{[^}]*\}|\$[A-Za-z_][A-Za-z0-9_]*/, "*", comp)
            gsub(/[^A-Za-z0-9_*-]/, ".", comp)
            gsub(/\*/, ".*", comp)
            n = split(local_names, names, " ")
            for (i = 1; i <= n; i++) if (names[i] ~ ("^" comp "$")) return 1
            return 0
        }
        # Point every "$srcdir/<path>" and bare "$srcdir" of a flat release template into the clone. q
        # is the quote the line starts in (L_quote). Single-quoted text and comments stay, and so do
        # paths already in the clone, above $srcdir, of a local source, or of a file the template keeps
        # in $srcdir, and the generated check that the source root lies inside $srcdir.
        function map_srcdir(line, q,    i, j, n, c, d, out, pre, comp) {
            if (q == "h" || line ~ /^ +IFS= read .* src_root < <\(realpath -ez -- "\$srcdir"\) \|\| return 1$/) return line
            n = length(line); out = ""
            for (i = 1; i <= n; i++) {
                c = substr(line, i, 1)
                if (q == sq) {
                    if (c == sq) q = ""
                } else if (c == "\\") {
                    c = substr(line, i, 2)
                    i++
                } else if (c == "\"") {
                    q = (q == "" ? c : "")
                } else if (c == sq && q == "") {
                    q = sq
                } else if (c == "#" && q == "" && (i == 1 || substr(line, i - 1, 1) ~ /[[:space:];&|()]/)) {
                    return out substr(line, i)
                } else if (c == "$" && substr(line, i) ~ /^\$(srcdir|\{srcdir\})("|\/|"\/|\/")?([[:space:];&|)<>:`]|$)/) {
                    # The path ends here, at most after a slash: the source root itself.
                    if (local_names != "" && !(line in BARE)) {
                        BARE[line] = 1
                        comp = line
                        gsub(/^[[:space:]]+|[[:space:]]+$/, "", comp)
                        print comp > "/dev/fd/3"
                    }
                    match(substr(line, i), /^\$(srcdir|\{srcdir\})/)
                    c = substr(line, i, RLENGTH) "/" repo_name
                    i += RLENGTH - 1
                } else if (c == "$" && match(substr(line, i), /^\$(srcdir|\{srcdir\})"?\//)) {
                    pre = substr(line, i, RLENGTH)
                    if (pre ~ /"/) q = (q == "" ? "\"" : "")
                    i += RLENGTH - 1
                    d = 0
                    for (j = i + 1; j <= n; j++) {
                        c = substr(line, j, 1)
                        if (d == 0 && (c == "/" || c == "\"" || c == ":" || (q == "" && c ~ /[[:space:];&|()<>]/))) break
                        if (c == "{" && substr(line, j - 1, 1) == "$") d++
                        else if (c == "}" && d > 0) d--
                    }
                    comp = substr(line, i + 1, j - i - 1)
                    c = pre
                    # A component that a cd enters or that has a path below it is a directory.
                    if (comp != "" && comp != ".." && comp != repo_name && comp !~ /^\.aurgen-/ &&
                        (substr(line, j) ~ /^"?\// || out ~ /(^|[[:space:];&|({])cd[[:space:]]+"?$/ || !is_local_source(comp)))
                        c = pre repo_name "/"
                }
                out = out c
            }
            return out
        }
        # Name the base package in the destination of a copy_tree call, so that it expands to the path
        # of the release package. The license directory stays per package, and $pkgname before a word
        # character is another variable.
        function base_copy_dest(line,    out, part, dir) {
            if (!match(line, /^    copy_tree "[^"]*" "/)) return line
            out = substr(line, 1, RLENGTH)
            line = substr(line, RLENGTH + 1)
            dir = "/" substr(line, 1, index(line, "\"") - 1) "/"
            while (gsub(/\/\.?\//, "/", dir)) { }
            if (dir ~ /^\/usr\/share\/licenses\//) return out line
            while (match(line, /^[^"$]*\$(pkgname|\{pkgname\})/)) {
                part = substr(line, 1, RLENGTH)
                line = substr(line, RLENGTH + 1)
                if (part ~ /\}$/ || line !~ /^[A-Za-z0-9_]/) sub(/\$\{?pkgname\}?$/, "${pkgname%-git}", part)
                out = out part
            }
            return out line
        }
        # Archive and release PKGBUILDs cd elsewhere, or not at all. The clone is $srcdir/<repo>.
        # In a phase without a root-named cd, the leading cd "$srcdir/<dir>" of a hand-written
        # template (its first command) is the source cd; a later one is left alone. A braced
        # root cd only stands for the entry cd when it runs unconditionally at body level. The
        # same holds for a relative release cd, which is a root cd only as the first cd of a
        # phase: a bare cd "$srcdir" may precede it, but any other cd changes what it names.
        # Helpers only get their root cds rewritten. A flat release template has no source cd: each
        # phase gets the entry cd, and the configured lines keep their path below the source root.
        function flush_func(    i, has_cd, insert_at, line, rw) {
            has_cd = 0
            for (i = 1; !flat && i <= nbuf; i++) {
                if (bcode[i] && is_root_cd(buf[i], fphase)) {
                    rw[i] = 1
                    if (!CD_BRACED || (bdepth[i] == 1 && !bcond[i])) has_cd = 1
                }
            }
            for (i = 1; !flat && fphase && i <= nbuf; i++) {
                if (!bcode[i] || buf[i] !~ /^[[:space:]]*cd([[:space:];&|]|$)/) continue
                if (buf[i] ~ /^[[:space:]]*cd[[:space:]]+"?\$(srcdir|\{srcdir\})"?\/?"?[[:space:]]*([;&|#]|$)/) continue
                if (rel_cd_parts(buf[i])) {
                    rw[i] = 1
                    if (bdepth[i] == 1 && !bcond[i]) has_cd = 1
                }
                break
            }
            if (!flat && fphase && !has_cd) {
                for (i = (fopen ? fopen + 1 : 2); i <= nbuf; i++) {
                    if (buf[i] ~ /^[[:space:]]*(#.*)?$/) continue
                    if (bcode[i] && buf[i] ~ /^[[:space:]]*cd "\$srcdir\// && cd_parts(buf[i])) {
                        has_cd = 1
                        rw[i] = 1
                    }
                    break
                }
            }
            insert_at = 0
            if (fphase && !has_cd) insert_at = (fopen ? fopen : 1)
            for (i = 1; i <= nbuf; i++) {
                line = (flat ? map_srcdir(buf[i], bquote[i]) : buf[i])
                if (rw[i] && (cd_parts(line) || rel_cd_parts(line))) line = CD_PRE repo_name CD_REST
                # The status line after it marks a call the generator wrote for a copy rule.
                if (base_dest && fphase && bcode[i] && buf[i + 1] == "    copy_status=$?") line = base_copy_dest(line)
                print line
                if (i == insert_at) {
                    print "    cd \"$srcdir/" repo_name "\""
                }
            }
            nbuf = 0
            in_func = 0
            fopen = 0
            delete buf
            delete bcode
            delete bdepth
            delete bcond
            delete bquote
        }
        # Buffer one function line with its scanner state.
        function buffer_line(line, code, depth, cond, quote) {
            buf[++nbuf] = line
            bcode[nbuf] = code
            bdepth[nbuf] = depth
            bcond[nbuf] = cond
            bquote[nbuf] = quote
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
        BEGIN { sums = "b2sums=(\"SKIP\"" local_skips ")" }
        # Recognize function scope on both passes.
        FNR == 1 { scope_reset() }
        # Index top-level arrays first. A checksum can precede its matching source.
        NR == FNR {
            if (scope_line($0) || !L_top) next
            u = unquoted($0)
            if (u ~ /^[[:space:]]*(provides|conflicts|makedepends|source_[a-zA-Z0-9_]+\+?)[[:space:]]*=[[:space:]]*\(/) {
                match(u, /[a-zA-Z0-9_]+/)
                top_arrays[substr(u, RSTART, RLENGTH)] = 1
            }
            next
        }
        { scope_line($0) }
        # Buffer each function until its real closer. Phases enter the clone; helpers keep
        # their layout and only have their root cds translated.
        L_hdr {
            in_func = 1
            nbuf = 0
            fopen = 0
            fphase = ($0 ~ /^(prepare|build|check|package)\(\)/)
            u = unquoted($0)
            # Buffer phase commands after the opening brace just like other body lines.
            if (fphase && match(u, /^[a-z]+\(\)[[:space:]]*\{[[:space:]]*/) && RLENGTH < length(u)) {
                buffer_line(substr($0, 1, index($0, "{")), 0, 0, 1)
                buffer_line("    " substr($0, RLENGTH + 1), 1, 1, 0)
                fopen = 1
            } else {
                buffer_line($0, 0, 0, 1)
                if (L_open) fopen = nbuf
            }
            if (L_close) flush_func()
            next
        }
        in_func {
            buffer_line($0, L_code, L_depth, L_cond, L_quote)
            if (L_open) fopen = nbuf
            if (L_close) flush_func()
            next
        }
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
            if (in_func) flush_func()
        }
    ' "$src_pkgbuild" "$src_pkgbuild" 3>&1 >| "$dest") || return
    if [[ -n "$bare_lines" ]]; then
        warn "[git] A bare \$srcdir becomes \$srcdir/$repo_name in the -git package, but package.local_sources are in \$srcdir itself. Write \"\${srcdir%/}\" for the directory that holds the local sources and the clone. Changed: ${bare_lines//$'\n'/; }"
    fi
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
