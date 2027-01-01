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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-pkgbuild0-stamp.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data"
export XDG_STATE_HOME="$tmp/state" XDG_CACHE_HOME="$tmp/cache"
unset RELEASE AURGEN_LIB_DIR AURGEN_LOG AURGEN_ERROR_LOG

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
mkdir -p "$stub" "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" || exit 1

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

printf '#!/bin/bash\nexit 0\n' > "$stub/makepkg"
chmod +x "$stub/makepkg"

prepare_repo() {
    local repo="$1"
    mkdir -p "$repo/aur"
    "$real_git" -C "$repo" init -q -b main
    "$real_git" -C "$repo" config user.email "t@example.com"
    "$real_git" -C "$repo" config user.name "t"
    printf 'hello\n' > "$repo/README.md"
    "$real_git" -C "$repo" add README.md
    "$real_git" -C "$repo" commit -q -m init
    "$real_git" -C "$repo" remote add origin "https://github.com/example/tmpCleaner.git"
}

write_config() {
    local repo="$1"
    local description="$2"
    cat > "$repo/aur/aurgen.install.yaml" <<EOF
package:
  description: ${description}
EOF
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
        export AURGEN_MODE=aur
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

pkgdesc_of() {
    grep -E '^pkgdesc=' "$1" || true
}

mapping="$tmp/mapping"
prepare_repo "$mapping"
write_config "$mapping" "mapping"
printf '#!/bin/bash\nexampletool\n' > "$mapping/tool.sh"
"$real_git" -C "$mapping" add tool.sh
mkdir "$tmp/alternate"
cp -R "$ROOT/lib" "$tmp/alternate/"
ROOT="$tmp/alternate" run_init "$mapping" unmapped || fail "initial mapping run failed" "$tmp/unmapped.err"
sed -i '/^        make) echo/i\        exampletool) echo "imagemagick" ;;' "$tmp/alternate/lib/tool-mapping.sh"
ROOT="$tmp/alternate" run_init "$mapping" mapped || fail "mapping refresh failed" "$tmp/mapped.err"
grep -Fxq "depends=('bash' 'imagemagick')" "$mapping/aur/PKGBUILD.0" || fail "updated mapping did not reach depends"

# Old stamps record the inputs only. The writer finishes the template first.
legacy="$mapping/aur/.PKGBUILD.0.stamp"
sed -i '/^mapping /d' "$legacy"
ROOT="$tmp/alternate" run_init "$mapping" legacy || fail "legacy stamp refresh failed" "$tmp/legacy.err"
grep -q '^mapping ' "$legacy" || fail "an unedited legacy template kept its old stamp"
sed -i '/^mapping /d' "$legacy"
printf '# hand edit\n' >> "$mapping/aur/PKGBUILD.0"
touch -t 200001010000 "$legacy"
write_config "$mapping" "changed"
ROOT="$tmp/alternate" run_init "$mapping" edited || fail "legacy hand edit check failed" "$tmp/edited.err"
grep -Fxq '# hand edit' "$mapping/aur/PKGBUILD.0" || fail "overwrote a hand edit to a legacy template"

# Kill the writer just before it publishes the completed stamp.
interrupted="$tmp/interrupted"
prepare_repo "$interrupted"
write_config "$interrupted" before
(
    mv() {
        if [[ "${!#}" == */.PKGBUILD.0.stamp && -s "${*: -2:1}" ]]; then
            kill -KILL "$BASHPID"
        fi
        command mv "$@"
    }
    run_init "$interrupted" stopped
) && fail "missed the final stamp write"
[[ -s "$interrupted/aur/PKGBUILD.0" && -f "$interrupted/aur/.PKGBUILD.0.stamp" && ! -s "$interrupted/aur/.PKGBUILD.0.stamp" ]] ||
    fail "interruption left a generated template looking hand-written"
write_config "$interrupted" after
run_init "$interrupted" retry || fail "retry after interruption failed" "$tmp/retry.err"
[[ "$(pkgdesc_of "$interrupted/aur/PKGBUILD.0")" == "pkgdesc='after'" ]] || fail "retry reused interrupted template"

repo="$tmp/repo"
prepare_repo "$repo"
write_config "$repo" "alpha desc"
printf 'all:\n\t@true\n' >| "$repo/Makefile"
git -C "$repo" add Makefile
run_init "$repo" first || fail "first aurgen_init failed" "$tmp/first.err"
if grep -qF '[FATAL]' "$tmp/first.err"; then
    fail "untagged aurgen_init emitted spurious [FATAL] on stderr" "$tmp/first.err"
fi
if [[ -f "$tmp/first.errlog" ]] && grep -qF '[FATAL]' "$tmp/first.errlog"; then
    fail "untagged aurgen_init logged spurious [FATAL]" "$tmp/first.errlog"
fi

pkg="$repo/aur/PKGBUILD.0"
[[ -f "$pkg" ]] || fail "PKGBUILD.0 was not written" "$tmp/first.err"
[[ -f "$repo/aur/.PKGBUILD.0.stamp" ]] || fail "stamp was not written" "$tmp/first.err"
[[ "$(pkgdesc_of "$pkg")" == "pkgdesc='alpha desc'" ]] || fail "first pkgdesc should be alpha desc" "$pkg"
[[ ! -e "$repo/aur/PKGBUILD.0.bak" ]] || fail "first run should not write PKGBUILD.0.bak"
if grep -qF 'check() {' "$pkg"; then
    fail "Makefile without check target should not generate check()" "$pkg"
fi

before=$(sha256sum "$pkg")
run_init "$repo" same || fail "unchanged aurgen_init failed" "$tmp/same.err"
after=$(sha256sum "$pkg")
[[ "$before" == "$after" ]] || fail "unchanged config regenerated PKGBUILD.0" "$pkg"
[[ ! -e "$repo/aur/PKGBUILD.0.bak" ]] || fail "unchanged config wrote PKGBUILD.0.bak"

write_config "$repo" "beta desc"
mkdir "$tmp/elsewhere"
ln -s "$tmp/elsewhere" "$repo/aur/PKGBUILD.0.bak"
run_init "$repo" changed || fail "aurgen_init after description change failed" "$tmp/changed.err"
[[ "$(pkgdesc_of "$pkg")" == "pkgdesc='beta desc'" ]] || fail "pkgdesc should follow the new description" "$pkg"
[[ -f "$repo/aur/PKGBUILD.0.bak" ]] || fail "changed config should back up PKGBUILD.0"
[[ -z "$(ls -A "$tmp/elsewhere")" ]] || fail "the backup went through a link"
grep -qF "pkgdesc='alpha desc'" "$repo/aur/PKGBUILD.0.bak" || fail "backup should keep the previous pkgdesc" "$repo/aur/PKGBUILD.0.bak"
grep -qF "backed up as PKGBUILD.0.bak" "$tmp/changed.out" || fail "missing regeneration warning" "$tmp/changed.out"

printf 'personal template backup\n' >| "$repo/aur/PKGBUILD.0.bak"
printf '\n# stamp-header-marker\n' >> "$repo/aur/PKGBUILD.HEADER"
run_init "$repo" header || fail "aurgen_init after header change failed" "$tmp/header.err"
grep -qF 'stamp-header-marker' "$pkg" || fail "changed header should be copied into PKGBUILD.0" "$pkg"
grep -qF "pkgdesc='beta desc'" "$repo/aur/PKGBUILD.0.bak" || fail "header change should back up the previous PKGBUILD.0" "$repo/aur/PKGBUILD.0.bak"

grep -Fxq 'personal template backup' "$repo/aur/PKGBUILD.0.bak.saved.1" || fail "lost an edited template backup"

# Adding a Makefile check target must invalidate the cache exactly once.
printf '\ncheck:\n\t@true\n' >> "$repo/Makefile"
run_init "$repo" makecheck || fail "aurgen_init after Makefile change failed" "$tmp/makecheck.err"
grep -qxF 'check() {' "$pkg" || fail "new check target should generate check()" "$pkg"
grep -qxF '    make check' "$pkg" || fail "check() should call make check" "$pkg"
grep -qF 'Makefile' "$tmp/makecheck.out" || fail "regeneration warning should name Makefile" "$tmp/makecheck.out"
rm -f "$repo/aur/PKGBUILD.0.bak"
before=$(sha256sum "$pkg")
run_init "$repo" makesame || fail "aurgen_init with unchanged Makefile failed" "$tmp/makesame.err"
after=$(sha256sum "$pkg")
[[ "$before" == "$after" ]] || fail "unchanged Makefile regenerated PKGBUILD.0" "$pkg"
[[ ! -e "$repo/aur/PKGBUILD.0.bak" ]] || fail "unchanged Makefile wrote PKGBUILD.0.bak"

# Scanned source edits must refresh dependencies once, even between release tags.
scanned="$tmp/scanned"
prepare_repo "$scanned"
write_config "$scanned" "scanned desc"
mkdir -p "$scanned/doc"
attrs="$scanned/.gitattributes"
printf '*.png binary\n' > "$attrs"
printf '#!/bin/bash\nprintf hello\\n\n' >| "$scanned/tool script.sh"
for file in doc/notes.txt aur/notes.txt .notes; do
    printf 'before\n' >| "$scanned/$file"
done
"$real_git" -C "$scanned" add -- 'tool script.sh' doc/notes.txt aur/notes.txt .notes .gitattributes
"$real_git" -C "$scanned" commit -q -m sources
"$real_git" -C "$scanned" tag -a v1.0.0 -m v1.0.0
run_init "$scanned" scannedfirst || fail "scanned source setup failed" "$tmp/scannedfirst.err"
scanned_pkg="$scanned/aur/PKGBUILD.0"
if grep -qF "'jq'" < <(grep -E '^depends=' "$scanned_pkg"); then
    fail "initial script should not depend on jq" "$scanned_pkg"
fi
printf 'jq --version\n' >> "$scanned/tool script.sh"
"$real_git" -C "$scanned" add -- 'tool script.sh'
"$real_git" -C "$scanned" commit -q -m 'use jq'
run_init "$scanned" scannedchanged || fail "aurgen_init after committed script edit failed" "$tmp/scannedchanged.err"
[[ -f "$scanned/aur/PKGBUILD.0.bak" ]] || fail "script edit should back up PKGBUILD.0"
grep -qF "'jq'" < <(grep -E '^depends=' "$scanned_pkg") || fail "edited script should add jq to depends" "$scanned_pkg"
grep -qF 'scanned source files' "$tmp/scannedchanged.out" || fail "warning should name scanned source files" "$tmp/scannedchanged.out"
rm -f "$scanned/aur/PKGBUILD.0.bak"
before=$(sha256sum "$scanned_pkg")
run_init "$scanned" scannedsame || fail "aurgen_init with unchanged script failed" "$tmp/scannedsame.err"
[[ "$before" == "$(sha256sum "$scanned_pkg")" ]] || fail "unchanged script regenerated PKGBUILD.0" "$scanned_pkg"
[[ ! -e "$scanned/aur/PKGBUILD.0.bak" ]] || fail "unchanged script wrote PKGBUILD.0.bak"

# The archive rules follow excluded tracked paths even when the template is current.
attrs_before=$(sha256sum "$attrs")
printf 'before\n' > "$scanned/design.pem"
"$real_git" -C "$scanned" add -- design.pem
dry_run=1 run_init "$scanned" designpreview || fail "dry run after adding design.pem failed" "$tmp/designpreview.err"
[[ "$(sha256sum "$attrs")" == "$attrs_before" ]] || fail "dry run changed .gitattributes" "$attrs"
run_init "$scanned" designadd || fail "aurgen_init after adding design.pem failed" "$tmp/designadd.err"
grep -Fxq '/design.pem export-ignore' "$attrs" || fail "missing managed rule for design.pem" "$attrs"
[[ ! -e "$scanned/aur/PKGBUILD.0.bak" ]] || fail "tracking design.pem regenerated PKGBUILD.0"

# Content-only edits to excluded paths keep both the template and the archive rules current.
touch -t 200001010000 "$attrs"
attrs_mtime=$(stat -c %y "$attrs")
for file in design.pem doc/notes.txt aur/notes.txt .notes; do
    printf 'after\n' >| "$scanned/$file"
    "$real_git" -C "$scanned" add -- "$file"
    run_init "$scanned" excluded || fail "aurgen_init after excluded file edit failed" "$tmp/excluded.err"
    [[ "$before" == "$(sha256sum "$scanned_pkg")" ]] || fail "$file edit regenerated PKGBUILD.0" "$scanned_pkg"
    [[ ! -e "$scanned/aur/PKGBUILD.0.bak" ]] || fail "$file edit wrote PKGBUILD.0.bak"
done
[[ "$(stat -c %y "$attrs")" == "$attrs_mtime" ]] || fail "excluded content edit rewrote .gitattributes"

"$real_git" -C "$scanned" rm -q --cached -- design.pem
run_init "$scanned" designremove || fail "aurgen_init after untracking design.pem failed" "$tmp/designremove.err"
[[ "$(sha256sum "$attrs")" == "$attrs_before" ]] || fail "untracking design.pem did not restore the archive rules" "$attrs"
[[ ! -e "$scanned/aur/PKGBUILD.0.bak" ]] || fail "untracking design.pem regenerated PKGBUILD.0"

# A staged source edit also invalidates the stamp before it is committed.
printf '# staged source edit\n' >> "$scanned/tool script.sh"
"$real_git" -C "$scanned" add -- 'tool script.sh'
run_init "$scanned" scannedstaged || fail "aurgen_init after staged script edit failed" "$tmp/scannedstaged.err"
[[ -f "$scanned/aur/PKGBUILD.0.bak" ]] || fail "staged script edit should back up PKGBUILD.0"

# A non-ASCII name must reach the index lookup unquoted, or its edits never change the stamp.
# The text of a license file decides license=, so its edits count too, also in Markdown.
printf '#!/bin/bash\nprintf hi\\n\n' >| "$scanned/café.sh"
printf 'terms\n' >| "$scanned/LICENSE.md"
"$real_git" -C "$scanned" add -- 'café.sh' LICENSE.md
"$real_git" -C "$scanned" commit -q -m 'add café.sh and LICENSE.md'
run_init "$scanned" cafeadd || fail "aurgen_init after adding café.sh failed" "$tmp/cafeadd.err"
for file in café.sh LICENSE.md; do
    rm -f "$scanned/aur/PKGBUILD.0.bak"
    printf '# content change\n' >> "$scanned/$file"
    "$real_git" -C "$scanned" commit -q -am "edit $file"
    run_init "$scanned" contentedit || fail "aurgen_init after editing $file failed" "$tmp/contentedit.err"
    [[ -f "$scanned/aur/PKGBUILD.0.bak" ]] || fail "an edit of $file should regenerate PKGBUILD.0"
done

plain="$tmp/plain"
prepare_repo "$plain"
write_config "$plain" "kept desc"
run_init "$plain" plain || fail "stamp-less setup aurgen_init failed" "$tmp/plain.err"
[[ ! -e "$plain/.gitattributes" ]] || fail "aurgen_init created .gitattributes"
rm -f "$plain/aur/.PKGBUILD.0.stamp"
write_config "$plain" "replaced desc"
printf '  keep: [README.md]\n  exclude: [tool.sh]\n' >> "$plain/aur/aurgen.install.yaml"
printf '*.png binary\n' > "$plain/.gitattributes"
printf '#!/bin/bash\njq --version\n' >| "$plain/tool.sh"
"$real_git" -C "$plain" add tool.sh
run_init "$plain" nostamp || fail "aurgen_init with no stamp failed" "$tmp/nostamp.err"
[[ "$(pkgdesc_of "$plain/aur/PKGBUILD.0")" == "pkgdesc='kept desc'" ]] || fail "stamp-less PKGBUILD.0 was regenerated" "$plain/aur/PKGBUILD.0"
[[ ! -e "$plain/aur/PKGBUILD.0.bak" ]] || fail "stamp-less PKGBUILD.0 was backed up"
[[ ! -e "$plain/aur/.PKGBUILD.0.stamp" ]] || fail "stamp-less PKGBUILD.0 gained a stamp"
grep -Fxq '/README.md -export-ignore' "$plain/.gitattributes" || fail "missing package.keep override for README.md" "$plain/.gitattributes"
grep -Fxq '/tool.sh export-ignore' "$plain/.gitattributes" || fail "missing package.exclude rule for tool.sh" "$plain/.gitattributes"

# A hand-written PKGBUILD.0 that fails validation (a non-GitHub url= without package.url)
# is replaced, but its only copy must survive the next stamp-driven regeneration.
hand="$tmp/handwritten"
prepare_repo "$hand"
write_config "$hand" "hand desc"
cat > "$hand/aur/PKGBUILD.0" <<'EOF'
pkgname=tmpcleaner
pkgver=1.0.0
pkgrel=1
pkgdesc='hand-written template'
arch=('any')
url="https://example.org/tool"
license=('MIT')
source=()
package() {
    install -Dm755 tool "$pkgdir/usr/bin/tool"
}
EOF
cp "$hand/aur/PKGBUILD.0" "$tmp/handwritten.want"
run_init "$hand" hand1 || fail "aurgen_init with an invalid hand-written PKGBUILD.0 failed" "$tmp/hand1.err"
grep -qF "pkgdesc='hand desc'" "$hand/aur/PKGBUILD.0" || fail "the invalid hand-written PKGBUILD.0 was not regenerated" "$hand/aur/PKGBUILD.0"
grep -qF 'saved as PKGBUILD.0.handwritten,' "$tmp/hand1.out" || fail "the warning should name PKGBUILD.0.handwritten" "$tmp/hand1.out"
grep -qF 'failed validation (url)' "$tmp/hand1.out" || fail "the warning should name the failed url field" "$tmp/hand1.out"
printf 'edited README\n' >| "$hand/README.md"
run_init "$hand" hand2 || fail "aurgen_init after a README edit failed" "$tmp/hand2.err"
[[ -f "$hand/aur/PKGBUILD.0.bak" ]] || fail "the README edit should regenerate the stamped template" "$tmp/hand2.out"
cmp -s "$tmp/handwritten.want" "$hand/aur/PKGBUILD.0.handwritten" \
    || fail "the hand-written PKGBUILD.0 was lost after a stamp-driven regeneration" "$hand/aur/PKGBUILD.0.handwritten"
# A second invalid hand-written file never overwrites the first copy.
rm -f "$hand/aur/.PKGBUILD.0.stamp"
sed 's/hand-written template/second hand-written template/' "$tmp/handwritten.want" >| "$hand/aur/PKGBUILD.0"
run_init "$hand" hand3 || fail "aurgen_init with a second invalid hand-written PKGBUILD.0 failed" "$tmp/hand3.err"
cmp -s "$tmp/handwritten.want" "$hand/aur/PKGBUILD.0.handwritten" || fail "a second hand-written file overwrote PKGBUILD.0.handwritten"
grep -qF 'second hand-written template' "$hand/aur/PKGBUILD.0.handwritten.1" 2>/dev/null \
    || fail "the second hand-written file should be saved as PKGBUILD.0.handwritten.1" "$tmp/hand3.out"
grep -qF 'saved as PKGBUILD.0.handwritten.1,' "$tmp/hand3.out" || fail "the warning should name PKGBUILD.0.handwritten.1" "$tmp/hand3.out"

# A new release tag must reach pkgver: the cached PKGBUILD.0 kept the old one.
tagged="$tmp/tagged"
prepare_repo "$tagged"
write_config "$tagged" "tag desc"
"$real_git" -C "$tagged" tag -a v1.9.2 -m v1.9.2
run_init "$tagged" tag1 || fail "aurgen_init at v1.9.2 failed" "$tmp/tag1.err"
grep -qx 'pkgver=1.9.2' "$tagged/aur/PKGBUILD.0" || fail "pkgver should be 1.9.2" "$tagged/aur/PKGBUILD.0"
"$real_git" -C "$tagged" commit -q --allow-empty -m next
"$real_git" -C "$tagged" tag -a v1.10.0 -m v1.10.0
run_init "$tagged" tag2 || fail "aurgen_init at v1.10.0 failed" "$tmp/tag2.err"
grep -qx 'pkgver=1.10.0' "$tagged/aur/PKGBUILD.0" || fail "a new tag should regenerate pkgver" "$tagged/aur/PKGBUILD.0"

# An aurgen upgrade changes generator output, so it regenerates too.
before=$(sha256sum "$tagged/aur/.PKGBUILD.0.stamp")
rm -f "$tagged/aur/PKGBUILD.0.bak"
AURGEN_VERSION=99.0.0 run_init "$tagged" upgraded || fail "aurgen_init after upgrade failed" "$tmp/upgraded.err"
after=$(sha256sum "$tagged/aur/.PKGBUILD.0.stamp")
[[ "$before" != "$after" ]] || fail "aurgen upgrade should change the stamp"
[[ -f "$tagged/aur/PKGBUILD.0.bak" ]] || fail "aurgen upgrade should regenerate PKGBUILD.0" "$tmp/upgraded.out"

# Without a tag, pkgver comes from VERSION, so a bump must regenerate PKGBUILD.0.
versioned="$tmp/versioned"
prepare_repo "$versioned"
write_config "$versioned" "version desc"
printf '1.0.0\n' > "$versioned/VERSION"
run_init "$versioned" ver1 || fail "aurgen_init at VERSION 1.0.0 failed" "$tmp/ver1.err"
grep -qx 'pkgver=1.0.0' "$versioned/aur/PKGBUILD.0" || fail "pkgver should be 1.0.0" "$versioned/aur/PKGBUILD.0"
printf '1.1.0\n' > "$versioned/VERSION"
run_init "$versioned" ver2 || fail "aurgen_init at VERSION 1.1.0 failed" "$tmp/ver2.err"
grep -qx 'pkgver=1.1.0' "$versioned/aur/PKGBUILD.0" || fail "a new VERSION should regenerate pkgver" "$versioned/aur/PKGBUILD.0"

# Required fields do not make an unclosed source array valid bash.
(
    AUR_DIR="$tmp"
    cp "$pkg" "$AUR_DIR/PKGBUILD.0"
    printf '\nsource=(\n' >> "$AUR_DIR/PKGBUILD.0"
    warn() {
        printf '%s\n' "$*"
    }
    # shellcheck source=../lib/check-pkgbuild0.sh
    source "$ROOT/lib/check-pkgbuild0.sh"
    if check_pkgbuild0; then
        exit 1
    else
        [[ $? -eq 1 ]]
    fi
) >| "$tmp/syntax.out" 2>| "$tmp/syntax.err" || fail "check_pkgbuild0 should reject an unclosed source array with status 1" "$tmp/syntax.err"
grep -qF 'has a syntax error' "$tmp/syntax.err" || fail "missing syntax error warning" "$tmp/syntax.err"

# gen_pkgbuild0 must ignore stray positional arguments instead of writing config files to $1.
no_cfg="$tmp/no-cfg"
prepare_repo "$no_cfg"
(
    cd "$no_cfg" || exit 1
    export PATH="$stub:$PATH"
    export LIB_INSTALL_DIR="$ROOT/lib"
    export AURGEN_ERROR_LOG="$tmp/nocfg.errlog"
    export AURGEN_LOG="$tmp/nocfg.log"
    export AURGEN_MODE=lint
    export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
    export DEBUG_LEVEL=0
    export color_enabled=0
    unset PKGNAME
    unset REPO_NAME
    # shellcheck source=../lib/init.sh
    source "$ROOT/lib/init.sh"
    aurgen_init
    # shellcheck source=../lib/gen-pkgbuild0.sh
    source "$ROOT/lib/gen-pkgbuild0.sh"
    AURGEN_MODE="test"
    gen_pkgbuild0 "$tmp/stray-config-arg"
) >"$tmp/nocfg.out" 2>"$tmp/nocfg.err" || fail "gen_pkgbuild0 with extra arg failed" "$tmp/nocfg.err"
[[ ! -e "$tmp/stray-config-arg" ]] || fail "gen_pkgbuild0 forwarded \$1 to config generator"
[[ -f "$no_cfg/aur/aurgen.install.yaml" ]] || fail "gen_pkgbuild0 did not create default aurgen.install.yaml"
[[ -f "$no_cfg/aur/aurgen.install.yaml.example" ]] || fail "gen_pkgbuild0 did not create aurgen.install.yaml.example"

# pkgbuild0_input_stamp must track README.md edits and configured package.install file presence.
ri_stub="$tmp/ri-stub"
mkdir -p "$ri_stub"
cat > "$ri_stub/gh" <<'EOF'
#!/bin/bash
exit 1
EOF
chmod +x "$ri_stub/gh"

ri="$tmp/readme-install"
mkdir -p "$ri/aur" "$ri/bin"
printf '#!/bin/bash\nexit 0\n' > "$ri/bin/app"
chmod +x "$ri/bin/app"
printf 'Initial README summary\n' > "$ri/README.md"
cat > "$ri/aur/aurgen.install.yaml" <<'EOF'
package:
  name: rmpkg
  check: false
  install: hand.install
  install_messages:
    post_install:
      - "echo hi"
EOF
"$real_git" -C "$ri" init -q
"$real_git" -C "$ri" config user.email "t@example.com"
"$real_git" -C "$ri" config user.name "t"
"$real_git" -C "$ri" remote add origin "https://github.com/testuser/rmpkg.git"
"$real_git" -C "$ri" add README.md bin/app
"$real_git" -C "$ri" commit -q -m init

run_ri_init() {
    local err_file="$1"
    (
        cd "$ri" || exit 1
        export PATH="$ri_stub:$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export AURGEN_ERROR_LOG="$tmp/ri.errlog"
        export AURGEN_LOG="$tmp/ri.log"
        export AURGEN_MODE=local
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export DEBUG_LEVEL=0
        export color_enabled=0
        export dry_run="${dry_run:-0}"
        unset PKGNAME REPO_NAME GH_USER
        # shellcheck source=../lib/init.sh
        source "$ROOT/lib/init.sh"
        aurgen_init
    ) >"$tmp/ri.out" 2>"$err_file"
}

run_ri_init "$tmp/ri1.err" || fail "initial aurgen_init failed for README/install stamp test" "$tmp/ri1.err"
grep -Fq "pkgdesc='Initial README summary'" "$ri/aur/PKGBUILD.0" || fail "initial PKGBUILD.0 missing README pkgdesc" "$ri/aur/PKGBUILD.0"
grep -Fq "install='hand.install'" "$ri/aur/PKGBUILD.0" || fail "initial PKGBUILD.0 did not honor configured hand.install" "$ri/aur/PKGBUILD.0"

# Removing the generated configured scriptlet leaves aur/hand.install absent and triggers regeneration.
mv -- "$ri/aur/hand.install" "$tmp/expected.install" || fail "initial generated install scriptlet is missing"
run_ri_init "$tmp/missing-hook.err" || fail "aurgen_init failed after removing the generated scriptlet" "$tmp/missing-hook.err"
cmp -s "$tmp/expected.install" "$ri/aur/hand.install" || fail "aurgen_init did not recreate the generated install scriptlet"
rm -f "$ri/aur/PKGBUILD.0.bak"

run_ri_init "$tmp/ri2.err" || fail "unchanged aurgen_init failed" "$tmp/ri2.err"
[[ ! -e "$ri/aur/PKGBUILD.0.bak" ]] || fail "unchanged README/install triggered PKGBUILD.0 regeneration"

printf 'Updated README summary\n' >| "$ri/README.md"
run_ri_init "$tmp/ri3.err" || fail "aurgen_init failed after README.md edit" "$tmp/ri3.err"
[[ -f "$ri/aur/PKGBUILD.0.bak" ]] || fail "README.md edit did not invalidate .PKGBUILD.0.stamp"
grep -Fq "pkgdesc='Updated README summary'" "$ri/aur/PKGBUILD.0" || fail "README.md edit did not update PKGBUILD.0"
rm -f "$ri/aur/PKGBUILD.0.bak"

printf 'unrelated note\n' >| "$ri/aur/unrelated.txt"
run_ri_init "$tmp/ri4.err" || fail "aurgen_init failed after unrelated aur/ note" "$tmp/ri4.err"
[[ ! -e "$ri/aur/PKGBUILD.0.bak" ]] || fail "unrelated aur/unrelated.txt invalidated .PKGBUILD.0.stamp"

# Remove aur/hand.install and run a dry-run first (stamp records hand.install absent in aur/),
# then create aur/hand.install to verify pkgbuild0_has_configured_install invalidates the stamp.
rm -f "$ri/aur/hand.install" "$ri/aur/PKGBUILD.0" "$ri/aur/.PKGBUILD.0.stamp"
(dry_run=1 run_ri_init "$tmp/ri-dry1.err") || fail "dry-run aurgen_init failed without aur/hand.install" "$tmp/ri-dry1.err"
grep -Fq "install='hand.install'" "$ri/aur/dry-run/PKGBUILD.0" || fail "dry-run PKGBUILD.0 did not honor configured hand.install" "$ri/aur/dry-run/PKGBUILD.0"
[[ -f "$ri/aur/dry-run/hand.install" && ! -e "$ri/aur/hand.install" ]] || fail "dry-run did not isolate generated hand.install"

printf 'post_install() { :; }\n' >| "$ri/aur/hand.install"
(dry_run=1 run_ri_init "$tmp/ri-dry2.err") || fail "dry-run aurgen_init failed after creating aur/hand.install" "$tmp/ri-dry2.err"
[[ -f "$ri/aur/dry-run/PKGBUILD.0.bak" ]] || fail "creating configured aur/hand.install did not invalidate .PKGBUILD.0.stamp"
rm -rf "$ri/aur/dry-run"

run_ri_init "$tmp/ri5.err" || fail "aurgen_init failed with existing aur/hand.install" "$tmp/ri5.err"
[[ "$(cat "$ri/aur/hand.install")" == 'post_install() { :; }' ]] || fail "existing aur/hand.install was overwritten"
rm -f "$ri/aur/PKGBUILD.0.bak"

rm -f "$ri/aur/hand.install"
run_ri_init "$tmp/ri6.err" || fail "aurgen_init failed after removing aur/hand.install" "$tmp/ri6.err"
[[ -f "$ri/aur/PKGBUILD.0.bak" ]] || fail "removing configured aur/hand.install did not invalidate .PKGBUILD.0.stamp"
grep -Fq "install='hand.install'" "$ri/aur/PKGBUILD.0" || fail "removing aur/hand.install did not keep configured install= in PKGBUILD.0"
cmp -s "$tmp/expected.install" "$ri/aur/hand.install" || fail "removing aur/hand.install did not regenerate aur/hand.install"
rm -f "$ri/aur/PKGBUILD.0.bak"

# A moved or renamed repository changes url= and the owner, so the origin URL is part of the stamp.
origin_credential=synthetic-origin-token
"$real_git" -C "$ri" remote set-url origin "https://${origin_credential}-user:${origin_credential}-pass@github.com/newowner/rmpkg.git"
run_ri_init "$tmp/ri7.err" || fail "aurgen_init failed after an origin URL change" "$tmp/ri7.err"
[[ -f "$ri/aur/PKGBUILD.0.bak" ]] || fail "an origin URL change did not invalidate .PKGBUILD.0.stamp"
grep -Fq "github.com/newowner/rmpkg" "$ri/aur/PKGBUILD.0" || fail "an origin URL change did not update url= in PKGBUILD.0" "$ri/aur/PKGBUILD.0"
stamp="$ri/aur/.PKGBUILD.0.stamp"
if grep -aFq -e "$origin_credential" -e 'github.com/newowner/rmpkg' "$stamp"; then
    fail "the template stamp contains plaintext origin data"
fi
stamp_before=$(<"$stamp")
"$real_git" -C "$ri" remote set-url origin "https://${origin_credential}-user:${origin_credential}-rotated@github.com/newowner/rmpkg.git"
run_ri_init "$tmp/ri8.err" || fail "aurgen_init failed after rotating the origin credential" "$tmp/ri8.err"
[[ "$(<"$stamp")" != "$stamp_before" ]] || fail "changing only the origin credential did not invalidate the stamp"

# The stamp writer also accepts origins that the CLI cannot use for packaging.
"$real_git" -C "$ri" remote set-url origin "hg::https://${origin_credential}-user@example.org/rmpkg.git?key=${origin_credential}-query#${origin_credential}-fragment"
(
    export PROJECT_ROOT="$ri" AUR_DIR="$ri/aur" LIB_INSTALL_DIR="$ROOT/lib"
    # shellcheck source=../lib/project-metadata.sh
    source "$ROOT/lib/project-metadata.sh"
    pkgbuild0_input_stamp
) >| "$stamp" || fail "could not compute the stamp for a helper origin"
if grep -aFq -- "$origin_credential" "$stamp"; then
    fail "the template stamp contains private helper origin data"
fi

# An unstaged edit to a tracked scanned file changes the stamp, as local mode packages it.
ws="$tmp/worktree-stamp"
prepare_repo "$ws"
write_config "$ws" "worktree desc"
printf '#!/bin/bash\necho one\n' > "$ws/tool.sh"
"$real_git" -C "$ws" add tool.sh
"$real_git" -C "$ws" commit -q -m tool
run_init "$ws" ws-first || fail "aurgen_init for the worktree-stamp repo failed" "$tmp/ws-first.err"
stamp_before=$(cat "$ws/aur/.PKGBUILD.0.stamp")
printf '#!/bin/bash\necho two\n' > "$ws/tool.sh"
run_init "$ws" ws-edit || fail "aurgen_init after an unstaged edit failed" "$tmp/ws-edit.err"
stamp_after=$(cat "$ws/aur/.PKGBUILD.0.stamp")
[[ "$stamp_before" != "$stamp_after" ]] || fail "an unstaged edit to a scanned file left the PKGBUILD.0 stamp unchanged" "$ws/aur/.PKGBUILD.0.stamp"
run_init "$ws" ws-same || fail "aurgen_init after the unstaged edit failed" "$tmp/ws-same.err"
[[ "$(cat "$ws/aur/.PKGBUILD.0.stamp")" == "$stamp_after" ]] || fail "an unchanged worktree changed the PKGBUILD.0 stamp" "$ws/aur/.PKGBUILD.0.stamp"

# A cached-template run preserves a symlinked .gitattributes and its external target.
sym_attr="$tmp/sym-attr"
prepare_repo "$sym_attr"
write_config "$sym_attr" "sym attr desc"
ext_attrs="$tmp/external-gitattributes"
printf '%s\n' '*.bin binary' '# external target text' >| "$ext_attrs"
cp "$ext_attrs" "$tmp/external-gitattributes.want"
ln -s "$ext_attrs" "$sym_attr/.gitattributes"
"$real_git" -C "$sym_attr" add -- .gitattributes 2>/dev/null || fail "git add symlinked .gitattributes failed"
"$real_git" -C "$sym_attr" commit -q -m 'track symlinked gitattributes' 2>/dev/null || fail "git commit symlinked .gitattributes failed"
run_init "$sym_attr" symattr-first || fail "initial aurgen_init with symlinked .gitattributes failed" "$tmp/symattr-first.err"
[[ -L "$sym_attr/.gitattributes" && "$(readlink "$sym_attr/.gitattributes")" == "$ext_attrs" ]] \
    || fail "initial aurgen_init replaced symlinked .gitattributes" "$sym_attr/.gitattributes"
cmp -s "$tmp/external-gitattributes.want" "$ext_attrs" \
    || fail "initial aurgen_init modified external .gitattributes target" "$ext_attrs"
printf 'notes\n' >| "$sym_attr/design.pem"
"$real_git" -C "$sym_attr" add -- design.pem 2>/dev/null || fail "git add design.pem failed"
run_init "$sym_attr" symattr-cached || fail "cached-template aurgen_init with symlinked .gitattributes failed" "$tmp/symattr-cached.err"
[[ ! -e "$sym_attr/aur/PKGBUILD.0.bak" ]] || fail "tracking design.pem regenerated PKGBUILD.0"
[[ -L "$sym_attr/.gitattributes" && "$(readlink "$sym_attr/.gitattributes")" == "$ext_attrs" ]] \
    || fail "cached-template aurgen_init replaced symlinked .gitattributes" "$sym_attr/.gitattributes"
cmp -s "$tmp/external-gitattributes.want" "$ext_attrs" \
    || fail "cached-template aurgen_init modified external .gitattributes target" "$ext_attrs"
if compgen -G "$sym_attr/.gitattributes.*" >/dev/null; then
    fail "cached-template aurgen_init left a temporary .gitattributes file"
fi

# When a newly tracked root file refreshes an existing managed block, a user rule outside
# the block stays intact and keeps excluding the matching nested file from archives.
nested_rule="$tmp/nested-rule"
prepare_repo "$nested_rule"
write_config "$nested_rule" "nested rule desc"
printf '  exclude: [VERSION.txt]\n' >> "$nested_rule/aur/aurgen.install.yaml"
mkdir -p "$nested_rule/sub"
printf 'nested\n' >| "$nested_rule/sub/VERSION.txt"
printf 'VERSION.txt export-ignore\n' >| "$nested_rule/.gitattributes"
"$real_git" -C "$nested_rule" add -- sub/VERSION.txt .gitattributes
"$real_git" -C "$nested_rule" commit -q -m 'add nested VERSION.txt and user rule'
run_init "$nested_rule" nested-first || fail "initial aurgen_init for nested rule repo failed" "$tmp/nested-first.err"
grep -Fxq '# BEGIN aurgen export-ignore' "$nested_rule/.gitattributes" \
    || fail "initial aurgen_init did not add managed block" "$nested_rule/.gitattributes"
grep -Fxq 'VERSION.txt export-ignore' "$nested_rule/.gitattributes" \
    || fail "initial aurgen_init removed user rule outside block" "$nested_rule/.gitattributes"
printf '1.0.0\n' >| "$nested_rule/VERSION.txt"
"$real_git" -C "$nested_rule" add -- VERSION.txt
"$real_git" -C "$nested_rule" commit -q -m 'add root VERSION.txt'
run_init "$nested_rule" nested-refresh || fail "cached-template refresh after adding root VERSION.txt failed" "$tmp/nested-refresh.err"
[[ ! -e "$nested_rule/aur/PKGBUILD.0.bak" ]] || fail "tracking root VERSION.txt regenerated PKGBUILD.0"
grep -Fxq '/VERSION.txt export-ignore' "$nested_rule/.gitattributes" \
    || fail "refresh did not add /VERSION.txt export-ignore to managed block" "$nested_rule/.gitattributes"
grep -Fxq 'VERSION.txt export-ignore' "$nested_rule/.gitattributes" \
    || fail "refresh removed user rule outside the managed block" "$nested_rule/.gitattributes"
[[ "$("$real_git" -C "$nested_rule" check-attr -z export-ignore -- sub/VERSION.txt | tr '\0' '|')" == *"|set|" ]] \
    || fail "user rule outside block no longer excludes sub/VERSION.txt" "$nested_rule/.gitattributes"
archive_entries=$("$real_git" -C "$nested_rule" archive --worktree-attributes --format=tar HEAD | tar -t) \
    || fail "git archive failed for nested rule repo"
if grep -Fxq 'sub/VERSION.txt' <<< "$archive_entries" || grep -Fxq 'VERSION.txt' <<< "$archive_entries"; then
    fail "archive included excluded VERSION.txt files: $archive_entries" "$nested_rule/.gitattributes"
fi

# A submodule (mode 160000) excluded by a slash-terminated rule gets a managed export-ignore
# rule, and moving its recorded commit leaves the PKGBUILD.0 stamp current.
sub_repo="$tmp/gitlink-excluded"
prepare_repo "$sub_repo"
write_config "$sub_repo" "gitlink desc"
printf '  exclude: [vendor/sub/]\n' >> "$sub_repo/aur/aurgen.install.yaml"
printf '*.png binary\n' >| "$sub_repo/.gitattributes"
sub_oid1=$("$real_git" -C "$sub_repo" rev-parse HEAD)
"$real_git" -C "$sub_repo" add -- .gitattributes
"$real_git" -C "$sub_repo" update-index --add --cacheinfo "160000,${sub_oid1},vendor/sub"
"$real_git" -C "$sub_repo" commit -q -m 'add excluded submodule'
sub_oid2=$("$real_git" -C "$sub_repo" rev-parse HEAD)
run_init "$sub_repo" gitlink-first || fail "aurgen_init with an excluded submodule failed" "$tmp/gitlink-first.err"
grep -Fxq '/vendor/sub export-ignore' "$sub_repo/.gitattributes" \
    || fail "missing managed export-ignore rule for excluded submodule vendor/sub" "$sub_repo/.gitattributes"
grep -Fxq '*.png binary' "$sub_repo/.gitattributes" \
    || fail "excluded submodule run removed the user rule" "$sub_repo/.gitattributes"
"$real_git" -C "$sub_repo" add -- .gitattributes
"$real_git" -C "$sub_repo" commit -q -m 'track managed rules'
run_init "$sub_repo" gitlink-settle || fail "aurgen_init after tracking managed rules failed" "$tmp/gitlink-settle.err"
rm -f "$sub_repo/aur/PKGBUILD.0.bak"
sub_stamp_before=$(cat "$sub_repo/aur/.PKGBUILD.0.stamp")
"$real_git" -C "$sub_repo" update-index --cacheinfo "160000,${sub_oid2},vendor/sub"
"$real_git" -C "$sub_repo" commit -q -m 'move excluded submodule'
run_init "$sub_repo" gitlink-moved || fail "aurgen_init after moving the excluded submodule failed" "$tmp/gitlink-moved.err"
[[ "$(cat "$sub_repo/aur/.PKGBUILD.0.stamp")" == "$sub_stamp_before" ]] \
    || fail "moving an excluded submodule changed the PKGBUILD.0 stamp" "$sub_repo/aur/.PKGBUILD.0.stamp"
[[ ! -e "$sub_repo/aur/PKGBUILD.0.bak" ]] || fail "moving an excluded submodule regenerated PKGBUILD.0"

# In a checkout source mode a submodule rule may name the bare path too: an excluded
# submodule stays out of the stamp, and a kept one inside an excluded tree stays in it.
# Returns 0 when moving vendor/sub's recorded commit changed the PKGBUILD.0 stamp.
checkout_gitlink_stamp_moves() {
    local name="$1" rules="$2" repo="$tmp/$1" oid1 oid2 stamp_before
    prepare_repo "$repo"
    write_config "$repo" "$name desc"
    printf '  source: archive\n%s' "$rules" >> "$repo/aur/aurgen.install.yaml"
    oid1=$("$real_git" -C "$repo" rev-parse HEAD)
    "$real_git" -C "$repo" update-index --add --cacheinfo "160000,$oid1,vendor/sub"
    "$real_git" -C "$repo" commit -q -m 'add submodule'
    oid2=$("$real_git" -C "$repo" rev-parse HEAD)
    run_init "$repo" "$name-first" || fail "aurgen_init for $name failed" "$tmp/$name-first.err"
    if [[ -f "$repo/.gitattributes" ]]; then
        "$real_git" -C "$repo" add -- .gitattributes
    fi
    "$real_git" -C "$repo" commit -q --allow-empty -m 'track managed rules'
    run_init "$repo" "$name-settle" || fail "settling aurgen_init for $name failed" "$tmp/$name-settle.err"
    rm -f "$repo/aur/PKGBUILD.0.bak"
    stamp_before=$(cat "$repo/aur/.PKGBUILD.0.stamp")
    "$real_git" -C "$repo" update-index --cacheinfo "160000,$oid2,vendor/sub"
    "$real_git" -C "$repo" commit -q -m 'move submodule'
    run_init "$repo" "$name-moved" || fail "aurgen_init after moving the $name submodule failed" "$tmp/$name-moved.err"
    [[ "$(cat "$repo/aur/.PKGBUILD.0.stamp")" != "$stamp_before" ]]
}
if checkout_gitlink_stamp_moves gitlink-bare-excluded $'  exclude: [vendor/sub]\n'; then
    fail "moving a submodule excluded by its bare path changed the archive-mode stamp" "$tmp/gitlink-bare-excluded/aur/.PKGBUILD.0.stamp"
fi
[[ ! -e "$tmp/gitlink-bare-excluded/aur/PKGBUILD.0.bak" ]] \
    || fail "moving a submodule excluded by its bare path regenerated PKGBUILD.0"
if checkout_gitlink_stamp_moves gitlink-slash-excluded $'  exclude: [vendor/sub/]\n'; then
    fail "moving a submodule excluded by a slash-terminated rule changed the archive-mode stamp" "$tmp/gitlink-slash-excluded/aur/.PKGBUILD.0.stamp"
fi
checkout_gitlink_stamp_moves gitlink-bare-kept $'  exclude: [vendor/]\n  keep: [vendor/sub]\n' \
    || fail "moving a submodule kept by its bare path left the archive-mode stamp unchanged" "$tmp/gitlink-bare-kept/aur/.PKGBUILD.0.stamp"

# In archive mode the copy-rule scan reads every shipped file under a copy root, even one
# in a tree the tracked scan skips (dist/), and makedepends detection sees the names of
# test and doc files. Those inputs change the stamp; CI and docs content edits do not.
copy_repo="$tmp/copy-root-dist"
prepare_repo "$copy_repo"
cat > "$copy_repo/aur/aurgen.install.yaml" <<'YAML'
package:
  description: copy root desc
  source: archive
assets:
  source: dist
  destination: usr/share/demo
  permissions: read-only
  exclude: ["cache [1]"]
YAML
mkdir -p "$copy_repo/dist/cache [1]" "$copy_repo/tests" "$copy_repo/docs" "$copy_repo/.github/workflows"
printf '#!/bin/bash\necho run\n' > "$copy_repo/dist/run.sh"
printf 'cached\n' > "$copy_repo/dist/cache [1]/blob.txt"
printf '#!/bin/bash\necho test\n' > "$copy_repo/tests/check.sh"
printf 'notes\n' > "$copy_repo/docs/README.txt"
printf 'on: push\n' > "$copy_repo/.github/workflows/ci.yml"
"$real_git" -C "$copy_repo" add -- dist tests docs .github
"$real_git" -C "$copy_repo" commit -q -m 'add copy root, tests, docs and CI'
run_init "$copy_repo" copy-root-first || fail "aurgen_init for the dist/ copy root failed" "$tmp/copy-root-first.err"
if [[ -f "$copy_repo/.gitattributes" ]]; then
    "$real_git" -C "$copy_repo" add -- .gitattributes
fi
"$real_git" -C "$copy_repo" commit -q --allow-empty -m 'track managed rules'
run_init "$copy_repo" copy-root-settle || fail "settling aurgen_init for the dist/ copy root failed" "$tmp/copy-root-settle.err"
# Commit the pending edit, re-run aurgen_init and return 0 when the PKGBUILD.0 stamp moved.
copy_stamp_moves() {
    local label="$1" before
    before=$(cat "$copy_repo/aur/.PKGBUILD.0.stamp")
    "$real_git" -C "$copy_repo" add -A -- dist tests docs .github
    "$real_git" -C "$copy_repo" commit -q -m "$label"
    run_init "$copy_repo" "copy-root-$label" || fail "aurgen_init after $label failed" "$tmp/copy-root-$label.err"
    [[ "$(cat "$copy_repo/aur/.PKGBUILD.0.stamp")" != "$before" ]]
}
printf 'more notes\n' >> "$copy_repo/docs/README.txt"
if copy_stamp_moves docs-edit; then
    fail "editing a docs README changed the archive-mode stamp" "$copy_repo/aur/.PKGBUILD.0.stamp"
fi
printf 'on: [push, pull_request]\n' >| "$copy_repo/.github/workflows/ci.yml"
if copy_stamp_moves ci-edit; then
    fail "editing a CI file changed the archive-mode stamp" "$copy_repo/aur/.PKGBUILD.0.stamp"
fi
printf 'echo test2\n' >> "$copy_repo/tests/check.sh"
if copy_stamp_moves test-edit; then
    fail "editing a test script changed the archive-mode stamp" "$copy_repo/aur/.PKGBUILD.0.stamp"
fi
printf 'stale\n' >> "$copy_repo/dist/cache [1]/blob.txt"
if copy_stamp_moves excluded-edit; then
    fail "editing a file under an excluded copy-root path changed the archive-mode stamp" "$copy_repo/aur/.PKGBUILD.0.stamp"
fi
printf 'curl -fsS https://example.com\n' >> "$copy_repo/dist/run.sh"
copy_stamp_moves dist-edit \
    || fail "editing a file under the dist/ copy root left the archive-mode stamp unchanged" "$copy_repo/aur/.PKGBUILD.0.stamp"
printf 'int main(void) { return 0; }\n' > "$copy_repo/tests/probe.c"
copy_stamp_moves tests-c \
    || fail "adding a first .c file under tests/ left the archive-mode stamp unchanged" "$copy_repo/aur/.PKGBUILD.0.stamp"
# The scan also reads the default directories that the build system installs without a copy rule.
mkdir -p "$copy_repo/share/.hooks"
printf '#!/bin/bash\necho hook\n' > "$copy_repo/share/.hooks/run.sh"
touch "$copy_repo/CMakeLists.txt"
"$real_git" -C "$copy_repo" add -- share CMakeLists.txt
copy_stamp_moves cmake || fail "adding CMakeLists.txt left the archive-mode stamp unchanged" "$copy_repo/aur/.PKGBUILD.0.stamp"
printf 'wget https://example.com\n' >> "$copy_repo/share/.hooks/run.sh"
"$real_git" -C "$copy_repo" add -- share
copy_stamp_moves hook-edit \
    || fail "editing a script that CMake installs left the archive-mode stamp unchanged" "$copy_repo/aur/.PKGBUILD.0.stamp"

# A valid PKGBUILD.0 with no stamp is maintainer-owned: a hand-added line survives a new
# version tag and reaches the PKGBUILD that a following aur dry run writes.
owned="$tmp/owned"
prepare_repo "$owned"
write_config "$owned" "owned desc"
printf '#!/bin/bash\necho hi\n' > "$owned/tool"
chmod +x "$owned/tool"
"$real_git" -C "$owned" add tool
"$real_git" -C "$owned" commit -q -m 'add tool'
"$real_git" -C "$owned" tag -a v1.0.0 -m v1.0.0
run_init "$owned" owned1 || fail "aurgen_init for the owned template failed" "$tmp/owned1.err"
rm -f "$owned/aur/.PKGBUILD.0.stamp"
owned_line='    : maintainer-owned step'
sed -i "/^package() {\$/a\\
$owned_line" "$owned/aur/PKGBUILD.0"
grep -Fxq -- "$owned_line" "$owned/aur/PKGBUILD.0" || fail "could not add the hand-written line" "$owned/aur/PKGBUILD.0"
cp -- "$owned/aur/PKGBUILD.0" "$tmp/owned-PKGBUILD.0"
"$real_git" -C "$owned" commit -q --allow-empty -m next
"$real_git" -C "$owned" tag -a v1.1.0 -m v1.1.0
run_init "$owned" owned2 || fail "aurgen_init after a new tag on the owned template failed" "$tmp/owned2.err"
cmp -s -- "$tmp/owned-PKGBUILD.0" "$owned/aur/PKGBUILD.0" || fail "a new tag rewrote the stamp-less PKGBUILD.0" "$owned/aur/PKGBUILD.0"
[[ ! -e "$owned/aur/PKGBUILD.0.bak" ]] || fail "a new tag backed up the stamp-less PKGBUILD.0"
for tool in updpkgsums namcap; do
    printf '#!/bin/sh\nexit 0\n' >| "$stub/$tool"
    chmod +x "$stub/$tool"
done
if ! (cd "$owned" && PATH="$stub:$PATH" GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN AURGEN_NON_INTERACTIVE=1 \
    "$ROOT/bin/aurgen" -n --dry-run aur </dev/null) >"$tmp/owned-dry.out" 2>&1; then
    fail "aur dry run on the owned template failed" "$tmp/owned-dry.out"
fi
cmp -s -- "$tmp/owned-PKGBUILD.0" "$owned/aur/PKGBUILD.0" || fail "the aur dry run rewrote the stamp-less PKGBUILD.0" "$owned/aur/PKGBUILD.0"
[[ ! -e "$owned/aur/.PKGBUILD.0.stamp" ]] || fail "the aur dry run stamped the owned PKGBUILD.0"
grep -Fxq -- "$owned_line" "$owned/aur/dry-run/PKGBUILD" || fail "the aur dry run dropped the hand-written line" "$owned/aur/dry-run/PKGBUILD"

# The guides ship in the release archive; the guard only skips this row in a tree without
# doc/. A line that names PKGBUILD.0 next to an edit must also name the stamp: a stamped
# template is regenerated.
if compgen -G "$ROOT/doc/*.md" >/dev/null; then
    advice=""
    for guide in "$ROOT"/doc/*.md; do
        while IFS= read -r line; do
            [[ "$line" == *PKGBUILD.0* ]] || continue
            [[ "$line" =~ (^|[^A-Za-z])([Ee]dit|[Ee]dited|[Ee]diting|[Ee]dits)([^A-Za-z]|$) ]] || continue
            [[ "$line" == *stamp* || "$line" == *"no hand edit"* ]] && continue
            advice+="${guide#"$ROOT"/}: $line"$'\n'
        done <"$guide"
    done
    [[ -z "$advice" ]] || fail "a guide advises editing PKGBUILD.0 without naming the stamp condition:"$'\n'"$advice"
    # A stamp-less template is never regenerated, so a new tag no longer reaches its
    # pkgver=. A line that tells the reader to own the template (delete the stamp or
    # force-add PKGBUILD.0) must say that pkgver then needs a hand update, and the
    # "no hand edit" promise must be limited to the generated template.
    own_re='[Dd]elet(e|es|ed|ing)[[:space:]]+`(aur/)?\.PKGBUILD\.0\.stamp`|git add -f aur/PKGBUILD\.0([^.A-Za-z]|$)'
    owning=""
    for guide in "$ROOT"/doc/*.md; do
        while IFS= read -r line; do
            if [[ "$line" =~ $own_re ]] && [[ "$line" != *pkgver*"by hand"* ]]; then
                owning+="${guide#"$ROOT"/}: $line"$'\n'
            fi
            if [[ "$line" == *"no hand edit"* && "$line" != *generated* ]]; then
                owning+="${guide#"$ROOT"/}: $line"$'\n'
            fi
        done <"$guide"
    done
    [[ -z "$owning" ]] || fail "a guide hands over PKGBUILD.0 without saying pkgver then needs a hand update:"$'\n'"$owning"
    # Every non-dry local, aur or git run rewrites the .gitattributes block (see the rows
    # above), so the guide must not tie it to a PKGBUILD.0 regeneration, which a current or
    # stamp-less template never gets.
    attr_bullet=$(command grep -F -- '**.gitattributes Updates:**' "$ROOT/doc/AUR.md")
    [[ -n "$attr_bullet" ]] || fail "doc/AUR.md has no .gitattributes Updates bullet"
    [[ "$attr_bullet" != *regenerat* ]] || fail "doc/AUR.md ties the .gitattributes block to PKGBUILD.0 regeneration:"$'\n'"$attr_bullet"
    [[ "$attr_bullet" == *'every non-dry `local`, `aur` or `git` run'* && "$attr_bullet" == *hand-written* ]] ||
        fail "doc/AUR.md must say every non-dry run maintains the block, hand-written template included:"$'\n'"$attr_bullet"
    # Both guides give the code's rule for lines outside the block (_gitattr_write_contents).
    outside_rule='Lines outside the block are never touched once a block exists; only the run that creates the block drops outside lines, and only those that equal a new block line.'
    for guide in AUR.md PKGBUILD-GENERATION.md; do
        command grep -Fq -- "$outside_rule" "$ROOT/doc/$guide" ||
            fail "doc/$guide does not state the rule for .gitattributes lines outside the block"
    done
    # A stamp-less template is used as written, but its .gitattributes block is not.
    as_written=""
    for guide in "$ROOT"/doc/*.md; do
        while IFS= read -r line; do
            if [[ "$line" == *"stamp-less template is used as written"* && "$line" != *'`.gitattributes`'* ]]; then
                as_written+="${guide#"$ROOT"/}: $line"$'\n'
            fi
        done <"$guide"
    done
    [[ -z "$as_written" ]] || fail "a guide says a stamp-less template is used as written without the .gitattributes block:"$'\n'"$as_written"
else
    printf 'SKIP: doc/ absent (exported source tree), guide advice row not run\n'
fi
