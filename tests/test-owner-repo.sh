#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-owner-repo.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

fail() {
    echo "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        echo "--- $2 ---"
        cat "$2"
    fi
    exit 1
}

stub="$tmp/bin"
mkdir -p "$stub" || exit 1
printf '#!/bin/bash\nexit 0\n' > "$stub/gh" || exit 1
chmod +x "$stub/gh" || exit 1
# The url check needs no real makepkg; keep the host's out of it.
printf '#!/bin/bash\nexit 0\n' > "$stub/makepkg" || exit 1
chmod +x "$stub/makepkg" || exit 1

export PATH="$stub:$PATH"
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data" XDG_STATE_HOME="$tmp/state" GNUPGHOME="$tmp/gnupg"
export XDG_CACHE_HOME="$tmp/cache"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" || exit 1
mkdir -m 700 "$GNUPGHOME" || exit 1
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_BUMP_PKGREL AURGEN_KEEP_PREV AURGEN_PUSH_TAG \
    AURGEN_CHROOT_DIR AURGEN_CONFIG_FILE GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    AURGEN_LOG AURGEN_ERROR_LOG DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO

init_repo() {
    local repo="$1"
    local origin="$2"
    mkdir -p "$repo" || exit 1
    cp -a "$ROOT/tests/fixtures/tmpcleaner/." "$repo/" || exit 1
    git -C "$repo" init -q -b master || exit 1
    git -C "$repo" config user.email "t@example.com" || exit 1
    git -C "$repo" config user.name "t" || exit 1
    git -C "$repo" config commit.gpgsign false || exit 1
    git -C "$repo" remote add origin "$origin" || exit 1
    git -C "$repo" add -A || exit 1
    git -C "$repo" commit -q -m init || exit 1
}

repo="$tmp/src"
init_repo "$repo" "https://github.com/tmux/tmux.git"

if ! (
    cd "$repo" || exit 1
    "$ROOT/bin/aurgen" -n --dry-run git
) >"$tmp/git.out" 2>"$tmp/git.err"; then
    fail "aurgen git failed for owner==repo" "$tmp/git.err"
fi
grep -qx "url='https://github.com/tmux/tmux'" "$repo/aur/dry-run/PKGBUILD.0" || fail "url should be the tmux repository" "$repo/aur/dry-run/PKGBUILD.0"
[[ ! -e "$repo/aur/PKGBUILD.0" ]] || fail "dry-run wrote aur/PKGBUILD.0"

homepage_repo="$tmp/homepage"
init_repo "$homepage_repo" "https://github.com/team/tool.git"
cat > "$homepage_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  url: https://github.com/docs-team/manual
EOF
pkgbuild="$homepage_repo/aur/dry-run/PKGBUILD"
# An explicit owner can have the same name as the repository.
for override in '' release-team tool; do
    if ! (
        cd "$homepage_repo" || exit 1
        GH_USER="$override" "$ROOT/bin/aurgen" -n --dry-run git
    ) >"$tmp/homepage.out" 2>"$tmp/homepage.err"; then
        fail "aurgen git failed with a GitHub homepage" "$tmp/homepage.err"
    fi
    grep -Fxq "url='https://github.com/docs-team/manual'" "$pkgbuild" || fail "git PKGBUILD dropped the configured homepage" "$pkgbuild"
    grep -Fxq "source=(\"git+https://github.com/${override:-team}/tool.git#branch=master\")" "$pkgbuild" || fail "expected git source from ${override:-team}/tool" "$pkgbuild"
done

fork="$tmp/fork"
init_repo "$fork" "git@github.com:someone/tmux.git"
cat > "$fork/aur/PKGBUILD.0" <<'EOF'
pkgname=tmux
pkgver=1.0.0
pkgrel=1
pkgdesc='terminal multiplexer'
arch=('x86_64')
url='https://github.com/tmux/tmux'
license=('GPL-3.0-or-later')
source=('https://github.com/tmux/tmux/archive/refs/tags/1.0.0.tar.gz')
EOF

check_init_repo() {
    local expected="$1"
    shift
    if ! (
        cd "$fork" || exit 1
        export LIB_INSTALL_DIR="$ROOT/lib" AURGEN_MODE=git dry_run=1
        export AURGEN_LOG=/dev/null AURGEN_ERROR_LOG=/dev/null
        export REPO_URL="https://github.com/unrelated/other.git"
        # shellcheck source=../lib/init.sh
        source "$ROOT/lib/init.sh"
        aurgen_init "$@"
        printf '%s/%s\n' "$GH_USER" "$REPO_NAME"
    ) >"$tmp/init.out" 2>"$tmp/init.err"; then
        fail "direct initialization of a fork failed" "$tmp/init.err"
    fi
    grep -Fxq "$expected" "$tmp/init.out" || fail "expected initialization to select $expected" "$tmp/init.out"
}

check_init_repo someone/tmux
check_init_repo checked/Tool '' 'https://github.com/checked/Tool.git'

# Validate the selected owner for both the origin and an override.
git -C "$fork" remote set-url origin "https://github.com/bad_owner/tmux.git" || exit 1
for override in '' 'bad/override'; do
    if (cd "$fork" && GH_USER="$override" "$ROOT/bin/aurgen" -n --dry-run git) >"$tmp/bad.out" 2>"$tmp/bad.err"; then
        fail "an invalid GitHub owner was accepted" "$tmp/bad.out"
    fi
    grep -Fq "Invalid GitHub owner '${override:-bad_owner}'" "$tmp/bad.err" || fail "missing invalid owner error" "$tmp/bad.err"
done

# GH_USER only overrides the owner; it does not lift the GitHub origin requirement.
gitlab="$tmp/gitlab"
init_repo "$gitlab" "https://gitlab.com/someone/tool.git"
if (cd "$gitlab" && GH_USER=someone "$ROOT/bin/aurgen" -n --dry-run git) >"$tmp/gitlab.out" 2>"$tmp/gitlab.err"; then
    fail "GH_USER let a non-GitHub origin through" "$tmp/gitlab.out"
fi
grep -Fq "only supports GitHub projects" "$tmp/gitlab.err" || fail "missing GitHub-only error with GH_USER set" "$tmp/gitlab.err"
[[ ! -e "$gitlab/aur/dry-run/PKGBUILD.0" ]] || fail "a non-GitHub origin with GH_USER generated aur/dry-run/PKGBUILD.0"

# archive and signed-tag sources download from GH_USER's repository, not from $url (the origin
# owner's), and a later run without the override regenerates the template for the origin again.
# shellcheck disable=SC2016 # makepkg variables stay literal in the expected source lines
for kind in archive signed-tag; do
    team_repo="$tmp/team-$kind"
    init_repo "$team_repo" "https://github.com/fork/tool.git"
    sed -i "s/^  source: archive$/  source: $kind/" "$team_repo/aur/aurgen.install.yaml" || exit 1
    grep -Fxq "  source: $kind" "$team_repo/aur/aurgen.install.yaml" || fail "could not set package.source $kind" "$team_repo/aur/aurgen.install.yaml"
    git -C "$team_repo" diff --quiet || git -C "$team_repo" commit -q -am "source $kind" || exit 1
    for override in team '' team; do
        status=0
        (
            cd "$team_repo" || exit 1
            GH_USER="$override" "$ROOT/bin/aurgen" -n --dry-run aur
        ) >"$tmp/team.out" 2>"$tmp/team.err" || status=$?
        if [[ "$kind" == archive ]]; then
            (( status == 0 )) || fail "aurgen aur failed for $kind with GH_USER='$override'" "$tmp/team.err"
            pkgbuild="$team_repo/aur/dry-run/PKGBUILD"
        else
            # The fixture has no signed tag, so aur stops after writing the template;
            # its source= line is the one the published recipe keeps.
            grep -Fq '[aur] signed-tag requires local tag v1.0.0' "$tmp/team.err" || fail "aurgen aur for $kind with GH_USER='$override' stopped early" "$tmp/team.err"
            pkgbuild="$team_repo/aur/dry-run/PKGBUILD.0"
        fi
        if [[ -n "$override" ]]; then
            base="https://github.com/$override/tool"
        else
            base='$url'
        fi
        if [[ "$kind" == archive ]]; then
            want="source=(\"\$pkgname-\$pkgver.tar.gz::$base/archive/refs/tags/v\$pkgver.tar.gz\")"
        else
            want="source=(\"\$pkgname::git+$base.git#tag=v\$pkgver?signed\")"
        fi
        grep -Fxq "$want" "$pkgbuild" || fail "$kind with GH_USER='$override' should download from ${override:-fork} ($want)" "$pkgbuild"
        grep -Fxq "url='https://github.com/fork/tool'" "$pkgbuild" || fail "$kind with GH_USER='$override' changed the homepage" "$pkgbuild"
    done
done

# An invalid override is refused before any file is written or backed up.
if (cd "$tmp/team-archive" && GH_USER=bad_owner "$ROOT/bin/aurgen" -n --dry-run aur) >"$tmp/team.out" 2>"$tmp/team.err"; then
    fail "an invalid GH_USER was accepted for an archive source" "$tmp/team.out"
fi
grep -Fq "[aurgen] Invalid GitHub owner 'bad_owner'" "$tmp/team.err" || fail "aurgen_init did not reject the invalid owner early" "$tmp/team.err"
if grep -Fq bad_owner "$tmp/team-archive/aur/dry-run/PKGBUILD.0" 2>/dev/null; then
    fail "an invalid GH_USER was written into PKGBUILD.0" "$tmp/team-archive/aur/dry-run/PKGBUILD.0"
fi
# The rejected run leaves the previous valid PKGBUILD.0 and PKGBUILD.0.bak untouched.
grep -Fq 'package()' "$tmp/team-archive/aur/dry-run/PKGBUILD.0" || fail "the rejected owner removed or truncated PKGBUILD.0" "$tmp/team-archive/aur/dry-run/PKGBUILD.0"
grep -Fq 'package()' "$tmp/team-archive/aur/dry-run/PKGBUILD.0.bak" || fail "setup error: PKGBUILD.0.bak should hold the previous template" "$tmp/team-archive/aur/dry-run/PKGBUILD.0.bak"

# Direct gen_pkgbuild0 callers also refuse an invalid owner before touching .gitattributes or PKGBUILD.0.
direct_bad="$tmp/direct-bad-owner"
init_repo "$direct_bad" 'https://github.com/bad$(touch "$MARKER")/tool.git'
printf '*.bak export-ignore\n' >| "$direct_bad/.gitattributes"
rm -f "$direct_bad/aur/PKGBUILD.0"
if (
    cd "$direct_bad" || exit 1
    export MARKER="$tmp/direct-pwn"
    export LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$direct_bad" AUR_DIR="$direct_bad/aur" PKGNAME=tool
    export AURGEN_ERROR_LOG="$tmp/direct-bad.errlog" AURGEN_MODE=test GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN color_enabled=0
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    load_aurgen_config
    gen_pkgbuild0
) >"$tmp/direct-bad.out" 2>"$tmp/direct-bad.err"; then
    fail "direct gen_pkgbuild0 accepted an invalid origin owner" "$tmp/direct-bad.out"
fi
grep -Fq "[gen-pkgbuild0] Invalid GitHub owner" "$tmp/direct-bad.err" || fail "gen_pkgbuild0 did not report the invalid owner" "$tmp/direct-bad.err"
[[ "$(cat "$direct_bad/.gitattributes")" == "*.bak export-ignore" ]] || fail "gen_pkgbuild0 modified .gitattributes before owner validation" "$direct_bad/.gitattributes"
[[ ! -e "$direct_bad/aur/PKGBUILD.0" && ! -e "$tmp/direct-pwn" ]] || fail "gen_pkgbuild0 wrote PKGBUILD.0 or executed owner payload"

# A custom package.url stays the homepage while the source follows GH_USER.
printf '  url: https://example.org/tool\n' >> "$tmp/team-archive/aur/aurgen.install.yaml" || exit 1
if ! (cd "$tmp/team-archive" && GH_USER=team "$ROOT/bin/aurgen" -n --dry-run aur) >"$tmp/team.out" 2>"$tmp/team.err"; then
    fail "aurgen aur failed for archive with package.url and GH_USER" "$tmp/team.err"
fi
grep -Fq 'package()' "$tmp/team-archive/aur/dry-run/PKGBUILD.0.bak" || fail "the run after a rejected owner backed up a partial template" "$tmp/team-archive/aur/dry-run/PKGBUILD.0.bak"
if compgen -G "$tmp/team-archive/aur/dry-run/PKGBUILD.0.handwritten*" >/dev/null; then
    fail "the run after a rejected owner kept a partial template as hand-written" "$tmp/team-archive/aur/dry-run"
fi
grep -Fxq "url='https://example.org/tool'" "$tmp/team-archive/aur/dry-run/PKGBUILD" || fail "package.url was not kept as the homepage" "$tmp/team-archive/aur/dry-run/PKGBUILD"
# shellcheck disable=SC2016 # makepkg variables stay literal
grep -Fxq 'source=("$pkgname-$pkgver.tar.gz::https://github.com/team/tool/archive/refs/tags/v$pkgver.tar.gz")' "$tmp/team-archive/aur/dry-run/PKGBUILD" \
    || fail "package.url with GH_USER should still download from team/tool" "$tmp/team-archive/aur/dry-run/PKGBUILD"

# The release tag must be on the repository the source downloads from, not only on origin.
tag_repo="$tmp/team-tag"
init_repo "$tag_repo" "https://github.com/fork/tool.git"
for owner in fork team; do
    git init -q --bare "$tmp/remote-$owner/tool.git" || exit 1
    git -C "$tag_repo" config "url.$tmp/remote-$owner/tool.git.insteadOf" "https://github.com/$owner/tool.git" || exit 1
done
git -C "$tag_repo" tag -a v1.0.0 -m v1.0.0 || exit 1
git -C "$tag_repo" push -q origin refs/tags/v1.0.0 || exit 1
run_tag_lib() {
    (
        cd "$tag_repo" || exit 1
        export LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$tag_repo" REPO_NAME=tool PKGNAME=tool GH_USER="$1"
        export AURGEN_LOG="$tmp/tag.log" AURGEN_ERROR_LOG="$tmp/tag-error.log" color_enabled=0
        # The recipe rows below are archive recipes; release rows pass PKG_SOURCE=release.
        export PKG_SOURCE="${PKG_SOURCE:-archive}"
        # shellcheck source=../lib/colors.sh
        source "$ROOT/lib/colors.sh"
        init_colors
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        shift
        "$@"
    ) >"$tmp/tag.out" 2>"$tmp/tag.err"
}
check_remote_tag() {
    run_tag_lib "$1" aur_require_remote_tag "${2:-v1.0.0}"
}
check_remote_tag fork || fail "the origin owner's tag check failed" "$tmp/tag.err"
if check_remote_tag team; then
    fail "the tag check accepted a tag that is only on origin while GH_USER names team" "$tmp/tag.err"
fi
grep -Fq "[aur] Tag v1.0.0 is not on https://github.com/team/tool; push it first: git push https://github.com/team/tool.git v1.0.0" "$tmp/tag.err" \
    || fail "the missing tag error should name the GH_USER repository" "$tmp/tag.err"

# A recipe's source decides the repository the tag is checked on and pushed to: a hand-written
# (unstamped) PKGBUILD.0 on $url keeps origin under GH_USER, a generated override template
# moves to GH_USER's repository.
mkdir -p "$tmp/recipe-url" "$tmp/recipe-team" || exit 1
# shellcheck disable=SC2016 # makepkg variables stay literal in the recipes
{
    printf '%s\n' 'pkgname=tool' 'pkgver=1.0.0' 'pkgrel=1' "url='https://github.com/fork/tool'"
    printf '%s\n' 'source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")'
} > "$tmp/recipe-url/PKGBUILD.0" || exit 1
sed 's|::\$url/|::https://github.com/team/tool/|' "$tmp/recipe-url/PKGBUILD.0" > "$tmp/recipe-team/PKGBUILD.0" || exit 1
grep -Fq '::https://github.com/team/tool/archive/' "$tmp/recipe-team/PKGBUILD.0" || fail "setup error: the team recipe does not name team/tool" "$tmp/recipe-team/PKGBUILD.0"
remote_has_tag() {
    git --git-dir="$tmp/remote-$1/tool.git" show-ref --verify --quiet "refs/tags/$2"
}
PKGBUILD0="$tmp/recipe-url/PKGBUILD.0" check_remote_tag team \
    || fail "the tag check refused a tag on origin for a recipe that downloads from \$url" "$tmp/tag.err"
git -C "$tag_repo" tag -a v1.1.0 -m v1.1.0 || exit 1
PKGBUILD0="$tmp/recipe-url/PKGBUILD.0" AURGEN_PUSH_TAG=1 check_remote_tag team v1.1.0 \
    || fail "AURGEN_PUSH_TAG=1 failed for a recipe that downloads from \$url" "$tmp/tag.err"
remote_has_tag fork v1.1.0 || fail "AURGEN_PUSH_TAG=1 did not push v1.1.0 to origin for a recipe on \$url" "$tmp/tag.err"
if remote_has_tag team v1.1.0; then
    fail "AURGEN_PUSH_TAG=1 pushed v1.1.0 to team for a recipe that downloads from \$url" "$tmp/tag.err"
fi
git -C "$tag_repo" tag -a v1.2.0 -m v1.2.0 || exit 1
PKGBUILD0="$tmp/recipe-team/PKGBUILD.0" AURGEN_PUSH_TAG=1 check_remote_tag team v1.2.0 \
    || fail "AURGEN_PUSH_TAG=1 failed for a recipe that downloads from team/tool" "$tmp/tag.err"
remote_has_tag team v1.2.0 || fail "AURGEN_PUSH_TAG=1 did not push v1.2.0 to team for a recipe on team/tool" "$tmp/tag.err"
if remote_has_tag fork v1.2.0; then
    fail "AURGEN_PUSH_TAG=1 pushed v1.2.0 to origin for a recipe that downloads from team/tool" "$tmp/tag.err"
fi
# package.source=release creates the release on GH_USER's repository while its generated
# PKGBUILD.0 names only the local tarball, so --push-tag previews and pushes there, not to origin.
mkdir -p "$tmp/recipe-release" || exit 1
# shellcheck disable=SC2016 # makepkg variables stay literal in the recipe
{
    printf '%s\n' 'pkgname=tool' 'pkgver=1.0.0' 'pkgrel=1' "url='https://github.com/fork/tool'"
    printf '%s\n' 'source=("$pkgname-$pkgver.tar.gz")'
} > "$tmp/recipe-release/PKGBUILD.0" || exit 1
git -C "$tag_repo" tag -a v1.3.0 -m v1.3.0 || exit 1
PKG_SOURCE=release PKGBUILD0="$tmp/recipe-release/PKGBUILD.0" dry_run=1 run_tag_lib team aur_check_push_tag v1.3.0 \
    || fail "dry-run aur_check_push_tag failed for a release recipe under GH_USER" "$tmp/tag.err"
grep -Fq '[aur] (dry run) Would push tag v1.3.0 to https://github.com/team/tool' "$tmp/tag.out" "$tmp/tag.err" \
    || fail "the release dry-run push preview should name the GH_USER repository" "$tmp/tag.err"
remote_has_tag team v1.3.0 && fail "the dry-run push preview pushed v1.3.0" "$tmp/tag.err"
PKG_SOURCE=release PKGBUILD0="$tmp/recipe-release/PKGBUILD.0" AURGEN_PUSH_TAG=1 check_remote_tag team v1.3.0 \
    || fail "AURGEN_PUSH_TAG=1 failed for a release recipe under GH_USER" "$tmp/tag.err"
remote_has_tag team v1.3.0 || fail "AURGEN_PUSH_TAG=1 did not push v1.3.0 to team for a release recipe" "$tmp/tag.err"
if remote_has_tag fork v1.3.0; then
    fail "AURGEN_PUSH_TAG=1 pushed v1.3.0 to origin while the release is created on team/tool" "$tmp/tag.err"
fi
git -C "$tag_repo" push -q "https://github.com/team/tool.git" refs/tags/v1.0.0 || exit 1
check_remote_tag team || fail "the tag check failed with the tag on the GH_USER repository" "$tmp/tag.err"

# GitHub owner names are case-insensitive: GH_USER=Fork names origin's owner fork, so it is not
# an override and --push-tag keeps origin. remote-Fork catches a push to the respelled URL.
git init -q --bare "$tmp/remote-Fork/tool.git" || exit 1
git -C "$tag_repo" config "url.$tmp/remote-Fork/tool.git.insteadOf" "https://github.com/Fork/tool.git" || exit 1
run_tag_lib Fork eval '_aur_load_source_filter && aurgen_owner_override_url' \
    || fail "the owner override lookup failed for GH_USER=Fork" "$tmp/tag.err"
[[ ! -s "$tmp/tag.out" ]] || fail "GH_USER=Fork was taken as an owner other than origin's fork" "$tmp/tag.out"
git -C "$tag_repo" tag -a v1.4.0 -m v1.4.0 || exit 1
PKG_SOURCE=release PKGBUILD0="$tmp/recipe-release/PKGBUILD.0" AURGEN_PUSH_TAG=1 check_remote_tag Fork v1.4.0 \
    || fail "AURGEN_PUSH_TAG=1 failed for GH_USER=Fork on origin fork" "$tmp/tag.err"
remote_has_tag fork v1.4.0 || fail "AURGEN_PUSH_TAG=1 did not push v1.4.0 to origin for GH_USER=Fork" "$tmp/tag.err"
if remote_has_tag Fork v1.4.0 || remote_has_tag team v1.4.0; then
    fail "AURGEN_PUSH_TAG=1 pushed v1.4.0 away from origin for GH_USER=Fork" "$tmp/tag.err"
fi
# The fold is ASCII-only: under a Turkish locale I would lower-case to a dotless i.
if grep -Eqix 'tr_TR\.utf-?8' < <(locale -a 2>/dev/null); then
    git -C "$tag_repo" remote set-url origin "https://github.com/lixil/tool.git" || exit 1
    LC_ALL=tr_TR.UTF-8 run_tag_lib LIXIL eval '_aur_load_source_filter && aurgen_owner_override_url' \
        || fail "the owner override lookup failed for GH_USER=LIXIL under tr_TR" "$tmp/tag.err"
    [[ ! -s "$tmp/tag.out" ]] || fail "GH_USER=LIXIL was taken as an owner other than origin's lixil under tr_TR" "$tmp/tag.out"
    git -C "$tag_repo" remote set-url origin "https://github.com/fork/tool.git" || exit 1
else
    printf 'SKIP: no tr_TR.UTF-8 locale, Turkish owner fold row not run\n'
fi

# A DEBUG_LEVEL=2 aur run traces the override lookup; an origin with a credential must not reach stderr.
token="ghp_ownerOverrideSecret0123456789"
git -C "$tag_repo" remote set-url origin "https://user:$token@github.com/fork/tool.git" || exit 1
traced_owner_check() {
    (
        cd "$tag_repo" || exit 1
        export LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$tag_repo" REPO_NAME=tool PKGNAME=tool GH_USER=team
        export AURGEN_LOG="$tmp/tag.log" AURGEN_ERROR_LOG="$tmp/tag-error.log" color_enabled=0
        # shellcheck source=../lib/colors.sh
        source "$ROOT/lib/colors.sh"
        init_colors
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        # shellcheck source=../lib/project-metadata.sh
        source "$ROOT/lib/project-metadata.sh"
        set -x
        "$@"
    ) >"$tmp/trace.out" 2>"$tmp/trace.err"
}
traced_owner_check aurgen_owner_override_url || fail "the traced owner override lookup failed" "$tmp/trace.err"
[[ "$(cat "$tmp/trace.out")" == "https://github.com/team/tool" ]] || fail "the traced owner override printed the wrong URL" "$tmp/trace.out"
grep -Fq aurgen_owner_override_url "$tmp/trace.err" || fail "the owner override lookup was not traced" "$tmp/trace.err"
grep -Fq -- "$token" "$tmp/trace.out" "$tmp/trace.err" && fail "the traced owner override lookup printed the origin credential" "$tmp/trace.err"
traced_owner_check aur_require_remote_tag v1.0.0 || fail "the traced tag check failed with the tag on the GH_USER repository" "$tmp/trace.err"
grep -Fq aur_require_remote_tag "$tmp/trace.err" || fail "the tag check was not traced" "$tmp/trace.err"
grep -Fq -- "$token" "$tmp/trace.out" "$tmp/trace.err" && fail "the traced tag check printed the origin credential" "$tmp/trace.err"
git -C "$tag_repo" remote set-url origin "https://github.com/fork/tool.git" || exit 1

# An archive tag whose commit is absent locally has its tree fetched from the repository the
# tag check read it from: GH_USER's, not origin, which lacks these tags.
pusher="$tmp/team-pusher"
git clone -q "$tag_repo" "$pusher" || exit 1
git -C "$pusher" config user.email "t@example.com" || exit 1
git -C "$pusher" config user.name "t" || exit 1
git -C "$pusher" config commit.gpgsign false || exit 1
git -C "$pusher" config tag.gpgsign false || exit 1
printf 'v2\n' > "$pusher/release-note" || exit 1
git -C "$pusher" add release-note || exit 1
git -C "$pusher" commit -q -m v2 || exit 1
git -C "$pusher" tag -a v2.0.0 -m v2.0.0 || exit 1
git -C "$pusher" update-index --add --cacheinfo "160000,$(git -C "$pusher" rev-parse HEAD),vendor/lib" || exit 1
git -C "$pusher" commit -q -m 'v3 with a submodule' || exit 1
git -C "$pusher" tag -a v3.0.0 -m v3.0.0 || exit 1
git -C "$pusher" push -q "$tmp/remote-team/tool.git" refs/tags/v2.0.0 refs/tags/v3.0.0 || exit 1
for tag in v2.0.0 v3.0.0; do
    commit=$(git -C "$pusher" rev-parse "$tag^{commit}") || exit 1
    if git -C "$tag_repo" cat-file -e "$commit" 2>/dev/null; then
        fail "setup error: the $tag commit should be absent from the local object store"
    fi
done
check_archive_tag() {
    (
        cd "$tag_repo" || exit 1
        export LIB_INSTALL_DIR="$ROOT/lib" PROJECT_ROOT="$tag_repo" REPO_NAME=tool PKGNAME=tool GH_USER=team
        export AURGEN_LOG="$tmp/tag.log" AURGEN_ERROR_LOG="$tmp/tag-error.log" color_enabled=0
        export RELEASE_TAG="$1" dry_run=0
        # shellcheck source=../lib/colors.sh
        source "$ROOT/lib/colors.sh"
        init_colors
        # shellcheck source=../lib/helpers.sh
        source "$ROOT/lib/helpers.sh"
        # shellcheck source=../lib/modes/aur.sh
        source "$ROOT/lib/modes/aur.sh"
        _aur_prepare_archive_source
    ) >"$tmp/tag.out" 2>"$tmp/tag.err"
}
check_archive_tag v2.0.0 || fail "the archive tree check did not fetch the tag from the GH_USER repository" "$tmp/tag.err"
if check_archive_tag v3.0.0; then
    fail "the archive tree check accepted a GH_USER tag with a selected submodule" "$tmp/tag.err"
fi
grep -Fxq -- '[aur] Cannot archive selected submodule "vendor/lib".' "$tmp/tag.err" \
    || fail "the GH_USER tag refusal should name vendor/lib" "$tmp/tag.err"
grep -Fq '[aur] Tag v3.0.0 on https://github.com/team/tool cannot be archived' "$tmp/tag.err" \
    || fail "the GH_USER tag refusal should name the GH_USER repository" "$tmp/tag.err"
if grep -Fq 'origin' "$tmp/tag.err"; then
    fail "the GH_USER tag refusal should not name origin" "$tmp/tag.err"
fi
for tag in v2.0.0 v3.0.0; do
    git -C "$tag_repo" show-ref --verify --quiet "refs/tags/$tag" && fail "the archive tree check created local tag $tag"
    if git -C "$tag_repo" cat-file -e "$(git -C "$pusher" rev-parse "$tag^{commit}")" 2>/dev/null; then
        fail "the archive tree check wrote the $tag commit into the local object store"
    fi
done
[[ ! -e "$tag_repo/.git/FETCH_HEAD" ]] || fail "the archive tree check wrote FETCH_HEAD"

# Release archives before package.keep listed doc/ export-ignored the guides, so an exported source tree may lack them.
for guide in doc/AUR.md doc/USAGE.md; do
    if [[ ! -f "$ROOT/$guide" ]]; then
        printf 'SKIP: %s absent (exported source tree), GH_USER guide row not run\n' "$guide"
        continue
    fi
    if grep -Fn 'Without `GH_USER`, the modes that generate a PKGBUILD stop' "$ROOT/$guide"; then
        fail "$guide still says only generating modes stop without GH_USER"
    fi
    grep -Fq '`GH_USER` only overrides the owner' "$ROOT/$guide" || fail "$guide does not say GH_USER only overrides the owner"
done

# README.md and doc/AUR.md promise that local, aur, and git refuse an invalid GitHub owner
# before deleting generated files or writing .gitattributes / aur/PKGBUILD.0, while GH_USER
# from the environment keeps its precedence and invalidates the stamp when changed.
inj_marker="$tmp/owner-inj-marker"
inj_repo="$tmp/owner-inj"
mkdir -p "$inj_repo/bin" "$inj_repo/aur" || exit 1
git -C "$inj_repo" init -q -b master || exit 1
git -C "$inj_repo" config user.email "t@example.com" || exit 1
git -C "$inj_repo" config user.name "t" || exit 1
git -C "$inj_repo" config commit.gpgsign false || exit 1
git -C "$inj_repo" remote add origin 'https://github.com/bad$(touch "$MARKER")/demo.git' || exit 1
printf '#!/bin/sh\necho hi\n' > "$inj_repo/bin/demo" && chmod +x "$inj_repo/bin/demo" || exit 1
printf '1.0.0\n' > "$inj_repo/VERSION" || exit 1
printf '*.bak export-ignore\n' > "$inj_repo/.gitattributes" || exit 1
printf 'dummy\n' > "$inj_repo/app.key" || exit 1
cat > "$inj_repo/aur/aurgen.install.yaml" <<'EOF'
executables:
  source: bin
  destination: usr/bin
  permissions: executable
package:
  url: https://example.org/demo
  source: archive
EOF
git -C "$inj_repo" add bin/demo VERSION .gitattributes app.key || exit 1
git -C "$inj_repo" commit -q -m init || exit 1
printf 'kept-pkgbuild\n' > "$inj_repo/aur/PKGBUILD" || exit 1
printf 'kept-srcinfo\n' > "$inj_repo/aur/.SRCINFO" || exit 1
printf 'kept-pkg\n' > "$inj_repo/aur/demo-1.0.0-1-any.pkg.tar.zst" || exit 1
for mode in local aur git; do
    if (cd "$inj_repo" && MARKER="$inj_marker" GPG_KEY_ID=0123456789ABCDEF0123456789ABCDEF01234567 "$ROOT/bin/aurgen" -n "$mode") >"$tmp/inj-$mode.out" 2>"$tmp/inj-$mode.err"; then
        fail "aurgen $mode accepted a command-substitution GitHub owner" "$tmp/inj-$mode.out"
    fi
    grep -Fq "Invalid GitHub owner" "$tmp/inj-$mode.err" || fail "aurgen $mode did not report the invalid GitHub owner" "$tmp/inj-$mode.err"
    [[ "$(cat "$inj_repo/.gitattributes")" == "*.bak export-ignore" ]] || fail "aurgen $mode rewrote .gitattributes before owner validation" "$inj_repo/.gitattributes"
    [[ ! -e "$inj_repo/aur/PKGBUILD.0" && ! -e "$inj_repo/aur/.PKGBUILD.0.stamp" ]] || fail "aurgen $mode wrote PKGBUILD.0 before owner validation"
    [[ "$(cat "$inj_repo/aur/PKGBUILD")" == "kept-pkgbuild" && "$(cat "$inj_repo/aur/.SRCINFO")" == "kept-srcinfo" && -f "$inj_repo/aur/demo-1.0.0-1-any.pkg.tar.zst" ]] \
        || fail "aurgen $mode deleted generated files before refusing the invalid GitHub owner"
    [[ ! -e "$inj_marker" ]] || fail "aurgen $mode executed the owner command substitution"
done

# GH_USER from the environment overrides an invalid origin owner in both archive and release modes,
# never lets the invalid origin owner into url= or source=, and invalidates the stamp when changed.
if ! (cd "$inj_repo" && GH_USER=good-user "$ROOT/bin/aurgen" -n --dry-run git) >"$tmp/inj-override.out" 2>"$tmp/inj-override.err"; then
    fail "valid GH_USER failed to override an invalid origin owner" "$tmp/inj-override.err"
fi
if grep -Fq 'bad$(' "$inj_repo/aur/dry-run/PKGBUILD.0" "$inj_repo/aur/dry-run/PKGBUILD"; then
    fail "invalid origin owner leaked into generated recipe despite GH_USER override" "$inj_repo/aur/dry-run/PKGBUILD.0"
fi
sed -i '/^  url:/d;/^  source: archive$/d' "$inj_repo/aur/aurgen.install.yaml" || exit 1
for ov in first-owner second-owner; do
    if ! (cd "$inj_repo" && GH_USER="$ov" "$ROOT/bin/aurgen" -n --dry-run git) >"$tmp/inj-$ov.out" 2>"$tmp/inj-$ov.err"; then
        fail "release-mode git dry-run failed with GH_USER=$ov over invalid origin owner" "$tmp/inj-$ov.err"
    fi
    grep -Fxq "url='https://github.com/$ov/demo'" "$inj_repo/aur/dry-run/PKGBUILD.0" \
        || fail "release-mode PKGBUILD.0 did not use GH_USER=$ov over invalid origin owner" "$inj_repo/aur/dry-run/PKGBUILD.0"
done

