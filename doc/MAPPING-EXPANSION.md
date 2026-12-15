# Tool Mapping Expansion

This document describes the tool mapping expansion system for AURGen.

## Overview

The tool mapping expansion system automatically discovers and maps tool names to their containing packages in Arch Linux. It analyzes multiple sources to build a comprehensive mapping of development tools.

## Workflow

The expansion workflow consists of two main steps:

1. **Expand** - Use `./scripts/update-mapping expand` to discover new tools from repositories
2. **Apply** - The expansion automatically applies changes to `lib/tool-mapping.sh`

### Complete Workflow

```bash
# Run the complete workflow (expand + apply)
./scripts/update-mapping workflow

# Or run steps individually
./scripts/update-mapping expand      # Expand and apply
./scripts/update-mapping status      # Show current statistics
./scripts/update-mapping check       # Check what's available
```

## How It Works

### 1. Arch Linux Package Analysis

The system analyzes common development tools and their packages:

- **Build systems**: cmake, make, ninja, autoconf, automake, libtool, meson
- **Compilers**: gcc, clang, g++, clang++
- **Package managers**: npm, cargo, maven, gradle, pip, poetry, yarn
- **Languages**: python, node, rust, go, java, ruby, php, perl, lua, haskell, ocaml, nim, zig, crystal, dart, kotlin, scala, groovy, clojure, erlang, elixir
- **Utilities**: curl, wget, jq, gpg, gh, shellcheck, bash, git

### 2. System Package Analysis

Checks system packages for tools that provide common development utilities.

### 3. Existing Mappings Are Kept

Expansion only adds tools that have no mapping yet:
- Every existing mapping in `lib/tool-mapping.sh` is kept as it is
- A tool that is already mapped is never re-mapped, even when the repositories now name a newer package (GTK4, Qt6, etc.)
- To update an outdated mapping, edit `lib/tool-mapping.sh` by hand
- A hand edit keeps the one-line `name) echo "pkg" ;;` form; an update refuses a case block that holds any other arm (such as `a|b)` or a single-quoted body) or a second arm for one name with another package, and leaves the file untouched

## Output Files

Each update run creates a private per-run directory `${TMPDIR:-/tmp}/aurgen-mapping/update.XXXXXX/` containing its scratch files:

- **`expanded-mapping.txt`** - Raw expanded mappings
- **`analysis.log`** - Detailed analysis log
- **`tool-mapping.sh.backup`** - Backup of original mapping for that run
- **`new-tool-mapping.sh`** - The generated mapping, before it is copied over `lib/tool-mapping.sh`
- **`workflow.log`** - Log of the `scripts/update-mapping` run

The updated mapping replaces the repository's `lib/tool-mapping.sh` in place.

## Safety Features

- **Automatic backups** before any changes
- **Git version control** for easy rollback
- **Clean output** showing exactly what changed
- **No complex version conflicts** - just simple expansion

## Examples

### Basic Expansion

```bash
./scripts/update-mapping expand
```

### Check Current Status

```bash
./scripts/update-mapping status
```

### Dry Run (see what would be done)

```bash
./scripts/update-mapping --dry-run workflow
./scripts/update-mapping --dry-run expand
```

### Check Available Updates

```bash
./scripts/update-mapping check
```

## Troubleshooting

### Restore from Backup

Each update run saves its backup in a per-run directory (`${TMPDIR:-/tmp}/aurgen-mapping/update.XXXXXX/tool-mapping.sh.backup`), so restore from the backup printed by that run:

- After `./scripts/update-mapping workflow`, run the exact `cp -- ...` command printed under `To restore from backup:`.
- After `./scripts/update-mapping expand`, copy the exact path printed after `Backup saved to:` back over `lib/tool-mapping.sh`:

```bash
cp -- "<backup-path>" lib/tool-mapping.sh
```

### Git Rollback

Since the mapping is under git version control:

```bash
git checkout lib/tool-mapping.sh
```

### Check What's Available

```bash
./scripts/update-mapping check
```

## Integration

The expanded mapping is automatically integrated into AURGen's dependency detection system. When AURGen runs, it will use the updated mappings to find the correct packages for detected tools. 