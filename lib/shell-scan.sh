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

_is_shell_keyword() {
    case "$1" in
        if|then|else|elif|fi|for|while|until|do|done|case|"esac"|in|function|select|time|coproc|!|"{"|"}")
            return 0
            ;;
    esac
    return 1
}

# True when a variable name says it holds sudo, doas or the like. Such a variable
# may be empty, and the word after it is the command.
_shell_is_privilege_var() {
    case "${1,,}" in
        *sudo*|*doas*|*pkexec*|run0*|*as_root*|*asroot*|*elevate*|priv|priv_*) return 0 ;;
    esac
    return 1
}

# Classify the ${...} that starts a word: 2 names a privilege variable, 3 expands to
# several words ("${opts[@]}"), 1 is any other. Usage: _shell_expansion_kind <text> <result>
_shell_expansion_kind() {
    local -n _ek_out="$2"
    _ek_out=1
    if [[ "$1" =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*) ]] && _shell_is_privilege_var "${BASH_REMATCH[1]}"; then
        _ek_out=2
    elif [[ "$1" =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*\[@\]|@) ]]; then
        _ek_out=3
    fi
}

_shell_push_frame() {
    local -n _pf_kind="$1" _pf_test="$2" _pf_arith="$3" _pf_depth="$4" _pf_case="$5" _pf_at="$6"
    _pf_kind+=("$7")
    _pf_test+=(0)
    _pf_arith+=(0)
    _pf_depth+=("$8")
    _pf_case+=(0)
    _pf_at+=("$9")
}

_shell_pop_frame() {
    # shellcheck disable=SC2034 # nameref array elements popped via unset -v
    local -n _pp_kind="$1" _pp_test="$2" _pp_arith="$3" _pp_depth="$4" _pp_case="$5" _pp_at="$6"
    unset -v '_pp_kind[-1]' '_pp_test[-1]' '_pp_arith[-1]' '_pp_depth[-1]' '_pp_case[-1]' '_pp_at[-1]'
}

_shell_refresh_case_pattern() {
    # shellcheck disable=SC2034 # _rcp_src/_rcp_pending/_rcp_depth/_rcp_arm nameref-accessed by _shell_apply_case
    local _rcp_src="$1" _rcp_depth="$4" _rcp_pending=0 _rcp_arm="$5"
    local -n _rcp_dst="$2"
    local -n _rcp_in_pat="$3"
    local -n _rcp_out_depth="$6"
    local -n _rcp_out_arm="$7"
    _shell_apply_case _rcp_src _rcp_dst _rcp_depth _rcp_pending _rcp_arm
    _rcp_in_pat=$(( _rcp_depth > 0 && _rcp_arm ))
    _rcp_out_depth=$_rcp_depth
    _rcp_out_arm=$_rcp_arm
}

# Text of one source line that is outside quotes. A single quote that stays open
# across lines hides the following lines: an embedded awk program is not a
# command list. Single-quote parity ignores double-quoted text and a
# backslash-escaped quote. $(...) stays visible in or out of double quotes, and
# backticks inside double quotes stay visible: those commands run. Quotes in the
# body use the same rules, and a double-quoted opener resumes at its closer.
# A word that is only a variable expansion becomes ASCII GS where its text is hidden,
# so its argument does not move into command position; a privilege variable leaves nothing.
# GS and @ stand for one that expands to several words, such as the options of a wrapper.
_shell_visible_line() {
    local LC_ALL=C
    local -n _sq=$1
    local -n _dq=$2
    local -n _vis=$3
    # Parallel stacks: p is a $(...) opened in double quotes, u an unquoted substitution,
    # b is a backtick one in double quotes, v outside them, s a plain subshell,
    # a is arithmetic opened in double quotes, e a ${...} opened in them, x an unquoted ${...}.
    # _sub_case counts open `case` blocks; only a case or esac in command
    # position changes it.
    # _sub_at is 1 when the next word there is a command. For e and x it is the
    # _shell_expansion_kind of an expansion that starts a word, else 0.
    # _sub_cont is 1 when a trailing backslash joins this line to the next.
    local -n _kind=$4
    local -n _depth=$5
    local -n _sub_case=$6
    local -n _sub_at=$7
    local -n _sub_cont=$8
    local line="$9"
    # Test and arithmetic state have a base frame and one entry per substitution or subshell.
    local -n _test=${10}
    local -n _arith=${11}
    local -a _frame_refs=("$4" "${10}" "${11}" "$5" "$6" "$7")
    local in_pattern=$(( ${12} > 0 && ${13} ))
    local -n _heredoc_line=${14}
    local group_end="${15:-;}"
    _heredoc_line="$line"
    local pattern_src pattern_dst pattern_depth pattern_arm
    local i c out="" esc=0 run
    local len=${#line}
    local case_subshell
    local subshell_open='(^|;|\|\||\||&&|\(|!|\{)[[:space:]]*((if|elif|while|until|then|else|do)[[:space:]]+)?(![[:space:]]+)?$'
    local test_open='(^|[;&|(){!`])[[:space:]]*((if|elif|while|until|then|else|do)[[:space:]]+)*(![[:space:]]+)?$'
    local pattern_close='\)[[:space:]]*$'
    local case_subshell_open='(^|;|[[:space:]]in)[[:space:]]*$'
    local quoted_path="^(['\"])(/[A-Za-z0-9._+/-]+)\\1([[:space:];|&()<>\`]|$)"
    local word_start='[[:space:];|&()`]' word_end='([[:space:];|&)<>`]|$)'
    local special='[][\\"$`();&|<>#'"'"']'
    local lone_var="^(\"?)\\\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*])\\1$word_end"
    local at
    # A newline separates commands inside $(...). A continued line does not.
    if (( ! _sq && ! _dq && ! _sub_cont && ${#_kind[@]} )); then
        if [[ "${_kind[-1]}" == p || "${_kind[-1]}" == u || "${_kind[-1]}" == s ]]; then
            _sub_at[-1]=1
        fi
    fi
    for (( i=0; i<len; i++ )); do
        c="${line:i:1}"
        if (( esc )); then
            esc=0
            if (( ! _sq && ! _dq )); then
                out+="$c"
            fi
            continue
        fi
        if (( _sq )); then
            # Inside single quotes a backslash is literal; only ' ends the string.
            # Inside $'...' (_sq=2) a backslash escapes the next character, \' included.
            if (( _sq == 2 )) && [[ "$c" == "\\" ]]; then
                i=$((i + 1))
            elif [[ "$c" == "'" ]]; then
                _sq=0
            else
                run="${line:i+1}"
                run="${run%%[\\\']*}"
                i=$((i + ${#run}))
            fi
            continue
        fi
        # shellcheck disable=SC2016 # literal $(( text
        if [[ "${line:i:3}" == '$((' ]]; then
            if (( _dq )); then
                _shell_push_frame "${_frame_refs[@]}" a 0 0
                _dq=0
            fi
            _arith[-1]=$((_arith[-1] + 2))
            out+=' '
            i=$((i + 2))
            continue
        fi
        if (( _dq )); then
            if [[ "$c" == "\\" ]]; then
                esc=1
                continue
            fi
            if [[ "$c" == '"' ]]; then
                _dq=0
                continue
            fi
            if [[ "$c" == '$' && "${line:i+1:1}" == '(' ]]; then
                out+="\$("
                i=$((i + 1))
                _shell_push_frame "${_frame_refs[@]}" p 1 1
                _dq=0
            elif [[ "$c" == '`' ]]; then
                out+='`'
                _shell_push_frame "${_frame_refs[@]}" b 0 0
                _dq=0
            elif [[ "$c" == '$' && "${line:i+1:1}" == '{' ]]; then
                # "${var//"'"/}": quotes inside the expansion pair up on their own.
                at=0
                # Only an expansion right after an opening quote at a word start can be a whole word.
                if (( i > 0 && ! _arith[-1] )) && [[ "${line:i-1:1}" == '"' ]] \
                    && { (( i == 1 )) || [[ "${line:i-2:1}" =~ $word_start ]]; } \
                    && { (( ! ${#_kind[@]} )) || [[ "${_kind[-1]}" != [ex] ]]; }; then
                    _shell_expansion_kind "${line:i}" at
                fi
                i=$((i + 1))
                _shell_push_frame "${_frame_refs[@]}" e 1 "$at"
                _dq=0
            else
                run="${line:i+1}"
                run="${run%%[\\\"\$\`]*}"
                i=$((i + ${#run}))
            fi
            continue
        fi
        # Copy text without a special character whole. A word in command position or in a case
        # pattern can be a case or esac, and the text of an e or x frame is data.
        # shellcheck disable=SC2053,SC2295 # special is a bracket pattern
        if [[ "$c" != $special ]] && (( ! _arith[-1] && ! in_pattern )) \
            && { (( ! ${#_kind[@]} )) || [[ "${_kind[-1]}" != [ex] && "${_sub_at[-1]}" != 1 ]]; }; then
            run="${line:i}"
            run="${run%%$special*}"
            out+="$run"
            i=$((i + ${#run} - 1))
            continue
        fi
        # Inside an e or x frame the text is data: a " opens a nested string and ${ nests.
        # In e, opened in double quotes, a ' is literal and the closing } resumes the
        # quotes; in x a ' quotes. $( and backticks fall through and still run.
        # shellcheck disable=SC2016 # literal $( text
        if (( ${#_kind[@]} && ! _arith[-1] )) && [[ "${_kind[-1]}" == [ex] ]] \
            && [[ "$c" != '`' && "${line:i:2}" != '$(' ]]; then
            if [[ "$c" == "\\" ]]; then
                i=$((i + 1))
                # At the end of the line it joins the next one.
                (( i < len )) || esc=1
            elif [[ "$c" == '"' ]]; then
                _dq=1
            elif [[ "$c" == "'" && "${_kind[-1]}" == x ]]; then
                _sq=1
                # $'...' lets a backslash escape the closing quote.
                if (( i > 0 )) && [[ "${line:i-1:1}" == '$' ]]; then
                    _sq=2
                fi
            elif [[ "$c" == '$' && "${line:i+1:1}" == '{' ]]; then
                _depth[-1]=$((_depth[-1] + 1))
                i=$((i + 1))
            elif [[ "$c" == '}' ]]; then
                _depth[-1]=$((_depth[-1] - 1))
                if (( ! _depth[-1] )); then
                    at="${_sub_at[-1]}"
                    if [[ "${_kind[-1]}" == e ]]; then
                        _dq=1
                        [[ "${line:i+1}" =~ ^\"$word_end ]] || at=0
                    elif (( at )) && ! [[ "${line:i+1}" =~ ^$word_end ]]; then
                        # Part of a longer word: ${prefix}gcc is not gcc.
                        out+="\${}"
                        at=0
                    fi
                    # Marked at the end, so that it also covers a $(...) inside the expansion.
                    case "$at" in
                        1) out+=$'\035' ;;
                        3) out+=$'\035@' ;;
                    esac
                    _shell_pop_frame "${_frame_refs[@]}"
                fi
            else
                run="${line:i+1}"
                run="${run%%[\\\"\'\$\`\}]*}"
                i=$((i + ${#run}))
            fi
            continue
        fi
        # An unquoted ${...} is data too: the "(" in ${x#*(} opens nothing.
        if [[ "$c" == '$' && "${line:i+1:1}" == '{' ]]; then
            at=0
            if (( ! _arith[-1] )); then
                (( ${#_kind[@]} )) && _sub_at[-1]=0
                if (( i == 0 )) || [[ "${line:i-1:1}" =~ $word_start ]]; then
                    _shell_expansion_kind "${line:i}" at
                else
                    out+="\${}"
                fi
            fi
            i=$((i + 1))
            _shell_push_frame "${_frame_refs[@]}" x 1 "$at"
            continue
        fi
        if (( _arith[-1] > 0 )); then
            if [[ "$c" == '#' ]] && { (( i == 0 )) || [[ "${line:i-1:1}" == [[:space:]] ]]; }; then
                break
            fi
            # Keep raw delimiter quoting, but hide arithmetic operators from heredoc scanning.
            if [[ "$c" == '<' ]]; then
                _heredoc_line="${_heredoc_line:0:i} ${_heredoc_line:i+1}"
            fi
            case "$c" in
                '(') _arith[-1]=$((_arith[-1] + 1)) ;;
                ')')
                    _arith[-1]=$((_arith[-1] - 1))
                    if (( ! _arith[-1] && ${#_kind[@]} )) && [[ "${_kind[-1]}" == a ]]; then
                        _shell_pop_frame "${_frame_refs[@]}"
                        _dq=1
                    fi
                    ;;
            esac
            # shellcheck disable=SC2016 # literal $( text
            if [[ "$c" != '`' && "${line:i:2}" != '$(' ]]; then
                out+=' '
                continue
            fi
        elif [[ "${line:i:2}" == '((' ]] && (( ! _test[-1] )); then
            _arith[-1]=2
            out+=' '
            i=$((i + 1))
            continue
        fi
        # Only a [[ command word opens a test: ${x//[[:space:]]/} and a [[:digit:]]) case
        # pattern are brackets, and their ]] never closes a test.
        if [[ "${line:i:2}" == '[[' ]] \
            && { (( i + 2 == len )) || [[ "${line:i+2:1}" == [[:space:]] ]]; } \
            && [[ "${line:0:i}" =~ $test_open ]]; then
            _test[-1]=1
        elif [[ "${line:i:2}" == ']]' ]] \
            && { (( i == 0 )) || [[ "${line:i-1:1}" == [[:space:]] ]]; }; then
            _test[-1]=0
        fi
        if (( _test[-1] )); then
            case "$c" in
                '|'|'('|')') out+=" "; continue ;;
            esac
        fi
        if [[ "${line:i:2}" == ';;' || "${line:i:2}" == ';&' ]] \
            || { (( in_pattern )) \
                && [[ "${line:i:4}" == 'esac' && "${line:i+4:1}" != [A-Za-z0-9_] ]] \
                && [[ "${line:0:i}" =~ $subshell_open ]]; }; then
            pattern_src="$out"
            # Include the terminator itself: after ;; a pattern follows, after esac an arm body may.
            if [[ "${line:i:4}" == 'esac' ]]; then
                pattern_src+='esac'
            else
                # A space keeps a ";" already in the text (a closed substitution) from merging into ";;;".
                pattern_src+=" ${line:i:2}"
            fi
            _shell_refresh_case_pattern "$pattern_src" pattern_dst in_pattern "${12}" "${13}" pattern_depth pattern_arm
        fi
        case_subshell=0
        if [[ "$c" == '(' && "$out" =~ $pattern_close ]]; then
            _shell_refresh_case_pattern "$out" pattern_dst in_pattern "${12}" "${13}" pattern_depth pattern_arm
            if (( pattern_depth > 0 && ! pattern_arm )) && [[ "$pattern_dst" =~ $case_subshell_open ]]; then
                case_subshell=1
            fi
        fi
        # Only command-position parentheses are subshells; array and test data stay literal.
        if [[ "$c" == '(' && "${line:i+1:1}" != '(' ]] \
            && { (( i == 0 )) || [[ "${line:i-1:1}" != '(' ]]; } \
            && (( ! _test[-1] && ! _arith[-1] && ! in_pattern )) \
            && { (( case_subshell )) || [[ "${line:0:i}" =~ $subshell_open ]]; }; then
            _shell_push_frame "${_frame_refs[@]}" s 1 1
            # Separate a same-line arm body from its case header.
            (( case_subshell )) && out+=';'
            out+="$c"
            continue
        fi
        [[ "$c" == ')' ]] && in_pattern=0
        if (( ${#_kind[@]} )); then
            if [[ "${_kind[-1]}" == p || "${_kind[-1]}" == u || "${_kind[-1]}" == s ]]; then
                # Command position: right after $(, or after ; && || | ( or a
                # newline, with only spaces between. An argument is not a command.
                # shortcut: case after if/then/else/do/{, an assignment prefix, or a
                # pattern ")" is not counted; upgrade when that command is a real dependency.
                if [[ "$c" == [[:space:]] ]]; then
                    :
                elif [[ "$c" == ';' || "$c" == '|' || "$c" == '(' ]]; then
                    _sub_at[-1]=1
                elif [[ "$c" == '&' && "${line:i+1:1}" == '&' ]]; then
                    _sub_at[-1]=1
                elif (( i > 0 )) && [[ "$c" == '&' && "${line:i-1:1}" == '&' ]]; then
                    _sub_at[-1]=1
                elif [[ "$c" == "\\" ]] && (( i + 1 == len )); then
                    :
                else
                    if (( _sub_at[-1] == 1 )) \
                        && { (( i == 0 )) || [[ "${line:i-1:1}" != [A-Za-z0-9_] ]]; } \
                        && { (( i + 4 == len )) || [[ "${line:i+4:1}" != [A-Za-z0-9_] ]]; }; then
                        if [[ "${line:i:4}" == "case" ]]; then
                            _sub_case[-1]=$((_sub_case[-1] + 1))
                        elif [[ "${line:i:4}" == "esac" ]] && (( _sub_case[-1] > 0 )); then
                            _sub_case[-1]=$((_sub_case[-1] - 1))
                        fi
                    fi
                    _sub_at[-1]=0
                fi
                if [[ "$c" == '(' ]]; then
                    if (( _sub_case[-1] == 0 )); then
                        _depth[-1]=$((_depth[-1] + 1))
                    fi
                    out+="$c"
                    continue
                fi
                if [[ "$c" == ')' ]]; then
                    if (( _sub_case[-1] > 0 )); then
                        out+="$c"
                        continue
                    fi
                    _depth[-1]=$((_depth[-1] - 1))
                    if (( _depth[-1] == 0 )); then
                        # p resumes the double quotes it suspended; u stays outside them.
                        if [[ "${_kind[-1]}" == p ]]; then
                            _dq=1
                        fi
                        _shell_pop_frame "${_frame_refs[@]}"
                        # Ends the body's segment: x"$(date)" jq runs jq, not date jq.
                        out+="$group_end"
                    else
                        # Keep inner parentheses visible so multi-line array literals can end.
                        out+="$c"
                    fi
                    continue
                fi
            elif [[ ( "${_kind[-1]}" == b || "${_kind[-1]}" == v ) && "$c" == '`' ]]; then
                [[ "${_kind[-1]}" == b ]] && _dq=1
                _shell_pop_frame "${_frame_refs[@]}"
                out+="$group_end"
                continue
            fi
        fi
        if [[ "$c" == "\\" ]]; then
            esc=1
            out+="$c"
            continue
        fi
        # Keep a whole quoted path as one literal word, including in command position.
        if [[ ( "$c" == "'" || "$c" == '"' ) && "${line:i+1:1}" == / && "${line:i}" =~ $quoted_path ]]; then
            out+="${BASH_REMATCH[2]}"
            i=$((i + ${#BASH_REMATCH[2]} + 1))
            continue
        fi
        if [[ "$c" == '"' || "$c" == '$' ]] && { (( i == 0 )) || [[ "${line:i-1:1}" =~ $word_start ]]; } \
            && [[ "${line:i}" =~ $lone_var ]]; then
            at=$((2 * ${#BASH_REMATCH[1]} + ${#BASH_REMATCH[2]}))
            if _shell_is_privilege_var "${BASH_REMATCH[2]}"; then
                i=$((i + at))
                continue
            elif [[ "$c" == '"' ]]; then
                out+=$'\035'
                [[ "${BASH_REMATCH[2]}" == @ ]] && out+=@
                i=$((i + at))
                continue
            fi
        fi
        if [[ "$c" == "'" ]]; then
            _sq=1
            continue
        fi
        # $'...' is ANSI-C quoting: _sq=2 lets a backslash escape the closing quote.
        if [[ "$c" == '$' && "${line:i+1:1}" == "'" ]]; then
            _sq=2
            i=$((i + 1))
            continue
        fi
        if [[ "$c" == '"' ]]; then
            _dq=1
            continue
        fi
        # A comment starts only at a word start: $((10#x)) and a#b are not comments.
        if [[ "$c" == '#' ]] && { (( i == 0 )) || [[ "${line:i-1:1}" == [[:space:]\;\&\|\(] ]]; }; then
            break
        fi
        if [[ "$c" == '`' ]]; then
            out+="$c"
            _shell_push_frame "${_frame_refs[@]}" v 0 0
            continue
        fi
        # Process substitutions use $( as a segment opener; each opener gets a frame.
        if [[ "${line:i+1:1}" == '(' ]] \
            && { [[ "$c" == '$' ]] \
                || { [[ "$c" == '<' || "$c" == '>' ]] && (( ! _arith[-1] && ! in_pattern )); }; }; then
            out+="\$("
            i=$((i + 1))
            _shell_push_frame "${_frame_refs[@]}" u 1 1
            continue
        fi
        out+="$c"
    done
    if (( esc && ! _sq && ! _dq )); then
        _sub_cont=1
    else
        _sub_cont=0
    fi
    _vis="$out"
}

# Drop one leading case pattern from a visible line, or return the line unchanged
# when it is a command. The first ')' ends the pattern. A ')' inside quotes, $(...)
# or $((...)) does not. _shell_visible_line already rewrites the closing ')' of
# $(...) to ';'.
# shortcut: that ';' also ends the substitution, so a ';' inside $(...) does too;
# upgrade if a case pattern contains a semicolon inside $(...).
_shell_without_case_pattern() {
    local s="$1"
    local i=0 j c
    local len=${#s}
    local sub=0 sq=0 dq=0
    while (( i < len )) && [[ "${s:i:1}" == [[:space:]] ]]; do
        i=$((i + 1))
    done
    if (( i >= len )); then
        printf '%s' "$s"
        return 0
    fi
    j=$i
    if [[ "${s:j:1}" == '(' ]]; then
        j=$((j + 1))
    fi
    while (( j < len )); do
        c="${s:j:1}"
        if (( sq )); then
            [[ "$c" == "'" ]] && sq=0
            j=$((j + 1))
            continue
        fi
        if (( dq )); then
            [[ "$c" == '"' ]] && dq=0
            j=$((j + 1))
            continue
        fi
        if (( sub > 0 )); then
            if [[ "$c" == '(' ]]; then
                sub=$((sub + 1))
            elif [[ "$c" == ')' ]]; then
                sub=$((sub - 1))
            elif [[ "$c" == ';' ]]; then
                sub=0
            fi
            j=$((j + 1))
            continue
        fi
        if [[ "$c" == '$' && "${s:j+1:1}" == '(' ]]; then
            sub=$((sub + 1))
            j=$((j + 2))
            continue
        fi
        if [[ "$c" == "'" ]]; then
            sq=1
            j=$((j + 1))
            continue
        fi
        if [[ "$c" == '"' ]]; then
            dq=1
            j=$((j + 1))
            continue
        fi
        # ';;' before ')' is the next arm, not part of a leading pattern.
        if [[ "$c" == ';' && "${s:j+1:1}" == ';' ]]; then
            printf '%s' "$s"
            return 0
        fi
        if [[ "$c" == ')' ]]; then
            printf '%s' "${s:j+1}"
            return 0
        fi
        j=$((j + 1))
    done
    printf '%s' "$s"
}

# Word-bounded case/in/esac on one visible line. Patterns are removed; the
# commands after ')' stay. case_depth counts bodies opened by in, and case_arm
# marks where the next arm pattern may start (after in or ;;, ;&, ;;&).
# Called in the current shell: a command substitution would drop the depth.
_shell_apply_case() {
    local -n _src=$1
    local -n _dst=$2
    local -n _case_depth=$3
    local -n _pending=$4
    local -n _arm=$5
    local out="" rest word next
    # Most lines hold nothing to count or rewrite.
    if (( ! _pending && ! (_case_depth && _arm) )) && [[ ! "$_src" =~ case|esac|\;[\;\&] ]]; then
        _dst="$_src"
        return
    fi
    rest="$_src"
    while [[ -n "$rest" ]]; do
        if [[ "$rest" == [[:space:]]* ]]; then
            out+="${rest:0:1}"
            rest="${rest:1}"
            continue
        fi
        if (( _case_depth > 0 && _arm )) && [[ "$rest" != 'esac'* || "${rest:4:1}" == [A-Za-z0-9_] ]]; then
            next="$(_shell_without_case_pattern "$rest")"
            if [[ "$next" != "$rest" ]]; then
                _arm=0
                rest="$next"
                continue
            fi
        fi
        if [[ "$rest" == ';;&'* ]]; then
            out+=";;"
            rest="${rest:3}"
            (( _case_depth > 0 )) && _arm=1
            continue
        fi
        if [[ "$rest" == ';;'* || "$rest" == ';&'* ]]; then
            out+=";"
            rest="${rest:2}"
            (( _case_depth > 0 )) && _arm=1
            continue
        fi
        if [[ "$rest" != [A-Za-z0-9_]* ]]; then
            _arm=0
            out+="${rest:0:1}"
            rest="${rest:1}"
            continue
        fi
        word="${rest%%[^A-Za-z0-9_]*}"
        _arm=0
        case "$word" in
            case) _pending=$((_pending + 1)) ;;
            in)
                if (( _pending > 0 )); then
                    _pending=$((_pending - 1))
                    _case_depth=$((_case_depth + 1))
                    _arm=1
                fi
                ;;
            "esac")
                if (( _case_depth > 0 )); then
                    _case_depth=$((_case_depth - 1))
                fi
                ;;
        esac
        out+="$word"
        rest="${rest:${#word}}"
    done
    _dst="$out"
}

# Heredoc delimiters opened on this raw line, outside quotes and comments.
# Quote state is the state at the start of the line. <<< is a here-string.
_shell_queue_heredocs() {
    [[ "$1" == *'<<'* ]] || return 0
    local LC_ALL=C
    local line="$1"
    local sq="$2"
    local dq="$3"
    local -n _hd=$4
    local -n _tb=$5
    local i=0 c esc=0 tabs q delim
    local len=${#line}
    # A $( ... ) inside double quotes is a new unquoted command context, so a here-document
    # it starts is real; the quote resumes at its closing ). 1 = reopen the quote, 0 = none.
    local -a subst=()
    while (( i < len )); do
        c="${line:i:1}"
        if (( esc )); then
            esc=0
            i=$((i + 1))
            continue
        fi
        if (( sq )); then
            # sq=2 is $'...', where a backslash escapes the next character.
            if (( sq == 2 )) && [[ "$c" == "\\" ]]; then
                i=$((i + 2))
                continue
            fi
            [[ "$c" == "'" ]] && sq=0
            i=$((i + 1))
            continue
        fi
        if (( dq )); then
            if [[ "$c" == "\\" ]]; then
                esc=1
                i=$((i + 1))
                continue
            fi
            if [[ "$c" == '"' ]]; then
                dq=0
            elif [[ "$c" == '$' && "${line:i+1:1}" == '(' && "${line:i+2:1}" != '(' ]]; then
                subst+=(1)
                dq=0
                i=$((i + 2))
                continue
            elif [[ "$c" == '$' && "${line:i+1:1}" == '{' ]]; then
                subst+=(2)
                dq=0
                i=$((i + 2))
                continue
            fi
            i=$((i + 1))
            continue
        fi
        # Inside ${...} opened in double quotes (2) or nested in one (3), a ' is literal;
        # in an unquoted one (4) it quotes. A " opens a nested string and } closes the expansion.
        if (( ${#subst[@]} )) && (( subst[-1] >= 2 )); then
            if [[ "$c" == "\\" ]]; then
                i=$((i + 2))
                continue
            elif [[ "$c" == '"' ]]; then
                dq=1
            elif [[ "$c" == "'" ]] && (( subst[-1] == 4 )); then
                sq=1
                if (( i > 0 )) && [[ "${line:i-1:1}" == '$' ]]; then
                    sq=2
                fi
            elif [[ "$c" == '}' ]]; then
                (( subst[-1] == 2 )) && dq=1
                unset 'subst[-1]'
            elif [[ "$c" == '$' && "${line:i+1:1}" == '{' ]]; then
                subst+=("$(( subst[-1] == 4 ? 4 : 3 ))")
                i=$((i + 2))
                continue
            elif [[ "$c" == '$' && "${line:i+1:1}" == '(' ]]; then
                subst+=(0)
                i=$((i + 2))
                continue
            fi
            i=$((i + 1))
            continue
        fi
        if [[ "$c" == '$' && "${line:i+1:1}" == '{' ]]; then
            subst+=(4)
            i=$((i + 2))
            continue
        fi
        if (( ${#subst[@]} )); then
            if [[ "$c" == '(' ]]; then
                subst+=(0)
            elif [[ "$c" == ')' ]]; then
                (( subst[-1] )) && dq=1
                unset 'subst[-1]'
            fi
        fi
        if [[ "$c" == "\\" ]]; then
            esc=1
            i=$((i + 1))
            continue
        fi
        if [[ "$c" == "'" ]]; then
            sq=1
            i=$((i + 1))
            continue
        fi
        if [[ "$c" == '$' && "${line:i+1:1}" == "'" ]]; then
            sq=2
            i=$((i + 2))
            continue
        fi
        if [[ "$c" == '"' ]]; then
            dq=1
            i=$((i + 1))
            continue
        fi
        if [[ "$c" == '#' ]]; then
            break
        fi
        if [[ "$c" == '<' && "${line:i+1:1}" == '<' ]]; then
            if [[ "${line:i+2:1}" == '<' ]]; then
                i=$((i + 3))
                continue
            fi
            tabs=0
            q=""
            delim=""
            i=$((i + 2))
            if [[ "${line:i:1}" == '-' ]]; then
                tabs=1
                i=$((i + 1))
            fi
            while (( i < len )) && [[ "${line:i:1}" == [[:space:]] ]]; do
                i=$((i + 1))
            done
            if [[ "${line:i:1}" == "'" || "${line:i:1}" == '"' ]]; then
                q="${line:i:1}"
                i=$((i + 1))
            elif [[ "${line:i:1}" == "\\" ]]; then
                i=$((i + 1))
            fi
            if [[ -n "$q" ]]; then
                while (( i < len )); do
                    c="${line:i:1}"
                    [[ "$c" == "$q" ]] && break
                    delim+="$c"
                    i=$((i + 1))
                done
            else
                while (( i < len )); do
                    c="${line:i:1}"
                    [[ "$c" =~ [A-Za-z0-9_.-] ]] || break
                    delim+="$c"
                    i=$((i + 1))
                done
            fi
            if [[ -n "$q" && "${line:i:1}" == "$q" ]]; then
                i=$((i + 1))
            fi
            if [[ -n "$delim" ]]; then
                _hd+=("$delim")
                _tb+=("$tabs")
            fi
            continue
        fi
        i=$((i + 1))
    done
}

_shell_visible_lines() {
    local LC_ALL=C
    local file="$1"
    # namerefs: _shell_visible_line updates quote and substitution state here.
    # shellcheck disable=SC2034
    local line in_sq=0 in_dq=0 visible heredoc_line
    # shellcheck disable=SC2034
    local -a sub_kind=() sub_depth=() sub_case=() sub_at=() in_test=(0) in_arith=(0)
    # shellcheck disable=SC2034
    local sub_cont=0
    local -a hd_delim=() hd_tabs=()
    # shellcheck disable=SC2034 # namerefs: _shell_apply_case updates them
    local case_depth=0 case_pending=0 case_arm=0
    local sq0 dq0 cmp filtered in_array=0
    local array_open='[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=\([^)]*$'
    while IFS= read -r line || [[ -n "$line" ]]; do
        if (( ${#hd_delim[@]} )); then
            cmp="$line"
            if [[ "${hd_tabs[0]}" == 1 ]]; then
                cmp="${cmp#"${cmp%%[!$'\t']*}"}"
            fi
            if [[ "$cmp" == "${hd_delim[0]}" ]]; then
                if (( ${#hd_delim[@]} > 1 )); then
                    hd_delim=("${hd_delim[@]:1}")
                    hd_tabs=("${hd_tabs[@]:1}")
                else
                    hd_delim=()
                    hd_tabs=()
                fi
            fi
            # shortcut: an unquoted delimiter hides the body whole, so $(...) in it is not a command; upgrade when here-document expansions must be scanned.
            continue
        fi
        sq0=$in_sq
        dq0=$in_dq
        _shell_visible_line in_sq in_dq visible sub_kind sub_depth sub_case sub_at sub_cont "$line" in_test in_arith "$case_depth" "$case_arm" heredoc_line "${2:-;}"
        _shell_apply_case visible filtered case_depth case_pending case_arm
        _shell_queue_heredocs "$heredoc_line" "$sq0" "$dq0" hd_delim hd_tabs
        # Elements of a multi-line array literal are data: `linux gnu unix` is not a command.
        # shortcut: a $(...) element of such an array is hidden too; upgrade if one must be scanned.
        if (( in_array )); then
            [[ "$filtered" == *')'* ]] && in_array=0
            printf '\n'
            continue
        fi
        if [[ "$filtered" =~ $array_open ]]; then
            in_array=1
            filtered="${filtered%"${BASH_REMATCH[0]}"}"
        fi
        if (( sub_cont )); then
            printf '%s' "${filtered%\\}"
        else
            printf '%s\n' "$filtered"
        fi
    done < "$file"
}

# Consume one separate option or positional argument from a segment that starts
# at the space before that argument. A quoted argument was already emptied by
# _shell_visible_line, leaving two adjacent spaces; dropping one space and any
# visible word up to the next space consumes either form.
_shell_skip_arg() {
    local -n _ssa_seg=$1
    if [[ "$_ssa_seg" == [[:space:]]* ]]; then
        _ssa_seg="${_ssa_seg:1}"
        _ssa_seg="${_ssa_seg#"${_ssa_seg%%[[:space:]]*}"}"
    fi
}

# Emit control words separately from the commands they govern. Assignments and
# wrapper options are skipped, and each external wrapper is itself a command.
_shell_command_text() {
    local LC_ALL=C
    local segment="$1" system_bin="$2"
    local word wrapper rest is_query
    local case_subject=$'^\035@?[[:space:]]+(in([[:space:]].*)?)$'
    segment="${segment#"${segment%%[![:space:]]*}"}"
    [[ -z "$segment" ]] && return 0
    while true; do
        if [[ "$segment" =~ ^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+(.+)$ ]]; then
            segment="${BASH_REMATCH[1]}"
            segment="${segment#"${segment%%[![:space:]]*}"}"
            [[ -z "$segment" ]] && return 0
            continue
        fi
        # One "(" opens a subshell (cd dir && tar xf a.tar). "((" stays arithmetic.
        if [[ "$segment" == '('* && "$segment" != '(('* ]]; then
            printf '(\n'
            segment="${segment:1}"
            segment="${segment#"${segment%%[![:space:]]*}"}"
            [[ -z "$segment" ]] && return 0
            continue
        fi
        # A hidden variable word is an unknown command, except as the subject of case.
        if [[ "$segment" =~ $case_subject ]]; then
            segment="${BASH_REMATCH[1]}"
        elif [[ "$segment" == $'\035'* ]]; then
            printf '$\n'
            return 0
        fi
        word="${segment%%[[:space:]]*}"
        # The word after for/select is a loop variable (for file in ...), never a command.
        case "$word" in
            for|select) printf '%s\n' "$word"; return 0 ;;
        esac
        # exec replaces the shell. Skip it and -a NAME, -c, -l, and -- so the next
        # word is the command. A redirection-only exec runs nothing new.
        if [[ "$word" == exec ]]; then
            segment="${segment#"$word"}"
            segment="${segment#"${segment%%[![:space:]]*}"}"
            while [[ -n "$segment" ]]; do
                word="${segment%%[[:space:]]*}"
                case "$word" in
                    -c|-l|-cl|-lc)
                        segment="${segment#"$word"}"
                        segment="${segment#"${segment%%[![:space:]]*}"}"
                        ;;
                    -a)
                        segment="${segment#"$word"}"
                        _shell_skip_arg segment
                        segment="${segment#"${segment%%[![:space:]]*}"}"
                        ;;
                    -a?*)
                        segment="${segment#"$word"}"
                        segment="${segment#"${segment%%[![:space:]]*}"}"
                        ;;
                    --)
                        segment="${segment#"$word"}"
                        segment="${segment#"${segment%%[![:space:]]*}"}"
                        break
                        ;;
                    *)
                        break
                        ;;
                esac
            done
            [[ -z "$segment" ]] && return 0
            word="${segment%%[[:space:]]*}"
            case "$word" in
                *">"*|*"<"*) return 0 ;;
            esac
            continue
        fi
        # command runs its argument unless -v or -V turns it into a presence query.
        if [[ "$word" == command ]]; then
            rest="${segment#"$word"}"
            rest="${rest#"${rest%%[![:space:]]*}"}"
            is_query=0
            while [[ -n "$rest" ]]; do
                word="${rest%%[[:space:]]*}"
                if [[ "$word" == -- ]]; then
                    rest="${rest#"$word"}"
                    rest="${rest#"${rest%%[![:space:]]*}"}"
                    break
                elif [[ "$word" =~ ^-[pvV]*[vV][pvV]*$ ]]; then
                    is_query=1
                    break
                elif [[ "$word" == -* ]]; then
                    rest="${rest#"$word"}"
                    rest="${rest#"${rest%%[![:space:]]*}"}"
                else
                    break
                fi
            done
            (( is_query )) && break
            segment="$rest"
            [[ -z "$segment" ]] && return 0
            word="${segment%%[[:space:]]*}"
            case "$word" in
                *">"*|*"<"*) return 0 ;;
            esac
            continue
        fi
        wrapper="$word"
        [[ "$word" =~ $system_bin ]] && wrapper="${word#"${BASH_REMATCH[0]}"}"
        case "$wrapper" in
            nohup|nice|timeout|sudo|env|stdbuf|xargs)
                printf '%s\n' "$word"
                segment="${segment#"$word"}"
                if [[ "$wrapper" == timeout ]]; then
                    while [[ "$segment" =~ ^[[:space:]]+(-[^[:space:]]*) ]]; do
                        word="${BASH_REMATCH[1]}"
                        segment="${segment#"${segment%%[![:space:]]*}"}"
                        segment="${segment#"$word"}"
                        if [[ "$word" == -- ]]; then
                            break
                        elif [[ "$word" =~ ^-[fpv]*[ks]$ || "$word" == --kill-after || "$word" == --signal ]]; then
                            _shell_skip_arg segment
                        fi
                    done
                    _shell_skip_arg segment
                    segment="${segment#"${segment%%[![:space:]]*}"}"
                else
                    segment="${segment#"${segment%%[![:space:]]*}"}"
                    while [[ -n "$segment" ]]; do
                        word="${segment%%[[:space:]]*}"
                        if [[ "$word" == -- ]]; then
                            segment="${segment#"$word"}"
                            segment="${segment#"${segment%%[![:space:]]*}"}"
                            break
                        elif [[ "$wrapper" == nice && ( "$word" == -n || "$word" == --adjustment ) ]] \
                            || [[ "$wrapper" == sudo && ( "$word" =~ ^-[ABbEHhiKklnoPSsVv]*[ugCDRhprtTUac]$ || "$word" =~ ^--(user|group|close-from|chdir|chroot|host|prompt|role|type|command-timeout|other-user)$ ) ]] \
                            || [[ "$wrapper" == env && ( "$word" =~ ^-[i0v]*[uCSa]$ || "$word" =~ ^--(unset|chdir|split-string|argv0)$ ) ]] \
                            || [[ "$wrapper" == stdbuf && ( "$word" =~ ^-[ioe]$ || "$word" =~ ^--(input|output|error)$ ) ]] \
                            || [[ "$wrapper" == xargs && ( "$word" =~ ^-[0oprtix]*[adEILnPsSJ]$ || "$word" =~ ^--(arg-file|delimiter|eof|replace|max-lines|max-args|max-procs|max-chars|process-slot-var)$ ) ]]; then
                            segment="${segment#"$word"}"
                            _shell_skip_arg segment
                            segment="${segment#"${segment%%[![:space:]]*}"}"
                        elif [[ "$wrapper" == sudo && ( "$word" =~ ^-[ABbEHhiKklnoPSsVv]*e[ABbEHhiKklnoPSsVv]*$ || "$word" == --edit ) ]]; then
                            return 0
                        elif [[ ( "$wrapper" == sudo || "$wrapper" == env ) && "$word" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
                            segment="${segment#"$word"}"
                            segment="${segment#"${segment%%[![:space:]]*}"}"
                        # env "${opts[@]}" jq: an array after a wrapper holds its options.
                        elif [[ "$word" == -* || "$word" == $'\035@' ]]; then
                            segment="${segment#"$word"}"
                            segment="${segment#"${segment%%[![:space:]]*}"}"
                        else
                            break
                        fi
                    done
                fi
                [[ -z "$segment" ]] && return 0
                word="${segment%%[[:space:]]*}"
                case "$word" in
                    *">"*|*"<"*) return 0 ;;
                esac
                continue
                ;;
        esac
        _is_shell_keyword "$word" || break
        case "$word" in
            if|then|elif|else|fi|while|until|do|done|case|"esac"|function|!|'{'|'}') printf '%s\n' "$word" ;;
        esac
        segment="${segment#"$word"}"
        segment="${segment#"${segment%%[![:space:]]*}"}"
        [[ -z "$segment" ]] && return 0
    done
    segment="${segment//$'\035@'/}"
    printf '%s\n' "${segment//$'\035'/}"
}

_shell_walk_segments() {
    local control="${2:-}" group_end=';'
    # Mark the synthetic semicolon closing a subshell or substitution with ASCII FS.
    [[ -n "$control" ]] && group_end=$';\034'
    _shell_visible_lines "$1" "$group_end" | LC_ALL=C awk -v control="$control" '
        {
            gsub(/\t/, " ")
            line = $0
            while (match(line, /;\034|&&|\|\||[;|`]|\$\(/)) {
                if (RSTART > 1) print substr(line, 1, RSTART - 1)
                op = substr(line, RSTART, RLENGTH)
                if (control) print (op == ";\034" ? "}" : op)
                line = substr(line, RSTART + RLENGTH)
            }
            if (line ~ /[^[:space:]]/) print line
            if (control) print ";"
        }
    '
}

# Emit call/guarded for invocations and optional/required for presence checks in the
# segments on stdin, as _shell_walk_segments <file> control prints them.
# A positive probe ID means this branch needs the probe to succeed. A negative
# ID identifies a probe whose failure leads into the branch. Failed probes joined
# by a comma come from one condition, where any one of them failing is enough;
# separate entries must all have failed. An anyof line lists, for one failing exit,
# the tools of each such entry joined by commas: the caller, which knows the packages,
# can tell alternatives that all come from one package.
_shell_command_usage() {
    local LC_ALL=C segment system_bin='^/(usr/)?s?bin/'
    while IFS= read -r segment; do
        _shell_command_text "$segment" "$system_bin"
    done | LC_ALL=C awk -v system_bin="$system_bin" '
        function command_name(word) {
            sub(system_bin, "", word)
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
            if ($1 == "type" && $i ~ /^-[pPa]$/) i++
            else if ($1 != "hash" && name != "which") return ""
            for (; i <= NF && command_name($i) != ""; i++)
                names = names (names ? " " : "") $i
            return names
        }
        function context() {
            if (op[depth] == "&&") return branch[depth] condition(yes[depth])
            if (op[depth] == "||") return branch[depth] condition(no[depth])
            return branch[depth]
        }
        # The facts one condition adds to a branch, its failed probes as one entry.
        function condition(facts,    failed) {
            failed = signed_ids(facts, -1)
            gsub(/ +/, ",", failed)
            sub(/^,/, " ", failed)
            return signed_ids(facts, 1) failed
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
                if (block[d] == "function" || block[d] == "fsub") return 1
            return 0
        }
        # A bare exit or return inherits the last status. It is known to be
        # zero only after && or after a plain : or true that is not on the
        # right of && (x || true always leaves zero).
        function exit_fails() {
            if (NF > 1) return $2 !~ /^0+$/
            if ($0 != $1 || piped[depth] || op[depth] == "||") return 1
            if (op[depth] == "&&") return 0
            return !known[depth]
        }
        # A compound or exit that just ended at this depth: code after it runs
        # only on the paths that continue. A case arm boundary is not visible
        # here, so nothing carries into a case body.
        function leave(facts, ends) {
            if (block[depth] == "case") return
            if (op[depth] == "") {
                after[depth] = facts
                ending[depth] = ends
            } else if (ends) cond_end[depth] = 1
        }
        function commit() {
            if (block[depth] != "case") {
                add_facts(after[depth])
                if (ending[depth]) dead[depth] = 1
                # A || exit continues only when the left side passed, a && exit only when it failed.
                if (cond_end[depth])
                    add_facts(signed_ids(op[depth] == "||" ? yes[depth] : no[depth], 1))
            }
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
            branch[depth] = facts
            yes[depth] = no[depth] = op[depth] = ""
            pending[depth] = negated[depth] = 0
            after[depth] = carry[depth] = ""
            dead[depth] = ending[depth] = cond_end[depth] = piped[depth] = known[depth] = 0
            arms[depth] = has_else[depth] = 0
        }
        BEGIN { depth = 0 }
        # A wrapper word stands alone on the line before the command it runs.
        # A name() line without a body opens it at the next { or (.
        { was_wrapped = wrapped; wrapped = 0 }
        $0 != ";" { opens_body = body_next; body_next = 0 }
        $0 == ";" { finish(); next }
        $0 == "&&" || $0 == "||" { finish(); op[depth] = $0; next }
        $0 == "|" {
            # Every stage of a pipeline runs in a subshell and its status is unknown.
            pending[depth] = known[depth] = ending[depth] = cond_end[depth] = 0
            after[depth] = ""
            piped[depth] = 1
            next
        }
        $0 == "!" { negated[depth] = !negated[depth]; next }
        $0 == "function" { header_next = 1; next }
        $0 == "case" { push("case", context()); next }
        $0 == "esac" {
            if (block[depth] == "case") {
                finish()
                depth--
            }
            set_status("", "")
            next
        }
        $0 == "{" || $0 == "(" { push(opens_body ? "function" : $0, context()); next }
        $0 == "if" || $0 == "while" || $0 == "until" || $0 == "for" || $0 == "select" { push($0, context()); next }
        # A function body is its own scope: a return there and the facts it
        # implies end with the body.
        header_next || /^[A-Za-z_][A-Za-z0-9_.:+@-]*[ ]*\([ ]*\)/ {
            header_next = 0
            rest = $0
            sub(/^[^ ({]+[ ]*/, "", rest)
            sub(/^\([ ]*\)[ ]*/, "", rest)
            if (rest ~ /^\{/) push("function", context())
            else if (rest ~ /^\(/) {
                # f() (cd x) closes on the same line; a body that runs on closes at a later ")".
                if (gsub(/\)/, ")", rest) < gsub(/\(/, "(", rest)) push("fsub", context())
            } else if (rest == "") body_next = 1
            set_status("", "")
            next
        }
        block[depth] == "fsub" && /^\)/ {
            depth--
            set_status("", "")
            next
        }
        $0 == "$(" || $0 == "`" {
            if (!pending[depth]) set_status("", "")
            push("substitution", context())
            next
        }
        $0 == "then" || $0 == "do" {
            finish()
            otherwise[depth] = branch[depth] condition(block[depth] == "until" ? yes[depth] : no[depth])
            branch[depth] = branch[depth] condition(block[depth] == "until" ? no[depth] : yes[depth])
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
            if (block[depth] == "substitution") depth--
            else if (block[depth] == "function") {
                depth--
                set_status("", "")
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
            name = command_name($1)
            guarded = 0
            facts = context()
            count = split(facts, ids)
            for (i = 1; i <= count; i++)
                if ((ids[i], name) in tested) guarded = 1
            if (($1 == "exit" || $1 == "return") && exit_fails()) require_failed(facts)
            if (name != "") print (guarded ? "guarded" : "call"), $1
            # An exit, or a return inside a function, ends this branch; in a
            # pipeline stage it ends only that subshell.
            if (($1 == "exit" || ($1 == "return" && in_function())) && !piped[depth] && !was_wrapped) {
                if (op[depth] == "") ending[depth] = 1
                else cond_end[depth] = 1
            }

            args = probe_args(name)
            if (args != "") {
                probes[++last] = args
                count = split(args, words)
                for (i = 1; i <= count; i++) tested[last, command_name(words[i])] = 1
                set_status(last, -last)
            } else set_status("", "")
            if (NF == 1 && name ~ /^(nohup|nice|timeout|sudo|env|stdbuf|xargs)$/) wrapped = 1
            # A plain : or true always succeeds; a redirection, wrapper or pipeline may not.
            # On the right of && it may not run, so a failing left side keeps its status.
            known[depth] = NF == 1 && ($1 == ":" || name == "true") && op[depth] != "&&" && !was_wrapped && !piped[depth] && !negated[depth]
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

# Command names in command position, one per line.
_shell_commands() {
    _shell_walk_segments "$1" control | _shell_command_usage | awk '$1 == "call" || $1 == "guarded" { sub(/^.*\//, "", $2); print $2 }'
}

# Arguments of all presence checks, including checks that fail the script.
_shell_guarded_commands() {
    _shell_walk_segments "$1" control | _shell_command_usage | awk '$1 == "optional" || $1 == "required" { sub(/^.*\//, "", $2); print $2 }'
}

# Print the names the segments on stdin define as functions (name(), name (), function name),
# one per line. A call to such a name runs the script's own function, not a command from a package.
_shell_defined_functions() {
    local LC_ALL=C segment
    # The walked segments already leave out comments, string contents, arithmetic and
    # heredoc bodies, so a "name() {" there is a real definition.
    local def_re='^[[:space:]]*(function[[:space:]]+)?([A-Za-z_][A-Za-z0-9_.:-]*)[[:space:]]*\(\)'
    local func_re='^[[:space:]]*function[[:space:]]+([A-Za-z_][A-Za-z0-9_.:-]*)([[:space:]]|\{|$)'
    while IFS= read -r segment || [[ -n "$segment" ]]; do
        if [[ "$segment" =~ $def_re ]]; then
            printf '%s\n' "${BASH_REMATCH[2]}"
        elif [[ "$segment" =~ $func_re ]]; then
            printf '%s\n' "${BASH_REMATCH[1]}"
        fi
    done | sort -u
}

