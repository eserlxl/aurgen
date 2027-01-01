#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.
#
# Shipped scripts contribute depends: the interpreter, mapped commands, and
# configured entries. Unmapped commands, the stdlib, and tests/doc trees do not.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-runtime-deps.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_CACHE_HOME="$tmp/cache"
export XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
unset AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

fail() {
    echo "$1"
    # A second argument names a file with the captured output that explains the failure.
    if [[ -n "${2:-}" && -f "$2" ]]; then
        cat "$2"
    fi
    exit 1
}

# Names of the commands a script runs, and of those it checks for.
_shell_commands() {
    _shell_command_usage "$1" | awk '$1 == "call" || $1 == "external" || $1 == "guarded" { sub(/^.*\//, "", $2); print $2 }'
}
_shell_guarded_commands() {
    _shell_command_usage "$1" | awk '$1 == "optional" || $1 == "required" { sub(/^.*\//, "", $2); print $2 }'
}

repo="$tmp/repo"
stub="$tmp/bin"
mkdir -p "$HOME" "$stub" "$repo/bin" "$repo/tests" "$repo/test" "$repo/docs" "$repo/doc" "$repo/aur"
printf '#!/bin/bash\nexit 0\n' > "$stub/gh"
chmod +x "$stub/gh"

if (
    export PROJECT_ROOT="$repo"
    # shellcheck disable=SC2034 # the standalone detector reads the array
    PKG_INSTALL_VARS=(UNITDIR=/usr/lib/systemd/system "DESTDIR=$tmp/override")
    cd "$ROOT" || exit 1
    # shellcheck source=../lib/detect-deps.sh
    source lib/detect-deps.sh || exit 1
    cd "$repo" || exit 1
    _runtime_collect_files() { : > "$tmp/destdir-scan"; _RUNTIME_FILES=(); }
    detect_runtime_deps
) >"$tmp/destdir.out" 2>"$tmp/destdir.err"; then
    fail "detect_runtime_deps accepted DESTDIR"
fi
grep -Eq 'package\.install_vars.*DESTDIR' "$tmp/destdir.err" || fail "missing detector DESTDIR diagnostic" "$tmp/destdir.err"
[[ ! -e "$tmp/destdir-scan" ]] || fail "detect_runtime_deps scanned files with a reserved install variable"

# No timing threshold: an ordinary asset should never reach the interpreter parser.
printf '<svg/>\n' > "$repo/logo.svg"
printf 'jq .\n' > "$repo/filter.bash"
if ! (
    export PROJECT_ROOT="$repo" AURGEN_ERROR_LOG="$tmp/asset.log" color_enabled=0
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh"
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh"
    _runtime_collect_files() { _RUNTIME_FILES=("$repo/logo.svg" "$repo/filter.bash"); }
    _shebang_program() { if [[ "$1" == '<svg/>' ]]; then touch "$tmp/parsed-asset"; fi; }
    [[ "$(detect_runtime_deps)" == 'jq ' && ! -e "$tmp/parsed-asset" ]]
); then
    fail "runtime scan parsed a non-script asset or skipped a .bash file"
fi

# Inside a case arm, $(...) and subshells run; only the arm's pattern is stripped.
# An array, a function definition, an =~ group and (( )) are not commands.
repo9="$tmp/repo-case-subshell"
mkdir -p "$repo9"
cat >| "$repo9/run.sh" <<'EOF'
#!/bin/bash
case "$1" in
    fetch)
        out=$(wget https://example.com)
        (cd dir && tar xf a.tar)
        ;;
    (a|b)
        ;;
esac
case "$x" in a) : ;; (gcc|sudo) : ;; esac
case "$x" in a) : ;& (gcc|sudo) : ;; esac
case "$x" in a) : ;;& (gcc|sudo) : ;; esac
case "$x" in a) :; (jq);; esac
EOF
cat >| "$repo9/after-esac.sh" <<'EOF'
case "$x" in a) : ;; esac; (cd /tmp && jq)
EOF
cat >| "$repo9/after-nested-esac.sh" <<'EOF'
case $a in x) case $b in y) : ;; esac; cat <(jq .) ;; esac
EOF
cat >| "$repo9/same-line-arms.sh" <<'EOF'
case "$x" in a) : ;; (gcc|sudo) jq . ;; esac
EOF
cat >| "$repo9/same-line-subshell.sh" <<'EOF'
case $x in a) (jq . f) ;; esac
EOF
cat >| "$repo9/function-array.sh" <<'EOF'
f() (cd x)
arr=(a b)
EOF
cat >| "$repo9/arm-after-substitution.sh" <<'EOF'
case $x in a) case $y in b) :;; esac; cat <(:);; (curl|wget) :;; esac
EOF
cat >| "$repo9/shapes.sh" <<'EOF'
#!/bin/bash
deps=(jq tar)
sort() { :; }
build() {
    make
}
if [[ $f =~ (gzip|xz) ]]; then :; fi
(( i++ ))
(( (i++) | (j++) ))
if [[ $f =~ (gzip|(xz)) ]]; then :; fi
if [[ $f =~ (gzip|tar|xz) ]]; then :; fi
if [[ $f =~ (gzip|(tar|xz)) ]]; then :; fi
if [[ $f =~ [[:space:]](gzip|tar|xz) ]]; then :; fi
if [[ $f =~ [[:space:]](gzip|(tar|xz)) ]]; then :; fi
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$repo9/run.sh")" || exit 1
    printf '%s\n' "$cmds"
    grep -F -x -q wget <<< "$cmds" || exit 1
    grep -F -x -q cd <<< "$cmds" || exit 1
    grep -F -x -q tar <<< "$cmds" || exit 1
    ! grep -F -x -q fetch <<< "$cmds" || exit 1
    ! grep -F -x -q a <<< "$cmds" || exit 1
    ! grep -F -x -q b <<< "$cmds" || exit 1
    ! grep -F -x -q gcc <<< "$cmds" || exit 1
    ! grep -F -x -q sudo <<< "$cmds" || exit 1
    grep -F -x -q jq <<< "$cmds" || exit 1
    # A here-document inside "$(...)" is data, not commands.
    printf '%s\n' '#!/bin/bash' 'msg="$(cat <<EOF' 'python3 is only text here' 'EOF' ')"' 'jq .' >| "$repo9/dq-heredoc.sh"
    cmds="$(_shell_commands "$repo9/dq-heredoc.sh")" || exit 1
    [[ "$cmds" == $'cat\njq' ]] || { printf 'dq-heredoc commands: %s\n' "$cmds"; exit 1; }
    cmds="$(_shell_commands "$repo9/after-esac.sh")" || exit 1
    [[ "$cmds" == $'cd\njq' ]] || exit 1
    cmds="$(_shell_commands "$repo9/after-nested-esac.sh")" || exit 1
    [[ "$cmds" == $'jq\ncat' ]] || exit 1
    cmds="$(_shell_commands "$repo9/same-line-arms.sh")" || exit 1
    [[ "$cmds" == jq ]] || exit 1
    cmds="$(_shell_commands "$repo9/same-line-subshell.sh")" || exit 1
    [[ "$cmds" == jq ]] || exit 1
    cmds="$(_shell_commands "$repo9/function-array.sh")" || exit 1
    [[ "$cmds" == cd ]] || exit 1
    cmds="$(_shell_commands "$repo9/arm-after-substitution.sh")" || exit 1
    [[ "$cmds" == cat ]] || exit 1
    plain="$(_shell_commands "$repo9/shapes.sh")" || exit 1
    printf '%s\n' "$plain"
    [[ "$plain" == make ]] || exit 1
    exit 0
) >|"$tmp/src9.out" 2>|"$tmp/src9.err"; then
    echo 'commands inside $(...) or subshells in a case branch were lost, or patterns were kept'
    cat "$tmp/src9.out"
    cat "$tmp/src9.err"
    exit 1
fi

# POSIX classes outside [[ ]], ANSI-C quotes and quotes nested in "${...}" leave the
# test and quote state balanced, so later commands, pipes and case arms stay visible.
cat >| "$tmp/quote-state.sh" <<'EOF'
x=${x//[[:space:]]/}
printf x | jq .
y=${y//[[ ]/_}
printf y | jq .
case "$1" in [[:digit:]]*) curl -s u ;; esac
case "$1" in
    [[:alpha:]]*) gzip a ;;
    [[:digit:]]) (xz a) ;;
esac
msg=$'Don\'t forget'
jq .
val="${var//"'"/}"
curl u
val="${a:-"${b:-$(tar xf a)}"}" n="${#arr[@]}"; jq .
msg=$'it\'s'; cat <<END
wget is only text here
END
val="${var//"'"/}"; cat <<END
wget is only text here
END
if [[ $x =~ [[:space:]](gzip|(tar|xz)) ]]; then curl u; fi
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$tmp/quote-state.sh")" || exit 1
    printf '%s\n' "$cmds"
    [[ "$cmds" == $'printf\njq\nprintf\njq\ncurl\ngzip\nxz\njq\ncurl\ntar\njq\ncat\ncat\ncurl' ]] || exit 1
    exit 0
) >|"$tmp/src-quote-state.out" 2>|"$tmp/src-quote-state.err"; then
    echo "POSIX classes, ANSI-C quotes or quotes inside \"\${...}\" corrupted the scanner state"
    cat "$tmp/src-quote-state.out"
    cat "$tmp/src-quote-state.err"
    exit 1
fi

# A command word that is only a variable is an unknown command: its argument is not one.
# A variable that holds sudo or the like is the exception. Every rsync and patch is data.
cat >| "$tmp/variable-command.sh" <<'EOF'
"$engine" rsync
"$git_bin" patch
$engine rsync
${engine} rsync
"${engine:-docker}" rsync
"${engine:-$(uname a)}" rsync
${engine:-$(uname b)} rsync
"${cmd[0]}" rsync
"$@" rsync
if ! "$engine" rsync; then "$engine" patch || zip a; fi
(exec "$engine" rsync)
"$engine" \
    rsync
x=$("$engine" rsync); ("$engine" patch)
"$SUDO" tar a
$SUDO tar b
"${SUDO:-}" tar c
${SUDO:+sudo} tar d
"${sudo_cmd[@]}" tar e
"$DOAS" tar f
A="$x" B=${y:-a rsync} jq a
(exec -a "$name" jq b)
timeout "$limit" jq c
timeout ${limit} jq d
nice "$engine" rsync
env "$@" jq e
sudo "${opts[@]}" jq f
case "$x" in a) curl a ;; "$b"|"$c") "$engine" rsync ;; esac
case "${x:-$(uname c)}" in a) curl b ;; esac
case ${x#*(} in a) curl c ;; esac
${prefix}rsync a
${prefix}/usr/bin/rsync a
x=${a:-$(sort f)} gzip a
x=${y:-'}('} gzip b
x=${y:-$'\'}('} gzip c
x=${y:-"}("} gzip d
x=$(( ${y#*(} + ${z:-1<<2} )); gzip e
n=${#list[@]}; cat <<END
rsync is only text here
END
list=(${x%)*}
    rsync
)
xz a
EOF
# The "(" of ${y#*(} does not keep the subshell open, so its guard ends with it.
cat >| "$tmp/expansion-parenthesis.sh" <<'EOF'
( command -v jq || exit 0; x=${y#*(}; jq . f )
jq . g
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$tmp/variable-command.sh")" || exit 1
    printf '%s\n' "$cmds"
    [[ "$(tr '\n' ' ' <<< "$cmds")" == "uname uname zip tar tar tar tar tar tar jq jq timeout jq timeout jq nice env jq sudo jq curl uname curl curl sort gzip gzip gzip gzip gzip cat xz " ]] || exit 1
    usage="$(_shell_command_usage "$tmp/expansion-parenthesis.sh")" || exit 1
    printf '%s\n' "$usage"
    [[ "$usage" == $'call command\ncall exit\nguarded jq\ncall jq\noptional jq' ]] || exit 1
    exit 0
) >|"$tmp/src-variable-command.out" 2>|"$tmp/src-variable-command.err"; then
    echo "the argument of a variable command became a command, or an expansion's parenthesis kept a subshell open"
    cat "$tmp/src-variable-command.out"
    cat "$tmp/src-variable-command.err"
    exit 1
fi

# A [[ test after a case pattern or after several keywords still hides its regex
# alternation, so the middle alternatives never come out as commands.
cat >| "$tmp/test-after-keywords.sh" <<'EOF'
case "$1" in
    -m|--mode) [[ "$2" =~ ^(curl|wget|aria2c)$ ]] || jq . ;;
    a) if [[ $1 =~ (gzip|xz|zstd) ]]; then tar xf a; fi ;;
esac
for f in *; do if [[ $f =~ (jpg|png|gif) ]]; then convert "$f"; fi; done
if true; then :; else if [[ $x =~ (bzip2|lz4|lzop) ]]; then curl u; fi; fi
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$tmp/test-after-keywords.sh")" || exit 1
    printf '%s\n' "$cmds"
    [[ "$cmds" == $'jq\ntar\nconvert\ntrue\ncurl' ]] || exit 1
    exit 0
) >|"$tmp/src-test-after-keywords.out" 2>|"$tmp/src-test-after-keywords.err"; then
    echo "A [[ test after a case pattern or several keywords leaked its regex alternation"
    cat "$tmp/src-test-after-keywords.out"
    cat "$tmp/src-test-after-keywords.err"
    exit 1
fi

# Test operands hide regex separators, but substitution and pipeline bodies run.
cat >| "$tmp/test-substitutions.sh" <<'EOF'
[[ $(printf x | jq .) =~ (gzip|tar|xz) ]]
[[ "$(printf x | sed -n p)" =~ (gzip|(tar|xz)) ]]
[[ `printf x | curl -T -` =~ (gzip|tar|xz) ]]
[[ "`printf x | wget -i -`" =~ (gzip|(tar|xz)) ]]
printf x | rsync host:
out=$(date | sort)
out=`uname | uniq`
outer=$(VAR=$(date) jq .)
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$tmp/test-substitutions.sh")" || exit 1
    [[ "$cmds" == $'printf\njq\nprintf\nsed\nprintf\ncurl\nprintf\nwget\nprintf\nrsync\ndate\nsort\nuname\nuniq\ndate\njq' ]] || exit 1
    exit 0
) >|"$tmp/src-test-substitutions.out" 2>|"$tmp/src-test-substitutions.err"; then
    echo "test operands became commands or substitutions and pipelines were lost"
    cat "$tmp/src-test-substitutions.out"
    cat "$tmp/src-test-substitutions.err"
    exit 1
fi

# Arithmetic operands are data, while command substitutions inside them run.
cat >| "$tmp/arithmetic-substitutions.sh" <<'EOF'
n=$(( n + 1 ))
echo "$(( x * 2 ))"
x=$(( a<(b) )); xz a
y=$(( $(wc -l < f) + 1 ))
echo "$(( $(wc -l < f) + 1 ))"
x=$(( size | install ))
y=$((
    size + $(wc -l < f)
    + install
))
[[ $(( a<(b) )) -eq 0 ]]; jq .
out=$(printf '%s' "$(( a + $(wc -l < f) ))"); gzip a
echo "$(( 1 + 2 )) $(wc -l < f)"; tar xf a
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$tmp/arithmetic-substitutions.sh")" || exit 1
    printf '%s\n' "$cmds"
    [[ "$cmds" == $'echo\nxz\nwc\nwc\necho\nwc\njq\nwc\nprintf\ngzip\nwc\necho\ntar' ]] || exit 1
    exit 0
) >|"$tmp/src-arithmetic-substitutions.out" 2>|"$tmp/src-arithmetic-substitutions.err"; then
    echo "arithmetic operands became commands or nested substitution commands were lost"
    cat "$tmp/src-arithmetic-substitutions.out"
    cat "$tmp/src-arithmetic-substitutions.err"
    exit 1
fi

# Base notation in arithmetic is not a comment.
cat >| "$tmp/arithmetic-comments.sh" <<'EOF'
x=$(( 16#ff ))
jq .
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$tmp/arithmetic-comments.sh")" || exit 1
    printf '%s\n' "$cmds"
    [[ "$cmds" == jq ]] || exit 1
    exit 0
) >|"$tmp/src-arithmetic-comments.out" 2>|"$tmp/src-arithmetic-comments.err"; then
    echo "base notation became a comment"
    cat "$tmp/src-arithmetic-comments.out"
    cat "$tmp/src-arithmetic-comments.err"
    exit 1
fi

# Arithmetic shifts across lines or after nested parentheses do not queue heredocs.
cat >| "$tmp/arithmetic-heredocs.sh" <<'SCRIPT'
x=$((
    1 << 4
))
jq .
x=$(( (a + (b)) << 4 ))
jq .
((
    1 << 4
))
jq .
(( (a + (b)) << 4 ))
jq .
x=$(( (a + (b)) << 4 )); cat <<'END MSG'
curl https://example.com
END MSG
jq .
SCRIPT

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$tmp/arithmetic-heredocs.sh")" || exit 1
    printf '%s\n' "$cmds"
    [[ "$cmds" == $'jq\njq\njq\njq\ncat\njq' ]] || exit 1
    exit 0
) >|"$tmp/src-arithmetic-heredocs.out" 2>|"$tmp/src-arithmetic-heredocs.err"; then
    echo "arithmetic shifts hid following commands or a real heredoc body became commands"
    cat "$tmp/src-arithmetic-heredocs.out"
    cat "$tmp/src-arithmetic-heredocs.err"
    exit 1
fi

# Nested tests keep regex operands hidden while substitution commands remain visible.
cat >| "$tmp/nested-tests.sh" <<'EOF'
out=$(if [[ $x =~ (curl|wget) ]]; then printf ok; fi)
[[ $(if [[ -f a ]]; then printf x; fi) =~ (curl|wget) ]]
out="$(if [[ $x =~ (curl|(wget)) ]]; then printf ok; fi)"
[[ "$(if [[ -f a ]]; then printf x | jq .; fi)" =~ (curl|(wget)) ]]
out=`if [[ $x =~ (curl|wget) ]]; then printf ok; fi`
[[ "`if [[ -f a ]]; then printf x; fi`" =~ (curl|wget) ]]
[[ $(if [[ $(printf x | jq .) =~ (curl|wget) ]]; then printf x; fi) =~ (curl|wget) ]]
[[ $(
    if [[ $x =~ (curl|wget) ]]; then printf x; fi
) =~ (curl|wget) ]]
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$tmp/nested-tests.sh")" || exit 1
    [[ "$cmds" == $'printf\nprintf\nprintf\nprintf\njq\nprintf\nprintf\nprintf\njq\nprintf\nprintf' ]] || exit 1
    exit 0
) >|"$tmp/src-nested-tests.out" 2>|"$tmp/src-nested-tests.err"; then
    echo "nested tests exposed regex operands or hid substitution commands"
    cat "$tmp/src-nested-tests.out"
    cat "$tmp/src-nested-tests.err"
    exit 1
fi

# Process substitutions run commands; quoted text and ordinary redirections do not.
cat >| "$tmp/process-substitutions.sh" <<'EOF'
while read -r f; do :; done < <(find . -type f | sort)
diff <(jq . a) <(jq . b)
cat >(sed)
diff <(cat <(gzip)) <(xz)
cat < file > out
printf '%s\n' '<(curl)' ">(wget)"
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$tmp/process-substitutions.sh")" || exit 1
    printf '%s\n' "$cmds"
    [[ "$cmds" == $'read\nfind\nsort\njq\njq\ndiff\nsed\ncat\ngzip\ncat\nxz\ndiff\ncat\nprintf' ]] || exit 1
    exit 0
) >|"$tmp/src-process-substitutions.out" 2>|"$tmp/src-process-substitutions.err"; then
    echo "process substitution commands were lost or quoted text and redirections became commands"
    cat "$tmp/src-process-substitutions.out"
    cat "$tmp/src-process-substitutions.err"
    exit 1
fi

# Arithmetic comparisons do not open process substitutions.
cat >| "$tmp/process-substitution-text.sh" <<'EOF'
if (( n<(m+1) )); then jq .; fi
if (( n>(m+1) )); then tar xf a; fi
x=$(( a<(b) ))
gzip a
x=$(( a>(b) )); xz a
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$tmp/process-substitution-text.sh")" || exit 1
    printf '%s\n' "$cmds"
    for cmd in jq tar gzip xz; do
        grep -F -x -q "$cmd" <<< "$cmds" || exit 1
    done
    exit 0
) >|"$tmp/src-process-substitution-text.out" 2>|"$tmp/src-process-substitution-text.err"; then
    echo "arithmetic comparisons corrupted command scanning"
    cat "$tmp/src-process-substitution-text.out"
    cat "$tmp/src-process-substitution-text.err"
    exit 1
fi

# Each row is a script and the usage lines it must give: names of commands, not of data.
if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    # Usage: expect_usage <usage lines, each closed by ";"> <script text>
    expect_usage() {
        local got
        printf '%s\n' "$2" > "$tmp/usage.sh"
        got="$(_shell_command_usage "$tmp/usage.sh" | tr '\n' ';')"
        [[ "$got" == "$1" ]] || { printf 'expected %s\ngot      %s\nfor the script:\n%s\n' "$1" "$got" "$2"; exit 1; }
    }
    # shellcheck disable=SC2016 # the scripts expand their own variables
    {
        # Data: array elements, patterns, test operands, and words after a hidden one.
        expect_usage '' 'people=(anna rsync mara) more+=(tar "$x" [2]=jq)'
        expect_usage 'call jq;' $'list=(\n  rsync # tar )\n  $(jq .)\n  patch\n)'
        expect_usage 'call jq;' $'list=([(1 + 2) * 3]=tar\n  rsync\n)\njq .'
        expect_usage 'call jq;' $'case $x in a|\\\nrsync) jq . ;; "tar x"|patch) ;; esac'
        expect_usage '' '[[ $x == @(rsync|tar) && ( jq == b || $y =~ ^(patch x|sed)$ ) ]]'
        expect_usage 'call jq;' '[[ $x =~ ^(#|;) ]] && jq .'
        expect_usage 'call id;call grep;' 'grep -q "$(id -un)" tar'
        expect_usage 'call ls;call jq;' 'for f in $(ls) tar; do jq . "$f" patch; done'
        expect_usage 'call awk;' $'awk \'\n{ print "x" }\n\' tar'
        expect_usage '' '"$dir/helper" install tar; "my tool" diff; ./build rsync; "" sed; "$SUDO *" jq'
        expect_usage 'call cat;call tar;call jq;' $'cat <<A 3<<\'B B\' sed\nrsync it\'s "\n$(tar x)\nA\n$(patch) `sed`\nB B\njq .'
        expect_usage 'call cat;call jq;' $'cat <<-\\E\n\t$(rsync)\n\tE\njq .'
        expect_usage 'call cat;call jq;call tar;' $'cat <<E\nrsync\\\nE\n$(jq .)\nE\ntar x'
        expect_usage 'call echo;call jq;' $'echo "${x//\'"\'/}" ${x#\\}} "${x%\'}\'*}" tar\njq .'
        expect_usage 'call echo;call jq;' $'#!/bin/sh\necho "${x:-it\'s}" tar\njq .'
        expect_usage 'call echo;call jq;' $'echo $\'it\\\'s\' "\\"" \\; tar\njq . # it\'s'
        expect_usage 'call find;' 'find . -name x -exec tar {} \;'
        expect_usage 'call grep;call jq;' $'grep \'()\' "()" # a\n{ jq .; }'
        # Commands: quoted names, one-line functions, here-document text, and words around "&".
        expect_usage 'call jq;call tar;call sed;' $'\'jq\' .; "tar" x; \\sed p'
        expect_usage 'call jq;' $'j\\\nq .'
        expect_usage 'function f;call jq;function g;call tar;function h;call sed;function i;call patch;' 'f() { jq .; }; g () ( tar x ); function h { sed p; }; function i ( patch x )'
        expect_usage 'call cat;call jq;call tar;' $'cat <<E\n\'$(jq .)\' \\$(rsync) `tar x`\nE'
        expect_usage 'call cat;call jq;call echo;' $'x=$(cat <<E\nrsync\nE)\necho "$(\n  jq . # it\'s )\n)"'
        expect_usage 'call ls;call jq;call tar;' $'ls & jq .&\ntar x |& \\\n  while :; do :; done'
        expect_usage 'call jq;call tar;call sed;call patch;' $'>out jq .; 2>&1 {fd}<in tar x\n(sed p) >rsync; { patch x; } 2>rsync | :'
        expect_usage 'call jq;' 'x=1 y+=2 a[i + 1]=3 jq .'
        expect_usage 'call jq;call tar;call sed;' '((jq .); tar x); (( (a) | (rsync) )); echo=$(( (1 + 2) * $(sed p) ))'
        expect_usage 'call jq;call tar;call sed;' 'x=$((jq .); tar x); !(sed p)'
        # A look-ahead from "((" that gives up leaves nothing behind.
        printf -v text 'x="y";%.0s' {1..2100}
        expect_usage 'call cat;call jq;call sed;' "((\$(cat <<E;$text"$'\nrsync\nE\n); jq .)\nsed p'
        expect_usage 'function f;call command;guarded jq;call tar;optional jq;' $'function\tf {\r\n  if command -v jq; then\r\n    jq .\r\n  fi\r\n}\r\ntar x\r'
        expect_usage 'call jq;call tar;call echo;' 'echo ${ jq .; } "${ tar x; }"'
        expect_usage 'call jq;call tar;call sed;' $'for ((i = 0; i < 3; i++)) { jq .; }\nfor x in rsync\n{ tar x; }\nsed p'
        expect_usage 'call jq;call tar;call sed;' 'coproc jq .; coproc rsync { tar x; }; time -p sed p'
        expect_usage 'call tar;call jq;call sed;call echo;' 'echo `jq \`tar x\`` "`sed \"rsync patch\"`"'
        # Wrappers show the command they run, whatever their options are.
        expect_usage 'call sudo;call env;call nice;call jq;' 'sudo -u "$u" -- env -u X A="b c" nice -n "$n" jq .'
        expect_usage 'call tar;call sed;external jq;' '$SUDO -u root tar x; "${SUDO:-}" sed p; $PRIVATE rsync; command jq .'
        expect_usage 'call timeout;call jq;call xargs;' 'timeout -k 5 "$t" jq .; xargs -n 1'
        expect_usage 'call sudo;call sudo;' 'sudo -e notes; sudo --edit patch'
        # The status of a check passes through an assignment and a test of its output.
        for text in 'x=$(command -v jq) || exit 1' '[ -x "$(command -v jq)" ] || exit 1' 'if [ ! -x "`command -v jq`" ]; then exit 1; fi' \
            '[[ -z $(command -v jq) ]] && exit 1' 'if ! x="$(command -v jq)"; then exit 1; fi'; do
            expect_usage 'call command;call exit;guarded jq;required jq;' "$text"$'\njq .'
        done
        expect_usage 'call command;call test;guarded jq;optional jq;' 'if test -n "$(command -v "jq")"; then jq .; fi'
        expect_usage 'call command;call exit;call jq;optional jq;' $'x=$(command -v jq || :) || exit 1\njq .'
        expect_usage 'call command;call exit;call jq;optional jq;' $'y=$(command -v jq); [ -n "$x" ] || exit 1\njq .'
        expect_usage 'call command;call echo;call exit;call jq;optional jq;' $'echo "$(command -v jq)" || exit 1\njq .'
        expect_usage 'call type;call exit;guarded jq;required jq;' $'type jq >x || exit 1\njq .'
        expect_usage 'call type;guarded jq;optional jq;' 'type -ft jq && jq .'
        # Leaving with a failure means a missing tool only where nothing else decides: no tool that was
        # found, no other command, no case arm and no later call of a function.
        expect_usage 'call command;guarded curl;call exit;call command;guarded wget;call exit;anyof curl wget;call exit;optional curl;optional wget;' \
            'if command -v curl; then curl x || exit 1; elif command -v wget; then wget x || exit 1; else exit 1; fi'
        expect_usage 'call command;call test;call exit;optional jq;' 'if command -v jq; then :; else test -x y || exit 1; fi'
        expect_usage 'call command;call exit;optional jq;' 'command -v jq || case $1 in a) exit 1 ;; esac'
        expect_usage 'call command;function jq;call exit;optional jq;' 'if ! command -v jq; then jq() { exit 1; }; fi'
        # A redirection alone is a command, but after a group it leaves the status of the group.
        expect_usage 'call command;call jq;optional jq;' $'command -v jq && >found\njq .'
        expect_usage 'call command;call exit;guarded jq;required jq;' $'{ command -v jq; } 2>x || exit 1\njq .'
        # A fact found in one arm of a case ends with the arm.
        expect_usage 'call command;call exit;guarded jq;call jq;optional jq;' 'case $x in a) command -v jq || exit 0; jq . ;; b) jq . ;; esac'
        expect_usage 'call exit;call jq;' 'case $x in a) exit 0 ;; b) jq . ;; esac'
        # Nothing after an unconditional exit or exec runs; a function body, a stage of a
        # pipeline, a background list and a branch end only themselves.
        expect_usage 'call jq;call exit;' $'jq .; exit 0\nrsync = "'
        expect_usage 'call sed;' $'exec sed p\nrsync x'
        expect_usage 'call jq;' $'exec 3>out\njq .'
        expect_usage 'function f;call test;call exit;call exit;call jq;' $'f() if test a; then exit 1; else exit 2; fi\njq .'
        expect_usage 'function f;call exit;call jq;' $'function f ( exit 1 )\njq .'
        expect_usage 'call tar;call exit;' $'for x in a; { tar x; }\n"if"; exit 0\nrsync x'
        expect_usage 'call ls;call exit;call jq;' $'ls |\nexit 1\njq .'
        expect_usage 'call ls;call exit;call jq;' 'ls | { exit 1; }; jq .'
        expect_usage 'call exit;call tar;call jq;' '{ exit 1; } & exec tar x & jq .'
        expect_usage 'call exit;call jq;' 'coproc { exit 1; }; jq .'
        expect_usage 'call command;call exit;call jq;required jq;' 'command -v jq || exit 1 & jq .'
        expect_usage 'call command;call exit;call jq;required jq;' '{ command -v jq || exit 1; } & jq .'
        expect_usage 'call command;call exit;call true;call ls;call jq;optional jq;' 'command -v jq || exit 0 && true || ls & jq .'
        expect_usage 'call command;call exit;call ls;guarded jq;required jq;' 'command -v jq || exit 1; ls & jq .'
        expect_usage 'call ls;call exit;call true;call jq;' $'{ ls; exit 1; } || true &\njq .'
        expect_usage 'call exit;call true;' 'exit 1 || true; jq .'
        expect_usage 'call type;call exit;required jq;' 'type -a -p jq || exit 1'
        expect_usage 'call command;call ls;call exit;optional jq;' 'command -v jq || { ls & exit; }'
        expect_usage 'call command;call tar;guarded jq;optional jq;' $'command -v jq || exec tar x\njq .'
    } || exit 1
    # Broken text full of "$((" does not take minutes.
    printf '$((%.0s' {1..5000} >| "$tmp/usage.sh"
    # shellcheck disable=SC2016 # the inner shell expands
    timeout 30 bash -c 'source "$1"; _shell_command_usage "$2"' _ "$ROOT/lib/shell-scan.sh" "$tmp/usage.sh" || { echo "a scan of broken text did not end"; exit 1; }
    exit 0
) >|"$tmp/src-usage.out" 2>|"$tmp/src-usage.err"; then
    echo "a command was missed, or data was read as a command"
    cat "$tmp/src-usage.out"
    cat "$tmp/src-usage.err"
    exit 1
fi

# A closing subshell parenthesis is not part of a command or guarded name.
cat >| "$tmp/subshell.sh" <<'EOF'
(cd /tmp && jq)
if (command -v tar); then tar xf a; fi
( (jq))
:; (jq)
: | (jq)
: && (jq)
: || (jq)
(
    jq)
(type -p tar)
(hash tar)
(which tar)
! (jq)
{ (jq); }
if ! (command -v jq); then :; fi
if false; then :; elif ! (command -v jq); then :; fi
while ! (command -v jq); do :; done
until ! (command -v jq); do :; done
for d in a; do (cd "$d" && make); done
if true; then (tar xf a); else (gzip); fi
if true; then (xz); fi
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$tmp/subshell.sh")" || exit 1
    [[ "$(grep -F -x -c jq <<< "$cmds")" == 9 ]] || exit 1
    [[ "$(grep -F -x -c tar <<< "$cmds")" == 2 ]] || exit 1
    grep -F -x -q make <<< "$cmds" || exit 1
    grep -F -x -q gzip <<< "$cmds" || exit 1
    grep -F -x -q xz <<< "$cmds" || exit 1
    cmds="$(_shell_guarded_commands "$tmp/subshell.sh")" || exit 1
    [[ "$cmds" == $'tar\ntar\ntar\ntar\njq\njq\njq\njq' ]] || exit 1
    exit 0
) >|"$tmp/src-subshell.out" 2>|"$tmp/src-subshell.err"; then
    echo "closing subshell parenthesis hid a command or guarded name"
    cat "$tmp/src-subshell.out"
    cat "$tmp/src-subshell.err"
    exit 1
fi

cat > "$repo/bin/run.sh" <<'EOF'
#!/bin/bash
find . -type f
for file in *; do echo "$file"; done
sed -n '1p' hostname
systemctl status example.service
EOF

cat > "$repo/bin/app.py" <<'EOF'
#!/usr/bin/env python3
import json
import requests
EOF

# Not shipped: a mapped command here must not become a runtime dependency.
cat > "$repo/tests/hidden.sh" <<'EOF'
#!/bin/bash
curl https://example.invalid
EOF
cat > "$repo/test/hidden.sh" <<'EOF'
#!/bin/bash
wget https://example.invalid
EOF
cat > "$repo/docs/hidden.sh" <<'EOF'
#!/bin/bash
jq .
EOF
cat > "$repo/doc/hidden.sh" <<'EOF'
#!/bin/bash
tar -cf out.tar hostname
EOF

cat > "$repo/aur/aurgen.install.yaml" <<'EOF'
package:
  depends:
    - systemd
    - git
    - systemd>=249
    - systemd<260
    - systemd>=249
EOF

git -C "$repo" init -q
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
git -C "$repo" remote add origin "https://example.com/testuser/testpkg.git"
git -C "$repo" add bin/run.sh bin/app.py tests/hidden.sh test/hidden.sh docs/hidden.sh doc/hidden.sh
git -C "$repo" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo"
    export AUR_DIR="$repo/aur"
    export PKGNAME=testpkg
    export AURGEN_ERROR_LOG="$tmp/err.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >"$tmp/gen.out" 2>"$tmp/gen.err"; then
    echo "gen_pkgbuild0 failed"
    cat "$tmp/gen.err"
    exit 1
fi

pkgbuild="$repo/aur/PKGBUILD.0"
[[ -f "$pkgbuild" ]] || fail "PKGBUILD.0 was not written"

expected="depends=('systemd>=249' 'git' 'systemd<260' 'bash' 'findutils' 'python' 'python-requests' 'sed')"
if ! grep -F -x -q "$expected" "$pkgbuild"; then
    echo "depends missing interpreter, mapped commands, or configured entries"
    cat "$pkgbuild"
    exit 1
fi

if ! bash -n "$pkgbuild"; then
    echo "bash -n failed"
    cat "$pkgbuild"
    exit 1
fi

# errexit does not apply inside an if condition, so every check exits explicitly.
# shellcheck disable=SC1090,SC2154
if ! (
    source "$pkgbuild" || exit 1
    # Configured entries first, then the detected set: interpreters, the packages of
    # find and sed, and the mapped third-party import.
    [[ "${depends[0]}" == "systemd>=249" ]] || exit 1
    [[ "${depends[1]}" == "git" ]] || exit 1
    [[ "${depends[2]}" == "systemd<260" ]] || exit 1
    [[ "${depends[*]:3}" == "bash findutils python python-requests sed" ]] || exit 1
    for dep in "${depends[@]}"; do
        case "$dep" in
            file|find|json|python-json|curl|wget|jq|tar|systemd) exit 1 ;;
        esac
    done
    for dep in "${makedepends[@]}"; do
        base="${dep%%>=*}"
        base="${base%%<=*}"
        base="${base%%=*}"
        base="${base%%>*}"
        base="${base%%<*}"
        [[ "$base" == "bash" ]] && exit 1
    done
    exit 0
) >"$tmp/src.out" 2>"$tmp/src.err"; then
    echo "sourced depends lost a runtime package or kept an unmapped one"
    cat "$tmp/src.err"
    cat "$pkgbuild"
    exit 1
fi

# The install scan runs make install inside bubblewrap and is skipped without it
# or when unprivileged user namespaces are unavailable (detect-deps warns), so these
# checks would fail or pass vacuously there.
if fixture_bwrap_works; then
# An install target ships only what `make install` copies. Scripts left out of
# that tree, awk program text, and presence checks are not hard depends.
repo2="$tmp/repo-install"
mkdir -p "$repo2/bin" "$repo2/aur"
cat > "$repo2/bin/tool" <<'EOF'
#!/bin/bash
find . -type f
awk '
{
    close(file)
    file
}
' "$1"
if command -v notify-send >/dev/null 2>&1; then
    notify-send done
fi
EOF
cat > "$repo2/test_tool.sh" <<'EOF'
#!/bin/bash
npm install
EOF
# The touch line writes outside DESTDIR; the sandbox must keep that from landing.
# $tmp sits under /tmp, which the sandbox covers with its own tmpfs, so the touch
# alone cannot see a writable root. The first recipe line reads the visible root
# mount's options without writing anywhere and fails make install unless it is
# read-only, which turns the scan below away from "installed files".
# The background loop carries this run's marker as its $0, so the check below never
# matches another run's loop or an unrelated process.
sleeper_loop='while ((SECONDS < 60)); do sleep 1; done'
sleeper_marker="aurgen-rtdep-sleeper-${tmp##*.}"
printf '%s\n' 'install:' \
    $'\tawk \'$$5 == "/" { o = $$6 } END { exit o !~ /^ro(,|$$)/ }\' /proc/self/mountinfo' \
    $'\tinstall -Dm755 bin/tool "$(DESTDIR)$(PREFIX)/bin/tool"' \
    $'\t-touch '"$tmp/escaped" \
    $'\t'"bash -c '$sleeper_loop' $sleeper_marker >/dev/null 2>&1 &" > "$repo2/Makefile"
cat > "$repo2/aur/aurgen.install.yaml" <<'EOF'
package:
  name: tool
EOF
git -C "$repo2" init -q
git -C "$repo2" config user.email "t@example.com"
git -C "$repo2" config user.name "t"
git -C "$repo2" remote add origin "https://example.com/testuser/testpkg.git"
git -C "$repo2" add bin/tool test_tool.sh Makefile
git -C "$repo2" commit -q -m init

# A private TMPDIR keeps the leak scan below off the caller's shared temp directory,
# where another aurgen run, or one killed earlier, may hold its own aurgen-rtdep-* dirs.
rtdep2_tmp="$tmp/rtdep2-tmp"
mkdir -p "$rtdep2_tmp"
if ! (
    export PATH="$stub:$PATH"
    export TMPDIR="$rtdep2_tmp"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo2"
    export AUR_DIR="$repo2/aur"
    export PKGNAME=testpkg
    export AURGEN_ERROR_LOG="$tmp/err2.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >"$tmp/gen2.out" 2>"$tmp/gen2.err"; then
    echo "install-target gen_pkgbuild0 failed"
    cat "$tmp/gen2.err"
    exit 1
fi

pkgbuild2="$repo2/aur/PKGBUILD.0"
[[ -f "$pkgbuild2" ]] || fail "install-target PKGBUILD.0 was not written"
[[ ! -e "$tmp/escaped" ]] || fail "make install wrote outside its sandbox"
# A process the recipe leaves in the background must die with the sandbox. Succeeds
# when this run's loop outlived it, and kills that loop only.
kill_escaped_sleeper() {
    pkill -f -- "$sleeper_marker"
}
if kill_escaped_sleeper; then
    fail "a background process from make install outlived the sandbox"
fi
if ! grep -F -q '[detect_runtime_deps] source: installed files' "$tmp/gen2.err"; then
    echo "install scan was not the dependency source"
    cat "$tmp/gen2.err"
    exit 1
fi
if ! grep -F -q '[detect_runtime_deps] optdepends suggestion: libnotify notify-send' "$tmp/gen2.err"; then
    echo "notify-send was not suggested as an optdepend"
    cat "$tmp/gen2.err"
    exit 1
fi
# shellcheck disable=SC1090
if ! (
    source "$pkgbuild2" || exit 1
    [[ "${depends[*]}" == "bash findutils gawk" ]] || exit 1
    for dep in "${depends[@]}"; do
        case "$dep" in
            npm|file|libnotify) exit 1 ;;
        esac
    done
    exit 0
) >"$tmp/src2.out" 2>"$tmp/src2.err"; then
    echo "installed files kept npm, file, or libnotify, or lost a shipped command"
    cat "$tmp/src2.err"
    cat "$pkgbuild2"
    exit 1
fi
# Without a PID namespace the same recipe's loop does escape, and the check must see it
# while the same loop started by another run survives. The host /proc stays visible,
# because mounting a new one needs the namespace this stub drops.
leaky_stub="$tmp/leaky-bin"
mkdir -p "$leaky_stub"
printf '#!/bin/bash\nreal=%q\n' "$(command -v bwrap)" > "$leaky_stub/bwrap"
cat >> "$leaky_stub/bwrap" <<'EOF'
args=()
while (( $# )); do
    case "$1" in
        --unshare-all) ;;
        --proc) shift ;;
        *) args+=("$1") ;;
    esac
    shift
done
exec "$real" "${args[@]}"
EOF
chmod +x "$leaky_stub/bwrap"
bash -c "$sleeper_loop" "aurgen-rtdep-sleeper-other-${tmp##*.}" >/dev/null 2>&1 &
other_sleeper=$!
(
    export PATH="$leaky_stub:$PATH" TMPDIR="$rtdep2_tmp" PROJECT_ROOT="$repo2"
    cd "$ROOT" || exit 1
    # shellcheck source=../lib/detect-deps.sh
    source lib/detect-deps.sh || exit 1
    declare -F warn >/dev/null || warn() { printf '%s\n' "$*" >&2; }
    cd "$repo2" || exit 1
    detect_runtime_deps
) >"$tmp/leaky.out" 2>"$tmp/leaky.err"
kill_escaped_sleeper
escape_seen=$?
# The wait status names the signal that ended the other loop: KILL is this one.
kill -KILL "$other_sleeper" 2>/dev/null
wait "$other_sleeper" 2>/dev/null
other_status=$?
(( escape_seen == 0 )) || fail "a background process that escaped the sandbox went unnoticed" "$tmp/leaky.err"
(( other_status == 137 )) || fail "the sandbox check killed another run's background process"
# No pipe: under pipefail an early grep -q exit can SIGPIPE find and hide the leak.
leaked=$(find "$rtdep2_tmp" -maxdepth 1 -name 'aurgen-rtdep-*' -print)
if [[ -n "$leaked" ]]; then
    echo "runtime dependency temp dir was left behind"
    echo "$leaked"
    exit 1
fi

else
    echo "SKIP: install-scan checks need bubblewrap (bwrap)"
fi

# "$(...)" and backticks run; the words of a plain double-quoted string do not.
repo3="$tmp/repo-subst"
mkdir -p "$repo3/bin" "$repo3/aur"
cat > "$repo3/bin/fetch.sh" <<'EOF'
#!/bin/bash
response="$(curl https://example.com)"
msg="$(jq -r .a f)"
stamp="`date -u`"
STAMP=x"$(date)" git status
EOF
# Copy rules reach files at any depth; this one is six levels below bin/.
mkdir -p "$repo3/bin/a/b/c/d/e"
printf '#!/bin/bash\nrsync -a src dst\n' > "$repo3/bin/a/b/c/d/e/deep.sh"
cat > "$repo3/aur/aurgen.install.yaml" <<'EOF'
package:
  name: fetch
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: []
EOF
git -C "$repo3" init -q
git -C "$repo3" config user.email "t@example.com"
git -C "$repo3" config user.name "t"
git -C "$repo3" remote add origin "https://example.com/testuser/fetch.git"
git -C "$repo3" add bin/fetch.sh bin/a/b/c/d/e/deep.sh
git -C "$repo3" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo3"
    export AUR_DIR="$repo3/aur"
    export PKGNAME=fetch
    export AURGEN_ERROR_LOG="$tmp/err3.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >"$tmp/gen3.out" 2>"$tmp/gen3.err"; then
    echo "quoted-substitution gen_pkgbuild0 failed"
    cat "$tmp/gen3.err"
    exit 1
fi

pkgbuild3="$repo3/aur/PKGBUILD.0"
[[ -f "$pkgbuild3" ]] || fail "substitution PKGBUILD.0 was not written"
# shellcheck disable=SC1090,SC2154
if ! (
    source "$pkgbuild3" || exit 1
    [[ "${depends[*]}" == "bash coreutils curl git jq rsync" ]] || exit 1
    exit 0
) >"$tmp/src3.out" 2>"$tmp/src3.err"; then
    echo "commands inside double-quoted substitutions were not dependencies"
    cat "$tmp/src3.err"
    cat "$pkgbuild3"
    exit 1
fi

repo4="$tmp/repo-quoted"
mkdir -p "$repo4/bin" "$repo4/aur"
cat > "$repo4/bin/mention.sh" <<'EOF'
#!/bin/bash
echo "curl is not run here"
EOF
cat > "$repo4/aur/aurgen.install.yaml" <<'EOF'
package:
  name: mention
EOF
git -C "$repo4" init -q
git -C "$repo4" config user.email "t@example.com"
git -C "$repo4" config user.name "t"
git -C "$repo4" remote add origin "https://example.com/testuser/mention.git"
git -C "$repo4" add bin/mention.sh
git -C "$repo4" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo4"
    export AUR_DIR="$repo4/aur"
    export PKGNAME=mention
    export AURGEN_ERROR_LOG="$tmp/err4.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >"$tmp/gen4.out" 2>"$tmp/gen4.err"; then
    echo "quoted-text gen_pkgbuild0 failed"
    cat "$tmp/gen4.err"
    exit 1
fi

pkgbuild4="$repo4/aur/PKGBUILD.0"
[[ -f "$pkgbuild4" ]] || fail "quoted-text PKGBUILD.0 was not written"
# shellcheck disable=SC1090,SC2154
if ! (
    source "$pkgbuild4" || exit 1
    [[ "${depends[*]}" == "bash" ]] || exit 1
    for dep in "${depends[@]}"; do
        [[ "$dep" == curl ]] && exit 1
    done
    exit 0
) >"$tmp/src4.out" 2>"$tmp/src4.err"; then
    echo "a word inside double quotes was detected as a command"
    cat "$tmp/src4.err"
    cat "$pkgbuild4"
    exit 1
fi

# Case-arm patterns and here-document bodies are not commands. A command after
# the pattern and a command after the here-document still are.
repo5="$tmp/repo-case-heredoc"
mkdir -p "$repo5/bin" "$repo5/aur"
cat > "$repo5/bin/arms.sh" <<'SCRIPT'
#!/bin/bash
case "$x" in gcc|sudo|which) printf ok ;; esac
case "$x" in
a) curl -s x ;;
esac
cat <<'EOF'
npm install
cmake -B build
EOF
cat <<EOF
go build
EOF
jq -n .
n="$((10#08 + 1))"
list=()
printf '%s\n' "$n" "${list[@]}" | xz -c
words=(
    linux gnu
    sudo
)
local -a more=(
    npm
)
SCRIPT
cat > "$repo5/aur/aurgen.install.yaml" <<'EOF'
package:
  name: arms
EOF
git -C "$repo5" init -q
git -C "$repo5" config user.email "t@example.com"
git -C "$repo5" config user.name "t"
git -C "$repo5" remote add origin "https://example.com/testuser/arms.git"
git -C "$repo5" add bin/arms.sh
git -C "$repo5" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo5"
    export AUR_DIR="$repo5/aur"
    export PKGNAME=arms
    export AURGEN_ERROR_LOG="$tmp/err5.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >"$tmp/gen5.out" 2>"$tmp/gen5.err"; then
    echo "case/heredoc gen_pkgbuild0 failed"
    cat "$tmp/gen5.err"
    exit 1
fi

pkgbuild5="$repo5/aur/PKGBUILD.0"
[[ -f "$pkgbuild5" ]] || fail "case/heredoc PKGBUILD.0 was not written"
# shellcheck disable=SC1090,SC2154
if ! (
    source "$pkgbuild5" || exit 1
    [[ "${depends[*]}" == "bash coreutils curl jq xz" ]] || exit 1
    for dep in "${depends[@]}"; do
        case "$dep" in
            gcc|sudo|which|npm|cmake|go|linux) exit 1 ;;
        esac
    done
    exit 0
) >"$tmp/src5.out" 2>"$tmp/src5.err"; then
    echo "case patterns or heredoc bodies became runtime dependencies"
    cat "$tmp/src5.err"
    cat "$pkgbuild5"
    exit 1
fi

# << inside $(( )) or (( )) is a shift, not a here-document: the lines after it still run.
repo6="$tmp/repo-shift"
mkdir -p "$repo6/bin" "$repo6/aur"
cat > "$repo6/bin/shift.sh" <<'EOF'
#!/bin/bash
n=3
mask=$((1<<n))
(( mask << 1 ))
curl https://example.com
EOF
cat > "$repo6/aur/aurgen.install.yaml" <<'EOF'
package:
  name: shift
EOF
git -C "$repo6" init -q
git -C "$repo6" config user.email "t@example.com"
git -C "$repo6" config user.name "t"
git -C "$repo6" remote add origin "https://example.com/testuser/shift.git"
git -C "$repo6" add bin/shift.sh
git -C "$repo6" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo6"
    export AUR_DIR="$repo6/aur"
    export PKGNAME=shift
    export AURGEN_ERROR_LOG="$tmp/err6.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >"$tmp/gen6.out" 2>"$tmp/gen6.err"; then
    echo "arithmetic-shift gen_pkgbuild0 failed"
    cat "$tmp/gen6.err"
    exit 1
fi
pkgbuild6="$repo6/aur/PKGBUILD.0"
[[ -f "$pkgbuild6" ]] || fail "arithmetic-shift PKGBUILD.0 was not written"
# shellcheck disable=SC1090,SC2154
if ! (
    source "$pkgbuild6" || exit 1
    [[ " ${depends[*]} " == *" curl "* ]] || exit 1
    exit 0
) >"$tmp/src6.out" 2>"$tmp/src6.err"; then
    echo "an arithmetic << hid the commands after it"
    cat "$pkgbuild6"
    exit 1
fi

# Quoted, empty, and keyword-preceded assignments still leave the command after them visible.
repo7="$tmp/repo-assign"
mkdir -p "$repo7/bin" "$repo7/aur"
cat > "$repo7/bin/assign.sh" <<'EOF'
#!/bin/bash
DESTDIR="$pkgdir" cmake --install build
IFS= read -r line
if LC_ALL=C grep -q pat file; then :; fi
EOF
cat > "$repo7/aur/aurgen.install.yaml" <<'EOF'
package:
  name: assign
EOF
git -C "$repo7" init -q
git -C "$repo7" config user.email "t@example.com"
git -C "$repo7" config user.name "t"
git -C "$repo7" remote add origin "https://example.com/testuser/assign.git"
git -C "$repo7" add bin/assign.sh
git -C "$repo7" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo7"
    export AUR_DIR="$repo7/aur"
    export PKGNAME=assign
    export AURGEN_ERROR_LOG="$tmp/err7.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >"$tmp/gen7.out" 2>"$tmp/gen7.err"; then
    echo "assignment-prefix gen_pkgbuild0 failed"
    cat "$tmp/gen7.err"
    exit 1
fi
pkgbuild7="$repo7/aur/PKGBUILD.0"
[[ -f "$pkgbuild7" ]] || fail "assignment-prefix PKGBUILD.0 was not written"
# shellcheck disable=SC1090,SC2154
if ! (
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$repo7/bin/assign.sh")" || exit 1
    grep -F -x -q cmake <<< "$cmds" || exit 1
    grep -F -x -q grep <<< "$cmds" || exit 1
    source "$pkgbuild7" || exit 1
    [[ "${depends[*]}" == "bash cmake grep" ]] || exit 1
    exit 0
) >"$tmp/src7.out" 2>"$tmp/src7.err"; then
    echo "quoted, empty, or keyword-preceded assignments hid the commands after them"
    cat "$tmp/src7.err"
    cat "$pkgbuild7"
    exit 1
fi

# An unquoted $(...) runs, and so does the command after its closing ")".
repo8="$tmp/repo-unquoted-subst"
mkdir -p "$repo8"
cat > "$repo8/run.sh" <<'EOF'
#!/bin/bash
cores=$(nproc)
STAMP=$(date) git status
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$repo8/run.sh")" || exit 1
    printf '%s\n' "$cmds"
    grep -F -x -q nproc <<< "$cmds" || exit 1
    grep -F -x -q date <<< "$cmds" || exit 1
    grep -F -x -q git <<< "$cmds" || exit 1
    exit 0
) >"$tmp/src8.out" 2>"$tmp/src8.err"; then
    echo "unquoted command substitutions hid their command and the command after them"
    cat "$tmp/src8.out"
    cat "$tmp/src8.err"
    exit 1
fi

# The ")" that closes a multi-line array in a case branch ends the array, so
# commands after esac are still scanned.
repo10="$tmp/repo-case-array"
mkdir -p "$repo10"
cat > "$repo10/run.sh" <<'EOF'
#!/bin/bash
case "$1" in
    a)
        args=(
            --verbose
        )
        ;;
esac
jq .
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$repo10/run.sh")" || exit 1
    printf '%s\n' "$cmds"
    [[ "$cmds" == jq ]] || exit 1
    exit 0
) >"$tmp/src10.out" 2>"$tmp/src10.err"; then
    echo "a multi-line array in a case branch hid the commands after it"
    cat "$tmp/src10.out"
    cat "$tmp/src10.err"
    exit 1
fi

# An array inside $(...) ends before later commands; its elements are data.
cat >| "$tmp/substitution-array.sh" <<'EOF'
out=$(arr=(
    a
    curl
    tar
)
)
jq .
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$tmp/substitution-array.sh")" || exit 1
    [[ "$cmds" == jq ]] || exit 1
    exit 0
) >|"$tmp/src-substitution-array.out" 2>|"$tmp/src-substitution-array.err"; then
    echo "an array inside a command substitution hid later commands or exposed its elements"
    cat "$tmp/src-substitution-array.out"
    cat "$tmp/src-substitution-array.err"
    exit 1
fi

# An escaped heredoc delimiter (<<\EOF) is queued and delimiter names with
# dashes or dots are not cut short.
repo11="$tmp/repo-heredoc-delims"
mkdir -p "$repo11"
cat > "$repo11/run.sh" <<'SCRIPT'
cat <<\EOF
cmake -B build
EOF
cat <<'END-MSG'
hello
END-MSG
wget https://example.com
SCRIPT

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$repo11/run.sh")" || exit 1
    printf '%s\n' "$cmds"
    grep -F -x -q wget <<< "$cmds" || exit 1
    ! grep -F -x -q cmake <<< "$cmds" || exit 1
    exit 0
) >"$tmp/src11.out" 2>"$tmp/src11.err"; then
    echo "heredoc body was scanned as a command or dashed delimiter failed to close"
    cat "$tmp/src11.out"
    cat "$tmp/src11.err"
    exit 1
fi

# Quoted and bare copy-rule excludes leave matching subtrees out of the runtime scan.
repo12="$tmp/repo-quoted-exclude"
mkdir -p "$repo12/bin/test" "$repo12/bin/temp" "$repo12/bin/Dev [1]" "$repo12/aur"
cat > "$repo12/bin/main.sh" <<'EOF'
#!/bin/bash
curl https://example.com
EOF
cat > "$repo12/bin/test/check.sh" <<'EOF'
#!/bin/bash
wget https://example.com
EOF
cat > "$repo12/bin/temp/dev.sh" <<'EOF'
#!/bin/bash
jq .
EOF
cp "$repo12/bin/temp/dev.sh" "$repo12/bin/Dev [1]/dev.sh"
cat > "$repo12/aur/aurgen.install.yaml" <<'EOF'
package:
  name: quoted-exclude
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: [test, "temp", "Dev [1]"]
EOF
git -C "$repo12" init -q
git -C "$repo12" config user.email "t@example.com"
git -C "$repo12" config user.name "t"
git -C "$repo12" remote add origin "https://example.com/testuser/quoted-exclude.git"
git -C "$repo12" add bin
git -C "$repo12" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo12"
    export AUR_DIR="$repo12/aur"
    export PKGNAME=quoted-exclude
    export AURGEN_ERROR_LOG="$tmp/err12.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >"$tmp/gen12.out" 2>"$tmp/gen12.err"; then
    echo "quoted-exclude gen_pkgbuild0 failed"
    cat "$tmp/gen12.err"
    exit 1
fi

pkgbuild12="$repo12/aur/PKGBUILD.0"
[[ -f "$pkgbuild12" ]] || fail "quoted-exclude PKGBUILD.0 was not written"
if ! grep -F -q -- "'test' 'temp'" < <(grep -F 'copy_tree' "$pkgbuild12"); then
    echo "copy_tree did not receive unquoted test and temp exclusions"
    cat "$pkgbuild12"
    exit 1
fi
# shellcheck disable=SC1090,SC2154
if ! (
    source "$pkgbuild12" || exit 1
    [[ "${depends[*]}" == "bash curl" ]] || exit 1
    for dep in "${depends[@]}"; do
        case "$dep" in
            jq|wget) exit 1 ;;
        esac
    done
    exit 0
) >"$tmp/src12.out" 2>"$tmp/src12.err"; then
    echo "quoted copy-rule exclude was still scanned for runtime dependencies"
    cat "$tmp/src12.err"
    cat "$pkgbuild12"
    exit 1
fi

# A case statement inside $(...) keeps its branch commands visible and its patterns out.
repo13="$tmp/repo-subst-case"
mkdir -p "$repo13"
cat > "$repo13/run.sh" <<'EOF'
#!/bin/bash
result="$(case "$mode" in a) jq . ;; esac)"
plain=$(case "$mode" in (b) tar -cf out.tar f ;; esac)
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$repo13/run.sh")" || exit 1
    printf '%s\n' "$cmds"
    grep -F -x -q jq <<< "$cmds" || exit 1
    grep -F -x -q tar <<< "$cmds" || exit 1
    ! grep -F -x -q a <<< "$cmds" || exit 1
    ! grep -F -x -q b <<< "$cmds" || exit 1
    exit 0
) >"$tmp/src13.out" 2>"$tmp/src13.err"; then
    echo "a case statement inside \$(...) hid its branch command or exposed its pattern"
    cat "$tmp/src13.out"
    cat "$tmp/src13.err"
    exit 1
fi

# The word case as an argument does not open a case block, so later commands stay visible.
repo13b="$tmp/repo-subst-case-arg"
mkdir -p "$repo13b"
cat > "$repo13b/run.sh" <<'EOF'
#!/bin/bash
helper="$(printf %s case)"
sed -n 1p f
exec -- tar xf a.tar
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$repo13b/run.sh")" || exit 1
    printf '%s\n' "$cmds"
    grep -F -x -q printf <<< "$cmds" || exit 1
    grep -F -x -q sed <<< "$cmds" || exit 1
    grep -F -x -q tar <<< "$cmds" || exit 1
    exit 0
) >"$tmp/src13b.out" 2>"$tmp/src13b.err"; then
    echo "the word case as an argument opened a case block and hid later commands"
    cat "$tmp/src13b.out"
    cat "$tmp/src13b.err"
    exit 1
fi

# exec replaces the shell, so the command after it is the dependency.
# Its options are not commands, and redirections alone add nothing.
repo14="$tmp/repo-exec"
mkdir -p "$repo14"
cat > "$repo14/run.sh" <<'EOF'
#!/bin/bash
exec >log 2>&1
[[ $1 != a ]] || exec sed -n 1p f
[[ $1 != b ]] || exec -- tar xf a.tar
exec -c -l -a showname gzip -tf a.tar
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$repo14/run.sh")" || exit 1
    printf '%s\n' "$cmds"
    grep -F -x -q sed <<< "$cmds" || exit 1
    grep -F -x -q tar <<< "$cmds" || exit 1
    grep -F -x -q gzip <<< "$cmds" || exit 1
    ! grep -F -x -q exec <<< "$cmds" || exit 1
    ! grep -F -x -q showname <<< "$cmds" || exit 1
    exit 0
) >"$tmp/src14.out" 2>"$tmp/src14.err"; then
    echo "exec hid the command after it, or a redirection-only exec was kept"
    cat "$tmp/src14.out"
    cat "$tmp/src14.err"
    exit 1
fi

# A quoted heredoc delimiter may contain spaces and closes on its exact line.
repo15="$tmp/repo-heredoc-quoted-spaces"
mkdir -p "$repo15"
cat > "$repo15/run.sh" <<'EOF'
cat <<'END TEXT'
hello
END TEXT
sed -n 1p f
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$repo15/run.sh")" || exit 1
    printf '%s\n' "$cmds"
    grep -F -x -q sed <<< "$cmds" || exit 1
    ! grep -F -x -q hello <<< "$cmds" || exit 1
    exit 0
) >"$tmp/src15.out" 2>"$tmp/src15.err"; then
    echo "quoted heredoc delimiter with spaces was truncated or failed to close"
    cat "$tmp/src15.out"
    cat "$tmp/src15.err"
    exit 1
fi

# type -p and type -a name an optional tool, same as type -P.
cat > "$tmp/guards.sh" <<'EOF'
#!/bin/bash
type -p jq tar
type -P curl
type -a wget
command -v gzip
EOF

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_guarded_commands "$tmp/guards.sh")" || exit 1
    printf '%s\n' "$cmds"
    grep -F -x -q jq <<< "$cmds" || exit 1
    grep -F -x -q tar <<< "$cmds" || exit 1
    grep -F -x -q curl <<< "$cmds" || exit 1
    grep -F -x -q wget <<< "$cmds" || exit 1
    grep -F -x -q gzip <<< "$cmds" || exit 1
    exit 0
) >"$tmp/src-guards.out" 2>"$tmp/src-guards.err"; then
    echo "type -p, type -P, or type -a was not a presence check"
    cat "$tmp/src-guards.out"
    cat "$tmp/src-guards.err"
    exit 1
fi

# A presence check covers only the script that contains it. An unconditional
# call in another shipped script is still a depend.
repo16="$tmp/repo-guard-scope"
mkdir -p "$repo16/bin" "$repo16/aur"
cat > "$repo16/bin/guard.sh" <<'EOF'
#!/bin/bash
if command -v jq >/dev/null 2>&1; then
    jq .
fi
EOF
cat > "$repo16/bin/report.sh" <<'EOF'
#!/bin/bash
jq .
EOF
cat > "$repo16/aur/aurgen.install.yaml" <<'EOF'
package:
  name: guard-scope
EOF
git -C "$repo16" init -q
git -C "$repo16" config user.email "t@example.com"
git -C "$repo16" config user.name "t"
git -C "$repo16" remote add origin "https://example.com/testuser/guard-scope.git"
git -C "$repo16" add bin/guard.sh bin/report.sh
git -C "$repo16" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo16"
    export AUR_DIR="$repo16/aur"
    export PKGNAME=guard-scope
    export AURGEN_ERROR_LOG="$tmp/err16.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >"$tmp/gen16.out" 2>"$tmp/gen16.err"; then
    echo "guard-scope gen_pkgbuild0 failed"
    cat "$tmp/gen16.err"
    exit 1
fi

pkgbuild16="$repo16/aur/PKGBUILD.0"
[[ -f "$pkgbuild16" ]] || fail "guard-scope PKGBUILD.0 was not written"
if grep -F -q 'optdepends suggestion: jq ' "$tmp/gen16.err"; then
    fail "jq is in depends and was suggested for optdepends too" "$tmp/gen16.err"
fi
[[ "$(grep -F -c "in depends although the scripts probe for them: jq (list a package in package.optdepends to make it optional, or add '!name' to package.depends to leave it out)" "$tmp/gen16.err")" == 1 ]] ||
    fail "the probed jq in depends was not named once with its opt-outs" "$tmp/gen16.err"
# shellcheck disable=SC1090,SC2154
if ! (
    source "$pkgbuild16" || exit 1
    [[ "${depends[*]}" == "bash jq" ]] || exit 1
    exit 0
) >"$tmp/src16.out" 2>"$tmp/src16.err"; then
    echo "an unconditional jq lost its depend because another script guards jq"
    cat "$tmp/src16.err"
    cat "$pkgbuild16"
    exit 1
fi

# type -p guards the tool in that script, so jq and tar are not hard depends.
repo17="$tmp/repo-type-p"
mkdir -p "$repo17/bin" "$repo17/aur"
cat > "$repo17/bin/tool.sh" <<'EOF'
#!/bin/bash
if type -p jq tar >/dev/null; then
    jq .
    tar xf a.tar
fi
EOF
cat > "$repo17/aur/aurgen.install.yaml" <<'EOF'
package:
  name: type-p-guard
EOF
git -C "$repo17" init -q
git -C "$repo17" config user.email "t@example.com"
git -C "$repo17" config user.name "t"
git -C "$repo17" remote add origin "https://example.com/testuser/type-p-guard.git"
git -C "$repo17" add bin/tool.sh
git -C "$repo17" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo17"
    export AUR_DIR="$repo17/aur"
    export PKGNAME=type-p-guard
    export AURGEN_ERROR_LOG="$tmp/err17.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >"$tmp/gen17.out" 2>"$tmp/gen17.err"; then
    echo "type -p gen_pkgbuild0 failed"
    cat "$tmp/gen17.err"
    exit 1
fi

pkgbuild17="$repo17/aur/PKGBUILD.0"
[[ -f "$pkgbuild17" ]] || fail "type -p PKGBUILD.0 was not written"
# shellcheck disable=SC1090,SC2154
if ! (
    source "$pkgbuild17" || exit 1
    [[ "${depends[*]}" == "bash" ]] || exit 1
    for dep in "${depends[@]}"; do
        [[ "$dep" == jq || "$dep" == tar ]] && exit 1
    done
    exit 0
) >"$tmp/src17.out" 2>"$tmp/src17.err"; then
    echo "type -p jq or tar was kept as a hard depend"
    cat "$tmp/src17.err"
    cat "$pkgbuild17"
    exit 1
fi

# When bwrap is on PATH without usable user namespaces, _runtime_try_install must
# report that the sandbox is unavailable, skip allocating temp copies, avoid a false
# "make install failed" warning, and fall back to copy-rule/git-tree scanning.
repo18="$tmp/repo-bwrap-unavail"
stub_nons="$tmp/no-ns-bin"
rtdep_tmp="$tmp/rtdep-tmp"
mkdir -p "$repo18/bin" "$repo18/aur" "$stub_nons" "$rtdep_tmp"
cat > "$stub_nons/bwrap" <<'EOF'
#!/bin/bash
echo "bwrap: Creating new namespace failed: Function not implemented" >&2
exit 1
EOF
chmod +x "$stub_nons/bwrap"
cat > "$repo18/bin/tool" <<'EOF'
#!/bin/bash
jq -r .name "$1"
EOF
printf '%s\n' 'install:' $'\tinstall -Dm755 bin/tool "$(DESTDIR)$(PREFIX)/bin/tool"' > "$repo18/Makefile"
cat > "$repo18/aur/aurgen.install.yaml" <<'EOF'
package:
  name: bwrap-unavail
EOF
git -C "$repo18" init -q
git -C "$repo18" config user.email "t@example.com"
git -C "$repo18" config user.name "t"
git -C "$repo18" remote add origin "https://example.com/testuser/bwrap-unavail.git"
git -C "$repo18" add bin/tool Makefile
git -C "$repo18" commit -q -m init

if ! (
    export PATH="$stub_nons:$stub:$PATH"
    export TMPDIR="$rtdep_tmp"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo18"
    export AUR_DIR="$repo18/aur"
    export PKGNAME=bwrap-unavail
    export AURGEN_ERROR_LOG="$tmp/err18.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >"$tmp/gen18.out" 2>"$tmp/gen18.err"; then
    echo "bwrap-unavail gen_pkgbuild0 failed"
    cat "$tmp/gen18.err"
    exit 1
fi

if ! grep -F -q '[detect_runtime_deps] bwrap sandbox unavailable; skipping make install scan' "$tmp/gen18.err"; then
    echo "missing bwrap sandbox unavailable warning"
    cat "$tmp/gen18.err"
    exit 1
fi
if grep -F -q '[detect_runtime_deps] make install failed' "$tmp/gen18.err"; then
    echo "false make install failed warning emitted when bwrap namespaces are unavailable"
    cat "$tmp/gen18.err"
    exit 1
fi
leaked18=$(find "$rtdep_tmp" -maxdepth 1 -name 'aurgen-rtdep-*' -print)
if [[ -n "$leaked18" ]]; then
    echo "aurgen-rtdep-* temp directory allocated when bwrap sandbox is unavailable"
    echo "$leaked18"
    exit 1
fi
pkgbuild18="$repo18/aur/PKGBUILD.0"
[[ -f "$pkgbuild18" ]] || fail "bwrap-unavail PKGBUILD.0 was not written"
# shellcheck disable=SC1090,SC2154
if ! (
    source "$pkgbuild18" || exit 1
    [[ "${depends[*]}" == "bash jq" ]] || exit 1
    exit 0
) >"$tmp/src18.out" 2>"$tmp/src18.err"; then
    echo "bwrap-unavail fallback scan did not detect bash jq"
    cat "$tmp/src18.err"
    cat "$pkgbuild18"
    exit 1
fi

# C++ compiler drivers resolve to their packages, so a shipped script calling g++ depends on gcc.
if ! (
    source "$ROOT/lib/detect-deps.sh" || exit 1
    [[ "$(_resolved_package g++)" == gcc ]] || exit 1
    [[ "$(_resolved_package clang++)" == clang ]] || exit 1
    printf '#!/bin/bash\ng++ -o a a.cc\nclang++ -o b b.cc\n' >| "$tmp/cxx.sh"
    cmds="$(_shell_commands "$tmp/cxx.sh")" || exit 1
    grep -F -x -q 'g++' <<< "$cmds" && grep -F -x -q 'clang++' <<< "$cmds" || exit 1
) >"$tmp/cxx.out" 2>"$tmp/cxx.err"; then
    echo "g++ or clang++ did not resolve to gcc or clang"
    cat "$tmp/cxx.out" "$tmp/cxx.err"
    exit 1
fi

# Turkish LC_ALL must keep IFS=... prefixes and commands containing i/I in _shell_commands.
tr_loc="$(LC_ALL=C grep -im1 '^tr_TR\.utf-\?8$' < <(locale -a 2>/dev/null) || true)"
if [[ -n "$tr_loc" ]]; then
    if ! (
        export LC_ALL=tr_TR.UTF-8
        source "$ROOT/lib/detect-deps.sh" || exit 1
        cmds="$(_shell_commands "$repo7/bin/assign.sh")" || exit 1
        LC_ALL=C grep -F -x -q cmake <<< "$cmds" || exit 1
        LC_ALL=C grep -F -x -q grep <<< "$cmds" || exit 1
        [[ "$(_resolved_package git)" == "git" ]] || exit 1
    ) >"$tmp/tr-rt.out" 2>"$tmp/tr-rt.err"; then
        echo "Turkish LC_ALL broke _shell_commands or _resolved_package"
        cat "$tmp/tr-rt.err"
        exit 1
    fi
else
    printf 'SKIP: tr_TR.UTF-8 unavailable, Turkish-locale _shell_commands and _resolved_package rows not run\n'
fi

# Deterministic stubbed-bwrap make install scan:
# - copies uncommitted working-tree edits (Makefile, shipped script) while skipping deleted tracked files
# - filters dependencies to installed files only
# - passes PKG_INSTALL_VARS (UNITDIR) to make install
# - detects systemd units via _runtime_systemd_units
stub_bwrap="$tmp/stub-bwrap"
mkdir -p "$stub_bwrap"
cat >| "$stub_bwrap/bwrap" <<'EOF'
#!/bin/bash
while (( $# > 0 )); do
    case "$1" in
        --unshare-all|--new-session|--die-with-parent) shift ;;
        --ro-bind|--bind) shift 3 ;;
        --dev|--proc|--tmpfs) shift 2 ;;
        --) shift; break ;;
        -*) shift ;;
        *) break ;;
    esac
done
exec "$@"
EOF
chmod +x "$stub_bwrap/bwrap"

# Copy rules and make install must both see the packaged working-tree files.
(
    set -e
    # A standalone test started by Make can inherit an include and recipe flags.
    export MAKEFILES="$tmp/caller.mk" MAKEFLAGS=-n GNUMAKEFLAGS=-t
    printf '$(file >%s,loaded)\n' "$tmp/makefile-loaded" > "$MAKEFILES"
    # shellcheck source=fixture-env.sh
    source "$ROOT/tests/fixture-env.sh"
    export PROJECT_ROOT="$tmp/repo-packaged" LIB_INSTALL_DIR="$ROOT/lib"
    export AUR_DIR="$PROJECT_ROOT/aur" PATH="$stub_bwrap:$stub:$PATH" TMPDIR="$tmp"
    export AURGEN_ERROR_LOG="$tmp/packaged.err" AURGEN_MODE=test color_enabled=0
    mkdir -p "$PROJECT_ROOT/bin"
    cd "$PROJECT_ROOT"
    git init -q
    printf 'bin/ignored\n' > .gitignore
    printf '#!/bin/sh\njq --version\n' > 'bin/shipped tool'
    printf '#!/bin/sh\nrsync --version\n' > bin/excluded
    printf '#!/bin/sh\ntar --version\n' > bin/ignored
    printf '#!/bin/sh\nsed --version\n' > make-only
    : > bin/replaced
    git add .gitignore bin make-only
    printf '#!/bin/sh\ncurl --version\n' >| 'bin/shipped tool'
    rm bin/replaced
    mkdir bin/replaced
    printf '#!/bin/sh\nwget --version\n' > bin/replaced/local

    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    # shellcheck disable=SC2034 # read by filter_pkgbuild_sources
    PKG_EXCLUDE=(bin/excluded)
    packaged_deps="$(detect_runtime_deps)"
    [[ "${packaged_deps% }" == 'bash curl' ]] || fail "copy rules produced unexpected dependencies ($packaged_deps)"

    cat > Makefile <<'MAKE'
install:
	cp -R bin "$(DESTDIR)/bin"
	cp make-only "$(DESTDIR)/bin/"
MAKE
    git add Makefile
    packaged_deps="$(detect_runtime_deps)"
    [[ ! -e "$tmp/makefile-loaded" ]] || fail "make loaded the caller's makefile"
    [[ "${packaged_deps% }" == 'bash curl sed' ]] || fail "make install produced unexpected dependencies ($packaged_deps)"
) >"$tmp/packaged.out" 2>&1
packaged_status=$?
(( packaged_status == 0 )) || fail "packaged-file dependency scan failed" "$tmp/packaged.out"

repo19="$tmp/repo-stub-bwrap"
mkdir -p "$repo19/bin" "$repo19/extra" "$repo19/systemd" "$repo19/aur"
cat > "$repo19/bin/shipped.sh" <<'EOF'
#!/bin/bash
jq -r .name "$1"
EOF
cat > "$repo19/bin/unshipped.sh" <<'EOF'
#!/bin/bash
rsync -a src dst
EOF
printf '#!/bin/bash\nexit 0\n' > "$repo19/extra/removed.sh"
printf '[Unit]\nDescription=Demo\n' > "$repo19/systemd/demo.service"
printf '[Unit]\nDescription=Demo Timer\n' > "$repo19/systemd/demo.timer"
printf '%s\n' 'install:' $'\tinstall -Dm755 bin/unshipped.sh "$(DESTDIR)$(PREFIX)/bin/unshipped.sh"' > "$repo19/Makefile"
cat > "$repo19/aur/aurgen.install.yaml" <<'EOF'
package:
  name: stub-bwrap-demo
  install_vars:
    - UNITDIR=/usr/lib/systemd/system
EOF
git -C "$repo19" init -q
git -C "$repo19" config user.email "t@example.com"
git -C "$repo19" config user.name "t"
git -C "$repo19" remote add origin "https://example.com/testuser/stub-bwrap-demo.git"
git -C "$repo19" add bin/shipped.sh bin/unshipped.sh extra/removed.sh systemd/demo.service systemd/demo.timer Makefile aur/aurgen.install.yaml
git -C "$repo19" commit -q -m init

# Uncommitted working-tree edits: change Makefile install target, add curl to shipped.sh,
# and delete extra/removed.sh from disk without git rm.
cat >| "$repo19/bin/shipped.sh" <<'EOF'
#!/bin/bash
jq -r .name "$1"
curl -fsSL https://example.com >/dev/null
EOF
printf '%s\n' \
    'install:' \
    $'\tinstall -Dm755 bin/shipped.sh "$(DESTDIR)$(PREFIX)/bin/shipped.sh"' \
    $'\tinstall -Dm644 systemd/demo.service "$(DESTDIR)$(UNITDIR)/demo.service"' \
    $'\tinstall -Dm644 systemd/demo.timer "$(DESTDIR)$(UNITDIR)/demo.timer"' >| "$repo19/Makefile"
rm -f -- "$repo19/extra/removed.sh"

rtdep19_tmp="$tmp/rtdep19-tmp"
mkdir -p "$rtdep19_tmp"
if ! (
    export PATH="$stub_bwrap:$stub:$PATH"
    export TMPDIR="$rtdep19_tmp"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo19"
    export AUR_DIR="$repo19/aur"
    export PKGNAME=stub-bwrap-demo
    export AURGEN_ERROR_LOG="$tmp/err19.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    scan_out="$(detect_runtime_deps --units)" || exit 1
    mapfile -t scan_lines <<< "$scan_out"
    [[ " ${scan_lines[0]} " == *" bash "* ]] || exit 1
    [[ " ${scan_lines[0]} " == *" curl "* ]] || exit 1
    [[ " ${scan_lines[0]} " == *" jq "* ]] || exit 1
    [[ " ${scan_lines[0]} " != *" rsync "* ]] || exit 1
    [[ "${scan_lines[1]:-}" == "system:demo.timer" ]] || exit 1
    gen_pkgbuild0 || exit 1
) >"$tmp/gen19.out" 2>"$tmp/gen19.err"; then
    echo "stubbed-bwrap make install scan failed"
    cat "$tmp/gen19.err"
    exit 1
fi

grep -F -q '[detect_runtime_deps] source: installed files' "$tmp/gen19.err" || {
    echo "stubbed-bwrap did not use installed files scan"
    cat "$tmp/gen19.err"
    exit 1
}
pkgbuild19="$repo19/aur/PKGBUILD.0"
[[ -f "$pkgbuild19" ]] || fail "stubbed-bwrap PKGBUILD.0 was not written"
if ! (
    # shellcheck disable=SC1090
    source "$pkgbuild19" || exit 1
    [[ "${depends[*]}" == "bash curl jq" ]] || exit 1
    [[ "${install:-}" == "stub-bwrap-demo.install" ]] || exit 1
) >"$tmp/src19.out" 2>"$tmp/src19.err"; then
    echo "stubbed-bwrap PKGBUILD.0 depends/install mismatch"
    cat "$pkgbuild19"
    exit 1
fi
grep -Fq 'systemctl enable --now demo.timer' "$repo19/aur/stub-bwrap-demo.install" || {
    echo "stubbed-bwrap install scriptlet missing systemd timer unit"
    cat "$repo19/aur/stub-bwrap-demo.install"
    exit 1
}
leaked19=$(find "$rtdep19_tmp" -maxdepth 1 -name 'aurgen-rtdep-*' -print)
if [[ -n "$leaked19" ]]; then
    echo "stubbed-bwrap leaked temp dir: $leaked19"
    exit 1
fi

# Non-git fallback in _runtime_project_copy copies working-tree files cleanly via tar.
nongit19="$tmp/nongit19"
mkdir -p "$nongit19/bin" "$nongit19/aur"
printf '#!/bin/bash\njq . "$1"\n' > "$nongit19/bin/tool.sh"
printf '%s\n' 'install:' $'\tinstall -Dm755 bin/tool.sh "$(DESTDIR)$(PREFIX)/bin/tool.sh"' > "$nongit19/Makefile"
if ! (
    export PATH="$stub_bwrap:$stub:$PATH"
    export TMPDIR="$rtdep19_tmp"
    export PROJECT_ROOT="$nongit19"
    export AURGEN_ERROR_LOG="$tmp/err19-nongit.log"
    export AURGEN_MODE=test
    export color_enabled=0
    export LIB_INSTALL_DIR="$ROOT/lib"
    # shellcheck source=../lib/helpers.sh
    source "$ROOT/lib/helpers.sh" || exit 1
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    got="$(detect_runtime_deps)" || exit 1
    [[ " $got " == *" bash "* && " $got " == *" jq "* ]] || exit 1
) >"$tmp/nongit19.out" 2>"$tmp/nongit19.err"; then
    echo "non-git tar fallback in _runtime_project_copy failed"
    cat "$tmp/nongit19.err"
    exit 1
fi
grep -F -q '[detect_runtime_deps] source: installed files' "$tmp/nongit19.err" || {
    echo "non-git fallback did not use installed files scan"
    cat "$tmp/nongit19.err"
    exit 1
}

# !name in package.depends drops a detected runtime dependency without writing !name;
# plain names still add, an unmatched !name is harmless, and an invalid !name is rejected.
repo20="$tmp/repo-drop-dep"
mkdir -p "$repo20/bin" "$repo20/aur"
cat > "$repo20/bin/run.sh" <<'EOF'
#!/bin/bash
jq -r .name "$1"
EOF
cat > "$repo20/aur/aurgen.install.yaml" <<'EOF'
package:
  name: drop-dep
  depends: [!jq, curl]
EOF
git -C "$repo20" init -q
git -C "$repo20" config user.email "t@example.com"
git -C "$repo20" config user.name "t"
git -C "$repo20" remote add origin "https://example.com/testuser/drop-dep.git"
git -C "$repo20" add bin/run.sh
git -C "$repo20" commit -q -m init

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo20"
    export AUR_DIR="$repo20/aur"
    export PKGNAME=drop-dep
    export AURGEN_ERROR_LOG="$tmp/err20.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    gen_pkgbuild0 || exit 1
) >"$tmp/gen20.out" 2>"$tmp/gen20.err"; then
    echo "drop-dep gen_pkgbuild0 failed"
    cat "$tmp/gen20.err"
    exit 1
fi

pkgbuild20="$repo20/aur/PKGBUILD.0"
[[ -f "$pkgbuild20" ]] || fail "drop-dep PKGBUILD.0 was not written"
if ! (
    # shellcheck disable=SC1090,SC2154
    source "$pkgbuild20" || exit 1
    [[ "${depends[*]}" == "curl bash" ]] || exit 1
    for dep in "${depends[@]}"; do
        case "$dep" in
            jq|\!*) exit 1 ;;
        esac
    done
) >"$tmp/src20.out" 2>"$tmp/src20.err"; then
    echo "depends: [!jq, curl] did not yield curl without jq"
    cat "$pkgbuild20"
    exit 1
fi

cat >| "$repo20/aur/aurgen.install.yaml" <<'EOF'
package:
  name: drop-dep
  depends:
    - !jq
    - !unmatched-pkg
    - curl
EOF
if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo20"
    export AUR_DIR="$repo20/aur"
    export PKGNAME=drop-dep
    export AURGEN_ERROR_LOG="$tmp/err20b.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    gen_pkgbuild0 || exit 1
    # shellcheck disable=SC1090,SC2154
    source "$pkgbuild20" || exit 1
    [[ "${depends[*]}" == "curl bash" ]] || exit 1
) >"$tmp/gen20b.out" 2>"$tmp/gen20b.err"; then
    echo "unmatched !name in depends failed"
    cat "$tmp/gen20b.err"
    cat "$pkgbuild20"
    exit 1
fi

for bad_dep in '!' '!-bad' '!.bad' '!Bad' '!jq>=1.0'; do
    printf 'package:\n  depends: ["%s"]\n' "$bad_dep" >| "$repo20/aur/aurgen.install.yaml"
    if (
        export LIB_INSTALL_DIR="$ROOT/lib"
        export AUR_DIR="$repo20/aur"
        export AURGEN_ERROR_LOG="$tmp/err20-bad.log"
        export AURGEN_MODE=test
        export color_enabled=0
        # shellcheck source=../lib/colors.sh
        source "$ROOT/lib/colors.sh"
        init_colors
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/config.sh
        source "$ROOT/lib/config.sh"
        load_aurgen_config
    ) >"$tmp/bad20.out" 2>"$tmp/bad20.err"; then
        echo "load_aurgen_config accepted invalid depends entry: $bad_dep"
        exit 1
    fi
done

# Command wrappers (exec, command, nohup, nice, timeout, sudo, env, stdbuf, xargs)
# report both the mapped wrapper package and the command run after wrapper options.
repo21="$tmp/repo-wrappers"
mkdir -p "$repo21/bin" "$repo21/aur"
cat > "$repo21/bin/wrap.sh" <<'EOF'
#!/bin/bash
(exec -a showname sed -n 1p f)
command -p tar xf a.tar
if command -v paccache >/dev/null 2>&1; then :; fi
command -V gpg >/dev/null 2>&1
nohup wget https://example.com
nice -n 10 jq .
timeout -k 5 -s TERM 10 curl https://example.com
sudo -u x rsync -a src dst
env -i -u OLD -C /tmp NAME=value gzip -d a.gz
stdbuf -oL -e 0 xz -d a.xz
printf '%s\0' a | xargs -0 -n 1 -P 2 -I {} cmake -P {}
EOF
cat > "$repo21/aur/aurgen.install.yaml" <<'EOF'
package:
  name: wrappers-demo
EOF
git -C "$repo21" init -q
git -C "$repo21" config user.email "t@example.com"
git -C "$repo21" config user.name "t"
git -C "$repo21" remote add origin "https://example.com/testuser/wrappers-demo.git"
git -C "$repo21" add bin/wrap.sh
git -C "$repo21" commit -q -m init

if ! (
    # shellcheck source=../lib/detect-deps.sh
    source "$ROOT/lib/detect-deps.sh" || exit 1
    cmds="$(_shell_commands "$repo21/bin/wrap.sh")" || exit 1
    printf '%s\n' "$cmds"
    for cmd in sed tar nohup wget nice jq timeout curl sudo rsync env gzip stdbuf xz printf xargs cmake; do
        grep -F -x -q "$cmd" <<< "$cmds" || { echo "missing wrapped command: $cmd"; exit 1; }
    done
    for non_cmd in exec showname paccache gpg 10 5 TERM x OLD /tmp NAME=value L 0 1 2 '{}'; do
        ! grep -F -x -q "$non_cmd" <<< "$cmds" || { echo "unexpected non-command reported: $non_cmd"; exit 1; }
    done
    cmds="$(_shell_guarded_commands "$repo21/bin/wrap.sh")" || exit 1
    # command -V is a presence query as much as command -v.
    [[ "$(sort <<< "$cmds" | tr '\n' ' ')" == "gpg paccache " ]] || { echo "unexpected guarded commands: $cmds"; exit 1; }
) >"$tmp/src21-cmds.out" 2>"$tmp/src21-cmds.err"; then
    echo "wrapper command extraction failed"
    cat "$tmp/src21-cmds.out"
    cat "$tmp/src21-cmds.err"
    exit 1
fi

if ! (
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export PROJECT_ROOT="$repo21"
    export AUR_DIR="$repo21/aur"
    export PKGNAME=wrappers-demo
    export AURGEN_ERROR_LOG="$tmp/err21.log"
    export AURGEN_MODE=test
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config || exit 1
    gen_pkgbuild0 || exit 1
) >"$tmp/gen21.out" 2>"$tmp/gen21.err"; then
    echo "wrappers gen_pkgbuild0 failed"
    cat "$tmp/gen21.err"
    exit 1
fi

pkgbuild21="$repo21/aur/PKGBUILD.0"
[[ -f "$pkgbuild21" ]] || fail "wrappers PKGBUILD.0 was not written"
if ! (
    # shellcheck disable=SC1090,SC2154
    source "$pkgbuild21" || exit 1
    [[ "${depends[*]}" == "bash cmake coreutils curl findutils gzip jq rsync sed sudo tar wget xz" ]] || exit 1
) >"$tmp/src21.out" 2>"$tmp/src21.err"; then
    echo "wrappers runtime dependencies did not include both wrapper and target packages"
    cat "$tmp/src21.err"
    cat "$pkgbuild21"
    exit 1
fi

# A function a script defines is not a dependency of that file, while a real call elsewhere still is.
repo21="$tmp/repo-func-dep"
mkdir -p "$repo21/bin"
cat > "$repo21/bin/own.sh" <<'EOF'
#!/bin/bash
convert() { printf '%s\n' "$1"; }
patch () {
    :
}
function zip { :; }
xz() { :; }
convert a
patch
zip
xz
EOF
printf '#!/bin/bash\nxz -d words.xz\n' > "$repo21/bin/use.sh"
cat > "$repo21/bin/other.sh" <<'EOF'
#!/bin/bash
curl -fsS https://example.com
EOF
git -C "$repo21" init -q
git -C "$repo21" add bin
git -C "$repo21" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
if ! got21="$(
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$repo21" AURGEN_ERROR_LOG="$tmp/err21.log" AURGEN_MODE=test color_enabled=0
    # gen-pkgbuild0.sh brings filter_pkgbuild_sources, which the tracked-files scan needs.
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh" || exit 1
    detect_runtime_deps
)"; then
    fail "detect_runtime_deps failed on script-defined functions"
fi
for unwanted in imagemagick patch zip; do
    [[ " $got21 " != *" $unwanted "* ]] || fail "a script-defined function became a dependency: $unwanted (got: $got21)"
done
for wanted in curl xz; do
    [[ " $got21 " == *" $wanted "* ]] || fail "a real command call was lost next to script functions: $wanted (got: $got21)"
done


# Tools map to the package that ships the binary: gtk3 for gtk-*, gtk4 for gtk4-*, qt5-base for qmake/moc/uic, qt6-base for qmake6.
if ! (
    # shellcheck source=../lib/tool-mapping.sh
    source "$ROOT/lib/tool-mapping.sh" || exit 1
    for pair in gtk-launch:gtk3 gtk-builder-tool:gtk3 gtk4-launch:gtk4 qmake:qt5-base moc:qt5-base uic:qt5-base qmake6:qt6-base nice:coreutils stdbuf:coreutils; do
        [[ "$(map_tool_to_package "${pair%%:*}")" == "${pair#*:}" ]] || { echo "${pair%%:*} -> $(map_tool_to_package "${pair%%:*}"), want ${pair#*:}"; exit 1; }
    done
) >"$tmp/map22.out" 2>&1; then
    fail "tool mapping sends a binary to the wrong package" "$tmp/map22.out"
fi

# Commands with no package mapping are named once on stderr; builtins, the project's own scripts and
# functions of another script are not.
repo23="$tmp/repo-unmapped"
mkdir -p "$repo23/bin"
printf '#!/bin/bash\necho x\ncd /\ninotifywait -m .\nxdotool key a\nmytool --x\nnice -n 5 true\nstdbuf -oL cat f\nlog_note x\n' > "$repo23/bin/run.sh"
printf 'log_note() { echo "$1"; }\n' > "$repo23/bin/zlib.sh"
printf '#!/bin/bash\n' > "$repo23/bin/mytool"
# A dotfile has an empty stem; collecting the project's own names must not trip on it.
printf 'note\n' > "$repo23/.notes"
git -C "$repo23" init -q
git -C "$repo23" add bin .notes
git -C "$repo23" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
if ! (
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$repo23" AURGEN_ERROR_LOG="$tmp/err23.log" AURGEN_MODE=test color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh" || exit 1
    detect_runtime_deps >/dev/null
) 2>"$tmp/unmapped23.err"; then
    fail "detect_runtime_deps failed on unmapped commands"
fi
grep -Fq 'no package mapping for: inotifywait xdotool ' "$tmp/unmapped23.err" || fail "unmapped commands were not named (stderr: $(tr '\n' ' ' < "$tmp/unmapped23.err"))"
if grep -Eq ' (echo|cd|mytool|nice|stdbuf|log_note) ' < <(grep 'no package mapping' "$tmp/unmapped23.err"); then
    fail "a builtin or the project's own script or function was reported as unmapped"
fi

# command -V, -pv, -p -v and -v -- are presence guards: the command they check is not a hard dependency.
repo24="$tmp/repo-guard-forms"
mkdir -p "$repo24/bin"
cat > "$repo24/bin/run.sh" <<'EOF'
#!/bin/bash
if command -V gpg >/dev/null 2>&1; then gpg --version; fi
if command -pv jq >/dev/null 2>&1; then jq . f; fi
if command -p -v curl >/dev/null 2>&1; then curl -fsS https://example.com; fi
EOF
git -C "$repo24" init -q
git -C "$repo24" add bin
git -C "$repo24" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
guard_deps() (
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$repo24" AURGEN_ERROR_LOG="$tmp/err24.log" AURGEN_MODE=test color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh" || exit 1
    # shellcheck disable=SC2034
    (( ${#guard_depends[@]} == 0 )) || PKG_DEPENDS=("${guard_depends[@]}")
    detect_runtime_deps "$@"
)
guard_depends=()
got24="$(guard_deps 2>"$tmp/guard24.err")" || fail "detect_runtime_deps failed on command -V/-pv guards" "$tmp/guard24.err"
for guarded_pkg in gnupg jq curl; do
    [[ " $got24 " != *" $guarded_pkg "* ]] || fail "a command behind a command -V/-pv guard became a hard dependency: $guarded_pkg (got: $got24)"
done
grep -Fq 'optdepends suggestion: jq jq' "$tmp/guard24.err" || fail "the optional jq branch lost its suggestion" "$tmp/guard24.err"

# Failure on a missing tool requires it even when the probe is its only mention.
# An optional branch also cannot hide an unconditional call later in this file.
cat >| "$repo24/bin/run.sh" <<'EOF'
#!/bin/bash
if ! command -v jq >/dev/null 2>&1; then
    echo "jq is required" >&2
    exit 1
fi
jq .
command -v gpg >/dev/null || { echo "gpg is required" >&2; exit 1; }
if command -v curl >/dev/null; then curl --version; fi
curl --version
command -v notify-send >/dev/null && \
    /usr/bin/env notify-send done
EOF
got24="$(guard_deps 2>|"$tmp/guard24.err")" || fail "detect_runtime_deps failed on required checks" "$tmp/guard24.err"
[[ "${got24% }" == "bash coreutils curl gnupg jq" ]] || fail "wrong dependencies for checked commands (got: $got24)"
grep -Fq 'optdepends suggestion: libnotify notify-send' "$tmp/guard24.err" || fail "the guarded notification lost its suggestion" "$tmp/guard24.err"
if grep -Eq 'optdepends suggestion: (jq|gnupg) ' "$tmp/guard24.err"; then
    fail "a missing-tool failure suggested an optional dependency" "$tmp/guard24.err"
fi

# A branch that exits zero on a missing tool leaves only the paths that have it after fi,
# and a bare return after : succeeds. A return ends only its function, a case arm exit
# ends only that arm, and a bare exit after another command still fails.
cat >| "$repo24/bin/run.sh" <<'EOF'
#!/bin/bash
if ! command -v jq >/dev/null 2>&1; then
    echo "jq is missing, skipping" >&2
    exit 0
fi
jq .
show() {
    if ! command -v gpg >/dev/null; then
        :
        return
    fi
    gpg --version
}
fetch() {
    command -v curl >/dev/null || return 0
    curl --version
}
curl -fsS https://example.com
if ! command -v xz >/dev/null; then
    case "$mode" in strict) exit 0 ;; esac
    echo "continuing without xz"
fi
xz -d a.xz
if ! command -v wget >/dev/null; then echo "wget is required" >&2; exit; fi
wget https://example.com
EOF
got24="$(guard_deps 2>|"$tmp/guard24.err")" || fail "detect_runtime_deps failed on successful missing-tool exits" "$tmp/guard24.err"
[[ "${got24% }" == "bash curl wget xz" ]] || fail "wrong dependencies after successful missing-tool exits (got: $got24)"
grep -Fq 'optdepends suggestion: jq jq' "$tmp/guard24.err" || fail "a tool skipped by exit 0 lost its suggestion" "$tmp/guard24.err"
grep -Fq 'optdepends suggestion: gnupg gpg' "$tmp/guard24.err" || fail "a tool skipped by : and return lost its suggestion" "$tmp/guard24.err"

# A true or : on the right of && leaves the status of the left side, so a bare exit
# after it may fail; a true on its own still makes the bare exit succeed.
cat >| "$repo24/bin/run.sh" <<'EOF'
#!/bin/bash
if ! command -v jq >/dev/null; then false && true; exit; fi; jq .
if ! command -v gpg >/dev/null; then echo "no gpg" >&2 && :; exit; fi
gpg --version
if ! command -v curl >/dev/null; then true; exit; fi; curl --version
EOF
got24="$(guard_deps 2>|"$tmp/guard24.err")" || fail "detect_runtime_deps failed on && true before a bare exit" "$tmp/guard24.err"
[[ "${got24% }" == "bash gnupg jq" ]] || fail "wrong dependencies for && true before a bare exit (got: $got24)"
grep -Fq 'optdepends suggestion: curl curl' "$tmp/guard24.err" || fail "a tool skipped by true and a bare exit lost its suggestion" "$tmp/guard24.err"

# A true or : on the right of || always leaves zero, so the bare exit still succeeds.
cat >| "$repo24/bin/run.sh" <<'EOF'
#!/bin/bash
if ! command -v jq >/dev/null; then echo "no jq" >&2 || true; exit; fi; jq .
show() {
    if ! command -v gpg >/dev/null; then echo "no gpg" >&2 || :; return; fi
    gpg --version
}
if ! command -v curl >/dev/null; then false && echo x || true; exit; fi; curl --version
EOF
got24="$(guard_deps 2>|"$tmp/guard24.err")" || fail "detect_runtime_deps failed on || true before a bare exit" "$tmp/guard24.err"
[[ "${got24% }" == "bash" ]] || fail "wrong dependencies for || true before a bare exit (got: $got24)"
grep -Fq 'optdepends suggestion: jq jq' "$tmp/guard24.err" || fail "a tool skipped by || true and a bare exit lost its suggestion" "$tmp/guard24.err"
grep -Fq 'optdepends suggestion: gnupg gpg' "$tmp/guard24.err" || fail "a tool skipped by || : and a bare return lost its suggestion" "$tmp/guard24.err"
grep -Fq 'optdepends suggestion: curl curl' "$tmp/guard24.err" || fail "a tool skipped by && x || true and a bare exit lost its suggestion" "$tmp/guard24.err"

# A failing exit reached only when every alternative is missing requires none of them,
# in an elif chain, a nested check or a chain of ||.
for chain in \
    'if command -v curl >/dev/null; then curl -V; elif command -v wget >/dev/null; then wget -V; else exit 1; fi' \
    'if ! command -v curl >/dev/null; then command -v wget >/dev/null || exit 1; fi' \
    'command -v curl >/dev/null || command -v wget >/dev/null || exit 1'; do
    printf '#!/bin/bash\n%s\n' "$chain" >| "$repo24/bin/run.sh"
    got24="$(guard_deps --units 2>|"$tmp/guard24.err")" || fail "detect_runtime_deps failed on alternative tools" "$tmp/guard24.err"
    [[ "$(head -n 1 <<< "$got24")" == "bash " ]] || fail "an alternative tool became a hard dependency: $chain (got: $got24)"
    for guarded_pkg in curl wget; do
        grep -Fq "optdepends suggestion: $guarded_pkg $guarded_pkg" "$tmp/guard24.err" || fail "an alternative tool lost its suggestion: $chain" "$tmp/guard24.err"
    done
    if grep -Fq 'in depends although' "$tmp/guard24.err"; then
        fail "an optional alternative was reported as a hard dependency: $chain" "$tmp/guard24.err"
    fi
done

# A tool whose absence alone reaches the failing exit stays required: each one of a joint
# check, and one probed again after an attempt to install it.
for chain in \
    'if ! command -v curl >/dev/null || ! command -v wget >/dev/null; then exit 1; fi' \
    'command -v curl >/dev/null && command -v wget >/dev/null || exit 1' \
    'hash curl wget || exit 1' \
    'command -v curl >/dev/null || exit 1; command -v wget >/dev/null || exit 1' \
    'if ! command -v curl; then setup; command -v /usr/bin/curl || exit 1; fi; command -v wget || exit 1'; do
    printf '#!/bin/bash\nsetup() { :; }\n%s\n' "$chain" >| "$repo24/bin/run.sh"
    got24="$(guard_deps --units 2>|"$tmp/guard24.err")" || fail "detect_runtime_deps failed on joint checks" "$tmp/guard24.err"
    [[ "$(head -n 1 <<< "$got24")" == "bash curl wget " ]] || fail "a required tool was left out of depends: $chain (got: $got24)"
    grep -Fq 'in depends although the scripts probe for them: curl wget (' "$tmp/guard24.err" || fail "required tools were not named: $chain" "$tmp/guard24.err"
    if grep -Fq 'optdepends suggestion:' "$tmp/guard24.err"; then
        fail "a required tool was suggested for optdepends: $chain" "$tmp/guard24.err"
    fi
done

# Alternatives that all come from one package keep that package required, also when the
# conditions check other tools too.
while IFS='|' read -r guarded_pkg chain; do
    printf '#!/bin/bash\n%s\n' "$chain" >| "$repo24/bin/run.sh"
    got24="$(guard_deps --units 2>|"$tmp/guard24.err")" || fail "detect_runtime_deps failed on alternatives of one package" "$tmp/guard24.err"
    [[ "$(head -n 1 <<< "$got24")" == "bash $guarded_pkg " ]] || fail "alternatives of one package gave the wrong depends: $chain (got: $got24)"
    grep -Fq "in depends although the scripts probe for them: $guarded_pkg (" "$tmp/guard24.err" || fail "the package of the alternatives was not named: $chain" "$tmp/guard24.err"
    if grep -Fq "optdepends suggestion: $guarded_pkg " "$tmp/guard24.err"; then
        fail "the package of the alternatives was suggested for optdepends too: $chain" "$tmp/guard24.err"
    fi
done <<'EOF'
python|if command -v python3 >/dev/null; then PY=python3; elif command -v python >/dev/null; then PY=python; else exit 1; fi
python|if ! command -v python3 >/dev/null; then command -v /usr/bin/python >/dev/null || exit 1; fi
nodejs|if command -v node >/dev/null; then N=node; elif command -v nodejs >/dev/null; then N=nodejs; else exit 1; fi
gawk|if ! command -v gawk >/dev/null; then command -v awk >/dev/null || exit 1; fi
pkgconf|if command -v pkg-config >/dev/null; then P=pkg-config; elif command -v pkgconf >/dev/null; then P=pkgconf; else exit 1; fi
imagemagick|if ! command -v convert >/dev/null; then command -v identify >/dev/null || exit 1; fi
python|if ! hash python3 curl; then hash wget python || exit 1; fi
EOF

# One package behind only some of the alternatives, or behind a name the script defines
# itself, is not required.
for chain in \
    'if command -v python3; then :; elif command -v python; then :; elif command -v curl; then :; else exit 1; fi' \
    'python3() { :; }; if command -v python3; then :; elif command -v python; then :; else exit 1; fi'; do
    printf '#!/bin/bash\n%s\n' "$chain" >| "$repo24/bin/run.sh"
    got24="$(guard_deps --units 2>|"$tmp/guard24.err")" || fail "detect_runtime_deps failed on partly shared alternatives" "$tmp/guard24.err"
    [[ "$(head -n 1 <<< "$got24")" == "bash " ]] || fail "a replaceable package became a hard dependency: $chain (got: $got24)"
    grep -Fq 'optdepends suggestion: python python' "$tmp/guard24.err" || fail "a replaceable package lost its suggestion: $chain" "$tmp/guard24.err"
done

# A configured depend is neither suggested nor reported; a dropped one stays a suggestion.
cat >| "$repo24/bin/run.sh" <<'EOF'
#!/bin/bash
if command -v curl >/dev/null; then curl -V; fi
if command -v jq >/dev/null; then jq .; fi
jq .
EOF
guard_depends=('curl>=8' '!jq')
got24="$(guard_deps --units 2>|"$tmp/guard24.err")" || fail "detect_runtime_deps failed on configured depends" "$tmp/guard24.err"
guard_depends=()
[[ "$(head -n 1 <<< "$got24")" == "curl>=8 bash " ]] || fail "wrong dependencies with configured depends (got: $got24)"
grep -Fq 'optdepends suggestion: jq jq' "$tmp/guard24.err" || fail "a dropped jq lost its suggestion" "$tmp/guard24.err"
if grep -Eq 'optdepends suggestion: curl|in depends although' "$tmp/guard24.err"; then
    fail "a configured curl was suggested or reported" "$tmp/guard24.err"
fi

cat >| "$repo24/bin/run.sh" <<'EOF'
#!/bin/bash
jq() { :; }
/usr/bin/jq .
/bin/gzip -d a.gz
"/usr/sbin/tar" tf a.tar
'/sbin/gpg' --version
./bin/wget
/opt/bin/curl
/usr/bin/private/rsync
EOF
got24="$(guard_deps 2>|"$tmp/guard24.err")" || fail "detect_runtime_deps failed on literal command paths" "$tmp/guard24.err"
[[ "${got24% }" == "bash gnupg gzip jq tar" ]] || fail "wrong dependencies for literal command paths (got: $got24)"

cat >| "$repo24/bin/run.sh" <<'EOF'
#!/bin/bash
jq() { command -p -- jq -er "$@"; }
env() { command env "$@"; }
curl() { :; }
jq .
curl
command -v wget
command -V tar
type gzip
which xz
hash rsync
EOF
got24="$(guard_deps 2>|"$tmp/guard24.err")" || fail "scan of a command wrapper failed" "$tmp/guard24.err"
[[ "${got24% }" == "bash coreutils jq which" ]] || fail "wrong dependencies for command wrapper and queries (got: $got24)"

git -C "$repo24" mv bin/run.sh bin/run
printf '#!/usr/bin/env -S LC_ALL=C DEMO_1=x /usr/bin/bash -e\njq .\n' >| "$repo24/bin/run"
got24="$(guard_deps 2>|"$tmp/guard24.err")" || fail "scan of env assignments failed" "$tmp/guard24.err"
[[ "${got24% }" == "bash jq" ]] || fail "env assignments hid an extensionless script (got: $got24)"

mkdir -p "$repo24/scripts" "$repo24/share/man"
git -C "$repo24" mv bin/run scripts/demo
rmdir "$repo24/bin"
printf '#!/bin/bash\njq .\n' >| "$repo24/scripts/demo"
printf '.TH DEMO 1\n' > "$repo24/share/man/demo.1"
printf 'install:\n\tinstall -Dm755 scripts/demo $(DESTDIR)/usr/bin/demo\n' > "$repo24/Makefile"
git -C "$repo24" add Makefile share
got24="$(PATH="$stub_nons:$PATH" guard_deps 2>|"$tmp/guard24.err")" || fail "install fallback failed" "$tmp/guard24.err"
[[ "${got24% }" == "bash jq" ]] || fail "a data directory hid a script after the install scan failed (got: $got24)"

# A "name() {" line inside a heredoc body defines nothing: the real curl call stays a dependency.
repo25="$tmp/repo-heredoc-func"
mkdir -p "$repo25/bin"
cat > "$repo25/bin/run.sh" <<'OUTER'
#!/bin/bash
cat <<'END'
curl() {
    echo example
}
END
curl -fsS https://example.com
OUTER
git -C "$repo25" init -q
git -C "$repo25" add bin
git -C "$repo25" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
if ! got25="$(
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$repo25" AURGEN_ERROR_LOG="$tmp/err25.log" AURGEN_MODE=test color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh" || exit 1
    detect_runtime_deps 2>/dev/null
)"; then
    fail "detect_runtime_deps failed on a heredoc holding a function definition"
fi
[[ " $got25 " == *" curl "* ]] || fail "a function text inside a heredoc dropped the real curl dependency (got: $got25)"

# A << in a comment, a string or an arithmetic shift, or a heredoc delimiter with a dash,
# must not hide the functions defined after it.
repo26="$tmp/repo-fake-heredoc"
mkdir -p "$repo26/bin"
cat > "$repo26/bin/run.sh" <<'OUTER'
#!/bin/bash
# usage: cat <<EOF
x=$(( 1 << 3 ))
echo "write <<EOF here"
patch() { :; }
cat <<END-OF
text
END-OF
zip() { :; }
patch
zip
curl -fsS https://example.com
OUTER
git -C "$repo26" init -q
git -C "$repo26" add bin
git -C "$repo26" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
if ! got26="$(
    export PATH="$stub:$PATH" LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$repo26" AURGEN_ERROR_LOG="$tmp/err26.log" AURGEN_MODE=test color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh" || exit 1
    detect_runtime_deps 2>/dev/null
)"; then
    fail "detect_runtime_deps failed on fake heredoc markers"
fi
for unwanted in patch zip; do
    [[ " $got26 " != *" $unwanted "* ]] || fail "a fake heredoc marker hid the definition of $unwanted (got: $got26)"
done
# A heredoc that never closes would hide everything after it, the real curl call too.
[[ " $got26 " == *" curl "* ]] || fail "a fake heredoc marker hid the commands after it (got: $got26)"

# Each source mode scans the files it ships, and nothing outside the project is opened:
# not through a tracked directory replaced by a symlink, a tracked symlink to an external
# file, or a copy root linking out. An in-project linked copy root lists its target's files.
outside27="$tmp/outside-tree"
repo27="$tmp/repo-scan-inputs"
mkdir -p "$outside27/tools" "$repo27/tools" "$repo27/scripts/share" "$repo27/bin" "$repo27/.github" "$repo27/aur" \
    "$repo27/examples" "$repo27/docs"
printf '#!/bin/sh\nrsync -a a b\naurgen_outside_sentinel\n' > "$outside27/tools/run.sh"
printf '#!/bin/sh\njq .\n' > "$repo27/tools/run.sh"
printf '#!/bin/sh\nwget -q x\n' > "$repo27/scripts/share/fetch.sh"
# A shebang marks a script whatever its name.
printf '#!/bin/sh\ncurl -fsS x\n' > "$repo27/bin/plain.bin"
# package.exclude keeps examples/ out of dependency detection in every source mode.
printf '#!/bin/sh\npatch -p1 < x\n' > "$repo27/examples/demo.sh"
printf 'notes\n' > "$repo27/docs/notes.txt"
printf '#!/bin/sh\nzip -r a b\n' > "$repo27/.github/ci.sh"
printf '#!/bin/sh\nunzip a\n' > "$repo27/aur/helper.sh"
ln -s scripts/share "$repo27/share"
ln -s "$outside27/tools" "$repo27/ext"
ln -s "$outside27/tools/run.sh" "$repo27/bin/outside-link"
git -C "$repo27" init -q
git -C "$repo27" add .
git -C "$repo27" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q -m init
rm -rf "$repo27/tools"
ln -s "$outside27/tools" "$repo27/tools"

# Usage: scan27 <package.source> <kept path or empty> [copy rule...]
scan27() {
    local source="$1" keep27="$2"
    shift 2
    (
        export PATH="$stub:$PATH" PROJECT_ROOT="$repo27"
        cd "$ROOT" || exit 1
        # shellcheck source=../lib/detect-deps.sh
        source lib/detect-deps.sh || exit 1
        declare -F warn >/dev/null || warn() { printf '%s\n' "$*" >&2; }
        cd "$repo27" || exit 1
        # shellcheck disable=SC2034 # read by the source selection
        PKG_SOURCE="$source" PKG_EXCLUDE=(examples/) PKG_KEEP=(${keep27:+"$keep27"})
        rules27=("$@")
        if (( ${#rules27[@]} )); then
            get_copy_directories() { printf '%s\n' "${rules27[@]}"; }
        fi
        detect_runtime_deps
    )
}

check_outside27() {
    local label="$1" got="$2" errfile="$3"
    [[ " $got " != *" rsync "* ]] || fail "$label: a file outside the project contributed rsync (got: $got)"
    ! grep -F -q aurgen_outside_sentinel "$errfile" || fail "$label: a file outside the project produced a diagnostic" "$errfile"
}

got27="$(scan27 '' '' 2>"$tmp/scan27a.err")" || fail "release tracked scan failed" "$tmp/scan27a.err"
check_outside27 "release tracked scan" "$got27" "$tmp/scan27a.err"
[[ " $got27 " == *" curl "* && " $got27 " == *" wget "* ]] || fail "release tracked scan missed a shipped script (got: $got27)"
for unwanted in zip unzip patch; do
    [[ " $got27 " != *" $unwanted "* ]] || fail "release tracked scan read a CI, aur/ or excluded script: $unwanted (got: $got27)"
done

got27="$(scan27 '' '' 'share:usr/share/demo::' 'ext:usr/lib/demo::' 2>"$tmp/scan27b.err")" || fail "copy-rule scan failed" "$tmp/scan27b.err"
grep -F -q '[detect_runtime_deps] source: copy rules' "$tmp/scan27b.err" || fail "copy-rule scan did not use the copy rules" "$tmp/scan27b.err"
check_outside27 "copy-rule scan" "$got27" "$tmp/scan27b.err"
[[ " $got27 " == *" wget "* ]] || fail "an in-project linked copy root contributed nothing (got: $got27)"

# Outside a git work tree the copy roots are walked on disk; a root linking out stays unread.
cp -a "$repo27" "$tmp/repo-scan-inputs-nongit"
rm -rf "$tmp/repo-scan-inputs-nongit/.git"
got27="$(repo27="$tmp/repo-scan-inputs-nongit" scan27 '' '' 'share:usr/share/demo::' 'ext:usr/lib/demo::' 2>"$tmp/scan27e.err")" || fail "non-git copy-rule scan failed" "$tmp/scan27e.err"
check_outside27 "non-git copy-rule scan" "$got27" "$tmp/scan27e.err"
[[ " $got27 " == *" wget "* ]] || fail "a non-git linked copy root contributed nothing (got: $got27)"

got27="$(scan27 signed-tag '' 2>"$tmp/scan27c.err")" || fail "signed-tag tracked scan failed" "$tmp/scan27c.err"
check_outside27 "signed-tag tracked scan" "$got27" "$tmp/scan27c.err"
[[ " $got27 " == *" curl "* && " $got27 " == *" wget "* ]] || fail "signed-tag scan missed a script its checkout ships (got: $got27)"
for unwanted in zip unzip patch; do
    [[ " $got27 " != *" $unwanted "* ]] || fail "signed-tag scan read a CI, aur/ or excluded script: $unwanted (got: $got27)"
done

got27="$(scan27 archive aur/helper.sh 2>"$tmp/scan27d.err")" || fail "archive tracked scan failed" "$tmp/scan27d.err"
[[ " $got27 " == *" curl "* && " $got27 " == *" unzip "* ]] || fail "archive scan dropped a shipped or kept script (got: $got27)"
[[ " $got27 " != *" patch "* ]] || fail "archive scan read a package.exclude path (got: $got27)"

# The PKGBUILD.0 stamp follows the files the scan reads: in a checkout mode a shipped-only
# script counts, while regenerated aur/ output, CI, docs and excluded paths do not.
stamp27() (
    export PROJECT_ROOT="$repo27" AUR_DIR="$repo27/aur"
    # shellcheck source=../lib/project-metadata.sh
    source "$ROOT/lib/project-metadata.sh" || exit 1
    # shellcheck disable=SC2034 # read by the source selection
    PKG_SOURCE=signed-tag PKG_EXCLUDE=(examples/)
    pkgbuild0_input_stamp /dev/null /dev/null
)
stamp27_before="$(stamp27)" || fail "stamp failed"
printf 'echo regenerated\n' >> "$repo27/aur/helper.sh"
[[ "$(stamp27)" == "$stamp27_before" ]] || fail "a change under aur/ invalidated a signed-tag PKGBUILD.0 stamp"
printf 'echo changed\n' >> "$repo27/.github/ci.sh"
[[ "$(stamp27)" == "$stamp27_before" ]] || fail "a CI script invalidated a signed-tag PKGBUILD.0 stamp"
printf 'more\n' >> "$repo27/docs/notes.txt"
[[ "$(stamp27)" == "$stamp27_before" ]] || fail "a docs/ edit invalidated a signed-tag PKGBUILD.0 stamp"
printf 'echo changed\n' >> "$repo27/examples/demo.sh"
[[ "$(stamp27)" == "$stamp27_before" ]] || fail "a package.exclude path invalidated a signed-tag PKGBUILD.0 stamp"
printf 'echo changed\n' >> "$repo27/bin/plain.bin"
[[ "$(stamp27)" != "$stamp27_before" ]] || fail "a script the signed-tag checkout ships did not change the stamp"
