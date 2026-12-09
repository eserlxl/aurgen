#!/bin/bash
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later
#
# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
# Repository settings inherited from a Git hook take precedence over git -C.
fixture_git_vars=$(command git rev-parse --local-env-vars) || return 1
while IFS= read -r fixture_git_var; do
    unset -v "$fixture_git_var" || return 1
done <<< "$fixture_git_vars"
unset fixture_git_vars fixture_git_var

# Keep scratch-repo commits and tags unsigned after clearing GIT_CONFIG_COUNT.
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=tag.gpgsign GIT_CONFIG_VALUE_1=false

# The runtime-dependency fixture's sandbox stub runs the host's make.
unset MAKEFILES MAKEFLAGS GNUMAKEFLAGS

# Succeed when bwrap is on PATH and can create the namespaces a real sandbox
# needs; rows that import a PKGBUILD or scan make install skip otherwise.
fixture_bwrap_works() {
    command -v bwrap >/dev/null 2>&1 \
        && bwrap --unshare-all --new-session --die-with-parent \
            --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp --tmpfs /run \
            true >/dev/null 2>&1
}
