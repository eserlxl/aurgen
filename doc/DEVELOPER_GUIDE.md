# AURGen Developer Guide

This guide is intended for developers contributing to AURGen or using it for advanced development workflows.

## Table of Contents

- [Versioning](#versioning)
  - [Version Bumping](#version-bumping)
- [Tool Mapping System](#tool-mapping-system)
- [Development Workflow](#development-workflow)
  - [Local Development](#local-development)
  - [Testing](#testing)
  - [Code Quality](#code-quality)
- [Contributing](#contributing)
- [Security](#security)
- [Automation & CI/CD](#automation--cicd)
- [GitHub CLI Integration](#github-cli-integration)
- [Environment Variables for Automation/CI](#environment-variables-for-automationci)

## Versioning

AURGen follows [Semantic Versioning (SemVer)](https://semver.org/) principles. The current version is stored in the `VERSION` file and can be displayed using:

```bash
aurgen --version
# Output: aurgen version 1.0.0
```

### Version Bumping

The maintainer chooses `major`, `minor`, or `patch`. SemVer rules are in [doc/VERSIONING.md](VERSIONING.md). The release steps are in [doc/RELEASE_WORKFLOW.md](RELEASE_WORKFLOW.md).

## Tool Mapping System

AURGen uses a comprehensive mapping system that converts common tool names to their containing packages. [MAPPING-SYSTEM.md](MAPPING-SYSTEM.md) gives the current count and the command that reproduces it.

For detailed documentation on the tool mapping system, see [doc/MAPPING-SYSTEM.md](MAPPING-SYSTEM.md).

## Development Workflow

### Local Development

1. **Setup**: Ensure you have all development dependencies installed
2. **Testing**: Run comprehensive tests before making changes
3. **Linting**: Use the lint mode to check code quality
4. **Version Management**: Follow [doc/RELEASE_WORKFLOW.md](RELEASE_WORKFLOW.md) for a release

### Testing

AURGen includes a comprehensive testing framework:

```bash
# Dry-run the local, aur and git modes
aurgen test

# Run linting checks
aurgen lint
```

### Code Quality

- **ShellCheck**: All Bash scripts are linted with ShellCheck
- **Bash Syntax**: All scripts are validated with `bash -n`
- **Documentation**: Keep documentation updated with code changes

## Contributing

### Code Style

- Follow existing Bash conventions
- Use consistent indentation (4 spaces)
- Include proper error handling
- Add comments for complex logic

### Pull Request Process

1. Fork the repository
2. Create a feature branch
3. Make your changes
4. Run tests and linting
5. Submit a pull request with clear description

### Development Tools

- **Mapping updates**: `scripts/update-mapping`
- **Tests**: `tests/run.sh` runs `tests/test-*.sh`
- **Releases**: [doc/RELEASE_WORKFLOW.md](RELEASE_WORKFLOW.md)

Bug reports and feature requests go to the GitHub issue tracker. A pull request should include documentation updates when the behavior changes.

[CONTRIBUTING.md](../.github/CONTRIBUTING.md) is the short contributor summary GitHub shows on issues and pull requests: how to report bugs and open pull requests, and the three local gate commands. Community rules are in [CODE_OF_CONDUCT.md](../.github/CODE_OF_CONDUCT.md).

## Security

Report a security vulnerability privately by emailing **lxldev.contact@gmail.com**. Do not open a public issue for a security problem. Security updates are published for the latest stable version.

## Automation & CI/CD

GitHub Actions covers quality checks only. Releases are cut on a local checkout; see [doc/RELEASE_WORKFLOW.md](RELEASE_WORKFLOW.md).

- **Quality checks**: `shellcheck.yml` runs `shellcheck` on tracked shell scripts (`*.sh`, `bin/*`, `scripts/*`), and `test.yml` runs `bash tests/run.sh` in an `archlinux:base-devel` container (which supplies makepkg; the job installs pacman-contrib for updpkgsums) on a GitHub-hosted runner for every push and pull request except a `VERSION`-only change, since the suite reads the whole set of tracked files, so adding, removing or renaming any file can break it (`shellcheck.yml` starts only for `bin/`, `scripts/`, `lib/`, `tests/` or its workflow file; a `VERSION`-only commit starts neither). The PKGBUILD-import and sandboxed `make install` rows need a working unprivileged bubblewrap sandbox, so they skip in a default job container and are covered by the local gate. The workflows do not run `./bin/aurgen lint` or `./bin/aurgen test`, which remain local, and the three local suites (`bash tests/run.sh`, `./bin/aurgen lint`, `./bin/aurgen test`) are the release gate
- **Dependency updates**: Dependabot updates GitHub Actions dependencies (`dependabot.yml`)

## GitHub CLI Integration

AURGen integrates with GitHub CLI (`gh`) to automatically upload release assets:

- **Automatic Asset Upload**: If GitHub CLI is installed, AURGen can automatically upload missing release assets to GitHub releases
- **Smart Asset Management**: When a release asset doesn't exist, AURGen uploads the tarball and signature automatically (no prompt)
- **Overwrite Protection**: If the asset already exists, AURGen asks before uploading again. The default is no. Without a terminal the default is used, so the existing asset stays unless `--overwrite-assets` or `AURGEN_OVERWRITE_ASSETS=1` is set
- **Without GitHub CLI**: An asset already on the release is enough and the run continues. A dry run only warns that the asset is missing. A real run without the asset stops and prints the paths of the archive and signature saved in a separate directory for manual upload

## Environment Variables for Automation/CI

- `NO_COLOR`: Set to any non-empty value to disable colored output on a terminal (alternative to `--no-color`). Piped or redirected output is already plain
- `GPG_KEY_ID`: Set to a 16..40 hex key id or fingerprint suffix (0x allowed) that matches exactly one usable secret key to skip the interactive key selection menu (when unset, the first key is auto-selected after a 10-second timeout on a terminal; without a terminal, several keys stop the run)
- `CI`: Turns color off. It does not change the mode: a source checkout runs in development mode (`RELEASE=0`) unless `RELEASE` is set. Prompts still follow the terminal: without a terminal they take their default
- `NO_WAIT`: Set to `1` to skip the post-upload wait for asset availability (alternative to `--no-wait` flag)
- `DRY_RUN`: Set to `1` to write dry-run artifacts under `aur/dry-run/` without installing, uploading, or pushing (alternative to `--dry-run`)
- `DRY_RUN` and `NO_WAIT` accept only `0` or `1` (empty means `0`); any other value, such as `true`, stops aurgen with an error before a mode runs
- `_AURGEN_OFFLINE_DRY_RUN`: Internal marker. `aurgen test` and `aurgen golden` set it to `1` for their `local`, `aur` and `git` `--dry-run` children, which then make no `gh` or `curl` call: the package description comes from the manifest or README instead of `gh repo view`, the release tag from local git tags only, and the release asset probe is skipped (the `aur` child warns `(dry run, offline) asset probe skipped` and reports release state `none`). Both modes set it, so goldens and `test` agree whatever the network or `gh` login state. A `local`, `aur` or `git` run without `--dry-run` (or `DRY_RUN=1`) exits 1 when it is `1`, and any value other than `0` or `1` stops aurgen before a mode runs. Do not set it yourself. After upgrading to an aurgen with this marker, run `aurgen golden` once: goldens made by an earlier version can hold the GitHub description or a release tag found only on GitHub, and `aurgen test` then reports a mismatch
- `ASCII_ARMOR_DEFAULT`: Set to `1` to sign release tarballs with ASCII-armored `.asc` signatures by default (alternative to `--ascii-armor`)
- `AURGEN_BUMP_PKGREL`: Set to `1` to bump `pkgrel` in `aur` mode even when the generated PKGBUILD matches the one `pkgrel` was read from (the AUR clone's, or the local fallback offline and on dry runs)
- `AURGEN_PUSH_TAG`: Set to `1` to push the selected local version tag to `origin` when `archive` or `signed-tag` `aur` mode finds it missing there
- `AURGEN_PUSH_TAG_CLI`: Internal. `bin/aurgen` sets it from `--push-tag` on every run (an inherited value is reset) and also exports `AURGEN_PUSH_TAG=1` when the flag is given; `lib/modes/aur.sh` reads it to require the local tag and, for `package.source: release`, to push it in `aur_upload_assets` before the release is created
- `AURGEN_DOCTOR_ONLINE`: Set to `1` to have `aurgen doctor` probe GitHub login (`gh auth status --hostname github.com`, when `gh` is installed) and AUR SSH authentication (`aur_probe_ssh`); `--online` does the same. Only `doctor` reads it: unset or `0` keeps it offline, and any other non-empty value makes `doctor` exit 1 unless `--online` is given
- `AURGEN_CONFIG_FILE`: Override the config file path (defaults to `aur/aurgen.install.yaml`; overridden when `-c`/`--config FILE` is passed)
- `AURGEN_CHROOT_DIR`: Path to an existing `makechrootpkg` chroot (`root/` inside it) for clean-chroot builds in `local` mode or `--build-only`. A relative path is resolved from the directory aurgen was started in.
- `AURGEN_RELEASE_NOTES_FILE`: Release notes file `aur` mode passes to `gh release create --notes-file` instead of `--generate-notes` when it creates a release. A relative path is resolved against the start directory; an unreadable path stops `aur` mode before any upload. Without it, the `CHANGELOG.md` section under the first Markdown heading (outside ```` ``` ```` or `~~~` fences) whose first whitespace-separated token is `<version>`, `v<version>`, `[<version>]`, `[v<version>]`, or a `[<version>](...)` / `[v<version>](...)` link becomes the notes; without such a section the notes are generated.
- `AURGEN_NON_INTERACTIVE`: Set to `1` to suppress prompts, fail fast on `select_gpg_key`/`config edit`, and abort if CDN retries exhaust (alternative to `--non-interactive`)
- `AURGEN_OVERWRITE_ASSETS`: Set to `1` (`0` for default; invalid values fail preflight) to overwrite existing GitHub release tarball and signature assets in `aur` mode without prompting (alternative to `--overwrite-assets`)
- `AURGEN_MAKEPKG_FLAGS`: Space-separated extra flag tokens (`^-[A-Za-z0-9-]+$`) passed to `makepkg` or `makechrootpkg` in `local` or `--build-only` runs
- `SOURCE_DATE_EPOCH`: Unix timestamp overriding tarball member modification times for reproducible builds
- `RELEASE`: Override automatic mode detection (1=release mode, 0=development mode)
- `AURGEN_LIB_DIR`: Set custom library directory path
- `AURGEN_LOG`: Set custom log file path (default: `aurgen.log` in a new per-run `run.*` directory under `${XDG_STATE_HOME:-~/.local/state}/aurgen`; when either log uses a default destination, both paths are printed on stderr at startup, and `run.*` directories older than 30 days are removed). Overrides only the output log; AURGen and its children append to it, and a relative path starts in the directory where you invoked AURGen
- `AURGEN_ERROR_LOG`: Set custom error log file path (default: `aurgen-error.log` in the same per-run `run.*` directory). Overrides only the error log; AURGen and its children append to it, and a relative path starts in the directory where you invoked AURGen
- `MAXDEPTH`: Positive integer search depth for lint and clean (default: 5). `0` and any non-integer are refused
- `DEBUG_LEVEL`: Set to `1` or higher to enable debug logging (defaults to `1` in development mode and `0` in release mode)
