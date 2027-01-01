#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Read-only recipe verification for aur mode: the check() Make target verifier and
# the PKGBUILD source= parser and archive-tag validator. A leaf library sourced by
# lib/modes/aur.sh after lib/aur-archive.sh, which provides aurgen_source_dir; it
# reads the caller's dynamic scope (PKGVER, PKGNAME, GH_USER, REPO_NAME, repo_name,
# PKGBUILD0, PROJECT_ROOT, dry_run) and never publishes anything.

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

# Print a directory in the selected Git tree, rooted at /. Empty means unknown, and a literal
# $srcdir is the directory above the source root.
# source_root is the unpacked tree below a literal $srcdir, set by the caller.
# shellcheck disable=SC2016 # These variables belong to makepkg.
_aur_make_check_dir() {
    local dir="$1" path="$2" expands="$3" part value
    local -a parts=()
    [[ -n "$path" && "$path" != /* && "$path" != *$'\n'* ]] || return 0
    if (( expands )); then
        path="${path//'${srcdir}'/'$srcdir'}"
        path="${path//'${pkgname}'/"$PKGNAME"}"
        path="${path//'${pkgver}'/"$PKGVER"}/"
        # An unbraced $pkgname_ is another variable.
        while [[ "$path" =~ \$(pkgname|pkgver)([^A-Za-z0-9_]) ]]; do
            value="$PKGNAME"
            [[ "${BASH_REMATCH[1]}" == pkgname ]] || value="$PKGVER"
            path="${path/"${BASH_REMATCH[0]}"/"$value${BASH_REMATCH[2]}"}"
        done
    fi
    # A relative path in $srcdir names the source root by its directory.
    if [[ "$dir" == '$srcdir' ]] && { (( ! expands )) || [[ "$path" != '$srcdir/'* ]]; }; then
        path='$srcdir/'"$path"
        expands=1
    fi
    if (( expands )); then
        case "${path#'$srcdir'}" in *'$'*|*'`'*|*'*'*|*'?'*|*'['*|*'{'*) return 0 ;; esac
        if [[ "$path/" != "$source_root/"* ]]; then
            [[ "$path" != '$srcdir/' ]] || printf '%s\n' '$srcdir'
            return 0
        fi
        dir=/
        path="${path#"$source_root"}"
    fi
    [[ -n "$dir" ]] || return 0
    IFS=/ read -ra parts <<< "$path"
    for part in "${parts[@]}"; do
        case "$part" in
            ''|.) ;;
            ..)
                [[ "$dir" != / ]] || return 0
                dir="${dir%/}"
                dir="${dir%/*}/"
                ;;
            *)
                # A missing directory or a symlink cannot establish this cwd.
                [[ "$(git -C "$PROJECT_ROOT" cat-file -t "${git_ref}:${dir#/}$part" 2>>"$AURGEN_ERROR_LOG")" == tree ]] || return 0
                dir+="$part/"
                ;;
        esac
    done
    printf '%s\n' "$dir"
}

_aur_check_make_command() {
    local -n _args="$1" _expands="$2" _cwd="$3"
    local dir="$_cwd" end_opts=0 expect_arg="" idx=0 arg
    local -a targets=()
    while [[ "${_args[idx]:-}" =~ ^[A-Za-z_][A-Za-z0-9_]*= || "${_args[idx]:-}" == builtin || "${_args[idx]:-}" == command ]]; do
        idx=$((idx + 1))
    done
    case "${_args[idx]:-}" in
        cd)
            idx=$((idx + 1))
            [[ "${_args[idx]:-}" != -- ]] || idx=$((idx + 1))
            _cwd=""
            if (( idx + 1 == ${#_args[@]} )) && [[ "${_args[idx]}" != -* ]]; then
                _cwd="$(_aur_make_check_dir "$dir" "${_args[idx]}" "${_expands[idx]}")"
            fi
            return 0
            ;;
        pushd|popd|source|.|eval) _cwd=""; return 0 ;;
        make) ;;
        *) return 0 ;;
    esac
    for (( idx++; idx < ${#_args[@]}; idx++ )); do
        arg="${_args[idx]}"
        if [[ -n "$expect_arg" ]]; then
            case "$expect_arg" in
                req)
                    expect_arg=""
                    continue
                    ;;
                int)
                    expect_arg=""
                    if [[ "$arg" =~ ^[0-9]+$ ]]; then
                        continue
                    fi
                    ;;
                float)
                    expect_arg=""
                    if [[ "$arg" =~ ^([0-9]+(\.[0-9]+)?|\.[0-9]+)$ ]]; then
                        continue
                    fi
                    ;;
            esac
        fi
        if (( ! end_opts )); then
            if [[ "$arg" == "--" ]]; then
                end_opts=1
                continue
            fi
            # Argument-taking options can follow flag letters, as in -sC tests.
            if [[ "$arg" =~ ^-[bBdehikLmnpqrRsStvw]+([CEfIjloW].*)$ ]]; then
                arg="-${BASH_REMATCH[1]}"
            fi
            case "$arg" in
                -C|--directory|-C?*|--directory=*)
                    case "$arg" in
                        -C|--directory) idx=$((idx + 1)); arg="${_args[idx]:-}" ;;
                        -C*) arg="${arg#-C}" ;;
                        *) arg="${arg#*=}" ;;
                    esac
                    dir="$(_aur_make_check_dir "$dir" "$arg" "${_expands[idx]:-0}")"
                    continue
                    ;;
                -f*|--file|--file=*|--makefile|--makefile=*|-E*|--eval|--eval=*)
                    warn "[aur] Cannot verify check() Make targets at ${ref} with makefiles or rules supplied on the command line."
                    return 0
                    ;;
                -I|--include-dir|-W|--what-if|--new-file|--assume-new|-o|--old-file|--assume-old)
                    expect_arg="req"
                    continue
                    ;;
                -j|--jobs)
                    expect_arg="int"
                    continue
                    ;;
                -l|--load-average|--max-load)
                    expect_arg="float"
                    continue
                    ;;
                -*)
                    continue
                    ;;
            esac
        fi
        [[ "$arg" != *=* ]] || continue
        if (( _expands[idx] )); then
            warn "[aur] Cannot verify the dynamic target '$arg' in check() at ${ref}."
        elif [[ -n "$arg" ]]; then
            targets+=("$arg")
        fi
    done
    (( ${#targets[@]} )) || return 0
    _aur_check_makefile_targets "$dir" "${targets[@]}"
}

# Merge paths through a shell list. An empty directory is unknown and '-' is unreachable.
_aur_merge_check_dirs() {
    local -n _dir="$1"
    if [[ "$_dir" == - ]]; then
        _dir="$2"
    elif [[ "$2" != - && "$2" != "$_dir" ]]; then
        _dir=""
    fi
}

# Open a '(' or '{' group in the state of _aur_check_make_commands. The pipeline and the
# list around the group apply to the group as a whole, not to the commands in it.
_aur_open_check_group() {
    if (( ! pipeline )) && [[ "$prev_sep" != '&&' && "$prev_sep" != '||' ]]; then list_dir="$cwd"; fi
    group_frames+=("$1" "$cwd" "$list_dir" "$skipped" "$pipeline" "$prev_sep" "$negate")
    pipeline=0 prev_sep="" negate=0 group_closed=0
}

# Close the group and resolve it like one command. The separator after it is still unknown.
_aur_close_check_group() {
    local entry_pipeline entry_negate merged="$cond_success"
    pipeline=0 prev_sep="" negate=0
    if (( ! ${#group_frames[@]} )) || [[ "${group_frames[-7]}" != "$1" ]]; then return 0; fi
    closed_cwd="${group_frames[-6]}" list_dir="${group_frames[-5]}" skipped="${group_frames[-4]}"
    entry_pipeline="${group_frames[-3]}" closed_sep="${group_frames[-2]}" entry_negate="${group_frames[-1]}"
    group_frames=("${group_frames[@]:0:${#group_frames[@]}-7}")
    group_closed=1
    _aur_merge_check_dirs merged "$cond_failure"
    if [[ "$1" == '(' ]] || (( entry_pipeline )); then
        # A cd or exit in a subshell does not affect the shell around it.
        cwd="$closed_cwd" cond_success="$closed_cwd" cond_failure="$closed_cwd"
    elif [[ "$merged" != "$cwd" ]]; then
        # The last command gives a brace group its success and failure paths, unless a
        # compound command or a background job came after it.
        cond_success="$cwd" cond_failure="$cwd"
    fi
    if (( entry_negate )); then merged="$cond_success" cond_success="$cond_failure" cond_failure="$merged"; fi
    case "$closed_sep" in
        '&&') _aur_merge_check_dirs cond_failure "$skipped" ;;
        '||') _aur_merge_check_dirs cond_success "$skipped" ;;
    esac
    cwd="$cond_success"
    _aur_merge_check_dirs cwd "$cond_failure"
}

# shellcheck disable=SC2016 # $srcdir stays literal in the paths _aur_make_check_dir reads.
_aur_check_make_commands() {
    # makepkg starts check() in $srcdir, above the source directory.
    local body="$1"$'\n' cwd='$srcdir' source_root='$srcdir/'
    source_root+=$(aurgen_source_dir)
    local -a cmd_args=() cmd_expands=() closers=() outer_quotes=() heredocs=()
    # An open group records its kind, entry and list directories, skipped path, pipeline
    # flag, preceding separator and negation.
    # if frames record whether branches split, an else, the condition's failure path,
    # and the merged ends of finished branches. case states are word, pattern or body.
    local -a group_frames=() if_split=() if_else=() if_fail=() if_ends=() case_states=()
    local tok="" ch next sep prev_sep="" closer operand="" doc line
    local success failure skipped=- list_dir="$cwd" pipeline=0 swap ends
    local cond_success="$cwd" cond_failure="$cwd" in_cond=0 negate=0 group_closed=0 closed_cwd="" closed_sep=""
    local in_tok=0 in_sq=0 in_dq=0 escaped=0 quoted=0 expands=0 braces=1 conditional=0 redir i n=${#body}
    for (( i = 0; i < n; i++ )); do
        ch="${body:i:1}"
        next="${body:i+1:1}"
        if (( escaped )); then
            escaped=0
            if [[ "$ch" == $'\n' ]]; then
                continue
            fi
            tok+="$ch"
            in_tok=1
            continue
        fi
        if (( in_sq )); then
            if [[ "$ch" == "'" ]]; then
                in_sq=0
            else
                tok+="$ch"
            fi
            in_tok=1
            continue
        fi
        # A substitution is part of one word, even when it contains shell operators.
        if (( ! in_dq && ${#closers[@]} )) && [[ "$ch" == "${closers[-1]}" ]]; then
            tok+="$ch"
            in_dq="${outer_quotes[-1]}"
            unset 'closers[-1]' 'outer_quotes[-1]'
            continue
        fi
        closer=""
        case "$ch$next" in
            '$(') closer=')' ;;
            '${') closer='}' ;;
            '<('|'>(') (( in_dq )) || closer=')' ;;
            '`'*) closer='`' ;;
            '('*)
                if (( ! in_dq && ${#closers[@]} )) && [[ "${closers[-1]}" == ')' ]]; then
                    closer=')'
                # The words of an array assignment are data, not a subshell.
                elif (( ! in_dq && ! ${#closers[@]} && in_tok && ! quoted )) && [[ "$tok" =~ ^[A-Za-z_][A-Za-z0-9_]*\+?=$ ]]; then
                    closer=')'
                fi
                ;;
        esac
        if [[ -n "$closer" ]]; then
            closers+=("$closer") outer_quotes+=("$in_dq")
            in_dq=0 expands=1 in_tok=1
            tok+="$ch"
            if [[ "$ch" != '(' && "$ch" != '`' ]]; then tok+="$next"; i=$((i + 1)); fi
            continue
        fi
        if (( in_dq )); then
            if [[ "$ch" == "\\" && ( "$next" == '"' || "$next" == "\\" || "$next" == '$' || "$next" == '`' || "$next" == $'\n' ) ]]; then
                escaped=1
            elif [[ "$ch" == '"' ]]; then
                in_dq=0
            else
                tok+="$ch"
                [[ "$ch" != '$' && "$ch" != '`' ]] || expands=1
            fi
            in_tok=1
            continue
        fi
        if [[ "$ch" == "\\" ]]; then
            escaped=1
            if [[ "$next" != $'\n' ]]; then quoted=1; in_tok=1; fi
            continue
        fi
        if [[ "$ch" == "'" ]]; then
            in_sq=1
            quoted=1
            in_tok=1
            continue
        fi
        if [[ "$ch" == '"' ]]; then
            in_dq=1
            quoted=1
            in_tok=1
            continue
        fi
        if (( ${#closers[@]} )); then tok+="$ch"; continue; fi
        if [[ "$ch" == '#' && $in_tok -eq 0 ]]; then
            while (( i + 1 < n )) && [[ "${body:i+1:1}" != $'\n' ]]; do
                i=$((i + 1))
            done
            continue
        fi
        # Recognize shell operators before splitting words, including in check>log.
        redir=0 sep=""
        case "${body:i:3}" in
            '<<<'|'<<-'|'&>>') redir=3 ;;
            '>>'*|'<<'*|'<>'*|'>&'*|'<&'*|'>|'*|'&>'*) redir=2 ;;
            '>'*|'<'*) redir=1 ;;
            '&&'*|'||'*|'|&'*) sep="$ch$next" ;;
            ';'*|'|'*|'&'*|'('*|')'*|$'\n'*) sep="$ch" ;;
            [[:space:]]*) ;;
            *)
                case "$ch" in '$'|'`'|'*'|'?'|'['|'{'|'~') expands=1 ;; esac
                tok+="$ch"
                in_tok=1
                continue
                ;;
        esac
        if (( in_tok )); then
            if [[ "$operand" == '<<' || "$operand" == '<<-' ]]; then
                heredocs+=("$operand $tok")
            elif [[ -z "$operand" ]]; then
                if (( ${#case_states[@]} )) && [[ "${case_states[-1]}" != body ]]; then
                    # The case word and its patterns are not commands.
                    if (( ! quoted )); then
                        case "${case_states[-1]} $tok" in
                            'word in') case_states[-1]=pattern ;;
                            'pattern esac')
                                unset 'case_states[-1]'
                                (( conditional == 0 )) || conditional=$((conditional - 1))
                                ;;
                        esac
                    fi
                    in_tok=0
                elif (( ! quoted && ! ${#cmd_args[@]} )); then
                    case "$tok" in
                        '{')
                            braces=$((braces + 1)) in_tok=0
                            _aur_open_check_group '{'
                            ;;
                        '}')
                            braces=$((braces - 1)); (( braces )) || return 0; in_tok=0
                            _aur_close_check_group '{'
                            ;;
                        if)
                            conditional=$((conditional + 1)) in_tok=0 in_cond=1
                            cond_success="$cwd" cond_failure="$cwd"
                            if_split+=(0) if_else+=(0) if_fail+=("") if_ends+=(-)
                            ;;
                        while|until) conditional=$((conditional + 1)); in_tok=0 ;;
                        for|select) conditional=$((conditional + 1)) ;;
                        case) conditional=$((conditional + 1)) in_tok=0; case_states+=(word) ;;
                        fi)
                            (( conditional == 0 )) || conditional=$((conditional - 1))
                            if (( ${#if_split[@]} )); then
                                if (( if_split[-1] )); then
                                    ends="${if_ends[-1]}"
                                    _aur_merge_check_dirs ends "$cwd"
                                    # Without else, the failed condition skips every branch.
                                    (( if_else[-1] )) || _aur_merge_check_dirs ends "${if_fail[-1]}"
                                    cwd="$ends"
                                fi
                                unset 'if_split[-1]' 'if_else[-1]' 'if_fail[-1]' 'if_ends[-1]'
                            fi
                            in_cond=0
                            ;;
                        done) (( conditional == 0 )) || conditional=$((conditional - 1)) ;;
                        'esac')
                            (( conditional == 0 )) || conditional=$((conditional - 1))
                            if (( ${#case_states[@]} )); then unset 'case_states[-1]'; fi
                            ;;
                        then)
                            in_tok=0
                            if (( ${#if_split[@]} )); then
                                in_cond=0
                                # Split branches only when the condition itself changes directory.
                                if (( ${#if_split[@]} == conditional )) && [[ "$cond_success" != "$cond_failure" ]]; then
                                    if_split[-1]=1
                                fi
                                if (( if_split[-1] )); then if_fail[-1]="$cond_failure" cwd="$cond_success"; fi
                            fi
                            ;;
                        else|elif)
                            in_tok=0
                            if (( ${#if_split[@]} )); then
                                ends="${if_ends[-1]}"
                                _aur_merge_check_dirs ends "$cwd"
                                if_ends[-1]="$ends"
                                if (( if_split[-1] )); then cwd="${if_fail[-1]}"; fi
                                if [[ "$tok" == else ]]; then
                                    if_else[-1]=1
                                else
                                    in_cond=1 cond_success="$cwd" cond_failure="$cwd"
                                fi
                            fi
                            ;;
                        do) in_tok=0 ;;
                        '!') in_tok=0 negate=1 ;;
                    esac
                fi
                # Only an adjacent, unquoted descriptor belongs to the redirection.
                if (( redir && ! quoted )) && [[ "$ch" != '&' && "$tok" =~ ^([0-9]+|\{[a-zA-Z_][a-zA-Z0-9_]*\})$ ]]; then
                    in_tok=0
                fi
                if (( in_tok )); then cmd_args+=("$tok"); cmd_expands+=("$expands"); fi
            fi
            tok="" in_tok=0 quoted=0 expands=0 operand=""
        fi
        if (( redir )); then
            operand="${body:i:redir}"
            i=$((i + redir - 1))
        elif [[ -n "$sep" ]]; then
            if (( ${#cmd_args[@]} )); then
                if (( ! pipeline )) && [[ "$prev_sep" != '&&' && "$prev_sep" != '||' ]]; then list_dir="$cwd"; fi
                success="$cwd" failure="$cwd"
                if [[ "$cwd" != - ]]; then _aur_check_make_command cmd_args cmd_expands success; fi
                if [[ "$sep" == '|' || "$sep" == '|&' ]]; then
                    pipeline=1
                else
                    if (( pipeline )); then
                        success="$cwd" pipeline=0
                    else
                        # ! swaps the paths: ! cd dir succeeds where cd failed.
                        if (( negate )); then swap="$success" success="$failure" failure="$swap"; fi
                        if (( conditional )); then
                            # An if condition that changes directory splits its branches at then.
                            if (( ! in_cond || ${#if_split[@]} != conditional )); then
                                _aur_merge_check_dirs success "$cwd"
                                _aur_merge_check_dirs failure "$cwd"
                            fi
                        elif [[ "${cmd_args[0]}" == return || "${cmd_args[0]}" == exit ]]; then
                            success=- failure=-
                        elif [[ -n "$success" && "$success" != "$cwd" && "$sep" != '||' ]]; then
                            # An unguarded cd to a known tree establishes the new directory.
                            failure=-
                        fi
                    fi
                    negate=0
                    # The other branch of && or || skipped this command entirely.
                    case "$prev_sep" in
                        '&&') _aur_merge_check_dirs failure "$skipped" ;;
                        '||') _aur_merge_check_dirs success "$skipped" ;;
                    esac
                    cond_success="$success" cond_failure="$failure"
                    case "$sep" in
                        '&&') cwd="$success" skipped="$failure" ;;
                        '||') cwd="$failure" skipped="$success" ;;
                        '&') cwd="$list_dir" ;;
                        *) cwd="$success"; _aur_merge_check_dirs cwd "$failure" ;;
                    esac
                    prev_sep="$sep"
                fi
                cmd_args=() cmd_expands=()
            elif (( group_closed )); then
                prev_sep="$sep" swap="$cwd"
                case "$sep" in
                    '&&') cwd="$cond_success" skipped="$cond_failure" ;;
                    '||') cwd="$cond_failure" skipped="$cond_success" ;;
                    # A brace group run in the background or in a pipeline is a subshell.
                    '&') cwd="$list_dir" cond_success="$list_dir" cond_failure="$list_dir" ;;
                    '|'|'|&') cwd="$closed_cwd" prev_sep="$closed_sep" pipeline=1 ;;
                esac
                # A path that only an assumed cd rules out is unknown, not unreachable.
                if [[ "$cwd" == - && "$swap" != - ]]; then cwd=""; fi
            fi
            group_closed=0
            # In a case pattern, ( and ) delimit the pattern instead of a subshell.
            if (( ${#case_states[@]} )) && [[ "${case_states[-1]}" == pattern ]]; then sep="pattern$sep"; fi
            case "$sep" in
                'pattern)') case_states[-1]=body; sep=')' ;;
                pattern*) sep="${sep#pattern}" ;;
                '(') _aur_open_check_group '(' ;;
                ')') _aur_close_check_group '(' ;;
                ';')
                    # ;; ;& and ;;& end a case branch; the next word is a pattern.
                    if (( ${#case_states[@]} )) && [[ "${case_states[-1]}" == body && ( "$next" == ';' || "$next" == '&' ) ]]; then
                        case_states[-1]=pattern
                        sep=";$next"
                        [[ "${body:i:3}" != ';;&' ]] || sep=';;&'
                    fi
                    ;;
                $'\n')
                    for doc in "${heredocs[@]}"; do
                        while (( i + 1 < n )); do
                            line="${body:i+1}"
                            line="${line%%$'\n'*}"
                            i=$((i + ${#line} + 1))
                            if [[ "$doc" == '<<- '* ]]; then line="${line#"${line%%[!$'\t']*}"}"; fi
                            [[ "$line" != "${doc#* }" ]] || break
                        done
                    done
                    heredocs=()
                    ;;
            esac
            operand=""
            i=$((i + ${#sep} - 1))
        fi
    done
}

# Single-suffix rules go to the fifth array: '.c:' builds a goal only from goal.c.
_aur_parse_makefile_targets() {
    local makefile="$1"
    local -n _pmt_defined="$2" _pmt_patterns="$3" _pmt_uncertain="$4" _pmt_suffix_rules="$5"
    local line="" lhs="" rest="" word="" first="" second=""
    local -a words=() suffix_words=()
    # GNU Make's built-in .SUFFIXES list. Make classifies suffix rules after reading
    # every makefile, so the final list decides.
    local -A suffixes=()
    for word in .out .a .ln .o .c .cc .C .cpp .p .f .F .m .r .y .l .ym .yl .s .S .mod .sym .def .h \
        .info .dvi .tex .texinfo .texi .txinfo .w .ch .web .sh .elc .el; do
        suffixes["$word"]=1
    done
    makefile="${makefile//$'\\\n'/ }"
    while IFS= read -r line || [[ -n "$line" ]]; do
        # A recipe line is not a rule, and a tabbed "include" is a shell command.
        if [[ "$line" == $'\t'* ]]; then
            continue
        fi
        line="${line%%#*}"
        read -ra words <<< "$line"
        case "${words[0]:-}" in
            include|-include|sinclude) _pmt_uncertain=include; continue ;;
            '$'*) _pmt_uncertain=dynamic ;;
        esac
        # eval can install rules even in the value of an assignment.
        if [[ "$line" =~ \$[\(\{]eval[[:space:]] ]]; then _pmt_uncertain=dynamic; fi
        if [[ "$line" != *:* ]]; then
            continue
        fi
        lhs="${line%%:*}"
        rest="${line#*:}"
        if [[ "$rest" == :* ]]; then
            rest="${rest#:}"
        fi
        # := and ::= assign. The character after the colon(s) is "=".
        if [[ "$rest" == =* || "$lhs" == *=* ]]; then
            continue
        fi
        # Words before the colon are the targets. ".PHONY: a" does not define a.
        read -ra words <<< "$lhs"
        if [[ "${words[*]}" == .SUFFIXES ]]; then
            # An empty .SUFFIXES clears the list; prerequisites append to it.
            read -ra words <<< "${rest%%;*}"
            (( ${#words[@]} )) || suffixes=()
            for word in "${words[@]}"; do suffixes["$word"]=1; done
            continue
        fi
        for word in "${words[@]}"; do
            word="${word#./}"
            case "$word" in
                '') ;;
                *'$'*|*\\*|*'*'*|*'?'*|*'['*|.DEFAULT) _pmt_uncertain=dynamic ;;
                *%*) _pmt_patterns+=("$word") ;;
                *)
                    _pmt_defined["$word"]=1
                    # A rule with prerequisites is an ordinary target, not a suffix rule.
                    if [[ "$word" =~ ^\.[^/]+$ && "${rest%%;*}" =~ ^[[:space:]]*$ ]]; then
                        suffix_words+=("$word")
                    fi
                    ;;
            esac
        done
    done <<< "$makefile"
    for word in "${suffix_words[@]}"; do
        if [[ -v 'suffixes[$word]' ]]; then
            _pmt_suffix_rules+=("$word")
            continue
        fi
        # .c.o is a double-suffix rule when both .c and .o are known suffixes.
        for first in "${!suffixes[@]}"; do
            [[ "$word" == "$first"?* ]] || continue
            second="${word#"$first"}"
            if [[ -v 'suffixes[$second]' ]]; then
                _pmt_patterns+=("%$second")
                break
            fi
        done
    done
}

# Succeed when a directory above the repository path is a symbolic link at git_ref.
# Git does not follow such links, so the path cannot be looked up in the tree.
_aur_path_crosses_symlink() {
    local path="$1" part ancestor="" entry
    local -a parts=()
    IFS=/ read -ra parts <<< "$path"
    (( ${#parts[@]} > 1 )) || return 1
    unset 'parts[-1]'
    for part in "${parts[@]}"; do
        [[ -n "$part" && "$part" != . ]] || continue
        [[ "$part" != .. ]] || return 1
        ancestor+="${ancestor:+/}$part"
        entry=$(git -C "$PROJECT_ROOT" --literal-pathspecs ls-tree --full-tree "$git_ref" -- "$ancestor" 2>>"$AURGEN_ERROR_LOG") || return 1
        case "$entry" in
            "120000 "*) return 0 ;;
            "040000 "*) ;;
            *) return 1 ;;
        esac
    done
    return 1
}

# Whether the selected source mode delivers a tracked path at git_ref: 0 when it holds
# the file (or a file under the directory), 1 when every such file is left out, 2 when
# unknown. Read the tree and attributes directly, without git archive or tar, so Git LFS
# filters and a missing tar do not matter. A release tarball keeps the files
# filter_shipped_sources selects, and git archive and the tag archive both drop
# export-ignore paths. signed-tag checks out the whole tag.
_aur_path_is_shipped() {
    local path="$1" source_kind="${PKG_SOURCE:-release}" rec file archived gitlinks=0
    local -a entries=() files=()
    case "$source_kind" in
        signed-tag) return 0 ;;
        release|archive) ;;
        *) return 2 ;;
    esac
    mapfile -d '' entries < <(git -C "$PROJECT_ROOT" --literal-pathspecs ls-tree --full-tree -r -z "$git_ref" -- "$path" 2>>"$AURGEN_ERROR_LOG")
    (( ${#entries[@]} )) || return 2
    for rec in "${entries[@]}"; do
        file="${rec#*$'\t'}"
        # The source filter reads one path per line.
        [[ "$file" != *$'\n'* ]] || return 2
        # Release refuses a selected submodule, and GitHub's archive leaves it empty.
        if [[ "$rec" == "160000 "* ]]; then
            gitlinks=1
            continue
        fi
        files+=("$file")
    done
    if [[ "$source_kind" == release ]] && (( ${#files[@]} )); then
        # A subshell keeps the metadata helpers out of this shell. The empty last line
        # shows that the filter ran.
        mapfile -t files < <(_aur_load_source_filter 2>>"$AURGEN_ERROR_LOG" &&
            printf '%s\n' "${files[@]}" | filter_shipped_sources && printf '\n')
        [[ ${#files[@]} -gt 0 && -z "${files[-1]}" ]] || return 2
        unset 'files[-1]'
    fi
    if (( ! ${#files[@]} )); then
        (( gitlinks )) && return 2
        return 1
    fi
    archived=$(printf '%s\n' "${files[@]}" | aurgen_drop_export_ignored --source="$git_ref") || return 2
    [[ -z "$archived" ]] || return 0
    (( gitlinks )) && return 2
    return 1
}

# Print the tracked file that can generate a Makefile in the directory: one in the directory
# itself, or one at the root, whose configure step can write Makefiles in subdirectories.
_aur_find_makefile_generator() {
    local prefix="$1" dir rec name
    local -a entries=()
    for dir in "$prefix" ""; do
        mapfile -d '' entries < <(git -C "$PROJECT_ROOT" ls-tree -z "${git_ref}:${dir%/}" 2>>"$AURGEN_ERROR_LOG")
        for rec in "${entries[@]}"; do
            [[ "$rec" == *" blob "* ]] || continue
            name="${rec#*$'\t'}"
            case "$name" in
                Makefile.am|Makefile.in|configure|configure.ac|configure.in|CMakeLists.txt|*.pro)
                    printf '%s\n' "$dir$name"
                    return 0
                    ;;
            esac
        done
    done
    return 1
}

_aur_check_makefile_targets() {
    local dir="$1" prefix="${1#/}" name found="" entry makefile target goal pattern match msg uncertain=""
    local delivery="release tarball" left_out shipped generator
    shift
    local -A defined=()
    local -a patterns=() suffix_rules=()
    [[ "${PKG_SOURCE:-release}" != archive ]] || delivery="tag archive"
    if [[ "$dir" != /* ]]; then
        warn "[aur] Cannot determine the working directory for 'make $*' in check() at ${ref}."
        return 0
    fi
    for name in GNUmakefile makefile Makefile; do
        if ! entry=$(git -C "$PROJECT_ROOT" ls-tree "${git_ref}:${prefix%/}" -- "$name" 2>>"$AURGEN_ERROR_LOG"); then
            warn "[aur] Cannot read the working directory '${prefix:-.}' for 'make $*' in check() at ${ref}."
            return 0
        fi
        [[ -n "$entry" ]] || continue
        shipped=0
        _aur_path_is_shipped "$prefix$name" || shipped=$?
        case "$shipped" in
            1) continue ;;
            2)
                warn "[aur] Cannot verify that the ${delivery} delivers $prefix$name for 'make $*' in check() at ${ref}."
                return 0
                ;;
        esac
        found="$prefix$name"
        if [[ "$entry" != 100* ]] || ! makefile=$(git -C "$PROJECT_ROOT" cat-file blob "${git_ref}:$found" 2>>"$AURGEN_ERROR_LOG"); then
            warn "[aur] Cannot read $found as a regular Makefile at ${ref} to verify 'make $*'."
            return 0
        fi
        _aur_parse_makefile_targets "$makefile" defined patterns uncertain suffix_rules
        break
    done
    for target in "$@"; do
        goal="${target#./}"
        left_out=""
        if [[ -n "$goal" && -v 'defined[$goal]' ]]; then
            continue
        fi
        if git -C "$PROJECT_ROOT" cat-file -e "${git_ref}:$prefix$goal" 2>/dev/null; then
            # A file goal without a rule is up to date only if the source mode delivers it.
            [[ -n "$goal" ]] || continue
            shipped=0
            _aur_path_is_shipped "$prefix$goal" || shipped=$?
            case "$shipped" in
                0) continue ;;
                2)
                    warn "[aur] Cannot verify that the ${delivery} delivers '$prefix$goal' for 'make ${target}' in check() at ${ref}."
                    continue
                    ;;
            esac
            # Without a tag, the release tree and its attributes are not final yet.
            if [[ "$ref" == HEAD ]]; then
                warn "[aur] Cannot verify that the ${delivery} delivers '$prefix$goal' for 'make ${target}' in check() before the release is tagged."
                continue
            fi
            left_out=" The tracked ${prefix}${goal} is left out of the ${delivery}"
            [[ "$delivery" == "tag archive" ]] || left_out+="; list it in package.keep"
            left_out+=" or drop its export-ignore attribute."
        elif _aur_path_crosses_symlink "$prefix$goal"; then
            warn "[aur] Cannot verify '$target' in check() because its path at ${ref} goes through a symbolic link."
            continue
        fi
        if [[ -z "$found" ]]; then
            if generator=$(_aur_find_makefile_generator "$prefix"); then
                warn "[aur] Cannot verify 'make ${target}' in check(): ${ref}${prefix:+:${prefix%/}} has no Makefile, but the build may generate it from ${generator}."
                continue
            fi
            err "[aur] check() runs 'make ${target}', but ${ref}${prefix:+:${prefix%/}} has no Makefile.${left_out} Tag a release that contains it, or change package.check."
            exit 1
        fi
        msg="[aur] check() runs 'make ${target}', but the ${found} at ${ref} has no '${target}' target.${left_out} Tag a release that contains it, or change package.check."
        case "$uncertain" in
            include) warn "${msg} (it may come from an included file)"; continue ;;
            dynamic) warn "[aur] Cannot verify '$target' in check() because $found at ${ref} can generate dynamic targets."; continue ;;
        esac
        for pattern in "${patterns[@]}"; do
            match="$goal"
            # Make ignores the directory for a pattern without a slash.
            [[ "$pattern" == */* ]] || match="${goal##*/}"
            if [[ "$match" == "${pattern%%\%*}"?*"${pattern#*%}" ]]; then
                warn "[aur] The pattern rule '$pattern' in $found at ${ref} may supply the check() target '$target'."
                continue 2
            fi
        done
        # A single-suffix rule such as '.sh:' applies only when its source file is delivered.
        for pattern in "${suffix_rules[@]}"; do
            git -C "$PROJECT_ROOT" cat-file -e "${git_ref}:$prefix$goal$pattern" 2>/dev/null || continue
            shipped=0
            _aur_path_is_shipped "$prefix$goal$pattern" || shipped=$?
            if (( shipped != 1 )) || [[ "$ref" == HEAD ]]; then
                warn "[aur] The suffix rule '$pattern' in $found at ${ref} may build the check() target '$target' from $goal$pattern."
                continue 2
            fi
        done
        err "$msg"
        exit 1
    done
}

# Usage: aur_check_make_targets [ref commit [check-body]]
# An empty ref means the version tag or HEAD. Without a body, check() is read from PKGBUILD0.
aur_check_make_targets() {
    # The command and Makefile readers share this revision, including for subdirectories.
    local ref git_ref body
    # [a-z] in a Turkish locale does not match ASCII i.
    local LC_ALL=C
    if (( $# > 2 )); then
        body="$3"
    else
        [[ -f "${PKGBUILD0:-}" ]] || return 0
        # Let the shell tokenizer find the closing brace outside quotes and heredocs.
        body=$(awk '
            found { print; next }
            /^[[:space:]]*check[[:space:]]*\([[:space:]]*\)[[:space:]]*(\{.*)?$/ {
                check = 1; sub(/^[^{]*/, "")
            }
            check && /^[[:space:]]*\{/ { found = 1; print substr($0, index($0, "{") + 1) }
        ' "$PKGBUILD0")
    fi
    [[ -n "$body" ]] || return 0

    if [[ -n "${1:-}" ]]; then
        ref="$1" git_ref="$2"
        if [[ -z "$git_ref" ]] || ! GIT_NO_LAZY_FETCH=1 git -C "$PROJECT_ROOT" cat-file -e "${git_ref}^{tree}" 2>>"$AURGEN_ERROR_LOG"; then
            warn "[aur] Cannot verify check() Make targets at $ref: the release tree is unavailable locally."
            return 0
        fi
        _aur_check_make_commands "$body"
        return
    fi
    for ref in "refs/tags/v${PKGVER}" "refs/tags/${PKGVER}" HEAD; do
        [[ "$ref" != HEAD || "${PKG_SOURCE:-release}" != archive ]] || break
        if git_ref=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "$ref" 2>>"$AURGEN_ERROR_LOG"); then
            ref="${ref#refs/tags/}"
            _aur_check_make_commands "$body"
            return
        fi
    done
    warn "[aur] Cannot resolve the source revision to verify check() Make targets."
}

# Parse top-level source/source_<arch> entries from a PKGBUILD without executing it.
# Tracks simple top-level scalar assignments (excluding source and source_<arch>)
# and expands $var, ${var}, and common pure-string parameter expansions in unquoted
# and double-quoted spans only. Prints optional "url\t<value>" followed by
# "<varname>\t<entry>" lines; exits non-zero on unclosed syntax or unsupported
# indexed/compound source assignments.
_aur_pkgbuild_source_entries() {
    local pkgbuild="$1" default_pkgname="${2:-}" pkgver_val="${3:-}"
    LC_ALL=C AURGEN_PARSE_PKGNAME="$default_pkgname" AURGEN_PARSE_PKGVER="$pkgver_val" \
        awk -v sq="'" "$_AWK_PKGBUILD_UNQUOTED"'
        function glob_to_re(pat,    i, n, c, re) {
            re = "^"
            n = length(pat)
            for (i = 1; i <= n; i++) {
                c = substr(pat, i, 1)
                if (c == "\\" && i < n) {
                    i++
                    c = substr(pat, i, 1)
                    if (index(".^$+*?()[]{}|\\", c) > 0) re = re "\\"
                    re = re c
                } else if (c == "*") {
                    re = re ".*"
                } else if (c == "?") {
                    re = re "."
                } else if (c == "[") {
                    return ""
                } else {
                    if (index(".^$+()[]{}|\\", c) > 0) re = re "\\"
                    re = re c
                }
            }
            return re "$"
        }
        function try_expand(s, pos, dq_mode,    n, j, k, c, vname, op, body, val, vlen, re, pat, rep, slash, idx, res, rest_s, sub_all) {
            n = length(s)
            if (substr(s, pos + 1, 1) == "{") {
                j = pos + 2
                if (j > n || substr(s, j, 1) !~ /^[A-Za-z_]$/) return 0
                vname = ""
                while (j <= n && substr(s, j, 1) ~ /^[A-Za-z0-9_]$/) {
                    vname = vname substr(s, j, 1)
                    j++
                }
                if (j > n) return 0
                if (substr(s, j, 1) == "}") {
                    if (!(vname in vars)) return 0
                    exp_val = vars[vname]
                    exp_len = j - pos + 1
                    return 1
                }
                k = j
                while (k <= n) {
                    c = substr(s, k, 1)
                    if (c == "\\" && k < n) { k += 2; continue }
                    if (c == "}") break
                    if (c == "$" || c == "`" || c == "{" || c == "\"" || c == sq) return 0
                    if (!dq_mode && c ~ /[[:space:]();&|]/) return 0
                    k++
                }
                if (k > n || substr(s, k, 1) != "}") return 0
                exp_len = k - pos + 1
                op = substr(s, j, 2)
                c = substr(s, j, 1)
                if (op == ":-") {
                    body = substr(s, j + 2, k - j - 2)
                    exp_val = ((vname in vars) && vars[vname] != "") ? vars[vname] : body
                    return 1
                }
                if (c == "-") {
                    body = substr(s, j + 1, k - j - 1)
                    exp_val = (vname in vars) ? vars[vname] : body
                    return 1
                }
                if (!(vname in vars)) return 0
                val = vars[vname]
                vlen = length(val)
                if (op == "##" || op == "%%") {
                    body = substr(s, j + 2, k - j - 2)
                    re = glob_to_re(body)
                    if (re == "") return 0
                    if (op == "##") {
                        for (idx = vlen; idx >= 0; idx--) {
                            if (substr(val, 1, idx) ~ re) { exp_val = substr(val, idx + 1); return 1 }
                        }
                    } else {
                        for (idx = 1; idx <= vlen + 1; idx++) {
                            if (substr(val, idx) ~ re) { exp_val = substr(val, 1, idx - 1); return 1 }
                        }
                    }
                    exp_val = val
                    return 1
                }
                if (c == "#" || c == "%") {
                    body = substr(s, j + 1, k - j - 1)
                    re = glob_to_re(body)
                    if (re == "") return 0
                    if (c == "#") {
                        for (idx = 0; idx <= vlen; idx++) {
                            if (substr(val, 1, idx) ~ re) { exp_val = substr(val, idx + 1); return 1 }
                        }
                    } else {
                        for (idx = vlen + 1; idx >= 1; idx--) {
                            if (substr(val, idx) ~ re) { exp_val = substr(val, 1, idx - 1); return 1 }
                        }
                    }
                    exp_val = val
                    return 1
                }
                if (c == "/") {
                    sub_all = (op == "//")
                    body = substr(s, j + (sub_all ? 2 : 1), k - j - (sub_all ? 2 : 1))
                    pat = ""; rep = ""; slash = 0
                    for (idx = 1; idx <= length(body); idx++) {
                        c = substr(body, idx, 1)
                        if (!slash && c == "\\" && idx < length(body)) {
                            idx++; pat = pat substr(body, idx, 1); continue
                        }
                        if (!slash && c == "/") { slash = 1; continue }
                        if (!slash) {
                            if (c == "*" || c == "?" || c == "[" || (idx == 1 && (c == "#" || c == "%"))) return 0
                            pat = pat c
                        } else {
                            rep = rep c
                        }
                    }
                    if (pat == "") return 0
                    if (!sub_all) {
                        idx = index(val, pat)
                        if (idx > 0) exp_val = substr(val, 1, idx - 1) rep substr(val, idx + length(pat))
                        else exp_val = val
                        return 1
                    }
                    res = ""; rest_s = val
                    while ((idx = index(rest_s, pat)) > 0) {
                        res = res substr(rest_s, 1, idx - 1) rep
                        rest_s = substr(rest_s, idx + length(pat))
                    }
                    exp_val = res rest_s
                    return 1
                }
                if (op == ",," && j + 2 == k) { exp_val = tolower(val); return 1 }
                if (op == "^^" && j + 2 == k) { exp_val = toupper(val); return 1 }
                if (c == "," && j + 1 == k) { exp_val = tolower(substr(val, 1, 1)) substr(val, 2); return 1 }
                if (c == "^" && j + 1 == k) { exp_val = toupper(substr(val, 1, 1)) substr(val, 2); return 1 }
                return 0
            }
            j = pos + 1
            if (j > n || substr(s, j, 1) !~ /^[A-Za-z_]$/) return 0
            vname = ""
            while (j <= n && substr(s, j, 1) ~ /^[A-Za-z0-9_]$/) {
                vname = vname substr(s, j, 1)
                j++
            }
            if (!(vname in vars)) return 0
            exp_val = vars[vname]
            exp_len = j - pos
            return 1
        }
        function start_var(name, append) {
            if (!(name in var_seen)) {
                var_seen[name] = 1
                var_order[++var_count] = name
            }
            if (!append) entry_count[name] = 0
            cur_var = name
        }
        function add_entry(w) {
            if (index(w, "\n") > 0 || index(w, "\t") > 0) {
                parse_err = 1
                return
            }
            entry_count[cur_var]++
            entries[cur_var, entry_count[cur_var]] = w
        }
        function parse_scalar(s,    i, n, c, nextc, out, sq_on, dq_on) {
            out = ""; sq_on = 0; dq_on = 0; n = length(s)
            for (i = 1; i <= n; i++) {
                c = substr(s, i, 1)
                if (sq_on) {
                    if (c == sq) sq_on = 0
                    else out = out c
                    continue
                }
                if (dq_on) {
                    if (c == "\\") {
                        nextc = substr(s, i + 1, 1)
                        if (nextc == "\"" || nextc == "\\" || nextc == "$" || nextc == "`") {
                            out = out nextc; i++
                        } else {
                            out = out c
                        }
                        continue
                    }
                    if (c == "\"") { dq_on = 0; continue }
                    if (c == "$" && try_expand(s, i, 1)) { out = out exp_val; i += exp_len - 1; continue }
                    out = out c
                    continue
                }
                if (c == sq) { sq_on = 1; continue }
                if (c == "\"") { dq_on = 1; continue }
                if (c == "\\") {
                    if (i < n) { out = out substr(s, i + 1, 1); i++ }
                    continue
                }
                if (c == "$" && try_expand(s, i, 0)) { out = out exp_val; i += exp_len - 1; continue }
                if (c ~ /[[:space:];&|]/) break
                out = out c
            }
            scalar_end_pos = i
            if (sq_on || dq_on) { scalar_bad = 1; return "" }
            scalar_bad = 0
            return out
        }
        function scan_func_line(s,    i, n, c, prev, line, j, delim, dsq, ddq, ch) {
            if (fn_heredoc != "") {
                line = s
                if (fn_heredoc_strip) sub(/^\t*/, "", line)
                if (line == fn_heredoc) { fn_heredoc = ""; fn_heredoc_strip = 0 }
                return
            }
            n = length(s); prev = ""
            for (i = 1; i <= n; i++) {
                c = substr(s, i, 1)
                if (fn_sq) {
                    if (c == sq) fn_sq = 0
                    prev = "_"; continue
                }
                if (fn_dq) {
                    if (c == "\\") { i++; prev = "_"; continue }
                    if (c == "\"") fn_dq = 0
                    prev = "_"; continue
                }
                if (c == sq) { fn_sq = 1; prev = "_"; continue }
                if (c == "\"") { fn_dq = 1; prev = "_"; continue }
                if (c == "\\") { i++; prev = "_"; continue }
                if (c == "#" && (prev == "" || prev ~ /[[:space:]();]/)) break
                if (fn_heredoc == "" && substr(s, i, 2) == "<<" && substr(s, i, 3) != "<<<") {
                    j = i + 2
                    fn_heredoc_strip = 0
                    if (substr(s, j, 1) == "-") { fn_heredoc_strip = 1; j++ }
                    while (j <= n && substr(s, j, 1) ~ /[ \t]/) j++
                    delim = ""; dsq = 0; ddq = 0
                    for (; j <= n; j++) {
                        ch = substr(s, j, 1)
                        if (dsq) { if (ch == sq) dsq = 0; else delim = delim ch; continue }
                        if (ddq) { if (ch == "\"") ddq = 0; else delim = delim ch; continue }
                        if (ch == sq) { dsq = 1; continue }
                        if (ch == "\"") { ddq = 1; continue }
                        if (ch == "\\" && j < n) { delim = delim substr(s, j + 1, 1); j++; continue }
                        if (ch ~ /[[:space:];&|<>()]/) break
                        delim = delim ch
                    }
                    if (delim != "") fn_heredoc = delim
                    i = j - 1; prev = "_"; continue
                }
                if (c == "{") { fn_depth++; fn_pending = 0 }
                else if (c == "}") {
                    if (fn_depth > 0) fn_depth--
                    if (fn_depth == 0) return
                }
                prev = c
            }
        }
        function scan_array_line(s,    i, n, c, nextc, tail, cont) {
            n = length(s); cont = 0
            for (i = 1; i <= n; i++) {
                c = substr(s, i, 1)
                if (in_sq) {
                    if (c == sq) in_sq = 0
                    else word = word c
                    continue
                }
                if (in_dq) {
                    if (c == "\\") {
                        if (i == n) { cont = 1; break }
                        nextc = substr(s, i + 1, 1)
                        if (nextc == "\"" || nextc == "\\" || nextc == "$" || nextc == "`") {
                            word = word nextc; i++
                        } else {
                            word = word c
                        }
                        continue
                    }
                    if (c == "\"") { in_dq = 0; continue }
                    if (c == "$" && try_expand(s, i, 1)) { word = word exp_val; i += exp_len - 1; continue }
                    word = word c
                    continue
                }
                if (c == sq) { in_sq = 1; in_word = 1; continue }
                if (c == "\"") { in_dq = 1; in_word = 1; continue }
                if (c == "\\") {
                    if (i == n) { cont = 1; break }
                    word = word substr(s, i + 1, 1); i++; in_word = 1; continue
                }
                if (c == "#" && !in_word) break
                if (c ~ /[[:space:]]/) {
                    if (in_word) { add_entry(word); word = ""; in_word = 0 }
                    continue
                }
                if (c == ")") {
                    if (in_word) { add_entry(word); word = ""; in_word = 0 }
                    in_array = 0
                    tail = substr(s, i + 1)
                    if (tail !~ /^[[:space:]]*(#.*)?$/ && unquoted(tail) ~ /(^|[;&|])[[:space:]]*source(_[A-Za-z0-9_]+)?(\[[^]]*\])?\+?=/) {
                        parse_err = 1
                    }
                    return
                }
                if (c == "(") { parse_err = 1; return }
                if (c == "$" && try_expand(s, i, 0)) { word = word exp_val; i += exp_len - 1; in_word = 1; continue }
                word = word c; in_word = 1
            }
            if (in_array) {
                if (in_sq || (in_dq && !cont)) {
                    word = word "\n"
                } else if (!cont && in_word) {
                    add_entry(word); word = ""; in_word = 0
                }
            }
        }
        BEGIN {
            if (ENVIRON["AURGEN_PARSE_PKGNAME"] != "") vars["pkgname"] = ENVIRON["AURGEN_PARSE_PKGNAME"]
            if (ENVIRON["AURGEN_PARSE_PKGVER"] != "")  vars["pkgver"]  = ENVIRON["AURGEN_PARSE_PKGVER"]
            pinned_pkgver = (ENVIRON["AURGEN_PARSE_PKGVER"] != "")
            fn_depth = 0; fn_pending = 0; fn_sq = 0; fn_dq = 0
            fn_heredoc = ""; fn_heredoc_strip = 0
            in_array = 0; in_sq = 0; in_dq = 0; in_word = 0; word = ""
            var_count = 0; parse_err = 0
        }
        {
            sub(/\r$/, "")
            if (parse_err) next
            if (in_array) {
                scan_array_line($0)
                next
            }
            if (fn_depth > 0) {
                scan_func_line($0)
                next
            }
            if (fn_pending) {
                if ($0 ~ /^[[:space:]]*(#.*)?$/) next
                scan_func_line($0)
                if (fn_depth == 0) fn_pending = 0
                next
            }
            u = unquoted($0)
            if (u ~ /^[[:space:]]*(function[[:space:]]+)?[A-Za-z_][A-Za-z0-9_@.+-]*[[:space:]]*\([[:space:]]*\)/ ||
                u ~ /^[[:space:]]*function[[:space:]]+[A-Za-z_][A-Za-z0-9_@.+-]*([[:space:]]|$|\{)/) {
                fn_pending = 1
                scan_func_line($0)
                next
            }
            if ($0 ~ /^[[:space:]]*source(_[A-Za-z0-9_]+)?\[[^]]*\][[:space:]]*\+?=/) {
                parse_err = 1
                next
            }
            if ($0 ~ /^[[:space:]]*source(_[A-Za-z0-9_]+)?\+?=/) {
                line = $0
                sub(/^[[:space:]]*/, "", line)
                eq = index(line, "=")
                lhs = substr(line, 1, eq - 1)
                rest = substr(line, eq + 1)
                append = (substr(lhs, length(lhs), 1) == "+")
                if (append) lhs = substr(lhs, 1, length(lhs) - 1)
                if (substr(rest, 1, 1) == "(") {
                    start_var(lhs, append)
                    in_array = 1; in_sq = 0; in_dq = 0; in_word = 0; word = ""
                    scan_array_line(substr(rest, 2))
                } else if (append) {
                    parse_err = 1
                } else {
                    start_var(lhs, 0)
                    if (rest !~ /^[[:space:]]*(#.*)?$/) {
                        if (substr(rest, 1, 1) ~ /[[:space:]]/) {
                            parse_err = 1
                        } else {
                            val = parse_scalar(rest)
                            tail = substr(rest, scalar_end_pos)
                            if (scalar_bad || tail !~ /^[[:space:]]*(#.*)?$/) parse_err = 1
                            else add_entry(val)
                        }
                    }
                }
                next
            }
            if ($0 ~ /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*\+?=/) {
                line = $0
                sub(/^[[:space:]]*/, "", line)
                eq = index(line, "=")
                lhs = substr(line, 1, eq - 1)
                rest = substr(line, eq + 1)
                append = (substr(lhs, length(lhs), 1) == "+")
                if (append) lhs = substr(lhs, 1, length(lhs) - 1)
                protected_var = (lhs == "pkgname" || (pinned_pkgver && lhs == "pkgver"))
                if (substr(rest, 1, 1) == "(") {
                    if (!protected_var) delete vars[lhs]
                } else {
                    val = parse_scalar(rest)
                    tail = substr(rest, scalar_end_pos)
                    if (!scalar_bad && tail ~ /^[[:space:]]*(#.*)?$/) {
                        # Appends extend a tracked value only; an untracked or
                        # invalidated variable stays unknown.
                        if (append) {
                            if (!(lhs in vars)) next
                            val = vars[lhs] val
                        }
                        if (!(pinned_pkgver && lhs == "pkgver") && (lhs != "pkgname" || val != "")) {
                            vars[lhs] = val
                        }
                        next
                    }
                    # Anything not fully parsed (command substitution, compound
                    # or multiline values) leaves the variable value unknown.
                    if (!protected_var) delete vars[lhs]
                }
            }
            if (u ~ /(^|[;&|])[[:space:]]*source(_[A-Za-z0-9_]+)?(\[[^]]*\])?\+?=/) {
                parse_err = 1
                next
            }
        }
        END {
            if (parse_err || in_array || in_sq || in_dq) exit 2
            if (("url" in vars) && vars["url"] != "" && index(vars["url"], "\n") == 0 && index(vars["url"], "\t") == 0) {
                print "url\t" vars["url"]
            }
            for (vi = 1; vi <= var_count; vi++) {
                vn = var_order[vi]
                for (ei = 1; ei <= entry_count[vn]; ei++) {
                    print vn "\t" entries[vn, ei]
                }
            }
        }
    ' "$pkgbuild"
}

# Normalize a repository URL (http(s)/git/ssh) to "host/path" without scheme,
# VCS prefix, userinfo, query/fragment, trailing slashes, or trailing .git.
_aur_normalize_repo_id() {
    local raw="$1" rest="" host="" path=""
    case "$raw" in
        git+*|svn+*|hg+*|bzr+*|fossil+*) raw="${raw#*+}" ;;
    esac
    raw="${raw%%[?#]*}"
    [[ "$raw" == *://* ]] || return 1
    rest="${raw#*://}"
    host="${rest%%/*}"
    if [[ "$rest" == */* ]]; then
        path="${rest#*/}"
    fi
    host="${host##*@}"
    [[ -n "$host" ]] || return 1
    host=$(LC_ALL=C tr '[:upper:]' '[:lower:]' <<< "$host")
    case "$host" in
        www.github.com|ssh.github.com|codeload.github.com) host="github.com" ;;
    esac
    while [[ "$path" == */ ]]; do
        path="${path%/}"
    done
    path="${path%.git}"
    while [[ "$path" == */ ]]; do
        path="${path%/}"
    done
    while [[ "$path" == *//* ]]; do
        path="${path//\/\//\/}"
    done
    if [[ "$host" == "github.com" ]]; then
        path=$(LC_ALL=C tr '[:upper:]' '[:lower:]' <<< "$path")
    fi
    if [[ -n "$path" ]]; then
        printf '%s/%s\n' "$host" "$path"
    else
        printf '%s\n' "$host"
    fi
}

# Extract the tag from the portion after /archive/ or /archive/refs/tags/.
# When allow_two_seg is 1, <tag>/<file>.<ext> yields <tag> (GitHub two-segment idiom).
_aur_archive_rest_to_tag() {
    local _art_rest="$1" _art_two_seg="$2" _art_out="$3" _art_tag=""
    if (( _art_two_seg )) && [[ "$_art_rest" == */* && "${_art_rest#*/}" != */* ]]; then
        case "$_art_rest" in
            *.tar.gz|*.tar.bz2|*.tar.xz|*.tar.zst|*.tgz|*.zip)
                printf -v "$_art_out" '%s' "${_art_rest%%/*}"
                return 0
                ;;
        esac
    fi
    case "$_art_rest" in
        *.tar.gz)  _art_tag="${_art_rest%.tar.gz}" ;;
        *.tar.bz2) _art_tag="${_art_rest%.tar.bz2}" ;;
        *.tar.xz)  _art_tag="${_art_rest%.tar.xz}" ;;
        *.tar.zst) _art_tag="${_art_rest%.tar.zst}" ;;
        *.tgz)     _art_tag="${_art_rest%.tgz}" ;;
        *.zip)     _art_tag="${_art_rest%.zip}" ;;
        *)         _art_tag="$_art_rest" ;;
    esac
    printf -v "$_art_out" '%s' "$_art_tag"
}

# Extract the tag (and optional repository base URL) named by a tag-archive URL.
# Returns 1 when the URL is not a tag-archive URL.
_aur_extract_archive_tag() {
    local _eat_url="${1%%[?#]*}" _eat_tag_var="$2" _eat_base_var="${3:-}"
    local _eat_path="" _eat_rest="" _eat_base="" _eat_prefix="" _eat_two_seg=0
    case "$_eat_url" in
        *://*/archive/refs/tags/*)
            _eat_base="${_eat_url%%/archive/refs/tags/*}"
            _eat_rest="${_eat_url#*/archive/refs/tags/}"
            ;;
        *://*/-/archive/*/*)
            _eat_base="${_eat_url%%/-/archive/*}"
            _eat_rest="${_eat_url#*/-/archive/}"
            printf -v "$_eat_tag_var" '%s' "${_eat_rest%%/*}"
            [[ -z "$_eat_base_var" ]] || printf -v "$_eat_base_var" '%s' "$_eat_base"
            return 0
            ;;
        *://*/*/*/*)
            local _eat_scheme="${_eat_url%%://*}" _eat_host _eat_owner _eat_repo
            _eat_path="${_eat_url#*://}"
            # Strip host/owner/repo/ so a repository named "archive" is not matched.
            _eat_host="${_eat_path%%/*}"; _eat_path="${_eat_path#*/}"
            _eat_owner="${_eat_path%%/*}"; _eat_path="${_eat_path#*/}"
            _eat_repo="${_eat_path%%/*}"; _eat_path="${_eat_path#*/}"
            _eat_base="${_eat_scheme}://${_eat_host}/${_eat_owner}/${_eat_repo}"
            while [[ "$_eat_path" == /* ]]; do
                _eat_path="${_eat_path#/}"
            done
            case "$_eat_path" in
                tar.gz/*|zip/*)
                    [[ "${_eat_host,,}" == codeload.github.com ]] || return 1
                    _eat_rest="${_eat_path#*/}"
                    printf -v "$_eat_tag_var" '%s' "${_eat_rest#refs/tags/}"
                    [[ -z "$_eat_base_var" ]] || printf -v "$_eat_base_var" '%s' "$_eat_base"
                    return 0
                    ;;
                archive/*)
                    _eat_rest="${_eat_path#archive/}"
                    _eat_two_seg=1
                    ;;
                tarball/*)
                    printf -v "$_eat_tag_var" '%s' "${_eat_path#tarball/}"
                    [[ -z "$_eat_base_var" ]] || printf -v "$_eat_base_var" '%s' "$_eat_base"
                    return 0
                    ;;
                zipball/*)
                    printf -v "$_eat_tag_var" '%s' "${_eat_path#zipball/}"
                    [[ -z "$_eat_base_var" ]] || printf -v "$_eat_base_var" '%s' "$_eat_base"
                    return 0
                    ;;
                *)
                    # Handle unresolved variable prefixes like https://github.com/$_slug/archive/...
                    if [[ "$_eat_url" == */archive/* ]] && { _eat_prefix="${_eat_url%%/archive/*}"; [[ "$_eat_prefix" == *'$'* || "$_eat_prefix" == *'`'* ]]; }; then
                        _eat_base="$_eat_prefix"
                        _eat_rest="${_eat_url#*/archive/}"
                        _eat_two_seg=1
                    elif [[ "$_eat_url" == */tarball/* ]] && { _eat_prefix="${_eat_url%%/tarball/*}"; [[ "$_eat_prefix" == *'$'* || "$_eat_prefix" == *'`'* ]]; }; then
                        printf -v "$_eat_tag_var" '%s' "${_eat_url#*/tarball/}"
                        [[ -z "$_eat_base_var" ]] || printf -v "$_eat_base_var" '%s' "$_eat_prefix"
                        return 0
                    elif [[ "$_eat_url" == */zipball/* ]] && { _eat_prefix="${_eat_url%%/zipball/*}"; [[ "$_eat_prefix" == *'$'* || "$_eat_prefix" == *'`'* ]]; }; then
                        printf -v "$_eat_tag_var" '%s' "${_eat_url#*/zipball/}"
                        [[ -z "$_eat_base_var" ]] || printf -v "$_eat_base_var" '%s' "$_eat_prefix"
                        return 0
                    else
                        return 1
                    fi
                    ;;
            esac
            ;;
        *)
            # Unresolved variable prefix without a visible scheme (e.g. $_base/archive/refs/tags/v1.0.0.tar.gz).
            if [[ "$_eat_url" == */archive/refs/tags/* ]] && { _eat_prefix="${_eat_url%%/archive/refs/tags/*}"; [[ "$_eat_prefix" == *'$'* || "$_eat_prefix" == *'`'* ]]; }; then
                _eat_base="$_eat_prefix"
                _eat_rest="${_eat_url#*/archive/refs/tags/}"
            elif [[ "$_eat_url" == */-/archive/*/* ]] && { _eat_prefix="${_eat_url%%/-/archive/*}"; [[ "$_eat_prefix" == *'$'* || "$_eat_prefix" == *'`'* ]]; }; then
                _eat_base="$_eat_prefix"
                _eat_rest="${_eat_url#*/-/archive/}"
                printf -v "$_eat_tag_var" '%s' "${_eat_rest%%/*}"
                [[ -z "$_eat_base_var" ]] || printf -v "$_eat_base_var" '%s' "$_eat_base"
                return 0
            elif [[ "$_eat_url" == */archive/* ]] && { _eat_prefix="${_eat_url%%/archive/*}"; [[ "$_eat_prefix" == *'$'* || "$_eat_prefix" == *'`'* ]]; }; then
                _eat_base="$_eat_prefix"
                _eat_rest="${_eat_url#*/archive/}"
                _eat_two_seg=1
            elif [[ "$_eat_url" == */tarball/* ]] && { _eat_prefix="${_eat_url%%/tarball/*}"; [[ "$_eat_prefix" == *'$'* || "$_eat_prefix" == *'`'* ]]; }; then
                printf -v "$_eat_tag_var" '%s' "${_eat_url#*/tarball/}"
                [[ -z "$_eat_base_var" ]] || printf -v "$_eat_base_var" '%s' "$_eat_prefix"
                return 0
            elif [[ "$_eat_url" == */zipball/* ]] && { _eat_prefix="${_eat_url%%/zipball/*}"; [[ "$_eat_prefix" == *'$'* || "$_eat_prefix" == *'`'* ]]; }; then
                printf -v "$_eat_tag_var" '%s' "${_eat_url#*/zipball/}"
                [[ -z "$_eat_base_var" ]] || printf -v "$_eat_base_var" '%s' "$_eat_prefix"
                return 0
            else
                return 1
            fi
            ;;
    esac
    _aur_archive_rest_to_tag "$_eat_rest" "$_eat_two_seg" "$_eat_tag_var"
    [[ -z "$_eat_base_var" ]] || printf -v "$_eat_base_var" '%s' "$_eat_base"
}

# Return 0 when the normalized repo ID of $1 matches any ID in the remaining args.
_aur_repo_matches_any() {
    local candidate="$1" norm_id="" proj_repo=""
    shift
    norm_id=$(_aur_normalize_repo_id "$candidate") || return 1
    for proj_repo in "$@"; do
        [[ "$norm_id" == "$proj_repo" ]] && return 0
    done
    return 1
}

# Fill the caller's project_repos from the recipe URL and configured GitHub names.
_aur_project_repos() {
    local pkg_url="$1" norm_id=""
    if [[ -n "$pkg_url" ]] && norm_id=$(_aur_normalize_repo_id "$pkg_url"); then
        project_repos+=("$norm_id")
    fi
    local gh_owner="${GH_USER:-}" gh_repo="${repo_name:-${REPO_NAME:-${PKGNAME:-}}}"
    if [[ -n "$gh_owner" && -n "$gh_repo" ]] && norm_id=$(_aur_normalize_repo_id "https://github.com/${gh_owner}/${gh_repo}"); then
        project_repos+=("$norm_id")
    fi
    if [[ -n "$gh_owner" && -n "${GH_REPO:-}" && "${GH_REPO:-}" != "$gh_repo" ]] &&
        norm_id=$(_aur_normalize_repo_id "https://github.com/${gh_owner}/${GH_REPO}"); then
        project_repos+=("$norm_id")
    fi
}

# Refuse a PKGBUILD.0 whose retained source= disagrees with package.source or the release tag.
_aur_validate_recipe_source_tag() {
    local pkgbuild="$1" kind="$2" expected_tag="$3"
    local raw_entries="" parse_rc=0
    raw_entries=$(_aur_pkgbuild_source_entries "$pkgbuild" "${PKGNAME:-}" "${PKGVER:-}") || parse_rc=$?
    if (( parse_rc != 0 )); then
        err "[aur] Could not parse source entries in $pkgbuild"
        return 1
    fi

    local pkg_url=""
    if [[ "$raw_entries" == url$'\t'* ]]; then
        pkg_url="${raw_entries%%$'\n'*}"
        pkg_url="${pkg_url#url$'\t'}"
        if [[ "$raw_entries" == *$'\n'* ]]; then
            raw_entries="${raw_entries#*$'\n'}"
        else
            raw_entries=""
        fi
    fi

    local -a project_repos=()
    _aur_project_repos "$pkg_url"

    # On dry runs before any version tag exists locally (or in tagless shallow clones),
    # version_tag_name() falls back to v$PKGVER; accept bare $PKGVER archives too.
    local allow_bare_tag=0
    if [[ "$kind" == "archive" ]] && (( ${dry_run:-0} == 1 )) &&
        [[ -n "${PROJECT_ROOT:-}" && -n "${PKGVER:-}" ]] &&
        ! git -C "$PROJECT_ROOT" show-ref --verify --quiet "refs/tags/v${PKGVER}" &&
        ! git -C "$PROJECT_ROOT" show-ref --verify --quiet "refs/tags/${PKGVER}"; then
        allow_bare_tag=1
    fi

    # A release asset or another ref's archive of the project is a companion source: it is
    # an error only when no project entry fetches the expected tag.
    local varname entry url entry_tag entry_repo_base is_proj check_archive entry_err is_companion fetches_expected
    local has_remote=0 has_expected_tag=0 has_project_tag=0 project_err="" companion_err="" other_err=""
    local signed_tag_re_frag='^([^#?]+)#tag=([^#?&]+)\?signed$'
    local signed_tag_re_query='^([^#?]+)\?signed#tag=([^#?&]+)$'

    while IFS=$'\t' read -r varname entry; do
        [[ -n "$varname" ]] || continue
        url="${entry#*::}"
        # "<url>"{,.sig} names the file itself and its signature.
        url="${url%\{,*\}}"
        is_proj=0
        check_archive=0
        entry_err=""
        is_companion=0
        fetches_expected=0
        case "$url" in
            git+*|git://*)
                has_remote=1
                if _aur_repo_matches_any "$url" ${project_repos[@]+"${project_repos[@]}"}; then
                    is_proj=1
                fi
                if [[ "$kind" != "signed-tag" ]]; then
                    entry_err="[aur] $pkgbuild ${varname} entry '${entry}' uses a git VCS URL in ${kind} mode"
                elif [[ "$url" =~ $signed_tag_re_frag || "$url" =~ $signed_tag_re_query ]]; then
                    entry_tag="${BASH_REMATCH[2]}"
                    if [[ "$entry_tag" == *'$'* || "$entry_tag" == *'`'* ]]; then
                        entry_err="[aur] $pkgbuild ${varname} entry '${entry}' contains an unresolved variable; expected signed tag ${expected_tag}"
                    elif [[ "$entry_tag" != "$expected_tag" ]]; then
                        entry_err="[aur] $pkgbuild ${varname} fetches tag ${entry_tag}, which disagrees with release tag ${expected_tag}"
                    else
                        fetches_expected=1
                    fi
                else
                    entry_err="[aur] $pkgbuild ${varname} entry '${entry}' must fetch signed git tag ${expected_tag} (#tag=${expected_tag}?signed)"
                fi
                ;;
            svn+*|hg+*|bzr+*|fossil+*)
                has_remote=1
                if _aur_repo_matches_any "$url" ${project_repos[@]+"${project_repos[@]}"}; then
                    is_proj=1
                fi
                entry_err="[aur] $pkgbuild ${varname} entry '${entry}' uses an unsupported VCS URL in ${kind} mode"
                ;;
            */releases/download/*)
                has_remote=1
                if _aur_repo_matches_any "${url%%/releases/download/*}" ${project_repos[@]+"${project_repos[@]}"}; then
                    is_proj=1
                fi
                is_companion=1
                entry_err="[aur] $pkgbuild ${varname} entry '${entry}' uses a release download URL in ${kind} mode"
                ;;
            *://*)
                has_remote=1
                entry_tag="" entry_repo_base=""
                if _aur_extract_archive_tag "$url" entry_tag entry_repo_base; then
                    check_archive=1
                fi
                ;;
            */archive/*|*/tarball/*|*/zipball/*|*#tag=*)
                entry_tag="" entry_repo_base=""
                if _aur_extract_archive_tag "$url" entry_tag entry_repo_base; then
                    has_remote=1
                    check_archive=1
                else
                    is_proj=1
                    entry_err="[aur] $pkgbuild ${varname} entry '${entry}' cannot be verified against release tag ${expected_tag}"
                fi
                ;;
        esac
        if (( check_archive )); then
            if _aur_repo_matches_any "$entry_repo_base" ${project_repos[@]+"${project_repos[@]}"}; then
                is_proj=1
            fi
            if [[ "$entry_tag" != "$expected_tag" && "$entry_tag" != *'$'* && "$entry_tag" != *'`'* ]]; then
                is_companion=1
            fi
            if [[ "$kind" != "archive" ]]; then
                entry_err="[aur] $pkgbuild ${varname} entry '${entry}' uses an archive URL in ${kind} mode"
            elif [[ "$entry_tag" == *'$'* || "$entry_tag" == *'`'* ]]; then
                entry_err="[aur] $pkgbuild ${varname} entry '${entry}' contains an unresolved variable; expected tag ${expected_tag}"
            elif [[ "$entry_tag" != "$expected_tag" ]] && [[ "$allow_bare_tag" != 1 || "$entry_tag" != "${PKGVER:-}" ]]; then
                entry_err="[aur] $pkgbuild ${varname} fetches tag ${entry_tag}, which disagrees with release tag ${expected_tag}"
            else
                fetches_expected=1
            fi
        fi
        if (( fetches_expected )); then
            has_expected_tag=1
            (( ! is_proj )) || has_project_tag=1
        fi
        if [[ -n "$entry_err" ]]; then
            if (( is_proj && is_companion )); then
                [[ -n "$companion_err" ]] || companion_err="$entry_err"
            elif (( is_proj )); then
                [[ -n "$project_err" ]] || project_err="$entry_err"
            else
                [[ -n "$other_err" ]] || other_err="$entry_err"
            fi
        fi
    done <<< "$raw_entries"

    if [[ -z "$project_err" ]] && (( ! has_project_tag )); then
        project_err="$companion_err"
    fi
    if [[ -n "$project_err" ]]; then
        err "$project_err"
        return 1
    fi
    if (( ! has_remote )); then
        err "[aur] $pkgbuild has no remote source URL for ${kind} mode (expected tag ${expected_tag})"
        return 1
    fi
    if (( ! has_expected_tag )); then
        if [[ -n "$other_err" ]]; then
            err "$other_err"
            return 1
        fi
        if [[ "$kind" == archive ]]; then
            err "[aur] $pkgbuild has no archive source for tag ${expected_tag}"
            return 1
        fi
        if [[ "$kind" == "signed-tag" ]] && (( ! ${dry_run:-0} )); then
            err "[aur] $pkgbuild has no signed git tag source for tag ${expected_tag}"
            return 1
        fi
    fi
    return 0
}
