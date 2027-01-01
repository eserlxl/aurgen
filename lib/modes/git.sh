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

# Print the names of what the top-level lines of a template make from pkgver and pkgrel, separated by | and an exported
# variable with a = behind it. These lines run in a shell of their own, as makepkg runs them: as they are, with another
# pkgrel, and with another pkgver and the pkgrel=1 that makepkg sets with it. A function from another file can use both;
# it has a ! before its name.
_git_pkgver_names() {
    local values
    for values in '' pkgrel=94 'pkgver=99.98.97.r96.g95 pkgrel=1'; do
        # The template cannot set a readonly variable; its next lines run all the same.
        # shellcheck disable=SC2016 # the inner shell expands them
        env -i PATH="$PATH" CARCH="$(uname -m)" bash --noprofile --norc -c '
            cd -- "$(dirname -- "$0")" && startdir=$PWD
            [[ -z "$1" ]] || readonly $1
            . "./${0##*/}" &>/dev/null </dev/null
            declare -p
            shopt -s extdebug # declare -F names the file, too
            for name in $(compgen -A function); do
                [[ "$(declare -F "$name")" == *" ./${0##*/}" ]] || echo "declare -- !$name=$pkgver"
            done
        ' "$1" "$values"
    done | LC_ALL=C sort | uniq -c |
        sed -nE '/^ *3 /d; s/^ *[0-9]+ declare -[^ ]*x[^ ]* ([^=]+=).*/\1/p; s/^ *[0-9]+ declare -[^ ]+ ([^=]+)=.*/\1/p' |
        grep -vxE 'pkgver|source' | paste -sd '|'
}

# Rewrite PKGBUILD.0 into a VCS (-git) PKGBUILD at $2: a clone of the repo, in $srcdir/$7, takes the
# place of the release directory, which has one of the names in $8. $9 is the version in that name.
# Where the functions only enter the directory or name a path below "$srcdir/$pkgname-$pkgver", they
# get the name of the clone. Any other use, such as cp -r "$pkgname-$pkgver", leaves them all as they
# are, and the clone gets the name of the release directory when the package is built.
# $pkgname keeps naming the release package, so that both packages install the same paths; only the
# license directory is per package.
_git_write_pkgbuild() {
    local src_pkgbuild="$1" dest="$2" pkgname_short="$3" repo_name="$4" default_branch="$5"
    local depends_has_git="$6" clone="$7" release_dirs="$8" version="$9" local_entries="" local_skips="" local_name local_names="" base=1 warning
    # package.local_sources follow the git source; their b2sums stay SKIP until pinned.
    for local_name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        local_entries+=" '$local_name'"
        local_skips+=' "SKIP"'
        local_names+=" $local_name"
    done
    # A release package named <name>-git already uses the name this recipe gets.
    [[ "$(_git_pkgbuild_value "$src_pkgbuild" pkgname)" != *-git ]] || base=0
    warning=$(AURGEN_VALUES="$(aurgen_template_values "$src_pkgbuild")" LC_ALL=C awk -v gh_user="$GH_USER" -v pkgname_short="$pkgname_short" -v repo_name="$repo_name" \
        -v branch="$default_branch" -v depends_has_git="$depends_has_git" -v sq="'" \
        -v local_entries="$local_entries" -v local_skips="$local_skips" \
        -v base="$base" -v clone="$clone" -v release_dirs="$release_dirs" -v version="$version" -v local_names="$local_names" \
        -v pkgver_names="$(_git_pkgver_names "$src_pkgbuild")" \
        "${_GIT_AWK_PKGBUILD_HELPERS}"'
        # Find what needs another spelling in a line: M places, from M_FROM[i] up to M_TO[i], and M_NEW[i] takes
        # their place. In the name of a file beside the source the version is written out. In a function the
        # clone takes the place of the release directory (dir), or plain becomes 0. <first> is 1 on the first
        # command of a phase, which runs in $srcdir. Returns 1 when there is more than a header, blanks and a comment.
        function find_names(line, first,    text, i, j, k, n, name, found, before, rest, sure, word, globbed, starts) {
            M = 0
            if (L_open) line = sprintf("%" L_open "s", "") substr(line, L_open + 1)
            if (L_code) line = strip_comment(line)
            text = expand(line)
            for (i = 1; i <= length(text); i = n) {
                n = i + 1
                before = substr(text, 1, i - 1)
                rest = substr(text, i)
                found = ""
                # After an option letter, too, as in patch -ifix-$pkgver.patch.
                for (name in local_file)
                    if (index(rest, name) == 1 && substr(rest, length(name) + 1) !~ /^[A-Za-z0-9_.@+-]/ &&
                        before ~ /(^|[^A-Za-z0-9_.@+-]|[[:space:]]-[A-Za-z])$/ && !(name == pkgname_short "-" version && before ~ below_pkgdir)) found = name
                if (found != "") {
                    n = i + length(found)
                    for (j = i; j < n; j = k) {
                        for (k = j + 1; k < n && X_AT[k] == X_AT[j]; ) k++
                        if (uses_pkgver(substr(line, X_AT[j], X_AT[k] - X_AT[j]))) add_name(j, k, substr(text, j, k - j))
                    }
                    continue
                }
                if (!L_fn) continue
                # Only the shell knows the name before this version, or the version behind this name.
                if (base_dir != dir && index(rest, substr(dir, length(base_dir))) == 1 && before ~ /(^|[$][A-Za-z0-9_]+|[^A-Za-z0-9_.@+-])$/) plain = 0
                # In a path below $pkgdir it is what the package installs.
                if (index(rest, base_dir) != 1 || before ~ below_pkgdir) continue
                for (k = length(base_dir) + 1; k <= length(dir) && substr(rest, k, 1) == substr(dir, k, 1); ) k++
                starts = (before ~ (srcdir "$") || before ~ /(^|[^]A-Za-z0-9_.@+}\/-])(\.\.?\/+)*$/)
                globbed = (substr(rest, k, 1) ~ /[][*?]/)
                if (globbed) {
                    # "$srcdir/$pkgname-"*/ is the release directory, man/$pkgname-*.1 is something else.
                    match(rest, /^[][A-Za-z0-9_.@+*?!^:-]+/)
                    word = substr(rest, 1, RLENGTH)
                    k = RLENGTH + 1
                    if (!is_name(word, dir)) continue
                    if (starts) glob = 1
                    for (name in local_file) if (is_name(word, name)) plain = 0
                } else if (k <= length(dir)) {
                    if (index("{$\\" bq, substr(rest, k, 1)) || (k == length(base_dir) + 1 && substr(rest, k, 1) !~ /[A-Za-z0-9_.@+-]/)) plain = 0
                    continue
                }
                n = i + k - 1
                rest = substr(text, n)
                # In a here-document or single quotes and behind a backslash it is text.
                word = substr(line, 1, X_AT[i] - 1)
                sure = (L_code && gsub(sq, "", word) % 2 == 0 && before !~ /\\[$][{]?srcdir[^\/]*\/+$/ &&
                    (rest ~ /^\/+[^\/[:space:];&|()<>]/ && before ~ (srcdir "$") ||
                    rest ~ /^([\/[:space:];&|)<>]|$)/ && (before ~ ("(^|[;&|({[:space:]])" enter srcdir "$") || first && before ~ ("^[[:space:]]*" enter "$"))))
                if (!(sure || keeps && (rest ~ /^\// && starts && before !~ /(^|[^A-Za-z0-9_])ln[[:space:]]/ || before ~ (srcdir "$"))) || !add_name(i, n, clone)) plain = 0
                # How the template spells the name, with pkgver (1) or without it (0), best at the start of a path.
                if (globbed || rest !~ /^([\/[:space:];&|)<>]|$)/) continue
                for (k = n; X_AT[k] == X_AT[n - 1]; ) k++
                word = substr(line, X_AT[i], X_AT[k] - X_AT[i])
                gsub("[\"" sq "]", "", word)
                k = (uses_pkgver(word) > 0)
                if (X_AT[i] == X_AT[i - 1]) word = (k ? base_dir "$pkgver" : dir)
                sure = (sure || before ~ (srcdir "$") ? 3 : !starts ? .5 : rest ~ /^\// ? 2 : 1)
                if (sure > spelled[k] + 0) {
                    spelling[k] = word
                    spelled[k] = sure
                }
            }
            # A directory or a name that only the shell knows.
            line = text
            gsub(/[$](srcdir|pkgdir|startdir|OLDPWD|[{]((srcdir|pkgdir|startdir)[^{}]*|OLDPWD)[}])/, "", line)
            if (L_fn && (text ~ /[#%|^][$][{]?srcdir/ ||
                line ~ ("(^|[;&|({[:space:]])" cd "[$]|[$}][A-Za-z0-9_]*-[$]|%s-%s|basename[^;|&]*(PWD|pwd)|[{](OLD)?PWD[^}]"))) plain = 0
            return line ~ /[^[:space:]]/
        }
        # Note that <new> takes the place of the characters <i> to <n> - 1 of the expanded line. Returns 0 when
        # they begin or end within an expansion.
        function add_name(i, n, new) {
            if (X_AT[i] == X_AT[i - 1] || X_AT[n] == X_AT[n - 1]) return 0
            M_FROM[++M] = X_AT[i]
            M_TO[M] = X_AT[n]
            M_NEW[M] = new
            return 1
        }
        # The line with what find_names() found, or without the name of the clone.
        function swap_names(line, all,    i, old) {
            for (i = M; i >= 1; i--) {
                if (!all && M_NEW[i] == clone) continue
                old = substr(line, M_FROM[i], M_TO[i] - M_FROM[i])
                # Keep the quotes balanced.
                line = substr(line, 1, M_FROM[i] - 1) M_NEW[i] ((gsub(/"/, "", old) % 2) ? "\"" : (gsub(sq, "", old) % 2) ? sq : "") substr(line, M_TO[i])
            }
            return line
        }
        # The name of a release directory up to the version. The tag in the name of an archive, as in
        # demo-1.0.0-rc1, can differ from the version.
        function before_version(name,    i) {
            i = length(name) - length(version)
            if (substr(name, i + 1) != version) i = index(name, "-" substr(version, 1, 2))
            return i ? substr(name, 1, i) : name
        }
        # Whether <word>, which can be a glob, stands for <name>. A glob holds no other special character.
        function is_name(word, name) {
            if (word !~ /[][*?]/) return word == name
            gsub(sq, sq "\\" sq sq, name)
            return !system("case " sq name sq " in " word ") ;; *) exit 1 ;; esac")
        }
        # A file beside the source. An archive unpacks into a directory of its name.
        function add_file(name) {
            local_file[name]
            if (sub(/[.](tar([.][a-z0-9]+)?|t[a-z]z[0-9]?|zip)$/, "", name)) local_file[name]
        }
        # Note what a line of a function sets: the words with a = before a command, and those after local, read, for and
        # the like.
        function note_set(line,    c, i, n, all, cmd, word) {
            for (c = split(unquoted(line), cmd, /[;&|(){]+/); c > 0; c--) {
                all = index(line, "((")
                n = split(cmd[c], word, /[[:space:]]+/)
                for (i = 1; i <= n; i++) {
                    if (all || word[i] ~ /^[A-Za-z_][A-Za-z0-9_]*([[][^]]*[]])?[+]?=/) {
                        if (match(word[i], /^[A-Za-z_][A-Za-z0-9_]*/)) set_in_fn[substr(word[i], 1, RLENGTH)]
                    } else if (word[i] ~ /^(local|declare|typeset|export|readonly|read|mapfile|readarray|for|select|getopts|unset|let|eval)$/ || word[i] word[i + 1] == "printf-v") all = 1
                    else if (word[i] != "" && word[i] !~ /^(if|while|until|then|do|else|elif|!|time|command|builtin)$/) break
                }
            }
        }
        # 2 when <text> uses pkgrel or a variable that a top-level line makes from pkgver, 1 when it uses pkgver itself.
        function uses_pkgver(text) {
            return (pkgver_names != "" && text ~ "(^|[^A-Za-z0-9_])(" pkgver_names ")([^A-Za-z0-9_]|$)") ? 2 : text ~ /[$][{]?pkgver([^A-Za-z0-9_]|$)/
        }
        # The function that gives the clone the name of the release directory.
        function print_name_clone(    k) {
            # The spelling that is the surest to name the directory, on a tie the one with pkgver.
            k = (spelled[1] + 0 >= spelled[0] + 0)
            print "\n# The functions above are those of the release package and use the name of its source directory."
            print "# The clone gets that name, and links stay in place of the old one for makepkg and pkgver()."
            print "_name_clone() ("
            print "    cd \"$srcdir\""
            print "    new=\"" ((k in spelling) ? spelling[k] : base_dir "$pkgver") "\" old=$(readlink " clone " || echo " clone ")"
            print "    new=${new%%/*}"
            print "    if [[ \"$old\" != \"$new\" && -d \"$old\" ]]; then"
            print "        [[ ! -L \"$new\" ]] || rm \"$new\""
            print "        mv -T \"$old\" \"$new\""
            # A build directory in the clone can hold its old path. A glob would find that link, too.
            if (!glob) print "        ln -sfnT \"$new\" \"$old\""
            print "        ln -sfnT \"$new\" " clone
            print "    fi"
            if (spelled[!k] > 1) {
                print "    ln -sfnT \"$new\" \"" spelling[!k] "\""
                print "names its source directory with and without $pkgver, as " spelling[1] " and " spelling[0] ". Those are two names in the -git package, and " spelling[!k] " is only a link there: use $pkgver in both." > "/dev/stderr"
            }
            print ")"
        }
        # A top-level line with $pkgname and $pkgbase replaced by the name of the release package. In
        # single quotes and comments it is plain text, and before a word character it is another
        # variable. An expansion of one of them with an operator reads the name from a variable. <top> is
        # the quote that is open where the line starts.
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
                else if (top != sq && match(substr(s, i), /^\$(pkg(name|base)|\{pkg(name|base)\})/)) {
                    word = substr(s, i, RLENGTH)
                    i += RLENGTH - 1
                    c = ((word ~ /\}$/ || substr(s, i + 1, 1) !~ /[A-Za-z0-9_]/) ? "${pkg" (word ~ /name/ ? "name" : "base") "%-git}" : word)
                } else if (top != sq && substr(s, i) ~ "^" operator_form) {
                    c = (substr(s, i + 2, 1) == "#" ? "${#" : "${")
                    i += length(c) + 6
                    c = c "_release_" substr(s, i - 3, 4)
                }
                out = out c
            }
            return out
        }
        # True when a function line uses $pkgname as the name of the project, or spells the license
        # directory in a way of its own. "licenses/$pkgname" does not count.
        function names_project(s) {
            if (s ~ /^[[:space:]]*#/) return 0
            gsub(/\$\{pkg(name|base)%-git\}/, "", s)
            gsub(license_dir, "", s)
            return (s ~ /share\/licenses\/"?[$A-Za-z0-9_]|\$\{?[!#]?pkg(name|base)([^A-Za-z0-9_]|$)/)
        }
        # Print a function. <closer> is the text from the closing brace on.
        function flush_func(closer,    i, line) {
            for (i = 1; i <= nbuf; i++) {
                line = buf[i]
                # However the lines of package() spell the license directory, it is renamed at the end.
                if (named && licensed && fpackage && i == nbuf) {
                    line = substr(line, 1, length(line) - length(closer))
                    if (line ~ /[^[:space:]]/) print line
                    print "    # The license directory has the name of this package."
                    print "    [[ ! -d \"$pkgdir/usr/share/licenses/$pkgname\" ]] || mv -T \"$pkgdir/usr/share/licenses/$pkgname\"{,-git}"
                    line = closer
                }
                print line
                # prepare() works with the values that the later functions see.
                if (i == fopen && fname == "prepare" && early[plain] && !own_pkgver) {
                    if (early[plain] == 1) {
                        print "    # makepkg sets the new pkgver only after prepare()."
                        print "    local pkgver; pkgver=$(pkgver)"
                    } else {
                        print "    # makepkg sets the new pkgver, and reads this file again with it, only after prepare()."
                        print "    local pkgver=$pkgver pkgrel=$pkgrel _new_pkgver; _new_pkgver=$(pkgver)"
                        print "    if [[ \"$_new_pkgver\" != \"$pkgver\" ]]; then"
                        print "        _read_again() { eval \"$(sed \"s/^pkgver=[^ ]*/pkgver=\\$_new_pkgver/; s/^pkgrel=[^ ]*/pkgrel=1/\" \"${BASH_SOURCE[0]}\")\"; }"
                        print "        cd \"${BASH_SOURCE[0]%/*}\"; shopt -u extglob; _read_again || :; shopt -s extglob; cd \"$srcdir\""
                        print "    fi"
                    }
                }
                if (i == fopen && fphase && named) print "    local pkgname=\"${pkgname%-git}\"" based
                if (i == fopen && fphase && !plain) print "    _name_clone"
            }
            nbuf = 0
            fopen = 0
            delete buf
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
            license_dir = "usr/share/licenses(/\"?|[$][{]pkgname:[+]/)[$](pkg(name|base)|[{]pkg(name|base)[}])"
            operator_form = "[$][{](pkg(name|base)[^A-Za-z0-9_}]|#pkg(name|base)[}])"
            srcdir = "[$](srcdir|[{]srcdir[^{}]*[}])/+"
            below_pkgdir = "[$](pkgdir|[{]pkgdir[^{}]*[}])[^[:space:]]*/$"
            cd = "(cd|pushd)[[:space:]]+(--[[:space:]]+)?"
            enter = "(" cd "|(arch-meson|(make|git|[a-z]*tar|ninja|samu|meson|go|env)[[:space:]]([^;&|]*[[:space:]])?-C|cmake[[:space:]]([^;&|]*[[:space:]])?-S|patch[[:space:]]([^;&|]*[[:space:]])?-d)[[:space:]]+)"
            plain = 1
            # What prepare() needs in the verbatim form (0) and in the plain one (1). _name_clone uses pkgver, and any
            # command can use an exported variable.
            early[0] = 1
            if (gsub(/=/, "", pkgver_names)) early[0] = early[1] = 2
            foreign = gsub(/!/, "", pkgver_names)
            for (i = split(local_names, tok, " "); i > 0; i--) add_file(tok[i])
        }
        # Recognize function scope on every pass.
        FNR == 1 { pass++; scope_reset() }
        # What a function may set is not known by its value, and a name with such a part is not either.
        pass == 1 {
            if (scope_line($0)) {
                if (L_name == "pkgver") own_pkgver = 1
                if (L_code) $0 = strip_comment($0)
                if (L_code) note_set($0)
                if (L_hdr) first = phase_name(L_name)
                # Mark the start of a path: two newlines behind a command that enters it, one below $srcdir, else a blank.
                # A phase runs in $srcdir up to its first cd. A pattern of find is no path.
                line = expand(L_hdr ? substr($0, L_open ? L_open + 1 : length($0) + 1) : $0)
                gsub(/ -i?(path|wholename)[[:space:]]+[^[:space:]]+/, "", line)
                gsub("(^|[;&|({[:space:]])" enter "([.][.]?/+)*", "& \n\n", line)
                if (first) sub(/\n\n/, "& \n", line)
                if (line ~ ("(^|[;&|({[:space:]])" cd)) first = 0
                gsub("( \n)?" srcdir, " \n", line)
                gsub(/[.][.]?\/+/, " ", line)
                # What mkdir or install -d makes stands alone.
                if (match(line, /(mkdir|install -[a-z]*d[a-z0-9]*)[[:space:]][^;&|]*/)) {
                    word = substr(line, RSTART, RLENGTH)
                    gsub(/\//, " ", word)
                    line = substr(line, 1, RSTART - 1) word substr(line, RSTART + RLENGTH)
                }
                used = used " " line
                next
            }
            # A pkgbase that the template sets is that of the -git package as well.
            if (/^[[:space:]]*pkgbase=/) gsub(/[(]name[|]base[)]/, "name", operator_form)
            # The files of a source_<arch> array stay beside the source, and their addresses are those of this version.
            if (/^[[:space:]]*source_[A-Za-z0-9_]+[+]?=[(]/) in_arch = 1
            if (in_arch) {
                for (i = split(expand(strip_comment($0)), tok, /[[:space:]()]+/); i > 0; i--) {
                    add_file(tok[i])
                    if (!sub(/::.*/, "", tok[i])) sub(/.*\//, "", tok[i])
                    add_file(tok[i])
                }
                if (unquoted($0) ~ /\)[[:space:]]*$/) in_arch = 0
            }
            next
        }
        pass == 2 && FNR == 1 {
            # The surest use of a name in the functions tells the source directory, on a tie the first one:
            # 1 one of the usual names: entered, or below $srcdir
            # 2 another name with the version, as of a Python sdist: entered, or gone through below $srcdir
            # 3 one without the version, as of an npm package: entered below $srcdir
            # 4 a usual name before a slash, 5 alone
            # 6 another name with the version: before a slash, or below $srcdir
            # 7 one like 3, but gone through, and one like 2 with a usual name in it, which can be a copy of that directory
            # 8 another name with the version: alone
            # 9 a usual name in a path, as in /usr/share/doc/$pkgname-$pkgver
            # A usual name that an archive beside the source has comes behind them.
            gsub(/[^][A-Za-z0-9_.@+*?!^:=\n\/-]+/, " ", used)
            gsub(/[=\/]/, "& ", used)
            n = split(release_dirs, tok, " ")
            m = split(used, use, / +/)
            dir = tok[1]
            for (i = 1; i <= m; i++) {
                word = use[i]
                below = (word ~ /^\n[^\n]/)
                entered = (word ~ /^\n\n/ || below && use[i - 1] == "\n\n")
                starts = (sub(/^\n+/, "", word) || use[i - 1] !~ /\/$/)
                through = sub(/\/$/, "", word)
                name = word
                gsub(/([[][^]]*[]]+|[*?])+/, version, name)
                if (word != name && below && through) globs[word]
                versioned = index(name, version)
                copy = rank = 0
                for (k = n; k > 0; k--) {
                    if (index(name, tok[k])) copy = 1
                    if (index(word, before_version(tok[k])) != 1 || !is_name(word, tok[k])) continue
                    name = tok[k]
                    rank = (entered || below ? 1 : !starts ? 9 : through ? 4 : 5) + (name in local_file) * 20 + k / 10
                }
                # Where a name stands alone the first time, and not behind a =, a command can make it.
                if (!rank && n > 1 && starts && word ~ /^[A-Za-z0-9_]/ && (!(word in found) || found[word]) && !(name in local_file)) {
                    k = (word == name && name !~ /^v?[0-9]|[.][A-Za-z][A-Za-z0-9]*([.]|$)/)
                    if (entered || below && through) rank = (!versioned && !below ? 0 : copy || !versioned && !entered ? 7 : versioned ? 2 : 3)
                    else if (versioned) rank = (through || below && k ? 6 : k ? 8 : 0)
                    # The name that a glob stands for is a guess.
                    if (rank && word != name) rank += 1.5
                }
                k = (entered || through)
                if (starts && !(word in found) && (k || use[i - 1] !~ /=$/)) found[word] = k
                if (rank && (!best || rank < best)) {
                    best = rank
                    dir = name
                }
            }
            # A glob that the functions go through finds the links to the clone, too. Where it finds its name, the clone keeps it.
            for (word in globs)
                if (is_name(word, dir)) {
                    glob = 1
                    if (is_name(word, clone)) keeps = 1
                }
            delete local_file[dir]
            base_dir = before_version(dir)
            for (word in x_value)
                for (i = split(word, tok, /[$][{]?[!#]?/); i > 1; i--)
                    if (match(tok[i], /^[A-Za-z0-9_]+/) && substr(tok[i], 1, RLENGTH) in set_in_fn) {
                        if (index(x_value[word], version)) plain = 0
                        delete x_value[word]
                        break
                    }
        }
        # Index top-level arrays first. A checksum can precede its matching source.
        pass == 2 {
            if (/licenses/) licensed = 1
            if (scope_line($0)) {
                if (L_hdr) {
                    first = (phase_name(L_name) || L_name == "pkgver")
                    late = (first && L_name != "prepare")
                }
                if (find_names($0, first) && (L_open || !L_hdr)) first = 0
                fn_plain[FNR] = swap_names($0, 1)
                fn_line[FNR] = swap_names($0, 0)
                # prepare() and what it can call.
                if (!late && (k = uses_pkgver(fn_line[FNR])) > early[0]) early[0] = k
                if (!late && (k = uses_pkgver(fn_plain[FNR])) > early[1]) early[1] = k
                if (foreign || /[$][{]?[!#]?pkgbase([^A-Za-z0-9_]|$)/) based = " pkgbase=\"${pkgbase%-git}\""
                next
            }
            find_names($0, 0)
            fn_line[FNR] = swap_names($0, 0)
            # A license directory that is named here stands for the release package.
            if (base && /^[^#]*share\/licenses/) named = 1
            if (base) for (line = $0; match(line, operator_form); line = substr(line, RSTART + 1)) derived[substr(line, RSTART + RLENGTH - 5, 4)]
            # A list of directories.
            if (!/^[A-Za-z0-9_]+=[^(]/ && (i = index(line = expand($0), dir)) && substr(line, i + length(dir)) ~ /^([\/[:space:])]|$)/) plain = 0
            if (!L_top) next
            u = unquoted($0)
            if (u ~ /^[[:space:]]*(provides|conflicts|makedepends|source_[a-zA-Z0-9_]+\+?)[[:space:]]*=[[:space:]]*\(/) {
                match(u, /[a-zA-Z0-9_]+/)
                top_arrays[substr(u, RSTART, RLENGTH)] = 1
            }
            next
        }
        FNR == 1 {
            # The clone has that name already, or keeps its own.
            if (dir == clone || keeps) plain = 1
            if (!plain || foreign) named = base
            for (k in spelling) if (uses_pkgver(spelling[k]) > 1) early[0] = 2
            if (base) for (i in fn_plain) if (names_project(fn_plain[i])) named = 1
        }
        { open_quote = sc_top(); scope_line($0) }
        L_hdr {
            fname = L_name
            fphase = (phase_name(fname) || fname == "pkgver")
            fpackage = (fname == "package")
        }
        # Buffer each function until its real closer. Where a line follows the opening brace of a phase,
        # the commands behind the brace become a line of their own.
        L_fn {
            closer = substr($0, L_close)
            $0 = plain ? fn_plain[FNR] : fn_line[FNR]
            line = substr($0, L_open + 1)
            if (L_open && fphase && (named || early[plain] || !plain) && line ~ /^[[:space:]]*[^[:space:]#]/) {
                buf[++nbuf] = substr($0, 1, L_open)
                fopen = nbuf
                sub(/^[[:space:]]+/, "", line)
                buf[++nbuf] = "    " line
            } else {
                buf[++nbuf] = $0
                if (L_open) fopen = nbuf
            }
            if (L_close) flush_func(closer)
            next
        }
        { $0 = fn_line[FNR] }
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
            if ("name" in derived) print "_release_name=" pkgname_short
            if ("base" in derived) print "unset _release_base # like pkgbase when makepkg reads the release recipe"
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
            print "source=(\"" (clone != repo_name || index(repo_name, ".git") ? clone "::" : "") "git+https://github.com/" gh_user "/" repo_name ".git" branch_spec "\"" local_entries ")";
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
            if (!plain) print_name_clone()
        }
    ' "$src_pkgbuild" "$src_pkgbuild" "$src_pkgbuild" 2>&1 >| "$dest") || { err "[git] $warning"; return 1; }
    [[ -z "$warning" ]] || warn "[git] $src_pkgbuild $warning"
}

# Insert pkgver() after source= when absent. No aurgen variables: makepkg does not set them. Only the characters of a version may
# come out of it: makepkg writes the version into the recipe as it is, and would run a $(...) in the name of a tag.
_git_insert_pkgver() {
    local pkgbuild_git="$1" clone="$2"
    local pkgver_inserted=0 line
    grep -qE '^(function[[:space:]]+)?pkgver[[:space:]]*(\([[:space:]]*\)|\{)' "$pkgbuild_git" && return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        printf '%s\n' "$line"
        if [[ "$pkgver_inserted" -eq 0 && "$line" == source=* ]]; then
            printf '\n'
            printf 'pkgver() {\n'
            # shellcheck disable=SC2016 # $srcdir is for makepkg, not this shell
            printf '    cd "$srcdir/%s"\n' "$clone"
            cat <<'EOF'
    if ver=$(git describe --long --tags --match 'v[0-9]*' --match '[0-9]*' --exclude '*-*' 2>/dev/null); then
        printf '%s\n' "$ver" | sed 's/^v//;s/\([^-]*-g\)/r\1/;s/[^[:alnum:]._+]/./g'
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
    [[ "$1" =~ ^[A-Za-z0-9._/+-]*$ && "$2" =~ ^[A-Za-z0-9._-]+$ && "$3" =~ ^[a-z0-9@._+-]+$ && "$4" =~ ^[A-Za-z0-9@._+-]+$ && "$5" =~ ^[A-Za-z0-9@._+-]+$ ]]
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

# A killed build needs a complete pair for recover, even on the first run.
_git_prepare_build_recovery() {
    local name saved
    if [[ -z "$build_recovery" ]]; then
        build_recovery=$(mktemp -d -- "$out/.aurgen-recovery.XXXXXX") || return 1
    fi
    [[ ! -f "$build_recovery/PKGBUILD" || ! -f "$build_recovery/.SRCINFO" ]] || return 0
    for name in PKGBUILD .SRCINFO; do
        [[ -f "$build_recovery/$name" ]] || continue
        saved=$(aurgen_keep_copy "$build_recovery/$name" "$out/${name#.}.saved") || return 1
        warn "[git] Saved the unpaired $name as $out/$saved."
        rm -- "$build_recovery/$name" || return 1
    done
    _aurgen_replace_file_from "$PKGBUILD" "$build_recovery/PKGBUILD" "$out" &&
        _aurgen_replace_file_from "$SRCINFO" "$build_recovery/.SRCINFO" "$out"
}

_git_finish_build() {
    local status="$1" finished
    trap '' HUP INT TERM
    # generate_srcinfo publishes by rename. A signal after that rename already
    # has a matching pair, even if the shell has not seen mv return yet.
    if (( status )) && [[ "$SRCINFO" -ef "/dev/fd/$initial_metadata" ]]; then
        if ! _aurgen_replace_file_from "$PKGBUILD_TEMPLATE" "$PKGBUILD"; then
            _AURGEN_RECOVERY_DIR=""
            err "[git] Failed to restore $PKGBUILD. Backups retained in $build_recovery. Run 'aurgen recover'."
            exit "$status"
        fi
    fi
    exec {initial_metadata}<&-
    if (( _AURGEN_ARTIFACTS_COMMITTED )); then
        # A kill during recursive deletion must not expose half a pair to recover.
        _AURGEN_RECOVERY_DIR=""
        finished=$(mktemp -d -- "$out/.aurgen-finished.XXXXXX") || exit 1
        mv -fT -- "$build_recovery" "$finished" || exit 1
        rm -rf -- "$finished" || exit 1
    fi
    (( ! status )) || exit "$status"
    trap - HUP INT TERM
    eval "$signal_traps"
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
    local recipe="$1" aur_name="" aur_clone old_epoch="" old_pkgver="" old_pkgrel="" new_epoch="" new_pkgver new_pkgrel template_pkgrel clone_rc=0
    [[ "${dry_run:-0}" == 1 && "${_AURGEN_OFFLINE_DRY_RUN:-0}" == 1 ]] && return 0
    [[ -f "${LIB_INSTALL_DIR:-}/aur-integration.sh" ]] || return 0
    # shellcheck disable=SC1091
    . "$LIB_INSTALL_DIR/aur-integration.sh" || return 1
    load_aur_repo_dir_config || return 1
    # The deploy publishes to the recipe's pkgbase, which a hand-written PKGBUILD.0 can set.
    aur_recipe_package_base "$recipe" aur_name || return 1
    aur_clone="$AUR_REPO_DIR/$aur_name"
    aur_clone_published_version "$aur_clone" old_pkgver old_pkgrel old_epoch || clone_rc=$?
    # 2 is a refused version; a clone without a .SRCINFO is only unpublished.
    (( clone_rc != 2 )) || return 1
    if (( clone_rc != 0 )) || [[ -z "$old_pkgver" || -z "$old_pkgrel" ]]; then
        log "[git] pkgrel source: PKGBUILD.0 (no published version in AUR clone $aur_clone)"
        return 0
    fi
    new_epoch=$(_git_pkgbuild_value "$recipe" epoch) || return 1
    new_pkgver=$(_git_pkgbuild_value "$recipe" pkgver) || return 1
    template_pkgrel=$(_git_pkgbuild_value "$recipe" pkgrel) || return 1
    new_pkgrel=$(aur_next_pkgrel "$old_pkgver" "$old_pkgrel" "$new_pkgver" "$old_epoch" "$new_epoch") || return 1
    if [[ "${old_epoch:-0}" != "${new_epoch:-0}" || "$old_pkgver" != "$new_pkgver" ]]; then
        log "[git] pkgrel source: AUR clone $aur_clone/.SRCINFO; pkgver changed (${old_epoch:+${old_epoch}:}$old_pkgver -> ${new_epoch:+${new_epoch}:}$new_pkgver), setting pkgrel to 1"
    elif [[ "${AURGEN_BUMP_PKGREL:-0}" == 1 ]]; then
        log "[git] pkgrel source: AUR clone $aur_clone/.SRCINFO; AURGEN_BUMP_PKGREL=1: bumping pkgrel to $new_pkgrel although the PKGBUILD may be unchanged"
    elif aur_pkgbuild_unchanged "$recipe" "$aur_clone/PKGBUILD" "$old_pkgrel"; then
        new_pkgrel="$old_pkgrel"
        log "[git] pkgrel source: AUR clone $aur_clone/.SRCINFO; PKGBUILD unchanged since the published release, keeping pkgrel=$new_pkgrel"
    else
        log "[git] pkgrel source: AUR clone $aur_clone/.SRCINFO; pkgver unchanged (${new_epoch:+${new_epoch}:}$new_pkgver), bumping pkgrel to $new_pkgrel"
    fi
    if [[ "${old_epoch:-0}" == "${new_epoch:-0}" && "$old_pkgver" == "$new_pkgver" ]] && _aur_pkgrel_lower "$new_pkgrel" "$template_pkgrel"; then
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
    local default_branch pkgname_short repo_name clone release_dirs version source_kind
    local depends_has_git=0
    local out="${OUT_DIR:-$AUR_DIR}"
    pkgname_short="${PKGNAME%-git}"
    # git names the clone after the remote repo, which may differ from pkgname.
    repo_name="${REPO_NAME:-$pkgname_short}"
    clone="$repo_name"
    # shellcheck disable=SC2016 # an expansion of the template
    version=$(aurgen_template_values "$PKGBUILD0" '$pkgver')
    version="${version#*$'\t'}"
    if [[ -z "$version" ]]; then
        err "[git] $PKGBUILD0 gives no pkgver: its top-level lines fail."
        exit 1
    fi
    source_kind="${PKG_SOURCE:-}"
    # The first address of a hand-written template tells what it takes, also without package.source.
    # shellcheck disable=SC2016 # expansions of the template
    case "$(aurgen_template_values "$PKGBUILD0" '${source['{0..9}']}' | grep -m1 :// || :)" in
        *$'\t'git+* | *::git+*) source_kind=signed-tag ;;
        *github.com/*/archive/* | *codeload.github.com/*) source_kind=archive ;;
    esac
    release_dirs=$(PKGVER="$version" PKG_SOURCE="$source_kind" aurgen_source_dir "$PKGBUILD0")
    if [[ "$source_kind" == signed-tag && "$release_dirs" != *"$version"* ]]; then
        # Its source is a clone already, so the name stays.
        clone="$release_dirs"
    else
        release_dirs+=" $PKGNAME-$version $repo_name-$version"
    fi
    clone=$(_aur_load_source_filter && pkg_vcs_clone_name "$clone") || exit 1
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
    if ! _git_safe_url_parts "$default_branch" "$GH_USER" "$pkgname_short" "$repo_name" "$clone"; then
        err "[git] Refusing unsafe source URL parts: user '$GH_USER', repo '$repo_name', clone '$clone', branch '$default_branch'"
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
        "$default_branch" "$depends_has_git" "$clone" "$release_dirs" "$version" || { exec {lock_fd}>&-; exit 1; }
    write_validpgpkeys "$out/PKGBUILD.git" "" || { exec {lock_fd}>&-; exit 1; }
    if (( ! ${dry_run:-0} )); then
        # Hash package.local_sources from aur/ without cloning the git source.
        pin_local_source_sums "$out/PKGBUILD.git" || { exec {lock_fd}>&-; exit 1; }
    fi
    _git_insert_pkgver "$out/PKGBUILD.git" "$clone" || { exec {lock_fd}>&-; exit 1; }
    _git_reconcile_pkgrel "$out/PKGBUILD.git" || { exec {lock_fd}>&-; exit 1; }
    PKGBUILD_TEMPLATE="$out/PKGBUILD.git"
    cp -f "$PKGBUILD_TEMPLATE" "$PKGBUILD" || { exec {lock_fd}>&-; exit 1; }
    log "[git] PKGBUILD.git generated and copied to PKGBUILD."
    _git_generate_srcinfo || { exec {lock_fd}>&-; exit 1; }
    if [[ "${build_only:-0}" == 1 && "${dry_run:-0}" == 0 ]]; then
        local build_recovery="${_AURGEN_RECOVERY_DIR:-}" initial_metadata signal_traps build_status=0
        _git_prepare_build_recovery || exit 1
        exec {initial_metadata}<"$SRCINFO" || exit 1
        signal_traps=$(trap -p HUP INT TERM)
        trap '_git_finish_build 129' HUP
        trap '_git_finish_build 130' INT
        trap '_git_finish_build 143' TERM
        # Defer the deployment hint until .SRCINFO reflects makepkg's final pkgver.
        (
            exec {lock_fd}>&-
            # shellcheck disable=SC2329 # Called by install_pkg on success.
            _install_pkg_next_command() { :; }
            install_pkg "git"
        ) || build_status=$?
        if (( build_status == 0 )); then
            _git_refresh_srcinfo || build_status=$?
        fi
        _git_finish_build "$build_status"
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
