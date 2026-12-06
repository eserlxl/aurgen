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
        /^(build|check|package|prepare|pkgver)\(\)/ { in_fn = 1; next }
        in_fn { if (/^}[[:space:]]*$/) in_fn = 0; next }
        in_dep {
            line = strip_comment($0)
            closed = (unquoted($0) ~ /\)[[:space:]]*$/)
            if (closed) sub(/\)[[:space:]]*$/, "", line)
            scan_body(line)
            if (closed) in_dep = 0
            next
        }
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
_git_write_pkgbuild() {
    local src_pkgbuild="$1" dest="$2" pkgname_short="$3" repo_name="$4" default_branch="$5"
    local depends_has_git="$6"
    LC_ALL=C awk -v gh_user="$GH_USER" -v pkgname_short="$pkgname_short" -v repo_name="$repo_name" \
        -v branch="$default_branch" -v depends_has_git="$depends_has_git" -v sq="'" \
        "${_GIT_AWK_PKGBUILD_HELPERS}"'
        # A cd into the source root: its first component names the version or the
        # package, as write_source_cd writes it. cd "$srcdir/vendor" is not one.
        function is_root_cd(line,    comp) {
            if (line !~ /^[[:space:]]*cd "\$srcdir\//) return 0
            comp = line
            sub(/^[[:space:]]*cd "\$srcdir\//, "", comp)
            sub(/[\/"].*$/, "", comp)
            return (comp ~ /pkgver/ || comp == "$pkgname" || comp == "${pkgname}")
        }
        # Archive and release PKGBUILDs cd elsewhere, or not at all. The clone is $srcdir/<repo>.
        # Without a root-named cd, the leading cd "$srcdir/<dir>" of a hand-written template
        # (its first command) is the source cd; a later one is left alone.
        function flush_func(    i, has_cd, first_cd, insert_at, line) {
            has_cd = 0
            first_cd = 0
            for (i = 1; i <= nbuf; i++) {
                if (is_root_cd(buf[i])) {
                    has_cd = 1
                }
            }
            if (!has_cd) {
                for (i = 2; i <= nbuf; i++) {
                    if (buf[i] ~ /^[[:space:]]*(#.*)?$/ || buf[i] ~ /^[[:space:]]*\{[[:space:]]*$/) continue
                    if (buf[i] ~ /^[[:space:]]*cd "\$srcdir\//) {
                        has_cd = 1
                        first_cd = i
                    }
                    break
                }
            }
            insert_at = 0
            if (!has_cd) {
                for (i = 1; i <= nbuf; i++) {
                    if (buf[i] ~ /\{/) {
                        insert_at = i
                        break
                    }
                }
            }
            for (i = 1; i <= nbuf; i++) {
                line = buf[i]
                if (has_cd && (i == first_cd || is_root_cd(line))) {
                    sub(/cd "\$srcdir\/[^"\/]*/, "cd \"$srcdir/" repo_name, line)
                }
                print line
                if (i == insert_at) {
                    print "    cd \"$srcdir/" repo_name "\""
                }
            }
            nbuf = 0
            in_func = 0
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
        # Recognize function headers and bodies on both passes.
        function function_line(u) {
            if (u ~ /^[[:space:]]*function[[:space:]]+/ ||
                u ~ /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\([[:space:]]*\)/) {
                in_shell_fn = (u !~ /\{.*\}[[:space:]]*;?[[:space:]]*$/)
                return 1
            }
            if (!in_shell_fn) return 0
            if (u ~ /^[[:space:]]*}[[:space:]]*;?[[:space:]]*$/) in_shell_fn = 0
            return 1
        }
        BEGIN { sums = "b2sums=(\"SKIP\")" }
        FNR == 1 { in_shell_fn = 0 }
        # Index top-level arrays first. A checksum can precede its matching source.
        NR == FNR {
            u = unquoted($0)
            if (function_line(u)) next
            if (u ~ /^[[:space:]]*(provides|conflicts|makedepends|source_[a-zA-Z0-9_]+\+?)[[:space:]]*=[[:space:]]*\(/) {
                match(u, /[a-zA-Z0-9_]+/)
                top_arrays[substr(u, RSTART, RLENGTH)] = 1
            }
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
            print "source=(\"git+https://github.com/" gh_user "/" repo_name ".git" branch_spec "\")";
            print sums;
            in_source=1;
            if (unquoted($0) ~ /\)[[:space:]]*$/) {
                in_source = 0
            }
            next
        }
        /^(prepare|build|check|package)\(\)/ {
            if (in_func) {
                flush_func()
            }
            in_func = 1
            nbuf = 0
            delete buf
            u = unquoted($0)
            # Buffer commands after the opening brace just like other body lines.
            if (match(u, /^[a-z]+\(\)[[:space:]]*\{[[:space:]]*/) && RLENGTH < length(u)) {
                buf[++nbuf] = substr($0, 1, index($0, "{"))
                buf[++nbuf] = "    " substr($0, RLENGTH + 1)
                if (u ~ /[;&][[:space:]]*}[[:space:]]*;?[[:space:]]*$/) {
                    flush_func()
                }
                next
            }
        }
        in_func {
            buf[++nbuf] = $0
            if ($0 ~ /^}[[:space:]]*$/) {
                flush_func()
            }
            next
        }
        function_line(unquoted($0)) { print; next }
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

mode_git() {
    log "[git] Prepare PKGBUILD for VCS (git) package. No tarball is created."
    # origin/HEAD is the clone default; a local checkout may be on another branch.
    local default_branch pkgname_short repo_name
    local depends_has_git=0
    local out="${OUT_DIR:-$AUR_DIR}"
    pkgname_short="${PKGNAME%-git}"
    # Clone directory follows the remote repo, which may differ from pkgname.
    repo_name="${REPO_NAME:-$pkgname_short}"
    if default_branch=$(git -C "$PROJECT_ROOT" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null); then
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
    _git_insert_pkgver "$out/PKGBUILD.git" "$repo_name" || { exec {lock_fd}>&-; exit 1; }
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
}
