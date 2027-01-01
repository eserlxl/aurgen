#!/bin/bash
# Scan shell scripts for command invocations outside strings, comments, and data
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

[[ -n "${AURGEN_SHELL_SCAN_SH_LOADED:-}" ]] && return 0
AURGEN_SHELL_SCAN_SH_LOADED=1

# Print what the shell text in a file runs, one item per line. Usage: _shell_scan <file> [raw]
#   ;  &&  ||  |  &  ;;   separators; a newline is ";", ";;" ends a case arm, and coproc is "|"
#   if then { } ! done    reserved words, each alone
#   function NAME         a function header; the body follows
#   ( ... }  $( ... }     a subshell, and a command, process or backtick substitution
#   =                     a command of assignments only
#   exec                  the command before it replaced the shell
#   anything else         a simple command without its assignments and redirections
# In a command "$" stands for each part the shell expands and for a quoted character that no
# command name has, and "$" alone is a command whose name is unknown. A wrapper such as sudo or env
# is alone on the line before the command it runs, unless "raw" is given. A substitution comes
# before the command that uses it.
_shell_scan() {
    LC_ALL=C awk -v raw="${2:-}" '
        # The text is in L[1..N] and is read from character p of line n, which is s.
        function seek(line, position) {
            n = line
            s = n <= N ? L[n] : ""
            p = position
        }
        # The next character, "" at the end of a line. A backslash there joins the next line.
        function peek(    c) {
            while ((c = substr(s, p, 1)) == "\\" && p == length(s) && n < N) seek(n + 1, 1)
            return c
        }
        function blanks() {
            while (peek() ~ /[ \t]/) p++
        }
        # Go to the next line, after the bodies of the here-documents queued since base.
        function newline(base,    i) {
            seek(n + 1, 1)
            for (i = base + 1; i <= documents; i++) here_document(i)
            if (documents > base) documents = base
        }
        # Skip blanks, newlines and comments.
        function gap(base,    c) {
            for (; n <= N; ) {
                c = peek()
                if (c == "") newline(base)
                else if (c == "#") p = length(s) + 1
                else if (c ~ /[ \t]/) p++
                else return
            }
        }
        # A newline ends no command after an operator.
        function emit(item) {
            if (quiet) return
            if (item != ";" || last !~ /^(;|&&|\|\|?)$/) print item
            last = item
        }
        # Quoted text as part of a word. A longer hidden part never looks like one expansion, "$".
        function plain(text) {
            gsub(/[^A-Za-z0-9_.\/:+@%=,-][^A-Za-z0-9_.\/:+@%=,-]+/, "$$", text)
            gsub(/[^A-Za-z0-9_.\/:+@%=,-]/, "$", text)
            return text
        }

        # The body of here-document i runs the substitutions in it unless its delimiter is quoted.
        function here_document(i,    first, line, joined, rest, end) {
            for (first = n; n <= N; n++) {
                line = L[n]
                if (tabs[i]) sub(/^\t+/, "", line)
                rest = substr(line, length(delimiter[i]) + 1)
                # Inside $(...) the closing parenthesis may follow the delimiter.
                if (!joined && index(line, delimiter[i]) == 1 && (rest == "" || nested && rest ~ /\)/)) break
                joined = !literal[i] && line ~ /(^|[^\\])(\\\\)*\\$/
            }
            end = n
            if (!literal[i]) {
                line = N
                N = end - 1
                seek(first, 1)
                quoted("")
                N = line
            }
            if (rest == "") seek(end + 1, 1)
            else seek(end, length(L[end]) - length(rest) + 1)
        }
        function queue_document(dash,    c, quote) {
            documents++
            tabs[documents] = dash
            delimiter[documents] = literal[documents] = ""
            while ((c = peek()) != "" && (quote != "" || c !~ /[ \t;&|<>()]/)) {
                if (c == quote) quote = ""
                else if (quote == "" && c ~ /["\047]/) literal[documents] = quote = c
                else {
                    if (c == "\\" && quote != "\047") { literal[documents] = c; p++ }
                    delimiter[documents] = delimiter[documents] substr(s, p, 1)
                }
                p++
            }
        }

        # Read a double-quoted string up to its closing quote, or a here-document body (stop "").
        function quoted(stop,    c, text) {
            while (n <= N) {
                if (match(substr(s, p, 256), /^[^"\\$`]+/)) {
                    text = text substr(s, p, RLENGTH)
                    p += RLENGTH
                    continue
                }
                c = peek()
                if (c == "") { text = text "\n"; seek(n + 1, 1) }
                else if (c == "$") text = text dollar(1)
                else if (c == "`") text = text backquote(1)
                else if (c == stop) { p++; break }
                else { p += c == "\\"; text = text substr(s, p++, 1) }
            }
            return text
        }
        function single_quoted(    text, end) {
            p++
            while (n <= N && !(end = index(substr(s, p), "\047"))) {
                text = text substr(s, p) "\n"
                seek(n + 1, 1)
            }
            text = text substr(s, p, end - 1)
            p += end
            return text
        }
        # In $\047...\047 a backslash can escape the quote.
        function ansi_quoted() {
            p++
            while (n <= N && !match(substr(s, p), /^([^\\\047]|\\.)*\047/)) seek(n + 1, 1)
            if (n <= N) p += RLENGTH
        }
        # Read the expansion at a "$". Sets variable to the parameter it names.
        function dollar(in_quotes,    c, name) {
            c = substr(s, ++p, 1)
            if (c == "(") {
                p++
                if (substr(s, p, 1) == "(" && is_arithmetic()) arithmetic()
                else substitution()
            } else if (c == "{") {
                p++
                name = braces(in_quotes)
            } else if (c == "\"" && !in_quotes) {
                p++
                return quoted("\"")
            } else if (c == "\047" && !in_quotes) {
                ansi_quoted()
            } else if (match(substr(s, p, 256), /^([A-Za-z_][A-Za-z0-9_]*|[0-9@*#?$!-])/)) {
                name = substr(s, p, RLENGTH)
                p += RLENGTH
            }
            variable = name
            return "$"
        }
        function substitution() {
            emit("$(")
            nested++
            commands(")", documents)
            nested--
            emit("}")
            variable = ""
        }
        # The text of `...` loses one level of backslashes and is then read on its own.
        function backquote(in_quotes,    text, line, position, end, count, part, i) {
            p++
            while (n <= N && substr(s, p, 1) != "`") {
                if (p > length(s)) { text = text "\n"; seek(n + 1, 1); continue }
                if (substr(s, p, 2) ~ (in_quotes ? "^\\\\[$`\"\\\\]" : "^\\\\[$`\\\\]")) p++
                text = text substr(s, p++, 1)
            }
            line = n
            position = p + 1
            end = N
            count = split(text, part, "\n")
            for (i = 1; i <= count; i++) L[top + i] = part[i]
            N = top += count
            seek(top - count + 1, 1)
            emit("$(")
            commands("", documents)
            emit("}")
            N = end
            seek(line, position)
            variable = ""
            return "$"
        }
        # Read the rest of a ${...} and return the parameter it names.
        function braces(in_quotes,    c, name, operator) {
            c = peek()
            if (c == "" || c ~ /[ \t|]/) {
                # ${ command; } runs it in this shell.
                p += c == "|"
                emit("$(")
                commands("}", documents)
                emit("}")
                return ""
            }
            if (match(substr(s, p, 256), /^[#!]?([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[@*#?$!-])(\[[@*]\])?/)) {
                name = substr(s, p, RLENGTH)
                p += RLENGTH
            }
            operator = peek()
            while (n <= N && (c = peek()) != "}") {
                if (c == "") seek(n + 1, 1)
                # sh reads the quote in "${x:-it\047s}" as text; bash looks for its partner.
                else if (c == "\047" && in_quotes && operator ~ /[:=+?-]/ && substr(s, p + 1) !~ /^[^"\047]*\047/) p++
                else piece(c, in_quotes)
            }
            p++
            return name
        }
        # Read up to the bracket that closes the one just read. Its text is data.
        function group(left, right,    c, depth) {
            for (depth = 1; depth && more(); ) {
                c = peek()
                if (c == "") seek(n + 1, 1)
                else if (c == left) { depth++; p++ }
                else if (c == right) { depth--; p++ }
                else piece(c, 0)
            }
        }
        # Skip one piece of data: a string, an expansion, an escaped character or other text.
        function piece(c, in_quotes) {
            if (c == "\"") { p++; quoted(c) }
            else if (c == "\047") single_quoted()
            else if (c == "$") dollar(in_quotes)
            else if (c == "`") backquote(in_quotes)
            else if (c == "\\") p += 2
            else p += match(substr(s, p, 256), /^[^][(){}"\047\\$`]+/) ? RLENGTH : 1
        }
        # Is there text left to read? A look-ahead gives up when it has used its steps.
        function more() {
            if (quiet && steps-- <= 0) N = 0
            return n <= N
        }
        # At the second "(" of "((": is it arithmetic, closed by "))"? Two subshells close apart.
        # shortcut: one of over 2000 pieces counts as subshells; no real expression has that size,
        # and broken text full of "((" would take minutes.
        function is_arithmetic(    line, position, end, queued) {
            line = n
            position = p
            if (!((line, position) in closed_twice)) {
                end = N
                queued = documents
                if (!quiet++) steps = 2000
                p++
                group("(", ")")
                closed_twice[line, position] = n <= N && peek() == ")"
                quiet--
                N = end
                documents = queued
                seek(line, position)
            }
            return closed_twice[line, position]
        }
        function arithmetic() {
            p++
            group("(", ")")
            p++
        }

        # Read one word and return its text, "" when none starts here. Sets bare to the text before
        # the first quote or expansion, and variable if the word is one expansion.
        # place is "name" where an assignment can stand, "element" in an array, "regex" after =~.
        function word(place,    c, text, head, hidden) {
            variable = ""
            while (n <= N) {
                c = peek()
                if (match(substr(s, p, 256), /^[^][ \t;&|<>()"\047\\$`]+/)) {
                    text = text substr(s, p, RLENGTH)
                    p += RLENGTH
                    continue
                }
                if (c == "" || c ~ /[ \t;&)]/ || c == "|" && place != "regex") break
                if (c ~ /[<>]/ && substr(s, p + 1, 1) != "(") break
                if (c == "(" && (hidden || text !~ /^[A-Za-z_][A-Za-z0-9_]*(\[\$\])?\+?=$/)) {
                    # An extended pattern such as @(a|b), but "!(" before a command negates it.
                    if (place != "regex" && (text !~ /[?*+@!]$/ || place == "name" && text == "!")) break
                    p++
                    group("(", ")")
                    text = text "$"
                    continue
                }
                if (c == "[" && (place == "name" && text ~ /^[A-Za-z_][A-Za-z0-9_]*$/ || place == "element" && text == "")) {
                    p++
                    group("[", "]")
                    text = text "[$]"
                    continue
                }
                if (c ~ /[][|]/) { text = text c; p++; continue }
                if (!hidden) { head = text; hidden = 1 }
                if (c == "\"") { p++; text = text plain(quoted(c)) }
                else if (c == "\047") text = text plain(single_quoted())
                else if (c == "\\") { text = text plain(substr(s, p + 1, 1)); p += 2 }
                else if (c == "$") text = text plain(dollar(0))
                else if (c == "`") text = text backquote(0)
                else {
                    p += c == "(" ? 1 : 2
                    if (c == "(") array()
                    else substitution()
                    text = text "$"
                }
            }
            bare = hidden ? head : text
            return hidden && text == "" ? "$" : text
        }
        function array(    base) {
            for (base = documents; n <= N; ) {
                gap(base)
                if (peek() == ")") { p++; break }
                if (word("element") == "") p++
            }
            variable = ""
        }
        # Read a redirection. Returns 0 when none starts here.
        function redirection(    text, operator) {
            text = substr(s, p, 256)
            if (!match(text, /^(([0-9]+|\{[A-Za-z_][A-Za-z0-9_]*\})?(<<[<-]?|<[>&]?|>[>&|]?)|&>>?)/)) return 0
            operator = substr(text, 1, RLENGTH)
            sub(/^[^<>&]+/, "", operator)
            if (operator ~ /^[<>]$/ && substr(text, RLENGTH + 1, 1) == "(") return 0
            p += RLENGTH
            blanks()
            if (operator ~ /^<<-?$/) queue_document(operator == "<<-")
            else word("")
            return 1
        }

        # Read commands up to stop: ")", the "}" of ${ ...; }, "case" for the end of a case arm or
        # "" for the end of the text. Returns "esac" when that word ended the arm.
        function commands(stop, base,    c, text, open, loop, compound) {
            open = blocks
            while (more()) {
                if (match(substr(s, p, 256), /^[ \t]+/)) { p += RLENGTH; continue }
                c = peek()
                if (c == "") {
                    newline(base)
                    emit(";")
                    compound = 0
                } else if (c == "#") {
                    p = length(s) + 1
                } else if (c == stop && (c == ")" || blocks == open)) {
                    p++
                    return ""
                } else if (redirection()) {
                    # After a compound command it names no new command.
                    if (!compound) simple("")
                } else if (match(substr(s, p, 3), /^(;;&|;[;&]?|&&?|\|[|&]?)/)) {
                    text = substr(s, p, RLENGTH)
                    p += RLENGTH
                    if (stop == "case" && text ~ /^;./) { emit(";;"); return "" }
                    emit(text ~ /^(&&?|\|\|)$/ ? text : text ~ /^\|/ ? "|" : ";")
                    compound = 0
                } else if (c == "(") {
                    p++
                    if (substr(s, p, 1) == "(" && is_arithmetic()) {
                        arithmetic()
                        emit("$")
                    } else {
                        emit("(")
                        commands(")", base)
                        emit("}")
                    }
                    compound = 1
                } else {
                    text = word("name")
                    if (text == "") { p++; continue }
                    if (text != bare || !(text in reserved)) { simple(text); continue }
                    compound = text ~ /^(fi|done|esac|case|\[\[|\})$/
                    if (text == "{") {
                        # A loop may have a { } body without do and done.
                        closer[++blocks] = loop ? "done" : "}"
                        emit(loop ? "do" : text)
                    } else if (text == "}") {
                        emit(blocks ? closer[blocks--] : text)
                    } else if (text == "case") case_arms(base)
                    else if (text == "[[") test()
                    else if (text == "function") header()
                    else if (text == "for" || text == "select") loop_words(text, base)
                    else if (text == "time") {
                        blanks()
                        if (substr(s, p, 3) ~ /^-p([ \t]|$)/) p += 2
                    } else if (text == "coproc") {
                        # It runs in a subshell like a pipeline stage. Its name stands only before
                        # a compound command.
                        emit("|")
                        blanks()
                        if (match(substr(s, p, 256), /^[A-Za-z_][A-Za-z0-9_]*[ \t]+[{(]/)) p += RLENGTH - 1
                    } else {
                        emit(text)
                        if (text == "esac" && stop == "case") return text
                    }
                    loop = text == "for" || text == "select"
                }
            }
            return ""
        }
        # name () or function name [()], before the body.
        function header(    name, line, position) {
            blanks()
            name = word("")
            emit("function " (name == "" ? "$" : name))
            blanks()
            if (peek() != "(") return
            line = n
            position = p++
            blanks()
            if (peek() == ")") p++
            else seek(line, position)
        }
        # NAME [in WORDS] after for and select; ((...)) is left to the caller.
        function loop_words(text, base,    c) {
            emit(text)
            blanks()
            word("")
            gap(base)
            if (substr(s, p, 3) !~ /^in([ \t;\\]|$)/) return
            for (p += 2; n <= N; ) {
                blanks()
                c = peek()
                if (c == "" || c ~ /[;&|)#]/) return
                if (word("") == "") p++
            }
        }
        function case_arms(base,    c) {
            emit("case")
            blanks()
            word("")
            gap(base)
            if (substr(s, p, 2) == "in") p += 2
            while (n <= N) {
                gap(base)
                if (peek() == "(") p++
                else if (substr(s, p, 5) ~ /^esac([^A-Za-z0-9_]|$)/) { p += 4; emit("esac"); return }
                for (; n <= N; ) {
                    gap(base)
                    if ((c = peek()) == ")") { p++; break }
                    if (c == "|" || word("") == "") p++
                }
                if (commands("case", base) == "esac") return
            }
        }
        # A [[ ... ]] test; its words, operators and newlines are data.
        function test(    text, base, all) {
            all = "[["
            for (base = documents; n <= N && text != "]]"; all = all " " text) {
                gap(base)
                if (peek() ~ /[()]/ && text != "=~") { p++; text = "(" }
                else if ((text = word(text == "=~" ? "regex" : "")) == "") p++
            }
            emit(all)
        }

        # Read the rest of a simple command after its first word, "" after a redirection, and print it.
        function simple(text,    first, c, assigned) {
            for (first = words; ; ) {
                if (text != "") {
                    if (words == first && bare ~ /^[A-Za-z_][A-Za-z0-9_]*(\[\$\])?\+?=/) assigned = 1
                    else { W[++words] = text; V[words] = variable }
                }
                text = ""
                blanks()
                c = peek()
                if (c == "(" && words == first + 1 && !assigned) {
                    p++
                    blanks()
                    if (peek() == ")") {
                        p++
                        emit("function " W[words])
                        words = first
                        return
                    }
                } else if (!redirection()) {
                    if (c == "" || c ~ /[;&|)#]/) break
                    if ((text = word(words == first ? "name" : "")) == "") p++
                }
            }
            if (words == first && assigned) emit("=")
            else run(first + 1, words)
            words = first
        }
        # Print the command in words i to end.
        function run(i, end,    name, text, query, replaced, j, external) {
            while (i <= end) {
                name = W[i]
                sub(/^\/(usr\/)?s?bin\//, "", name)
                # A variable that holds sudo or the like may be empty: the command follows it.
                if (name == "$" && tolower(V[i]) ~ /sudo|doas|pkexec|^run0|as_root|asroot|elevate|^priv(_|$)/) name = "sudo"
                else if (raw) break
                else if (name ~ /^(nohup|nice|timeout|sudo|env|stdbuf|xargs)$/) {
                    text = W[i]
                    emit(external ? "command -- " text : text)
                } else if (W[i] == "command") {
                    # With -v or -V it is a presence query.
                    for (j = i + 1; j <= end && W[j] ~ /^-[^-]/; j++) if (W[j] ~ /^-[pvV]*[vV]/) query = 1
                    if (query) break
                    external = 1
                } else if (W[i] == "exec") replaced = 1
                else break
                i = after_options(name, i + 1, end)
            }
            # Options alone run nothing more.
            if (i > end && text != "") return
            # exec with redirections alone does not replace the shell.
            if (i > end) replaced = 0
            text = i > end || W[i] in reserved ? "$" : W[i]
            while (++i <= end) text = text " " W[i]
            emit(external ? "command -- " text : text)
            if (replaced) emit("exec")
        }
        # Index of the command after the options, assignments and values a wrapper takes at word i.
        function after_options(name, i, end) {
            for (; i <= end; i++) {
                if (W[i] == "--") { i++; break }
                if (name in valued && W[i] ~ valued[name]) i++
                else if (name == "sudo" && W[i] ~ /^(-[ABbEHhiKklnoPSsVv]*e[ABbEHhiKklnoPSsVv]*|--edit)$/) return end + 1
                # "${options[@]}" holds options too.
                else if (W[i] !~ /^-/ && !(W[i] == "$" && V[i] ~ /[@*]/) &&
                    !(name ~ /^(sudo|env)$/ && W[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/)) break
            }
            return name == "timeout" ? i + 1 : i
        }
        BEGIN {
            split("if then elif else fi while until do done case esac for select function time coproc { } ! [[", list)
            for (i in list) reserved[list[i]] = 1
            # The options whose value is the next word.
            valued["exec"] = "^-[cl]*a$"
            valued["nice"] = "^(-n|--adjustment)$"
            valued["timeout"] = "^(-[fpv]*[ks]|--kill-after|--signal)$"
            valued["stdbuf"] = "^(-[ioe]|--(input|output|error))$"
            valued["env"] = "^(-[i0v]*[uCSa]|--(unset|chdir|split-string|argv0))$"
            valued["sudo"] = "^(-[ABbEHhiKklnoPSsVv]*[ugCDRhprtTUac]|--(user|group|close-from|chdir|chroot|host|prompt|role|type|command-timeout|other-user))$"
            valued["xargs"] = "^(-[0oprtix]*[adEILnPsSJ]|--(arg-file|delimiter|eof|replace|max-lines|max-args|max-procs|max-chars|process-slot-var))$"
        }
        { sub(/\r$/, ""); L[NR] = $0 }
        END {
            N = top = NR
            seek(1, 1)
            commands("", 0)
        }
    ' < "$1"
}

# Print how the shell script in a file uses commands, one "<kind> <name>" per line:
#   function            it defines a function of this name
#   call, guarded       it runs the command; guarded only where a check has found it
#   external            the command builtin bypasses shell functions
#   optional, required  it checks for the command; without a required one it stops
# A positive probe ID means this branch needs the probe to succeed. A negative
# ID identifies a probe whose failure leads into the branch. Failed probes joined
# by a comma come from one condition, where any one of them failing is enough;
# separate entries must all have failed. An anyof line lists, for one failing exit,
# the tools of each such entry joined by commas: the caller, which knows the packages,
# can tell alternatives that all come from one package.
_shell_command_usage() {
    _shell_scan "$1" | LC_ALL=C awk '
        function command_name(word) {
            sub(/^\/(usr\/)?s?bin\//, "", word)
            return word ~ /^[A-Za-z0-9._+][A-Za-z0-9._+-]*$/ ? word : ""
        }
        # Return the literal names tested by command -v/-V, type, hash or which.
        function probe_args(name,    i, query, names) {
            i = 2
            if ($1 == "command") {
                while ($i ~ /^-[pvV]+$/) {
                    if ($i ~ /[vV]/) query = 1
                    i++
                }
                if ($i == "--") i++
                return query && command_name($i) ? $i : ""
            }
            if ($1 == "type") while ($i ~ /^-[afptP]+$/) i++
            else if ($1 != "hash" && name != "which") return ""
            for (; i <= NF && command_name($i) != ""; i++)
                names = names (names ? " " : "") $i
            return names
        }
        function context() {
            if (op[depth] == "&&") return enter(yes[depth])
            if (op[depth] == "||") return enter(no[depth])
            return branch[depth]
        }
        # The facts of a branch taken when a condition gives these facts, its failed probes as one
        # entry. Earlier failed probes count on only if the condition failed on a tool, too: a tool
        # that was found, or another command, decides for a reason of its own.
        function enter(facts,    failed) {
            failed = signed_ids(facts, -1)
            gsub(/ +/, ",", failed)
            sub(/^,/, " ", failed)
            return (failed == "" ? signed_ids(branch[depth], 1) : branch[depth]) signed_ids(facts, 1) failed
        }
        # Record the tools whose absence alone reaches a failing exit: those named in
        # every failed condition. Alternatives tried in turn share no tool, but may
        # share a package, so print the conditions as well.
        function require_failed(facts,    n, i, j, k, m, id, tool, conditions, ids, words, used, latest, hits, total, row) {
            n = split(facts, conditions)
            for (i = 1; i <= n; i++) {
                if (conditions[i] + 0 >= 0) continue
                total++
                row = row " "
                m = split(conditions[i], ids, ",")
                for (j = 1; j <= m; j++) {
                    used[-ids[j]] = 1
                    for (k = split(probes[-ids[j]], words); k > 0; k--) {
                        tool = command_name(words[k])
                        row = row (row ~ / $/ ? "" : ",") words[k]
                        if (latest[tool] != total) { latest[tool] = total; hits[tool]++ }
                    }
                }
            }
            for (id in used)
                for (k = split(probes[id], words); k > 0; k--)
                    if (hits[command_name(words[k])] == total) required[id, words[k]] = 1
            if (total > 1) print "anyof" row
        }
        function set_status(on_success, on_failure) {
            success[depth] = on_success
            failure[depth] = on_failure
            pending[depth] = 1
            known[depth] = 0
        }
        # Probe IDs present in both lists.
        function intersect(a, b,    n, i, w, have, kept) {
            n = split(b, w)
            for (i = 1; i <= n; i++) have[w[i]] = 1
            n = split(a, w)
            for (i = 1; i <= n; i++)
                if (w[i] in have) kept = kept " " w[i]
            return kept
        }
        function add_facts(facts,    n, i, w, have, current) {
            n = split(branch[depth], w)
            for (i = 1; i <= n; i++) have[w[i]] = 1
            n = split(facts, w)
            for (i = 1; i <= n; i++)
                if (!(w[i] in have)) { have[w[i]] = 1; current = current " " w[i] }
            branch[depth] = branch[depth] current
        }
        function in_function(    d) {
            for (d = depth; d > 0; d--)
                if (body[d]) return 1
            return 0
        }
        # A bare exit or return inherits the last status. It is known to be
        # zero only after && or after a plain : or true that is not on the
        # right of && (x || true always leaves zero).
        function exit_fails() {
            if (NF > 1) return $2 !~ /^0+$/
            if (piped[depth] || op[depth] == "||") return 1
            if (op[depth] == "&&") return 0
            return !known[depth]
        }
        # A group or if just ended at this depth: code after it runs only on the paths that
        # continue. A function body has not run yet, and a pipeline stage is a subshell.
        function leave(facts, ends) {
            if (body[depth + 1] || piped[depth]) return
            if (op[depth] == "") {
                after[depth] = facts
                ending[depth] = ends
            } else if (ends) cond_end[depth] = 1
        }
        # An exit, an exec, or a return inside a function ends this branch; in a pipeline stage it
        # ends only that subshell.
        function end_branch() {
            if (piped[depth]) return
            if (op[depth] == "") ending[depth] = 1
            else cond_end[depth] = 1
        }
        function commit() {
            add_facts(after[depth])
            if (ending[depth]) dead[depth] = 1
            # A || exit continues only when the left side passed, a && exit only when it failed.
            if (cond_end[depth])
                add_facts(signed_ids(op[depth] == "||" ? yes[depth] : no[depth], 1))
            after[depth] = ""
            ending[depth] = cond_end[depth] = piped[depth] = 0
        }
        # Remember the facts of an if arm that reaches its fi. Only probes every
        # continuing arm shares hold after fi.
        function close_arm() {
            finish()
            if (dead[depth]) return
            carry[depth] = arms[depth] ? intersect(carry[depth], signed_ids(branch[depth], 1)) : signed_ids(branch[depth], 1)
            arms[depth]++
        }
        function signed_ids(facts, sign,    n, ids, i, kept) {
            n = split(facts, ids)
            for (i = 1; i <= n; i++)
                if (sign * ids[i] > 0) kept = kept " " ids[i]
            return kept
        }
        # All words of a wrapped command or pipeline share the same branch.
        # Its final command supplies the status at the next list separator.
        function finish(    passed, failed, sign) {
            commit()
            if (!pending[depth]) return
            passed = negated[depth] ? failure[depth] : success[depth]
            failed = negated[depth] ? success[depth] : failure[depth]
            if (op[depth] == "&&" || op[depth] == "||") {
                # Both sides must pass an AND or fail an OR. Missing a tool
                # can alone fail an AND or satisfy a negated check in an OR.
                sign = (op[depth] == "&&" ? 1 : -1)
                passed = signed_ids(yes[depth] " " passed, sign)
                failed = signed_ids(no[depth] " " failed, -sign)
            }
            yes[depth] = passed
            no[depth] = failed
            pending[depth] = negated[depth] = 0
            op[depth] = ""
        }
        function push(kind, facts) {
            depth++
            block[depth] = kind
            body[depth] = opens_body
            # A function runs later, for a reason of its own.
            branch[depth] = opens_body ? signed_ids(facts, 1) : facts
            yes[depth] = no[depth] = op[depth] = ""
            pending[depth] = negated[depth] = 0
            after[depth] = carry[depth] = ""
            dead[depth] = ending[depth] = cond_end[depth] = piped[depth] = known[depth] = 0
            arms[depth] = has_else[depth] = 0
        }
        # x=$(command -v jq) and [ -x "$(command -v jq)" ] have the facts of the check inside.
        function inherit_status(    text, swap) {
            text = $0
            swap = gsub(/ (!|-z)/, "", text) % 2
            if (text !~ /^(=|(\[\[?|test)( -[nx])? \$( \]\]?)?)$/) set_status("", "")
            else if (swap) set_status(inner_no, inner_yes)
            else set_status(inner_yes, inner_no)
        }
        BEGIN { depth = 0 }
        # Nothing runs after an unconditional exit; the text there may not even be shell.
        depth == 0 && dead[0] && op[0] == "" { next }
        # A wrapper word stands alone on the line before the command it runs, and the
        # substitution in a command ends on the line before it.
        { was_wrapped = wrapped; was_inner = inner; wrapped = inner = 0 }
        # A function body is the next group or compound command after its header.
        $0 != ";" { opens_body = body_next; body_next = 0 }
        $0 == ";" { finish(); next }
        $0 == "&&" || $0 == "||" {
            if (op[depth] == "") { before[depth] = branch[depth]; was_dead[depth] = dead[depth] }
            finish()
            op[depth] = $0
            next
        }
        # The whole list before it ran in a subshell and leaves zero.
        $0 == "&" {
            after[depth] = ""
            ending[depth] = cond_end[depth] = 0
            if (op[depth] != "") { branch[depth] = before[depth]; dead[depth] = was_dead[depth] }
            finish()
            known[depth] = 1
            next
        }
        $0 == "|" {
            # Every stage of a pipeline runs in a subshell and its status is unknown.
            pending[depth] = known[depth] = ending[depth] = cond_end[depth] = 0
            after[depth] = ""
            piped[depth] = 1
            next
        }
        $0 == "!" { negated[depth] = !negated[depth]; next }
        $1 == "function" {
            if (!($2 in defined)) print
            defined[$2] = body_next = 1
            set_status("", "")
            next
        }
        $0 == "case" { push("case", signed_ids(context(), 1)); otherwise[depth] = branch[depth]; next }
        # The next arm starts with what held before the case.
        $0 == ";;" {
            finish()
            branch[depth] = otherwise[depth]
            yes[depth] = no[depth] = ""
            dead[depth] = known[depth] = 0
            next
        }
        $0 == "esac" {
            if (block[depth] == "case") {
                finish()
                depth--
            }
            set_status("", "")
            next
        }
        $0 == "exec" { end_branch(); next }
        $0 == "{" || $0 == "(" || $0 == "if" || $0 == "while" || $0 == "until" || $0 == "for" || $0 == "select" { push($0, context()); next }
        $0 == "$(" {
            if (!pending[depth]) set_status("", "")
            push("substitution", context())
            next
        }
        $0 == "then" || $0 == "do" {
            finish()
            otherwise[depth] = enter(block[depth] == "until" ? yes[depth] : no[depth])
            branch[depth] = enter(block[depth] == "until" ? no[depth] : yes[depth])
            yes[depth] = no[depth] = ""
            dead[depth] = known[depth] = 0
            next
        }
        $0 == "else" || $0 == "elif" {
            if (block[depth] == "if") {
                close_arm()
                if ($0 == "else") has_else[depth] = 1
            }
            branch[depth] = otherwise[depth]
            yes[depth] = no[depth] = ""
            dead[depth] = known[depth] = 0
            next
        }
        $0 == "fi" && block[depth] == "if" {
            close_arm()
            # Without else, a false condition skips every arm and continues.
            if (!has_else[depth]) {
                carry[depth] = arms[depth] ? intersect(carry[depth], signed_ids(otherwise[depth], 1)) : signed_ids(otherwise[depth], 1)
                arms[depth]++
            }
            depth--
            leave(arms[depth + 1] ? carry[depth + 1] : "", !arms[depth + 1])
            set_status("", "")
            next
        }
        $0 == "fi" || $0 == "done" {
            if (depth > 0) depth--
            set_status("", "")
            next
        }
        $0 == "}" {
            if (block[depth] == "substitution") {
                finish()
                inner = 1
                inner_yes = yes[depth]
                inner_no = no[depth]
                depth--
            } else if (block[depth] == "{" || block[depth] == "(") {
                finish()
                depth--
                # A { } group runs in this shell; a ( ) subshell keeps its exits.
                if (block[depth + 1] == "{") leave(signed_ids(branch[depth + 1], 1), dead[depth + 1])
                set_status(yes[depth + 1], no[depth + 1])
            }
            next
        }
        {
            external = sub(/^command -- /, "")
            name = command_name($1)
            guarded = 0
            facts = context()
            count = split(facts, ids)
            for (i = 1; i <= count; i++)
                if ((ids[i], name) in tested) guarded = 1
            if (($1 == "exit" || $1 == "return") && exit_fails()) require_failed(facts)
            if (name != "") print (guarded ? "guarded" : external ? "external" : "call"), $1
            if (($1 == "exit" || $1 == "return" && in_function()) && !was_wrapped) end_branch()

            args = probe_args(name)
            if (args != "") {
                probes[++last] = args
                count = split(args, words)
                for (i = 1; i <= count; i++) tested[last, command_name(words[i])] = 1
                set_status(last, -last)
            } else if (was_inner) inherit_status()
            else set_status("", "")
            if (NF == 1 && name ~ /^(nohup|nice|timeout|sudo|env|stdbuf|xargs)$/) wrapped = 1
            # A plain : or true always succeeds; a wrapper or pipeline may not.
            # On the right of && it may not run, so a failing left side keeps its status.
            known[depth] = ($1 == ":" || name == "true") && op[depth] != "&&" && !was_wrapped && !piped[depth] && !negated[depth]
        }
        END {
            for (id = 1; id <= last; id++) {
                count = split(probes[id], words)
                for (i = 1; i <= count; i++)
                    print ((id, words[i]) in required ? "required" : "optional"), words[i]
            }
        }
    '
}
