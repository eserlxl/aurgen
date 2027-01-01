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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-remote-url.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset GIT_CONFIG GIT_CONFIG_PARAMETERS RELEASE AURGEN_LIB_DIR AURGEN_CONFIG_FILE \
    GH_USER GH_REPO REPO_NAME PKGNAME GPG_KEY_ID DESC MAXDEPTH \
    DRY_RUN NO_WAIT ASCII_ARMOR_DEFAULT SOURCE_DATE_EPOCH \
    AUR_DIR OUT_DIR PKGBUILD PKGBUILD0 SRCINFO AUR_PREVIEW_SRCINFO

repo="$tmp/repo"
stub="$tmp/bin"
real_git="$(command -v git)"
mkdir -p "$stub" "$repo/aur"
printf 'hello\n' > "$repo/README.md"

cat > "$stub/git" <<EOF
#!/bin/bash
if [[ " \$* " == *" ls-remote "* ]]; then
    exit 1
fi
exec "$real_git" "\$@"
EOF
chmod +x "$stub/git"

cat > "$stub/gh" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$stub/gh"

cat > "$repo/aur/aurgen.install.yaml" <<'EOF'
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: []
EOF

"$real_git" -C "$repo" init -q
"$real_git" -C "$repo" config user.email "t@example.com"
"$real_git" -C "$repo" config user.name "t"
"$real_git" -C "$repo" add README.md
"$real_git" -C "$repo" commit -q -m init
"$real_git" -C "$repo" remote add origin "https://github.com/octocat/demo"

check_remote() {
    local remote="$1" pkgname="$2" expected="$3"
    "$real_git" -C "$repo" remote set-url origin "$remote"
    rm -f "$repo/aur/PKGBUILD.0" "$repo/aur/PKGBUILD.HEADER"
    if ! (
        cd "$repo" || exit 1
        export PATH="$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$repo"
        export AUR_DIR="$repo/aur"
        export PKGNAME="$pkgname"
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_MODE=test
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        gen_pkgbuild0
    ) >"$tmp/gen.out" 2>"$tmp/gen.err"; then
        echo "gen_pkgbuild0 failed for $remote"
        cat "$tmp/gen.err"
        exit 1
    fi
    url_line="$(grep -E '^url=' "$repo/aur/PKGBUILD.0" || true)"
    if [[ "$url_line" != "$expected" ]]; then
        echo "url for $remote: ${url_line:-<missing>}"
        exit 1
    fi
}

check_remote "https://github.com/octocat/demo" demo "url='https://github.com/octocat/demo'"
check_remote "https://github.com/octocat/demo.git" demo "url='https://github.com/octocat/demo'"
check_remote "git@github.com:octocat/demo.git" demo "url='https://github.com/octocat/demo'"
check_remote "ssh://git@github.com/octocat/demo.git" demo "url='https://github.com/octocat/demo'"
check_remote "https://github.com/owner/my.tool" my.tool "url='https://github.com/owner/my.tool'"
check_remote "https://github.com/owner/my.tool.git" my.tool "url='https://github.com/owner/my.tool'"
check_remote "git@github.com:owner/my.tool.git" my.tool "url='https://github.com/owner/my.tool'"
