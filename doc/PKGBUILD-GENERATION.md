# PKGBUILD Generation

AURGen automatically generates and manages PKGBUILD files through a template-based system:

## Configuration System

AURGen includes a flexible configuration system that allows you to customize which directories are copied during package installation. This is particularly useful for projects that don't need all the default directories or have custom directory structures.

### Overview

The configuration system automatically generates two files in the `aur/` directory when PKGBUILD.0 is created for the first time:
- **`aurgen.install.yaml`** - Your project's active configuration (includes AUR integration settings)
- **`aurgen.install.yaml.example`** - Reference example with documentation (includes AUR integration examples)

### Configuration File Locations
- `aur/aurgen.install.yaml` - Default project-specific configuration file (or the path specified via `-c, --config FILE` or `AURGEN_CONFIG_FILE`)
- `aur/aurgen.install.yaml.example` - Example configuration file with documentation

### Configuration Format

The configuration uses a structured YAML format for better readability and maintainability:

```yaml
section_name:
  source: source_directory
  destination: destination_path
  permissions: executable|read-only|0750
  exclude: [item1, item2, ...]
```

**Field Descriptions:**
- `section_name` - Unique identifier for this configuration section
- `source` - Any safe repo-relative directory to copy from. Path components may contain letters, digits, `.`, `_`, and `-`, separated by `/`; `.` and `..` components are rejected. An unsafe source is a config error
- `destination` - Destination path in the package (supports `$pkgname` variable)
- `permissions` - Permission type: `executable` (755), `read-only` or `readonly` (644, but 755 for a file that is executable in the repository, such as a helper program in `lib/`), or an octal mode of three or four digits (`750`, `0750`) for every file; `644` means `read-only`. Any other value is a config error: the run stops and names the section
- `exclude` - **Optional**: Array of subdirectory names to exclude (a file name does not exclude that file). Write it inline (`[a, b]`) or as a block list of `- item` lines.

### Examples
```yaml
# Basic examples
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: []

libraries:
  source: lib
  destination: usr/lib/$pkgname
  permissions: read-only
  exclude: []

# Exclude specific subdirectories. Keep them on the only rule for etc/:
# a second rule with the same source and destination copies etc/ again.
config:
  source: etc
  destination: etc/$pkgname
  permissions: read-only
  exclude: [test, temp]

shared_data_with_exclusions:
  source: share
  destination: usr/share/$pkgname
  permissions: read-only
  exclude: [docs, examples]

# Exclude single directory
local_data:
  source: local
  destination: usr/local/$pkgname
  permissions: read-only
  exclude: [cache]

# Disable a section (comment out)
# headers:
#   source: include
#   destination: usr/include/$pkgname
#   permissions: read-only
#   exclude: []
```

### Managing Configuration

**Generate Configuration:**
```bash
aurgen config init        # Create a project-tailored starter configuration (or import aur/PKGBUILD)
aurgen config generate    # Create default configuration file (fails if it already exists)
```

**Edit Configuration:**
```bash
aurgen config edit        # Open in default editor
```

**View Configuration:**
```bash
aurgen config show        # Display current configuration
aurgen config show effective  # Print parsed package metadata and copy rules
aurgen config detect      # Print auto-detected metadata, dependencies, and copy rules
aurgen config validate    # Validate syntax and show active rules
```

**Reset Configuration:**
```bash
aurgen config reset       # Reset to defaults (existing file must be tracked and clean)
```

When `aurgen.install.yaml` does not parse (an unknown `package:` key, for example), `config edit` and `config reset` still run, `config show` prints the file, `config help` prints its help, and `config validate` and `doctor` report the error and exit 1. Every other mode or `config` action, `config show effective` included, stops on that file so it can be repaired from config mode. `config generate` refuses to replace a file that already exists.

**Get Help:**
```bash
aurgen config help        # Show detailed usage information
```

#### Import from a PKGBUILD

```bash
aurgen config import [path]
```

The command reads a PKGBUILD's fields, source kind, `install_vars`, `post_package`, `prepare`, `check`, and the first `validpgpkeys` fingerprint (written as `gpg_key`, so `aur` keeps signing with the pinned key) (default path `aur/PKGBUILD`) and appends a `package:` section to the configuration. It refuses to run when a `package:` section already exists. Generation writes no architecture-specific metadata arrays, so a recipe that sets `depends_<arch>`, `makedepends_<arch>`, `checkdepends_<arch>`, `optdepends_<arch>`, `conflicts_<arch>`, `provides_<arch>` or `replaces_<arch>` for one of its `arch` entries stops the import with a message naming each such array, and the configuration is left unchanged. A variable such as `depends_note`, whose suffix is not in `arch`, is ignored. On the first run, when `aur/aurgen.install.yaml` is missing and `aur/PKGBUILD` exists, aurgen does the same import by itself. It skips a PKGBUILD beside `aur/PKGBUILD.0` or `aur/.PKGBUILD.0.stamp`: every generation leaves those, so that PKGBUILD is aurgen's own output and the run uses the defaults. Until a `package:` section exists, `aurgen clean` keeps such a hand-written `aur/PKGBUILD`: always when no configuration file exists, and beside one only when Git cannot restore it unchanged (see [USAGE.md](USAGE.md#clean)).

A recipe with a `source` array needs one upstream entry that generation can write again. GitHub's tag archive becomes `source: 'archive'`, whether it is written as `$url/archive/refs/tags/v$pkgver.tar.gz` or in the short form `$url/archive/v$pkgver.tar.gz`, each with or without the `v`; the generated recipe always uses the `refs/tags` form. `git+$url.git#tag=v$pkgver?signed` becomes `signed-tag`. The release tarball `$pkgname-$pkgver.tar.gz` (with its optional `.sig` or `.asc`) and a plain `git+$url.git` become `release`. A `git+$url.git#branch=<name>` source becomes `release` and sets `git_branch` to `<name>`. Any other entry stops the import with a message naming it, and the configuration is left unchanged.

The recipe's `package()` must run `make install`. Only a `cd` into the source root may come before that line, written as `cd "$srcdir/$pkgname-$pkgver"` or, when it is the function's first `cd`, as the relative `cd "$pkgname-$pkgver"`. `DESTDIR` must be `$pkgdir`, with or without a trailing slash. The lines after `make install` become `post_package` (a heredoc there stops the import). A recipe that installs with `install -D` lines instead is refused with `package() has no make install line`, by `config import` and by the first run alike, and the configuration is left unchanged. For such a recipe, do one of these:

- Let aurgen generate its own recipe: commit `aur/PKGBUILD` and, when present, `aur/.SRCINFO` unchanged (`git add -f`), then run `aurgen config generate`. This does not adopt the old recipe; the next build replaces it, so carry over its install steps as copy rules or [`post_package`](#package-section).
- Keep the recipe by hand: write it as `aur/PKGBUILD.0`, without an `aur/.PKGBUILD.0.stamp`. Nothing is imported then, and aurgen uses that file as the template (see [PKGBUILD.0 Template](#pkgbuild0-template) for committing it and updating its `pkgver=`).

### Default Configuration

The default configuration includes these sections:

```yaml
# Executable files
executables:
  source: bin
  destination: usr/bin
  permissions: executable
  exclude: []

# Library files
libraries:
  source: lib
  destination: usr/lib/$pkgname
  permissions: read-only
  exclude: []

# Configuration files
config:
  source: etc
  destination: etc/$pkgname
  permissions: read-only
  exclude: []

# Shared data files
shared_data:
  source: share
  destination: usr/share/$pkgname
  permissions: read-only
  exclude: []

# Header files
headers:
  source: include
  destination: usr/include/$pkgname
  permissions: read-only
  exclude: []

# Local data files
local_data:
  source: local
  destination: usr/local/$pkgname
  permissions: read-only
  exclude: []

# Variable data files
variable_data:
  source: var
  destination: var/$pkgname
  permissions: read-only
  exclude: []

# Optional data files
optional_data:
  source: opt
  destination: opt/$pkgname
  permissions: read-only
  exclude: []

# AUR Integration Configuration
aur_integration:
  aur_repo_dir: ~/.local/share/aurgen/aur
  auto_push: true
  commit_message: "Update to version {version}"
  # git_user_name: "Your Name"
  # git_user_email: "your.email@example.com"
  # SSH key for AUR authentication. When unset, ~/.ssh/config is used.
  # ssh_key: ~/.ssh/aur
  validate_before_push: true
```

**Projects their build system installs:** with CMake, Meson, Autotools, Python (PEP 517 or `setup.py`), or a Makefile with an `install` rule, the project's own installer writes every file, and copying `lib/` or `include/` as well would ship raw sources beside it. For these projects no default copy rule is active: without a configuration file nothing is copied, and `config generate`, `config reset`, `config import` and the first run write the copy sections above commented out. Uncomment a section only for files the build system does not install: a section that the file lists always copies, except in a `package()` that runs `make install`, which skips all of them (see [package](#package)). Rust, Go, Node, no-build projects and a Makefile without an `install` rule keep the active defaults, with one exception: when `package.json` has a non-empty `bin` or `directories.bin` field, npm installs the declared commands together with the modules they load, so the `bin` and `lib` rules are off in the same way. The other rules of such a project stay active.

**FHS layouts in `lib/`, `etc/` and `share/`:** when one of these directories already mirrors the system tree, its default destination is the parent directory instead of `<parent>/$pkgname`. `share/applications/x.desktop` then installs as `usr/share/applications/x.desktop`, and `share/<pkgname>/d.conf` as `usr/share/<pkgname>/d.conf`. This applies when all of these hold:

- Every top-level entry is a real directory (no loose files or symlinks).
- At least one has the package name or a system-wide name from the table.
- Every other one has an accompanying name from the table. `share/doc` and `share/licenses` count only when they hold nothing but a `<pkgname>/` directory.

In a Git work tree every tracked file counts, except a `.gitkeep` or `.keep` placeholder. A tracked `share/README.md` therefore keeps `usr/share/$pkgname`. To get the system paths, move such a file out of `share/`, or set `destination: usr/share` yourself. An untracked editor backup or an ignored file does not change the destination. Outside a Git work tree every entry on disk counts, hidden ones included.

| Source | System-wide names | Accompanying names | Destination |
|--------|-------------------|--------------------|-------------|
| `lib/` | `systemd`, `udev`, `sysusers.d`, `tmpfiles.d` | `binfmt.d`, `environment.d`, `modprobe.d`, `modules-load.d`, `sysctl.d` | `usr/lib` |
| `etc/` | `xdg`, `profile.d`, `udev`, `sudoers.d` | `cron.d`, `dbus-1`, `default`, `logrotate.d`, `modprobe.d`, `modules-load.d`, `pam.d`, `polkit-1`, `sysctl.d`, `systemd` | `etc` |
| `share/` | `applications`, `man`, `metainfo`, `bash-completion`, `zsh`, `fish`, `dbus-1`, `polkit-1`, `mime` | `appdata`, `doc/<pkgname>`, `fonts`, `glib-2.0`, `icons`, `licenses/<pkgname>`, `locale`, `pixmaps`, `themes`, `wayland-sessions`, `xsessions` | `usr/share` |

Any other layout keeps `<parent>/$pkgname`, for example a `share/` with loose files, with only `themes/` and `icons/`, or with a private directory such as `examples/` next to `man/`. `config init`, `config generate` and the first run write the destination this rule picks, and `config detect` prints it while no configuration file exists. A destination already in `aurgen.install.yaml` is never changed; when the layout changes later and the file still has `<parent>/$pkgname`, the run that writes `PKGBUILD.0` prints a warning with the destination to set.

**Configuration files under `/etc`:** on an upgrade pacman overwrites a file the user edited unless `backup=()` names it. When `config init` writes an `etc` copy rule, it therefore lists every tracked regular file that the rule installs in the release package under `package.backup`, for example `backup: [etc/mytool/mytool.conf]`. A `$pkgname` in the destination is written as the package name. While `package.backup` is unset, `config detect` prints the same list as `backup` (also in `--json`), without the files under the rule's `exclude` directories. Neither lists anything when no copy rule installs below `etc/`.

The list is written once: add a later `etc/` file to `package.backup` yourself. `config generate` and the first run write no `backup`. The list covers the `-git` package too: a destination of `etc/$pkgname` is `etc/<name>` in both packages (see "Package name in `git` mode" in [AUR.md](AUR.md)).

### AUR Integration Configuration

The configuration file also includes AUR integration settings that control how your package is deployed to the Arch User Repository (AUR). `config generate` and first-run generation include them as active settings; `config init` writes them commented, so the defaults apply.

**Key AUR Integration Settings:**
- **`aur_repo_dir`**: Directory where local AUR repositories are stored
- **`auto_push`**: Whether to automatically push changes to AUR after deployment
- **`commit_message`**: Template for commit messages (supports `{version}` placeholder)
- **`git_user_name`** and **`git_user_email`**: Git configuration for AUR commits
- **`ssh_key`**: SSH key for AUR authentication
- **`validate_before_push`**: Whether to validate repository before pushing

For complete AUR integration documentation, see [doc/AUR-INTEGRATION.md](AUR-INTEGRATION.md).

### Exclusions

The exclusion feature allows you to copy most of a directory while excluding specific subdirectories. This is particularly useful for:

- **Development files**: Exclude `test/`, `temp/`, `backup/` directories
- **Documentation**: Exclude `docs/`, `examples/` when not needed in the package
- **Build artifacts**: Exclude `cache/`, `logs/` directories
- **Development tools**: Exclude IDE-specific directories like `.vscode/`, `.idea/`

**Exclusion Patterns:**
- Each exclusion names a subdirectory of the source directory and skips everything under it; a single file cannot be excluded
- Multiple exclusions are specified as YAML arrays: `[item1,item2]` or `[item1, item2]` with a space after the comma. A name written in quotes is stored without the quotes
- Exclusions are case-sensitive and must match exact directory names
- The exclude field is optional - use an empty array `[]` to copy everything

**Examples:**
```yaml
# Exclude development and temporary files
config:
  source: etc
  destination: etc/$pkgname
  permissions: read-only
  exclude: [test, temp, backup]

# Exclude documentation and examples
shared_data:
  source: share
  destination: usr/share/$pkgname
  permissions: read-only
  exclude: [docs, examples]

# Exclude cache and log directories
variable_data:
  source: var
  destination: var/$pkgname
  permissions: read-only
  exclude: [cache, logs]
```

### Important Notes

- **Project-Specific**: Configuration files are stored in the `aur/` directory and are specific to each project
- **Auto-Generation**: Files are automatically created when PKGBUILD.0 is generated for the first time
- **No Overwriting**: Existing configuration files are never overwritten automatically
- **Reset Recovery**: An existing configuration file must be tracked and clean in a Git work tree before reset; otherwise, commit it or delete it by hand first. To restore the committed version, run the `git checkout -- <path>` command that reset prints, which names the file it reset: `git checkout -- aur/aurgen.install.yaml` for the default configuration, or the path selected with `-c <file>` or `AURGEN_CONFIG_FILE` for an alternate one, quoted when it contains spaces (for example `git checkout -- 'aur/alt config.yaml'`). Checking out the default path after resetting an alternate configuration leaves that file reset and discards unrelated unstaged edits in `aur/aurgen.install.yaml`. A reset of a missing file only generates it and prints no restore command; delete the generated file to undo it.
- **Validation**: Use `aurgen config validate` to check your configuration syntax
- **YAML Format**: The new YAML format provides better structure and readability compared to the previous colon-separated format
- **Section-Based**: Each configuration section can be independently enabled, disabled, or customized
- **Permission Types**: Use `executable` for executable files (755), `read-only` for data files (644), or a three- or four-digit octal mode (`750`, `0750`)

## Package section

`aur/aurgen.install.yaml` may contain a top-level `package:` mapping. That mapping is package metadata, not a copy rule. Detected values stay in place. Entries in the mapping are added, or they replace the detected value when the key says so. An absent `package:` section leaves every key empty and the generator uses detection alone.

Lists may be inline (`[a, b]`; a comma inside a quoted item, escaped quotes included, stays in that item), a block of `-` items, or a single scalar (`license: MIT` is a one-item list). A block item is kept intact, so an `optdepends` entry may contain `: `. An empty list, `makedepends` included, is omitted from the PKGBUILD.

### Keys

- `name` — `pkgname`. Default is the repository name, lowercased: the `origin` remote's basename with a trailing `.git` removed, otherwise the git root directory. A dot inside the name is kept (`my.tool`). A repository whose owner and name are the same is accepted when that owner matches the owner in the `PKGBUILD.0` `url`. Allowed characters are lowercase letters, digits, and `@._+-`, with no leading `.` or `-`. The `origin` URL has to be a GitHub URL (`https://github.com/...` or `git@github.com:...`). Any other origin, or none, is refused before `local`, `aur`, and `git` delete generated files.
- `description` — replaces the detected `pkgdesc` (detected from `gh`, PEP 517 `pyproject.toml` `[project]` `description`, `Cargo.toml` `[package]` `description`, `package.json` `.description`, `README.md`, or `$PKGNAME`).
- `url` — replaces the generated `url=` field (defaults to the GitHub repository URL). `archive` and `signed-tag` sources still fetch from the project's GitHub repository URL.
- `epoch` — sets PKGBUILD `epoch=` (positive integer, omitted when unset).
- `gpg_key` — signing key fingerprint (40 hex characters), or a hex suffix of at least 16 characters, matched case-insensitively against exactly one secret key that can sign and is not expired, revoked, disabled, or invalid. No unique match stops the run. `GPG_KEY_ID` takes precedence.
- `license` — list that replaces the detected license. The first item is also the license id written into `PKGBUILD.HEADER`.
- `install` — file name of a `.install` script in `aur/`, next to this config. An existing file takes precedence. A missing file falls back to generation when units or messages are available; otherwise it is rejected. A path or a leading `.` is always rejected.
- `install_messages` — optional mapping of `post_install`, `post_upgrade`, and `pre_remove` to block lists of literal message lines. A hand-written `install` file takes precedence.
- `check` — `true`, `false`, or a shell command. See [check()](#check).
- `source` — `release` (default), `archive`, or `signed-tag`. Any other value is an error.
  - `release` keeps the existing release-tarball or VCS source selection and `cd`s into `"$srcdir/$pkgname-$pkgver"`, the one top directory of the release tarball.
  - `archive` sets `source=("$pkgname-$pkgver.tar.gz::$url/archive/refs/tags/v$pkgver.tar.gz")` and `cd`s into `"$srcdir/<repo>-$pkgver"`. No `validpgpkeys` line is written.
  - `signed-tag` sets `source=("$pkgname::git+$url.git#tag=v$pkgver?signed")`, `cd`s into `"$srcdir/$pkgname"`, and adds `git` to `makedepends` when it is not already there. If a local source has the checkout name, the generator appends `-src` until the name is free. The `PKGBUILD.0` template omits `validpgpkeys`; aur mode inserts the verified tag signer's fingerprint into the final `PKGBUILD`. No secret signing key is needed, and a preset signing key does not replace the tag signer. aur mode reads that signer even on a dry run (`aurgen --dry-run aur`, `aurgen test`), so the local signed tag must exist first; only the check that the tag is on `origin` is skipped on a dry run. Create the local signed tag (`git tag -s v<pkgver>`) before running those checks; it can be moved with `git tag -f -s` until it is pushed.
  - `archive` and `signed-tag` prefer the local tag `v<pkgver>`, then `<pkgver>`, and default to `v<pkgver>` when neither exists. The bare form writes `$pkgver` in the source instead of `v$pkgver` and prints one notice during generation. Remote checks, optional tag pushes, and signed-tag verification use the same selected tag.
- `git_branch` — the branch the `-git` package tracks: `aurgen git` writes `#branch=<name>` into `source=` (in `PKGBUILD` and `PKGBUILD.git`, also for a hand-written `PKGBUILD.0`) instead of the `origin/HEAD` branch, for a project that develops on `develop` or `next` while GitHub's default branch stays on the stable line. Unlike `git remote set-head origin <branch>`, it is recorded in the config and survives a fresh clone. The value must match `^[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)*$`, must not start with `-` and must not be `HEAD`; any other value stops loading (and `config validate`) with an error naming `package.git_branch`. When `refs/remotes/origin/<branch>` is not known locally, git mode prints one warning and writes the branch anyway; it makes no network call. `local` and `aur` ignore the key.
- `arch` — architecture list. See [arch](#arch).
- `depends` — extra runtime dependencies added to detection, or `!name` entries that drop a detected runtime dependency. See [depends](#depends).
- `optdepends` — written as given. A command that a script first checks for (`command -v`, `type`, `hash` or `which`) is only printed as an `optdepends suggestion` on stderr; it is not added to this array. A detected runtime dependency whose base is listed here stays out of `depends`.
- Runtime detection names, once per run on stderr, the commands it found in shipped scripts but could not map to a package (`[detect_runtime_deps] no package mapping for: ...`); shell builtins and names of the project's own files are left out. Add the right package for each to `depends` if the script needs it.
- For a PEP 517/621 project, a `[project] dependencies` entry with no package mapping is never guessed into `depends`; it is named once per run on stderr (`[detect_runtime_deps] no package mapping for pyproject dependencies: ...`) so the Arch package can be added to `depends`. Entries excluded by platform markers, `[project.optional-dependencies]`, and names whose `python-<name>` is already listed in `depends` or `optdepends` (or dropped with `!python-<name>`) are not named; a name that already starts with `python-` (such as `python-dateutil`) is also covered when it is listed, or dropped, as itself. `aurgen config import` does not report them; the next generation does, against the imported `depends`.
- `makedepends` — names added after the detected build dependencies, once each. An entry that equals the base name of a `depends` entry is not repeated; a versioned entry such as `systemd>=249` is kept. A detected name whose base is listed in `optdepends` is dropped: an optional tool a script mentions is not a build dependency. Detected names that are members of `base-devel` are dropped; a name written in this list is kept. `signed-tag` adds `git` when it is missing. An entry written `!name` drops that build dependency from the detected list (for example `makedepends: ["!cmake"]`) and is never written itself.
- `conflicts`, `groups`, `provides`, `replaces`, `options`, `backup` — written as given (`options` controls makepkg build options such as `'!lto'` or `'!debug'`).
- `checkdepends` — dependencies for `check()`, written as given.
- `install_vars` — extra `NAME=value` arguments for `make install`. `NAME` is an identifier; `value` is letters, digits, and `._/+-`. See [package()](#package).
- `build_vars` — extra `NAME=value` arguments for the `make` call in a Make project's `build()`, for a Makefile that bakes `PREFIX` or a feature switch into its binaries at compile time (for example `build_vars: [PREFIX=/usr, WITH_X=1]` writes `make PREFIX=/usr WITH_X=1`). Each entry follows the `install_vars` rules, and `DESTDIR` is refused; an entry that breaks them stops generation with a message naming it, and no `PKGBUILD.0` is left. The key changes nothing when the Makefile's default goal builds nothing (see [package()](#package)) or the build system is not Make. A variable that also changes what `make install` installs belongs in `install_vars` too: the sandboxed install scan and `package()` read only that list.
- `cmake_args` — extra `-D<NAME>[:<TYPE>]=<VALUE>` arguments for CMake configure (`cmake -B build -S .`). Each token must match `^-D[A-Za-z0-9_]+(:[A-Z]+)?=[A-Za-z0-9_./+=,-]*$` and is single-quoted on the configure line; any other token is rejected with a config error naming the token. The generated configure line also passes `-DCMAKE_BUILD_TYPE=None` and `-DCMAKE_INSTALL_PREFIX=/usr` (Arch's CMake package guidelines) unless `cmake_args` sets that variable itself.
- `meson_args` — extra arguments for `meson setup` in a Meson project's `build()`, for feature options and built-in settings such as `-Dtests=false`, `-Ddocs=disabled`, `--buildtype=plain` or `--wrap-mode=nodownload`. Each token must match `^-D[A-Za-z0-9_.:-]+=[A-Za-z0-9_./+=,:-]*$` or `^--[a-z][a-z0-9-]*=[A-Za-z0-9_./+,:-]+$` and is single-quoted after `build` on the setup line (`meson_args: [-Dtests=false, --buildtype=plain]` writes `meson setup --prefix=/usr build '-Dtests=false' '--buildtype=plain'`); any other token stops generation with a config error naming it, and no `PKGBUILD.0` is left. The default `--prefix=/usr` is dropped only when a token starts with `--prefix=`. Without the key the setup line is `meson setup --prefix=/usr build`; the key changes nothing for other build systems.
- `keep` — exact repo-relative file paths or directory prefixes ending in `/` that the release tarball ships although it leaves them out by default. The tarball holds every tracked file (dotfiles, documentation, version files, binaries and directories such as `build/` included) except `aur/`, `exclude` paths, and files whose name marks a key, a certificate, a signature or credentials: `.env` and `.env.*` in any directory (not `.env.example`, `.env.sample` or `.env.template`), `secrets.*` in the root (not Go, Rust, C or C++ sources), and `*.key`, `*.pem`, `*.crt`, `*.csr`, `*.pfx`, `*.p12`, `*.jks`, `*.keystore`, `*.asc`, `*.gpg`, `*.age`, `*.enc`, `*.dec`, `*.token`, `*.secret`, `*.password`, `*.passwd` and `*.credentials`, `.netrc`, `.pypirc`, `.git-credentials`, `.htpasswd`, `.pgpass`, `.docker/config.json`, `.dockercfg`, `.envrc`, `.my.cnf`, `.mylogin.cnf`, `.vault-token`, `.s3cfg`, `.boto`, `id_rsa`, `id_dsa`, `id_ecdsa` and `id_ed25519`, and everything in `.ssh/`, `.gnupg/`, `.aws/` and `.kube/`, anywhere. A backup copy of such a file (`~`, `.bak`, `.orig`, `.swp`, `.swo`) counts too. `local` and `aur` name each such tracked file once on stderr when they leave it out; with `keep: [tests/certs/, server.key]` they ship `server.key` and everything below `tests/certs/`, and an `exclude` entry leaves the file out without the message. Entries containing `..`, a leading `/`, or glob characters (`*`, `?`, `[`, `]`) are config errors. Installation still follows the copy rules or build system. Detection of `arch`, `makedepends` and script dependencies looks at fewer files than the tarball holds: it passes over dot-paths, `build/`, `dist/`, `out/`, `target/`, `node_modules/`, `coverage/`, version files, and document, archive, image and compiled file types, unless `keep` lists them. When the project already has a `.gitattributes` file (and the run is not a dry run), AURGen writes its `/<path> export-ignore` lines for excluded tracked files (paths containing whitespace, quotes, or backslashes are C-quoted) and `/<path> -export-ignore` (or `/<dir>/** -export-ignore`) overrides for `package.keep` entries inside a single managed block between `# BEGIN aurgen export-ignore` and `# END aurgen export-ignore`, replacing that block on every non-dry `local`, `aur` or `git` run, also when `PKGBUILD.0` is current or hand-written without a stamp, and rewriting the file only when the block changes; edits inside the block do not last, so change `keep` or `exclude` instead. Lines outside the block are never touched once a block exists; only the run that creates the block drops outside lines, and only those that equal a new block line.
- `exclude` — exact repo-relative file paths or directory prefixes ending in `/` to leave out of the release tarball and of dependency detection; they get `export-ignore` lines in the `.gitattributes` block (for example `exclude: [examples/, tests/fixtures/, bench/]`). Entries containing `..`, a leading `/`, or glob characters (`*`, `?`, `[`, `]`) are config errors. Evaluated after `keep`, so an exact `keep` entry still wins; root-level license files remain included.
- `post_package` — shell lines appended at the end of `package()`.
- `prepare` — shell lines for a `prepare()` written before `build()`. It enters the source tree the same way `build()` does, then runs the lines (for example `patch -Np1 -i ../fix.patch`). Without the key no `prepare()` is written. `aurgen config import` reads a hand-written `prepare()` into this key so that every line runs where makepkg ran it: the `cd` into the source root is dropped (also a first `cd` written as the relative `cd "$pkgname-$pkgver"`), and one deeper or plain relative `cd` after it is kept. A command before that `cd` stops the import, because the generated `prepare()` enters the tree first. A second directory change, any other `cd`, or a heredoc also stops the import.
- `local_sources` — file names in `aur/` (patches, systemd drop-ins, helper files) that `source=` lists after the upstream source, single-quoted, for example `local_sources: [fix.patch]` together with `prepare: ['patch -Np1 -i "$srcdir/fix.patch"']`. makepkg puts these files in `$srcdir`, beside the source root the configured lines run in, so write `"$srcdir/<file>"`: a bare `<file>` is not found. Each name follows the `aur_integration.extra_files` rule (a plain file name matching `[A-Za-z0-9][A-Za-z0-9._+-]*`, not `PKGBUILD`); a bad name is a config error and a repeated name is listed once. Each file must resolve to a regular file inside the project, or generation stops with a message naming it and no `PKGBUILD.0` is left. `b2sums=` gets one entry per file: `local` and `aur` with a `release` or `archive` source hash it with `updpkgsums` beside the other sources, while `git` and a `signed-tag` source hash it with `b2sum` from `aur/` and keep `SKIP` for the VCS source, so nothing is cloned. Under `--dry-run` every entry is `SKIP`, and the files are copied beside the dry-run PKGBUILD in `aur/dry-run/` (`aurgen clean` removes those copies, never the files in `aur/`). `aur-deploy`, `--verify-build`, `aur-status` and `doctor` treat each name like an `aur_integration.extra_files` entry, so it is committed to the AUR clone without listing it twice (see [AUR-INTEGRATION.md](AUR-INTEGRATION.md#extra-files)). Without the key `source=` and `b2sums=` are generated as before. A hand-written template gets the same array: a run that leaves out one of its own entries prints a warning naming it, so list its files here.
- `build` — shell lines that replace the generated `build()` body, for a build that is not one of the detected shapes (a Makefile in a subdirectory, an Autotools build with extra `./configure` options or out of tree, a build script, extra flags on a detected system). `build()` still enters the source tree first, then runs the lines as written; a line's indentation after the one space that follows `-` is kept, so nested blocks stay readable. Without the key `build()` is generated as before. `prepare()`, `check()`, `package()`, `makedepends` and `arch` are still generated from the detected build system, so the lines must leave behind what `package()` installs from: `build/` for CMake (`cmake --install build`) and Meson (`meson install -C build`), `dist/*.whl` for a PEP 517 project, and a binary named `${pkgname%-git}` in the source root for Go. `build_vars`, `cmake_args` and `meson_args` have no effect when `build` is set. A Cargo project refuses the key: generation stops with a message naming `package.build` and no `PKGBUILD.0` is left, because the generated `package()` reads the binary path only the generated `build()` records. For an undetected build system the key replaces the placeholder `build()`; `package()` keeps its placeholder install steps, so set `post_package` too ([why](#undetected-build-system)). The same holds for an Autotools project, where the key replaces all [generated Autotools steps](#package). `aurgen config import` does not read a hand-written `build()` into this key; it still refuses a `build()` that differs from the generated one.

Any other `package:` key stops loading. The error names the key, file, line, and accepted keys.

`post_package`, `prepare` and `build` lines and a custom `check` command are written into the PKGBUILD as shell code, and makepkg runs them. Put only commands you would put in a hand-written PKGBUILD.

### Example

```yaml
package:
  name: linux-mytool
  install: mytool.install
  check: true
  source: release
  arch: [any]
  depends:
    - systemd>=249
  optdepends:
    - "libnotify: desktop notifications"
  makedepends: []
  conflicts: [mytool]
  groups: []
  provides: []
  replaces: []
  options: []
  backup:
    - etc/mytool/mytool.conf
  install_vars:
    - UNITDIR=/usr/lib/systemd/system
  build_vars: [PREFIX=/usr]
  keep: [VERSION, share/help/]
  exclude: [examples/, tests/fixtures/]
  description: "what the package does"
  url: https://example.org/mytool
  epoch: 1
  license: [GPL-3.0-or-later]
  post_package: []
  prepare: []
  build: []
  local_sources: []
```

### Install messages

Without an existing `package.install` file, AURGen writes `aur/<pkgname>.install`, next to `PKGBUILD.0` and regenerated with it, when the install scan detects units or `install_messages` is present. The same sandboxed `make install` scan used for dependencies supplies the unit list; it is not run twice. Only direct children of `usr/lib/systemd/system/` and `usr/lib/systemd/user/` count. Timers are preferred; services are used when no timer is shipped. If the install scan is unavailable or fails, configure messages explicitly.

```yaml
package:
  install_messages:
    post_install:
      - 'Preview cleanup first: mytool --dry-run'
      - 'sudo systemctl enable --now mytool.timer'
    post_upgrade:
      - 'Review the updated configuration before the next run.'
    pre_remove:
      - 'sudo systemctl disable --now mytool.timer'
```

Configured lines are printed verbatim and replace the automatic text for that hook. Without configured lines, `post_install` prints `==> <pkgname>: nothing was enabled.` and one `enable --now` hint per detected timer (or service), and `pre_remove` prints `==> <pkgname>: disable the units you enabled before removing:` followed by matching `disable --now` hints. System units use `sudo systemctl`; user units use `systemctl --user`. `post_upgrade` is emitted only when configured.

Lines are literal text, printed through quoted here-documents: `$HOME`, backticks, and `$(...)` are never expanded or executed. Quoted items preserve leading/trailing spaces and empty lines. The generated scriptlet never enables, starts, stops, or reloads units itself. An explicit existing `package.install` file remains unchanged and takes precedence over generated messages.

### pkgname

`package.name` is `pkgname` when it is set. Otherwise `pkgname` is the repository name folded to lowercase.

### arch

`package.arch` is written as given when the list is non-empty. Otherwise the field is `arch=('any')`, or `arch=('x86_64' 'aarch64')` when the project compiles. A project compiles when the detected build system is CMake, Rust, Go, Meson, Autotools, or a compiled PEP 517 backend (`maturin`, `scikit-build-core`, `meson-python`), or when a tracked source file ends in `.c`, `.C`, `.cc`, `.cpp`, `.cxx`, `.c++`, `.rs`, `.go`, or `.vala`. Sources below a test, example, sample, demo, `contrib/` or documentation directory do not count, and a Makefile alone does not count as compiled. Set `package.arch` when the package does compile such a source.

### depends

Runtime `depends` come from the files the package ships:

1. When Make is the selected build system, the Makefile has an `install:` target and `bwrap` is available, the generator runs `make install DESTDIR=… PREFIX=/usr` plus `install_vars` inside a bubblewrap sandbox and scans the installed files.
2. Otherwise it scans the copy-rule source directories. If the selected Make install rule could not run in the sandbox, detection also scans the tracked files described in step 3. For a project its build system installs, it also scans each default directory (`bin`, `lib`, `etc`, `share`, `include`, `local`, `var`, `opt`; only `bin` and `lib` for a Node project that declares commands) that no active section names, with or without a configuration file, although nothing is copied from them. For a Python project it also scans every other tracked `*.py` file outside `tests/`, `test/`, `doc/`, and `docs/`.
3. Otherwise it scans tracked files, skipping `tests/`, `test/`, `doc/`, and `docs/`.

From those files it records the shebang interpreter, mapped shell commands, and `python-<module>` only when that name is in the mapping table. For PEP 517/621 `pyproject.toml` projects (defining `[build-system]` or `[project]`), `python` and mapped `python-<name>` entries from `[project]` `dependencies` are also added. When Node (`package.json`) is the active build system (see [Build System Integration](AUR.md#build-system-integration) for the order), `nodejs` is also added. A project that compiles (its `arch` is not `any`) also gets `glibc`, and `libstdc++`, `libgcc` or `glib2` when it has C++, Rust or Vala sources. Only a build shows which other libraries its programs link: when `namcap` calls a package "detected and not included", add it to `depends`. A shell script is read the way the shell reads it: a command in `$(...)` or backticks counts, also inside double quotes and in the text of an unquoted here-document. Quoted text, other here-document text, `case` patterns (`gcc|sudo)`), array elements and the operands of `[[ ]]` are data. Text after an unconditional `exit` or `exec` at the top level of the script does not count. A command that runs only where the script has found it (`command -v`, `type`, `hash` or `which`) is not a dependency, unless the script stops because the tool is missing. README detection feeds `makedepends` (not runtime `depends`) and, for package-manager commands, reads `pacman -S` names only: a token that starts with `-` is a flag and is ignored, and apt, yum, and brew names are not Arch packages. Configured `depends` are listed first. A detected package is dropped when its base name matches a configured entry. The base name is the text before `>=`, `<=`, `=`, `>`, or `<`, so `systemd>=249` replaces a detected `systemd`. An entry of the form `!name` drops `name` from the detected runtime `depends` without being written to `depends` itself; an unmatched `!name` is harmless.

### check

`check: false` omits `check()`. Any other non-empty value other than `true` is written as the check command. `true` and an empty `check` follow the build system, and `check()` is omitted when that system has no test command:

- Make: `make check` when the Makefile has a `check:` target (the GNU Coding Standards self-test target, which Arch packages run in `check()`). Make is not executed to discover the target. `test` is not a standard target, so a `test:` target alone gives no `check()`.
- CMake: `ctest --test-dir build`
- Rust: `cargo test --release` (or `cargo test --release --locked` when `Cargo.lock` is tracked by Git, committed or staged)
- Go: `go test ./...`
- Meson: `meson test -C build`
- Autotools: `make check`. It is left out only when a hand-written `Makefile.in` (no `Makefile.am` beside it) has no `check:` target.

`check()` runs on every install through makepkg, yay, and paru. The command it runs must pass from an unpacked source tree without git, network, root, the user's home, or installed system state. yay and paru build inside a git clone of the AUR repository, so a test that asks git about the work tree sees the AUR clone, not the project. When the project's self-test suite needs any of that (lint, drift checks, slow or host-dependent tests), give the package a separate hermetic target and name it explicitly, for example `check: make check-package`.

For `make` calls it recognizes in `check()`, `aurgen aur` refuses a target missing from the Makefile that the release ships, and `aurgen doctor` reports the same case as a failure. If the archive tag's tree is unavailable locally, `aurgen aur` warns that it cannot verify the targets. The refusal runs on a dry run and on a real run, before any tarball or upload. A `make` line that changes directory with `-C` or `--directory`, or that runs after a `cd` in `check()`, is checked against the Makefile in that directory at the release tag: `make -C tests check-package` is refused when `tests/` has no Makefile or its Makefile does not define `check-package`. These cases warn instead of refusing: a directory without a tracked Makefile when that directory or the repository root tracks a file the build can generate one from (`Makefile.am`, `Makefile.in`, `configure`, `configure.ac`, `configure.in`, `CMakeLists.txt` or `*.pro`), a Makefile with an `include` line (the included file may define the target), a Makefile that can generate dynamic targets, a pattern or suffix rule that may build the target, a target or directory written with a variable or substitution, a directory that cannot be resolved at the release tag, and a `make` line that supplies makefiles or rules on the command line with `-f`, `--file`, `--makefile`, `-E` or `--eval`.

### package

After the first Git commit, only tracked license files count. `package()` installs one root-level license file as `usr/share/licenses/$pkgname/LICENSE`, chosen from `LICENSE`, `LICENSE.txt`, `LICENSE.md`, `LICENCE`, `COPYING`, and `COPYING.md` in that order. The first file whose license text is recognized is installed, the same file the SPDX license id comes from, so a short `LICENSE` that only points to a GPL `COPYING` installs `COPYING`. When no file is recognized, the first existing one is installed. When none of those names exists, `package()` installs every tracked root-level `LICENSE-*`, `COPYING-*`, or `LICENCE-*` file under its own name in `usr/share/licenses/$pkgname/`, so a dual-licensed project with `LICENSE-MIT` and `LICENSE-APACHE` ships both without `post_package` lines.

When the build system is Make and the Makefile has an `install:` target, copy rules are skipped. The function runs `make install DESTDIR="$pkgdir" PREFIX=/usr` with each `install_vars` entry appended. When the Makefile assigns the lowercase GNU variable `prefix` a value of its own (`prefix ?= /usr/local`), the line also passes `prefix=/usr`. Without that target, copy rules are the install step and `make` is not run. `build()` runs `make`, with each `build_vars` entry appended, only when the Makefile's default goal is something other than empty, `install`, `uninstall`, `test`, `check`, `clean`, `help`, or `lint`.

The build system is Autotools when Git tracks `configure.ac` or `configure.in` and none of the other build files is present. A tracked `Makefile` still selects Make; an untracked one that a local `./configure` left beside `configure.ac` does not. `build()` runs `autoreconf -fi` (only when no `configure` script is tracked), `./configure --prefix=/usr` and `make`. `package()` skips the copy rules and runs `make DESTDIR="$pkgdir" install` with each `install_vars` entry appended.

Setting `package.build` or `package.post_package` on an Autotools project replaces all of these steps, `make check` included, and generation prints a warning. The project is then handled like one with an [undetected build system](#undetected-build-system): the copy rules the configuration lists run (the generated file has them commented out), `post_package` is the install step, and `check()` is written only for an explicit `check` command. Set both keys, for example for an out-of-tree build:

```yaml
package:
  build:
    - mkdir -p build && cd build
    - ../configure --prefix=/usr
    - make
  post_package:
    - make -C build DESTDIR="$pkgdir" install
```

For the same reason `aurgen config import` refuses an Autotools recipe whose `package()` runs other lines after `make install`.

A Node `build()` runs `npm ci` when `package-lock.json` or `npm-shrinkwrap.json` is tracked by Git, committed or staged (else `npm install`) and then `npm run build --if-present`. A `build` script that fails stops the function. A package with no `build` script does not. `package()` first deletes the `.gitignore` files of the source, because `npm pack` leaves out what they list, the build output included. A Rust `build()` runs `cargo build --release --locked` when `Cargo.lock` is tracked by Git, committed or staged (else `cargo build --release`).

Every other build system runs the active copy rules and then adds its own install command (CMake `--install`, Python PEP 517 `python -m installer --destdir="$pkgdir" dist/*.whl` or legacy `setup.py install`, npm, the Rust or Go binary, or Meson `install`). For CMake, Meson and Python no copy rule is active until the configuration lists one, and for a Node project that declares commands no `bin` or `lib` rule is (see [Default Configuration](#default-configuration)). `post_package` lines are appended after that command.

A copy rule installs every file below its `source` directory, with two exceptions that hold for every source mode. A `.gitkeep` or `.keep` placeholder only creates its directory. A rule with an executable mode (`executable`, `0750`) leaves out what lies directly below its source and is no program: names that start with a dot, `README` files, `*.md` pages and editor leftovers (`*~`, `*.bak`, `*.orig`, `*.swp`, `*.swo`), so `bin/README.md` does not end up in `/usr/bin`. Install such a file with a `post_package` line.

#### Undetected build system

A project with C, C++, Rust, Go or Vala sources but none of the detected build files (a project built only by its own `build.sh`, for example) gets placeholder `build()` and `package()` steps and a warning. Helper scripts beside the sources, such as `autogen.sh`, do not change the verdict. A script, config or data project stays a no-build project when all its compiled sources lie below a test, example, sample, demo, `contrib/` or documentation directory (`tests/fixtures/sample.c`, for example). [`arch`](#arch) follows the same rule, so such a project gets `arch=('any')`. A placeholder template is not publishable as it is:

- A real `aur` or `git` run stops before any tarball, signature or upload while `post_package` is empty, also when `build` or a copy rule is set. Set `build` (how to compile) and `post_package` (how to install) in the `package:` section, or write `PKGBUILD.0` by hand and delete `aur/.PKGBUILD.0.stamp` (then update `pkgver=` by hand before each `aurgen aur`). When the copy rules already install everything `build` produces, a `post_package` with the single line `":"` confirms that.
- `package()` fails when it installed nothing outside `usr/share/licenses/$pkgname/`, so `local`, `--build-only` and `--verify-build` never produce a license-only package.

`aurgen doctor` reports the refused case as a `[FAIL] Build system` check. With `post_package` set, or with a valid hand-written `PKGBUILD.0` (no stamp), the check is a warning, since `aur` and `git` accept both.

`--dry-run` and `aurgen test` only print the warning. Projects without compiled sources, such as a dependency-only metapackage, are not refused.

### aur/.gitignore

On startup, when `aur/.gitignore` does not exist, AURGen creates it. Everything in `aur/` is generated except the package config, so the file ignores everything and re-includes only that config:

```
*
!.gitignore
!aurgen.install.yaml
# BEGIN aurgen package.install
# END aurgen package.install
```

When `package.install` names a scriptlet, AURGen writes a `!/<file>` line for it between the `# BEGIN aurgen package.install` and `# END aurgen package.install` lines and rewrites that block when the setting changes, so the configured scriptlet can be committed. `PKGBUILD` and `.SRCINFO` are regenerated on every run and are not committed; a generated install scriptlet is rewritten whenever `PKGBUILD.0` is generated and is not committed either, unless you take over the template (see below). The same template without that block gains it on the next run. Any other existing `aur/.gitignore`, including this template with project rules added, is a custom file: AURGen leaves it unchanged and adds no line for `package.install`.

`PKGBUILD.HEADER` and `PKGBUILD.0` are ignored too. A missing one is recreated: the header from the local git identity and the detected license, the template from the project. A fresh clone, a second machine or `git clean -fdx` therefore loses a customized header or a hand-written template, and `aurgen aur` then publishes different maintainer and copyright lines or a different recipe (and bumps `pkgrel` for the changed text). To keep either file, commit it with `git add -f aur/PKGBUILD.HEADER` or `git add -f aur/PKGBUILD.0`. Git tracks a force-added file from then on despite the ignore rule, so later edits show in `git status`, and AURGen leaves the managed `aur/.gitignore` unchanged. Delete `aur/.PKGBUILD.0.stamp` before committing a template (see [PKGBUILD.0 Template](#pkgbuild0-template)): the stamp stays ignored, so a committed `PKGBUILD.0` is hand-written in every fresh clone, while a stamped local copy is still regenerated. A stamp-less template is used as written: no part of it, `pkgver=` included, is refreshed from tags, `VERSION` or the configuration any more, so update `pkgver=` by hand before each `aurgen aur`; an `aur-status` line `Release: <version> is not packaged yet` that running `aurgen aur` does not clear means it was missed. The `.gitattributes` export-ignore block is still maintained: every non-dry `local`, `aur` or `git` run rewrites it (see [AUR.md](AUR.md#tarball-creation)).

A template generated from [`install_messages`](#install-messages) or detected systemd units names its scriptlet, for example `install='demo.install'`, and that file stays ignored. Commit it together with the template: a stamp-less template is not regenerated, so AURGen no longer writes the scriptlet, and a fresh clone without it fails `aur-deploy` (and `aur --deploy`) with `install file not found`. Keep the hook in one of two ways:

- Track it as is: `git add -f aur/PKGBUILD.0 aur/demo.install`. Both files are now yours: update `pkgver=` by hand before each `aurgen aur`, as for any committed template, and AURGen only rewrites the scriptlet if it has to regenerate the template (for example because the committed one turned invalid).
- Configure it as the maintained scriptlet: set `install: demo.install` in the `package:` section of `aurgen.install.yaml`. AURGen never regenerates a configured scriptlet that exists. In a managed `aur/.gitignore`, the next run (or `aurgen config edit`) adds `!/demo.install`, so `git add aur` stages the scriptlet. A custom `aur/.gitignore` is not edited and can keep ignoring it: run `git add -f aur/demo.install`, or maintain your own `!/demo.install` line below the `*` rule.

Either way the template itself stays ignored: add it with `git add -f aur/PKGBUILD.0`, and update `pkgver=` by hand before each `aurgen aur`, since a stamp-less template is not refreshed. Before committing, run `git ls-files --error-unmatch aur/PKGBUILD.0 aur/demo.install`: it fails when either file is not tracked.

Edit messages in the committed scriptlet from then on; `install_messages` changes no longer reach it. A template with no `install=` line needs neither step, and a stamped template keeps regenerating its scriptlet as before.

## PKGBUILD.0 Template

- `PKGBUILD.0` is the canonical template for your package's build instructions
- All automated PKGBUILD generation and updates are based on this file
- Put build customizations into the [`package:` section](#package-section) of `aurgen.install.yaml` (`prepare`, `build`, `post_package`, `check`, `install_vars`, `cmake_args`, `meson_args`, and the dependency lists), which every regeneration reads
- For stamps that predate the tool mapping checksum, AURGen treats a newer `PKGBUILD.0` as hand-edited and leaves it in place. If that template fails validation, generation stops.
- An edit to a generated `PKGBUILD.0` (one with `aur/.PKGBUILD.0.stamp`) lasts only until the next regeneration: the stamp does not cover the template's own content, and every new version tag regenerates it. `PKGBUILD.0.bak` holds the previous generation. AURGen also saves a locally edited template as `PKGBUILD.0.saved`, adding a number if needed. To own the template, delete `aur/.PKGBUILD.0.stamp`; AURGen then keeps a valid `PKGBUILD.0` as hand-written. A stamp-less template is used as written: no part of it, `pkgver=` included, is refreshed from tags, `VERSION` or the configuration any more, so update `pkgver=` by hand before each `aurgen aur`; an `aur-status` line `Release: <version> is not packaged yet` that running `aurgen aur` does not clear means it was missed. The `.gitattributes` export-ignore block is still maintained: every non-dry `local`, `aur` or `git` run rewrites it (see [AUR.md](AUR.md#tarball-creation))
- A stamp-less template may name its source directory without a `cd`, as the Arch CMake and Meson guidelines do: `cmake -B build -S "$pkgname-$pkgver"`, `arch-meson "$pkgname-$pkgver" build` or `install -Dm644 "$pkgname-$pkgver/LICENSE" ...`. The `-git` recipe finds the clone there; see [source paths in `git` mode](AUR.md#pkgbuild-generation)
- If the file is missing or invalid, AURGen will regenerate it. An invalid generated (stamped) template is backed up as `PKGBUILD.0.bak`; an invalid hand-written one (no `.PKGBUILD.0.stamp`) is kept as `PKGBUILD.0.handwritten` (or `PKGBUILD.0.handwritten.1`, `.2`, ... when that name is taken), which AURGen never overwrites. See [AUR.md](AUR.md) for details
- A generated (stamped) `PKGBUILD.0` is also backed up and regenerated when one of its stamp inputs changes: `aurgen.install.yaml`, `PKGBUILD.HEADER`, `VERSION`, the `Makefile`, `README.md`, the presence of the configured `package.install` file, scanned source files, `tool-mapping.sh`, the latest tag, the `origin` remote URL, or the aurgen version. A hand-written `PKGBUILD.0` with no `.PKGBUILD.0.stamp` is kept
- `aur/.gitignore` ignores `PKGBUILD.0`, so a hand-written template is not committed by `git add aur`: a fresh clone, another machine or `git clean -fdx` has no `PKGBUILD.0` and gets a generated one. Commit it with `git add -f aur/PKGBUILD.0` to keep it (see [aur/.gitignore](#aurgitignore)); a committed template has no stamp, so update `pkgver=` by hand before each `aurgen aur`. When it has an `install=` line, commit that scriptlet too ([how](#aurgitignore)), or a fresh clone fails `aur-deploy` with `install file not found`

### Hand-file equivalence

Identity, dependencies, source shape, and the `build`, `check`, and `package` bodies on `PKGBUILD.0` are the semantic layer `tests/test-parity.sh` already checks. That test sources `aur/PKGBUILD.0` and does not open `hand/PKGBUILD`. Matching a hand file byte for byte is the wrong check. A hand file pins `sha256sums` and says to run `updpkgsums`; those pins are separate from the generator contract.

Source shape for `release`, `archive`, and `signed-tag` stays in the [`package.source`](#package-section) bullets above.

`gen_pkgbuild0` writes `b2sums=('SKIP')` on the template. A non-VCS pinned checksum is the later `updpkgsums` result that `update_checksums` writes on the mode-output `PKGBUILD`. Dry-run and VCS-only sources keep `SKIP`.

Only `release` sources select a signing key and emit it as `validpgpkeys` in `PKGBUILD.0`. Signed-tag aur mode keeps `b2sums=('SKIP')` on the mode-output `PKGBUILD` and inserts `validpgpkeys` as the verified signer of the selected version tag, through `write_validpgpkeys`, even though the template has no key line. Local mode and `archive` aur mode copy the template, strip any `validpgpkeys` line (their tarballs are unsigned), and then update checksums (`lib/modes/local.sh`, `lib/modes/aur.sh`).

Git mode drops `validpgpkeys` and `sha256sums`, writes `b2sums=("SKIP")` beside the git source, and ensures `makedepends` contains a `git` entry unless `depends` already lists `git`. A name that only contains those letters, such as `libgit2` or `git-lfs`, does not count. Configured `provides` and `conflicts` are kept, and the short package name is appended when it is missing. `build()`, `check()`, and `package()` stay, including when `source=` is a single line. The branch is `package.git_branch` when set, else the `origin/HEAD` branch, else the checked-out branch (none on a detached checkout). A branch, owner, or repository name that cannot be written safely into that URL stops git mode. Signed-tag `git` in `makedepends` comes from `gen_pkgbuild0` when `source_kind` is `signed-tag`. That is why `tests/fixtures/ramcleaner/aur/aurgen.install.yaml` omits `makedepends`, and why `lib/config-import.sh` strips `git` on signed-tag import.

A later `makepkg --printsrcinfo` check uses the command and the `aur/` working directory in `generate_srcinfo`. The parsed file is the mode-output `PKGBUILD` in `aur/` after the copy in local mode or aur mode. `PKGBUILD.0` stays the template.

## Automatic Generation

If `PKGBUILD.0` doesn't exist, AURGen can automatically generate a basic template with:
- **Metadata Extraction**: Automatically extracts package name, version, description, and license from the project
- **Build System Detection**: Detects CMake, Make, Python setuptools, npm, Rust, Go, Meson, or Autotools
- **Dependency Detection**: Automatically populates `makedepends` based on detected build systems and project files
- **Install Function Generation**: Creates basic install commands for common project layouts
- **GitHub Integration**: Sets up proper source URLs and GPG key validation

## PKGBUILD.HEADER

AURGen generates a `PKGBUILD.HEADER` file containing metadata and legal information that is prepended to every generated `PKGBUILD` file. This ensures consistent copyright, maintainer, and license information across all packages.

**Contents:**
- A copyright line with the current year and the maintainer's name and email
- An `SPDX-License-Identifier` line and a license sentence for the detected license
- A `This file is part of <project>` line
- A `# Maintainer:` line from your git name and email
- It is created only when missing; an existing `PKGBUILD.HEADER` is never overwritten

**Workflow:**
- Created automatically during PKGBUILD.0 generation
- Combined with `PKGBUILD.0` to produce the final `PKGBUILD`
- An existing `PKGBUILD.HEADER` is never changed, so customizations are kept in this working tree
- Delete the file to force regeneration based on current project metadata
- `aur/.gitignore` ignores `PKGBUILD.HEADER`, so `git add aur` does not commit it. A fresh clone, another machine or `git clean -fdx` has no header, and the next run writes a new one from that machine's git identity: the published `PKGBUILD` gets different maintainer and copyright lines, and the changed text bumps `pkgrel`. Commit a customized header with `git add -f aur/PKGBUILD.HEADER`; AURGen reads the tracked file and leaves the managed `aur/.gitignore` unchanged (see [aur/.gitignore](#aurgitignore))

**Usage:**
- Set build logic in the `package:` section of `aurgen.install.yaml`; edit `PKGBUILD.0` itself only after deleting `aur/.PKGBUILD.0.stamp`, since a stamped template is regenerated; the stamp-less template then keeps its own `pkgver=`, so update `pkgver=` by hand before each `aurgen aur`
- Edit `PKGBUILD.HEADER` for legal/metadata changes, then commit it with `git add -f aur/PKGBUILD.HEADER`

This separation keeps PKGBUILD files organized and AUR-compliant.

## PKGBUILD Generation

AURGen automatically generates and manages PKGBUILD files through a template-based system with flexible configuration options. This includes:

- **Template-based Generation**: Uses `PKGBUILD.0` as the canonical template for build instructions
- **Configuration System**: Customizable directory copying with exclusion support via `aurgen.install.yaml`
- **Automatic Detection**: Build system detection, dependency analysis, and metadata extraction
- **Header Management**: Separate `PKGBUILD.HEADER` for consistent legal and maintainer information

### Configuration File System

AURGen uses a YAML-based configuration system to control package installation behavior. Configuration files are automatically generated when you first run `aurgen aur` or `aurgen config generate`. Each project gets its own `aur/aurgen.install.yaml` file that allows you to customize which directories are copied during package installation, where they're placed in the final package, and what files are excluded. The system supports `executable` (755), `read-only` (644), and three- or four-digit octal permissions, making it easy to create properly structured packages for different types of software.

**Configuration File Usage:**
- **Auto-Generated**: Configuration files are created automatically when you first run `aurgen aur` or `aurgen config generate`
- **Project-Specific**: Each project gets its own `aur/aurgen.install.yaml` file for customizing installation behavior
- **Directory Control**: Configure which project directories are copied during package installation and where they're placed
- **Exclusion Support**: Exclude development files, documentation, or temporary files from the final package
- **Permission Management**: Set `executable`, `read-only`, or three- or four-digit octal permissions for different file types

For detailed documentation on PKGBUILD generation, configuration management, and advanced features, see [doc/PKGBUILD-GENERATION.md](PKGBUILD-GENERATION.md).

## Dependency Detection System

AURGen automatically detects build dependencies through multiple methods:

### README Analysis
Scans README files for `pacman -S` commands and dependency sections.

### Project File Analysis
Analyzes git-tracked project files to detect:
- **Build Systems**: CMake, Make, Python setuptools, npm, Rust, Go, Java, Meson, Autotools
- **Programming Languages**: C/C++, TypeScript, Vala, SCSS/SASS
- **Frameworks**: Qt (`*.pro`, or CMake with Qt → `qt6-base`)
