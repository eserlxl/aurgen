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
tmp="$(mktemp -d "${TMPDIR:-/tmp}/aurgen-license-detect.XXXXXX")" && [[ -n "$tmp" && -d "$tmp" ]] || exit 1
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" XDG_DATA_HOME="$tmp/data"
export XDG_CACHE_HOME="$tmp/cache" XDG_STATE_HOME="$tmp/state"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_CACHE_HOME" "$XDG_STATE_HOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset GIT_CONFIG GIT_CONFIG_PARAMETERS AURGEN_CONFIG_FILE AURGEN_NOCHECK nocheck build_only AURGEN_MAKEPKG_FLAGS AURGEN_JSON AURGEN_STATUS_DIFF PKG_URL PKG_EPOCH PKG_REPLACES PKG_OPTIONS

fail() {
    echo "$1"
    if [[ -n "${2:-}" && -f "$2" ]]; then
        echo "--- $2 ---"
        cat "$2"
    fi
    exit 1
}

export LIB_INSTALL_DIR="$ROOT/lib"
export AURGEN_ERROR_LOG="$tmp/err.log"
export AURGEN_MODE=test
export color_enabled=0
touch "$AURGEN_ERROR_LOG"
# shellcheck source=../lib/gen-pkgbuild0.sh
source "$ROOT/lib/gen-pkgbuild0.sh"

expect_id() {
    local file="$1"
    local want="$2"
    local got
    got=$(detect_license_spdx "$file") || fail "detect_license_spdx failed for $file"
    [[ "$got" == "$want" ]] || fail "detect_license_spdx $file: got [$got] want [$want]"
}

write_sample() {
    local name="$1"
    shift
    printf '%s\n' "$@" > "$tmp/$name"
    printf '%s\n' "$tmp/$name"
}

mit_title="$(write_sample mit-title.txt 'MIT License' 'Copyright (c) 2026 Example')"
expect_id "$mit_title" MIT

mit_grant="$(write_sample mit-grant.txt 'Permission is hereby granted, free of charge, to any person obtaining a copy')"
expect_id "$mit_grant" MIT

apache="$(write_sample apache.txt 'Apache License' 'Version 2.0, January 2004')"
expect_id "$apache" Apache-2.0

lgpl3="$(write_sample lgpl3.txt 'GNU LESSER GENERAL PUBLIC LICENSE' 'Version 3, 29 June 2007')"
expect_id "$lgpl3" LGPL-3.0-or-later

lgpl21="$(write_sample lgpl21.txt 'GNU LESSER GENERAL PUBLIC LICENSE' 'Version 2.1, February 1999')"
expect_id "$lgpl21" LGPL-2.1-or-later

gpl3="$(write_sample gpl3.txt 'GNU GENERAL PUBLIC LICENSE' 'Version 3, 29 June 2007')"
expect_id "$gpl3" GPL-3.0-or-later

gpl2="$(write_sample gpl2.txt 'GNU GENERAL PUBLIC LICENSE' 'Version 2, June 1991')"
expect_id "$gpl2" GPL-2.0-or-later

agpl="$(write_sample agpl.txt 'GNU AFFERO GENERAL PUBLIC LICENSE' 'Version 3, 19 November 2007')"
expect_id "$agpl" AGPL-3.0-or-later

bsd3="$(write_sample bsd3.txt \
    'Redistribution and use in source and binary forms, with or without' \
    'modification, are permitted provided that the following conditions' \
    'are met:' \
    'Neither the name of the copyright holder nor the names of its')"
expect_id "$bsd3" BSD-3-Clause

bsd2="$(write_sample bsd2.txt \
    'Redistribution and use in source and binary forms, with or without' \
    'modification, are permitted provided that the following conditions' \
    'are met:')"
expect_id "$bsd2" BSD-2-Clause

spdx_wins="$(write_sample spdx-wins.txt 'SPDX-License-Identifier: Apache-2.0' 'MIT License')"
expect_id "$spdx_wins" Apache-2.0

unknown="$(write_sample unknown.txt 'This project is free to use.')"
expect_id "$unknown" LicenseRef-custom

spdx_gpl="/usr/share/licenses/spdx/GPL-3.0-or-later.txt"
if [[ -f "$spdx_gpl" ]]; then
    expect_id "$spdx_gpl" GPL-3.0-or-later
fi

stub="$tmp/bin"
mkdir -p "$stub"
printf '#!/bin/bash\nexit 0\n' > "$stub/gh"
chmod +x "$stub/gh"

new_repo() {
    local name="$1"
    local repo="$tmp/$name"
    mkdir -p "$repo/aur"
    git -C "$repo" init -q
    git -C "$repo" config user.email "t@example.com"
    git -C "$repo" config user.name "t"
    git -C "$repo" remote add origin "https://example.com/testuser/testpkg.git"
    printf 'all:\n\t@true\n' > "$repo/Makefile"
    printf 'hello\n' > "$repo/README.md"
    printf '%s\n' 'MIT License' 'Permission is hereby granted, free of charge, to any person obtaining a copy' > "$repo/LICENSE"
    git -C "$repo" add Makefile README.md LICENSE
    git -C "$repo" commit -q -m init
    printf '%s\n' "$repo"
}

run_gen() {
    local repo="$1"
    local label="$2"
    (
        export PATH="$stub:$PATH"
        export LIB_INSTALL_DIR="$ROOT/lib"
        export PROJECT_ROOT="$repo"
        export AUR_DIR="$repo/aur"
        export PKGNAME=testpkg
        export AURGEN_ERROR_LOG="$tmp/${label}.errlog"
        export AURGEN_MODE=test
        export GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN
        export color_enabled=0
        # shellcheck source=../lib/gen-pkgbuild0.sh
        source "$ROOT/lib/gen-pkgbuild0.sh"
        load_aurgen_config
        gen_pkgbuild0
    ) >"$tmp/${label}.out" 2>"$tmp/${label}.err"
}

detected_repo="$(new_repo detected)"
if ! run_gen "$detected_repo" detected; then
    fail "gen_pkgbuild0 failed for detected MIT" "$tmp/detected.err"
fi
grep -F -x -q "license=('MIT')" "$detected_repo/aur/PKGBUILD.0" || fail "detected license should be MIT" "$detected_repo/aur/PKGBUILD.0"
grep -F -x -q '# SPDX-License-Identifier: MIT' "$detected_repo/aur/PKGBUILD.HEADER" || fail "detected MIT header should keep its license id"

expression_repo="$(new_repo expression)"
printf '/* SPDX-License-Identifier: MIT\tOR Apache-2.0 */\r\n' >| "$expression_repo/LICENSE"
run_gen "$expression_repo" expression || fail "gen_pkgbuild0 failed for SPDX expression" "$tmp/expression.err"
grep -F -x -q "license=('MIT OR Apache-2.0')" "$expression_repo/aur/PKGBUILD.0" || fail "detected SPDX expression should be one license entry" "$expression_repo/aur/PKGBUILD.0"
grep -F -x -q '# SPDX-License-Identifier: MIT OR Apache-2.0' "$expression_repo/aur/PKGBUILD.HEADER" || fail "detected SPDX expression header should keep its expression" "$expression_repo/aur/PKGBUILD.HEADER"
grep -F -x -q '# SPDX-License-Identifier: MIT OR Apache-2.0' "$expression_repo/aur/PKGBUILD.0" || fail "generated PKGBUILD.0 should keep the detected SPDX expression in its header" "$expression_repo/aur/PKGBUILD.0"
! grep -F -q 'the MIT License.' "$expression_repo/aur/PKGBUILD.HEADER" || fail "dual license header should not contain MIT boilerplate" "$expression_repo/aur/PKGBUILD.HEADER"
! grep -F -q 'the Apache License 2.0.' "$expression_repo/aur/PKGBUILD.HEADER" || fail "dual license header should not contain Apache 2.0 boilerplate" "$expression_repo/aur/PKGBUILD.HEADER"

bsd_repo="$(new_repo bsd)"
cat "$bsd3" >| "$bsd_repo/LICENSE"
if ! run_gen "$bsd_repo" bsd; then
    fail "gen_pkgbuild0 failed for detected BSD" "$tmp/bsd.err"
fi
grep -F -x -q '# SPDX-License-Identifier: BSD-3-Clause' "$bsd_repo/aur/PKGBUILD.HEADER" || fail "detected BSD header should keep its license id"

# GitHub projects often ship only LICENSE.md: it is detected and installed.
md_repo="$(new_repo markdown)"
git -C "$md_repo" mv LICENSE LICENSE.md
git -C "$md_repo" commit -q -m md
if ! run_gen "$md_repo" markdown; then
    fail "gen_pkgbuild0 failed for LICENSE.md" "$tmp/markdown.err"
fi
grep -F -x -q "license=('MIT')" "$md_repo/aur/PKGBUILD.0" || fail "LICENSE.md should be detected as MIT" "$md_repo/aur/PKGBUILD.0"

# Listing LICENSE.md in the candidate loop is not installation. package() must
# copy the only file in srcdir into the license directory.
license_src="$tmp/license-src/testpkg-1.0.0"
license_pkg="$tmp/license-pkg"
mkdir -p "$license_src" "$license_pkg"
cp -- "$md_repo/LICENSE.md" "$license_src/LICENSE.md"
if ! (
    # shellcheck disable=SC1090
    source "$md_repo/aur/PKGBUILD.0" || exit 1
    # shellcheck disable=SC2034 # package() reads pkgname and pkgdir
    pkgname=testpkg
    # shellcheck disable=SC2034 # package() reads pkgdir
    pkgdir="$license_pkg"
    srcdir="${license_src%/*}"
    cd "$srcdir" || exit 1
    package || exit 1
) >"$tmp/license-package.out" 2>"$tmp/license-package.err"; then
    fail "package() failed to install LICENSE.md" "$tmp/license-package.err"
fi
# Generated package() installs the matched license file as LICENSE.
[[ -f "$license_pkg/usr/share/licenses/testpkg/LICENSE" ]] || fail "package() should install LICENSE.md" "$md_repo/aur/PKGBUILD.0"
cmp -s "$license_src/LICENSE.md" "$license_pkg/usr/share/licenses/testpkg/LICENSE" || fail "package() should install LICENSE.md"

# The license id and the installed text come from the same file: the first
# recognized one, so an MIT LICENSE beside a GPL COPYING is MIT, and a pointer
# LICENSE beside a GPL COPYING is GPL with COPYING installed.
both_repo="$(new_repo both)"
cat "$gpl3" > "$both_repo/COPYING"
git -C "$both_repo" add COPYING && git -C "$both_repo" commit -q -m copying
run_gen "$both_repo" both || fail "gen_pkgbuild0 failed for LICENSE + COPYING" "$tmp/both.err"
grep -F -x -q "license=('MIT')" "$both_repo/aur/PKGBUILD.0" || fail "MIT LICENSE beside GPL COPYING should be MIT" "$both_repo/aur/PKGBUILD.0"
[[ "$(detect_project_license "$both_repo")" == $'1\tMIT\tLICENSE' ]] || fail "MIT LICENSE beside GPL COPYING: detection named another file"
grep -F -q 'for name in LICENSE LICENSE.txt' "$detected_repo/aur/PKGBUILD.0" || fail "single-license package() loop order changed" "$detected_repo/aur/PKGBUILD.0"

pointer_repo="$(new_repo pointer)"
printf 'See COPYING.\n' >| "$pointer_repo/LICENSE"
cat "$gpl3" > "$pointer_repo/COPYING"
git -C "$pointer_repo" add LICENSE COPYING && git -C "$pointer_repo" commit -q -m pointer
run_gen "$pointer_repo" pointer || fail "gen_pkgbuild0 failed for a pointer LICENSE" "$tmp/pointer.err"
grep -F -x -q "license=('GPL-3.0-or-later')" "$pointer_repo/aur/PKGBUILD.0" || fail "pointer LICENSE beside GPL COPYING should be GPL" "$pointer_repo/aur/PKGBUILD.0"
pointer_src="$tmp/pointer-src/testpkg-1.0.0"
pointer_pkg="$tmp/pointer-pkg"
mkdir -p "$pointer_src" "$pointer_pkg"
cp -- "$pointer_repo/LICENSE" "$pointer_repo/COPYING" "$pointer_src/"
if ! (
    # shellcheck disable=SC1090
    source "$pointer_repo/aur/PKGBUILD.0" || exit 1
    # shellcheck disable=SC2034 # package() reads pkgname and pkgdir
    pkgname=testpkg
    # shellcheck disable=SC2034 # package() reads pkgdir
    pkgdir="$pointer_pkg"
    srcdir="${pointer_src%/*}"
    cd "$srcdir" || exit 1
    package || exit 1
) >"$tmp/pointer-package.out" 2>"$tmp/pointer-package.err"; then
    fail "package() failed for a pointer LICENSE" "$tmp/pointer-package.err"
fi
cmp -s "$pointer_src/COPYING" "$pointer_pkg/usr/share/licenses/testpkg/LICENSE" || fail "package() should install COPYING, the file the GPL id came from" "$pointer_repo/aur/PKGBUILD.0"

# Dual-licensed repo with LICENSE-MIT and LICENSE-APACHE (no standard LICENSE file):
# sorted order is LICENSE-APACHE then LICENSE-MIT, so detection reports the first
# recognized one's id and package() installs both under their own names.
dual_repo="$(new_repo dual)"
git -C "$dual_repo" rm -q LICENSE
cat "$mit_title" > "$dual_repo/LICENSE-MIT"
cat "$apache" > "$dual_repo/LICENSE-APACHE"
printf 'untracked\n' > "$dual_repo/LICENSE-UNTRACKED"
git -C "$dual_repo" add LICENSE-MIT LICENSE-APACHE && git -C "$dual_repo" commit -q -m dual
[[ "$(detect_project_license "$dual_repo")" == $'1\tApache-2.0\tLICENSE-APACHE' ]] || fail "dual-license detection should pick first sorted recognized file"
run_gen "$dual_repo" dual || fail "gen_pkgbuild0 failed for LICENSE-MIT + LICENSE-APACHE" "$tmp/dual.err"
! grep -F -q 'No license file found' "$tmp/dual.err" || fail "dual-licensed repo should not warn about missing license" "$tmp/dual.err"
grep -F -x -q "license=('Apache-2.0')" "$dual_repo/aur/PKGBUILD.0" || fail "dual-licensed repo should detect Apache-2.0 from first sorted recognized file" "$dual_repo/aur/PKGBUILD.0"
dual_src="$tmp/dual-src/testpkg-1.0.0"
dual_pkg="$tmp/dual-pkg"
mkdir -p "$dual_src" "$dual_pkg"
cp -- "$dual_repo/LICENSE-MIT" "$dual_repo/LICENSE-APACHE" "$dual_src/"
if ! (
    # shellcheck disable=SC1090
    source "$dual_repo/aur/PKGBUILD.0" || exit 1
    # shellcheck disable=SC2034 # package() reads pkgname and pkgdir
    pkgname=testpkg
    # shellcheck disable=SC2034 # package() reads pkgdir
    pkgdir="$dual_pkg"
    srcdir="${dual_src%/*}"
    cd "$srcdir" || exit 1
    package || exit 1
) >"$tmp/dual-package.out" 2>"$tmp/dual-package.err"; then
    fail "package() failed for LICENSE-MIT + LICENSE-APACHE" "$tmp/dual-package.err"
fi
cmp -s "$dual_src/LICENSE-APACHE" "$dual_pkg/usr/share/licenses/testpkg/LICENSE-APACHE" || fail "package() should install LICENSE-APACHE under its own name" "$dual_repo/aur/PKGBUILD.0"
cmp -s "$dual_src/LICENSE-MIT" "$dual_pkg/usr/share/licenses/testpkg/LICENSE-MIT" || fail "package() should install LICENSE-MIT under its own name" "$dual_repo/aur/PKGBUILD.0"
[[ ! -e "$dual_pkg/usr/share/licenses/testpkg/LICENSE" ]] || fail "dual-licensed package() should not install a generic LICENSE file"
[[ ! -e "$dual_pkg/usr/share/licenses/testpkg/LICENSE-UNTRACKED" ]] || fail "dual-licensed package() should ignore untracked LICENSE-* files"

# Automake writes COPYING both in the checkout and during build().
cat "$gpl3" > "$dual_repo/COPYING"
[[ "$(detect_project_license "$dual_repo")" == $'1\tApache-2.0\tLICENSE-APACHE' ]] || fail "untracked COPYING changed the license"
selected=$(PROJECT_ROOT="$dual_repo" PKG_EXCLUDE=LICENSE-MIT pkg_shipped_source_files)
grep -Fxq LICENSE-MIT <<< "$selected" || fail "untracked COPYING let package.exclude drop LICENSE-MIT"
run_gen "$dual_repo" automake || fail "generation failed with an untracked COPYING" "$tmp/automake.err"
grep -Fq 'for name in LICENSE-APACHE LICENSE-MIT;' "$dual_repo/aur/PKGBUILD.0" || fail "package() chose generated COPYING"

# When the first sorted LICENSE-* file is unrecognized, detection skips to the first
# recognized one while package() still installs every tracked LICENSE-*/COPYING-* file.
dual_skip_repo="$(new_repo dual-skip)"
git -C "$dual_skip_repo" rm -q LICENSE
printf 'Custom preamble\n' > "$dual_skip_repo/COPYING-CUSTOM"
cat "$mit_title" > "$dual_skip_repo/LICENSE-MIT"
git -C "$dual_skip_repo" add COPYING-CUSTOM LICENSE-MIT && git -C "$dual_skip_repo" commit -q -m dual-skip
[[ "$(detect_project_license "$dual_skip_repo")" == $'1\tMIT\tLICENSE-MIT' ]] || fail "dual-skip detection should report first recognized file"
run_gen "$dual_skip_repo" dual-skip || fail "gen_pkgbuild0 failed for COPYING-CUSTOM + LICENSE-MIT" "$tmp/dual-skip.err"
grep -F -x -q "license=('MIT')" "$dual_skip_repo/aur/PKGBUILD.0" || fail "dual-skip repo should detect MIT from LICENSE-MIT" "$dual_skip_repo/aur/PKGBUILD.0"
dual_skip_src="$tmp/dual-skip-src/testpkg-1.0.0"
dual_skip_pkg="$tmp/dual-skip-pkg"
mkdir -p "$dual_skip_src" "$dual_skip_pkg"
cp -- "$dual_skip_repo/COPYING-CUSTOM" "$dual_skip_repo/LICENSE-MIT" "$dual_skip_src/"
if ! (
    # shellcheck disable=SC1090
    source "$dual_skip_repo/aur/PKGBUILD.0" || exit 1
    # shellcheck disable=SC2034 # package() reads pkgname and pkgdir
    pkgname=testpkg
    # shellcheck disable=SC2034 # package() reads pkgdir
    pkgdir="$dual_skip_pkg"
    srcdir="${dual_skip_src%/*}"
    cd "$srcdir" || exit 1
    package || exit 1
) >"$tmp/dual-skip-package.out" 2>"$tmp/dual-skip-package.err"; then
    fail "package() failed for COPYING-CUSTOM + LICENSE-MIT" "$tmp/dual-skip-package.err"
fi
cmp -s "$dual_skip_src/COPYING-CUSTOM" "$dual_skip_pkg/usr/share/licenses/testpkg/COPYING-CUSTOM" || fail "package() should install COPYING-CUSTOM" "$dual_skip_repo/aur/PKGBUILD.0"
cmp -s "$dual_skip_src/LICENSE-MIT" "$dual_skip_pkg/usr/share/licenses/testpkg/LICENSE-MIT" || fail "package() should install LICENSE-MIT" "$dual_skip_repo/aur/PKGBUILD.0"

# The guide's package() section must describe the license installation above:
# recognized-file priority and the LICENSE-*/COPYING-*/LICENCE-* fallback.
generation_doc="$ROOT/doc/PKGBUILD-GENERATION.md"
if [[ -f "$generation_doc" ]]; then
    package_doc="$(awk '/^### /{in_section = ($0 == "### package")} in_section' "$generation_doc")"
    [[ -n "$package_doc" ]] || fail "doc/PKGBUILD-GENERATION.md has no ### package section"
    [[ "$package_doc" != *'always installs the first of'* ]] || fail "doc/PKGBUILD-GENERATION.md ### package still says package() always installs the first existing license name"
    [[ "$package_doc" == *'recognized is installed'* ]] || fail "doc/PKGBUILD-GENERATION.md ### package should say the first recognized license file is installed"
    [[ "$package_doc" == *'first existing one is installed'* ]] || fail "doc/PKGBUILD-GENERATION.md ### package should document the first-existing fallback"
    [[ "$package_doc" == *'`LICENSE-*`, `COPYING-*`, or `LICENCE-*`'* && "$package_doc" == *'under its own name'* ]] ||
        fail "doc/PKGBUILD-GENERATION.md ### package should document the LICENSE-*/COPYING-*/LICENCE-* fallback"
fi

override_repo="$(new_repo override)"
cat > "$override_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  license:
    - Apache-2.0
EOF
if ! run_gen "$override_repo" override; then
    fail "gen_pkgbuild0 failed for license override" "$tmp/override.err"
fi
grep -F -x -q "license=('Apache-2.0')" "$override_repo/aur/PKGBUILD.0" || fail "package.license should override detection" "$override_repo/aur/PKGBUILD.0"
grep -F -x -q '# SPDX-License-Identifier: Apache-2.0' "$override_repo/aur/PKGBUILD.HEADER" || fail "configured Apache header should keep its license id"
grep -F -q 'the Apache License 2.0.' "$override_repo/aur/PKGBUILD.HEADER" || fail "Apache-2.0 header should include its boilerplate"

apache11_repo="$(new_repo apache11)"
printf 'package:\n  license: [Apache-1.1]\n' > "$apache11_repo/aur/aurgen.install.yaml"
run_gen "$apache11_repo" apache11 || fail "gen_pkgbuild0 failed for Apache-1.1 override" "$tmp/apache11.err"
grep -F -x -q '# SPDX-License-Identifier: Apache-1.1' "$apache11_repo/aur/PKGBUILD.HEADER" || fail "configured Apache-1.1 header should keep its version"
! grep -F -q 'Apache License 2.0' "$apache11_repo/aur/PKGBUILD.HEADER" || fail "Apache-1.1 header contains Apache 2.0 boilerplate"

bsd_override_repo="$(new_repo bsd-override)"
cat > "$bsd_override_repo/aur/aurgen.install.yaml" <<'EOF'
package:
  license: [BSD-3-Clause]
EOF
if ! run_gen "$bsd_override_repo" bsd-override; then
    fail "gen_pkgbuild0 failed for BSD license override" "$tmp/bsd-override.err"
fi
grep -F -x -q "license=('BSD-3-Clause')" "$bsd_override_repo/aur/PKGBUILD.0" || fail "configured BSD should override detection"
grep -F -x -q '# SPDX-License-Identifier: BSD-3-Clause' "$bsd_override_repo/aur/PKGBUILD.HEADER" || fail "configured BSD header should keep its license id"

for license in \
    'ISC' \
    'GPL-2.0+' \
    'MIT OR Apache-2.0' \
    'BSD-3-Clause OR MIT' \
    'Apache-2.0 OR MIT' \
    '(MIT OR Apache-2.0) AND BSD-3-Clause' \
    '((MIT OR Apache-2.0) AND (BSD-3-Clause OR ISC))' \
    'GPL-2.0-only WITH Linux-syscall-note' \
    'GPL-2.0+ WITH Autoconf-exception-2.0' \
    'LicenseRef-custom' \
    'DocumentRef-spdx-tool-1.2:LicenseRef-MIT-Style-2'; do
    AUR_DIR="$(mktemp -d "$tmp/header.XXXXXX")" || exit 1
    gen_pkgbuild_header t t@example.com testpkg "$license"
    grep -F -x -q "# SPDX-License-Identifier: $license" "$AUR_DIR/PKGBUILD.HEADER" || fail "valid SPDX header license should be preserved: [$license]" "$AUR_DIR/PKGBUILD.HEADER"
    [[ "$(wc -l < "$AUR_DIR/PKGBUILD.HEADER")" -eq 6 ]] || fail "valid SPDX header should remain single-line: [$license]" "$AUR_DIR/PKGBUILD.HEADER"
    if [[ "$license" == 'Apache-2.0 OR MIT' ]]; then
        ! grep -F -q 'Apache License 2.0' "$AUR_DIR/PKGBUILD.HEADER" || fail "Apache-2.0 OR MIT header contains Apache 2.0 boilerplate" "$AUR_DIR/PKGBUILD.HEADER"
    fi
done

for license in \
    '' \
    'custom' \
    'MIT OR custom' \
    'MIT License' \
    'MIT or Apache-2.0' \
    'MIT OR' \
    'OR MIT' \
    'MIT OR OR Apache-2.0' \
    '()' \
    '(MIT OR Apache-2.0' \
    'MIT OR Apache-2.0)' \
    '(MIT OR Apache-2.0) WITH Linux-syscall-note' \
    'GPL-2.0-only WITH (Linux-syscall-note)' \
    'GPL-2.0-only WITH Linux-syscall-note WITH Extra' \
    'MIT; echo injected' \
    ' MIT OR Apache-2.0' \
    'MIT OR Apache-2.0 ' \
    $'BSD-3-Clause\n# injected' \
    $'MIT\nOR Apache-2.0' \
    $'MIT OR\nApache-2.0' \
    $'MIT\rOR Apache-2.0' \
    $'MIT\n'; do
    AUR_DIR="$(mktemp -d "$tmp/header.XXXXXX")" || exit 1
    gen_pkgbuild_header t t@example.com testpkg "$license"
    grep -F -x -q '# SPDX-License-Identifier: Custom' "$AUR_DIR/PKGBUILD.HEADER" || fail "unknown or invalid header license should use Custom: [$license]" "$AUR_DIR/PKGBUILD.HEADER"
    [[ "$(wc -l < "$AUR_DIR/PKGBUILD.HEADER")" -eq 6 ]] || fail "invalid or multiline header license should not add header lines: [$license]" "$AUR_DIR/PKGBUILD.HEADER"
    ! grep -F -q 'injected' "$AUR_DIR/PKGBUILD.HEADER" || fail "invalid header license leaked content into PKGBUILD.HEADER: [$license]" "$AUR_DIR/PKGBUILD.HEADER"
done

# Turkish locale case-folding (bin/aurgen's LANG=tr_TR.UTF-8 LC_COLLATE=C state and direct LC_ALL)
# must still match ASCII I/i in SPDX-License-Identifier headers.
tr_loc="$(LC_ALL=C grep -im1 '^tr_TR\.utf-\?8$' < <(locale -a 2>/dev/null) || true)"
if [[ -n "$tr_loc" ]]; then
    spdx_upper="$(write_sample spdx-upper.txt 'SPDX-LICENSE-IDENTIFIER: ISC')"
    spdx_lower="$(write_sample spdx-lower.txt 'spdx-license-identifier: MIT')"
    got_isc="$(env -u LC_ALL LANG="$tr_loc" LC_COLLATE=C bash -c '
        export LIB_INSTALL_DIR="$1/lib" AURGEN_ERROR_LOG="$2" AURGEN_MODE=test color_enabled=0
        source "$1/lib/gen-pkgbuild0.sh"
        detect_license_spdx "$3"
    ' _ "$ROOT" "$AURGEN_ERROR_LOG" "$spdx_upper")" || fail "Turkish LANG detect_license_spdx failed on uppercase SPDX header"
    [[ "$got_isc" == "ISC" ]] || fail "Turkish LANG uppercase SPDX header: got [$got_isc] want [ISC]"

    got_mit="$(LC_ALL="$tr_loc" bash -c '
        export LIB_INSTALL_DIR="$1/lib" AURGEN_ERROR_LOG="$2" AURGEN_MODE=test color_enabled=0
        source "$1/lib/gen-pkgbuild0.sh"
        detect_license_spdx "$3"
    ' _ "$ROOT" "$AURGEN_ERROR_LOG" "$spdx_lower")" || fail "Turkish LC_ALL detect_license_spdx failed on lowercase SPDX header"
    [[ "$got_mit" == "MIT" ]] || fail "Turkish LC_ALL lowercase SPDX header: got [$got_mit] want [MIT]"
else
    printf 'SKIP: tr_TR.UTF-8 unavailable, Turkish-locale SPDX header rows not run\n'
fi
