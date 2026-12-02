#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

set -euo pipefail

ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-gitignore.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG GIT_CONFIG_PARAMETERS
unset AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

fail() {
    echo "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        echo "--- $2 ---"
        cat "$2"
    fi
    exit 1
}

stub="$tmp/bin"
real_git="$(command -v git)"
mkdir -p "$stub" "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"

cat > "$stub/git" <<EOF
#!/bin/bash
if [[ " \$* " == *" ls-remote "* ]]; then
    exit 1
fi
exec "$real_git" "\$@"
EOF
chmod +x "$stub/git"
# PKGBUILD.0 generation asks gh for the repo description; never reach GitHub.
printf '#!/bin/bash\nexit 1\n' > "$stub/gh"
chmod +x "$stub/gh"

prepare_repo() {
    local repo="$1"
    "$real_git" init -q -b main "$repo"
    "$real_git" -C "$repo" remote add origin "https://github.com/example/tmpCleaner.git"
}

run_init() {
    local repo="$1"
    local label="$2"
    (
        cd "$repo" || exit 1
        export PATH="$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export AURGEN_ERROR_LOG="$tmp/${label}.errlog"
        export AURGEN_LOG="$tmp/${label}.log"
        export AURGEN_MODE=test
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export DEBUG_LEVEL=0
        export color_enabled=0
        unset PKGNAME
        unset REPO_NAME
        # shellcheck source=../lib/init.sh
        source "$ROOT/lib/init.sh"
        aurgen_init
    ) >"$tmp/${label}.out" 2>"$tmp/${label}.err"
}

fresh="$tmp/fresh"
prepare_repo "$fresh"
run_init "$fresh" fresh || fail "aurgen_init failed on a fresh repo" "$tmp/fresh.err"

ignore="$fresh/aur/.gitignore"
if [[ ! -f "$ignore" ]]; then
    fail "fresh repo: aur/.gitignore was not written" "$tmp/fresh.err"
fi

printf 'pkg\n' > "$fresh/aur/PKGBUILD"
printf 'blob\n' > "$fresh/aur/pkg.tar.gz"

if ! "$real_git" -C "$fresh" check-ignore -q -- aur/pkg.tar.gz; then
    fail "fresh repo: tarball should be ignored" "$ignore"
fi
if ! "$real_git" -C "$fresh" check-ignore -q -- aur/PKGBUILD; then
    fail "fresh repo: generated PKGBUILD should be ignored" "$ignore"
fi
printf 'package:\n' > "$fresh/aur/aurgen.install.yaml"
# check-ignore exits 1 for a path it does not ignore; 128 is a git error, not "tracked".
rc=0
"$real_git" -C "$fresh" check-ignore -q -- aur/aurgen.install.yaml || rc=$?
if (( rc != 1 )); then
    fail "fresh repo: aurgen.install.yaml should be tracked (check-ignore exit $rc)" "$ignore"
fi

# Migrate the config-only default and stage the literal hook alongside the config.
printf '%s\n' '*' '!.gitignore' '!aurgen.install.yaml' > "$ignore"
hook='!hook [ab]*?\post.install'
printf "package:\n  install: '%s'\n" "$hook" > "$fresh/aur/aurgen.install.yaml"
touch "$fresh/aur/$hook" "$fresh/aur/tmpcleaner.install" \
    "$fresh/aur/!hook [ab]extra?\post.install" "$fresh/aur/!hook [ab]*x\post.install"
run_init "$fresh" configured || fail "aurgen_init failed with package.install" "$tmp/configured.err"
"$real_git" -C "$fresh" add -- aur
if ! cmp -s <("$real_git" -C "$fresh" ls-files -z -- aur) \
    <(printf '%s\0' "aur/$hook" aur/.gitignore aur/aurgen.install.yaml); then
    fail "git add should stage only the configured hook, .gitignore and the config" "$ignore"
fi

printf 'package:\n  install: renamed.install\n' > "$fresh/aur/aurgen.install.yaml"
touch "$fresh/aur/renamed.install"
run_init "$fresh" renamed || fail "aurgen_init failed after renaming package.install" "$tmp/renamed.err"
"$real_git" -C "$fresh" add -- aur/renamed.install || fail "renamed hook is ignored" "$ignore"
"$real_git" -C "$fresh" check-ignore --no-index -q -- "aur/$hook" ||
    fail "the previous hook still has an exception" "$ignore"

printf 'package:\n' > "$fresh/aur/aurgen.install.yaml"
run_init "$fresh" removed || fail "aurgen_init failed after removing package.install" "$tmp/removed.err"
cmp -s "$ignore" "$ROOT/aur/.gitignore" || fail "removing package.install should restore the default template" "$ignore"

# A file written by an older aurgen (which kept PKGBUILD, .SRCINFO and *.install) is upgraded.
legacy="$tmp/legacy"
prepare_repo "$legacy"
mkdir -p "$legacy/aur"
printf '%s\n' '*' '!.gitignore' '!PKGBUILD' '!.SRCINFO' '!*.install' '!aurgen.install.yaml' > "$legacy/aur/.gitignore"
run_init "$legacy" legacy || fail "aurgen_init failed on the old aur/.gitignore" "$tmp/legacy.err"
printf 'pkg\n' > "$legacy/aur/PKGBUILD"
touch "$legacy/aur/tmpcleaner.install"
if ! "$real_git" -C "$legacy" check-ignore -q -- aur/PKGBUILD ||
    ! "$real_git" -C "$legacy" check-ignore -q -- aur/tmpcleaner.install; then
    fail "old aur/.gitignore was not upgraded" "$legacy/aur/.gitignore"
fi

custom="$tmp/custom"
prepare_repo "$custom"
mkdir -p "$custom/aur"
cp "$ROOT/aur/.gitignore" "$custom/aur/.gitignore"
printf '!keep-me\n' >> "$custom/aur/.gitignore"
cp "$custom/aur/.gitignore" "$tmp/custom-rules"
printf 'package:\n  install: custom.install\n' > "$custom/aur/aurgen.install.yaml"
touch "$custom/aur/custom.install"
run_init "$custom" custom || fail "aurgen_init failed when aur/.gitignore already exists" "$tmp/custom.err"
if ! cmp -s "$tmp/custom-rules" "$custom/aur/.gitignore"; then
    fail "existing aur/.gitignore was overwritten" "$custom/aur/.gitignore"
fi
