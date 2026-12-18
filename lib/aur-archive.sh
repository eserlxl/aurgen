#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Archive creation and source selection: the staged artifact writer, the maintainer
# file names a release must not overwrite, the tracked-file selector shared by aur and
# local mode, and the release tarball builder. A leaf
# library sourced by lib/modes/aur.sh and lib/modes/local.sh; it reads the caller's
# dynamic scope (PROJECT_ROOT, ARCHIVE_MTIME, AURGEN_ERROR_LOG) and never publishes anything.

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

# The writer takes its output path first. Recovery owns only newly installed paths.
aurgen_write_artifact() {
    local destination="$1" writer="$2" existed=0
    shift 2
    [[ -e "$destination" || -L "$destination" ]] && existed=1
    (
        local staged
        staged=$(mktemp -- "$(dirname -- "$destination")/.aurgen-artifact.XXXXXX") || exit 1
        trap 'rm -f -- "$staged"' EXIT
        "$writer" "$staged" "$@" || exit $?
        mv -fT -- "$staged" "$destination" || exit $?
        trap - EXIT
    ) || return $?
    if (( ! existed )); then
        # shellcheck disable=SC2034 # Read by _aurgen_on_mode_exit in bin/aurgen
        declare -ga _AURGEN_RUN_ARTIFACTS
        _AURGEN_RUN_ARTIFACTS+=("$destination")
    fi
}

# Print aur_integration.extra_files, one name per line, without changing the caller's AUR_* settings.
_aurgen_configured_extra_files() (
    if ! declare -F load_aur_integration_config >/dev/null 2>&1; then
        # A LIB_INSTALL_DIR without the leaf (a test stub directory) falls back to this library's own.
        local lib_dir="${LIB_INSTALL_DIR:-}"
        if [[ -z "$lib_dir" || ! -f "$lib_dir/aur-integration.sh" ]]; then
            lib_dir="$(dirname -- "${BASH_SOURCE[0]}")"
        fi
        # shellcheck source=aur-integration.sh
        # shellcheck disable=SC1091
        . "$lib_dir/aur-integration.sh" || exit 1
    fi
    # Silence the defaults notice; on failure run it again so its error reaches stderr.
    if ! load_aur_integration_config >/dev/null 2>&1; then
        load_aur_integration_config >&2
        exit 1
    fi
    if (( ${#AUR_EXTRA_FILES[@]} )); then
        printf '%s\n' "${AUR_EXTRA_FILES[@]}"
    fi
)

# Fill the named associative array with the maintainer files kept in aur/, each name
# mapped to the key that lists it: package.local_sources or aur_integration.extra_files.
# With 'loaded', the extra files come from the AUR_EXTRA_FILES that mode_aur already
# loaded instead of a fresh read of aur_integration.
# Usage: _aurgen_maintainer_files <assoc name> [loaded]
# shellcheck disable=SC2004 # _maintainer names an associative array; $name is a key, not arithmetic
_aurgen_maintainer_files() {
    local name extra_list=""
    local -n _maintainer="$1"
    _maintainer=()
    if [[ "${2:-}" == loaded ]]; then
        for name in "${AUR_EXTRA_FILES[@]+"${AUR_EXTRA_FILES[@]}"}"; do
            extra_list+="$name"$'\n'
        done
    else
        extra_list=$(_aurgen_configured_extra_files) || return 1
    fi
    for name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        _maintainer[$name]=package.local_sources
    done
    while IFS= read -r name; do
        [[ -z "$name" || -n "${_maintainer[$name]:-}" ]] || _maintainer[$name]=aur_integration.extra_files
    done <<<"$extra_list"
}

# Refuse a release whose tarball name, or a detached signature name aurgen writes for
# it (.sig or .asc), is configured as a maintainer file: cleanup and failure recovery
# keep that file, so writing the release artifact would overwrite it for good.
# Usage: aurgen_check_release_collisions <mode> <tarball name> [loaded]
aurgen_check_release_collisions() {
    local mode="$1" tarball="$2" name
    local -A maintainer=()
    _aurgen_maintainer_files maintainer "${3:-}" || {
        err "[$mode] Could not read aur_integration.extra_files; refusing to write release files."
        return 1
    }
    for name in "$tarball" "$tarball.sig" "$tarball.asc"; do
        if [[ -n "${maintainer[$name]:-}" ]]; then
            err "[$mode] $name is listed in ${maintainer[$name]}, but aurgen writes a release file of that name; rename the file in aur/ and its ${maintainer[$name]} entry."
            return 1
        fi
    done
}

# Flat archive of one git ref. A release build() does not cd into a prefix directory,
# and the published asset must be that ref, not the working tree.
aur_create_tarball() {
    aurgen_write_artifact "$2" _aur_write_tarball "$1"
}

# Define filter_pkgbuild_sources when this file is sourced without the metadata helpers.
_aur_load_source_filter() {
    local _meta_dir
    declare -F filter_pkgbuild_sources >/dev/null 2>&1 && return 0
    _meta_dir="${LIB_INSTALL_DIR:-}"
    if [[ -z "$_meta_dir" || ! -f "$_meta_dir/project-metadata.sh" ]]; then
        _meta_dir="$(dirname -- "${BASH_SOURCE[0]}")"
    fi
    # shellcheck source=project-metadata.sh
    # shellcheck disable=SC1091
    . "$_meta_dir/project-metadata.sh"
}

# ls-files --stage and ls-tree -r both put the mode first and a tab before the raw path.
aurgen_select_archive_files() (
    set -o pipefail
    local mode="$1" selected="$2" scratch submodules
    shift 2
    _aur_load_source_filter || exit 1
    scratch=$(mktemp -d) || exit 1
    trap 'rm -rf -- "$scratch"' EXIT
    submodules="$scratch/submodules"
    if ! git -C "$PROJECT_ROOT" "$@" |
        LC_ALL=C awk -v RS='\0' -v mode="$mode" '
            /\n/ {
                print "[" mode "] A tracked file name contains a newline; refusing to build the archive." > "/dev/stderr"
                exit 1
            }
            {
                path = substr($0, index($0, "\t") + 1)
                if ($1 == "160000") print path > "/dev/fd/3"
                print path
            }' 3>| "$submodules" > "$scratch/paths" ||
        ! filter_pkgbuild_sources "$submodules" < "$scratch/paths" >| "$selected"; then
        err "[$mode] Failed to list project files"
        exit 1
    fi

    [[ -s "$submodules" ]] || exit 0
    LC_ALL=C awk -v mode="$mode" '
        NR == FNR { links[$0] = 1; next }
        $0 in links {
            printf "[%s] Cannot archive selected submodule \"%s\".\n", mode, $0 > "/dev/stderr"
            exit 1
        }' "$submodules" "$selected"
)

# Check whether passing all selected paths to git archive fits within execve argv limits.
_aur_paths_fit_argv() {
    local LC_ALL=C
    local selected="$1" mtime="$2" object_id="$3"
    local stack_kb arg_max path_bytes max_path env_bytes fixed
    stack_kb=$(ulimit -s 2>/dev/null || true)
    arg_max=131072
    if [[ "$stack_kb" =~ ^[0-9]+$ ]]; then
        arg_max=$(( stack_kb * 256 ))
        (( arg_max < 131072 )) && arg_max=131072
        (( arg_max > 2097152 )) && arg_max=2097152
    elif [[ "$stack_kb" == unlimited ]]; then
        arg_max=2097152
    fi
    IFS=' ' read -r path_bytes max_path env_bytes < <(
        LC_ALL=C awk '
            BEGIN { for (k in ENVIRON) env += length(k) + length(ENVIRON[k]) + 10 }
            { len = length($0); bytes += len + 9; if (len > max) max = len }
            END { printf "%d %d %d\n", bytes + 0, max + 0, env + 0 }
        ' "$selected"
    ) || return 1
    fixed=$(( 16384 + ${#PROJECT_ROOT} + ${#mtime} + ${#object_id} ))
    (( max_path < 131000 && path_bytes + env_bytes + fixed < arg_max ))
}

# Build a private gitdir whose info/attributes marks unselected paths and unreachable
# directories export-ignore so Git excludes them before expanding attributes.
_aur_build_archive_exclusions() {
    local object_id="$1" selected="$2" scratch="$3" priv="$4"
    local -n _excl_status="$5" _excl_obj_dir="$6"
    local rev_out repo_git_dir="" repo_common_dir="" repo_obj_dir="" repo_attr_path=""
    rev_out=$(git -C "$PROJECT_ROOT" rev-parse --path-format=absolute \
        --git-dir --git-common-dir --git-path objects --git-path info/attributes) || return 1
    {
        IFS= read -r repo_git_dir
        IFS= read -r repo_common_dir
        IFS= read -r repo_obj_dir
        IFS= read -r repo_attr_path
    } <<< "$rev_out"
    [[ -n "$repo_git_dir" && -n "$repo_common_dir" && -n "$repo_obj_dir" && -n "$repo_attr_path" ]] || return 1
    # shellcheck disable=SC2034 # Written through nameref _excl_obj_dir
    _excl_obj_dir="$repo_obj_dir"

    local ignored_dirs="$scratch/ignored-dirs"
    : >| "$ignored_dirs"
    # Match git archive's directory check by querying candidate ancestors with a trailing slash.
    perl -C0 -e '
        use strict;
        use warnings;
        open my $fh, "<:raw", $ARGV[0] or die $!;
        binmode STDOUT, ":raw";
        my %seen;
        while (my $line = <$fh>) {
            chomp $line;
            while ($line =~ s{/[^/]+$}{}) {
                last if $seen{$line}++;
                print "$line/\0";
            }
        }
        close $fh or die $!;
    ' "$selected" |
        git -C "$PROJECT_ROOT" check-attr --source="$object_id" --stdin -z export-ignore |
        perl -C0 -e '
            use strict;
            use warnings;
            binmode STDIN, ":raw";
            binmode STDOUT, ":raw";
            local $/ = "\0";
            while (defined(my $path = <STDIN>)) {
                my $attr = <STDIN>;
                my $val  = <STDIN>;
                die "truncated check-attr output\n" unless defined $attr && defined $val;
                chomp($path, $attr, $val);
                if ($val eq "set") {
                    $path =~ s{/$}{};
                    print "$path\n";
                }
            }
        ' >| "$ignored_dirs" || return 1

    # shellcheck disable=SC2034 # Written through nameref _excl_status
    _excl_status=$(
        git -C "$PROJECT_ROOT" ls-tree -r -t -z "$object_id" |
            perl -C0 -e '
                use strict;
                use warnings;
                binmode STDIN, ":raw";
                binmode STDOUT, ":raw";
                my ($selected_file, $ignored_file, $git_dir, $common_dir, $obj_dir, $attr_path, $priv) = @ARGV;

                my %selected;
                open my $sfh, "<:raw", $selected_file or die $!;
                while (my $line = <$sfh>) {
                    chomp $line;
                    $selected{$line} = 1;
                }
                close $sfh or die $!;

                my %ignored_dir;
                open my $ifh, "<:raw", $ignored_file or die $!;
                while (my $line = <$ifh>) {
                    chomp $line;
                    $ignored_dir{$line} = 1;
                }
                close $ifh or die $!;

                my %reachable = ("" => 1);
                for my $path (keys %selected) {
                    my @parts = split m{/}, $path, -1;
                    pop @parts;
                    my @anc;
                    my $cur = "";
                    my $pruned = 0;
                    for my $part (@parts) {
                        $cur = $cur eq "" ? $part : "$cur/$part";
                        if ($ignored_dir{$cur}) {
                            $pruned = 1;
                            last;
                        }
                        push @anc, $cur;
                    }
                    if (!$pruned) {
                        $reachable{$_} = 1 for @anc;
                    }
                }

                my ($attr_fh, $attr_bytes) = (undef, 0);
                my ($has_rules, $overflow) = (0, 0);
                my $max_line = 2047;
                my $max_file = 100 * 1024 * 1024;

                my $init_priv = sub {
                    return if defined $attr_fh;
                    mkdir $priv, 0700 or die "mkdir $priv: $!";
                    mkdir "$priv/info", 0700 or die "mkdir $priv/info: $!";
                    opendir my $cdh, $common_dir or die "opendir $common_dir: $!";
                    my %skip = map { $_ => 1 } (".", "..", "info", "HEAD", "index", "worktrees", "commondir", "config.worktree", "objects");
                    while (defined(my $name = readdir $cdh)) {
                        next if $skip{$name};
                        symlink "$common_dir/$name", "$priv/$name" or die "symlink $name: $!";
                    }
                    closedir $cdh or die $!;
                    symlink $obj_dir, "$priv/objects" or die "symlink objects: $!";
                    if (-e "$git_dir/config.worktree") {
                        symlink "$git_dir/config.worktree", "$priv/config.worktree" or die "symlink config.worktree: $!";
                    }
                    open my $hsrc, "<:raw", "$git_dir/HEAD" or die "open HEAD: $!";
                    open my $hdst, ">:raw", "$priv/HEAD" or die "write HEAD: $!";
                    while (read $hsrc, my $buf, 8192) {
                        print $hdst $buf or die $!;
                    }
                    close $hsrc or die $!;
                    close $hdst or die $!;
                    if (-d "$common_dir/info") {
                        opendir my $idh, "$common_dir/info" or die "opendir $common_dir/info: $!";
                        while (defined(my $name = readdir $idh)) {
                            next if $name eq "." || $name eq ".." || $name eq "attributes";
                            symlink "$common_dir/info/$name", "$priv/info/$name" or die "symlink info/$name: $!";
                        }
                        closedir $idh or die $!;
                    }
                    open $attr_fh, ">:raw", "$priv/info/attributes" or die "write info/attributes: $!";
                    if (-f $attr_path) {
                        open my $asrc, "<:raw", $attr_path or die "open $attr_path: $!";
                        my $last = "";
                        while (read $asrc, my $buf, 65536) {
                            print $attr_fh $buf or die $!;
                            $attr_bytes += length($buf);
                            $last = substr($buf, -1);
                        }
                        close $asrc or die $!;
                        if ($attr_bytes > 0 && $last ne "\n") {
                            print $attr_fh "\n" or die $!;
                            $attr_bytes += 1;
                        }
                    }
                };

                my $emit_rule = sub {
                    my ($path) = @_;
                    my $w = "/" . $path;
                    $w =~ s/([\\*?\[])/\\$1/g;
                    $w =~ s/\\/\\\\/g;
                    $w =~ s/"/\\"/g;
                    $w =~ s/([\x00-\x1f\x7f])/sprintf("\\%03o", ord($1))/ge;
                    my $rule = "\"$w\" export-ignore\n";
                    $init_priv->();
                    if (length($rule) > $max_line || $attr_bytes + length($rule) > $max_file) {
                        $overflow = 1;
                        return;
                    }
                    print $attr_fh $rule or die $!;
                    $attr_bytes += length($rule);
                    $has_rules = 1;
                };

                local $/ = "\0";
                while (my $rec = <STDIN>) {
                    chomp $rec;
                    my ($meta, $path) = split /\t/, $rec, 2;
                    die "malformed ls-tree record\n" unless defined $path;
                    my (undef, $type) = split / /, $meta, 3;
                    my $parent = $path =~ m{^(.*)/[^/]+$}s ? $1 : "";
                    if ($type eq "tree") {
                        if (!$reachable{$path} && $reachable{$parent} && !$ignored_dir{$path}) {
                            $emit_rule->($path);
                        }
                    } else {
                        if (!$selected{$path} && $reachable{$parent}) {
                            $emit_rule->($path);
                        }
                    }
                }

                if (defined $attr_fh) {
                    close $attr_fh or die $!;
                }
                if ($overflow) {
                    print "overflow\n";
                } elsif ($has_rules) {
                    print "rules\n";
                } else {
                    print "none\n";
                }
            ' "$selected" "$ignored_dirs" "$repo_git_dir" "$repo_common_dir" "$repo_obj_dir" "$repo_attr_path" "$priv"
    ) || return 1
}

_aur_write_tarball() {
    local out="$1" ref="$2"
    (
        set -euo pipefail
        unset CI TAR_OPTIONS PERL_UNICODE GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS GIT_LITERAL_PATHSPECS
        trap '' ERR
        local scratch typeflag object_id="" excl_status="" obj_dir="" priv=""
        local -a paths=()
        scratch=$(mktemp -d) || exit 1
        trap 'rm -rf -- "$scratch"' EXIT
        # Pin a symbolic ref once so path selection and archiving read the same revision.
        if ! object_id=$(git -C "$PROJECT_ROOT" rev-parse -q --verify --end-of-options "${ref}^{commit}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$object_id" ]]; then
            if ! object_id=$(git -C "$PROJECT_ROOT" rev-parse -q --verify --end-of-options "${ref}^{tree}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$object_id" ]]; then
                err "[aur] Failed to resolve git revision \"$ref\""
                exit 1
            fi
        fi
        aurgen_select_archive_files aur "$scratch/selected" ls-tree -r -z "$object_id" || exit 1
        # shellcheck disable=SC2154 # mode_aur sets this from SOURCE_DATE_EPOCH or the ref commit time
        local mtime="$ARCHIVE_MTIME"
        if [[ ! -s "$scratch/selected" ]]; then
            tar "$mtime" -cf - --files-from=/dev/null | gzip -n >| "$out"
            exit $?
        fi
        if _aur_paths_fit_argv "$scratch/selected" "$mtime" "$object_id"; then
            mapfile -t paths < "$scratch/selected"
            git --literal-pathspecs -C "$PROJECT_ROOT" archive --format=tar "$mtime" "$object_id" -- "${paths[@]}" | gzip -n >| "$out"
            exit $?
        fi
        priv="$scratch/gitdir"
        _aur_build_archive_exclusions "$object_id" "$scratch/selected" "$scratch" "$priv" excl_status obj_dir || exit 1
        if [[ "$excl_status" == none ]]; then
            git -C "$PROJECT_ROOT" archive --format=tar "$mtime" "$object_id" | gzip -n >| "$out"
            exit $?
        fi
        if [[ "$excl_status" == rules ]]; then
            (
                unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE
                GIT_OBJECT_DIRECTORY="$obj_dir" \
                    git -C "$PROJECT_ROOT" --bare --git-dir="$priv" archive --format=tar "$mtime" "$object_id"
            ) | gzip -n >| "$out"
            exit $?
        fi
        (
            unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE
            GIT_OBJECT_DIRECTORY="$obj_dir" \
                git -C "$PROJECT_ROOT" --bare --git-dir="$priv" archive --format=tar "$mtime" "$object_id"
        ) > "$scratch/archive" || exit 1
        # Fallback for exclusion rules exceeding Git's attributes line or file size limit.
        tar --quoting-style=literal -tf "$scratch/archive" |
            LC_ALL=C awk 'FILENAME == "-" { drop[$0] = 1; next }
            {
                path = $0
                delete drop[path]
                delete drop[path "/"]
                while (sub(/\/[^/]+$/, "", path) && (path "/" in drop)) delete drop[path "/"]
            }
            END { for (path in drop) printf "%s%c", path, 0 }' - "$scratch/selected" > "$scratch/remove" || exit 1
        if [[ ! -s "$scratch/remove" ]]; then
            gzip -n < "$scratch/archive" >| "$out"
            exit $?
        fi
        # GNU tar drops the global pax header (type 'g' at byte 156). Pass Git's
        # header and its single payload block through, then restore its 10 KiB padding.
        typeflag=$(head -c 157 "$scratch/archive" | tail -c 1) || exit 1
        {
            if [[ "$typeflag" == g ]]; then
                head -c 1024 || exit 1
            fi
            tar --delete -b1 -f - --no-recursion --no-wildcards --null -T "$scratch/remove"
        } < "$scratch/archive" | perl -C0 -pe '
            BEGIN { binmode STDIN, ":raw"; binmode STDOUT, ":raw"; $/ = \10240 }
            $size += length($_);
            END { print "\0" x (-$size % 10240) }
        ' | gzip -n >| "$out"
    )
}
