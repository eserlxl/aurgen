#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# shellcheck source-path=SCRIPTDIR
set -uo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-remote-tag.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config"
# shellcheck source=fixture-env.sh
source "$ROOT/tests/fixture-env.sh" || exit 1
mkdir -p "$HOME" "$XDG_CONFIG_HOME"
unset AURGEN_PUSH_TAG AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

bare="$tmp/origin.git"
repo="$tmp/repo"
git init -q --bare "$bare"
mkdir -p "$repo"
git -C "$repo" init -q
git -C "$repo" config user.email "t@example.com"
git -C "$repo" config user.name "t"
printf 'x\n' > "$repo/README.md"
git -C "$repo" add README.md
git -C "$repo" commit -q -m init
git -C "$repo" remote add origin "$bare"
git -C "$repo" tag v1.0.0

export PROJECT_ROOT="$repo"
export PKGVER=1.0.0
export AURGEN_ERROR_LOG="$tmp/err.log"
export color_enabled=0
: >| "$AURGEN_ERROR_LOG"

# shellcheck source=../lib/helpers.sh
source "$ROOT/lib/helpers.sh"
# shellcheck source=../lib/modes/aur.sh
source "$ROOT/lib/modes/aur.sh"

# ls-remote patterns can also match a suffix of another ref.
git -C "$repo" push -q origin HEAD:refs/tags/nested/refs/tags/v1.0.0 || exit 1
if ( aur_require_remote_tag ) >"$tmp/before.out" 2>"$tmp/before.err"; then
    echo "expected failure before the tag is pushed"
    exit 1
fi
grep -F -q "[aur] Tag v1.0.0 is not on origin; push it first: git push origin v1.0.0" "$tmp/before.err" || exit 1

if ! git -C "$repo" push origin v1.0.0 >"$tmp/push.out" 2>"$tmp/push.err"; then
    echo "git push origin v1.0.0 failed"
    cat "$tmp/push.err"
    exit 1
fi

if ! ( aur_require_remote_tag ) >"$tmp/after.out" 2>"$tmp/after.err"; then
    echo "expected success after the tag is on origin"
    cat "$tmp/after.err"
    exit 1
fi

# A transport failure must stop the run even when the tag exists locally.
status=0
(
    git() {
        if [[ "${3:-}" == ls-remote ]]; then
            return 128
        fi
        command git "$@"
    }
    aur_require_remote_tag
) >|"$tmp/transport.out" 2>|"$tmp/transport.err" || status=$?
if (( status != 1 )); then
    echo "expected exit 1 when origin cannot be checked"
    exit 1
fi
grep -F -q "[aur] Could not check origin for tag v1.0.0; see ${AURGEN_ERROR_LOG}" "$tmp/transport.err" || exit 1

# AURGEN_PUSH_TAG=1 pushes the local tag and continues.
git -C "$repo" -c tag.gpgsign=false tag v1.1.0
PKGVER=1.1.0
export AURGEN_PUSH_TAG=1
if ! ( aur_require_remote_tag ) >"$tmp/flag.out" 2>"$tmp/flag.err"; then
    echo "AURGEN_PUSH_TAG=1 should push the local tag and continue"
    cat "$tmp/flag.err"
    exit 1
fi
grep -F -q "[aur] AURGEN_PUSH_TAG=1: pushing tag v1.1.0 to origin" "$tmp/flag.out" || exit 1
if ! git -C "$bare" rev-parse -q --verify refs/tags/v1.1.0 >/dev/null; then
    echo "AURGEN_PUSH_TAG=1 did not push v1.1.0"
    exit 1
fi

# A successful push can be followed by an advertisement of a different commit.
PKGVER=1.1.1
git -C "$repo" commit --allow-empty -qm next || exit 1
git -C "$repo" tag v1.1.1 || exit 1
if (
    git() {
        if [[ "${3:-}" == push ]]; then
            command git -C "$bare" update-ref refs/tags/v1.1.1 refs/tags/v1.0.0
        else
            command git "$@"
        fi
    }
    aur_require_remote_tag
) >|"$tmp/push-mismatch.out" 2>|"$tmp/push-mismatch.err"; then
    echo "archive accepted a different commit after pushing the tag"
    exit 1
fi
grep -F -q "Tag v1.1.1 on origin does not match the local commit" "$tmp/push-mismatch.err" || exit 1

# An archive can use a published tag even when the tag is absent locally.
git -C "$repo" tag -d v1.1.1 >/dev/null || exit 1
( aur_require_remote_tag ) || { echo "archive rejected a remote-only tag"; exit 1; }

# Unset keeps the hint and does not push.
unset AURGEN_PUSH_TAG
git -C "$repo" -c tag.gpgsign=false tag v1.2.0
PKGVER=1.2.0
if ( aur_require_remote_tag ) >"$tmp/unset.out" 2>"$tmp/unset.err"; then
    echo "expected failure when AURGEN_PUSH_TAG is unset"
    exit 1
fi
grep -F -q "[aur] Tag v1.2.0 is not on origin; push it first: git push origin v1.2.0" "$tmp/unset.err" || exit 1
if git -C "$bare" rev-parse -q --verify refs/tags/v1.2.0 >/dev/null; then
    echo "unset AURGEN_PUSH_TAG pushed v1.2.0"
    exit 1
fi

# A value other than 1 keeps the hint.
export AURGEN_PUSH_TAG=yes
git -C "$repo" -c tag.gpgsign=false tag v1.2.1
PKGVER=1.2.1
if ( aur_require_remote_tag ) >"$tmp/other.out" 2>"$tmp/other.err"; then
    echo "expected failure when AURGEN_PUSH_TAG is not 1"
    exit 1
fi
grep -F -q "[aur] Tag v1.2.1 is not on origin; push it first: git push origin v1.2.1" "$tmp/other.err" || exit 1

# Flag set, but no local tag: same hint, no push.
export AURGEN_PUSH_TAG=1
PKGVER=9.9.9
if ( aur_require_remote_tag ) >"$tmp/missing.out" 2>"$tmp/missing.err"; then
    echo "expected failure when the local tag is missing"
    exit 1
fi
grep -F -q "[aur] Tag v9.9.9 is not on origin; push it first: git push origin v9.9.9" "$tmp/missing.err" || exit 1
if git -C "$bare" rev-parse -q --verify refs/tags/v9.9.9 >/dev/null; then
    echo "missing local tag was pushed"
    exit 1
fi

# A remote v-tag cannot satisfy a source generated from a bare local tag.
PKGVER=1.2.3
git -C "$repo" tag 1.2.3
git -C "$repo" push origin HEAD:refs/tags/v1.2.3 >|"$tmp/bare-push.out" 2>|"$tmp/bare-push.err" || exit 1
unset AURGEN_PUSH_TAG
if ( aur_require_remote_tag ) >|"$tmp/bare-before.out" 2>|"$tmp/bare-before.err"; then
    echo "expected failure when only the v-prefixed tag is on origin"
    exit 1
fi
grep -F -q "[aur] Tag 1.2.3 is not on origin; push it first: git push origin 1.2.3" "$tmp/bare-before.err" || exit 1
export AURGEN_PUSH_TAG=1
if ! ( aur_require_remote_tag ) >|"$tmp/bare-flag.out" 2>|"$tmp/bare-flag.err"; then
    echo "AURGEN_PUSH_TAG=1 should push the bare local tag"
    cat "$tmp/bare-flag.err"
    exit 1
fi
grep -F -q "[aur] AURGEN_PUSH_TAG=1: pushing tag 1.2.3 to origin" "$tmp/bare-flag.out" || exit 1
git -C "$bare" rev-parse -q --verify refs/tags/1.2.3 >/dev/null || exit 1
unset AURGEN_PUSH_TAG
if ! ( aur_require_remote_tag ) >|"$tmp/bare-after.out" 2>|"$tmp/bare-after.err"; then
    echo "expected success after the bare tag is on origin"
    exit 1
fi

# With both tags locally, the bare remote tag cannot satisfy the preferred v-tag.
git -C "$repo" tag v1.2.3
git -C "$bare" update-ref -d refs/tags/v1.2.3
if ( aur_require_remote_tag ) >|"$tmp/both.out" 2>|"$tmp/both.err"; then
    echo "expected the v-prefixed tag to take precedence"
    exit 1
fi
grep -F -q "[aur] Tag v1.2.3 is not on origin; push it first: git push origin v1.2.3" "$tmp/both.err" || exit 1

# An existing local archive tag must peel to a commit before it is pushed or accepted.
blob_oid=$(git -C "$repo" rev-parse HEAD:README.md) || exit 1
tree_oid=$(git -C "$repo" rev-parse 'HEAD^{tree}') || exit 1
export AURGEN_PUSH_TAG=1

git -C "$repo" update-ref refs/tags/v1.4.0 "$blob_oid" || exit 1
PKGVER=1.4.0
if ( aur_require_remote_tag ) >|"$tmp/blob-light.out" 2>|"$tmp/blob-light.err"; then
    echo "expected lightweight blob tag to be rejected before pushing"
    exit 1
fi
grep -F -q "[aur] Local tag v1.4.0 does not point to a commit" "$tmp/blob-light.err" || exit 1
if git -C "$bare" rev-parse -q --verify refs/tags/v1.4.0 >/dev/null; then
    echo "lightweight blob tag reached origin"
    exit 1
fi

git -C "$repo" -c tag.gpgsign=false tag -a v1.4.1 "$blob_oid" -m 'blob tag' || exit 1
PKGVER=1.4.1
if ( aur_require_remote_tag ) >|"$tmp/blob-annot.out" 2>|"$tmp/blob-annot.err"; then
    echo "expected annotated blob tag to be rejected before pushing"
    exit 1
fi
grep -F -q "[aur] Local tag v1.4.1 does not point to a commit" "$tmp/blob-annot.err" || exit 1
if git -C "$bare" rev-parse -q --verify refs/tags/v1.4.1 >/dev/null; then
    echo "annotated blob tag reached origin"
    exit 1
fi

git -C "$repo" update-ref refs/tags/v1.4.2 "$tree_oid" || exit 1
PKGVER=1.4.2
if ( aur_require_remote_tag ) >|"$tmp/tree-tag.out" 2>|"$tmp/tree-tag.err"; then
    echo "expected tree tag to be rejected before pushing"
    exit 1
fi
grep -F -q "[aur] Local tag v1.4.2 does not point to a commit" "$tmp/tree-tag.err" || exit 1
if git -C "$bare" rev-parse -q --verify refs/tags/v1.4.2 >/dev/null; then
    echo "tree tag reached origin"
    exit 1
fi

git -C "$repo" push -q origin HEAD:refs/tags/v1.4.3 || exit 1
git -C "$repo" update-ref refs/tags/v1.4.3 "$blob_oid" || exit 1
unset AURGEN_PUSH_TAG
PKGVER=1.4.3
if ( aur_require_remote_tag ) >|"$tmp/blob-remote.out" 2>|"$tmp/blob-remote.err"; then
    echo "expected local blob tag to be rejected even when origin already has the tag"
    exit 1
fi
grep -F -q "[aur] Local tag v1.4.3 does not point to a commit" "$tmp/blob-remote.err" || exit 1

# A signed-tag source passes the verified tag object ID; a local tag that no longer
# matches it must not be pushed.
export AURGEN_PUSH_TAG=1
PKGVER=1.5.0
git -C "$repo" -c tag.gpgsign=false tag -a v1.5.0 -m 'annotated tag' || exit 1
annot_oid=$(git -C "$repo" rev-parse refs/tags/v1.5.0) || exit 1
annot_commit=$(git -C "$repo" rev-parse 'refs/tags/v1.5.0^{commit}') || exit 1
if [[ "$annot_oid" == "$annot_commit" ]]; then
    echo "annotated tag object ID should differ from its commit"
    exit 1
fi
if ( aur_require_remote_tag v1.5.0 "$annot_commit" ) >|"$tmp/changed.out" 2>|"$tmp/changed.err"; then
    echo "expected failure when the local tag differs from the verified object"
    exit 1
fi
grep -F -q "[aur] Local tag v1.5.0 changed after signature verification" "$tmp/changed.err" || exit 1
if git -C "$bare" rev-parse -q --verify refs/tags/v1.5.0 >/dev/null; then
    echo "a tag that changed after verification reached origin"
    exit 1
fi

# The tag's own object ID is pushed and accepted.
if ! ( aur_require_remote_tag v1.5.0 "$annot_oid" ) >|"$tmp/verified.out" 2>|"$tmp/verified.err"; then
    echo "expected the verified annotated tag to be pushed"
    cat "$tmp/verified.err"
    exit 1
fi
grep -F -q "[aur] AURGEN_PUSH_TAG=1: pushing tag v1.5.0 to origin" "$tmp/verified.out" || exit 1
if [[ "$(git -C "$bare" rev-parse -q --verify refs/tags/v1.5.0)" != "$annot_oid" ]]; then
    echo "origin does not hold the verified tag object for v1.5.0"
    exit 1
fi
unset AURGEN_PUSH_TAG

# A pre-receive hook that exits 1 rejects the push and stops the run.
git -C "$repo" -c tag.gpgsign=false tag v1.3.0
PKGVER=1.3.0
export AURGEN_PUSH_TAG=1
git -C "$bare" config core.hooksPath "$bare/hooks"
printf '%s\n' '#!/bin/sh' 'exit 1' >| "$bare/hooks/pre-receive"
chmod +x "$bare/hooks/pre-receive"
if ( aur_require_remote_tag ) >"$tmp/reject.out" 2>"$tmp/reject.err"; then
    echo "expected failure when origin rejects the tag push"
    exit 1
fi
grep -F -q "[aur] Failed to push tag v1.3.0 to origin" "$tmp/reject.err" || exit 1
if git -C "$bare" rev-parse -q --verify refs/tags/v1.3.0 >/dev/null; then
    echo "rejected push left v1.3.0 on origin"
    exit 1
fi
