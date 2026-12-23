#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Archive creation and source selection: the staged artifact writer, the maintainer
# file names a release must not overwrite, the tracked-file selector shared by aur and
# local mode, the directory a template expects its tarball to unpack into, and the release
# tarball builder. A leaf library sourced by lib/modes/aur.sh and lib/modes/local.sh; it
# reads the caller's dynamic scope (PROJECT_ROOT, ARCHIVE_MTIME, AURGEN_ERROR_LOG, PKGNAME,
# PKGVER) and never publishes anything.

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
# Cleanup and the release collision check need that list alone, so the rest of the
# aur_integration section is not validated here: a bad deploy-only value (auto_push, ssh_key,
# keywords) must not stop local or git runs. The modes that deploy still validate every key
# through load_aur_integration_config.
_aurgen_configured_extra_files() (
    local lib_dir
    # The aur_integration parser needs the YAML helpers from config.sh. For either library, a
    # LIB_INSTALL_DIR without it (a test stub directory) falls back to this library's own.
    if ! declare -F _yaml_trim >/dev/null 2>&1; then
        lib_dir="${LIB_INSTALL_DIR:-}"
        if [[ -z "$lib_dir" || ! -f "$lib_dir/config.sh" ]]; then
            lib_dir="$(dirname -- "${BASH_SOURCE[0]}")"
        fi
        # shellcheck source=config.sh
        # shellcheck disable=SC1091
        . "$lib_dir/config.sh" || exit 1
    fi
    if ! declare -F load_aur_extra_files_config >/dev/null 2>&1; then
        lib_dir="${LIB_INSTALL_DIR:-}"
        if [[ -z "$lib_dir" || ! -f "$lib_dir/aur-integration.sh" ]]; then
            lib_dir="$(dirname -- "${BASH_SOURCE[0]}")"
        fi
        # shellcheck source=aur-integration.sh
        # shellcheck disable=SC1091
        . "$lib_dir/aur-integration.sh" || exit 1
    fi
    load_aur_extra_files_config >/dev/null || exit 1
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

# Fill the named associative array with every file in <dir> that cleanup keeps as maintainer
# data, so a release must never write over it: the configured package.local_sources and
# aur_integration.extra_files, the names the default aur/aurgen.install.yaml lists when -c
# selects another config and <dir> is aur/ itself, and every file in <dir> a configured
# symlink passes through. Each value says why the name is kept: the listing key, that key
# prefixed with "default:" for a default-config entry, or "symlink:<entry>" for a file the
# configured symlink <entry> resolves through. With 'loaded', the extra files come from the
# AUR_EXTRA_FILES that mode_aur already loaded. A list that cannot be read is reported as
# "<tag> Could not read ...; <refusal>." and returns 1.
# Usage: aurgen_protected_maintainer_files <dir> <assoc name> <tag> <refusal> [loaded]
aurgen_protected_maintainer_files() {
    local dir="$1" tag="$3" refusal="$4"
    _aurgen_maintainer_files "$2" "${5:-}" || {
        err "$tag Could not read aur_integration.extra_files; $refusal."
        return 1
    }
    _aurgen_default_maintainer_files "$dir" "$2" || {
        err "$tag Could not read the maintainer files in $AUR_DIR/aurgen.install.yaml; $refusal."
        return 1
    }
    _aurgen_protect_symlink_chains "$dir" "$2"
}

# Add to the named maintainer set the package.local_sources and aur_integration.extra_files
# of the project's default aur/aurgen.install.yaml when an alternate config (-c) is active
# and <dir> is aur/ itself: maintainer files stay in aur/ whichever config a run selects,
# so a name only the default config lists must survive cleanup and release writes too. Only
# those two lists are read, so the caller's PKG_* and AUR_* settings stay as loaded and a
# part of the default config the run does not use (an unfinished copy rule) does not block it.
# Usage: _aurgen_default_maintainer_files <dir> <assoc name>
# shellcheck disable=SC2004 # _default_maintainer names an associative array; keys are file names
_aurgen_default_maintainer_files() {
    local dir="$1" default key name listed
    local -n _default_maintainer="$2"
    [[ -n "${AURGEN_CONFIG_FILE:-}" && -n "${AUR_DIR:-}" && "$dir" -ef "$AUR_DIR" ]] || return 0
    default="$AUR_DIR/aurgen.install.yaml"
    [[ -f "$default" ]] || return 0
    [[ "$AURGEN_CONFIG_FILE" == "$default" || "$AURGEN_CONFIG_FILE" -ef "$default" ]] && return 0
    listed=$(_aurgen_read_maintainer_lists "$default") || return 1
    while IFS=$'\t' read -r key name; do
        [[ -z "$name" || -n "${_default_maintainer[$name]:-}" ]] || _default_maintainer[$name]="default:$key"
    done <<<"$listed"
}

# Print the package.local_sources and aur_integration.extra_files entries of <config>, one
# "<key><TAB><name>" line each, checked by the same rules as a full load. Every other
# section and key is skipped. Runs in a subshell, so no PKG_* or AUR_* setting changes.
# Usage: _aurgen_read_maintainer_lists <config>
_aurgen_read_maintainer_lists() (
    local config="$1" lib_dir line section="" key="" value name
    local -a extra=()
    if ! declare -F _pkg_set_inline >/dev/null 2>&1 || ! declare -F _aur_parse_extra_files >/dev/null 2>&1; then
        lib_dir="${LIB_INSTALL_DIR:-}"
        if [[ -z "$lib_dir" || ! -f "$lib_dir/config.sh" || ! -f "$lib_dir/aur-integration.sh" ]]; then
            lib_dir="$(dirname -- "${BASH_SOURCE[0]}")"
        fi
        # shellcheck disable=SC1091
        . "$lib_dir/config.sh" || exit 1
        # shellcheck disable=SC1091
        . "$lib_dir/aur-integration.sh" || exit 1
    fi
    local LC_ALL=C
    if [[ ! -r "$config" ]]; then
        err "[config] Configuration file is not readable: $config"
        exit 1
    fi
    PKG_LOCAL_SOURCES=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        line="$(_yaml_strip_comment "$line")"
        [[ -z "${line//[[:space:]]}" ]] && continue
        if [[ "$line" != [[:space:]]* ]]; then
            section=""
            key=""
            [[ "$line" =~ ^([a-zA-Z_][a-zA-Z0-9_]*):[[:space:]]*$ ]] && section="${BASH_REMATCH[1]}"
            continue
        fi
        [[ "$section" == package || "$section" == aur_integration ]] || continue
        # A block-list item belongs to the last key header.
        if [[ "$line" =~ ^[[:space:]]*-[[:space:]]*(.*)$ ]]; then
            value="$(_yaml_trim "$(_yaml_unquote "$(_yaml_trim "${BASH_REMATCH[1]}")")")"
            [[ -n "$value" ]] || continue
            case "$section:$key" in
                package:local_sources) _pkg_add local_sources "$value" || exit 1 ;;
                aur_integration:extra_files)
                    _aur_parse_extra_files "$value" || exit 1
                    extra+=("${AUR_EXTRA_FILES[@]+"${AUR_EXTRA_FILES[@]}"}")
                    ;;
            esac
            continue
        fi
        if [[ ! "$line" =~ ^[[:space:]]+([^:]+):[[:space:]]*(.*)$ ]]; then
            key=""
            continue
        fi
        key="$(_yaml_trim "${BASH_REMATCH[1]}")"
        value="$(_yaml_trim "${BASH_REMATCH[2]}")"
        case "$section:$key" in
            package:local_sources) _pkg_set_inline local_sources "$value" || exit 1 ;;
            aur_integration:extra_files)
                value="$(_yaml_trim "$(_yaml_unquote "$value")")"
                [[ -n "$value" ]] || continue
                _aur_parse_extra_files "$value" || exit 1
                extra+=("${AUR_EXTRA_FILES[@]+"${AUR_EXTRA_FILES[@]}"}")
                ;;
        esac
    done < "$config" || exit 1
    for name in "${PKG_LOCAL_SOURCES[@]+"${PKG_LOCAL_SOURCES[@]}"}"; do
        printf 'package.local_sources\t%s\n' "$name"
    done
    for name in "${extra[@]+"${extra[@]}"}"; do
        printf 'aur_integration.extra_files\t%s\n' "$name"
    done
)

# Add to the named maintainer set every file directly in <dir> that a configured
# maintainer symlink passes through: each intermediate link and the final target.
# Removing or replacing any of them would leave the configured entry dangling or changed,
# and nothing backs them up. The walk is bounded, so a symlink cycle cannot hang it; a
# broken or external link simply ends it, and later validation still reports the entry.
# Usage: _aurgen_protect_symlink_chains <dir> <assoc name>
# shellcheck disable=SC2004 # _chain_maintainer names an associative array; keys are file names
_aurgen_protect_symlink_chains() {
    local dir="$1" physical name path link parent base hops
    local -n _chain_maintainer="$2"
    local -a names=("${!_chain_maintainer[@]}")
    physical=$(realpath -e -- "$dir" 2>/dev/null) || return 0
    for name in "${names[@]+"${names[@]}"}"; do
        path="$dir/$name"
        for (( hops = 0; hops < 40; hops++ )); do
            [[ -L "$path" ]] || break
            link=$(readlink -- "$path") || break
            # A relative target resolves against the physical directory holding the link.
            parent=$(realpath -e -- "${path%/*}" 2>/dev/null) || break
            [[ "$link" == /* ]] || link="${parent%/}/$link"
            path="$link"
            base="${path##*/}"
            [[ -n "$base" && "$base" != . && "$base" != .. ]] || break
            parent=$(realpath -e -- "${path%/*}" 2>/dev/null) || break
            if [[ "$parent" == "$physical" && -z "${_chain_maintainer[$base]:-}" ]]; then
                _chain_maintainer[$base]="symlink:$name"
            fi
        done
    done
}

# Refuse a release whose tarball name, or a detached signature name aurgen writes for
# it (.sig or .asc), is a file aurgen_protected_maintainer_files keeps in <dir>: cleanup
# and failure recovery keep that file, so writing the release artifact into <dir> would
# overwrite it for good.
# Usage: aurgen_check_release_collisions <mode> <dir> <tarball name> [loaded]
aurgen_check_release_collisions() {
    local mode="$1" dir="$2" tarball="$3" name why
    local -A maintainer=()
    aurgen_protected_maintainer_files "$dir" maintainer "[$mode]" "refusing to write release files" "${4:-}" || return 1
    for name in "$tarball" "$tarball.sig" "$tarball.asc"; do
        why="${maintainer[$name]:-}"
        case "$why" in
            '') continue ;;
            default:*)
                err "[$mode] $name is listed in ${why#default:} of $AUR_DIR/aurgen.install.yaml, which keeps it in aur/ under any config, but aurgen writes a release file of that name; rename the file in aur/ and that ${why#default:} entry."
                ;;
            symlink:*)
                err "[$mode] $name is a file the maintainer symlink $dir/${why#symlink:} resolves through, but aurgen writes a release file of that name; rename the file in aur/ and repoint the link."
                ;;
            *)
                err "[$mode] $name is listed in $why, but aurgen writes a release file of that name; rename the file in aur/ and its $why entry."
                ;;
        esac
        return 1
    done
}

# Print the directory <template> expects its tarball to unpack into, or nothing for a flat
# tarball. Archive, signed-tag and some hand-written functions cd into $srcdir/<dir>, or into the
# relative $pkgname-$pkgver, which a flat tarball leaves missing. local and aur mode both take
# their layout from here.
# Usage: aurgen_template_source_dir <template>
aurgen_template_source_dir() {
    local template="$1" cd_line="" source_dir="" stamped=0
    [[ -f "$template" ]] || return 0
    [[ ! -f "${template%/*}/.PKGBUILD.0.stamp" ]] || stamped=1
    # The package() of a generated (stamped) release template never changes directory, so its
    # tarball is flat: any cd there is a configured line that enters a project subdirectory.
    if (( stamped )) && [[ "${PKG_SOURCE:-release}" == release ]]; then
        return 0
    fi
    # A cd into the source root counts (its first component names the version or the
    # package); in a generated archive or signed-tag template the first one comes from
    # write_source_cd. Else the relative release cd of a hand-written template counts, then
    # build()'s own leading cd "$srcdir/<dir>"; a prepare() line such as cd "$srcdir/vendor"
    # does not.
    # shellcheck disable=SC2016 # $srcdir is the makepkg variable written by write_source_cd
    cd_line=$(grep -m1 -E '^[[:space:]]*cd[[:space:]]+"\$srcdir/([^"/]*pkgver[^"/]*|\$pkgname|\$\{pkgname\})(/[^"]*)?"' "$template" || true)
    if [[ -z "$cd_line" ]] && (( ! stamped )); then
        # makepkg starts each phase in $srcdir, so only the first cd of a phase, or the one after
        # a bare cd "$srcdir", is relative to it. git mode reads the same form (rel_cd_parts in
        # modes/git.sh). A match is printed in the "$srcdir/<dir>" form resolved below.
        cd_line=$(awk -v pkgname="$PKGNAME" '
            # Print the first component of a cd when it is the package name followed by $pkgver.
            function release_cd(line,    comp, base) {
                sub(/^[[:space:]]*cd[[:space:]]+/, "", line)
                gsub(/"/, "", line)
                comp = line
                sub(/[\/[:space:];&|()<>].*/, "", comp)
                base = comp
                if (!sub(/[-_]v?\$(pkgver|\{pkgver\})$/, "", base)) return 0
                # An unbraced $pkgname_ is another variable.
                if (base != pkgname && base != "${pkgname}" && (base != "$pkgname" || comp ~ /^\$pkgname_/)) return 0
                print "cd \"$srcdir/" comp "\""
                return 1
            }
            /^(prepare|build|check|package)\(\)/ {
                in_phase = 1
                one_line = ($0 ~ /\}[[:space:]]*$/)
                sub(/^[a-z]+\(\)[[:space:]]*\{?/, "")
            }
            /^\}/ { in_phase = 0 }
            !in_phase { next }
            /^[[:space:]]*cd([[:space:];&|]|$)/ &&
            !/^[[:space:]]*cd[[:space:]]+"?\$(srcdir|\{srcdir\})"?\/?"?[[:space:]]*([;&|#]|$)/ {
                if (release_cd($0)) exit
                in_phase = 0
            }
            one_line { in_phase = 0; one_line = 0 }
        ' "$template") || return 1
    fi
    if [[ -z "$cd_line" ]] && (( ! stamped )); then
        cd_line=$(awk '
            /^build\(\)/ { in_build = 1; next }
            in_build && /^}/ { exit }
            in_build && /^[[:space:]]*(#.*)?$/ { next }
            in_build && /^[[:space:]]*\{[[:space:]]*$/ { next }
            in_build {
                if ($0 ~ /^[[:space:]]*cd[[:space:]]+"\$srcdir\/[^"]+"/) print
                exit
            }
        ' "$template") || return 1
    fi
    [[ -n "$cd_line" ]] || return 0
    source_dir=${cd_line#*\"\$srcdir/}
    source_dir=${source_dir%%[\"/]*}
    source_dir=${source_dir//\$\{pkgver\}/$PKGVER}
    source_dir=${source_dir//\$pkgver/$PKGVER}
    source_dir=${source_dir//\$\{pkgname\}/$PKGNAME}
    source_dir=${source_dir//\$pkgname/$PKGNAME}
    # $srcdir itself and its parent are not directories a tarball may create.
    [[ "$source_dir" != . && "$source_dir" != .. ]] || return 0
    printf '%s\n' "$source_dir"
}

# Archive of one git ref: the published asset must be that ref, not the working tree.
# It is flat unless a source directory (aurgen_template_source_dir) is given to hold every member.
# Usage: aur_create_tarball <ref> <output> [source dir]
aur_create_tarball() {
    aurgen_write_artifact "$2" _aur_write_tarball "$1" "${3:-}"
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
    local mode="$1" selected="$2" scratch submodules file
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
    # An archive or signed-tag aur run only checks the selection; it builds no tarball from it.
    if [[ "$mode" == local || "${PKG_SOURCE:-release}" == release ]] &&
        declare -F pkg_recipe_kept_files >/dev/null 2>&1; then
        while IFS= read -r file; do
            log "[$mode] Keeping $file in the tarball because a recipe line names it; list it in package.exclude to drop it."
        done < <(pkg_recipe_kept_files "$submodules" < "$selected")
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
    local out="$1" ref="$2" prefix="${3:+$3/}"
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
        local -a archive_args=(--format=tar "$mtime")
        [[ -z "$prefix" ]] || archive_args+=("--prefix=$prefix")
        if [[ ! -s "$scratch/selected" ]]; then
            tar "$mtime" -cf - --files-from=/dev/null | gzip -n >| "$out"
            exit $?
        fi
        if _aur_paths_fit_argv "$scratch/selected" "$mtime" "$object_id"; then
            mapfile -t paths < "$scratch/selected"
            git --literal-pathspecs -C "$PROJECT_ROOT" archive "${archive_args[@]}" "$object_id" -- "${paths[@]}" | gzip -n >| "$out"
            exit $?
        fi
        priv="$scratch/gitdir"
        _aur_build_archive_exclusions "$object_id" "$scratch/selected" "$scratch" "$priv" excl_status obj_dir || exit 1
        if [[ "$excl_status" == none ]]; then
            git -C "$PROJECT_ROOT" archive "${archive_args[@]}" "$object_id" | gzip -n >| "$out"
            exit $?
        fi
        if [[ "$excl_status" == rules ]]; then
            (
                unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE
                GIT_OBJECT_DIRECTORY="$obj_dir" \
                    git -C "$PROJECT_ROOT" --bare --git-dir="$priv" archive "${archive_args[@]}" "$object_id"
            ) | gzip -n >| "$out"
            exit $?
        fi
        (
            unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE
            GIT_OBJECT_DIRECTORY="$obj_dir" \
                git -C "$PROJECT_ROOT" --bare --git-dir="$priv" archive "${archive_args[@]}" "$object_id"
        ) > "$scratch/archive" || exit 1
        # Fallback for exclusion rules exceeding Git's attributes line or file size limit.
        tar --quoting-style=literal -tf "$scratch/archive" |
            LC_ALL=C ARCHIVE_PREFIX="$prefix" awk 'FILENAME == "-" { drop[$0] = 1; next }
            {
                path = ENVIRON["ARCHIVE_PREFIX"] $0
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
