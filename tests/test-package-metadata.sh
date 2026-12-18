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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-package-metadata.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home"
export XDG_CONFIG_HOME="$tmp/config"
export XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state"
export XDG_CACHE_HOME="$tmp/cache"
export GNUPGHOME="$tmp/gnupg"
export AURGEN_LOG="$tmp/aurgen.log"
export AURGEN_ERROR_LOG="$tmp/aurgen-error.log"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
mkdir -m 700 "$GNUPGHOME"
unset GIT_CONFIG GIT_CONFIG_PARAMETERS AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS
unset GH_USER DRY_RUN _AURGEN_OFFLINE_DRY_RUN RELEASE AURGEN_LIB_DIR

stub="$tmp/bin"
mkdir -p "$stub"
for tool in makepkg updpkgsums curl jq; do
    printf '#!/bin/bash\nexit 0\n' > "$stub/$tool"
    chmod +x "$stub/$tool"
done
cat > "$stub/gh" <<'EOF'
#!/bin/bash
if [[ "$1 $2" == "release upload" ]]; then
    while (( $# > 1 )) && [[ "$1" != --repo ]]; do shift; done
    [[ "$1" == --repo ]] || exit 1
    printf '%s\n' "$2" >> "$XDG_STATE_HOME/upload-repos"
fi
EOF
cat > "$stub/gpg" <<'EOF'
#!/bin/bash
while (( $# > 1 )) && [[ "$1" != --output ]]; do shift; done
[[ "$1" == --output ]] && printf 'test signature\n' > "$2"
EOF
chmod +x "$stub/gh" "$stub/gpg"
export PATH="$stub:$PATH"

fail() {
    echo "$1"
    exit 1
}

new_repo() {
    local repo="$tmp/$1"
    mkdir -p "$repo/aur"
    git -C "$repo" init -q
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" remote add origin "https://example.com/testuser/testpkg.git"
    printf 'all:\n\t@true\n' > "$repo/Makefile"
    printf 'hello\n' > "$repo/README.md"
    git -C "$repo" add Makefile README.md
    git -C "$repo" commit -q -m init
    printf '%s\n' "$repo"
}

run_gen() {
    local repo="$1"
    (
        export PATH="$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$repo"
        export AUR_DIR="$repo/aur"
        export PKGNAME=testpkg
        export AURGEN_ERROR_LOG="$tmp/err.log"
        export AURGEN_MODE=test
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config
        gen_pkgbuild0
    ) >"$tmp/gen.out" 2>"$tmp/gen.err"
}

count_field() {
    local file="$1"
    local field="$2"
    grep -c "^${field}=" "$file" || true
}

repo="$(new_repo meta)"
cat > "$repo/aur/demo.install" <<'EOF'
post_install() {
    true
}
EOF
cat > "$repo/aur/aurgen.install.yaml" <<'EOF'
package:
  name: testpkg
  install: demo.install
  depends:
    - bash
    - git
  optdepends:
    - "bash: the shell"
  makedepends:
    - make
    - gcc
  conflicts:
    - testpkg-old
  provides:
    - testpkg-git
  backup:
    - etc/testpkg/config
EOF

if ! run_gen "$repo"; then
    echo "gen_pkgbuild0 failed with metadata set"
    cat "$tmp/gen.err"
    exit 1
fi

pkgbuild="$repo/aur/PKGBUILD.0"
[[ -f "$pkgbuild" ]] || fail "PKGBUILD.0 was not written"

for field in depends optdepends conflicts provides backup install makedepends; do
    n="$(count_field "$pkgbuild" "$field")"
    if [[ "$n" != 1 ]]; then
        echo "$field appears $n times"
        cat "$pkgbuild"
        exit 1
    fi
done

if ! grep -F -x -q "optdepends=('bash: the shell')" "$pkgbuild"; then
    echo "optdepends item with ': ' was not kept"
    cat "$pkgbuild"
    exit 1
fi
if ! grep -F -x -q "install='demo.install'" "$pkgbuild"; then
    echo "install= was not quoted"
    cat "$pkgbuild"
    exit 1
fi
if ! grep -F -x -q "depends=('bash' 'git')" "$pkgbuild"; then
    echo "depends was not quoted from PKG_DEPENDS"
    cat "$pkgbuild"
    exit 1
fi
if ! grep -F -x -q "conflicts=('testpkg-old')" "$pkgbuild"; then
    echo "conflicts missing"
    cat "$pkgbuild"
    exit 1
fi
if ! grep -F -x -q "provides=('testpkg-git')" "$pkgbuild"; then
    echo "provides missing"
    cat "$pkgbuild"
    exit 1
fi
if ! grep -F -x -q "backup=('etc/testpkg/config')" "$pkgbuild"; then
    echo "backup missing"
    cat "$pkgbuild"
    exit 1
fi
if ! grep -F -x -q "makedepends=('make' 'gcc')" "$pkgbuild"; then
    echo "makedepends did not merge PKG_MAKEDEPENDS without duplicates"
    cat "$pkgbuild"
    exit 1
fi

if ! bash -n "$pkgbuild"; then
    echo "bash -n failed"
    cat "$pkgbuild"
    exit 1
fi

# errexit does not apply inside an if condition, so every check exits explicitly.
# shellcheck disable=SC2154 # the fields come from the sourced PKGBUILD
if ! (
    # shellcheck disable=SC1090
    source "$pkgbuild" || exit 1
    [[ "${optdepends[0]}" == "bash: the shell" ]] || exit 1
    [[ "${depends[0]}" == "bash" && "${depends[1]}" == "git" ]] || exit 1
    [[ "${install}" == "demo.install" ]] || exit 1
    make_count=0
    for dep in "${makedepends[@]}"; do
        [[ "$dep" == "make" ]] && make_count=$((make_count + 1))
    done
    [[ "$make_count" -eq 1 ]] || exit 1
) >"$tmp/src.out" 2>"$tmp/src.err"; then
    echo "sourcing PKGBUILD.0 failed or a field is wrong"
    cat "$tmp/src.err"
    cat "$pkgbuild"
    exit 1
fi

# Runtime and build requirements can each carry both bounds for the same package.
for bounds in 'libfoo>=1 libfoo<2' 'libfoo<2 libfoo>=1'; do
    read -r first second <<< "$bounds"
    cat > "$repo/aur/aurgen.install.yaml" <<EOF
package:
  depends: ["$first", "$second", libfoo, "$first"]
  makedepends: ["$second", libfoo, "$first", "$second"]
EOF
    run_gen "$repo" || fail "gen_pkgbuild0 failed for $bounds"
    grep -Fxq "makedepends=('$second' '$first')" "$pkgbuild" || fail "wrong build constraints for $bounds"
    grep -Fxq "depends=('$first' '$second')" "$pkgbuild" || fail "wrong runtime constraints for $bounds"
done

bare="$(new_repo bare)"
printf 'executables:\n  source: bin\n  destination: usr/bin\n  permissions: "755"\n' > "$bare/aur/aurgen.install.yaml"
if ! run_gen "$bare"; then
    echo "gen_pkgbuild0 failed with no package metadata"
    cat "$tmp/gen.err"
    exit 1
fi
bare_pkg="$bare/aur/PKGBUILD.0"
for field in depends optdepends conflicts provides backup install; do
    n="$(count_field "$bare_pkg" "$field")"
    if [[ "$n" != 0 ]]; then
        echo "unset $field was written"
        cat "$bare_pkg"
        exit 1
    fi
done

missing="$(new_repo missing)"
printf 'package:\n  install: gone.install\n' > "$missing/aur/aurgen.install.yaml"
if run_gen "$missing"; then
    echo "missing install file did not fail"
    cat "$missing/aur/PKGBUILD.0"
    exit 1
fi
if ! grep -F -q "gone.install" "$tmp/gen.err"; then
    echo "missing install failure did not name the file"
    cat "$tmp/gen.err"
    exit 1
fi

# A guarded tool the config lists in optdepends is not a makedepend.
optional="$(new_repo optional)"
mkdir -p "$optional/bin"
printf '#!/bin/bash\nif command -v gh >/dev/null; then\n    gh release view v1\nfi\n' > "$optional/bin/tool.sh"
git -C "$optional" add bin/tool.sh
git -C "$optional" commit -q -m tool
printf 'package:\n  optdepends:\n    - "github-cli: release uploads"\n' > "$optional/aur/aurgen.install.yaml"
if ! run_gen "$optional"; then
    echo "gen_pkgbuild0 failed with optdepends"
    cat "$tmp/gen.err"
    exit 1
fi
md_line="$(grep '^makedepends=' "$optional/aur/PKGBUILD.0")"
if [[ "$md_line" == *"'github-cli'"* ]]; then
    echo "makedepends should drop the optional github-cli, got: $md_line"
    exit 1
fi
if grep -F -q 'optdepends suggestion: github-cli' "$tmp/gen.err"; then
    echo "github-cli is already in optdepends but was suggested again"
    exit 1
fi

# YAML files are data, not a reason to build with jq.
yamlrepo="$(new_repo yamlrepo)"
mkdir -p "$yamlrepo/config"
printf 'name: demo\n' > "$yamlrepo/config/app.yml"
git -C "$yamlrepo" add config/app.yml
git -C "$yamlrepo" commit -q -m yaml
printf 'package:\n  source: release\n' > "$yamlrepo/aur/aurgen.install.yaml"
if ! run_gen "$yamlrepo"; then
    echo "gen_pkgbuild0 failed for the YAML repo"
    cat "$tmp/gen.err"
    exit 1
fi
md_line="$(grep '^makedepends=' "$yamlrepo/aur/PKGBUILD.0" || true)"
if [[ "$md_line" == *"'jq'"* ]]; then
    echo "makedepends took jq from a YAML file: $md_line"
    exit 1
fi

# A tool the config lists in optdepends stays out of depends, even when a script calls it unguarded.
unguarded="$(new_repo unguarded)"
mkdir -p "$unguarded/bin"
printf '#!/bin/bash\ngh release view v1\n' > "$unguarded/bin/tool.sh"
git -C "$unguarded" add bin/tool.sh
git -C "$unguarded" commit -q -m tool
printf 'package:\n  optdepends:\n    - "github-cli: release uploads"\n' > "$unguarded/aur/aurgen.install.yaml"
if ! run_gen "$unguarded"; then
    echo "gen_pkgbuild0 failed with an unguarded optional tool"
    cat "$tmp/gen.err"
    exit 1
fi
dep_line="$(grep '^depends=' "$unguarded/aur/PKGBUILD.0" || true)"
if [[ "$dep_line" == *"'github-cli'"* ]]; then
    echo "depends should drop the optional github-cli, got: $dep_line"
    exit 1
fi
if ! grep -q "^optdepends=('github-cli: release uploads')" "$unguarded/aur/PKGBUILD.0"; then
    echo "optdepends lost github-cli"
    grep '^optdepends=' "$unguarded/aur/PKGBUILD.0"
    exit 1
fi


# Words in prose are not build dependencies: "high " is not gh, "aur" and "git" in
# a README do not need pacman-contrib or git, and naming shellcheck does not need it.
prose="$(new_repo prose)"
printf 'This license applies to high quality software.\n' > "$prose/LICENSE"
printf 'Install from the AUR, or clone it with git. Lint with shellcheck.\n' > "$prose/README.md"
mkdir -p "$prose/bin"
printf '#!/bin/bash\n# lint: shellcheck bin/*.sh\necho ok\n' > "$prose/bin/tool.sh"
git -C "$prose" add LICENSE README.md bin/tool.sh
git -C "$prose" commit -q -m prose
printf 'package:\n  source: release\n' > "$prose/aur/aurgen.install.yaml"
if ! run_gen "$prose"; then
    echo "gen_pkgbuild0 failed for the prose repo"
    cat "$tmp/gen.err"
    exit 1
fi
md_line="$(grep '^makedepends=' "$prose/aur/PKGBUILD.0")"
for word in github-cli pacman-contrib git shellcheck; do
    if [[ "$md_line" == *"'$word'"* ]]; then
        echo "makedepends took $word from prose: $md_line"
        exit 1
    fi
done

# Custom url, epoch, replaces, and options emit into PKGBUILD.0 while archive sources keep GitHub origin URL and GH_USER resolution works end to end.
custom_meta="$(new_repo custom-meta)"
git -C "$custom_meta" remote set-url origin git@github.com:team/custom-meta.git
mkdir -p "$custom_meta/bin"
printf '#!/bin/bash\necho hi\n' > "$custom_meta/bin/tool.sh"
chmod +x "$custom_meta/bin/tool.sh"
git -C "$custom_meta" add bin/tool.sh
git -C "$custom_meta" commit -q -m tool
git -C "$custom_meta" tag -a v1.0.0 -m "v1.0.0"
cat > "$custom_meta/aur/aurgen.install.yaml" <<'EOF'
package:
  name: custom-meta-pkg
  description: Custom metadata package
  url: https://example.org/custom-meta
  epoch: 2
  source: archive
  replaces:
    - old-custom-meta<2.0
  options:
    - "!lto"
    - "!debug"
bin:
  source: bin
  destination: usr/bin
  permissions: executable
EOF
if ! run_gen "$custom_meta"; then
    echo "gen_pkgbuild0 failed for custom url/epoch/replaces/options"
    cat "$tmp/gen.err"
    exit 1
fi
grep -Fxq 'epoch=2' "$custom_meta/aur/PKGBUILD.0" || { echo "PKGBUILD.0 missing epoch=2"; cat "$custom_meta/aur/PKGBUILD.0"; exit 1; }
grep -Fxq "url='https://example.org/custom-meta'" "$custom_meta/aur/PKGBUILD.0" || { echo "PKGBUILD.0 missing custom url"; cat "$custom_meta/aur/PKGBUILD.0"; exit 1; }
grep -Fxq "replaces=('old-custom-meta<2.0')" "$custom_meta/aur/PKGBUILD.0" || { echo "PKGBUILD.0 missing replaces"; cat "$custom_meta/aur/PKGBUILD.0"; exit 1; }
grep -Fxq "options=('!lto' '!debug')" "$custom_meta/aur/PKGBUILD.0" || { echo "PKGBUILD.0 missing options"; cat "$custom_meta/aur/PKGBUILD.0"; exit 1; }
grep -Fq '::https://github.com/' "$custom_meta/aur/PKGBUILD.0" || { echo "archive source used custom homepage url instead of GitHub repo"; cat "$custom_meta/aur/PKGBUILD.0"; exit 1; }
if ! (
    cd "$custom_meta" || exit 1
    PATH="$stub:$PATH" "$ROOT/bin/aurgen" -n --dry-run local
) >"$tmp/custom-cli.out" 2>"$tmp/custom-cli.err"; then
    echo "aurgen --dry-run local failed with custom package.url"
    cat "$tmp/custom-cli.err"
    exit 1
fi
grep -Fxq 'epoch=2' "$custom_meta/aur/dry-run/PKGBUILD" || { echo "dry-run PKGBUILD dropped epoch=2"; cat "$custom_meta/aur/dry-run/PKGBUILD"; exit 1; }
grep -Fxq "url='https://example.org/custom-meta'" "$custom_meta/aur/dry-run/PKGBUILD" || { echo "dry-run PKGBUILD dropped custom url"; cat "$custom_meta/aur/dry-run/PKGBUILD"; exit 1; }

# Release uploads use the source repository even when another account hosts the homepage.
cat > "$custom_meta/aur/aurgen.install.yaml" <<'EOF'
package:
  url: https://github.com/docs-team/manual
  source: release
EOF
if ! (
    cd "$custom_meta" || exit 1
    GPG_KEY_ID=0123456789ABCDEF0123456789ABCDEF01234567 "$ROOT/bin/aurgen" -n --no-wait --non-interactive aur
) >"$tmp/release.out" 2>"$tmp/release.err"; then
    cat "$tmp/release.err"
    fail "aurgen aur failed with a GitHub homepage"
fi
upload_repos=$(sort -u "$XDG_STATE_HOME/upload-repos") || fail "gh did not record a release upload"
[[ "$upload_repos" == team/custom-meta ]] || fail "expected release uploads to team/custom-meta, got '$upload_repos'"
grep -Fxq "url='https://github.com/docs-team/manual'" "$custom_meta/aur/PKGBUILD" || fail "release PKGBUILD dropped the homepage"
