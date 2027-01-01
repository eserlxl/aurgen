#!/bin/bash
# Import a hand-written PKGBUILD into aurgen.install.yaml
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later

# This file is part of aurgen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

set -euo pipefail

# True when the config already has an uncommented package: section.
_import_has_package_section() {
    local config_file="$1"
    [[ -f "$config_file" ]] || return 1
    grep -q -E '^package:[[:space:]]*(#.*)?$' "$config_file"
}

# True when <aur_dir>/PKGBUILD is a hand-written recipe nobody has imported:
# the config has no package: section and aurgen has not generated from this
# directory yet. Every real generation leaves PKGBUILD.0 and its stamp beside
# the PKGBUILD, so either one marks the PKGBUILD as aurgen's own output.
_import_recipe_unimported() {
    local config_file="$1" aur_dir="$2"
    [[ -f "$aur_dir/PKGBUILD" ]] || return 1
    [[ ! -f "$aur_dir/PKGBUILD.0" && ! -f "$aur_dir/.PKGBUILD.0.stamp" ]] || return 1
    ! _import_has_package_section "$config_file"
}

# True when Git can restore <dir>/PKGBUILD and, when present, <dir>/.SRCINFO:
# each is tracked and matches the committed version. git diff succeeds for an
# untracked file, so ls-files must vouch for it first. An entry marked
# assume-unchanged or skip-worktree (tag other than H) hides its local edits
# from git diff, so it never counts as restorable; the flags stay untouched.
# A clean filter can drop local bytes before git diff compares them, so the
# unfiltered file on disk (a symlink's target text) must also hash to the
# committed blob. Read-only queries; outside a work tree the recipe is
# unrecoverable.
_import_recipe_in_git() {
    local dir="$1"
    local -a files=(PKGBUILD)
    [[ ! -e "$dir/.SRCINFO" && ! -L "$dir/.SRCINFO" ]] || files+=(.SRCINFO)
    _import_files_in_git "$dir" "${files[@]}"
}

_import_files_in_git() {
    local dir="$1" file entry blob have
    local -x GIT_LITERAL_PATHSPECS=1
    shift
    for file in "$@"; do
        entry=$(GIT_OPTIONAL_LOCKS=0 git -C "$dir" ls-files -v --error-unmatch -- "$file" 2>/dev/null) || return 1
        [[ "$entry" == "H $file" ]] || return 1
        GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --quiet --no-ext-diff --no-textconv HEAD -- "$file" >/dev/null 2>&1 || return 1
        blob=$(git -C "$dir" rev-parse -q --verify "HEAD:./$file" 2>/dev/null) || return 1
        if [[ -L "$dir/$file" ]]; then
            have=$(readlink -- "$dir/$file" && printf x) || return 1
            have=$(printf '%s' "${have%$'\n'x}" | git -C "$dir" hash-object --no-filters --stdin 2>/dev/null) || return 1
        else
            [[ -f "$dir/$file" ]] || return 1
            have=$(git -C "$dir" hash-object --no-filters -- "$file" 2>/dev/null) || return 1
        fi
        [[ -n "$blob" && "$have" == "$blob" ]] || return 1
    done
}

# Print, NUL-delimited, the paths of the NUL-delimited list file $2 that lie
# outside .git and whose directory is that same directory on disk under $1.
# A tracked directory replaced by a symlink would otherwise pull whatever tree
# the link names into the snapshot.
_import_physical_paths() {
    perl -MCwd=abs_path -e '
        my ($root, $list) = @ARGV;
        my $real = abs_path($root);
        defined $real or exit 1;
        open(my $in, "<", $list) or exit 1;
        local $/ = "\0";
        my %same;
        while (my $rel = <$in>) {
            chomp $rel;
            next if $rel eq "" || "/$rel/" =~ m{/\.git/};
            if ($rel =~ m{\A(.*)/}s) {
                my $dir = $1;
                unless (exists $same{$dir}) {
                    my $path = abs_path("$root/$dir");
                    $same{$dir} = (defined $path && $path eq "$real/$dir") ? 1 : 0;
                }
                next unless $same{$dir};
            }
            print "$rel\0";
        }
        close($in) or exit 1;
    ' "$1" "$2"
}

# Snapshot the files Git tracks under $1, including those of initialized
# submodules, into the new directory $2. Untracked and ignored files, every
# .git and anything reached through a redirected directory stay out, so
# private files never reach the sandbox. Files are hard-linked where the
# filesystem allows it (_import_snapshot_dir puts $2 on the checkout's), so a
# big checkout is not copied; the sandbox binds the snapshot read-only, and
# later writes replace a file instead of writing through it. Returns 1 when the tracked files cannot be
# listed (no Git, not a checkout) and 2 when the snapshot itself fails.
_import_tracked_snapshot() {
    local LC_ALL=C
    local root="$1" snap="$2" path
    local -a files=()
    command -v git >/dev/null 2>&1 || return 1
    mkdir -p -- "$snap" || return 2
    git -C "$root" ls-files -z --recurse-submodules > "$snap.list" 2>/dev/null || return 1
    _import_physical_paths "$root" "$snap.list" > "$snap.keep" || return 2
    while IFS= read -r -d '' path; do
        if [[ -L "$root/$path" || -f "$root/$path" ]]; then
            files+=("$path")
        elif [[ -d "$root/$path" ]]; then
            # A submodule that is not checked out keeps its empty directory.
            mkdir -p -- "$snap/$path" || return 2
        fi
    done < "$snap.keep"
    (( ${#files[@]} )) || return 0
    printf '%s\0' "${files[@]}" |
        (cd -- "$root" && xargs -0 cp -P -l --preserve=mode,timestamps --parents -t "$snap" -- 2>/dev/null) &&
        return 0
    # Linking fails across filesystems or on files the user does not own.
    # Copy instead, replacing any link the first pass made.
    printf '%s\0' "${files[@]}" |
        (cd -- "$root" && xargs -0 cp -P --remove-destination --preserve=mode,timestamps --parents -t "$snap" --) ||
        return 2
}

# Remove the directories matching the name pattern $2 in the directory $1
# that the user owns and that have not changed for a day: an import killed
# before its trap ran (SIGKILL, OOM, power loss) leaves its snapshot there.
# Symlinks are never followed, neither as entries nor inside them.
_import_sweep_snapshots() {
    [[ -d "$1" ]] || return 0
    find "$1" -mindepth 1 -maxdepth 1 -type d -name "$2" -uid "$EUID" -mmin +1440 \
        -exec rm -rf -- {} + 2>/dev/null || :
}

# Print a new private directory on the filesystem of the checkout $1 to hold
# its snapshot, so the tracked files can be hard-linked rather than copied:
# under the XDG cache when that shares the checkout's device, else in the
# checkout's own Git directory, whose unknown entries Git never lists. Prints
# nothing when the scratch directory $2 already shares the device or no such
# place is writable; the snapshot then goes to $2 as before. Stale snapshots
# in both places are swept first. Devices are compared through symlinks, as
# a symlinked cache directory puts the new directory on its target's device.
_import_snapshot_dir() {
    local root="$1" scratch="$2" dev cache probe gitdir dir
    cache="${XDG_CACHE_HOME:-}"
    [[ "$cache" == /* ]] || cache="${HOME:+$HOME/.cache}"
    gitdir="$(git -C "$root" rev-parse --absolute-git-dir 2>/dev/null)" || gitdir=""
    [[ "$cache" != /* ]] || _import_sweep_snapshots "$cache/aurgen" 'import-snapshot.*'
    [[ -z "$gitdir" ]] || _import_sweep_snapshots "$gitdir" 'aurgen-import-snapshot.*'
    dev="$(stat -L -c %d -- "$root")" || return 0
    [[ "$(stat -L -c %d -- "$scratch")" != "$dev" ]] || return 0
    if [[ "$cache" == /* ]]; then
        # Compare the nearest existing ancestor; a new directory lands on it.
        probe="$cache"
        until [[ -e "$probe" ]]; do probe="$(dirname -- "$probe")"; done
        if [[ "$(stat -L -c %d -- "$probe")" == "$dev" ]] &&
            mkdir -p -- "$cache/aurgen" 2>/dev/null &&
            dir="$(mktemp -d "$cache/aurgen/import-snapshot.XXXXXX" 2>/dev/null)"; then
            # A symlink below the probe can still lead to another device.
            if [[ "$(stat -c %d -- "$dir")" == "$dev" ]]; then
                printf '%s\n' "$dir"
                return 0
            fi
            rmdir -- "$dir" 2>/dev/null
        fi
    fi
    [[ -n "$gitdir" && -d "$gitdir" && "$(stat -L -c %d -- "$gitdir")" == "$dev" ]] || return 0
    mktemp -d "$gitdir/aurgen-import-snapshot.XXXXXX" 2>/dev/null || :
}

# Give the sandbox read-only Git metadata for the checkout whose root is $1
# and whose tracked files the sandbox sees in the snapshot directory $3.
# A private gitdir built in the host directory $2 (the snapshot's directory on
# the checkout's filesystem when the scratch lies elsewhere, so the pack does
# not fill a small tmpfs) holds HEAD (attached or detached), that branch, the
# tags, the staged index, a credential-free
# remote.origin.url, core.abbrev, core.filemode and the active submodules.
# Its object store is a pack of only what HEAD, the tags and the index reach,
# so objects of other branches, stashes and unreachable ones stay out; shallow
# is a read-only mount of the repository's own. Host config, hooks, logs,
# FETCH_HEAD, other branches and worktrees stay out.
# Appends bwrap mounts to the caller's git_mounts and the checkout to safe_dirs.
# $4 marks a submodule of an approved checkout: its reads carry that approval.
_import_git_view() {
    local LC_ALL=C
    local top="$1" scratch="$2" snap="$3" nested="${4:-}"
    local out view slot dest index shallow format ref head value item path name
    local -a git=(env GIT_NO_LAZY_FETCH=1 git -C "$top") lines=() mounts=() specs=() viewgit=() snapgit=() piped=()
    local -A names=() matched=() dirty=()
    # A partial clone must not fetch missing objects from its promisor remote
    # into the checkout's objects: a missing one stays out of the view.
    [[ -n "$nested" ]] && git=(env GIT_NO_LAZY_FETCH=1 git -c "safe.directory=$top" -C "$top")
    [[ -e "$top/.git" && ! -L "$top/.git" ]] || return 1
    out="$("${git[@]}" rev-parse --path-format=absolute --show-toplevel --git-dir \
        --git-path objects --git-path index --git-path shallow --show-object-format 2>/dev/null)" || return 1
    mapfile -t lines <<< "$out"
    (( ${#lines[@]} == 6 )) && [[ "${lines[0]}" == "$top" && -d "${lines[2]}" ]] || return 1
    index="${lines[3]}" shallow="${lines[4]}" format="${lines[5]}"

    # A view that fails leaves its slot, and its scratch files, to the next
    # submodule. The CLI runs with noclobber, so write slot files with >|.
    slot="${#safe_dirs[@]}"
    view="$scratch/git-$slot"
    rm -rf -- "$view"
    mkdir -p -- "$view/objects" "$view/refs/heads" "$view/refs/tags" || return 1
    ref="$("${git[@]}" symbolic-ref -q HEAD)" || ref=""
    head="$("${git[@]}" rev-parse -q --verify 'HEAD^{commit}')" || head=""
    if [[ -n "$ref" ]]; then
        printf 'ref: %s\n' "$ref" > "$view/HEAD" || return 1
    else
        [[ -n "$head" ]] || return 1
        printf '%s\n' "$head" > "$view/HEAD" || return 1
    fi
    {
        if [[ -n "$ref" && -n "$head" ]]; then
            printf '%s %s\n' "$head" "$ref"
        fi
        "${git[@]}" for-each-ref --format='%(objectname) %(refname)' refs/tags/
    } > "$view/packed-refs" || return 1

    git config -f "$view/config" core.repositoryformatversion 1 || return 1
    git config -f "$view/config" core.bare false || return 1
    git config -f "$view/config" extensions.objectformat "$format" || return 1
    if value="$("${git[@]}" config --get core.abbrev)"; then
        git config -f "$view/config" core.abbrev "$value" || return 1
    fi
    if value="$(_import_origin_url "${git[@]}")"; then
        git config -f "$view/config" remote.origin.url "$value" || return 1
    fi
    value="$("${git[@]}" config --type=bool --get core.filemode)" || value=true
    git config -f "$view/config" core.filemode "$value" || return 1
    viewgit=(env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_INDEX_FILE="$view/index"
        git --git-dir="$view")

    # Pack what HEAD, the tags and the staged blobs reach into the view's own
    # object store. pack-objects reads through alternates and stops at a
    # shallow boundary; it streams the pack and index-pack writes it inside
    # the view, so nothing is written beside the checkout's objects, which can
    # lie on another filesystem. Objects a partial clone lacks are skipped,
    # never fetched. A failed pack step names itself before the caller drops
    # the view.
    out="$scratch/tips-$slot"
    {
        [[ -z "$head" ]] || printf '%s\n' "$head"
        "${git[@]}" for-each-ref --format='%(objectname)' refs/tags/
        if [[ -f "$index" ]]; then
            "${git[@]}" ls-files --stage | awk '$1 != "160000" { print $2 }'
        fi
    } | sort -u | "${git[@]}" cat-file --batch-check | awk '$2 != "missing" { print $1 }' >| "$out" || return 1
    if [[ -s "$out" ]]; then
        piped=(0 0)
        "${git[@]}" pack-objects --revs --stdout -q --missing=allow-any < "$out" |
            "${viewgit[@]}" index-pack --stdin >/dev/null || piped=("${PIPESTATUS[@]}")
        if (( piped[0] || piped[1] )); then
            # An index-pack that stops early leaves pack-objects a broken pipe
            # (SIGPIPE, 141); a pack-objects that dies leaves index-pack a
            # truncated stream, so index-pack fails too and is not to blame.
            value="index-pack"
            (( piped[0] == 0 || piped[0] == 141 )) || value="pack-objects"
            printf '[config] The pack step of the Git view for %s failed (%s); the recipe runs without Git metadata\n' \
                "$top" "$value" >&2
            return 1
        fi
    fi

    # The sandbox sees the snapshot, not the checkout. Index the tracked
    # entries, staged ones included, against the snapshot's files with only the
    # configuration the sandbox has. A path that is clean in the checkout but
    # differs in the snapshot (a Git LFS or core.autocrlf filter, the host's
    # core.filemode) stays clean for git describe --dirty and git status.
    snapgit=("${viewgit[@]}" --work-tree="$snap")
    if [[ -f "$index" ]]; then
        "${git[@]}" ls-files --stage -z | "${snapgit[@]}" update-index -z --index-info || return 1
        "${snapgit[@]}" update-index -q --refresh >/dev/null 2>&1 || :
        # A file that only looks changed in the checkout (a ctime the
        # snapshot's hard link moved, a racily smudged entry) is not dirty:
        # compare contents through a refresh of a scratch copy of the index, so
        # the real index is never written. Plumbing keeps the user's diff.*
        # settings (diff.ignoreSubmodules, diff.orderFile) out of the check.
        # diff-files runs git status in each populated submodule whose HEAD
        # matches its gitlink; --no-optional-locks keeps that status from
        # refreshing and rewriting the submodule's own index, whose entries
        # the snapshot's hard links have just made stale.
        out="$scratch/dirty-$slot"
        value="$scratch/index-$slot"
        cp -- "$index" "$value" || return 1
        GIT_INDEX_FILE="$value" "${git[@]}" -c core.safecrlf=false -c core.splitIndex=false \
            update-index -q --refresh >/dev/null 2>&1 || :
        GIT_INDEX_FILE="$value" "${git[@]}" --no-optional-locks diff-files --name-only -z >| "$out" ||
            { rm -f -- "$value"; return 1; }
        rm -f -- "$value"
        while IFS= read -r -d '' path; do
            dirty["$path"]=1
        done < "$out"
        "${snapgit[@]}" diff-files --name-only -z >| "$out" || return 1
        while IFS= read -r -d '' path; do
            [[ -n "${dirty[$path]:-}" ]] || printf '%s\0' "$path"
        done < "$out" | "${snapgit[@]}" update-index -z --assume-unchanged --stdin || return 1
    fi

    if [[ -d "$top/.git" ]]; then
        dest="$top/.git"
        mkdir -p -- "$snap/.git" || return 1
    else
        # A linked worktree or submodule names its gitdir in a .git file.
        dest="/run/aurgen-git/$slot"
        printf 'gitdir: %s\n' "$dest" >| "$scratch/gitfile-$slot" || return 1
        : > "$snap/.git" || return 1
    fi
    mounts=(--ro-bind "$view" "$dest")
    if [[ -f "$shallow" ]]; then
        : > "$view/shallow" || return 1
        mounts+=(--ro-bind "$shallow" "$dest/shallow")
    fi
    [[ "$dest" == "$top/.git" ]] || mounts+=(--ro-bind "$scratch/gitfile-$slot" "$top/.git")
    git_mounts+=("${mounts[@]}")
    safe_dirs+=("$top")

    # Each active, checked-out submodule gets a view of its own, in the same
    # order of precedence Git uses: submodule.<name>.active, then the
    # submodule.active pathspecs, then submodule.<name>.url.
    [[ -f "$top/.gitmodules" ]] || return 0
    while IFS= read -r -d '' item; do
        value="${item%%$'\n'*}"
        value="${value#submodule.}"
        names["${item#*$'\n'}"]="${value%.path}"
    done < <(git config -f "$top/.gitmodules" -z --get-regexp '^submodule\..*\.path$')
    (( ${#names[@]} )) || return 0
    out="$("${git[@]}" config --get-all submodule.active)" && mapfile -t specs <<< "$out"
    if (( ${#specs[@]} )); then
        while IFS= read -r -d '' path; do
            matched["$path"]=1
        done < <("${git[@]}" ls-files -z -- "${specs[@]}")
    fi
    while IFS= read -r -d '' item; do
        [[ "$item" == 160000\ * ]] || continue
        path="${item#*$'\t'}"
        name="${names[$path]:-}"
        [[ -n "$name" ]] || continue
        if ! value="$("${git[@]}" config --type=bool --get "submodule.$name.active")"; then
            if (( ${#specs[@]} )); then
                value="${matched[$path]:+true}"
            elif "${git[@]}" config --get "submodule.$name.url" >/dev/null; then
                value=true
            fi
        fi
        [[ "$value" == true ]] || continue
        [[ -d "$snap/$path" ]] || continue
        if _import_git_view "$top/$path" "$scratch" "$snap/$path" 1; then
            git config -f "$view/config" "submodule.$name.active" true || return 1
        fi
    done < <("${git[@]}" ls-files -s -z)
}

# Evaluate top-level metadata with only the system tools and read-only inputs.
# It runs in a subshell whose traps remove the scratch and snapshot
# directories however the import ends.
_import_source_pkgbuild() (
    local pkgbuild recipe_dir project_root workdir script scratch="" snapdir="" snapshot="" i status=0 snap_status=0
    trap '[[ -z "$scratch$snapdir" ]] || rm -rf -- ${scratch:+"$scratch"} ${snapdir:+"$snapdir"}' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    recipe_dir="$(realpath -e -- "$(dirname -- "$1")")" || return 1
    project_root="$(realpath -e -- "${PROJECT_ROOT:-$recipe_dir}")" || return 1
    local -a inputs=(--ro-bind "$project_root" "$project_root")
    local -a git_mounts=() safe_dirs=() git_env=()
    pkgbuild="$(realpath -s -- "$1")" || return 1
    workdir="$(pwd -P)" || return 1
    [[ "$workdir" == "$project_root"/* ]] || workdir="$project_root"
    scratch="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-import-git.XXXXXX")" || return 1
    # In a Git checkout the recipe reads a read-only snapshot of the tracked
    # files. A tree outside Git has no such list and stays readable as is.
    # The snapshot lies on the checkout's filesystem when the scratch does not.
    snapdir="$(_import_snapshot_dir "$project_root" "$scratch")"
    _import_tracked_snapshot "$project_root" "${snapdir:-$scratch}/tree" || snap_status=$?
    if (( snap_status == 0 )); then
        snapshot="${snapdir:-$scratch}/tree"
        inputs=(--ro-bind "$snapshot" "$project_root")
    elif (( snap_status == 2 )); then
        printf '[config] Cannot snapshot the tracked files of %s\n' "$project_root" >&2
        return 1
    elif [[ -e "$project_root/.git" || -L "$project_root/.git" ]]; then
        printf '[config] Cannot list the files Git tracks in %s\n' "$project_root" >&2
        return 1
    fi
    # In-project recipes are read from the tree, also before they are tracked.
    # Only an explicitly named external recipe gets a separate file mount.
    if [[ "$pkgbuild" == "$project_root"/* ]]; then
        pkgbuild="${recipe_dir%/}/${1##*/}"
        if [[ -n "$snapshot" ]] && ! {
            mkdir -p -- "$snapshot${recipe_dir#"$project_root"}" "$snapshot${workdir#"$project_root"}" &&
                cp --remove-destination -- "$pkgbuild" "$snapshot${pkgbuild#"$project_root"}"
        }; then
            return 1
        fi
    else
        inputs+=(--ro-bind "$1" "$pkgbuild")
        if [[ -n "$snapshot" ]]; then
            mkdir -p -- "$snapshot${workdir#"$project_root"}" || return 1
        fi
    fi

    script=$(cat <<'EOF'
set -euo pipefail
# /tmp is private to this invocation, including when the project lives under /tmp.
HOME=$(mktemp -d)
export HOME
# shellcheck disable=SC1090
source "$1"
# The sandbox starts with no functions. Take the inventory before defining
# the extractors, even if a recipe uses one of their names for a helper.
builtin mapfile -t _import_functions < <(builtin compgen -A function)
b64() { builtin printf '%s' "$1" | builtin command base64 -w0; }
emit_s() { builtin printf 's %s %s\n' "$1" "$(b64 "$2")"; }
emit_array() {
    builtin local name="$1" decl item
    decl="$(builtin declare -p "$name" 2>/dev/null)" || return 0
    if [[ "$decl" != "declare -a"* ]]; then
        case "$name" in
            source) ;;
            # A scalar such as source_url can be an ordinary recipe variable.
            source_*) [[ " ${arch[*]-} " == *" ${name#source_} "* ]] || return 0 ;;
            *) emit_s "$name" "${!name}"; return 0 ;;
        esac
    fi
    builtin local -n ref="$name"
    for item in "${ref[@]}"; do
        builtin printf 'a %s %s\n' "$name" "$(b64 "$item")"
    done
}
_import_names=("${pkgname[@]}")
builtin mapfile -t _import_package_fns < <(builtin compgen -A function package_)
if (( ${#_import_names[@]} > 1 || ${#_import_package_fns[@]} )); then
    IFS=' '
    _import_details=("pkgname=(${_import_names[*]})" "${_import_package_fns[@]}")
    emit_s split_packages "${_import_details[*]}"
    exit 0
fi
[[ -n "${_import_names[0]:-}" ]] && emit_s pkgname "${_import_names[0]}"
[[ -n "${pkgver:-}" ]] && emit_s pkgver "$pkgver"
[[ -n "${pkgdesc:-}" ]] && emit_s pkgdesc "$pkgdesc"
[[ -n "${url:-}" ]] && emit_s url "$url"
[[ -n "${epoch:-}" ]] && emit_s epoch "$epoch"
[[ -n "${install:-}" ]] && emit_s install "$install"
emit_array arch
emit_array license
emit_array depends
emit_array optdepends
emit_array makedepends
emit_array checkdepends
emit_array conflicts
emit_array groups
emit_array provides
emit_array replaces
emit_array options
emit_array backup
emit_array validpgpkeys
emit_array source
for _import_var in "${!source_@}"; do
    emit_array "$_import_var"
done
# Generation writes no per-architecture metadata arrays; report them so the
# import can stop instead of dropping them. Only the recipe's arch entries count.
for _import_arch in "${arch[@]-}"; do
    [[ -n "$_import_arch" ]] || continue
    for _import_var in depends makedepends checkdepends optdepends conflicts provides replaces; do
        _import_var="${_import_var}_$_import_arch"
        if builtin declare -p "$_import_var" >/dev/null 2>&1; then
            builtin printf 'a arch_fields %s\n' "$(b64 "$_import_var")"
        fi
    done
done
for _import_fn in "${_import_functions[@]}"; do
    case "$_import_fn" in
        build|check|package|prepare) emit_s "${_import_fn}_fn" "$(builtin declare -f -- "$_import_fn")" ;;
        *) builtin printf 'a helpers %s\n' "$(b64 "$_import_fn")" ;;
    esac
done
EOF
)
    # Recipes may describe the checkout with Git. A linked worktree's gitdir
    # lies outside the project, so give every checkout a private view instead.
    # Its pack can be as big as the history, so it goes beside the snapshot.
    if [[ -n "$snapshot" ]] && ! _import_git_view "$project_root" "${snapdir:-$scratch}" "$snapshot"; then
        git_mounts=()
        safe_dirs=()
    fi
    # The host accepted these checkouts. Inside the sandbox their owner may
    # map to nobody, so carry that approval as command-line safe.directory.
    for i in "${!safe_dirs[@]}"; do
        git_env+=(--setenv "GIT_CONFIG_KEY_$i" safe.directory --setenv "GIT_CONFIG_VALUE_$i" "${safe_dirs[i]}")
    done
    (( ${#safe_dirs[@]} == 0 )) || git_env+=(--setenv GIT_CONFIG_COUNT "${#safe_dirs[@]}")
    # makepkg defines CARCH. A top-level $CARCH must be set under set -u.
    bwrap --unshare-all --new-session --die-with-parent --clearenv \
        --ro-bind /usr /usr --ro-bind /bin /bin --ro-bind /lib /lib --ro-bind-try /lib64 /lib64 \
        --dev /dev --proc /proc --tmpfs /tmp "${inputs[@]}" "${git_mounts[@]}" --chdir "$workdir" \
        --setenv PATH /usr/bin:/bin --setenv CARCH "$(uname -m)" "${git_env[@]}" \
        -- /bin/bash --noprofile --norc -c "$script" _ "$pkgbuild" </dev/null || status=$?
    return "$status"
)

# Non-comment body lines of a sourced function. declare -f appends ";" to every
# command but the last in a list, and the function's own "}" is the last "}" line.
_import_fn_lines() {
    local fn_text="$1"
    local line started=0 trimmed i last=-1
    local -a body=()
    while IFS= read -r line; do
        if [[ "$started" -eq 0 ]]; then
            [[ "$line" == *'{'* ]] && started=1
            continue
        fi
        trimmed="$(_yaml_trim "$line")"
        [[ "$trimmed" == *';' && ( "$trimmed" != *';;' || "$trimmed" == *'\;;' ) ]] && trimmed="${trimmed%;}"
        trimmed="$(_yaml_trim "$trimmed")"
        [[ -z "$trimmed" || "$trimmed" == '#'* ]] && continue
        body+=("$trimmed")
    done <<< "$fn_text"
    for i in "${!body[@]}"; do
        [[ "${body[$i]}" == '}' ]] && last="$i"
    done
    for i in "${!body[@]}"; do
        [[ "$i" == "$last" ]] && continue
        printf '%s\n' "${body[$i]}"
    done
}

# Parse a standalone cd, preserving the target's quoting for retained commands.
# shellcheck disable=SC2034 # cd_quote is an output nameref
_import_cd_target() {
    local LC_ALL=C
    local line="$1" target
    local -n cd_path="$2" cd_quote="$3"
    [[ "$line" == cd[[:space:]]* ]] || return 1
    target="$(_yaml_trim "${line#cd}")"
    if [[ "$target" =~ ^(.*)[[:space:]]+\|\|[[:space:]]+(return|exit)([[:space:]]+[0-9]+)?[[:space:]]*$ ]]; then
        target="$(_yaml_trim "${BASH_REMATCH[1]}")"
    fi
    if [[ "$target" == --[[:space:]]* ]]; then
        target="$(_yaml_trim "${target#--}")"
    fi
    if [[ "$target" =~ ^\"[^\"]*\"$ ]]; then
        cd_quote='"'
        cd_path="${target:1:$((${#target} - 2))}"
    elif [[ "$target" =~ ^[^[:space:]\"\'\&\|\;]+$ ]]; then
        cd_quote=""
        cd_path="$target"
    else
        return 1
    fi
    while [[ "$cd_path" == */ ]]; do
        cd_path="${cd_path%/}"
    done
}

# A cd target is the source root only when it is $srcdir or $srcdir/<one
# component>, quoted or written as ${srcdir}. A deeper target is a subdirectory
# of that root. Prints "root", "sub <relative cd target>", or "other".
# shellcheck disable=SC2016 # literal $srcdir as written in the PKGBUILD
_import_cd_place() {
    local quote="" inner="" prefix tail rel
    _import_cd_target "$1" inner quote || { printf 'other\n'; return 0; }
    if [[ "$inner" == '$srcdir' || "$inner" == '$srcdir/'* ]]; then
        prefix='$srcdir'
    elif [[ "$inner" == '${srcdir}' || "$inner" == '${srcdir}/'* ]]; then
        prefix='${srcdir}'
    else
        printf 'other\n'
        return 0
    fi
    if [[ "$inner" == "$prefix" ]]; then
        printf 'root\n'
        return 0
    fi
    tail="${inner#"$prefix"/}"
    if [[ "/$tail/" == */./* || "/$tail/" == */../* ]]; then
        printf 'other\n'
        return 0
    fi
    if [[ -n "$tail" && "$tail" != */* ]]; then
        printf 'root\n'
        return 0
    fi
    rel="${tail#*/}"
    if [[ -z "${tail%%/*}" || -z "$rel" ]]; then
        printf 'other\n'
        return 0
    fi
    if [[ -n "$quote" ]]; then
        printf 'sub %s%s%s\n' "$quote" "$rel" "$quote"
    else
        printf 'sub %s\n' "$rel"
    fi
}

# makepkg starts each phase in $srcdir, so a first cd to one relative component, such as
# cd "$pkgname-$pkgver", enters $srcdir/<component>. Prints such a line in that form and
# any other line unchanged. Call it only for the first cd of a phase.
# shellcheck disable=SC2016 # literal $srcdir as written in the PKGBUILD
_import_first_cd_line() {
    local quote="" inner=""
    if _import_cd_target "$1" inner quote; then
        case "$inner" in
            ''|*/*|..*|'$srcdir'*|'${srcdir}'*) ;;
            *) printf 'cd %s$srcdir/%s%s\n' "$quote" "$inner" "$quote"; return 0 ;;
        esac
    fi
    printf '%s\n' "$1"
}

# 0 when a directory name under $srcdir is the package's own source tree: it names pkgver or
# pkgname, or is the literal package name alone or with a version (demo, demo-1.0; demo for
# demo-git). pkg_name is config_import's local, read through dynamic scope.
_import_root_component() {
    local comp="$1" base="${pkg_name:-}"
    [[ "$comp" == *pkgver* || "$comp" == *pkgname* ]] && return 0
    [[ -n "$base" ]] || return 1
    # A -git package's source tree is named after the repository, without -git.
    base="${base%-git}"
    [[ "$comp" == "$base" || "$comp" == "$base"-[0-9]* || "$comp" == "${pkg_name}" ]]
}

# _import_cd_place, but a cd into another tree under $srcdir ($srcdir/vendor) is "other":
# dropping it as the source-root cd would run the next commands in the wrong directory.
_import_named_cd_place() {
    local LC_ALL=C
    local line="$1" place comp
    place="$(_import_cd_place "$line")"
    case "$place" in
        root|sub[[:space:]]*) ;;
        *) printf '%s\n' "$place"; return 0 ;;
    esac
    comp="${line#cd}"
    comp="${comp//\"/}"
    comp="${comp#"${comp%%[![:space:]]*}"}"
    comp="${comp#--}"
    comp="${comp#"${comp%%[![:space:]]*}"}"
    comp="${comp#\$\{srcdir\}}"
    comp="${comp#\$srcdir}"
    comp="${comp#/}"
    comp="${comp%%[/[:space:]]*}"
    # $srcdir itself has no component and stays the root.
    if [[ -z "$comp" ]] || _import_root_component "$comp"; then
        printf '%s\n' "$place"
    else
        printf 'other\n'
    fi
}

# 0 when $1 is a make command with the target word install. `make install`
# followed by any words matches, as before. Otherwise install may sit among
# NAME=value assignments, which is the usual Arch order.
_import_is_make_install() {
    local LC_ALL=C
    local line="$1" tok saw_install=0
    local -a toks=()
    [[ "$line" == make || "$line" == make[[:space:]]* ]] || return 1
    if [[ "$line" == 'make install' || "$line" == 'make install '* ]]; then
        return 0
    fi
    read -ra toks <<< "$line"
    [[ "${toks[0]:-}" == make ]] || return 1
    if (( ${#toks[@]} > 1 )); then
        for tok in "${toks[@]:1}"; do
            if [[ "$tok" == install ]]; then
                saw_install=1
                continue
            fi
            [[ "$tok" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || return 1
        done
    fi
    [[ "$saw_install" -eq 1 ]]
}

# Read install_vars on either side of the install target. DESTDIR must expand to
# $pkgdir or $pkgdir/. Keep literal assignments that override PREFIX=/usr or set other variables.
# Only a source-root cd may precede make install. Later lines become post_package,
# except that a heredoc stops the import. Prints "V <var>" and "P <line>".
_import_package_tail() {
    local LC_ALL=C
    local line seen=0 has_make_install=0 tok value prefix=/usr place skipped_install=0 seen_cd=0
    local -a toks=() lines=()
    mapfile -t lines < <(_import_fn_lines "$1")
    if (( ${#lines[@]} == 0 )); then
        return 0
    fi
    for line in "${lines[@]}"; do
        if _import_is_make_install "$line"; then
            has_make_install=1
            break
        fi
    done
    if [[ "$has_make_install" -eq 0 ]]; then
        printf '[config] Cannot import %s: package() has no make install line\n' "$2" >&2
        return 1
    fi
    for line in "${lines[@]}"; do
        if [[ "$seen" -eq 0 ]]; then
            if _import_is_make_install "$line"; then
                seen=1
                skipped_install=0
                read -ra toks <<< "$line"
                if (( ${#toks[@]} > 1 )); then
                    for tok in "${toks[@]:1}"; do
                        if [[ "$skipped_install" -eq 0 && "$tok" == install ]]; then
                            skipped_install=1
                            continue
                        fi
                        # declare -f preserves the quotes around assignment values.
                        value="${tok#*=}"
                        case "$value" in
                            \"*\"|\'*\') value="${value:1:${#value}-2}" ;;
                        esac
                        if [[ "$tok" == DESTDIR=* ]]; then
                            # Single quotes leave $pkgdir literal.
                            # shellcheck disable=SC2016
                            if [[ "$tok" != "DESTDIR='"* && ( "${value%/}" == '$pkgdir' || "${value%/}" == '${pkgdir}' ) ]]; then
                                continue
                            fi
                            printf '[config] Cannot import %s: package() uses unsupported staging assignment %s\n' "$2" "$tok" >&2
                            return 1
                        fi
                        if [[ ! "$tok" =~ ^[A-Za-z_][A-Za-z0-9_]*= || ! "$value" =~ ^[A-Za-z0-9._/+-]+$ ]]; then
                            printf '[config] Cannot import %s: package() has unsafe install word %s\n' "$2" "$tok" >&2
                            return 1
                        fi
                        if [[ "$tok" == PREFIX=* ]]; then
                            # A later /usr can reset an earlier custom prefix.
                            [[ "$value" == /usr && "$prefix" == /usr ]] && continue
                            prefix="$value"
                        fi
                        printf 'V %s=%s\n' "${tok%%=*}" "$value"
                    done
                fi
                continue
            fi
            if [[ "$line" == cd || "$line" == cd[[:space:]]* ]]; then
                if (( seen_cd )); then
                    place="$(_import_named_cd_place "$line")"
                else
                    place="$(_import_named_cd_place "$(_import_first_cd_line "$line")")"
                fi
                seen_cd=1
                [[ "$place" == root ]] && continue
                printf '[config] Cannot import %s: package() changes directory with %s\n' "$2" "$line" >&2
                return 1
            fi
            printf '[config] Cannot import %s: package() runs %s before make install\n' "$2" "$line" >&2
            return 1
        fi
        if [[ "${line//<<</}" == *'<<'* ]]; then
            printf '[config] Cannot import %s: package() uses a heredoc\n' "$2" >&2
            return 1
        fi
        printf 'P %s\n' "$line"
    done
}

# Commands in prepare(), for package.prepare. Generation writes the source-root
# cd itself, so that cd is dropped, also as a relative first cd
# (cd "$pkgname-$pkgver"), and a command before it would change directory, so it
# stops the import. One cd deeper into the tree (a $srcdir/<root>/<sub> cd, or a
# plain relative cd after the root cd) is kept; any cd after that one, any other
# cd, and a heredoc stop the import, so every line runs where makepkg ran it.
_import_prepare_lines() {
    local LC_ALL=C
    local line cd_line place comp at_root=0 moved=0
    while IFS= read -r line; do
        if [[ "$line" == cd || "$line" == cd[[:space:]]* ]]; then
            # Every accepted cd sets at_root, so until then this is the first cd.
            cd_line="$line"
            (( at_root )) || cd_line="$(_import_first_cd_line "$line")"
            place="$(_import_cd_place "$cd_line")"
            if (( moved )); then
                place=other
            elif [[ "$place" == root || "$place" == sub[[:space:]]* ]]; then
                # Only the version- or package-named directory is the tree the
                # generated cd enters; $srcdir itself or $srcdir/vendor is not.
                comp="${cd_line#cd}"
                comp="${comp//\"/}"
                comp="${comp#"${comp%%[![:space:]]*}"}"
                comp="${comp#--}"
                comp="${comp#"${comp%%[![:space:]]*}"}"
                comp="${comp#\$\{srcdir\}}"
                comp="${comp#\$srcdir}"
                comp="${comp#/}"
                comp="${comp%%[/[:space:]]*}"
                _import_root_component "$comp" || place=other
            fi
            case "$place" in
                root) at_root=1; continue ;;
                sub[[:space:]]*) line="cd ${place#sub }"; at_root=1; moved=1 ;;
                *)
                    if (( at_root && ! moved )) && [[ "$line" =~ ^cd[[:space:]]+[A-Za-z0-9._+-][A-Za-z0-9._/+-]*$ && "$line" != *..* ]]; then
                        moved=1
                        printf '%s\n' "$line"
                        continue
                    fi
                    printf '[config] Cannot import %s: prepare() changes directory with %s\n' "$2" "$line" >&2
                    return 1
                    ;;
            esac
        elif [[ "${line//<<</}" == *'<<'* ]]; then
            printf '[config] Cannot import %s: prepare() uses a heredoc\n' "$2" >&2
            return 1
        elif (( ! at_root )); then
            printf '[config] Cannot import %s: prepare() runs %s before it enters the source tree\n' "$2" "$line" >&2
            return 1
        fi
        printf '%s\n' "$line"
    done < <(_import_fn_lines "$1")
}

# Generation already enters the source tree. Only the first command can
# rely on that cd; a later one may return from a subdirectory.
_import_check_command() {
    local LC_ALL=C
    local line cmd="" extra place chained_place first=1
    local -a cmds=()
    while IFS= read -r line; do
        if (( first )) && [[ "$line" == cd[[:space:]]* ]]; then
            place="$(_import_first_cd_line "$line")"
            chained_place="$(_import_first_cd_line "${line%%&&*}")"
            place="$(_import_named_cd_place "$place")"
            if [[ "$place" == other && "$line" == *'&&'* ]]; then
                chained_place="$(_import_named_cd_place "$chained_place")"
                case "$chained_place" in
                    root) line="$(_yaml_trim "${line#*&&}")" ;;
                    sub[[:space:]]*) line="cd ${chained_place#sub } && $(_yaml_trim "${line#*&&}")" ;;
                esac
            fi
            case "$place" in
                root) first=0; continue ;;
                sub[[:space:]]*) line="cd ${place#sub }" ;;
            esac
        fi
        first=0
        cmds+=("$line")
    done < <(_import_fn_lines "$1")
    (( ${#cmds[@]} )) || return 0
    cmd="${cmds[0]}"
    if (( ${#cmds[@]} > 1 )); then
        local last="${cmds[0]}" case_depth=0 case_expect_pattern=0 case_pattern=0
        local case_word="([^[:space:]\"']|\"[^\"]*\"|'[^']*')+"
        for extra in "${cmds[@]:1}"; do
            case_pattern=0
            if [[ "$last" =~ ^case[[:space:]].*[[:space:]]in$ ]]; then
                case_depth=$((case_depth + 1))
                case_expect_pattern=1
            elif [[ "$last" == 'esac' ]]; then
                case_depth=$((case_depth - 1))
                case_expect_pattern=0
            elif [[ "$case_depth" -gt 0 && ( "$last" == *';;' || "$last" == *';&' ) ]]; then
                case_expect_pattern=1
            elif [[ "$case_expect_pattern" -eq 1 && "$last" =~ ^$case_word(\ \|\ $case_word)*\)$ ]]; then
                case_pattern=1
                case_expect_pattern=0
            fi
            # A keyword or operator that opens the next command takes no separator,
            # nor do case headers/terminators or the inside of subshell parentheses.
            if [[ "$cmd" =~ (^|[[:space:];])(then|do|else|\{|&&|\|\|)$ || "$last" =~ ^case[[:space:]].*[[:space:]]in$ || "$case_pattern" -eq 1 || "$last" == *';;' || "$last" == *';&' || "$last" == '(' || "$extra" == ')' ]]; then
                cmd+=" ${extra}"
            else
                cmd+="; ${extra}"
            fi
            last="$extra"
        done
    fi
    printf '%s\n' "$cmd"
}

# Check config_import's expanded sources against the shapes generation emits.
# Only a release tarball can have a companion, its .sig or .asc at the same URL.
_import_source_kind() {
    local i item url name repo kind primary branch="" release_url="" signature=0 failed=0
    local upstream="${pkg_url%/}"
    local tarball="$pkg_name-$pkg_ver.tar.gz" repo_tarball="$archive_repo-$pkg_ver.tar.gz"
    local -A first=()
    for i in "${!sources[@]}"; do
        [[ "${source_keys[i]}" == source ]] || continue
        item="${sources[i]}"
        url="${item#*::}"
        name="${url##*/}"
        repo=""
        case "$url" in
            # GitHub serves the same tag tarball with and without refs/tags/.
            */archive/refs/tags/"$pkg_ver.tar.gz"|*/archive/refs/tags/"v$pkg_ver.tar.gz"|*/archive/"$pkg_ver.tar.gz"|*/archive/"v$pkg_ver.tar.gz")
                [[ "$item" == "$url" || "${item%%::*}" == "$tarball" || "${item%%::*}" == "$name" ]] || continue
                repo="${url%/archive/*}"
                kind=archive
                ;;
            git+*"#tag=$pkg_ver?signed"|git+*"#tag=v$pkg_ver?signed")
                [[ "$item" == "$url" || "${item%%::*}" == "$pkg_name" ]] || continue
                repo="${url%%#*}"
                kind=signed-tag
                ;;
            "$tarball"|"$repo_tarball"|*://*/"$tarball"|*://*/"$repo_tarball")
                [[ "$item" == "$url" || "${item%%::*}" == "$name" ]] || continue
                if [[ -n "$default_gh_url" && "$url" != "$name" ]]; then
                    repo="${url%/releases/download/*}"
                    [[ "$url" == "$repo/releases/download/$pkg_ver/$name" ||
                       "$url" == "$repo/releases/download/v$pkg_ver/$name" ]] || continue
                fi
                kind=release
                ;;
            git+*.git|git+*.git'#branch='*)
                [[ "$item" == "$url" ]] || continue
                repo="${url%%#*}"
                if [[ "$url" == *'#branch='* ]]; then
                    branch="${url#*#branch=}"
                    if ! git check-ref-format --branch "$branch" >/dev/null 2>&1; then
                        printf '[config] Cannot import %s: invalid Git branch in %s\n' "$pkgbuild" "$item" >&2
                        return 1
                    fi
                fi
                kind=release
                ;;
            *) continue ;;
        esac
        repo="${repo#git+}"
        # A recipe imported in a fork can still refer to its declared upstream.
        [[ -z "$repo" || -z "$default_gh_url" || "${repo%.git}" == "$default_gh_url" ||
           "${repo%.git}" == "${upstream%.git}" ]] || continue
        [[ -z "${first[$kind]:-}" ]] || continue
        first[$kind]="$i"
        if [[ "$kind" == release && "$name" == "$tarball" ]]; then
            release_url="$url"
        fi
    done
    for kind in archive signed-tag release; do
        primary="${first[$kind]:--1}"
        (( primary >= 0 )) && break
    done

    for i in "${!sources[@]}"; do
        (( i == primary )) && continue
        item="${sources[i]}"
        url="${item#*::}"
        if [[ "${source_keys[i]}" == source && "$kind" == release && -n "$release_url" && "$signature" == 0 &&
            ( "$url" == "$release_url.sig" || "$url" == "$release_url.asc" ) &&
            ( "$item" == "$url" || "${item%%::*}" == "${url##*/}" ) ]]; then
            signature=1
            continue
        fi
        if (( primary < 0 )); then
            printf '[config] Cannot import %s: %s entry %s is not a recognized upstream source\n' "$pkgbuild" "${source_keys[i]}" "$item" >&2
        else
            printf '[config] Cannot import %s: package.source=%s cannot regenerate %s entry %s\n' "$pkgbuild" "$kind" "${source_keys[i]}" "$item" >&2
        fi
        failed=1
    done
    if (( failed && primary < 0 )); then
        repo="${default_gh_url:-${upstream:-<repository>}}"
        repo="${repo%.git}"
        printf '[config] Import accepts %s/archive/refs/tags/[v]%s.tar.gz, %s/archive/[v]%s.tar.gz, git+%s.git#tag=[v]%s?signed, the release tarball %s, or git+%s.git\n' \
            "$repo" "$pkg_ver" "$repo" "$pkg_ver" "$repo" "$pkg_ver" "$tarball" "$repo" >&2
    fi
    (( ! failed )) || return 1
    printf '%s\n' "$kind${branch:+ $branch}"
}

# makepkg starts build() in $srcdir. Compare the first cd by its destination
# and the remaining commands in order, without evaluating recipe text.
# shellcheck disable=SC2016 # literal variables in the two build functions
_import_build_steps() {
    local body first last line dir="" quote=""
    local literal='[A-Za-z0-9_./:+,=-]+'
    local simple="^([[:blank:]]|$literal|\"$literal\"|'$literal')+$"
    body="$(_import_fn_lines "$1")"
    # A final && list of generated commands returns the first failing status.
    last="${body##*$'\n'}"
    body="${body%"$last"}${last//' && '/$'\n'}"
    first="${body%%$'\n'*}"
    if _import_cd_target "$first" dir quote; then
        case "$dir" in
            '$srcdir'|'${srcdir}'|.) ;;
            *)
                case "$dir" in '$srcdir/'*|'${srcdir}/'*) dir="${dir#*/}" ;; esac
                if [[ "$dir" == '$pkgname' || "$dir" == '$pkgname-'* ]]; then
                    dir="$pkg_name${dir#'$pkgname'}"
                else
                    dir="${dir/#'${pkgname}'/"$pkg_name"}"
                fi
                dir="${dir/%'${pkgver}'/'$pkgver'}"
                [[ -z "$pkg_ver" ]] || dir="${dir/%'$pkgver'/"$pkg_ver"}"
                printf 'cd %s\n' "$dir"
                ;;
        esac
        body="${body#"$first"}"
        body="${body#$'\n'}"
    fi
    while IFS= read -r line; do
        # Literal options such as -DCMAKE_BUILD_TYPE="None" need no quotes.
        if [[ "$line" =~ $simple ]]; then
            line="${line//\"/}"
            line="${line//\'/}"
        fi
        [[ "$line" == true || "$line" == 'return 0' ]] && line=:
        printf '%s\n' "$line"
    done <<< "$body"
}

# Render just the build() that an imported config would generate.
# shellcheck disable=SC2034 # _pkgbuild0_emit_build_and_check reads these locals
_import_generated_build() {
    local BUILDSYS PKGBUILD0=/dev/stdout PKG_CHECK=false
    local -a PKG_PREPARE=() PKG_BUILD=() PKG_CMAKE_ARGS=() PKG_MESON_ARGS=() PKG_BUILD_VARS=()
    : "${PROJECT_ROOT:=$(dirname -- "$1")}"
    BUILDSYS="$(detect_buildsys "$PROJECT_ROOT")" || return 1
    _pkgbuild0_emit_build_and_check
}

# Only the command word can resolve to a recipe function. Arguments to
# command, env, and other external command wrappers bypass function lookup.
_import_check_helpers() {
    local fn="$1" text word
    text="$(_shell_scan /dev/stdin raw <<< "$fn")" || return 1
    while IFS=' ' read -r word _; do
        if [[ -n "$word" && -n "${helpers[$word]:-}" ]]; then
            printf '[config] Cannot import %s: %s() calls recipe helper %s()\n' "$pkgbuild" "${fn%% *}" "$word" >&2
            return 1
        fi
    done <<< "$text"
}

# Generation writes arch=('any') unless the project compiles.
_import_project_compiles() {
    local root="${PROJECT_ROOT:-}"
    [[ -n "$root" ]] || return 1
    _import_load_detector
    project_compiles "$root"
}

# The check generation fills in when check is empty; any other suite (make
# test, a package target) stays explicit.
_import_default_check() {
    [[ -n "${PROJECT_ROOT:-}" ]] || return 0
    _import_load_detector
    default_check_command "$(detect_buildsys "$PROJECT_ROOT")" "$PROJECT_ROOT"
}

_import_load_detector() {
    if declare -F _pkgbuild0_emit_build_and_check >/dev/null; then
        return 0
    fi
    # shellcheck source=lib/gen-pkgbuild0.sh
    # shellcheck disable=SC1091
    . "$LIB_INSTALL_DIR/gen-pkgbuild0.sh"
}

# One pair of single quotes. An apostrophe is written as '' so a later " #"
# stays inside the scalar instead of becoming a comment.
_import_yaml_quote() {
    local value="$1"
    value="${value//$'\r'/$'\n'}"
    while [[ "$value" == *$'\n\n'* ]]; do
        value="${value//$'\n\n'/$'\n'}"
    done
    value="${value//$'\n'/ }"
    value="${value//\'/\'\'}"
    printf "'%s'" "$value"
}

_import_yaml_scalar() {
    local key="$1"
    local value="$2"
    [[ -n "$value" ]] || return 0
    printf '  %s: %s\n' "$key" "$(_import_yaml_quote "$value")"
}

_import_yaml_list() {
    local key="$1"
    shift
    local item
    (( $# == 0 )) && return 0
    printf '  %s:\n' "$key"
    for item in "$@"; do
        printf '    - %s\n' "$(_import_yaml_quote "$item")"
    done
}

_import_publish_config() (
    local target parent staging original staged lock_fd mode
    # A linked configuration stays a link, but a cloned project could name any file with one. The path of --config is resolved already.
    if [[ -L "$1" && "$(realpath -m -- "$1")" != "$(realpath -m -- "${PROJECT_ROOT:-.}")/"* ]]; then
        err "[config] $1 is a link to a file out of the project. Name that file with --config."
        return 1
    fi
    target="$(realpath -m -- "$1")" || return 1
    parent="$(dirname -- "$target")" || return 1
    mkdir -p -- "$parent" || return 1
    # Concurrent imports must check the package section of the last published file.
    exec {lock_fd}<"$parent" || return 1
    flock "$lock_fd" || return 1

    staging="$(mktemp -d -- "$parent/.aurgen-import.XXXXXX")" || return 1
    trap 'rm -rf -- "$staging"' EXIT
    original="$staging/original"
    staged="$staging/aurgen.install.yaml"
    if [[ -e "$target" || -L "$target" ]]; then
        [[ -f "$target" && -w "$target" ]] || return 1
        cat -- "$target" > "$original" || return 1
        cp -- "$original" "$staged" || return 1
    else
        generate_default_config "$staged" >/dev/null 2>&1 || return 1
    fi
    if _import_has_package_section "$staged"; then
        echo -e "${RED}[config] package: section already exists in $1${RESET}" >&2
        return 1
    fi
    printf '\n%s' "$2" >> "$staged" || return 1

    # First-run library callers can import before the CLI loads config mode.
    if ! declare -F _config_validate_file >/dev/null; then
        # shellcheck source=lib/modes/config.sh
        # shellcheck disable=SC1091
        . "$LIB_INSTALL_DIR/modes/config.sh" || return 1
    fi
    _config_validate_file "$staged" || return 1

    if [[ -f "$original" ]]; then
        # An editor may have changed the file while we validated our copy.
        [[ -f "$target" && ! -L "$target" && -w "$target" ]] || return 1
        cmp -s -- "$original" "$target" || { err "[config] $1 changed during import"; return 1; }
        mode="$(stat -c %a -- "$target")" || return 1
        (( 8#$mode & 0222 )) || return 1
        cp --attributes-only --preserve=mode,ownership -- "$target" "$staged" || return 1
        mv -fT -- "$staged" "$target"
    else
        # mv -n can succeed without moving if another writer created the destination.
        mv -nT -- "$staged" "$target" && [[ ! -e "$staged" ]]
    fi
)

# Usage: config_import <pkgbuild> <aurgen.install.yaml>
config_import() {
    local -x LC_ALL=C
    local pkgbuild="$1"
    local config_file="$2"
    local output line kind rest key payload
    local pkg_name="" pkg_ver="" pkg_desc="" pkg_url="" pkg_epoch="" pkg_install=""
    local package_fn="" check_fn="" prepare_fn="" build_fn="" check_cmd="" default_check=""
    local fn origin_url="" default_gh_url="" archive_repo
    local source_kind="" git_branch="" runtime_deps="" dep="" doc="" block="" status=0
    local -a arch=() license=() depends=() optdepends=() makedepends=() checkdepends=()
    local -a conflicts=() groups=() provides=() replaces=() options=() backup=() sources=() source_keys=()
    local -a install_vars=() post_package=() prepare=() validpgpkeys=() kept=() detected_deps=()
    local -a saved_depends=() saved_vars=() arch_fields=()
    local -A detected_set=() helpers=()

    if [[ ! -f "$pkgbuild" ]]; then
        echo -e "${RED}[config] PKGBUILD not found: $pkgbuild${RESET}" >&2
        return 1
    fi
    if _import_has_package_section "$config_file"; then
        echo -e "${RED}[config] package: section already exists in $config_file${RESET}" >&2
        echo -e "${YELLOW}[config] Refusing to overwrite it.${RESET}" >&2
        return 1
    fi
    # The recipe is only ever evaluated inside bwrap; name the package up front
    # instead of failing later with a bare "command not found".
    if ! command -v bwrap >/dev/null 2>&1; then
        echo -e "${RED}[config] Importing a PKGBUILD needs bubblewrap (sudo pacman -S bubblewrap)${RESET}" >&2
        return 1
    fi

    output="$(_import_source_pkgbuild "$pkgbuild")" || {
        echo -e "${RED}[config] Failed to read $pkgbuild in the bubblewrap sandbox${RESET}" >&2
        return 1
    }
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        kind="${line%% *}"
        rest="${line#* }"
        key="${rest%% *}"
        payload="$(printf '%s' "${rest#* }" | base64 -d)" || return 1
        case "$kind" in
            s)
                case "$key" in
                    split_packages)
                        printf '[config] Cannot import %s: split packages are unsupported (%s)\n' "$pkgbuild" "$payload" >&2
                        return 1
                        ;;
                    pkgname) pkg_name="$payload" ;;
                    pkgver) pkg_ver="$payload" ;;
                    pkgdesc) pkg_desc="$payload" ;;
                    url) pkg_url="$payload" ;;
                    epoch) pkg_epoch="$payload" ;;
                    install) pkg_install="$payload" ;;
                    build_fn) build_fn="$payload" ;;
                    package_fn) package_fn="$payload" ;;
                    check_fn) check_fn="$payload" ;;
                    prepare_fn) prepare_fn="$payload" ;;
                esac
                ;;
            a)
                case "$key" in
                    helpers) helpers["$payload"]=1 ;;
                    arch_fields) arch_fields+=("$payload") ;;
                    arch) arch+=("$payload") ;;
                    license) license+=("$payload") ;;
                    depends) depends+=("$payload") ;;
                    optdepends) optdepends+=("$payload") ;;
                    makedepends) makedepends+=("$payload") ;;
                    checkdepends) checkdepends+=("$payload") ;;
                    conflicts) conflicts+=("$payload") ;;
                    groups) groups+=("$payload") ;;
                    provides) provides+=("$payload") ;;
                    replaces) replaces+=("$payload") ;;
                    options) options+=("$payload") ;;
                    backup) backup+=("$payload") ;;
                    validpgpkeys) validpgpkeys+=("$payload") ;;
                    source|source_*) sources+=("$payload"); source_keys+=("$key") ;;
                esac
                ;;
        esac
    done <<< "$output"

    if [[ -z "$pkg_name" ]]; then
        echo -e "${RED}[config] PKGBUILD has no pkgname: $pkgbuild${RESET}" >&2
        return 1
    fi

    if (( ${#arch_fields[@]} )); then
        printf '[config] Cannot import %s: %s cannot be regenerated\n' "$pkgbuild" "${arch_fields[*]}" >&2
        return 1
    fi

    archive_repo="${REPO_NAME:-$pkg_name}"
    if [[ -n "${PROJECT_ROOT:-}" && ( -n "$pkg_url" || ${#sources[@]} -gt 0 ) ]]; then
        origin_url=$(_import_origin_url git -C "$PROJECT_ROOT" || true)
        if [[ "$origin_url" =~ github\.com[:/]([^/]+)/([^/]+)$ ]]; then
            archive_repo="${BASH_REMATCH[2]%.git}"
            default_gh_url="https://github.com/${BASH_REMATCH[1]}/$archive_repo"
        fi
    fi
    output="$(_import_source_kind)" || return 1
    read -r source_kind git_branch <<< "$output"

    if (( ${#helpers[@]} )); then
        _import_load_detector
        for fn in "$build_fn" "$prepare_fn" "$check_fn" "$package_fn"; do
            [[ -n "$fn" ]] || continue
            _import_check_helpers "$fn" || return 1
        done
    fi
    if [[ -n "$build_fn" ]]; then
        _import_load_detector
        output="$(_import_generated_build "$pkgbuild")" || return 1
        if [[ "$(_import_build_steps "$build_fn")" != "$(_import_build_steps "$output")" ]]; then
            printf '[config] Cannot import %s: build() differs from the generated steps\n%s\n' "$pkgbuild" "$build_fn" >&2
            return 1
        fi
    fi

    if [[ -n "$package_fn" ]]; then
        output="$(_import_package_tail "$package_fn" "$pkgbuild")" || return 1
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            case "$line" in
                V\ *) install_vars+=("${line#V }") ;;
                P\ *) post_package+=("${line#P }") ;;
            esac
        done <<< "$output"
        # build() matched the generated Autotools steps, which post_package would switch off.
        if [[ -n "$build_fn" ]] && (( ${#post_package[@]} )) &&
            [[ "$(detect_buildsys "$PROJECT_ROOT")" == autotools ]]; then
            printf '[config] Cannot import %s: package() runs lines after make install, and package.post_package replaces all generated Autotools steps\n' "$pkgbuild" >&2
            return 1
        fi
    fi

    if [[ -n "$check_fn" ]]; then
        check_cmd="$(_import_check_command "$check_fn")"
    fi
    if [[ -n "$prepare_fn" ]]; then
        output="$(_import_prepare_lines "$prepare_fn" "$pkgbuild")" || return 1
        [[ -n "$output" ]] && mapfile -t prepare <<< "$output"
    fi
    default_check="$(_import_default_check)"
    if [[ -n "$default_check" && "$check_cmd" == "$default_check" ]]; then
        check_cmd=""
    elif [[ -n "$default_check" && -z "$check_fn" ]]; then
        # A hand PKGBUILD without check() must not gain the build system default.
        check_cmd="false"
    fi

    # arch=('any') is what generation writes when package.arch is empty and
    # nothing is compiled. A compiled tree's default is x86_64 and aarch64.
    if _import_project_compiles; then
        if (( ${#arch[@]} == 2 )) && [[ "${arch[0]}" == x86_64 && "${arch[1]}" == aarch64 ]]; then
            arch=()
        fi
    elif (( ${#arch[@]} == 1 )) && [[ "${arch[0]}" == any ]]; then
        arch=()
    fi

    # Depends that detection would add are not package metadata. A version pin
    # (bash>=4.4) does not match the detected name, so it stays.
    if [[ -n "${PROJECT_ROOT:-}" ]]; then
        _import_load_detector
        if (( ${#PKG_DEPENDS[@]} )); then
            saved_depends=("${PKG_DEPENDS[@]}")
        fi
        if (( ${#PKG_INSTALL_VARS[@]} )); then
            saved_vars=("${PKG_INSTALL_VARS[@]}")
        fi
        PKG_DEPENDS=()
        if (( ${#install_vars[@]} )); then
            PKG_INSTALL_VARS=("${install_vars[@]}")
        else
            PKG_INSTALL_VARS=()
        fi
        runtime_deps="$(detect_runtime_deps)" || status=$?
        PKG_DEPENDS=()
        PKG_INSTALL_VARS=()
        if (( ${#saved_depends[@]} )); then
            PKG_DEPENDS=("${saved_depends[@]}")
        fi
        if (( ${#saved_vars[@]} )); then
            PKG_INSTALL_VARS=("${saved_vars[@]}")
        fi
        if [[ "$status" -ne 0 ]]; then
            echo -e "${RED}[config] Failed to detect runtime dependencies${RESET}" >&2
            return 1
        fi
        if [[ -n "${runtime_deps//[[:space:]]}" ]]; then
            read -ra detected_deps <<< "$runtime_deps"
        fi
        for dep in "${detected_deps[@]}"; do
            [[ -n "$dep" ]] && detected_set["$dep"]=1
        done
        kept=()
        for dep in "${depends[@]}"; do
            [[ -n "${detected_set[$dep]:-}" ]] && continue
            kept+=("$dep")
        done
        depends=()
        if (( ${#kept[@]} )); then
            depends=("${kept[@]}")
        fi
    fi

    # A signed tag always makedepends on git; recording it would duplicate that.
    if [[ "$source_kind" == signed-tag ]] && (( ${#makedepends[@]} )); then
        kept=()
        for dep in "${makedepends[@]}"; do
            [[ "$dep" == git ]] && continue
            kept+=("$dep")
        done
        makedepends=()
        if (( ${#kept[@]} )); then
            makedepends=("${kept[@]}")
        fi
    fi

    doc="package:"$'\n'
    block="$(_import_yaml_scalar name "$pkg_name")"
    [[ -n "$block" ]] && doc+="$block"$'\n'
    block="$(_import_yaml_scalar description "$pkg_desc")"
    [[ -n "$block" ]] && doc+="$block"$'\n'
    if [[ -n "$pkg_url" && ( -z "$default_gh_url" || "${pkg_url%/}" != "$default_gh_url" ) ]]; then
        block="$(_import_yaml_scalar url "$pkg_url")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    if [[ -n "$pkg_epoch" ]]; then
        block="$(_import_yaml_scalar epoch "$pkg_epoch")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    if (( ${#license[@]} )); then
        block="$(_import_yaml_list license "${license[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    block="$(_import_yaml_scalar source "$source_kind")"
    [[ -n "$block" ]] && doc+="$block"$'\n'
    block="$(_import_yaml_scalar git_branch "$git_branch")"
    [[ -n "$block" ]] && doc+="$block"$'\n'
    if (( ${#depends[@]} )); then
        block="$(_import_yaml_list depends "${depends[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    if (( ${#optdepends[@]} )); then
        block="$(_import_yaml_list optdepends "${optdepends[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    if (( ${#makedepends[@]} )); then
        block="$(_import_yaml_list makedepends "${makedepends[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    if (( ${#checkdepends[@]} )); then
        block="$(_import_yaml_list checkdepends "${checkdepends[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    if (( ${#conflicts[@]} )); then
        block="$(_import_yaml_list conflicts "${conflicts[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    if (( ${#groups[@]} )); then
        block="$(_import_yaml_list groups "${groups[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    if (( ${#provides[@]} )); then
        block="$(_import_yaml_list provides "${provides[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    if (( ${#replaces[@]} )); then
        block="$(_import_yaml_list replaces "${replaces[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    if (( ${#options[@]} )); then
        block="$(_import_yaml_list options "${options[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    if (( ${#backup[@]} )); then
        block="$(_import_yaml_list backup "${backup[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    block="$(_import_yaml_scalar install "$pkg_install")"
    [[ -n "$block" ]] && doc+="$block"$'\n'
    if (( ${#install_vars[@]} )); then
        block="$(_import_yaml_list install_vars "${install_vars[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    # The signing key the AUR package already pins; select_gpg_key then signs with it.
    if (( ${#validpgpkeys[@]} )); then
        local vpk gpg_key_import=""
        for vpk in "${validpgpkeys[@]}"; do
            vpk="${vpk// /}"
            if [[ "$vpk" =~ ^[[:xdigit:]]{16,40}$ ]]; then
                gpg_key_import="$vpk"
                break
            fi
        done
        if [[ -n "$gpg_key_import" ]]; then
            block="$(_import_yaml_scalar gpg_key "$gpg_key_import")"
            [[ -n "$block" ]] && doc+="$block"$'\n'
        fi
        if [[ -z "$gpg_key_import" || ${#validpgpkeys[@]} -gt 1 ]]; then
            printf '[config] validpgpkeys: imported %s as gpg_key; package.gpg_key holds one key, so check the others by hand\n' "${gpg_key_import:-none}" >&2
        fi
    fi
    block="$(_import_yaml_scalar check "$check_cmd")"
    [[ -n "$block" ]] && doc+="$block"$'\n'
    if (( ${#post_package[@]} )); then
        block="$(_import_yaml_list post_package "${post_package[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    if (( ${#prepare[@]} )); then
        block="$(_import_yaml_list prepare "${prepare[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi
    if (( ${#arch[@]} )); then
        block="$(_import_yaml_list arch "${arch[@]}")"
        [[ -n "$block" ]] && doc+="$block"$'\n'
    fi

    if ! _import_publish_config "$config_file" "$doc"; then
        echo -e "${RED}[config] Cannot write $config_file${RESET}" >&2
        return 1
    fi
    echo -e "${GREEN}[config] Imported package metadata from $pkgbuild into $config_file${RESET}" >&2
}
