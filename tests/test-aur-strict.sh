#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# aurgen --strict aur fails closed on release hazards a default run warns about or finds only
# after the upload: uncommitted tracked edits (before aur/ is touched), a missing local version
# tag or a VERSION bump without its tag (before gpg or gh), and with --deploy an AUR clone the
# deploy would refuse (before the GitHub release, with the pre-run aur/ files restored).
# Without --strict, and with AURGEN_STRICT=1 only inherited, nothing changes.

set -uo pipefail

for tool in makepkg vercmp; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "test-aur-strict requires $tool" >&2
        exit 1
    fi
done

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-aur-strict.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache" GNUPGHOME="$tmp/gnupg" TMPDIR="$tmp"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
mkdir -m 700 "$GNUPGHOME"
# The no-identity row needs git to find none outside the clone's own config.
unset RELEASE AURGEN_LIB_DIR AURGEN_LOG AURGEN_ERROR_LOG GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL EMAIL GIT_SSH_COMMAND
export GPG_KEY_ID='0123456789ABCDEF0123456789ABCDEF01234567' AURGEN_NON_INTERACTIVE=1

fail() {
    echo "FAIL: $1"
    local name
    for name in "${@:2}"; do
        [[ -f "$tmp/$name.out" ]] && { echo "--- $name stdout ---"; cat "$tmp/$name.out"; }
        [[ -f "$tmp/$name.err" ]] && { echo "--- $name stderr ---"; cat "$tmp/$name.err"; }
    done
    exit 1
}

# gh and gpg record every call; gh answers like a repository without releases.
stub="$tmp/bin"
mkdir -p "$stub"
export GH_LOG="$tmp/gh.log" GPG_LOG="$tmp/gpg.log"
cat > "$stub/gh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 $2" in
    "auth status"|"release upload"|"release create") exit 0 ;;
esac
exit 1
EOF
cat > "$stub/gpg" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GPG_LOG"
[[ "$*" != *--list-secret-keys* ]] || exit 1
args=("$@")
for (( i = 0; i < ${#args[@]}; i++ )); do
    [[ "${args[i]}" == --output ]] && printf 'sig\n' > "${args[i + 1]}"
done
exit 0
EOF
cat > "$stub/updpkgsums" <<'EOF'
#!/bin/bash
sed -i "s/^b2sums=.*/b2sums=('deadbeef' 'SKIP')/" PKGBUILD
EOF
# The real makepkg writes .SRCINFO; the stub signature cannot pass --verifysource.
real_makepkg="$(command -v makepkg)"
cat > "$stub/makepkg" <<EOF
#!/bin/bash
[[ " \$* " != *" --verifysource "* ]] || exit 0
exec $(printf '%q' "$real_makepkg") "\$@"
EOF
printf '#!/bin/bash\n[[ " $* " != *" -w "* ]] || printf "\\n404"\nexit 22\n' > "$stub/curl"
chmod +x "$stub"/*
export PATH="$stub:$PATH"

# A tagged project whose GitHub URL is served by a local bare repository, with the
# integration config untracked in aur/ so rows can change it without dirtying the worktree.
# Usage: new_project <name> [tag]
new_project() {
    local repo="$tmp/$1" origin="$tmp/remotes/$1.git"
    git init -q --bare "$origin" || exit 1
    git -C "$tmp" init -q -b master "$1" || exit 1
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" remote add origin "https://github.com/testuser/testpkg.git"
    git -C "$repo" config "url.$origin.insteadOf" "https://github.com/testuser/testpkg.git"
    printf 'all:\n\t@true\ncheck:\n\t@true\n' > "$repo/Makefile"
    printf 'demo package\n' > "$repo/README.md"
    printf '1.0.0\n' > "$repo/VERSION"
    git -C "$repo" add Makefile README.md VERSION
    git -C "$repo" commit -q -m init
    if [[ -n "${2:-}" ]]; then
        git -C "$repo" tag -a "$2" -m "$2"
        git -C "$repo" push -q origin master "refs/tags/$2" || exit 1
    else
        git -C "$repo" push -q origin master || exit 1
    fi
    mkdir -p "$repo/aur"
    write_config "$repo"
}

# Usage: write_config <repo> [extra aur_integration lines...]
write_config() {
    local repo="$1" line
    {
        printf 'package:\n  name: testpkg\n  description: demo package\n'
        printf 'aur_integration:\n  aur_repo_dir: %s\n  auto_push: false\n  validate_before_push: false\n' "$tmp/aurclones"
        for line in "${@:2}"; do
            printf '  %s\n' "$line"
        done
    } >| "$repo/aur/aurgen.install.yaml"
}

# Usage: run <name> <repo> [VAR=value...] -- <aurgen args...>
run() {
    local name="$1" repo="$2"
    shift 2
    local -a vars=()
    while [[ "$1" != -- ]]; do
        vars+=("$1")
        shift
    done
    shift
    : >| "$GH_LOG"
    : >| "$GPG_LOG"
    (cd "$repo" && env ${vars[@]+"${vars[@]}"} "$ROOT/bin/aurgen" -n --no-wait "$@" </dev/null) >|"$tmp/$name.out" 2>|"$tmp/$name.err"
}

# A refused run neither signed nor touched a GitHub release.
no_release_calls() {
    local name="$1"
    if grep -q -- '--detach-sign' "$GPG_LOG"; then
        fail "$name signed a tarball" "$name"
    fi
    if grep -Eq '^release (create|upload|edit|delete)' "$GH_LOG"; then
        fail "$name created or uploaded a GitHub release" "$name"
    fi
}

# Everything under aur/ and the project's .gitattributes, by name, size, mode and content.
snapshot() {
    local repo="$1"
    (
        cd "$repo" || exit 1
        find aur .gitattributes -path aur/.aurgen.lock -prune -o -printf '%p %s %m %T@\n' 2>/dev/null | sort
        find aur -path aur/.aurgen.lock -prune -o -type f -exec sha256sum {} + 2>/dev/null | sort
    )
}

expect_refused() {
    local name="$1" message="$2"
    [[ -s "$tmp/$name.err" ]] || fail "$name: no stderr" "$name"
    grep -Fq -- "$message" "$tmp/$name.err" || fail "$name: missing message: $message" "$name"
}

# --- 1. A dirty tracked file stops the run before aur/ or .gitattributes is touched. ---
repo_main="$tmp/main"
new_project main v1.0.0
run base "$repo_main" -- aur || fail "default aur on a clean tagged project failed" base
before=$(snapshot "$repo_main")
printf 'edit\n' >> "$repo_main/README.md"
for args in "aur" "--dry-run aur" "--json aur" "--json --dry-run aur" "--deploy aur"; do
    read -r -a argv <<< "$args"
    label="dirty-${args// /_}"
    if run "$label" "$repo_main" -- --strict "${argv[@]}"; then
        fail "--strict $args passed with a dirty tracked file" "$label"
    fi
    expect_refused "$label" '--strict: tracked files have uncommitted changes'
    grep -Fq 'README.md' "$tmp/$label.err" || fail "$label: did not name the dirty file" "$label"
    if [[ "$args" == *--json* && -s "$tmp/$label.out" ]]; then
        fail "$label wrote stdout" "$label"
    fi
    [[ "$(snapshot "$repo_main")" == "$before" ]] || fail "$label touched aur/ or .gitattributes" "$label"
    no_release_calls "$label"
done
# Without --strict a dirty worktree still goes on, also with AURGEN_STRICT=1 inherited.
run dirty-default "$repo_main" -- --dry-run aur || fail "--dry-run aur without --strict refused a dirty worktree" dirty-default
run dirty-env "$repo_main" AURGEN_STRICT=1 -- --dry-run aur || fail "inherited AURGEN_STRICT=1 refused a dirty worktree" dirty-env
git -C "$repo_main" checkout -q -- README.md

# Untracked files (a redirected --json result) do not count, and a clean tagged run passes.
printf '{}\n' > "$repo_main/result.json"
run clean-dry "$repo_main" -- --strict --dry-run aur || fail "--strict --dry-run aur failed on a clean tagged project" clean-dry
run clean-json "$repo_main" -- --strict --json --dry-run aur || fail "--strict --json --dry-run aur failed on a clean tagged project" clean-json
python3 -c 'import json, sys; json.loads(open(sys.argv[1]).read())' "$tmp/clean-json.out" \
    || fail "--strict --json --dry-run aur did not print one JSON document" clean-json
rm -f "$repo_main/result.json"

# --- 2. A missing local tag stops the run before gpg or gh; a default run archives HEAD. ---
# A package a --build-only local run left in aur/ survives the refusal: the check runs before cleanup.
# Usage: plant_package <repo>; package_kept <repo> <label>
plant_package() {
    printf 'built\n' >| "$1/aur/testpkg-1.0.0-1-any.pkg.tar.zst"
}
package_kept() {
    [[ "$(cat "$1/aur/testpkg-1.0.0-1-any.pkg.tar.zst" 2>/dev/null)" == built ]] \
        || fail "$2 deleted a built package from aur/" "$2"
}

repo_untagged="$tmp/untagged"
new_project untagged
for args in "aur" "--dry-run aur"; do
    read -r -a argv <<< "$args"
    label="untagged-${args// /_}"
    plant_package "$repo_untagged"
    if run "$label" "$repo_untagged" -- --strict "${argv[@]}"; then
        fail "--strict $args passed without a v1.0.0 or 1.0.0 tag" "$label"
    fi
    expect_refused "$label" "--strict: no local tag v1.0.0 or 1.0.0"
    no_release_calls "$label"
    package_kept "$repo_untagged" "$label"
    if grep -Fq 'No tag found for version' "$tmp/$label.out" "$tmp/$label.err"; then
        fail "$label reached the archive step" "$label"
    fi
done
for env_strict in "" AURGEN_STRICT=1; do
    label="untagged-default${env_strict:+-env}"
    run "$label" "$repo_untagged" ${env_strict:+"$env_strict"} -- --dry-run aur \
        || fail "--dry-run aur without --strict refused an untagged project" "$label"
    grep -Fq 'No tag found for version 1.0.0, using HEAD' "$tmp/$label.out" \
        || fail "$label did not keep the HEAD fallback warning" "$label"
done
# A bare 1.0.0 tag satisfies the check too.
git -C "$repo_untagged" tag -a 1.0.0 -m 1.0.0
git -C "$repo_untagged" push -q origin refs/tags/1.0.0 || exit 1
run bare-tag "$repo_untagged" -- --strict --dry-run aur || fail "--strict --dry-run aur refused a bare 1.0.0 tag" bare-tag

# --- 3. A committed VERSION bump without its tag would package the old tag again. ---
repo_bumped="$tmp/bumped"
new_project bumped v1.0.0
printf '1.1.0\n' > "$repo_bumped/VERSION"
git -C "$repo_bumped" commit -q -am 'Bump VERSION'
for args in "aur" "--dry-run aur"; do
    read -r -a argv <<< "$args"
    label="bumped-${args// /_}"
    plant_package "$repo_bumped"
    if run "$label" "$repo_bumped" -- --strict "${argv[@]}"; then
        fail "--strict $args passed with VERSION ahead of the latest tag" "$label"
    fi
    expect_refused "$label" "--strict: VERSION says 1.1.0 but the latest tag packages 1.0.0"
    expect_refused "$label" "git tag -a v1.1.0"
    no_release_calls "$label"
    package_kept "$repo_bumped" "$label"
done
run bumped-default "$repo_bumped" AURGEN_STRICT=1 -- --dry-run aur \
    || fail "--dry-run aur without --strict refused VERSION ahead of the tag" bumped-default
# An older VERSION than the tag is no bump.
printf '0.9.0\n' > "$repo_bumped/VERSION"
git -C "$repo_bumped" commit -q -am 'Older VERSION'
run older-version "$repo_bumped" -- --strict --dry-run aur || fail "--strict refused VERSION older than the tag" older-version

# A leading-hyphen VERSION causes no arithmetic syntax error; an older pre-release passes, while a
# newer pre-release VERSION containing '-' explains makepkg's pkgver rule instead of advising an ignored tag.
printf -- '-h\n' > "$repo_bumped/VERSION"
git -C "$repo_bumped" commit -q -am 'Dash VERSION'
run dash-version "$repo_bumped" -- --strict --dry-run aur || fail "--strict failed on leading-hyphen VERSION behind v1.0.0" dash-version
if grep -Fq 'arithmetic syntax error' "$tmp/dash-version.err"; then
    fail "leading-hyphen VERSION caused arithmetic syntax error" dash-version
fi
printf '1.0.0-rc1\n' > "$repo_bumped/VERSION"
git -C "$repo_bumped" commit -q -am 'Older pre-release VERSION'
run older-prerelease "$repo_bumped" -- --strict --dry-run aur || fail "--strict refused older pre-release 1.0.0-rc1 behind v1.0.0" older-prerelease
printf '2.0.0-rc1\n' > "$repo_bumped/VERSION"
git -C "$repo_bumped" commit -q -am 'Newer pre-release VERSION'
git -C "$repo_bumped" tag -a v2.0.0-rc1 -m v2.0.0-rc1
if run newer-prerelease "$repo_bumped" -- --strict --dry-run aur; then
    fail "--strict passed with newer pre-release VERSION 2.0.0-rc1" newer-prerelease
fi
expect_refused newer-prerelease "--strict: VERSION says 2.0.0-rc1, which contains '-'"
expect_refused newer-prerelease "set VERSION to 2.0.0rc1 and tag v2.0.0rc1"
if grep -Fq "git tag -a v2.0.0-rc1" "$tmp/newer-prerelease.err"; then
    fail "--strict suggested creating ignored hyphenated tag v2.0.0-rc1" newer-prerelease
fi
no_release_calls newer-prerelease

# --- 4. --strict --deploy aur checks the AUR clone before the release is built or uploaded. ---
clones="$tmp/aurclones"
clone="$clones/testpkg"
upstream="$tmp/aur-upstream.git"
git init -q --bare -b master "$upstream" || exit 1
git clone -q "$upstream" "$tmp/seed" 2>/dev/null || exit 1
git -C "$tmp/seed" config user.email s@example.com
git -C "$tmp/seed" config user.name s
printf 'seed\n' > "$tmp/seed/README"
git -C "$tmp/seed" add README
git -C "$tmp/seed" commit -q -m seed
git -C "$tmp/seed" push -q origin master || exit 1
mkdir -p "$clones"
git clone -q "$upstream" "$clone" || exit 1
git -C "$clone" config user.email "test@example.com"
git -C "$clone" config user.name "AURGen Test"
git -C "$clone" remote set-url --push origin "ssh://aur@aur.archlinux.org/testpkg.git"

# Push a commit to the AUR upstream from the seed clone.
upstream_commit() {
    printf '%s\n' "$1" >> "$tmp/seed/README"
    git -C "$tmp/seed" commit -q -am "$1"
    git -C "$tmp/seed" push -q origin master || exit 1
}

# Usage: deploy_refused <label> <message> [aurgen args...]
deploy_refused() {
    local label="$1" message="$2"
    shift 2
    local before_pkgbuild before_srcinfo before_tarball
    before_pkgbuild=$(sha256sum < "$repo_main/aur/PKGBUILD")
    before_srcinfo=$(sha256sum < "$repo_main/aur/.SRCINFO")
    before_tarball=$(sha256sum < "$repo_main/aur/testpkg-1.0.0.tar.gz")
    plant_package "$repo_main"
    if run "$label" "$repo_main" -- --strict "${@:---deploy}" aur; then
        fail "--strict --deploy aur passed: $label" "$label"
    fi
    expect_refused "$label" "$message"
    expect_refused "$label" '--strict --deploy: the AUR clone is not ready; nothing was built, signed or uploaded'
    no_release_calls "$label"
    [[ "$(sha256sum < "$repo_main/aur/PKGBUILD")" == "$before_pkgbuild" ]] || fail "$label did not restore aur/PKGBUILD" "$label"
    [[ "$(sha256sum < "$repo_main/aur/.SRCINFO")" == "$before_srcinfo" ]] || fail "$label did not restore aur/.SRCINFO" "$label"
    [[ "$(sha256sum < "$repo_main/aur/testpkg-1.0.0.tar.gz")" == "$before_tarball" ]] \
        || fail "$label did not restore the release tarball" "$label"
    package_kept "$repo_main" "$label"
    if compgen -G "$repo_main/aur/.aurgen-recovery.*" >/dev/null; then
        fail "$label left a recovery directory" "$label"
    fi
}

git_dir="$(git -C "$clone" rev-parse --absolute-git-dir)"

# A leftover index.lock; without --strict the release is uploaded first and the deploy fails after.
: > "$git_dir/index.lock"
deploy_refused locked "leftover $git_dir/index.lock"
deploy_refused locked-dry "leftover $git_dir/index.lock" --dry-run --deploy
for env_strict in "" AURGEN_STRICT=1; do
    label="locked-default${env_strict:+-env}"
    if run "$label" "$repo_main" ${env_strict:+"$env_strict"} -- --deploy aur; then
        fail "--deploy aur passed with a locked AUR clone" "$label"
    fi
    grep -Eq '^release (create|upload)' "$GH_LOG" \
        || fail "$label: a default run no longer uploads before the deploy checks" "$label"
    if grep -Fq -- '--strict' "$tmp/$label.err"; then
        fail "$label ran a strict check" "$label"
    fi
done
rm -f "$git_dir/index.lock"

# An unfinished merge.
git -C "$clone" rev-parse HEAD > "$git_dir/MERGE_HEAD"
deploy_refused merging "AUR clone $clone has a merge in progress"
rm -f "$git_dir/MERGE_HEAD"

# Uncommitted tracked changes.
printf 'local edit\n' >> "$clone/README"
deploy_refused dirty-clone "AUR clone $clone has uncommitted changes"
git -C "$clone" checkout -q -- README

# A push URL naming another AUR package.
git -C "$clone" remote set-url --push origin "ssh://aur@aur.archlinux.org/otherpkg.git"
deploy_refused push-url "which is not the AUR repository of testpkg"
git -C "$clone" remote set-url --push origin "ssh://aur@aur.archlinux.org/testpkg.git"

# No git identity in the clone, the config or the environment.
git -C "$clone" config --unset user.name
git -C "$clone" config --unset user.email
deploy_refused no-identity "No git identity for the AUR clone"
deploy_refused no-identity-dry "No git identity for the AUR clone" --dry-run --deploy
git -C "$clone" config user.email "test@example.com"
git -C "$clone" config user.name "AURGen Test"

# A missing aur_integration.extra_files entry.
write_config "$repo_main" "extra_files: [missing.txt]"
deploy_refused extra-files "extra file not found: $repo_main/aur/missing.txt"
write_config "$repo_main"

# A symlinked clone, and a clone path that is not a clone.
mv "$clone" "$clones/real"
ln -s real "$clone"
deploy_refused symlink "Refusing to use the symlinked AUR clone at $clone"
rm "$clone"
mkdir "$clone"
deploy_refused stray "$clone exists but is not the root of a git clone"
stray_msg="[aur-integration] $clone exists but is not the root of a git clone; move/remove it or run"
expect_refused stray "$stray_msg 'aurgen aur-init' to reinitialize"
# Under -c the hint keeps the config: a bare aur-init would act on the default config's clones.
stray_cfg="$tmp/stray cfg/aurgen.install.yaml"
mkdir -p -- "${stray_cfg%/*}" && cp -- "$repo_main/aur/aurgen.install.yaml" "$stray_cfg" || exit 1
stray_next="aurgen -c $(printf '%q' "$(realpath -m -- "$stray_cfg")")"
deploy_refused stray-cfg "$stray_msg '$stray_next aur-init' to reinitialize" -c "$stray_cfg" --deploy
rmdir "$clone"
mv "$clones/real" "$clone"

# A regular file at aur_repo_dir hides the clone path behind ENOTDIR; it is not a missing clone.
mv "$clones" "$tmp/aurclones.real"
printf 'not a directory\n' > "$clones"
deploy_refused repo-dir-file "Cannot create the AUR clone under $clones: $clones is not a writable directory"
deploy_refused repo-dir-file-dry "Cannot create the AUR clone under $clones" --dry-run --deploy
rm -f "$clones"
mv "$tmp/aurclones.real" "$clones"

# A hand-written PKGBUILD.0 whose pkgbase names a sibling clone: the deploy uses that clone.
pkgbuild0="$repo_main/aur/PKGBUILD.0"
cp -p "$pkgbuild0" "$tmp/PKGBUILD.0.saved"
cp -p "$repo_main/aur/.PKGBUILD.0.stamp" "$tmp/PKGBUILD.0.stamp.saved"
rm -f "$repo_main/aur/.PKGBUILD.0.stamp"
sed -i '0,/^pkgname=/s//pkgbase=testpkg-alt\n&/' "$pkgbuild0"
grep -qx 'pkgbase=testpkg-alt' "$pkgbuild0" || fail "could not plant pkgbase in PKGBUILD.0"
mkdir "$clones/testpkg-alt"
deploy_refused pkgbase-sibling "$clones/testpkg-alt exists but is not the root of a git clone"
# A pkgbase built from a recipe variable or an expansion names the clone makepkg names, not the
# ready configured one: the refusal still comes before signing or any GitHub call. A
# multiarchitecture recipe that rejects an unsupported CARCH resolves as well: makepkg sources
# it with CARCH set from its configuration.
# shellcheck disable=SC2016 # recipe text, expanded by makepkg
expr_forms=('_base=testpkg-alt\npkgbase=$_base' 'pkgbase=${pkgname%pkg}pkg-alt'
    'pkgbase=testpkg-alt\ncase "$CARCH" in x86_64|aarch64|i686|armv7h|riscv64|loong64) ;; *) return 1 ;; esac')
for i in "${!expr_forms[@]}"; do
    form="${expr_forms[$i]}"
    cp -p "$tmp/PKGBUILD.0.saved" "$pkgbuild0"
    sed -i "0,/^pkgname=.*/s//&\n$form/" "$pkgbuild0"
    (cd "$repo_main/aur" && makepkg --printsrcinfo -p PKGBUILD.0) >| "$tmp/expr.srcinfo" 2>/dev/null
    grep -qx 'pkgbase = testpkg-alt' "$tmp/expr.srcinfo" || fail "makepkg does not name testpkg-alt for: $form"
    label="pkgbase-expr-$i"
    deploy_refused "$label" "$clones/testpkg-alt exists but is not the root of a git clone"
    deploy_refused "$label-dry" "$clones/testpkg-alt exists but is not the root of a git clone" --dry-run --deploy
done
rmdir "$clones/testpkg-alt"
cp -p "$tmp/PKGBUILD.0.saved" "$pkgbuild0"
sed -i '/^pkgname=/a\_name=testpkg\ninstall="${_name}.install"' "$pkgbuild0"
printf 'post_install() { :; }\n' > "$repo_main/aur/testpkg.install"
run variable-hook "$repo_main" -- --strict --dry-run --deploy aur ||
    fail "strict preflight failed to resolve the variable install hook" variable-hook
grep -Fq 'new file: testpkg.install' "$tmp/variable-hook.out" || fail "the preview missed the resolved hook" variable-hook
rm -f "$repo_main/aur/testpkg.install"
cp -p "$tmp/PKGBUILD.0.saved" "$pkgbuild0"
cp -p "$tmp/PKGBUILD.0.stamp.saved" "$repo_main/aur/.PKGBUILD.0.stamp"

# Untracked or symlinked files the deploy would copy over. Status ignores untracked files.
for target in PKGBUILD .SRCINFO; do
    printf 'local work\n' > "$clone/$target"
    deploy_refused "untracked-${target#.}" "Refusing to overwrite untracked file $clone/$target"
    rm -f "$clone/$target"
done
ln -s README "$clone/.SRCINFO"
deploy_refused symlink-target-dry "Refusing to use symlink or non-regular file $clone/.SRCINFO" --dry-run --deploy
rm -f "$clone/.SRCINFO"

# An author identity alone: git commit also needs a committer. useConfigOnly stops git from
# guessing one from the host name, as it can on a host with a resolvable domain.
git -C "$clone" config --unset user.name
git -C "$clone" config --unset user.email
git -C "$clone" config user.useConfigOnly true
before_pkgbuild=$(sha256sum < "$repo_main/aur/PKGBUILD")
plant_package "$repo_main"
if run author-only "$repo_main" GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@example.com -- --strict --deploy aur; then
    fail "--strict --deploy aur passed with only an author identity" author-only
fi
expect_refused author-only "No git identity for the AUR clone"
expect_refused author-only '--strict --deploy: the AUR clone is not ready; nothing was built, signed or uploaded'
no_release_calls author-only
[[ "$(sha256sum < "$repo_main/aur/PKGBUILD")" == "$before_pkgbuild" ]] || fail "author-only did not restore aur/PKGBUILD" author-only
package_kept "$repo_main" author-only
run author-committer-dry "$repo_main" GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@example.com \
    GIT_COMMITTER_NAME=c GIT_COMMITTER_EMAIL=c@example.com -- --strict --dry-run --deploy aur \
    || fail "--strict --dry-run --deploy aur refused an author and committer from the environment" author-committer-dry
git -C "$clone" config --unset user.useConfigOnly
git -C "$clone" config user.email "test@example.com"
git -C "$clone" config user.name "AURGen Test"

# A dry run generates an install_messages hook beside its own PKGBUILD.0, not in aur/; listed in
# extra_files too, it is staged as the hook.
{
    printf 'package:\n  name: testpkg\n  description: demo package\n'
    printf '  install_messages:\n    post_install:\n      - hello\n'
    printf 'aur_integration:\n  aur_repo_dir: %s\n  auto_push: false\n  validate_before_push: false\n' "$clones"
    printf '  extra_files: [testpkg.install]\n'
} >| "$repo_main/aur/aurgen.install.yaml"
run hook-extra-dry "$repo_main" -- --strict --dry-run --deploy aur \
    || fail "--strict --dry-run --deploy aur refused a generated hook listed in extra_files" hook-extra-dry
[[ -f "$repo_main/aur/dry-run/testpkg.install" && ! -e "$repo_main/aur/testpkg.install" ]] \
    || fail "hook-extra-dry: the hook was not generated only in aur/dry-run/" hook-extra-dry
grep -Fq 'new file: testpkg.install' "$tmp/hook-extra-dry.out" || fail "hook-extra-dry: the preview did not stage the hook" hook-extra-dry
write_config "$repo_main"

# The fetch state of the clone: FETCH_HEAD and the remote-tracking refs.
fetch_state() {
    cat "$git_dir/FETCH_HEAD" 2>/dev/null
    git -C "$clone" for-each-ref --format='%(refname) %(objectname)' refs/remotes
}

# Behind origin; a dry run does not look origin up, so the behind check is left to the real run.
# The check reads origin's tip without fetching: a later refusal (an archive tag missing on
# GitHub) must not find the clone's FETCH_HEAD or origin/master moved.
upstream_commit behind
fetch_before=$(fetch_state)
deploy_refused behind "AUR clone $clone is behind origin"
[[ "$(fetch_state)" == "$fetch_before" ]] || fail "behind: the strict preflight fetched into the AUR clone" behind
run behind-dry "$repo_main" -- --strict --dry-run --deploy aur || fail "--strict --dry-run --deploy aur fetched or refused a behind clone" behind-dry
git -C "$clone" pull -q --ff-only || exit 1

# Behind, with HEAD pushed earlier and the cached origin/master left one commit back: the
# unfetched tip cannot prove a divergence, so no rollback (which discards commits) is suggested.
upstream_commit pushed-earlier
git -C "$clone" pull -q --ff-only || exit 1
git -C "$clone" update-ref refs/remotes/origin/master HEAD~1 || exit 1
upstream_commit stale-cache
fetch_before=$(fetch_state)
deploy_refused stale-cache "cannot tell a fast-forward from a divergence; run aurgen aur-pull"
if grep -Fq -e '--rollback' -e 'has diverged' "$tmp/stale-cache.err"; then
    fail "stale-cache: a behind clone was diagnosed as diverged" stale-cache
fi
[[ "$(fetch_state)" == "$fetch_before" ]] || fail "stale-cache: the strict preflight fetched into the AUR clone" stale-cache
run stale-cache-dry "$repo_main" -- --strict --dry-run --deploy aur \
    || fail "--strict --dry-run --deploy aur refused a clone with a stale origin/master" stale-cache-dry
[[ "$(fetch_state)" == "$fetch_before" ]] || fail "stale-cache-dry: the dry run fetched into the AUR clone" stale-cache-dry
git -C "$clone" pull -q --ff-only || exit 1

# An unreachable origin fails the check: the cached origin/master cannot stand in for it.
git -C "$clone" remote set-url origin "$tmp/missing-upstream.git"
fetch_before=$(fetch_state)
deploy_refused unreachable "Cannot query origin from $clone"
[[ "$(fetch_state)" == "$fetch_before" ]] || fail "unreachable: the strict preflight changed the clone's fetch state" unreachable
run unreachable-dry "$repo_main" -- --strict --dry-run --deploy aur \
    || fail "--strict --dry-run --deploy aur queried an unreachable origin" unreachable-dry
git -C "$clone" remote set-url origin "$upstream"

# Diverged: a local commit and a fetched upstream commit the clone lacks.
printf 'local\n' >> "$clone/README"
git -C "$clone" commit -q -am local
upstream_commit diverged
git -C "$clone" fetch -q origin || exit 1
fetch_before=$(fetch_state)
deploy_refused diverged "AUR clone $clone has diverged from origin"
[[ "$(fetch_state)" == "$fetch_before" ]] || fail "diverged: the strict preflight fetched into the AUR clone" diverged
git -C "$clone" reset -q --hard origin/master

# A ready clone: the strict deploy uploads, then commits to the clone.
head_before=$(git -C "$clone" rev-parse HEAD)
run ready "$repo_main" -- --strict --deploy aur || fail "--strict --deploy aur failed with a ready AUR clone" ready
grep -Eq '^release (create|upload)' "$GH_LOG" || fail "ready: the release was not uploaded" ready
[[ "$(git -C "$clone" rev-parse HEAD)" != "$head_before" ]] || fail "ready: nothing was committed to the AUR clone" ready
git -C "$clone" cat-file -e HEAD:PKGBUILD || fail "ready: the clone commit has no PKGBUILD" ready

# A skip-worktree flag on a tracked target can hide local edits from status.
git -C "$clone" update-index --skip-worktree PKGBUILD || exit 1
deploy_refused skip-worktree "Refusing to change $clone/PKGBUILD: check its assume-unchanged or skip-worktree flag"
git -C "$clone" update-index --no-skip-worktree PKGBUILD || exit 1

# A real run resolves the generated hook in aur/ and stages it once, also when extra_files lists it.
{
    printf 'package:\n  name: testpkg\n  description: demo package\n'
    printf '  install_messages:\n    post_install:\n      - hello\n'
    printf 'aur_integration:\n  aur_repo_dir: %s\n  auto_push: false\n  validate_before_push: false\n' "$clones"
    printf '  extra_files: [testpkg.install]\n'
} >| "$repo_main/aur/aurgen.install.yaml"
run hook-extra "$repo_main" -- --strict --deploy aur || fail "--strict --deploy aur refused a generated hook listed in extra_files" hook-extra
git -C "$clone" cat-file -e HEAD:testpkg.install || fail "hook-extra: the clone commit has no install hook" hook-extra
write_config "$repo_main"

# Finding 4+7: a local tag pointing to a different commit than origin stops --strict before
# cleanup, signing, or any GitHub call.
orig_tag_oid="$(git -C "$repo_main" rev-parse refs/tags/v1.0.0)"
git -C "$repo_main" commit -q --allow-empty -m 'moved-tag'
git -C "$repo_main" tag -fa v1.0.0 -m 'moved'
plant_package "$repo_main"
if run tag-mismatch "$repo_main" -- --strict --deploy aur; then
    fail "--strict --deploy aur passed with local v1.0.0 != origin v1.0.0" tag-mismatch
fi
expect_refused tag-mismatch "Tag v1.0.0 on origin does not match the local commit"
no_release_calls tag-mismatch
package_kept "$repo_main" tag-mismatch
git -C "$repo_main" update-ref refs/tags/v1.0.0 "$orig_tag_oid"
git -C "$repo_main" reset -q --hard HEAD~1

# Finding 7: a clone that does not exist yet still checks commit identity before building or
# uploading; with an identity configured it passes for first publication.
mv "$clone" "$clones/later"
deploy_refused absent-no-identity "No git identity for the AUR clone"
deploy_refused absent-no-identity-dry "No git identity for the AUR clone" --dry-run --deploy
write_config "$repo_main" "git_user_name: AURGen Test" "git_user_email: test@example.com"
run absent-dry "$repo_main" -- --strict --dry-run --deploy aur \
    || fail "--strict --dry-run --deploy aur refused a clone that does not exist yet" absent-dry
write_config "$repo_main"
mv "$clones/later" "$clone"

printf 'PASS: --strict aur release and deploy preflight\n'
