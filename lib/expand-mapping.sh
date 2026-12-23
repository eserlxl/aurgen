#!/bin/bash
# Tool mapping expansion script for AURGen
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later

# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

set -euo pipefail

# Source tool mapping functions
LIB_DIR=$(realpath -e -- "$(dirname -- "${BASH_SOURCE[0]}")") || return 1
# shellcheck source=/dev/null
source "$LIB_DIR/tool-mapping.sh" || return 1

# Configuration
MAPPING_ROOT="${TMPDIR:-/tmp}/aurgen-mapping"

# Create the shared root first, then check what is there before using it.
mkdir -m 700 -- "$MAPPING_ROOT" 2>/dev/null || true
if [[ -L "$MAPPING_ROOT" || ! -d "$MAPPING_ROOT" || ! -O "$MAPPING_ROOT" ]]; then
    echo "[expand-mapping] $MAPPING_ROOT is a symlink or not a directory you own; remove it or set TMPDIR" >&2
    return 1
fi
chmod 700 -- "$MAPPING_ROOT" || return 1
MAPPING_ROOT=$(realpath -e -- "$MAPPING_ROOT") || return 1

start_mapping_update() {
    local run_dir
    run_dir=$(mktemp -d -- "$MAPPING_ROOT/update.XXXXXX") || return 1
    if (( $# )); then
        cp -- "$1" "$run_dir/expanded-mapping.txt" || return 1
    fi
    TEMP_DIR="$run_dir"
    MAPPING_OUTPUT="$TEMP_DIR/expanded-mapping.txt"
    ANALYSIS_LOG="$TEMP_DIR/analysis.log"
}

# Direct callers can fill MAPPING_OUTPUT before applying. The CLI opens a
# workspace only after it has selected a writing command.
if [[ ${1:-} != --defer-workspace ]]; then
    start_mapping_update || return 1
fi

# Log function
log_analysis() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$ANALYSIS_LOG"
}

# Analyze Arch Linux packages for common tools
analyze_arch_packages() {
    log_analysis "Analyzing Arch Linux packages..." || return 1
    
    # Common development tools and their packages
    local common_tools=(
        # Build systems
        "cmake:cmake"
        "make:make"
        "ninja:ninja"
        "autoconf:autoconf"
        "automake:automake"
        "libtool:libtool"
        "meson:meson"
        
        # Compilers
        "gcc:gcc"
        "clang:clang"
        "g++:gcc"
        "clang++:clang"
        
        # Package managers
        "npm:npm"
        "cargo:rust"
        "maven:maven"
        "gradle:gradle"
        "pip:python-pip"
        "poetry:python-poetry"
        "yarn:yarn"
        
        # Development tools
        "python:python"
        "python3:python"
        "node:nodejs"
        "nodejs:nodejs"
        "rust:rust"
        "go:go"
        "java:jdk-openjdk"
        "javac:jdk-openjdk"
        "ruby:ruby"
        "php:php"
        "perl:perl"
        "lua:lua"
        "haskell:ghc"
        "ghc:ghc"
        "ocaml:ocaml"
        "nim:nim"
        "zig:zig"
        "crystal:crystal"
        "dart:dart"
        "kotlin:kotlin"
        "scala:scala"
        "groovy:groovy"
        "clojure:clojure"
        "erlang:erlang"
        "elixir:elixir"
        
        # Utilities
        "curl:curl"
        "wget:wget"
        "jq:jq"
        "gpg:gnupg"
        "gh:github-cli"
        "shellcheck:shellcheck"
        "bash:bash"
        "git:git"
        "ssh:openssh"
        "rsync:rsync"
        "tar:tar"
        "gzip:gzip"
        "bzip2:bzip2"
        "xz:xz"
        "zstd:zstd"
        "unzip:unzip"
        "zip:zip"
        "7z:7zip"
        "fakeroot:fakeroot"
        "sudo:sudo"
        
        # Documentation
        "asciidoc:asciidoc"
        "asciidoctor:ruby-asciidoctor"
        "sassc:sassc"
        "pandoc:pandoc"
        "doxygen:doxygen"
        
        # Libraries and frameworks
        "pkg-config:pkgconf"
        "pkgconf:pkgconf"
        "gettext:gettext"
        "intltool:intltool"
        "itstool:itstool"
        "desktop-file-validate:desktop-file-utils"
        "update-desktop-database:desktop-file-utils"
        "gtk-update-icon-cache:gtk-update-icon-cache"
        "glib-compile-schemas:glib2"
        "glib-compile-resources:glib2"
        "gobject-introspection:gobject-introspection"
        "g-ir-compiler:gobject-introspection"
        "g-ir-scanner:gobject-introspection"
        
        # Qt tools
        "qmake:qt5-base"
        "qmake6:qt6-base"
        "moc:qt5-base"
        "uic:qt5-base"
        "rcc:qt6-base"
        "lrelease:qt6-tools"
        "lupdate:qt6-tools"
        "linguist:qt6-tools"
        
        # GTK tools
        "gtk-builder-tool:gtk3"
        "gtk-encode-symbolic-svg:gtk3"
        "gtk-launch:gtk3"
        "gtk-query-settings:gtk3"
        "gtk4-builder-tool:gtk4"
        "gtk4-launch:gtk4"
        "gtk4-query-settings:gtk4"
        
        # Image processing
        "convert:imagemagick"
        "identify:imagemagick"
        "mogrify:imagemagick"
        "optipng:optipng"
        "jpegoptim:jpegoptim"
        "pngquant:pngquant"
        "svgo:svgo"
        "inkscape:inkscape"
        "gimp:gimp"
        
        # Audio/Video
        "ffmpeg:ffmpeg"
        "ffprobe:ffmpeg"
        "ffplay:ffmpeg"
        "sox:sox"
        "lame:lame"
        "oggenc:vorbis-tools"
        "oggdec:vorbis-tools"
        "flac:flac"
        "mp3gain:mp3gain"
        
        # Database tools
        "sqlite3:sqlite"
        "psql:postgresql"
        "mysql:mysql"
        "mongosh:mongodb"
        "redis-cli:redis"
        
        # Web development
        "nginx:nginx"
        "apachectl:apache"
        "lighttpd:lighttpd"
        "caddy:caddy"
        "certbot:certbot"
        "letsencrypt:certbot"
        
        # Container tools
        "docker:docker"
        "podman:podman"
        "kubectl:kubectl"
        "helm:helm"
        "terraform:terraform"
        "ansible:ansible"
        
        # Security tools
        "openssl:openssl"
        "gpg-agent:gnupg"
        "gpgconf:gnupg"
        "gpgme-config:gpgme"
        "libreoffice:libreoffice-still"
        "firefox:firefox"
        "chromium:chromium"
        
        # System tools
        "systemctl:systemd"
        "journalctl:systemd"
        "loginctl:systemd"
        "timedatectl:systemd"
        "hostnamectl:systemd"
        "localectl:systemd"
        "busctl:systemd"
        "coredumpctl:systemd"
        "systemd-analyze:systemd"
        "systemd-delta:systemd"
        "systemd-detect-virt:systemd"
        "systemd-inhibit:systemd"
        "systemd-machine-id-setup:systemd"
        "systemd-notify:systemd"
        "systemd-path:systemd"
        "systemd-run:systemd"
        "systemd-socket-activate:systemd"
        "systemd-stdio-bridge:systemd"
        "systemd-sysusers:systemd"
        "systemd-tmpfiles:systemd"
        "systemd-tty-ask-password-agent:systemd"
        "systemd-umount:systemd"
        "systemd-user-sessions:systemd"
        "systemd-verify:systemd"
        "udevadm:systemd"
        "bootctl:systemd"
        "kernel-install:systemd"
        "ukify:systemd-ukify"
        "dbus-daemon:dbus"
        "dbus-launch:dbus"
        "dbus-monitor:dbus"
        "dbus-send:dbus"
        "dbus-uuidgen:dbus"
        "dbus-cleanup-sockets:dbus"
        "dbus-run-session:dbus"
        "dbus-update-activation-environment:dbus"
        "dbus-binding-tool:dbus-glib"
        "dbus-glib-tool:dbus-glib"
        "dbus-gmain:dbus-glib"
        "dbus-viewer:dbus-viewer"
        "dbus-x11:dbus-x11"
    )
    
    # Write to output file
    for tool_mapping in "${common_tools[@]}"; do
        echo "$tool_mapping" >> "$MAPPING_OUTPUT" || return 1
    done
    
    log_analysis "Added ${#common_tools[@]} common tool mappings"
}

# Analyze system packages for provides
analyze_system_provides() {
    local -x LC_ALL=C LANGUAGE=C
    log_analysis "Analyzing system packages for provides..." || return 1
    
    # Get packages that provide common tools
    local provides_mappings=()
    
    # Check for packages that provide common tools
    local tools_to_check=(
        "getopt" "updpkgsums" "makepkg" "cmake" "make" "gcc" "clang"
        "python" "node" "rust" "go" "java" "npm" "cargo" "maven" "gradle"
        "curl" "jq" "gpg" "gh" "shellcheck" "bash" "git" "ssh" "rsync"
        "tar" "gzip" "bzip2" "xz" "zstd" "unzip" "zip" "7z" "fakeroot"
        "asciidoc" "sassc" "pkg-config" "gettext" "qmake" "moc" "uic"
        "ffmpeg" "sqlite3" "nginx" "docker" "kubectl" "openssl"
    )
    
    for tool in "${tools_to_check[@]}"; do
        local package
        package=$(pacman -Qo "/usr/bin/$tool" 2>/dev/null | awk '{print $5}' | sed 's/^.*\///' || true)
        if [[ -n "$package" ]]; then
            provides_mappings+=("$tool:$package")
        fi
    done
    
    # Write to output file
    for mapping in "${provides_mappings[@]}"; do
        echo "$mapping" >> "$MAPPING_OUTPUT" || return 1
    done
    
    log_analysis "Added ${#provides_mappings[@]} system provides mappings"
}

# Generate expanded mapping
generate_expanded_mapping() {
    local -x LC_ALL=C LANGUAGE=C
    if [[ -z ${MAPPING_OUTPUT:-} || -e "$MAPPING_OUTPUT" || -e "$ANALYSIS_LOG" ]]; then
        start_mapping_update || return 1
    fi
    log_analysis "Generating expanded mapping..." || return 1
    
    # Clear output file
    : > "$MAPPING_OUTPUT" || return 1
    
    # Run all analyses
    analyze_arch_packages || return 1
    analyze_system_provides || return 1
    
    # Sort and deduplicate
    sort -u "$MAPPING_OUTPUT" -o "$MAPPING_OUTPUT" || return 1
    
    # Count results
    local count
    count=$(wc -l < "$MAPPING_OUTPUT") || return 1
    log_analysis "Generated $count unique tool mappings" || return 1
    
    echo "Expanded mapping saved to: $MAPPING_OUTPUT"
    echo "Analysis log saved to: $ANALYSIS_LOG"
}

_resolve_mapping_target() {
    local mapping_path="$1"
    local checkout_root="$2"
    local -n _resolved_target="$3"
    local target rel_target

    if ! IFS= read -r -d '' target < <(realpath -eqz -- "$mapping_path"); then
        echo "[expand-mapping] Mapping library target could not be resolved: $mapping_path" >&2
        return 1
    fi
    if [[ ! -f "$target" || -L "$target" ]]; then
        echo "[expand-mapping] Mapping library target is not a regular file: $target" >&2
        return 1
    fi
    if ! IFS= read -r -d '' rel_target < <(realpath -ez --relative-base="$checkout_root" -- "$target"); then
        echo "[expand-mapping] Mapping library target could not be checked against checkout $checkout_root: $target" >&2
        return 1
    fi
    if [[ -z "$rel_target" || "$rel_target" == /* || "$rel_target" == . || "$rel_target" == .. || "$rel_target" == ../* ]]; then
        echo "[expand-mapping] Refusing to update mapping library target outside checkout $checkout_root: $target" >&2
        return 1
    fi
    _resolved_target="$target"
}

_acl_has_extended_entries() {
    local line
    while IFS= read -r line; do
        case "$line" in
            ''|'#'*|user::*|group::*|other::*) ;;
            *) return 0 ;;
        esac
    done <<< "$1"
    return 1
}

_preserve_mapping_attributes() {
    local target_file="$1"
    local staged_file="$2"
    local has_getfacl=0
    local target_acl staged_acl target_meta staged_meta target_ls staged_ls

    chown --reference="$target_file" -- "$staged_file" || return 1

    if command -v getfacl >/dev/null 2>&1; then
        has_getfacl=1
        target_acl=$(getfacl -pncE -- "$target_file") || return 1
        staged_acl=$(getfacl -pncE -- "$staged_file") || return 1
        if [[ -z "$target_acl" || -z "$staged_acl" ]]; then
            echo "[expand-mapping] Could not read ACL for $target_file" >&2
            return 1
        fi
        if _acl_has_extended_entries "$target_acl" || _acl_has_extended_entries "$staged_acl"; then
            setfacl -n --set-file=- -- "$staged_file" <<< "$target_acl" || return 1
        fi
    else
        target_ls=$(ls -ld -- "$target_file") || return 1
        staged_ls=$(ls -ld -- "$staged_file") || return 1
        if [[ "${target_ls%% *}" == *+ || "${staged_ls%% *}" == *+ ]]; then
            echo "[expand-mapping] getfacl is required to preserve ACLs on $target_file" >&2
            return 1
        fi
    fi

    chmod --reference="$target_file" -- "$staged_file" || return 1

    target_meta=$(stat -c '%u:%g %04a' -- "$target_file") || return 1
    staged_meta=$(stat -c '%u:%g %04a' -- "$staged_file") || return 1
    if [[ "$staged_meta" != "$target_meta" ]]; then
        echo "[expand-mapping] Could not preserve ownership or mode on $target_file" >&2
        return 1
    fi
    if (( has_getfacl )); then
        staged_acl=$(getfacl -pncE -- "$staged_file") || return 1
        if [[ "$staged_acl" != "$target_acl" ]]; then
            echo "[expand-mapping] Could not preserve ACL on $target_file" >&2
            return 1
        fi
    fi
}

_apply_expanded_mapping_locked() {
    local tool_mapping_file="$1"
    local checkout_root="$2"
    local backup_file="$3"
    local new_mapping_file="$4"
    local target_file target_dir target_name
    local line mapping tool package existing_tool found

    _resolve_mapping_target "$tool_mapping_file" "$checkout_root" target_file || return 1
    target_dir="${target_file%/*}"
    target_name="${target_file##*/}"
    [[ -n "$target_dir" ]] || target_dir=/

    # Create backup
    cp --preserve=mode -- "$target_file" "$backup_file" || return 1
    
    # Read existing mappings. The file is rebuilt from the recognised arms only, so any
    # other line inside the case block would be dropped: refuse the update instead.
    local existing_mappings=()
    local existing_re='^[[:space:]]*([a-zA-Z0-9_.+-]+)\)[[:space:]]*echo[[:space:]]+"([^"]+)"[[:space:]]*;;[[:space:]]*(#.*)?$'
    local case_re='^[[:space:]]*case[[:space:]].*[[:space:]]in[[:space:]]*(#.*)?$'
    local esac_re='^[[:space:]]*esac([[:space:]]|;|$)'
    local skip_re='^[[:space:]]*(#.*)?$'
    # shellcheck disable=SC2016 # matches the text of the arm
    local default_re='^[[:space:]]*\*\)[[:space:]]*echo[[:space:]]+"\$(1|tool|\{1\}|\{tool\})"[[:space:]]*;;[[:space:]]*(#.*)?$'
    local in_case=0 line_no=0
    # Bash runs the first matching arm, but the rebuilt file is sorted, so a second arm for
    # one name with another package could end up first: refuse it. An exact repeat collapses.
    local -A arm_line=() arm_package=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        line_no=$((line_no + 1))
        if [[ "$line" =~ $existing_re ]]; then
            tool="${BASH_REMATCH[1]}"
            package="${BASH_REMATCH[2]}"
            if [[ -n "${arm_line[$tool]+set}" ]]; then
                if [[ "${arm_package[$tool]}" != "$package" ]]; then
                    echo "[expand-mapping] $target_file:$line_no: duplicate case arm for $tool (first arm at line ${arm_line[$tool]})" >&2
                    echo "[expand-mapping] Keep one arm per name: remove the arm that is no longer wanted" >&2
                    return 1
                fi
                continue
            fi
            arm_line[$tool]=$line_no
            arm_package[$tool]=$package
            existing_mappings+=("$tool:$package")
        elif (( in_case )); then
            if [[ "$line" =~ $esac_re ]]; then
                in_case=0
            elif [[ ! "$line" =~ $skip_re && ! "$line" =~ $default_re ]]; then
                echo "[expand-mapping] $target_file:$line_no: unsupported case arm: ${line#"${line%%[![:space:]]*}"}" >&2
                echo "[expand-mapping] Rewrite it as one-line arms of the form: name) echo \"pkg\" ;;" >&2
                return 1
            fi
        elif [[ "$line" =~ $case_re ]]; then
            in_case=1
        fi
    done < "$backup_file" || return 1
    
    # Read new mappings
    local new_mappings=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ ^([a-zA-Z0-9_.+-]+):([a-zA-Z0-9_.+-]+)$ ]]; then
            new_mappings+=("${BASH_REMATCH[1]}:${BASH_REMATCH[2]}")
        fi
    done < "$MAPPING_OUTPUT" || return 1
    
    # Merge mappings (existing mappings are preserved)
    local merged_mappings=()
    local seen_tools=()
    
    # Add existing mappings first
    for mapping in "${existing_mappings[@]}"; do
        tool="${mapping%%:*}"
        merged_mappings+=("$mapping")
        seen_tools+=("$tool")
    done
    
    # Add new mappings (skip if tool already exists)
    for mapping in "${new_mappings[@]}"; do
        tool="${mapping%%:*}"
        found=0
        for existing_tool in "${seen_tools[@]}"; do
            if [[ "$tool" == "$existing_tool" ]]; then
                found=1
                break
            fi
        done
        
        if [[ $found -eq 0 ]]; then
            merged_mappings+=("$mapping")
            seen_tools+=("$tool")
        fi
    done
    
    # Sort mappings by tool name
    if (( ${#merged_mappings[@]} > 0 )); then
        local sorted_mappings
        sorted_mappings=$(printf '%s\n' "${merged_mappings[@]}" | sort) || return 1
        mapfile -t merged_mappings <<< "$sorted_mappings"
    fi
    
    # Generate new tool-mapping.sh
    cat > "$new_mapping_file" << 'EOF' || return 1
#!/bin/bash
# Tool to package mapping for Arch Linux
# Copyright © 2025 Eser KUBALI <lxldev.contact@gmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later

# This file is part of AURGen project and is licensed under
# the GNU General Public License v3.0 or later.
# See the LICENSE file in the project root for details.

# Prevent direct execution
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "This script is a library and must be sourced, not executed." >&2
    exit 1
fi

set -euo pipefail

# Map tool names to their containing packages
# Usage: map_tool_to_package <tool_name>
# Returns: package name that contains the tool
map_tool_to_package() {
    local tool="$1"
    
    # Tool to package mapping for Arch Linux
    case "$tool" in
EOF
    
    # Add mappings
    for mapping in "${merged_mappings[@]}"; do
        tool="${mapping%%:*}"
        package="${mapping#*:}"
        echo "        $tool) echo \"$package\" ;;" >> "$new_mapping_file" || return 1
    done
    
    # Add default case
    cat >> "$new_mapping_file" << 'EOF' || return 1
        
        # Default: return the tool name as-is if no mapping exists
        *) echo "$tool" ;;
    esac
}
EOF
    
    # Show statistics
    local existing_count=${#existing_mappings[@]}
    local new_count=${#new_mappings[@]}
    local merged_count=${#merged_mappings[@]}
    local added_count=$((merged_count - existing_count))
    
    echo "Mapping update summary:"
    echo "  Existing mappings: $existing_count"
    echo "  New mappings found: $new_count"
    echo "  Total mappings after merge: $merged_count"
    echo "  Added mappings: $added_count"
    
    # Prepare a sibling beside the resolved target, then let the updating shell commit the rename.
    local staged
    staged=$(
        local sibling
        sibling=$(mktemp -- "${target_dir%/}/.${target_name}.XXXXXX") || exit 1
        trap 'rm -f -- "$sibling"' EXIT
        trap 'exit 1' HUP INT TERM PIPE
        cp -- "$new_mapping_file" "$sibling" >&2 &&
            bash -n -- "$sibling" >&2 &&
            _preserve_mapping_attributes "$target_file" "$sibling" >&2 &&
            printf '%s\n' "$sibling" &&
            trap - EXIT
    ) || return 1
    if ! mv -fT -- "$staged" "$target_file"; then
        rm -f -- "$staged"
        return 1
    fi
    echo "✅ Updated lib/tool-mapping.sh with $added_count new mappings"
    echo "📁 Backup saved to: $backup_file"
}

# Apply expanded mapping to tool-mapping.sh
apply_expanded_mapping() {
    local -x LC_ALL=C LANGUAGE=C
    local lib_dir checkout_root
    if ! IFS= read -r -d '' lib_dir < <(realpath -ez -- "$LIB_DIR"); then
        echo "[expand-mapping] Mapping library directory could not be resolved: $LIB_DIR" >&2
        return 1
    fi
    checkout_root="$lib_dir"
    if [[ "$lib_dir" == */lib && "$lib_dir" != /lib ]]; then
        checkout_root="${lib_dir%/lib}"
    fi
    local tool_mapping_file="${lib_dir%/}/tool-mapping.sh"
    # A direct caller can apply the same input again. Keep the first recovery copy.
    if [[ -e "$TEMP_DIR/tool-mapping.sh.backup" ]]; then
        start_mapping_update "$MAPPING_OUTPUT" || return 1
    fi
    local backup_file="$TEMP_DIR/tool-mapping.sh.backup"
    local new_mapping_file="$TEMP_DIR/new-tool-mapping.sh"

    # Hold a stable per-checkout lock from target resolution through rename.
    local lock_fd rc=0
    exec {lock_fd}<"$lib_dir" || return 1
    if flock "$lock_fd"; then
        _apply_expanded_mapping_locked "$tool_mapping_file" "$checkout_root" "$backup_file" "$new_mapping_file" || rc=$?
        flock -u "$lock_fd" || true
    else
        rc=1
    fi
    exec {lock_fd}<&-
    return "$rc"
}

# Main function
expand_tool_mapping() {
    echo "Starting tool mapping expansion..."
    generate_expanded_mapping || return 1
    
    # Apply the expanded mapping to tool-mapping.sh
    apply_expanded_mapping || return 1
    
    echo "Done! Tool mapping has been updated."
}
