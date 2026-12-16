#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen aur mode-specific logic

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

init_error_trap

# Static PKGBUILD and check() verification lives in a leaf library.
_aur_recipe_verify_dir="${LIB_INSTALL_DIR:-}"
if [[ -z "$_aur_recipe_verify_dir" || ! -f "$_aur_recipe_verify_dir/aur-recipe-verify.sh" ]]; then
    _aur_recipe_verify_dir="$(dirname -- "$(dirname -- "${BASH_SOURCE[0]}")")"
fi
# shellcheck source=../aur-recipe-verify.sh
# shellcheck disable=SC1091
. "$_aur_recipe_verify_dir/aur-recipe-verify.sh" || return 1
unset _aur_recipe_verify_dir

# Same pkgver keeps the published pkgrel and adds one. A new pkgver starts at 1.
aur_next_pkgrel() {
    local old_pkgver="$1"
    local old_pkgrel="$2"
    local new_pkgver="$3"
    # pkgrel may be N or N.M (makepkg minor release). Only the matched integer reaches
    # arithmetic, so no PKGBUILD text is ever evaluated.
    if [[ -n "$old_pkgver" && "$old_pkgver" == "$new_pkgver" && "$old_pkgrel" =~ ^([0-9]+)(\.[0-9]+)?$ ]]; then
        printf '%s\n' "$((10#${BASH_REMATCH[1]} + 1))"
    else
        printf '%s\n' 1
    fi
}

# Hash by content so rotating PKGBUILD to PKGBUILD.prev preserves its digest.
_aur_install_hashes() {
    sha256sum < "$1" && sha256sum < "$2"
}

# 0 when the published PKGBUILD exists and the candidate, with its first pkgrel=
# line set to pkgrel=<old_pkgrel>, is byte-identical to it (dropping
# checksum-array and validpgpkeys lines on a dry run), and any install=
# file matches the saved local hashes or the copy in the AUR clone. Otherwise 1.
aur_pkgbuild_unchanged() {
    local candidate="$1"
    local published="$2"
    local old_pkgrel="$3"
    local install_baseline="${4:-}"
    local install_file="" install_src="" published_install=""
    [[ -f "$candidate" && -f "$published" ]] || return 1
    # shellcheck disable=SC2154 # dry_run is set by the caller; default to 0 if unset
    : "${dry_run:=0}"
    if (( dry_run == 1 )); then
        cmp -s \
            <(LC_ALL=C awk -v sq="'" "$_AWK_PKGBUILD_UNQUOTED"'
                BEGIN { in_skip = 0 }
                in_skip { if (unquoted($0) ~ /\)[[:space:]]*$/) in_skip = 0; next }
                /^[[:space:]]*(validpgpkeys|[a-zA-Z0-9_]+sums(_[a-zA-Z0-9_]+)?)[[:space:]]*=/ {
                    u = unquoted($0)
                    if (u ~ /=[[:space:]]*\(/ && u !~ /\)[[:space:]]*$/) in_skip = 1
                    next
                }
                { print }
            ' "$published") \
            <(LC_ALL=C awk -v new_pkgrel="$old_pkgrel" -v sq="'" "$_AWK_PKGBUILD_UNQUOTED"'
                BEGIN { done = 0; in_skip = 0 }
                in_skip { if (unquoted($0) ~ /\)[[:space:]]*$/) in_skip = 0; next }
                /^[[:space:]]*(validpgpkeys|[a-zA-Z0-9_]+sums(_[a-zA-Z0-9_]+)?)[[:space:]]*=/ {
                    u = unquoted($0)
                    if (u ~ /=[[:space:]]*\(/ && u !~ /\)[[:space:]]*$/) in_skip = 1
                    next
                }
                /^[[:space:]]*pkgrel[[:space:]]*=/ && !done {
                    print "pkgrel=" new_pkgrel
                    done = 1
                    next
                }
                { print }
            ' "$candidate") || return 1
    else
        cmp -s "$published" <(LC_ALL=C awk -v new_pkgrel="$old_pkgrel" 'BEGIN{done=0} /^[[:space:]]*pkgrel[[:space:]]*=/ && !done {print "pkgrel=" new_pkgrel; done=1; next} {print}' "$candidate") || return 1
    fi
    install_file=$(pkgbuild_install_file "$candidate") || return 1
    [[ -n "$install_file" ]] || return 0
    # Same lookup as deploy_to_aur: beside the candidate PKGBUILD, else $AUR_DIR.
    install_src="$(dirname "$candidate")/$install_file"
    if [[ ! -f "$install_src" ]]; then
        # shellcheck disable=SC2154 # AUR_DIR is set by the caller
        install_src="$AUR_DIR/$install_file"
    fi
    [[ -f "$install_src" ]] || return 1
    if [[ -n "$install_baseline" ]]; then
        local hashes
        [[ -f "$install_baseline" ]] || return 1
        hashes=$(_aur_install_hashes "$published" "$install_src") || return 1
        [[ "$hashes" == "$(<"$install_baseline")" ]]
    else
        published_install="$(dirname "$published")/$install_file"
        [[ -f "$published_install" && ! "$published_install" -ef "$install_src" ]] || return 1
        cmp -s "$published_install" "$install_src"
    fi
}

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

# Record the finished recipe and hook together under the output lock.
aur_save_install_baseline() {
    local dir="$1" install_file hashes baseline="$1/.aurgen-install.sha256"
    install_file=$(pkgbuild_install_file "$dir/PKGBUILD") || return 1
    if [[ -z "$install_file" || ! -f "$dir/$install_file" ]]; then
        rm -f -- "$baseline"
        return
    fi
    hashes=$(_aur_install_hashes "$dir/PKGBUILD" "$dir/$install_file") || return 1
    aurgen_write_artifact "$baseline" tee <<< "$hashes" >/dev/null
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
        _meta_dir="$(dirname -- "$(dirname -- "${BASH_SOURCE[0]}")")"
    fi
    # shellcheck source=../project-metadata.sh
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

# Check login before any create or upload so that failure names gh auth login.
aur_require_gh_auth() {
    if ! gh auth status --hostname github.com &>/dev/null; then
        err "[aur] gh is not logged in to github.com; run: gh auth login --hostname github.com"
        exit 1
    fi
}

_aur_create_release() {
    local repo="$1" archive="$2" signature="$3"
    local -a target_opt=()
    local target_commit="${RELEASE_COMMIT:-}"
    if [[ -z "$target_commit" && -n "${PROJECT_ROOT:-}" ]]; then
        target_commit="$(git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/${RELEASE_TAG}^{commit}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}")" || target_commit=""
    fi
    if [[ -n "$target_commit" ]]; then
        target_opt=(--target "$target_commit")
    fi
    # An explicit notes file wins, then the CHANGELOG.md section for this version.
    local -a notes_opt=(--generate-notes)
    local changelog_notes="" changelog_file=""
    if [[ -n "${AURGEN_RELEASE_NOTES_FILE:-}" ]]; then
        notes_opt=(--notes-file "$AURGEN_RELEASE_NOTES_FILE")
    else
        changelog_notes="$(_aur_changelog_notes "${PKGVER:-${RELEASE_TAG#v}}")"
        if [[ -n "${changelog_notes//[[:space:]]/}" ]] && changelog_file="$(mktemp)"; then
            printf '%s\n' "$changelog_notes" >| "$changelog_file"
            notes_opt=(--notes-file "$changelog_file")
            log "[aur] Using the CHANGELOG.md section for ${PKGVER:-${RELEASE_TAG#v}} as release notes."
        fi
    fi
    local create_rc=0
    # With file arguments gh creates a draft, checks every upload, then publishes.
    gh release create "$RELEASE_TAG" "$archive" "$signature" --repo "$repo" "${target_opt[@]}" --title "$RELEASE_TAG" "${notes_opt[@]}" || create_rc=$?
    [[ -z "$changelog_file" ]] || rm -f -- "$changelog_file"
    (( create_rc == 0 )) || { err "[aur] Failed to create GitHub release $RELEASE_TAG with ${archive##*/} and ${signature##*/}."; exit 1; }
}

_aur_release_inventory() {
    GH_HOST=github.com timeout 15 gh release view "$RELEASE_TAG" --repo "$1" --json isDraft,databaseId,assets -q '
        if .isDraft == true then "draft" elif .isDraft == false then
            (["public", .databaseId] | @tsv),
            (.assets[] | [.name, .state, (.apiUrl // "" | split("/") | last)] | @tsv)
        else error("Missing release visibility") end' 2>>"$AURGEN_ERROR_LOG"
}

# Empty means absent. An incomplete or ambiguous match fails the lookup.
_aur_completed_asset_id() {
    awk -F '\t' -v name="$1" '$1 == name {
        if (seen++ || $2 != "uploaded" || $3 !~ /^[1-9][0-9]*$/) exit 1
        print $3
    }' <<< "$2"
}

_aur_current_asset_id() {
    local info
    info=$(_aur_release_inventory "$repo") && [[ -n "$release_id" && "${info%%$'\n'*}" == public$'\t'"$release_id" ]] || return 1
    _aur_completed_asset_id "$1" "$info"
}

# The upload response is the receipt for this request. A later name or content
# match cannot identify its publisher. Save the response before a signal can
# interrupt the shell between gh returning and the next command.
_aur_post_release_asset() {
    local file="$1" receipt="$2" name id content_type=application/pgp-signature
    if [[ -z "$upload_url" ]]; then
        # Without IDs, gh can only add an unoccupied name.
        GH_HOST=github.com gh release upload "$RELEASE_TAG" "$file" --repo "$repo"
        return
    fi
    [[ "$file" != *.tar.gz ]] || content_type=application/gzip
    gh api "$upload_url" --input "$file" -f "name=${file##*/}" -H "Content-Type: $content_type" \
        -q 'if .state == "uploaded" then [.name, .id] | @tsv else error("Incomplete release asset upload") end' >| "$receipt" \
        && IFS=$'\t' read -r name id < "$receipt" && [[ "$name" == "${file##*/}" && "$id" =~ ^[1-9][0-9]*$ ]]
}

_aur_download_release_asset() {
    gh api "$asset_api/$1" -H 'Accept: application/octet-stream'
}

# The IDs, endpoints and backups belong to the upload subshell.
_aur_restore_release_asset() {
    local asset="$1" backup="$backup_dir/$1" id receipt
    id=$(_aur_current_asset_id "$asset") || return 1
    if [[ -n "$id" ]]; then
        if [[ "$id" == "${originals[$asset]:-}" ]]; then return 0; fi
        IFS= read -r receipt < "$backup.receipt" && [[ "$receipt" == "$asset"$'\t'"$id" ]] || return 1
        if ! gh api --method DELETE "$asset_api/$id" --silent; then
            id=$(_aur_current_asset_id "$asset") && [[ -z "$id" ]] || return 1
        fi
    fi
    [[ -f "$backup" ]] || return 0
    _aur_post_release_asset "$backup" "$backup.restored" && return 0
    # A restore can succeed on GitHub even if the client loses its response.
    id=$(_aur_current_asset_id "$asset") && [[ -n "$id" ]] && _aur_download_release_asset "$id" | cmp -s -- "$backup" -
}

_aur_restore_release_assets() {
    local asset keep_backup=0
    trap '' HUP INT TERM
    for asset in "${release_files[@]}"; do
        [[ -f "$backup_dir/$asset.receipt" ]] || continue
        _aur_restore_release_asset "$asset" && continue
        keep_backup=1
        if [[ -f "$backup_dir/$asset" ]]; then
            err "[aur] Manual recovery required for \"$asset\" on $repo release $RELEASE_TAG. Original saved at \"$backup_dir/$asset\"."
        else
            err "[aur] Manual recovery required for \"$asset\" on $repo release $RELEASE_TAG. It was previously absent. Recovery files are in \"$backup_dir\"."
        fi
    done
    if (( ! keep_backup )); then rm -r -- "$backup_dir"; fi
}

_aur_upload_release_files() (
    set -o pipefail
    local repo="$1" asset_dir="$2" asset_states="$3" release_id="$4"
    shift 4
    local backup_dir asset id current_id
    local asset_api="https://api.github.com/repos/$repo/releases/assets" upload_url=""
    local -A originals=()
    local -a release_files=("$@")
    if [[ -n "$release_id" ]]; then
        upload_url="https://uploads.github.com/repos/$repo/releases/$release_id/assets"
    fi
    backup_dir=$(mktemp -d) || { err "[aur] Failed to create release backup directory."; exit 1; }
    trap _aur_restore_release_assets EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    for asset in "${release_files[@]}"; do
        [[ -n "$upload_url" ]] || break
        if ! id=$(_aur_completed_asset_id "$asset" "$asset_states"); then
            err "[aur] Could not confirm a completed upload for \"$asset\". Keeping existing assets."
            exit 1
        fi
        [[ -n "$id" ]] || continue
        originals[$asset]=$id
        if ! _aur_download_release_asset "$id" > "$backup_dir/$asset"; then
            err "[aur] Failed to back up \"$asset\" from $repo release $RELEASE_TAG."
            exit 1
        fi
    done
    for asset in "${release_files[@]}"; do
        id="${originals[$asset]:-}"
        if [[ -n "$id" ]]; then
            if ! current_id=$(_aur_current_asset_id "$asset") || [[ "$current_id" != "$id" ]]; then
                err "[aur] Could not confirm the original ID of \"$asset\" on public release $RELEASE_TAG before replacement."
                exit 1
            fi
        fi
        # An empty receipt records the attempt before the first remote change.
        : > "$backup_dir/$asset.receipt" || exit 1
        if [[ -n "$id" ]]; then
            gh api --method DELETE "$asset_api/$id" --silent || exit 1
        fi
        if ! _aur_post_release_asset "$asset_dir/$asset" "$backup_dir/$asset.receipt"; then
            err "[aur] Failed to upload \"$asset\" to GitHub release \"$RELEASE_TAG\""
            exit 1
        fi
    done
    trap - EXIT
    rm -r -- "$backup_dir"
)

# The optional recipe step runs after selecting the files and before the first upload.
# shellcheck disable=SC2154 # mode_aur supplies the release, artifact paths and upload state
aur_upload_assets() {
    local repo="${GH_USER}/$1" asset_dir="${OUT_DIR:-$AUR_DIR}"
    local prepare_recipe="${2:-:}" upload_cwd="$PWD"
    set_signature_ext
    local sig_file="$TARBALL$SIGNATURE_EXT" release_info="" release_id="" existing_names sig_status=1 upload_choice=n
    local -a files=("$TARBALL" "$sig_file")
    release_state=existing
    if release_info=$(_aur_release_inventory "$repo"); then
        if [[ "${release_info%%$'\n'*}" == draft ]]; then
            err "[aur] Release $RELEASE_TAG is a draft. Complete and publish it, or remove the draft before retrying."
            exit 1
        fi
        if [[ "${release_info%%$'\n'*}" =~ ^public$'\t'([1-9][0-9]*)$ ]]; then
            release_id="${BASH_REMATCH[1]}"
        elif [[ "$release_info" == *$'\t'* ]]; then
            err "[aur] Could not confirm the identity of release $RELEASE_TAG."
            exit 1
        fi
        existing_names=$(cut -f1 <<< "$release_info")
        asset_exists=0
        if grep -Fxq -- "$TARBALL" <<< "$existing_names"; then asset_exists=1; fi
        if grep -Fxq -- "$sig_file" <<< "$existing_names"; then sig_status=0; fi
    elif (( asset_exists )); then
        # A name or a CDN hit can support reuse, but cannot authorize replacement.
        release_info=""
        sig_status=0
        asset_head_status "${TARBALL_URL}${SIGNATURE_EXT}" || sig_status=$?
        if (( sig_status == 2 )); then
            err "[aur] GitHub could not be reached for ${TARBALL_URL}${SIGNATURE_EXT}."
            exit 1
        fi
    else
        release_state=created
    fi

    if (( asset_exists || sig_status == 0 )); then
        local existing_url="$TARBALL_URL"
        if (( ! asset_exists )); then existing_url+="$SIGNATURE_EXT"; fi
        warn "[aur] Asset already exists at $existing_url."
        if [[ "${AURGEN_OVERWRITE_ASSETS:-0}" == 1 ]]; then
            log "[aur] Overwrite requested (--overwrite-assets / AURGEN_OVERWRITE_ASSETS=1); replacing existing asset without prompting."
            upload_choice=y
        else
            prompt "Asset already exists. Do you want to overwrite it by uploading again? [y/N] " upload_choice n
        fi
        if [[ "$upload_choice" == [Yy] ]]; then
            if [[ -z "$release_info" ]]; then
                err "[aur] Cannot overwrite assets without confirming that release $RELEASE_TAG is public."
                exit 1
            fi
            if [[ -n "$release_id" ]]; then
                log "[aur] Overwriting $TARBALL and $sig_file on GitHub release $RELEASE_TAG..."
            else
                warn "[aur] Release ID unavailable. Only missing assets can be uploaded."
                upload_choice=n
            fi
        elif (( ! asset_exists )); then
            err "[aur] Release $RELEASE_TAG has $sig_file without $TARBALL. Rerun with --overwrite-assets to replace the pair."
            exit 1
        elif (( sig_status == 0 )); then
            log "[aur] Skipped uploading; using existing asset."
            return 0
        else
            local cmp_dir
            cmp_dir=$(mktemp -d) || { err "[aur] Failed to create temporary directory for asset verification."; exit 1; }
            aur_require_published_tarball_matches "$cmp_dir"
            rm -r -- "$cmp_dir"
            files=("$sig_file")
            log "[aur] Uploading missing $sig_file to GitHub release $RELEASE_TAG..."
        fi
    else
        log "[aur] Uploading $TARBALL and $sig_file to GitHub release $RELEASE_TAG..."
    fi

    aur_require_gh_auth
    "$prepare_recipe" || return 1
    # --push-tag: publish the local tag object before gh release create --target can create
    # a lightweight one. A failed auth or recipe check above leaves the remote untouched.
    if [[ "${AURGEN_PUSH_TAG_CLI:-0}" == 1 ]]; then
        AURGEN_PUSH_TAG=1 aur_require_remote_tag "$RELEASE_TAG" || return 1
    fi
    # Recipe preparation changes directory. Keep relative upload and notes paths valid.
    (
        cd "$upload_cwd" || exit 1
        if [[ "$release_state" == created ]]; then
            _aur_create_release "$repo" "$asset_dir/$TARBALL" "$asset_dir/$sig_file"
        else
            _aur_upload_release_files "$repo" "$asset_dir" "$release_info" "$release_id" "${files[@]}"
        fi
    ) || return 1
    assets_uploaded=1
    sig_only_uploaded=0
    if (( ${#files[@]} == 1 )); then sig_only_uploaded=1; fi
    uploaded_assets=("${files[@]}")
    if [[ "$upload_choice" == [Yy] ]]; then
        log "[aur] Asset(s) overwritten."
    else
        log "[aur] Asset(s) uploaded."
    fi
}

# Reusing an existing release asset without uploading must still verify that the
# published tarball and signature match the local archive before updpkgsums pins
# the local file's checksum into PKGBUILD.
# shellcheck disable=SC2154 # out, TARBALL, TARBALL_URL, SIGNATURE_EXT are set by mode_aur / set_signature_ext
# Download the published tarball and stop unless it equals the local build.
# Usage: aur_require_published_tarball_matches <tmp_dir>
aur_require_published_tarball_matches() {
    local tmp_dir="$1"
    local asset_dir="${out:-${OUT_DIR:-$AUR_DIR}}"
    if ! curl -fsSL --connect-timeout 15 --speed-limit 1024 --speed-time 30 -o "$tmp_dir/$TARBALL" "$TARBALL_URL" 2>>"$AURGEN_ERROR_LOG"; then
        rm -r -- "$tmp_dir"
        err "[aur] GitHub could not be reached for $TARBALL_URL."
        exit 1
    fi
    if ! cmp -s "$tmp_dir/$TARBALL" "$asset_dir/$TARBALL"; then
        rm -r -- "$tmp_dir"
        err "[aur] Published $TARBALL at $TARBALL_URL differs from the local $asset_dir/$TARBALL; rerun with --overwrite-assets / AURGEN_OVERWRITE_ASSETS=1 to replace it."
        exit 1
    fi
}

aur_verify_published_assets() {
    local asset_dir="${out:-${OUT_DIR:-$AUR_DIR}}"
    set_signature_ext
    local sig_file="${TARBALL}${SIGNATURE_EXT}"
    local sig_url="${TARBALL_URL}${SIGNATURE_EXT}"
    local tmp_dir
    tmp_dir="$(mktemp -d)" || {
        err "[aur] Failed to create temporary directory for asset verification."
        exit 1
    }
    aur_require_published_tarball_matches "$tmp_dir"
    if ! curl -fsSL --connect-timeout 15 --speed-limit 1024 --speed-time 30 -o "$tmp_dir/$sig_file" "$sig_url" 2>>"$AURGEN_ERROR_LOG"; then
        rm -r -- "$tmp_dir"
        err "[aur] GitHub could not be reached for $sig_url."
        exit 1
    fi
    local status_out="" signer=""
    if ! status_out="$(gpg --status-fd 1 --verify "$tmp_dir/$sig_file" "$asset_dir/$TARBALL" 2>>"$AURGEN_ERROR_LOG")"; then
        rm -r -- "$tmp_dir"
        err "[aur] Published $sig_file at $sig_url differs from the local signature for $asset_dir/$TARBALL (GPG verification failed); rerun with --overwrite-assets / AURGEN_OVERWRITE_ASSETS=1 to replace it."
        exit 1
    fi
    # validpgpkeys pins the selected key, so a good signature by another key still breaks makepkg.
    signer="$(awk '/\[GNUPG:\] VALIDSIG / { f = $NF } END { print f }' <<< "$status_out")"
    if [[ -z "$signer" || ( -n "${GPG_KEY_ID:-}" && "${signer^^}" != *"${GPG_KEY_ID^^}" ) ]]; then
        rm -r -- "$tmp_dir"
        err "[aur] Published $sig_file at $sig_url was signed by ${signer:-an unknown key}, not the selected key ${GPG_KEY_ID:-}; rerun with --overwrite-assets / AURGEN_OVERWRITE_ASSETS=1 to replace it."
        exit 1
    fi
    # Users download the published signature, so its bytes are the ones updpkgsums must hash;
    # the local one was made again this run and differs.
    if ! cp -f -- "$tmp_dir/$sig_file" "$asset_dir/$sig_file"; then
        rm -r -- "$tmp_dir"
        return 1
    fi
    rm -r -- "$tmp_dir"
    log "[aur] Verified published $TARBALL and $sig_file against local release archive."
}

# Print the body of the CHANGELOG.md section for a version: the lines after the first
# heading whose first word is <version> (optionally v-prefixed, in brackets, or a
# "[version](compare-url)" link), up to the next heading of the same or a higher level.
# Lines inside ``` or ~~~ fences are never headings. Prints nothing without such a section.
# Usage: _aur_changelog_notes <version>
_aur_changelog_notes() {
    local version="$1"
    [[ -f "${PROJECT_ROOT:-}/CHANGELOG.md" ]] || return 0
    awk -v ver="$version" '
        /^[[:space:]]*(```|~~~)/ { fence = !fence; if (on) print; next }
        !fence && /^#+[[:space:]]/ {
            match($0, /^#+/)
            level = RLENGTH
            if (on && level <= on_level) exit
            if (!on) {
                title = substr($0, level + 1)
                sub(/^[[:space:]]+/, "", title)
                split(title, words, /[[:space:]]/)
                w = words[1]
                sub(/\]\(.*$/, "]", w)
                gsub(/^\[|\]$/, "", w)
                sub(/^v/, "", w)
                if (w == ver) { on = 1; on_level = level; next }
            }
        }
        on { print }
    ' "$PROJECT_ROOT/CHANGELOG.md" | sed -e '/./,$!d'
}

# Read both IDs from one advertisement. A lightweight tag has only the direct ref.
_aur_read_remote_tag() {
    local remote="$1" ref="$2" refs oid name
    local -n _remote_oid="$3" _remote_commit="$4"
    refs=$(git -C "$PROJECT_ROOT" ls-remote --exit-code --tags "$remote" "$ref" "$ref^{}" 2>>"$AURGEN_ERROR_LOG") || return $?
    _remote_oid="" _remote_commit=""
    while IFS=$'\t' read -r oid name; do
        case "$name" in
            "$ref") _remote_oid="$oid" ;;
            "$ref^{}") _remote_commit="$oid" ;;
        esac
    done <<< "$refs"
    [[ -n "$_remote_oid" ]] || return 2
    : "${_remote_commit:=$_remote_oid}"
}

# Return 0 when a source entry of <pkgbuild> downloads from the repository at <repo-url>,
# 1 when none does, and 2 when <pkgbuild> is unset, unreadable or cannot be parsed.
# Usage: _aur_recipe_names_repo pkgbuild repo-url
_aur_recipe_names_repo() {
    local pkgbuild="$1" repo_id="" entries="" varname entry entry_id
    [[ -n "$pkgbuild" && -f "$pkgbuild" && -r "$pkgbuild" ]] || return 2
    repo_id=$(_aur_normalize_repo_id "$2") || return 2
    entries=$(_aur_pkgbuild_source_entries "$pkgbuild" "${PKGNAME:-}" "${PKGVER:-}" 2>/dev/null) || return 2
    while IFS=$'\t' read -r varname entry; do
        # The leading url line is the homepage, not a source entry.
        [[ -n "$varname" && "$varname" != url ]] || continue
        entry_id=$(_aur_normalize_repo_id "${entry#*::}") || continue
        [[ "$entry_id" == "$repo_id" || "$entry_id" == "$repo_id"/* ]] && return 0
    done <<< "$entries"
    return 1
}

# The repository the release tag is checked on, pushed to and fetched from. The source
# downloads from GH_USER's repository when it overrides the origin owner, so the tag has to
# be there, not only on origin. A PKGBUILD.0 whose source stays elsewhere (a hand-written
# recipe on $url is never regenerated) keeps origin; without a readable PKGBUILD.0 the
# override applies. Sets the git remote argument and the name messages show.
# Usage: _aur_tag_remote remote_var name_var
_aur_tag_remote() {
    local -n _tag_remote="$1" _tag_remote_name="$2"
    local override_url="" names_rc=0
    _aur_load_source_filter || return 1
    override_url=$(aurgen_owner_override_url) || return 1
    if [[ -n "$override_url" ]]; then
        _aur_recipe_names_repo "${PKGBUILD0:-}" "$override_url" || names_rc=$?
        (( names_rc != 1 )) || override_url=""
    fi
    _tag_remote=origin _tag_remote_name=origin
    if [[ -n "$override_url" ]]; then
        _tag_remote="$override_url.git"
        _tag_remote_name="$override_url"
    fi
}

# --push-tag needs a local tag that peels to a commit. A dry run names the push a real
# run would make without contacting the remote.
# Usage: aur_check_push_tag <tag>
aur_check_push_tag() {
    local tag="$1" local_oid="" remote="" remote_name=""
    if ! local_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/$tag" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$local_oid" ]]; then
        err "[aur] --push-tag: no local tag ${tag}; tag the release first: git tag -a ${tag} -m '${tag}'"
        return 1
    fi
    if ! git -C "$PROJECT_ROOT" rev-parse -q --verify "${local_oid}^{commit}" >/dev/null 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
        err "[aur] Local tag ${tag} does not point to a commit"
        return 1
    fi
    if (( ${dry_run:-0} )); then
        _aur_tag_remote remote remote_name || return 1
        log "[aur] (dry run) Would push tag ${tag} to ${remote_name}"
    fi
}

# Signed tags supply the verified object ID. Archives compare the commit when available.
aur_require_remote_tag() {
    local tag="${1:-$(version_tag_name)}" verified_oid="${2:-}" out_commit_var="${3:-}"
    local ref="refs/tags/$tag" status=0 remote_oid="" remote_commit="" local_oid="" local_commit=""
    local remote="" remote_name=""
    _aur_tag_remote remote remote_name || exit 1
    _aur_read_remote_tag "$remote" "$ref" remote_oid remote_commit || status=$?
    if (( status == 2 )) && local_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "$ref" 2>>"$AURGEN_ERROR_LOG"); then
        if [[ -n "$verified_oid" && "$local_oid" != "$verified_oid" ]]; then
            err "[aur] Local tag ${tag} changed after signature verification"
            exit 1
        fi
        if ! local_commit=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "${local_oid}^{commit}" 2>>"$AURGEN_ERROR_LOG"); then
            err "[aur] Local tag ${tag} does not point to a commit"
            exit 1
        fi
        if [[ "${AURGEN_PUSH_TAG:-0}" == 1 ]]; then
            log "[aur] AURGEN_PUSH_TAG=1: pushing tag ${tag} to ${remote_name}"
            if ! git -C "$PROJECT_ROOT" push "$remote" "$local_oid:$ref"; then
                err "[aur] Failed to push tag ${tag} to ${remote_name}"
                exit 1
            fi
            status=0
            _aur_read_remote_tag "$remote" "$ref" remote_oid remote_commit || status=$?
        fi
    fi
    if (( status == 2 )); then
        err "[aur] Tag ${tag} is not on ${remote_name}; push it first: git push ${remote} ${tag}"
        exit 1
    elif (( status != 0 )); then
        err "[aur] Could not check ${remote_name} for tag ${tag}; see ${AURGEN_ERROR_LOG}"
        exit 1
    fi

    if [[ -n "$verified_oid" ]]; then
        if [[ "$remote_oid" == "$verified_oid" ]]; then
            [[ -z "$out_commit_var" ]] || printf -v "$out_commit_var" '%s' "$remote_commit"
            return 0
        fi
        err "[aur] Tag ${tag} on ${remote_name} does not match the verified local tag object (remote $remote_oid, local $verified_oid)"
        exit 1
    fi
    if [[ -z "$local_commit" ]] && local_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "$ref" 2>>"$AURGEN_ERROR_LOG"); then
        if ! local_commit=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "${local_oid}^{commit}" 2>>"$AURGEN_ERROR_LOG"); then
            err "[aur] Local tag ${tag} does not point to a commit"
            exit 1
        fi
    fi
    if [[ -n "$local_commit" && "$remote_commit" != "$local_commit" ]]; then
        err "[aur] Tag ${tag} on ${remote_name} does not match the local commit (remote $remote_commit, local $local_commit)"
        exit 1
    fi
    [[ -z "$out_commit_var" ]] || printf -v "$out_commit_var" '%s' "$remote_commit"
}

# install= is a filename in $AUR_DIR, same rule as deploy_to_aur.
# shellcheck disable=SC2154 # PKGBUILD is set by the caller
aur_print_copy_steps() {
    local install_file=""
    if [[ -f "${PKGBUILD:-}" ]]; then
        install_file=$(pkgbuild_install_file "$PKGBUILD")
    fi
    if [[ -n "$install_file" ]]; then
        printf 'Then, copy the generated PKGBUILD, .SRCINFO, and %s to your local AUR git repository, commit, and push to update the AUR package.\n' "$install_file"
    else
        printf 'Then, copy the generated PKGBUILD and .SRCINFO to your local AUR git repository, commit, and push to update the AUR package.\n'
    fi
}

# Verify an OpenPGP-signed tag object directly with the configured gpg program and
# automatic key retrieval disabled, avoiding executable wrapper scripts under TMPDIR
# (which fail with EACCES when /tmp or TMPDIR is mounted noexec).
_aur_verify_tag_object_offline() {
    local tag_oid="$1" err_log="$2"
    local work_dir="" tag_file="" payload_file="" sig_file="" cfg_file="" gpg_err_file=""
    work_dir="$(command -p mktemp -d -t aurgen-gpg-verify.XXXXXX 2>>"$err_log")" || return 1
    [[ "$work_dir" == /* ]] || work_dir="$PWD/$work_dir"
    tag_file="$work_dir/tag"
    payload_file="$work_dir/payload"
    sig_file="$work_dir/sig"
    cfg_file="$work_dir/cfg"
    gpg_err_file="$work_dir/gpg.err"

    local rc=0 split_rc=0 cfg_rc=0 min_trust_rc=0 verify_rc=0 parse_rc=0
    local gpg_prog="gpg" cfg_entry="" min_trust_raw="" min_trust=0
    local verify_out="" signer="" sig_offset=""

    if ! git -C "$PROJECT_ROOT" cat-file tag "$tag_oid" >| "$tag_file" 2>>"$err_log"; then
        rc=2
    fi

    if (( rc == 0 )); then
        # Find the byte offset of the last line starting with any signature header git knows,
        # matching git parse_signed_buffer(): git verifies everything from that line through
        # EOF (trailing data after the footer included) with the backend of that header.
        # A final x509 or SSH header is not OpenPGP, so it fails like the online path.
        sig_offset="$(LC_ALL=C awk '
            index($0, "-----BEGIN PGP SIGNATURE-----") == 1 || index($0, "-----BEGIN PGP MESSAGE-----") == 1 {
                found = 1; openpgp = 1; start = offset
            }
            index($0, "-----BEGIN SIGNED MESSAGE-----") == 1 || index($0, "-----BEGIN SSH SIGNATURE-----") == 1 {
                found = 1; openpgp = 0; start = offset
            }
            { offset += length($0) + 1 }
            END {
                if (!found) exit 3
                if (!openpgp) exit 4
                print start
            }
        ' "$tag_file" 2>>"$err_log")" || split_rc=$?
        if (( split_rc == 3 )); then
            rc=2
        elif (( split_rc == 4 )); then
            printf 'error: tag signature is not an OpenPGP signature\n' >>"$err_log"
            rc=1
        elif (( split_rc != 0 )) || [[ ! "$sig_offset" =~ ^[0-9]+$ ]]; then
            rc=1
        # Copy bytes, not lines, so a signature without a final newline reaches gpg unchanged.
        elif ! head -c "$sig_offset" -- "$tag_file" >| "$payload_file" 2>>"$err_log" ||
            ! tail -c "+$((sig_offset + 1))" -- "$tag_file" >| "$sig_file" 2>>"$err_log"; then
            rc=1
        fi
    fi

    if (( rc == 0 )); then
        git -C "$PROJECT_ROOT" config --null --get-regexp '^gpg\.(openpgp\.)?program$' >| "$cfg_file" 2>>"$err_log" || cfg_rc=$?
        if (( cfg_rc == 0 )); then
            while IFS= read -r -d '' cfg_entry; do
                if [[ "$cfg_entry" != *$'\n'* ]]; then
                    printf "error: missing value for '%s'\n" "$cfg_entry" >>"$err_log"
                    rc=1
                    break
                fi
                gpg_prog="${cfg_entry#*$'\n'}"
            done < "$cfg_file"
            if (( rc == 0 )) && [[ -z "$gpg_prog" ]]; then
                printf 'error: empty gpg program configured\n' >>"$err_log"
                rc=1
            fi
        elif (( cfg_rc != 1 )); then
            rc=1
        fi
    fi

    if (( rc == 0 )); then
        min_trust_raw="$(git -C "$PROJECT_ROOT" config --get gpg.minTrustLevel 2>>"$err_log")" || min_trust_rc=$?
        if (( min_trust_rc == 0 )); then
            case "${min_trust_raw,,}" in
                undefined) min_trust=0 ;;
                never) min_trust=1 ;;
                marginal) min_trust=2 ;;
                fully) min_trust=3 ;;
                ultimate) min_trust=4 ;;
                *)
                    printf "error: invalid value for 'gpg.mintrustlevel': '%s'\n" "$min_trust_raw" >>"$err_log"
                    rc=1
                    ;;
            esac
        elif (( min_trust_rc != 1 )); then
            rc=1
        fi
    fi

    if (( rc == 0 )); then
        verify_out="$(
            exec 2>|"$gpg_err_file"
            cd -- "$PROJECT_ROOT" || exit 1
            exec -- "$gpg_prog" \
                --no-auto-key-retrieve \
                --no-auto-key-import \
                --disable-dirmngr \
                --keyid-format=long \
                --status-fd=1 \
                --verify "$sig_file" - < "$payload_file"
        )" || verify_rc=$?
        if (( verify_rc != 0 )); then
            rc=1
        else
            signer="$(LC_ALL=C awk -v min_trust="$min_trust" '
                BEGIN {
                    newsig = 0
                    exclusive = 0
                    status = ""
                    trust = 0
                    signer = ""
                }
                { sub(/\r$/, "") }
                !/^\[GNUPG:\] / { next }
                {
                    tok = $2
                    if (tok == "NEWSIG") {
                        newsig++
                        next
                    }
                    if (tok == "GOODSIG" || tok == "BADSIG" || tok == "ERRSIG" || tok == "EXPSIG" || tok == "EXPKEYSIG" || tok == "REVKEYSIG") {
                        exclusive++
                        if (newsig == 1) status = tok
                        next
                    }
                    if (newsig != 1) next
                    if (tok == "VALIDSIG") {
                        signer = (NF >= 12 ? $12 : $3)
                    } else if (tok == "TRUST_UNDEFINED") {
                        trust = 0
                    } else if (tok == "TRUST_NEVER") {
                        trust = 1
                    } else if (tok == "TRUST_MARGINAL") {
                        trust = 2
                    } else if (tok == "TRUST_FULLY") {
                        trust = 3
                    } else if (tok == "TRUST_ULTIMATE") {
                        trust = 4
                    }
                }
                END {
                    if (newsig != 1 || exclusive != 1) exit 1
                    if (status != "GOODSIG" && status != "EXPKEYSIG") exit 1
                    if (trust < min_trust) exit 1
                    if (signer !~ /^[[:xdigit:]]+$/) exit 1
                    print signer
                }
            ' <<< "$verify_out")" || parse_rc=$?
            if (( parse_rc != 0 )); then
                rc=1
            fi
        fi
        if (( rc != 0 )); then
            [[ -z "$verify_out" ]] || printf '%s\n' "$verify_out" >>"$err_log"
            [[ ! -s "$gpg_err_file" ]] || cat -- "$gpg_err_file" >>"$err_log"
        fi
    fi

    rm -rf -- "$work_dir"
    if (( rc == 0 )); then
        printf '%s\n' "$signer"
    fi
    return "$rc"
}

# Print the verified signer fingerprint for a local tag object.
# Pass --offline to disable GnuPG automatic key retrieval for this invocation.
# Return 2 if the object lacks an OpenPGP tag signature, 1 if verification fails.
aur_verify_tag_object() {
    local offline=0
    while (( $# > 0 )); do
        case "$1" in
            --offline) offline=1; shift ;;
            --) shift; break ;;
            *) break ;;
        esac
    done
    local tag_oid="${1:-}" verify_out="" verify_rc=0
    local err_log="${AURGEN_ERROR_LOG:-/dev/null}"
    [[ -n "$tag_oid" ]] || return 1
    if ! git -C "$PROJECT_ROOT" cat-file tag "$tag_oid" 2>>"$err_log" |
        grep '^-----BEGIN PGP SIGNATURE-----' >/dev/null; then
        return 2
    fi
    if (( offline )); then
        _aur_verify_tag_object_offline "$tag_oid" "$err_log" || return $?
        return 0
    fi
    verify_out="$(git -C "$PROJECT_ROOT" verify-tag --raw "$tag_oid" 2>&1)" || verify_rc=$?
    if (( verify_rc != 0 )); then
        printf '%s\n' "$verify_out" >>"$err_log"
        return 1
    fi
    # VALIDSIG gives the signing fingerprint first and the primary fingerprint in field 12 when present.
    awk '/^\[GNUPG:\] VALIDSIG / { signer = (NF >= 12 ? $12 : $3) }
         END { if (signer !~ /^[[:xdigit:]]+$/) exit 1; print signer }' <<< "$verify_out"
}

_aur_verify_signed_tag() {
    local signed_tag="$1" verify_rc=0
    local -n _vst_signer="$2" _vst_oid="$3"
    if ! _vst_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/${signed_tag}" 2>>"$AURGEN_ERROR_LOG"); then
        err "[aur] signed-tag requires local tag ${signed_tag}"
        return 1
    fi
    _vst_signer="$(aur_verify_tag_object "$_vst_oid")" || verify_rc=$?
    if (( verify_rc != 0 )); then
        case "$verify_rc" in
            2) err "[aur] Tag ${signed_tag} is not a signed tag" ;;
            *) err "[aur] Tag ${signed_tag} signature verification failed" ;;
        esac
        return 1
    fi
    if ! git -C "$PROJECT_ROOT" rev-parse -q --verify "${_vst_oid}^{commit}" >/dev/null 2>>"$AURGEN_ERROR_LOG"; then
        err "[aur] Tag ${signed_tag} does not point to a commit"
        return 1
    fi
}

# One tag for the asset check, the upload, and the source URL. Prefer v$PKGVER when that
# git tag or release exists, so creating a release never adds a second, unprefixed tag.
# Dynamic scope contract with mode_aur: reads PKGVER, PROJECT_ROOT, GH_USER, repo_name; sets RELEASE_TAG.
_aur_resolve_release_tag() {
    local selected_ref="${1:-}"
    RELEASE_TAG="$PKGVER"
    if [[ "$selected_ref" == "v${PKGVER}" ]]; then
        RELEASE_TAG="v${PKGVER}"
    elif [[ -z "$selected_ref" ]] && git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/v${PKGVER}" > /dev/null 2>&1; then
        RELEASE_TAG="v${PKGVER}"
    elif [[ "${dry_run:-0}" == 1 && "${_AURGEN_OFFLINE_DRY_RUN:-0}" == 1 ]]; then
        # Offline dry run (test, golden): the tag comes from local git only.
        :
    elif command -v gh > /dev/null 2>>"$AURGEN_ERROR_LOG" && gh release view "v${PKGVER}" --repo "${GH_USER}/${repo_name}" &>/dev/null; then
        RELEASE_TAG="v${PKGVER}"
    fi
}

_aur_sign_tarball() {
    local signature="$1" tarball="$2"
    # Let GPG overwrite the private file reserved by mktemp.
    local -a gpg_args=(--detach-sign --yes)
    [[ -n "$GPG_ARMOR_OPT" ]] && gpg_args+=("$GPG_ARMOR_OPT")
    gpg "${gpg_args[@]}" -u "$GPG_KEY_ID" --output "$signature" "$tarball" && [[ -s "$signature" ]]
}

# Dynamic scope contract with mode_aur: reads out, repo_name, TARBALL;
# sets RELEASE_COMMIT, RELEASE_TAG and TARBALL_URL in mode_aur.
_aur_prepare_release_archive() {
    cd "$PROJECT_ROOT" || return 1
    select_gpg_key --release || return 1
    local ref_oid="" git_ref_label="HEAD" COMMIT_EPOCH=""
    # shellcheck disable=SC2034 # read by aur_create_tarball via dynamic scope
    local ARCHIVE_MTIME=""
    RELEASE_COMMIT=""
    if ref_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/v${PKGVER}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") && [[ -n "$ref_oid" ]]; then
        git_ref_label="v${PKGVER}"
        log "[aur] Using tag v${PKGVER} for archiving"
    elif ref_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "refs/tags/${PKGVER}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") && [[ -n "$ref_oid" ]]; then
        git_ref_label="${PKGVER}"
        log "[aur] Using tag ${PKGVER} for archiving"
    elif [[ "${AURGEN_PUSH_TAG_CLI:-0}" == 1 ]]; then
        err "[aur] --push-tag: no local tag v${PKGVER} or ${PKGVER}; tag the release first: git tag -a v${PKGVER} -m 'v${PKGVER}'"
        return 1
    else
        warn "[aur] Warning: No tag found for version ${PKGVER}, using HEAD (this may cause checksum mismatches)"
        ref_oid="HEAD"
    fi
    if ! RELEASE_COMMIT=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "${ref_oid}^{commit}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$RELEASE_COMMIT" ]]; then
        err "[aur] Failed to resolve commit for $git_ref_label"
        return 1
    fi
    if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
        ARCHIVE_MTIME="--mtime=@$SOURCE_DATE_EPOCH"
        log "[aur] Using SOURCE_DATE_EPOCH=\"$SOURCE_DATE_EPOCH\" for tarball mtime."
    else
        if ! COMMIT_EPOCH=$(git -C "$PROJECT_ROOT" show -s --format=%ct "$RELEASE_COMMIT" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ ! "$COMMIT_EPOCH" =~ ^-?[0-9]+$ ]]; then
            err "[aur] Failed to read commit date for $git_ref_label"
            return 1
        fi
        ARCHIVE_MTIME="--mtime=@$COMMIT_EPOCH"
        log "[aur] Using commit date (epoch \"$COMMIT_EPOCH\") of \"$git_ref_label\" for tarball mtime."
    fi
    # Called from a condition, errexit is off; never sign or upload a tarball that was not made.
    local tarball_path="$out/$TARBALL"
    aur_create_tarball "$RELEASE_COMMIT" "$tarball_path" || { err "[aur] Failed to create $tarball_path from $git_ref_label"; return 1; }
    log "Created $tarball_path using $git_ref_label with reproducible mtime."
    cd "$PROJECT_ROOT" || return 1

    set_signature_ext
    : "${ascii_armor:=0}"
    log "[aur] Using $( [[ $ascii_armor -eq 1 ]] && printf '%s' 'ASCII-armored signatures (.asc)' || printf '%s' 'binary signatures (.sig)' )"
    local sig_path="$out/$TARBALL$SIGNATURE_EXT"

    : "${dry_run:=0}"
    if (( dry_run )); then
        [[ -f "$sig_path" ]] || aurgen_write_artifact "$sig_path" touch || return 1
        log "[aur] (dry run) Created dummy signature file: $sig_path"
    else
        if ! aurgen_write_artifact "$sig_path" _aur_sign_tarball "$tarball_path"; then
            err "[aur] Failed to create GPG signature: $sig_path"
            return 1
        fi
        log "[aur] Created GPG signature: $sig_path"
    fi

    set_signature_ext
    _aur_resolve_release_tag "$git_ref_label"
    # A real run pushes in aur_upload_assets, after gh auth and the recipe check pass.
    if [[ "${AURGEN_PUSH_TAG_CLI:-0}" == 1 ]] && (( dry_run )); then
        aur_check_push_tag "$RELEASE_TAG" || return 1
    fi
    TARBALL_URL="https://github.com/${GH_USER}/${repo_name}/releases/download/${RELEASE_TAG}/${TARBALL}"
    TARBALL_URL="${TARBALL_URL//\"/}"
}

# Reject an archive tag whose tree contains a selected submodule (mode 160000).
# For a remote-only tag whose commit is absent locally, fetch the tag objects from
# remote (the one aur_require_remote_tag checked, shown as remote_name) into a
# scratch object directory without modifying $PROJECT_ROOT.
# Usage: _aur_check_archive_tree tag target_oid [allow_fetch] [remote] [remote_name]
_aur_check_archive_tree() (
    set -o pipefail
    trap '' ERR
    local tag="$1" target_oid="$2" allow_fetch="${3:-0}" remote="${4:-origin}" remote_name="${5:-${4:-origin}}"
    local scratch="" objdir="" commit_oid="" fetched=0
    scratch=$(mktemp -d) || exit 1
    trap 'rm -rf -- "$scratch"' EXIT

    if ! commit_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify --end-of-options "${target_oid}^{commit}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$commit_oid" ]]; then
        if git -C "$PROJECT_ROOT" cat-file -e --end-of-options "$target_oid" 2>/dev/null; then
            if (( allow_fetch )); then
                err "[aur] Tag ${tag} on ${remote_name} does not point to a commit"
            else
                err "[aur] Local tag ${tag} does not point to a commit"
            fi
            exit 1
        fi
        if (( ! allow_fetch )); then
            err "[aur] Failed to resolve commit for tag ${tag}"
            exit 1
        fi
        objdir=$(git -C "$PROJECT_ROOT" rev-parse --path-format=absolute --git-path objects 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || {
            err "[aur] Could not locate git object directory for $PROJECT_ROOT"
            exit 1
        }
        mkdir -p -- "$scratch/objects/info" || exit 1
        printf '%s\n' "$objdir" >| "$scratch/objects/info/alternates" || exit 1
        if ! GIT_OBJECT_DIRECTORY="$scratch/objects" \
            git -C "$PROJECT_ROOT" -c gc.auto=0 -c fetch.writeCommitGraph=false \
            fetch --no-tags --no-write-fetch-head --no-recurse-submodules -q "$remote" "refs/tags/$tag" \
            >/dev/null 2>>"${AURGEN_ERROR_LOG:-/dev/null}"; then
            err "[aur] Could not fetch tag ${tag} from ${remote_name} to verify its tree; see ${AURGEN_ERROR_LOG:-/dev/null}"
            exit 1
        fi
        fetched=1
        if ! commit_oid=$(GIT_OBJECT_DIRECTORY="$scratch/objects" \
            git -C "$PROJECT_ROOT" rev-parse -q --verify --end-of-options "${target_oid}^{commit}" \
            2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$commit_oid" ]]; then
            if GIT_OBJECT_DIRECTORY="$scratch/objects" \
                git -C "$PROJECT_ROOT" cat-file -e --end-of-options "$target_oid" 2>/dev/null; then
                err "[aur] Tag ${tag} on ${remote_name} does not point to a commit"
            else
                err "[aur] Tag ${tag} on ${remote_name} changed while verifying its tree"
            fi
            exit 1
        fi
    fi

    if (( fetched )); then
        if ! GIT_OBJECT_DIRECTORY="$scratch/objects" \
            aurgen_select_archive_files aur "$scratch/selected" ls-tree -r -z "$commit_oid"; then
            err "[aur] Tag ${tag} on ${remote_name} cannot be archived as selected"
            exit 1
        fi
    else
        aurgen_select_archive_files aur "$scratch/selected" ls-tree -r -z "$commit_oid" || exit 1
    fi
)

# Dynamic scope contract with mode_aur: reads RELEASE_TAG, dry_run; sets RELEASE_COMMIT.
_aur_prepare_archive_source() {
    local ref="refs/tags/$RELEASE_TAG" local_oid="" local_commit="" checked_commit=""
    local tag_remote="" tag_remote_name=""
    if local_oid=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "$ref" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") && [[ -n "$local_oid" ]]; then
        if ! local_commit=$(git -C "$PROJECT_ROOT" rev-parse -q --verify "${local_oid}^{commit}" 2>>"${AURGEN_ERROR_LOG:-/dev/null}") || [[ -z "$local_commit" ]]; then
            err "[aur] Local tag ${RELEASE_TAG} does not point to a commit"
            return 1
        fi
        _aur_check_archive_tree "$RELEASE_TAG" "$local_commit" 0 || return 1
        checked_commit="$local_commit"
    fi
    if (( ! ${dry_run:-0} )); then
        aur_require_remote_tag "$RELEASE_TAG" "" RELEASE_COMMIT || return 1
        if [[ -n "$RELEASE_COMMIT" && "$RELEASE_COMMIT" != "$checked_commit" ]]; then
            # Fetch from the repository aur_require_remote_tag read RELEASE_COMMIT from.
            _aur_tag_remote tag_remote tag_remote_name || return 1
            _aur_check_archive_tree "$RELEASE_TAG" "$RELEASE_COMMIT" 1 "$tag_remote" "$tag_remote_name" || return 1
        fi
    fi
}

# Dynamic scope contract with mode_aur: reads lock_fd, out; sets OLD_PKGVER, OLD_PKGREL, aur_clone,
# published_pkgbuild and the install baseline for a local fallback.
_aur_resolve_published_version() {
    local pkgrel_source="local fallback" published="" published_version="" aur_name=""
    if [[ -f "$LIB_INSTALL_DIR/aur-integration.sh" ]]; then
        # shellcheck disable=SC1091
        . "$LIB_INSTALL_DIR/aur-integration.sh"
        load_aur_integration_config || { exec {lock_fd}>&-; return 1; }
        # A rerun can have an empty .SRCINFO before this run generates package metadata.
        aur_name=$(aur_package_name "${SRCINFO:-}" allow-empty-file) || { exec {lock_fd}>&-; return 1; }
        aur_clone="$AUR_REPO_DIR/$aur_name"
        if [[ -f "$aur_clone/.SRCINFO" ]]; then
            OLD_PKGVER=$(aur_srcinfo_field pkgver "$aur_clone/.SRCINFO") || OLD_PKGVER=""
            OLD_PKGREL=$(aur_srcinfo_field pkgrel "$aur_clone/.SRCINFO") || OLD_PKGREL=""
            pkgrel_source="AUR clone $aur_clone/.SRCINFO"
            published_pkgbuild="$aur_clone/PKGBUILD"
        elif [[ -d "$aur_clone" ]]; then
            pkgrel_source="AUR clone $aur_clone (unpublished)"
        elif [[ "${dry_run:-0}" == 0 ]] && published_version=$(aur_rpc_version "$aur_name"); then
            pkgrel_source="AUR RPC ($aur_name)"
            if [[ -n "$published_version" ]]; then
                published_version="${published_version#*:}"
                OLD_PKGVER="${published_version%-*}"
                OLD_PKGREL="${published_version##*-}"
            else
                pkgrel_source="AUR RPC ($aur_name, unpublished)"
            fi
        fi
    fi
    if [[ "$pkgrel_source" == "local fallback" ]]; then
        # Cleanup moves the last local PKGBUILD to .prev; dry runs leave it in AUR_DIR.
        # The offline children of test and golden skip it: a local or git run leaves the same
        # pkgver with another source there, and both must resolve the same pkgrel.
        published="$PKGBUILD"
        if [[ "${dry_run:-0}" == 1 && "${_AURGEN_OFFLINE_DRY_RUN:-0}" == 1 ]]; then
            :
        elif [[ -s "$AUR_DIR/PKGBUILD" && "$AUR_DIR/PKGBUILD" != "$PKGBUILD" ]]; then
            published="$AUR_DIR/PKGBUILD"
        elif [[ ! -s "$published" && "$out" == "${AUR_DIR:-}" ]]; then
            # Only a real run's cleanup moved a published PKGBUILD to .prev; a dry run's
            # .prev is its own earlier preview and must not bump pkgrel again.
            published="$out/PKGBUILD.prev"
        fi
        if [[ -s "$published" ]]; then
            local old_pkgver_line old_pkgrel_line
            old_pkgver_line=$(awk '/^[[:space:]]*pkgver[[:space:]]*=/ { line=$0; sub(/^[^=]*=/, "", line); print line; exit }' "$published")
            OLD_PKGVER=$(_pkgbuild_trim_ws "$(_pkgbuild_unquote_pair "$(_pkgbuild_strip_comment "$old_pkgver_line")")")
            old_pkgrel_line=$(awk '/^[[:space:]]*pkgrel[[:space:]]*=/ { line=$0; sub(/^[^=]*=/, "", line); print line; exit }' "$published")
            OLD_PKGREL=$(_pkgbuild_trim_ws "$(_pkgbuild_unquote_pair "$(_pkgbuild_strip_comment "$old_pkgrel_line")")")
            published_pkgbuild="$published"
            published_install_baseline="${published%/*}/.aurgen-install.sha256"
        fi
        pkgrel_source="local fallback $published (AUR unavailable or dry run)"
    fi
    log "[aur] pkgrel source: $pkgrel_source"
}

# Dynamic scope contract with mode_aur: reads out, repo_name, TARBALL, RELEASE_TAG, TARBALL_URL;
# sets asset_exists and assets_uploaded in mode_aur.
_aur_publish_release_assets() {
    # 0 present, 1 missing, 2 the probe failed. An if would collapse 2 into missing
    # and aur_upload_assets could then create a release or replace its assets. err returns 0, so exit.
    local asset_status=0 sig_only_uploaded=0 offline_probe_skip=0
    local prepare_recipe="${1:-_aur_prepare_release_sources}"
    assets_uploaded=0
    # shellcheck disable=SC2154 # dry_run is set by environment or calling context; default to 0 if unset
    : "${dry_run:=0}"
    if [[ "${dry_run:-0}" == 1 && "${_AURGEN_OFFLINE_DRY_RUN:-0}" == 1 ]]; then
        # Offline dry run (test, golden): no probe, so the asset is neither found nor missing,
        # and release_state keeps mode_aur's "none".
        offline_probe_skip=1
        warn "[aur] (dry run, offline) asset probe skipped for $TARBALL_URL."
    else
        asset_exists "$TARBALL_URL" "$RELEASE_TAG" "$TARBALL" || asset_status=$?
    fi
    if (( asset_status == 2 )); then
        if (( dry_run )); then
            warn "[aur] (dry run) GitHub could not be reached for $TARBALL_URL."
        else
            err "[aur] GitHub could not be reached for $TARBALL_URL."
            exit 1
        fi
    fi
    if (( asset_status == 0 && ! offline_probe_skip )); then
        asset_exists=1
        release_state="existing"
    else
        asset_exists=0
    fi
    if command -v gh > /dev/null 2>>"$AURGEN_ERROR_LOG"; then
        : "${dry_run:=0}"
        if (( dry_run )); then
            if (( offline_probe_skip )); then
                : # The skip warning above is the dry-run report.
            elif (( asset_status != 2 && asset_exists == 1 )); then
                if [[ "${AURGEN_OVERWRITE_ASSETS:-0}" == "1" ]]; then
                    warn "[aur] (dry run) Asset already exists at $TARBALL_URL. Would overwrite and upload $TARBALL and $TARBALL$SIGNATURE_EXT to GitHub release $RELEASE_TAG without prompting."
                else
                    warn "[aur] (dry run) Asset already exists at $TARBALL_URL. Would prompt to overwrite and upload $TARBALL and $TARBALL$SIGNATURE_EXT to GitHub release $RELEASE_TAG."
                fi
            elif (( asset_status != 2 )); then
                warn "[aur] (dry run) Asset is missing. Would upload $TARBALL and $TARBALL$SIGNATURE_EXT to GitHub release $RELEASE_TAG."
            fi
        else
            aur_upload_assets "$repo_name" "$prepare_recipe" || return 1
            if (( asset_exists == 0 || ${assets_uploaded:-0} )); then
                local wait_url="$TARBALL_URL"
                if (( ${sig_only_uploaded:-0} )); then
                    set_signature_ext
                    wait_url="${TARBALL_URL}${SIGNATURE_EXT}"
                fi
                # Wait for CDN propagation only when an asset was actually uploaded.
                : "${no_wait:=0}"
                if (( no_wait )); then
                    printf '[aur] --no-wait flag set: Skipping post-upload wait for asset availability. (CI/advanced mode)\n' >&2
                else
                    printf '[aur] Waiting for GitHub to propagate the uploaded asset (this may take some time due to CDN delay)...\n' >&2
                    local RETRIES=6 i total_wait=0 DELAY
                    local -a DELAYS=(10 20 30 40 50 60)
                    for ((i=1; i<=RETRIES; i++)); do
                        DELAY=${DELAYS[$((i-1))]}
                        if asset_head_status "$wait_url"; then
                            log "[aur] Asset is now available on GitHub (after $i attempt(s))."
                            if (( total_wait > 0 )); then
                                printf '[aur] Total wait time: %s seconds.\n' "$total_wait" >&2
                            fi
                            break
                        else
                            if (( i < RETRIES )); then
                                printf '[aur] Asset not available yet (attempt %s/%s). Waiting %s seconds...\n' "$i" "$RETRIES" "$DELAY" >&2
                                sleep "$DELAY"
                                total_wait=$((total_wait + DELAY))
                            else
                                warn "[aur] Asset still not available after $RETRIES attempts. This is normal if GitHub CDN is slow."
                                if ! have_tty; then
                                    err "[aur] Asset $wait_url is still unavailable in non-interactive mode; verify the release URL or rerun with --no-wait / NO_WAIT=1."
                                    exit 1
                                fi
                                printf '[aur] Please check the asset URL in your browser: %s\n' "$wait_url" >&2
                                printf 'If the asset is available, you can continue. If not, wait a bit longer and refresh the page.\n' >&2
                                prompt "Press Enter to continue when the asset is available (or Ctrl+C to abort)..." _
                            fi
                        fi
                    done
                fi
            fi
        fi
    else
        # gh is optional: it only uploads. An asset uploaded by hand is enough.
        : "${dry_run:=0}"
        if (( asset_status == 2 || offline_probe_skip )); then
            : # The warning above is the dry-run report. A real run already exited.
        elif (( asset_exists == 1 )); then
            log "[aur] Release asset found at $TARBALL_URL."
        elif (( dry_run )); then
            warn "[aur] (dry run) Release asset not found at $TARBALL_URL and GitHub CLI (gh) is not installed. A real run stops here until $TARBALL and $TARBALL$SIGNATURE_EXT are uploaded."
        else
            "$prepare_recipe" || return 1
            err "[aur] ERROR: Release asset not found at $TARBALL_URL. GitHub CLI (gh) not available for automatic upload."
            local upload_dir
            upload_dir=$(mktemp -d "$out/.aurgen-upload.XXXXXX") || exit 1
            if ! cp -- "$out/$TARBALL" "$out/$TARBALL$SIGNATURE_EXT" "$upload_dir/"; then
                rm -f -- "$upload_dir/$TARBALL" "$upload_dir/$TARBALL$SIGNATURE_EXT"
                rmdir -- "$upload_dir"
                err "[aur] Could not save both files for manual upload."
                exit 1
            fi
            printf 'Please install GitHub CLI (gh) or manually upload %q and %q to the GitHub release page.\n' "$upload_dir/$TARBALL" "$upload_dir/$TARBALL$SIGNATURE_EXT"
            printf 'After uploading both files, re-run aurgen aur\n'
            exit 1
        fi
    fi
    if (( ! assets_uploaded )); then
        if (( asset_exists && ! dry_run )); then
            aur_verify_published_assets || return 1
        fi
        "$prepare_recipe" || return 1
    fi
}

# Dynamic scope contract with mode_aur: reads asset_exists, assets_uploaded, RELEASE_TAG, out, TARBALL.
_aur_report_release_result() {
    if (( asset_exists == 0 )); then
        if (( dry_run )); then
            printf '(dry run) No upload was performed.\n'
        elif command -v gh > /dev/null 2>>"$AURGEN_ERROR_LOG"; then
            printf 'Assets have been automatically uploaded to GitHub release %s.\n' "$RELEASE_TAG"
        else
            set_signature_ext
            printf 'Now push the git tag and upload %q and %q to the GitHub release page.\n' "$out/$TARBALL" "$out/$TARBALL$SIGNATURE_EXT"
        fi
    else
        if (( ${assets_uploaded:-0} )); then
            printf 'Uploaded to existing GitHub release %s.\n' "$RELEASE_TAG" >&2
        else
            printf 'Assets already exist on GitHub release %s. No upload was performed.\n' "$RELEASE_TAG" >&2
        fi
    fi
}

_aur_print_json() {
    local pkg="$1" ver="$2" tag="$3" url="$4" rel="$5" dry="$6"
    shift 6
    local -a uploaded=("$@")
    local i dry_json="false"
    (( dry )) && dry_json="true"
    printf '{"package": "%s", "version": "%s", "release_tag": "%s", "tarball_url": "%s", "release": "%s", "uploaded": [' \
        "$(_aurgen_json_escape "$pkg")" \
        "$(_aurgen_json_escape "$ver")" \
        "$(_aurgen_json_escape "$tag")" \
        "$(_aurgen_json_escape "$url")" \
        "$(_aurgen_json_escape "$rel")"
    for (( i = 0; i < ${#uploaded[@]}; i++ )); do
        (( i > 0 )) && printf ', '
        printf '"%s"' "$(_aurgen_json_escape "${uploaded[$i]}")"
    done
    printf '], "dry_run": %s}\n' "$dry_json"
}

_aur_prepare_release_sources() {
    # makepkg must use the pair selected for this release, even with a shared source cache.
    local -x SRCDEST="$out"
    update_source_array_in_pkgbuild "$PKGBUILD" "$TARBALL_URL" "${TARBALL_URL}${SIGNATURE_EXT}" || return 1
    log "[aur] Set tarball URL in source array in PKGBUILD (single authoritative update)."
    if [[ -n "${GPG_KEY_ID:-}" ]]; then
        write_validpgpkeys "$PKGBUILD" "$GPG_KEY_ID" || return 1
    fi
    if ! grep -q '^b2sums=' "$PKGBUILD"; then
        printf "b2sums=('SKIP' 'SKIP')\n" >> "$PKGBUILD" || return 1
        log "[aur] Added missing b2sums=('SKIP' 'SKIP') to PKGBUILD."
    fi
    update_checksums || return 1
    # Only the sources are checked here: the host's architecture and a package already
    # built in PKGDEST must not reject a valid release. --verifysource exits before any
    # build, so --force leaves a cached package untouched.
    if (( ! dry_run )) && ! (cd "$out" && makepkg --verifysource --ignorearch --force); then
        err "[aur] makepkg could not verify the release archive and signature."
        return 1
    fi
}

# mode_aur holds the output lock until the recipe is ready and publication succeeds.
_aur_prepare_recipe() {
    : "${dry_run:=0}"
    if [[ "$source_kind" == "release" ]]; then
        _aur_prepare_release_sources || return 1
    else
        # Refresh a hand-written hook left in the preview directory before comparing it.
        copy_install_for_makepkg "$PKGBUILD" || return 1
        # An archive clears template keys. A signed tag pins its verified signer.
        write_validpgpkeys "$PKGBUILD" "$tag_signer" || return 1
        if (( ! dry_run )) && [[ "$source_kind" != "archive" ]]; then
            aur_require_remote_tag "$RELEASE_TAG" "$verified_tag_oid" || return 1
            # Hash package.local_sources from aur/ without cloning the signed tag.
            pin_local_source_sums "$PKGBUILD" || return 1
        fi
        if [[ "$source_kind" == "archive" ]]; then
            # A shared source cache can hold an older archive under the same name; hash the tag's.
            local -x SRCDEST="$out"
            update_checksums || return 1
        fi
    fi

    # Keep the published pkgrel when only the proposed bump differs.
    if [[ -n "$published_pkgbuild" && -f "$published_pkgbuild" && "$OLD_PKGVER" == "$PKGVER" && -n "$OLD_PKGREL" ]]; then
        if [[ "${AURGEN_BUMP_PKGREL:-0}" == 1 ]]; then
            log "[aur] AURGEN_BUMP_PKGREL=1: bumping pkgrel although the PKGBUILD may be unchanged"
        elif aur_pkgbuild_unchanged "$PKGBUILD" "$published_pkgbuild" "$OLD_PKGREL" "$published_install_baseline"; then
            awk -v new_pkgrel="$OLD_PKGREL" 'BEGIN{done=0} /^[[:space:]]*pkgrel[[:space:]]*=/ && !done {print "pkgrel=" new_pkgrel; done=1; next} {print}' "$PKGBUILD" >| "$PKGBUILD.tmp" || return 1
            mv "$PKGBUILD.tmp" "$PKGBUILD" || return 1
            final_pkgrel="$OLD_PKGREL"
            log "[aur] PKGBUILD unchanged since the published release, keeping pkgrel=$OLD_PKGREL"
        fi
    fi
    generate_srcinfo
}

# --strict aur: refuse, before cleanup and before any tarball, signature or GitHub call, what a
# default run warns about or finds only after the upload: no local tag for PKGVER (the archive
# would fall back to HEAD), a VERSION bump without its tag (the older tag is packaged again), and
# with --deploy an AUR clone the deploy would refuse. bin/aurgen calls it before cleanup, so a
# refusal leaves aur/ (built packages included) as it was. It writes nothing to the AUR clone.
# Reads PKGBUILD0, PROJECT_ROOT, PKGNAME, deploy and dry_run; sets PKGVER.
aur_strict_preflight() {
    local file_ver="" aur_name=""
    extract_pkgbuild_data || return 1
    if ! git -C "$PROJECT_ROOT" show-ref --verify --quiet "refs/tags/v${PKGVER}" &&
        ! git -C "$PROJECT_ROOT" show-ref --verify --quiet "refs/tags/${PKGVER}"; then
        err "[aur] --strict: no local tag v${PKGVER} or ${PKGVER}; tag the release first: git tag -a v${PKGVER} -m 'v${PKGVER}'"
        return 1
    fi
    if [[ -f "$PROJECT_ROOT/VERSION" ]]; then
        file_ver="$(tr -d '[:space:]' < "$PROJECT_ROOT/VERSION")" || return 1
    fi
    if [[ -n "$file_ver" && "$file_ver" != "$PKGVER" ]]; then
        if ! command -v vercmp >/dev/null 2>&1; then
            err "[aur] --strict: vercmp not found; it compares VERSION ($file_ver) with pkgver $PKGVER. Install it with: sudo pacman -S pacman"
            return 1
        fi
        if (( $(vercmp "$file_ver" "$PKGVER") > 0 )); then
            err "[aur] --strict: VERSION says $file_ver but the latest tag packages $PKGVER; tag the new version first: git tag -a v$file_ver -m 'v$file_ver'"
            return 1
        fi
    fi
    (( ${deploy:-0} )) || return 0
    if [[ ! -f "${LIB_INSTALL_DIR:-}/aur-integration.sh" ]]; then
        err "[aur] --strict --deploy: the AUR integration library is missing; cannot check the AUR clone"
        return 1
    fi
    # shellcheck disable=SC1091
    . "$LIB_INSTALL_DIR/aur-integration.sh" || return 1
    load_aur_integration_config || return 1
    # cleanup removes .SRCINFO before mode_aur, so the deploy's clone is named after PKGNAME
    # until this run generates package metadata; a previous run's .SRCINFO does not decide it.
    aur_name="${PKGNAME:-}"
    _aur_validate_package_name "$aur_name" || return 1
    aur_deploy_preflight "$aur_name" || {
        err "[aur] --strict --deploy: the AUR clone is not ready; nothing was built, signed or uploaded"
        return 1
    }
}

mode_aur() {
    local json_fd=""
    if (( ${AURGEN_JSON:-0} )); then
        exec {json_fd}>&1 1>&2
    fi
    log "${SILVER}[aur] Prepare for AUR upload: creates tarball, GPG signature, and PKGBUILD for release.${RESET}"
    local out="${OUT_DIR:-$AUR_DIR}"
    local lock_fd="${_AURGEN_LOCK_FD:-}"
    _AURGEN_LOCK_FD=""
    _aur_release_lock() {
        [[ -n "${lock_fd:-}" ]] || return 0
        exec {lock_fd}>&-
        lock_fd=""
    }
    # Release URLs and gh --repo use the repository, not the Arch package name.
    local repo_name="${REPO_NAME:-$PKGNAME}"
    # A changelog tool's notes replace --generate-notes; check the file before any side effect.
    if [[ -n "${AURGEN_RELEASE_NOTES_FILE:-}" && ( ! -f "$AURGEN_RELEASE_NOTES_FILE" || ! -r "$AURGEN_RELEASE_NOTES_FILE" ) ]]; then
        _aur_release_lock
        err "[aur] AURGEN_RELEASE_NOTES_FILE is not a readable file: $AURGEN_RELEASE_NOTES_FILE"
        return 1
    fi
    if [[ -f "${LIB_INSTALL_DIR:-}/aur-integration.sh" ]]; then
        # shellcheck disable=SC1091
        . "$LIB_INSTALL_DIR/aur-integration.sh"
        load_aur_integration_config || { _aur_release_lock; return 1; }
    fi
    extract_pkgbuild_data || { _aur_release_lock; exit 1; }

    # release publishes a signed asset. archive and signed-tag point at the tag.
    local source_kind="${PKG_SOURCE:-release}" RELEASE_TAG="" tag_signer="" verified_tag_oid=""
    case "$source_kind" in
        release) ;;
        archive|signed-tag)
            RELEASE_TAG="$(version_tag_name)"
            _aur_validate_recipe_source_tag "$PKGBUILD0" "$source_kind" "$RELEASE_TAG" || { _aur_release_lock; return 1; }
            # A real run pushes in aur_require_remote_tag, armed by bin/aurgen's AURGEN_PUSH_TAG=1.
            if [[ "${AURGEN_PUSH_TAG_CLI:-0}" == 1 ]]; then
                aur_check_push_tag "$RELEASE_TAG" || { _aur_release_lock; return 1; }
            fi
            ;;
        *)
            _aur_release_lock
            err "[aur] Unknown package.source: $source_kind"
            exit 1
            ;;
    esac
    # A --build-only --nocheck build never runs check().
    if [[ "${build_only:-0}" != 1 || "${nocheck:-0}" != 1 ]]; then
        aur_check_make_targets
    fi
    if [[ "$source_kind" == "signed-tag" ]]; then
        _aur_verify_signed_tag "$RELEASE_TAG" tag_signer verified_tag_oid || { _aur_release_lock; return 1; }
    fi

    # Keep the lock inode. Unlinking it lets a second run create a new file and pass flock.
    if [[ -z "$lock_fd" ]]; then
        [[ -d "$out" ]] || mkdir -p "$out" || exit 1
        exec {lock_fd}>>"$out/.aurgen.lock"
        if ! aurgen_lock_output "$lock_fd" "$out/.aurgen.lock"; then
            exec {lock_fd}>&-
            err "[aur] Another process is already updating PKGBUILD. Aborting."
            exit 1
        fi
    fi

    # Dynamic scope contract across _aur_* helpers and aur_upload_assets.
    # shellcheck disable=SC2034
    local RELEASE_COMMIT="" TARBALL_URL="" OLD_PKGVER="" OLD_PKGREL="" aur_clone="" \
        published_pkgbuild="" published_install_baseline="" asset_exists=0 assets_uploaded=0 release_state="none"
    # shellcheck disable=SC2034
    local -a uploaded_assets=()

    if [[ "$source_kind" == "release" ]]; then
        # shellcheck disable=SC2034 # read by _aur_* helpers and aur_upload_assets via dynamic scope
        local -r TARBALL="${PKGNAME}-${PKGVER}.tar.gz"
        _aur_prepare_release_archive || { _aur_release_lock; return 1; }
    elif [[ "$source_kind" == "archive" ]]; then
        _aur_prepare_archive_source || { _aur_release_lock; return 1; }
    fi

    _aur_resolve_published_version || return 1

    # pkgrel bump and PKGBUILD rewrite run under the active .aurgen.lock.
    local NEW_PKGREL
    cp -f "$PKGBUILD0" "$PKGBUILD" || { exec {lock_fd}>&-; exit 1; }
    log "[aur] PKGBUILD.0 copied to PKGBUILD. (locked)"
    NEW_PKGREL=$(aur_next_pkgrel "$OLD_PKGVER" "$OLD_PKGREL" "$PKGVER") || { exec {lock_fd}>&-; exit 1; }
    if [[ -n "$OLD_PKGVER" && -n "$OLD_PKGREL" ]]; then
        if [[ "$OLD_PKGVER" == "$PKGVER" ]]; then
            log "[aur] pkgver unchanged ($PKGVER), bumping pkgrel to $NEW_PKGREL. (locked)"
        else
            log "[aur] pkgver changed ($OLD_PKGVER -> $PKGVER), setting pkgrel to 1. (locked)"
        fi
    else
        log "[aur] No published version found, setting pkgrel to 1. (locked)"
    fi
    if ! awk -v new_pkgrel="$NEW_PKGREL" 'BEGIN{done=0} /^[[:space:]]*pkgrel[[:space:]]*=/ && !done {print "pkgrel=" new_pkgrel; done=1; next} {print}' "$PKGBUILD" >| "$PKGBUILD.tmp" || ! mv "$PKGBUILD.tmp" "$PKGBUILD"; then
        exec {lock_fd}>&-
        exit 1
    fi

    local final_pkgrel="$NEW_PKGREL"
    if [[ "$source_kind" == "release" ]]; then
        _aur_publish_release_assets _aur_prepare_recipe || { _aur_release_lock; return 1; }
    else
        _aur_prepare_recipe || { _aur_release_lock; return 1; }
    fi
    if (( ! dry_run )); then
        aur_save_install_baseline "$out" || { _aur_release_lock; return 1; }
    fi
    # shellcheck disable=SC2034 # Read by bin/aurgen failure recovery handler
    _AURGEN_ARTIFACTS_COMMITTED=1
    exec {lock_fd}>&-
    log "[aur] Preparation complete."
    if [[ "$source_kind" == "release" ]]; then
        _aur_report_release_result
    else
        log "[aur] package.source=${source_kind}: skipped release tarball and asset upload."
    fi
    aur_print_copy_steps
    if [[ -f "$out/PKGBUILD.prev" && -f "$out/PKGBUILD" ]] && ! cmp -s "$out/PKGBUILD.prev" "$out/PKGBUILD"; then
        log "[aur] Changes since the previous PKGBUILD: diff -u ${out#"$PROJECT_ROOT"/}/PKGBUILD.prev ${out#"$PROJECT_ROOT"/}/PKGBUILD"
    fi
    # install_pkg prints the Next: command, which stays the last line.
    install_pkg "aur" || exit $?
    if (( ${AURGEN_JSON:-0} )); then
        local epoch_line written_epoch="" written_version=""
        epoch_line=$(awk '/^[[:space:]]*epoch[[:space:]]*=/ { line=$0; sub(/^[^=]*=/, "", line); print line; exit }' "$PKGBUILD")
        if [[ -n "$epoch_line" ]]; then
            written_epoch=$(_pkgbuild_trim_ws "$(_pkgbuild_unquote_pair "$(_pkgbuild_strip_comment "$epoch_line")")")
        fi
        written_version="${written_epoch:+${written_epoch}:}${PKGVER}-${final_pkgrel}"
        _aur_print_json "${PKGNAME:-}" "$written_version" "$RELEASE_TAG" "$TARBALL_URL" "$release_state" "${dry_run:-0}" \
            ${uploaded_assets[@]+"${uploaded_assets[@]}"} >&"$json_fd"
        exec 1>&"$json_fd" {json_fd}>&-
    fi
}
