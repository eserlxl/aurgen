# AURGen: AUR Packaging Automation Script

`AURGen` is a utility script for automating the creation and maintenance of Arch Linux AUR packaging files for Github projects. It streamlines the process of generating tarballs, updating PKGBUILD and .SRCINFO files, and preparing the package for local testing or AUR submission.

> **Important:** This script is **only for GNU/Linux systems**. It will not work on BSD, macOS, or other non-GNU platforms. It requires GNU getopt (from util-linux) and other GNU-specific tools. Attempting to run it on non-GNU systems will result in a clear error message and immediate exit.

## Overview
- **Purpose:** Automates tarball creation, PKGBUILD and .SRCINFO updates, and AUR packaging tasks for GitHub projects. `origin` must be a GitHub URL (HTTPS or SSH). A different host, or no origin, is refused before `local`, `aur`, and `git` delete generated files. So is a repository that tracks a file name containing a newline (`local`, `aur`, `git`, `golden` and `test` all stop), and a GitHub owner that is not letters, digits and inner hyphens. A repository name may contain dots. A repository whose owner and name are the same is accepted when that owner matches the `PKGBUILD.0` `url`.
- **License:** GPLv3 or later (see LICENSE)
- **Platform:** The script is designed for **GNU/Linux environments only** and does not aim to support macOS, BSD, or any non-GNU system. It requires GNU getopt (util-linux) and will not work with BSD/macOS getopt implementations.
- **Bash Version:** The script requires **Bash version 4.4 or newer**. It will exit with an error if run on an older version.
- **Tool Hints:** If a required tool is missing, the script will print a hint with an installation suggestion (e.g., pacman -S pacman-contrib for updpkgsums).

## Table of Contents

- [Features](#features)
- [Usage](#usage)
  - [Modes](#modes)
  - [Options](#options)
- [Configuration System](#configuration-system)
  - [Configuration Files](#configuration-files)
  - [Configuration Format](#configuration-format)
  - [Configuration Commands](#configuration-commands)
  - [Default Configuration](#default-configuration)
  - [Examples](#examples)
  - [Exclusions](#exclusions)
  - [Important Notes](#important-notes)
- [Log Files and Directory](#log-files-and-directory)
- [Disabling Colored Output](#disabling-colored-output)
- [ASCII-Armored Signatures](#ascii-armored-signatures)
- [GPG Key Automation](#gpg-key-automation)
- [Test Mode](#test-mode)
- [GitHub CLI Integration](#github-cli-integration)
- [CI/Automation Support](#ciautomation-support)
- [Environment Variables](#environment-variables)
- [Variable Naming Conventions](#variable-naming-conventions)
- [How It Works](#how-it-works)
  - [Tarball Creation](#tarball-creation)
  - [PKGBUILD Generation](#pkgbuild-generation)
  - [Package Installation Mechanism](#package-installation-mechanism)
    - [Standard Directory Installation (FHS)](#standard-directory-installation-fhs)
    - [Build System Integration](#build-system-integration)
    - [License File Installation](#license-file-installation)
  - [Makedepends Detection](#makedepends-detection)
    - [README.md Analysis](#1-readmemd-analysis)
    - [Project File Analysis](#2-project-file-analysis)
    - [Tool-to-Package Mapping](#3-tool-to-package-mapping)
  - [Checksums and .SRCINFO](#checksums-and-srcinfo)
  - [GPG Signing (aur mode only)](#gpg-signing-aur-mode-only)
  - [GitHub Asset Upload](#github-asset-upload)
  - [Installation](#installation)
- [Requirements](#requirements)
  - [Required Tools](#required-tools)
  - [Optional Tools](#optional-tools)
  - [Files](#files)
    - [The Role of PKGBUILD.0](#the-role-of-pkgbuild0)
    - [Automatic PKGBUILD.0 Generation](#automatic-pkgbuild0-generation)
    - [Version Detection](#version-detection)
- [Release vs Development Mode](#release-vs-development-mode)
- [Notes for AUR Maintainers](#notes-for-aur-maintainers)
- [Error Handling](#error-handling)
- [Argument Parsing: Why We Use 'eval set --'](#argument-parsing-why-we-use-eval-set---)

## Features

- **Automated PKGBUILD Generation**: Creates complete PKGBUILD files with proper metadata, dependencies, and install functions
- **Smart Dependency Detection**: Automatically detects build dependencies through multiple methods: README.md analysis (package manager commands, explicit dependency sections), project file analysis (build systems, programming languages), and comprehensive tool-to-package mapping
- **Automatic Install Function Generation**: Scans project source tree for installable files and directories (`bin/`, `lib/`, `share/`, `LICENSE`), and emits `DESTDIR="$pkgdir" cmake --install build` for CMake builds
- **Multiple Package Modes**: Supports local builds, AUR release, and -git (VCS) package generation
- **Automatic GitHub Asset Management**: Uploads release assets if missing, prompts for overwrite confirmation if they exist
- **Comprehensive CI/automation Support**: Environment variable-driven automation with development/release mode detection
- **Reproducible Tarball Creation**: Proper mtime handling for consistent builds
- **Robust Error Handling**: Detailed error/warning messages with tool installation hints
- **Interactive and Non-interactive Modes**: Supports both manual and CI/CD workflows
- **Built-in Testing Framework**: Test mode dry-runs the local, aur and git modes for validation
- **Linting Support**: ShellCheck and bash syntax validation for all scripts
- **Golden File Testing**: Regenerates and compares against reference PKGBUILD files
- **Cleanup Utilities**: Removes generated files and artifacts
- **Colored Output**: Enhanced user experience with color-coded messages
- **GPG Integration**: Automatic signing with smart key selection (auto-selects immediately for single key, 10-second timeout for multiple keys) and ASCII armor support
- **Automatic PKGBUILD.0 Generation**: Can automatically generate a basic PKGBUILD.0 template if one doesn't exist, with proper metadata extraction from the project

[↑ Back to top](#aurgen-aur-packaging-automation-script)

## Usage

```sh
/usr/bin/aurgen [OPTIONS] MODE
```

- `--usage` prints the short usage: `aurgen <mode> [options]`, every mode (`local`, `aur`, `git`, `aur-init`, `aur-deploy`, `aur-push`, `aur-pull`, `aur-status`, `doctor`, `clean`, `recover`, `test`, `lint`, `golden`, `config`), and the option list. Options may come before or after the mode.
- `-h` and `--help` print that usage, then a note that a missing tool gets an install hint and that lint runs `shellcheck` and `bash -n`.

> **Note:** Options may come before or after the mode. For example: `/usr/bin/aurgen -n --dry-run aur` or `/usr/bin/aurgen aur --dry-run`. GNU `getopt` accepts both orders.
> 
> **Options are now parsed using getopt for unified short and long option support, improving robustness and maintainability.**

### Modes

- **`local`**: Build and install the package from a local tarball of the tracked files as they are in the working tree (uncommitted edits included, untracked files left out; non-ASCII names included; a directory prefix does not rewrite symlink targets). Updates PKGBUILD and .SRCINFO. Installs with `makepkg -sif`, or `makepkg -sf`, then namcap, then `makepkg -i` when namcap is installed (`-f` rebuilds even when the same version is already built, for example in `PKGDEST`) (namcap `E:` findings stop the install). With `--build-only` it runs `makepkg -sf` and namcap without installing. With `AURGEN_CHROOT_DIR` set it builds with `makechrootpkg -c -r` in that chroot, runs namcap, and installs nothing.
- **`aur`**: Prepare a release tarball from the release tag, sign it with GPG, and update PKGBUILD for AUR upload. The tag is `v<pkgver>` when that git tag or GitHub release exists, otherwise `<pkgver>`. When `pkgver` matches the published PKGBUILD, `pkgrel` bumps by one (including a minor release, where `1.1` becomes `2`; a comment on that line is ignored) if the generated PKGBUILD differs or `AURGEN_BUMP_PKGREL=1` is set; if the PKGBUILD `pkgrel` was read from (an existing AUR clone's, or the local fallback offline and on dry runs) is otherwise unchanged, `aur` keeps that `pkgrel`. A new `pkgver` starts at `1`. Stops once PKGBUILD and .SRCINFO are ready (it does not install). A failed release-asset probe stops the run before upload (`--dry-run` only warns). If the release asset does not exist, AURGen uploads it automatically (if `gh` is installed and logged in to github.com). Missing login stops the run with `gh auth login --hostname github.com`. If the asset already exists, AURGen asks before overwriting; the default is no (pass `--overwrite-assets` or set `AURGEN_OVERWRITE_ASSETS=1` to overwrite existing assets without prompting). When an existing release asset is reused without uploading (not on `--dry-run`), AURGen downloads the published tarball and signature, verifies the published tarball with `cmp`, verifies the signature with `gpg --verify`, checks that its `VALIDSIG` signer matches the selected `GPG_KEY_ID`, and copies the published signature locally before updating `PKGBUILD` and running `updpkgsums`; a mismatch stops the run and names `--overwrite-assets`. A failed tarball upload or a failed signature upload stops the run. For `archive` and `signed-tag`, the generator prefers local tag `v<pkgver>`, then bare `<pkgver>` (defaulting to `v<pkgver>` when neither exists), and stops with a `git push origin <tag>` hint when that tag is not on `origin` yet (`--dry-run` skips the check). `AURGEN_PUSH_TAG=1` pushes the existing local tag to origin without `--force` and continues. When `GH_USER` overrides the origin owner, the source downloads from `GH_USER`'s repository, so the check and the push use that repository instead of `origin` (`doctor --online` checks the same repository); a hand-written `PKGBUILD.0` (no `.PKGBUILD.0.stamp`) whose `source=` does not name that repository is never regenerated and keeps `origin`. A failed push stops the run; a missing local tag keeps the hint and stops.
- **`git`**: Generate a PKGBUILD for the `-git` package (`pkgname` and `.SRCINFO` `pkgbase` are `<name>-git`, unless a hand-written `PKGBUILD.0` sets its own `pkgbase=`, which Git mode keeps: check `aur/.SRCINFO` before deploying, as in [USAGE.md](USAGE.md#git-based-package), so a release base never publishes the VCS recipe into the release clone). Sets the source to the git repository, writes `b2sums=("SKIP")`, drops `validpgpkeys` and `sha256sums`, and stops once PKGBUILD and .SRCINFO are ready (it does not install). No tarball is created or signed. `build()`, `check()`, and `package()` are kept. The `pkgrel` is read from the `<name>-git` AUR clone as in `aur` mode (kept for an unchanged recipe at the published `pkgver`, raised by one for a changed one, `1` for another `pkgver`); without a clone that publishes a version it is the one in `PKGBUILD.0`. Only the clone is read, never the AUR RPC, and the offline dry runs of `test` and `golden` skip it. When a co-maintainer's release has another `pkgver` or `epoch`, compare the versions before deploying, as in [Reviewing a Pulled VCS Release](USAGE.md#reviewing-a-pulled-vcs-release). See [PKGBUILD Generation](PKGBUILD-GENERATION.md#hand-file-equivalence).
- **`aur-init`**, **`aur-deploy`**, **`aur-push`**, **`aur-pull`**, **`aur-status`**: AUR repository setup, deploy, push, fast-forward from the AUR, and status. When the project's version (its latest version tag, or `VERSION` in a project without tags) is newer than the generated `pkgver` (checked with `vercmp`; never for a `-git` package), `aur-status` prints `Release: <version> is not packaged yet; run aurgen aur` after the `Version:` line, sets `"release_pending": "<version>"` (otherwise `null`) in `--json`, and exits `3`. See [AUR Integration](AUR-INTEGRATION.md).
- **`doctor`**: Read-only preflight readiness diagnostics for required/optional tools, Git repository and GitHub `origin`, detected package metadata, YAML configuration validity, GPG signing key readiness, and local AUR clone state (with remediation hints and non-zero exit on any `[FAIL]` check). Pass `--json` to emit a structured readiness report on stdout.
- **`clean`**: Remove generated `aur/PKGBUILD`, `aur/PKGBUILD.git`, `aur/.SRCINFO`, the `.prev` copies, tarballs, signatures, built packages, test/diff logs, `.aurgen.lock`, `aur/golden/PKGBUILD.*.golden`, the lint reports under `aur/lint/` (`*.shellcheck.txt`, `*.bashn.txt`) with the directories they leave empty (other files there stay, and a tree there that holds a repository or backup is left whole), `aur/<pkgname>-*` build directories (up to `MAXDEPTH`, default 5), and the same generated files under `aur/dry-run/` (plus the `aur/dry-run/` directory when empty). Leaves `aur/PKGBUILD.0`, `aur/PKGBUILD.HEADER`, `aur/aurgen.install.yaml`, and `aur/*.install`, and removes the `aur/dry-run/` copies of `PKGBUILD.0`, `PKGBUILD.HEADER`, and `aurgen.install.yaml`. Has no dry run (`--dry-run` and `DRY_RUN=1` stop with an error).
- **`recover`**: Put back the backups a killed `local`, `aur` or `git` run left in `aur/.aurgen-recovery.*`: the pre-run `PKGBUILD`, `.SRCINFO` and `.prev` copies, the earlier release tarballs and signatures, and replaced `.install` hooks (emptying `aur/.PKGBUILD.0.stamp` when it restores a hook), then remove the directory. A file in `aur/` that differs from its backup is first copied into a new `aur/.aurgen-recover-saved.*` directory. Works under `aur/.aurgen.lock`, refuses while another run holds it, refuses more than one recovery directory and symlinked backups, and keeps whatever it could not restore. `--dry-run` lists the plan without creating anything. See [USAGE](USAGE.md#recover).
- **`test`**: Dry-run the local, aur and git modes to check for errors and report results, without installing, uploading or deploying, then check that invalid CLI options/arguments are rejected. Child dry-runs write generated files under `aur/dry-run/`, so published files in `aur/` and their `.prev` backups are left unchanged (`AURGEN_KEEP_PREV=1` keeps the test logs and skips `.prev`); they run with `CI=1` and `GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN`. Each PKGBUILD is compared with `aur/golden/PKGBUILD.<mode>.golden` when that file exists, and checked with `namcap` when available.
- **`lint`**: Run `shellcheck` and `bash -n` on every `*.sh` file and every file whose first line is a bash shebang, skipping `.git/`, `aur/`, and `Backups/`, to a maximum depth (default: 5, controlled by `--maxdepth` or `MAXDEPTH`). Exits with nonzero status if any check fails. If `shellcheck` is not installed, it is skipped with a warning. Pass `--json` to emit a structured summary and per-file result array on stdout. Example:
  ```sh
  /usr/bin/aurgen lint
  /usr/bin/aurgen --json lint
  ```
- **`golden`**: Regenerate the golden PKGBUILD files in `aur/golden/` for test comparison. This mode dry-runs local, aur, and git (each writes only under `aur/dry-run/`); it does not run `clean`, so the published `aur/PKGBUILD`, `aur/.SRCINFO` and their `.prev` copies are left alone. A mode that fails does not update its golden file, and golden mode then exits nonzero.
- **`config`**: Manage install configuration files that control which directories are copied during package installation. This mode provides sub-commands for initializing, generating, editing, viewing, detecting, validating, importing, and resetting configuration files.

> **Intelligent Mode Suggestions:** If you mistype a mode name, AURGen will suggest the closest valid mode using Levenshtein distance calculation. For example, if you type `aurgen loacl`, it will suggest `Did you mean "local"?`

### Options

- **`--no-color`, `-n`**: Disable colored output on a terminal. Piped or redirected output is already plain. `NO_COLOR` set to any non-empty value does the same on a terminal. `CI` also turns color off.
- **`--ascii-armor`, `-a`**: Use ASCII-armored signatures (.asc) instead of binary signatures (.sig) for GPG signing. Some AUR helpers (like aurutils) prefer ASCII-armored signatures.
- **`--config`, `-c FILE`**: Use an alternate YAML configuration file instead of `aur/aurgen.install.yaml`. Overrides the `AURGEN_CONFIG_FILE` environment variable; relative paths resolve against the caller's working directory.
- **`--dry-run`, `-d`**: Regenerate the files under `aur/dry-run/` (the `local`, `aur` and `git` modes leave `aur/` unchanged), write `b2sums=('SKIP')` instead of running `updpkgsums`, and skip the install, the GitHub upload, and any AUR copy, commit, or push. `aur-init` does not clone or delete. `DRY_RUN=1` is the same switch; the flag overrides `DRY_RUN=0`.
- **`--build-only`**: Build and check the final PKGBUILD in `local`, `aur` (with `package.source: archive` or `signed-tag`), or `git` mode without installing or deploying. Runs `makepkg -sf` (or `makechrootpkg -c -r` when `AURGEN_CHROOT_DIR` is set) and checks the built package with `namcap` when available. A generation or metadata failure restores the pre-run `PKGBUILD` and `.SRCINFO`; a failed build, `check()` or `namcap` check keeps the newly generated pair in `aur/`, which must not be deployed: run `aur-deploy` only after exit `0`. See [USAGE.md](USAGE.md#--build-only). Refused with `package.source: release`, `--deploy`, or other modes.
- **`--nocheck`**: Pass `--nocheck` to `makepkg` (or `makechrootpkg -c -r ... -- --nocheck` when `AURGEN_CHROOT_DIR` is set) to skip the PKGBUILD `check()` function. Valid only with `local`, with `aur`/`git` when `--build-only` is set, or with `--verify-build`.
- **`--verify-build`**: Only valid with `aur-deploy`, or with `aur`/`git` when `--deploy` is set. Before the deploy copies anything into the AUR clone, builds exactly the files it would commit (`PKGBUILD`, `.SRCINFO`, the install scriptlet and `extra_files`) in a scratch directory with `makepkg -sf` (or `makechrootpkg -c -r` when `AURGEN_CHROOT_DIR` is set) and checks the packages with `namcap`, which must be installed. A failed build or a namcap `E:` finding stops the deploy with the clone unchanged. Sources are reused from `SRCDEST` (`aur/` unless set); the packages, the build tree (`BUILDDIR`) and the scratch directory are removed afterwards, and your own `BUILDDIR` is left alone. Honors `--nocheck` and `AURGEN_MAKEPKG_FLAGS` (with the `--build-only` refusals); `--dry-run` only reports that the build would run. Refused with `--rollback`, `--build-only`, or other modes.
- **`--no-wait`**: Skip the post-upload wait for asset availability after uploading assets to GitHub releases (for CI/advanced users). Can also be enabled by setting the `NO_WAIT=1` environment variable. This disables the wait/retry/prompt after uploading assets in `aur` mode, allowing for faster CI or scripting workflows. If the asset is not immediately available, you may need to retry `makepkg` after a short delay.
- **`--overwrite-assets`**: Only valid with `aur`. Overwrite existing GitHub release tarball and signature assets without prompting (`AURGEN_OVERWRITE_ASSETS=1`). On `--dry-run`, reports that existing assets would be overwritten and uploaded without prompting.
- **`--push-tag`**: Only valid with `aur`. Push the local release tag (`v<pkgver>`, or bare `<pkgver>` when only that tag exists) without `--force` before publishing, so the GitHub release keeps the annotated or GPG-signed tag object instead of a lightweight tag created by `gh release create --target`. With `package.source: release`, a missing local tag stops the run before the tarball is made, and the push runs after `gh` login and the recipe check, just before the release is created or its assets are uploaded. With `archive` and `signed-tag` it acts like `AURGEN_PUSH_TAG=1` and also requires the local tag. A remote tag on another commit stops the run. On `--dry-run`, checks the local tag and logs `(dry run) Would push tag <tag> to <remote>` without contacting the remote.
- **`--deploy`**: After a successful `aur` or `git` run, deploy the generated files to the AUR (the same steps as `aur-deploy`). With `--dry-run` it previews the deploy and changes nothing. With `--json` it prints one document with a nested `deploy` object. Any other mode refuses it.
- **`--rollback`**: Only valid with `aur-deploy`. Inspect and revert unpushed local commits and uncommitted/untracked working tree changes in the local AUR clone back to its tracked upstream (`@{u}`). Refuses to rewind commit history when no valid `@{u}` tracking ref exists; combine with `--dry-run` to preview what would be reverted.
- **`--strict`**: Only valid with `test`, `lint` or `aur`; any other mode is refused before anything runs, and an inherited `AURGEN_STRICT=1` without the flag is ignored. Makes the gate fail closed instead of skipping a check: `test` exits `1` (`"ok": false` with `--json`) when a golden file `aur/golden/PKGBUILD.<mode>.golden` is missing (run `aurgen golden`) or `namcap` is not installed, and `lint` exits `1` (`"ok": false`) when `shellcheck` is not installed, still running `bash -n` on every file. Without it, both modes keep skipping these checks with a warning and exit `0`. With `aur` (also `--dry-run` and `--json`) it refuses uncommitted changes to tracked files before `aur/` is touched, and a missing local `v<pkgver>`/`<pkgver>` tag or a `VERSION` newer than the latest tag before any tarball, signature or GitHub call; with `--deploy` it also checks the AUR clone before the release is uploaded (`extra_files`, a symlinked or stray clone path, a leftover `index.lock`, an unfinished git operation, uncommitted changes, the push URL, a git identity and, outside `--dry-run`, being up to date with `origin`). See [USAGE.md](USAGE.md#--strict).
- **`--pull`**: Only valid with `aur` and `git` (with or without `--deploy` or `--build-only`); any other mode, `aur-deploy`, `aur-push` and `aur-pull` included, is refused before anything runs. Before `aur/` is cleaned and before the `--strict` checks, fast-forwards the AUR clone named after the configured package (`<name>` for `aur`, `<name>-git` for `git`) as `aur-pull` does, so `aur` and `git` read the `pkgrel` a co-maintainer or another workstation pushed and `--deploy` does not stop on a clone behind `origin` (see [Reviewing a Pulled VCS Release](USAGE.md#reviewing-a-pulled-vcs-release) for what `git` does not reconcile). A missing clone is skipped; a diverged, dirty, locked or detached clone stops the run before `aur/` is touched. `--dry-run` only previews the pull. A hand-written `PKGBUILD.0` whose `pkgbase` differs (configured `foo-bin`, `pkgbase=foo`) publishes to `<aur_repo_dir>/foo`, which `--pull` never pulls: check `grep -Fx 'pkgbase = foo' aur/.SRCINFO`, preview `aurgen [-c <file>] --dry-run aur-pull`, run `aurgen [-c <file>] aur-pull` once the preview names that clone, then run `aurgen [-c <file>] --deploy aur` without `--pull` (for a VCS recipe `aurgen [-c <file>] git`, which reads the `pkgrel` the same way, then `aurgen [-c <file>] aur-deploy`), keeping the refused run's `-c <file>` on every command so each one uses that configuration's `aur_repo_dir`. See [USAGE.md](USAGE.md#--pull).
- **`--notes-file FILE`**: Only valid with `aur`. Release notes for a GitHub release `aur` creates (same as `AURGEN_RELEASE_NOTES_FILE`); an empty value is refused.
- **`--message TEXT`**: Only valid with `aur-deploy`, or with `aur`/`git` when `--deploy` is set. Commit message for this AUR deploy instead of the configured `aur_integration.commit_message` (same as `AURGEN_COMMIT_MESSAGE`). It takes the same `{version}`, `{pkgname}`, `{pkgver}`, `{pkgrel}` and `{epoch}` placeholders, `--dry-run aur-deploy` prints it as the message it would use, and the config file is not changed. Any other mode, `--rollback` and an empty text are refused before anything runs.
- **`--package NAME`**: Only valid with `aur-push`, `aur-pull`, or `aur-deploy` with `--rollback`. The AUR clone to push, pull or roll back instead of the one `aur/.SRCINFO` names, so a maintainer who publishes both `<name>` and `<name>-git` can push, pull or roll back either clone without running `aur` or `git` again first. Only the configured package name and its `-git` sibling are accepted; any other name stops the run. Every other mode, a plain `aur-deploy` and an empty name are refused before anything runs.
- **`--online`**: Only valid with `doctor`. Also checks GitHub login and AUR SSH authentication (same as `AURGEN_DOCTOR_ONLINE=1`).
- **`--diff`**: Only valid with `aur-status`. Prints unified `diff -u` output comparing the local AUR clone (`PKGBUILD`, `.SRCINFO`, and any install scriptlet) against generated `aur/` artifacts, plus uncommitted `git diff` in the clone. Cannot be combined with `--json`.
- **`--json`**: Valid with `aur` (writes one JSON object with `package`, `version`, `release_tag`, `tarball_url`, `release` (`"created"`, `"existing"`, or `"none"`), `uploaded`, and `dry_run`), `aur-status` (writes JSON status including `"release_pending"` while preserving `0`/`3` exit codes, exiting `3` when a deploy, push, or unpackaged release tag is pending), `doctor` (writes JSON preflight readiness report with `ready`, `next`, `result`, `summary`, and `checks` while preserving `0`/`1` exit codes), `config detect` (writes structured metadata, dependencies, units, and copy rules), `config show effective` (writes one JSON object with the resolved `package`, `copy_rules`, and `aur_integration` settings), `test` (writes `ok`, `errors`, `namcap_available`, and per-mode `modes` with `golden_status` (`matched`, `mismatched`, or `skipped_missing`) while preserving `0`/`1` exit codes), `lint` (writes JSON lint summary and per-file `files` results while preserving `0`/`1` exit codes), `aur-deploy` (writes one JSON object with `package`, `version`, `committed`, `commit`, `pushed`, and `dry_run`; a failed run writes none), `aur-push` (writes one JSON object with `package`, `commit`, `pushed`, and `dry_run`; a failed run writes none), `aur-pull` (writes one JSON object with `package`, `before`, `after`, `updated`, `commits`, and `dry_run`; a failed run writes none), and `git` (writes one JSON object with `package`, `version`, `branch` (`null` on a detached checkout), and `dry_run`). With `--deploy`, `aur` and `git` write one object: the mode's fields plus `deploy` holding the `aur-deploy` result (`package`, `version`, `committed`, `commit`, `pushed`, `dry_run`); a failed generation or deploy writes none. Sends diagnostic/info messages to stderr and cannot be combined with `--diff` or `--rollback`.
- **`--non-interactive`**: Disable interactive prompts and editor launches even when running on a terminal (`AURGEN_NON_INTERACTIVE=1`). Prompts use their defaults, multi-key GPG selection fails fast, `config edit` refuses to launch an editor, and `aur` exits non-zero if post-upload CDN polling times out.
- **`--maxdepth N`**: Maximum search depth for lint and for clean's removal of `${PKGNAME}-*` directories (default: 5). The value must be a positive integer. Anything else, including `0`, exits with `Invalid --maxdepth` before a mode runs. `MAXDEPTH` is the same switch.
- **`--help`, `-h`**: Print the short usage, a missing-tool hint, and a one-line lint note, then exit.
- **`--version`, `-v`**: Print `aurgen version <version>` and exit.
- **`--usage`**: Print the short usage and exit.

[↑ Back to top](#aurgen-aur-packaging-automation-script)

> **Important:** Options may come before or after the mode. For example:
> ```sh
> /usr/bin/aurgen --no-color --ascii-armor --dry-run aur
> /usr/bin/aurgen -n -a -d aur
> /usr/bin/aurgen aur --dry-run
> ```
> 
> **Options are parsed using getopt for unified short and long option support.** GNU `getopt` reorders options that follow the mode.

[↑ Back to top](#aurgen-aur-packaging-automation-script)

### Configuration System

AURGen includes a flexible configuration system that allows you to customize which directories are copied during package installation. This is particularly useful for projects that don't need all the default directories or have custom directory structures.

The `package:` keys, and how `pkgname`, `arch`, `depends`, `check()`, `package()`, and `aur/.gitignore` are chosen, are documented in [Package section](PKGBUILD-GENERATION.md#package-section).

#### Configuration Files

When PKGBUILD.0 is created for the first time, AURGen automatically generates two configuration files in the `aur/` directory:

- **`aurgen.install.yaml`** - Your project's active configuration (includes AUR integration settings)
- **`aurgen.install.yaml.example`** - Reference example with documentation (includes AUR integration examples)

#### Configuration Format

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
- `source` - Any safe repo-relative directory. Path components may contain letters, digits, `.`, `_`, and `-`, separated by `/`; `.` and `..` components are rejected. An unsafe source is a config error
- `destination` - Destination path in the package (supports `$pkgname` variable)
- `permissions` - Permission type: `executable` (755), `read-only` (644), or a three- or four-digit octal mode (`750`, `0750`)
- `exclude` - **Optional**: Array of subdirectory names to exclude (a file name does not exclude that file)

#### Configuration Commands

```bash
# Initialize project-tailored starter configuration (or import existing aur/PKGBUILD)
aurgen config init

# Generate default configuration file
aurgen config generate

# Edit configuration file with default editor
aurgen config edit

# Show current configuration
aurgen config show

# Print detected project metadata, dependencies, systemd units, and copy rules without writing aur/
aurgen config detect

# Validate configuration syntax and show active rules
aurgen config validate

# Reset to defaults (existing file must be tracked and clean)
aurgen config reset

# Print the package metadata and copy rules as parsed
aurgen config show effective

# Import a hand-written PKGBUILD
aurgen config import

# Show detailed help
aurgen config help
```

`config generate` and `config init` fail when `aurgen.install.yaml` already exists. When that file does not parse (an unknown `package:` key, for example), `config edit` and `config reset` still run, `config show` prints the file, `config help` prints its help, and `config validate` and `doctor` report the error and exit 1. Every other mode or `config` action, `config show effective` included, stops.

#### Default Configuration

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
  # AUR search keywords, set after each push. When unset, the AUR keeps its own.
  # keywords: [cli, packaging]
  # Extra files in aur/ published with PKGBUILD and .SRCINFO (a patch, a changelog).
  # extra_files: [fix.patch]
  # git rm files dropped from extra_files or package.local_sources on deploy.
  # prune_extra_files: false
  validate_before_push: true
```

#### AUR Integration Configuration

The configuration file also includes AUR integration settings that control how your package is deployed to the Arch User Repository (AUR). These settings are automatically included in generated configuration files.

**Key AUR Integration Settings:**
- **`aur_repo_dir`**: Directory where local AUR repositories are stored
- **`auto_push`**: Whether to automatically push changes to AUR after deployment
- **`commit_message`**: Template for commit messages (supports `{version}` placeholder)
- **`git_user_name`** and **`git_user_email`**: Git configuration for AUR commits
- **`ssh_key`**: SSH key for AUR authentication
- **`validate_before_push`**: Whether to validate repository before pushing
- **`keywords`**: AUR search keywords (`[a, b]` or a space- or comma-separated value), lowercased and de-duplicated. After a push aurgen runs `ssh aur@aur.archlinux.org set-keywords <pkgbase> <words...>`; when unset, the AUR keywords are left alone
- **`extra_files`**: Names of files in `aur/` (a patch or other local `source=` entry, a `changelog=` file) that `aur-deploy` copies into the AUR clone and commits with PKGBUILD and `.SRCINFO`; see [Extra files](AUR-INTEGRATION.md#extra-files)
- **`prune_extra_files`**: `true` or `false` (default). When `true`, `aur-deploy` removes with `git rm` a tracked file in the AUR clone that `extra_files`, `package.local_sources` and the incoming `.SRCINFO` no longer name; dotfiles and `PKGBUILD` are never pruned. `--dry-run` previews it as `deleted file: <name>` and `aur-status` reports it as pending; see [Extra files](AUR-INTEGRATION.md#extra-files)

For complete AUR integration documentation, see [doc/AUR-INTEGRATION.md](AUR-INTEGRATION.md).

#### Examples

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

#### Exclusions

The exclusion feature copies a directory while skipping named subdirectories. A file name does not exclude that file. This is particularly useful for:

- **Development files**: Exclude `test/`, `temp/`, `backup/` directories
- **Documentation**: Exclude `docs/`, `examples/` when not needed in the package
- **Build artifacts**: Exclude `cache/` and `logs/` directories
- **Development tools**: Exclude IDE-specific directories like `.vscode/`, `.idea/`

**Exclusion Patterns:**
- Each exclusion names a subdirectory of the source directory
- Multiple exclusions are specified as YAML arrays: `[item1, item2]` (a space after the comma, and quotes around a name, are accepted)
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

#### Important Notes

- **Project-Specific**: Configuration files are stored in the `aur/` directory and are specific to each project
- **Auto-Generation**: Files are automatically created when PKGBUILD.0 is generated for the first time
- **No Overwriting**: Existing configuration files are never overwritten automatically
- **Reset Recovery**: An existing configuration file must be tracked and clean in a Git work tree before reset; otherwise, commit it or delete it by hand first. To restore the committed version, run the `git checkout -- <path>` command that reset prints, which names the file it reset: `git checkout -- aur/aurgen.install.yaml` for the default configuration, or the path selected with `-c <file>` or `AURGEN_CONFIG_FILE` for an alternate one, quoted when it contains spaces (for example `git checkout -- 'aur/alt config.yaml'`). Checking out the default path after resetting an alternate configuration leaves that file reset and discards unrelated unstaged edits in `aur/aurgen.install.yaml`. A reset of a missing file only generates it and prints no restore command; delete the generated file to undo it.
- **Validation**: Use `aurgen config validate` to check your configuration syntax
- **YAML Format**: The new YAML format provides better structure and readability compared to the previous colon-separated format
- **Section-Based**: Each configuration section can be independently enabled, disabled, or customized
- **Permission Types**: Use `executable` for executable files (755), `read-only` for data files (644), or a three- or four-digit octal mode (`750`, `0750`)
- **Links**: A link in `aur/` to a missing file out of the project stops the run. `config import` changes a linked file out of the project only when you name that file with `--config`.
- **Projects of other people**: `local`, `aur`, `git`, `test`, `golden` and `aur-deploy` run the lines of the recipe, as `makepkg` does, so use them only on a project that you trust. Git runs the programs that `.git/config` names. A clone never brings that file, but do not run AURGen or Git in a directory whose `.git/` somebody else made.

[↑ Back to top](#aurgen-aur-packaging-automation-script)

### Log Files and Directory

By default, each run writes its output log `aurgen.log` and its error log `aurgen-error.log` into its own new `run.*` directory under `${XDG_STATE_HOME:-~/.local/state}/aurgen` (for example `~/.local/state/aurgen/run.Ab12Cd34/aurgen.log`), so a later run never overwrites or mixes into an earlier run's logs. When either log uses a default destination, AURGen prints both paths on stderr at startup (`[aurgen] Output log at ...` and `[aurgen] Error log at ...`); read those lines to find the logs of a given run. Run directories are kept for 30 days: a run that allocates a new `run.*` directory removes those older than that, never a symlink named `run.*` and never the `*.recovery.*` configuration backups beside them, while a run with both logs set explicitly removes nothing. The `AURGEN_LOG` and `AURGEN_ERROR_LOG` environment variables override the output and error log paths independently. AURGen and its children append to these files, and relative paths start in the directory where you invoked AURGen. The script creates the state directory (mode 0700) if it does not exist.

[↑ Back to top](#aurgen-aur-packaging-automation-script)

### Disabling Colored Output

You can disable colored output using flags or environment variables:

- By passing the `--no-color` or `-n` option before or after the mode:
  ```sh
  /usr/bin/aurgen --no-color aur
  ```
- By setting `COLOR=0` (or `COLOR=1` to force color on after `--no-color` and `CI`, while any other non-empty `COLOR` value exits with status `1`):
  ```sh
  COLOR=0 /usr/bin/aurgen aur
  ```
- By setting the `NO_COLOR` environment variable to any non-empty value (an empty one is ignored, as https://no-color.org/ specifies):
  ```sh
  NO_COLOR=1 /usr/bin/aurgen aur
  ```
  On a terminal, `NO_COLOR` turns color off even when `--no-color` is not passed or `COLOR=1` is set. Piped or redirected stdout is plain without it. `CI` also turns color off.

### ASCII-Armored Signatures

By default, the script creates binary GPG signatures (.sig files). Some AUR helpers and maintainers prefer ASCII-armored signatures (.asc files) for better compatibility and readability.

To use ASCII-armored signatures, add the `--ascii-armor` or `-a` option before or after the mode:

```sh
/usr/bin/aurgen --ascii-armor aur
```

This will:
- Use `gpg --armor --detach-sign` instead of `gpg --detach-sign`
- Create `.asc` files instead of `.sig` files
- Update all references to signature files in logs and messages
- Clean up both `.sig` and `.asc` files when using the `clean` mode

[↑ Back to top](#aurgen-aur-packaging-automation-script)

### GPG Key Automation

- For `aur` mode, a GPG secret key is required to sign the release tarball.
- By default, the script will prompt you to select a GPG key from secret keys that can sign and are not expired, revoked, disabled, or invalid.
- **Smart key selection behavior:**
  - **Single key**: Auto-selects immediately (no choice needed)
  - **Multiple keys**: Shows only those signing-capable keys and auto-selects the first key after 10 seconds if no input is provided. The timeout needs a terminal: without one (CI, a pipe), several keys stop the run until `GPG_KEY_ID` is set
  - Users can press Enter immediately to select the first key, or enter a specific key number within the timeout
- **To skip the interactive menu and use a specific key, set the `GPG_KEY_ID` environment variable:**

  ```sh
  GPG_KEY_ID=0123456789ABCDEF0123456789ABCDEF01234567 /usr/bin/aurgen aur
  ```
  Replace the example with a 16..40 hex key id or fingerprint suffix (0x allowed) that matches exactly one usable secret key. This is useful for automation or CI workflows.

[↑ Back to top](#aurgen-aur-packaging-automation-script)

### Test Mode

- The `test` mode dry-runs the local, aur and git modes and then runs 15 invalid-option CLI checks to verify argument rejection; it does not run aur-init, aur-deploy or aur-status, and the bash suite (`bash tests/run.sh`) is separate.
- Each mode test is a `--dry-run` child that writes under `aur/dry-run/`; `test` mode does not run `clean`, sets `AURGEN_KEEP_PREV=1`, and runs each child with `CI=1` and `GPG_KEY_ID=TEST_KEY_FOR_DRY_RUN` while otherwise inheriting the caller's environment.
- Dry-run children skip real GPG signing by creating dummy signature files, diff against `aur/golden/PKGBUILD.<mode>.golden` when present, and check `aur/dry-run/PKGBUILD` with `namcap` when available.
- Provides comprehensive error reporting and shows which checks passed or failed.
- Useful for CI/CD pipelines or verifying script functionality before actual use.

  ```sh
  /usr/bin/aurgen test
  ```

[↑ Back to top](#aurgen-aur-packaging-automation-script)

### GitHub CLI Integration

- If GitHub CLI (`gh`) is installed, the script can automatically upload missing release assets to GitHub releases.
- A failed release-asset probe stops aur mode before any upload (`--dry-run` only warns).
- When a release asset is not found, the script checks `gh auth status --hostname github.com`, then uploads the tarball and signature automatically (no prompt). Missing login stops the run with `gh auth login --hostname github.com`.
- When the tarball is on the release but its signature is not, AURGen still asks before uploading again (`[y/N]`, default no). Confirming, or setting `--overwrite-assets` / `AURGEN_OVERWRITE_ASSETS=1`, replaces both the tarball and the signature. When overwrite is declined, a non-dry run downloads the published tarball and compares it byte-for-byte with the local build using `cmp`; a mismatch stops the run and names `--overwrite-assets`. Once the tarball matches, only the missing signature is uploaded, and the run ends with `Uploaded to existing GitHub release <tag>.`
- When the release has the signature but not the tarball, the run stops unless overwrite is confirmed (or `--overwrite-assets` is set), which replaces the pair.
- If the asset already exists, AURGen asks before uploading again. The default is no. Without a terminal the default is used, so the existing asset stays unless `--overwrite-assets` or `AURGEN_OVERWRITE_ASSETS=1` is set.
- When an existing asset is reused without uploading (or when `gh` is not installed and the asset is already on the release), a non-dry run downloads the published tarball and signature with `curl`, verifies the published tarball with `cmp`, verifies the signature with `gpg --verify`, checks that its `VALIDSIG` signer matches the selected `GPG_KEY_ID`, and copies the published signature locally before updating `PKGBUILD` and pinning checksums. Any mismatch stops the run and names `--overwrite-assets`.
- If GitHub CLI is not installed, the script will provide clear instructions for manual upload.
- A failed upload of the tarball or of the signature stops aur mode.

[↑ Back to top](#aurgen-aur-packaging-automation-script)

### CI/Automation Support

- **If `CI` is set, color is off.** `CI` does not change the mode: a source checkout (`bin/` next to `lib/`) runs in development mode (`RELEASE=0`), an installed aurgen uses `/usr/lib/aurgen`, and an explicit `RELEASE` wins. `AURGEN_LIB_DIR` is checked first and wins when it names a directory. `CI` does not answer prompts. A prompt takes its default when stdin is not a terminal. The overwrite prompt's default is no, so an existing GitHub asset is kept unless `--overwrite-assets` or `AURGEN_OVERWRITE_ASSETS=1` is set.
- Set `GPG_KEY_ID` to avoid GPG key selection prompts.
- Use `--dry-run` to test without installing packages. Options may come before or after the mode.
- Use `--non-interactive` (or `AURGEN_NON_INTERACTIVE=1`) to guarantee no interactive prompt, 10-second GPG timeout, `config edit` editor launch, or post-upload CDN "Press Enter" pause blocks CI/PTY automation.
- Use `--no-wait` or set `NO_WAIT=1` to skip the post-upload wait for asset availability (for CI/advanced users). This disables the wait/retry/prompt after uploading assets in `aur` mode.

> **Prompt Handling and CI Safety:**
> All interactive prompts supply a default. When stdin is not a terminal, that default is used. `CI` does not answer the prompt.

[↑ Back to top](#aurgen-aur-packaging-automation-script)

### Environment Variables

The script supports several environment variables for automation and customization:

- **`NO_COLOR`**: Set to any non-empty value to disable colored output on a terminal (alternative to `--no-color`). Piped or redirected output is already plain
- **`GPG_KEY_ID`**: Set to a 16..40 hex key id or fingerprint suffix (0x allowed) that matches exactly one usable secret key to skip the interactive key selection menu (when unset, the first key is auto-selected after a 10-second timeout on a terminal; without a terminal, several keys stop the run)
- **`CI`**: Turn color off. It does not change the mode. Prompts are unchanged
- **`AURGEN_NON_INTERACTIVE`**: Set to `1` (`0` for default; invalid values fail preflight) to force non-interactive behavior even on a terminal (alternative to `--non-interactive`)
- **`AURGEN_OVERWRITE_ASSETS`**: Set to `1` (`0` for default; invalid values fail preflight) to replace existing GitHub release tarball and signature assets in `aur` mode without prompting (alternative to `--overwrite-assets`)
- **`DRY_RUN`**: Set to `1` to enable dry-run mode (alternative to `--dry-run`/`-d` flag)
- **`NO_WAIT`**: Set to `1` to skip the post-upload wait for asset availability (alternative to `--no-wait` flag)
- **`AURGEN_CONFIG_FILE`**: Path to an alternate YAML configuration file to use instead of `aur/aurgen.install.yaml` (overridden by `-c, --config FILE`)
- **`AURGEN_BUMP_PKGREL`**: Set to `1` to bump `pkgrel` in `aur` mode even when the generated PKGBUILD matches the one `pkgrel` was read from (the AUR clone's, or the local fallback offline and on dry runs)
- **`AURGEN_PUSH_TAG`**: Set to `1` to push the selected local version tag (`v<pkgver>`, or bare `<pkgver>` when only the bare tag exists) to `origin` (or to the `GH_USER` repository when `GH_USER` overrides the origin owner, unless a hand-written `PKGBUILD.0` (no `.PKGBUILD.0.stamp`) whose `source=` does not name that repository keeps `origin`) when `archive` or `signed-tag` `aur` mode finds it missing there
- **`AURGEN_DOCTOR_ONLINE`**: Set to `1` to have `aurgen doctor` probe GitHub login (`gh auth status --hostname github.com`, when `gh` is installed) and AUR SSH authentication (`aur_probe_ssh`); `--online` does the same. Only `doctor` reads it: unset or `0` keeps it offline, and any other non-empty value makes `doctor` exit 1 unless `--online` is given
- **`AURGEN_CHROOT_DIR`**: Path to an existing `makechrootpkg` chroot (`root/` inside it); `local` mode, `aur` or `git` mode with `--build-only`, and the `--verify-build` deploy check build there with `makechrootpkg -c -r` and install nothing. A relative path is resolved from the directory aurgen was started in.
- **`AURGEN_RELEASE_NOTES_FILE`**: File with release notes for `aur` mode (or `--notes-file FILE`). When `aur` creates a missing GitHub release, it passes the file to `gh release create --notes-file` instead of `--generate-notes`, so a changelog tool can supply the notes. A relative path is resolved against the directory aurgen was started in; a path that is not a readable file stops `aur` before anything is uploaded. Without it, the `CHANGELOG.md` section under the first Markdown heading (outside ```` ``` ```` or `~~~` fences) whose first whitespace-separated token is `<version>`, `v<version>`, `[<version>]`, `[v<version>]`, or a `[<version>](...)` / `[v<version>](...)` link becomes the notes; without such a section the notes are generated.
- **`AURGEN_COMMIT_MESSAGE`**: Commit message for an AUR deploy instead of `aur_integration.commit_message` (alternative to `--message TEXT`), with the same placeholders. Only the deploy commit reads it; unset or empty uses the configured template
- **`AURGEN_MAKEPKG_FLAGS`**: Whitespace-separated extra flags (each matching `^-[A-Za-z0-9-]+$`, such as `--cleanbuild --noconfirm --skipinteg`) passed to `makepkg` (and forwarded after `--` to `makechrootpkg`) in `local` mode, `aur`/`git` with `--build-only`, or the `--verify-build` deploy check. When `--noconfirm` is included, it is also forwarded to the post-`namcap` `makepkg -i` install step. Malformed tokens exit with status `1` before running any package command
- **`ASCII_ARMOR_DEFAULT`**: Set to `1` to sign with ASCII-armored `.asc` signatures by default (the same as `--ascii-armor`/`-a`)
- **`SOURCE_DATE_EPOCH`**: Unix timestamp used for reproducible release and local tarball member modification times when set
- **`MAXDEPTH`**: Positive integer search depth for lint and clean (alternative to `--maxdepth`; default 5). `0` and any non-integer are refused
- **`COLOR`**: `1` or `0` forces color on or off, after `--no-color` and `CI` are applied. Output that is not a terminal stays plain, and `NO_COLOR` still turns color off. Any other non-empty value exits with status `1` (`Invalid COLOR`)
- **`GH_USER`**: GitHub owner to use instead of the one taken from the project's `remote.origin.url`. The `url` in `PKGBUILD.0` is the homepage and does not select the owner, so a fork whose recipe keeps the upstream homepage still points its sources at the fork. With `package.source: archive` or `signed-tag`, a `GH_USER` that differs from the origin owner writes `https://github.com/<GH_USER>/<repo>` into `source=` instead of `$url`, `aur` checks (and with `AURGEN_PUSH_TAG=1` pushes) the version tag on that repository instead of `origin`, `doctor --online` checks it there too, and a later run without it regenerates `PKGBUILD.0` for the origin owner; a hand-written `PKGBUILD.0` (no `.PKGBUILD.0.stamp`) whose `source=` does not name that repository is never regenerated and keeps `origin`. `GH_USER` only overrides the owner: every mode except `doctor` and `config help` still requires a GitHub origin and stops when `remote.origin.url` is not a GitHub repository, whether or not `GH_USER` is set
- **`AURGEN_LOG`**: Set to customize the main log file location (default: `aurgen.log` in a new per-run `run.*` directory under `${XDG_STATE_HOME:-~/.local/state}/aurgen`, printed on stderr at startup). Overrides only the main log; a relative path starts in the directory where you invoked AURGen
- **`AURGEN_ERROR_LOG`**: Set to customize the error log file location (default: `aurgen-error.log` in the same per-run `run.*` directory, printed on stderr at startup). Overrides only the error log; a relative path starts in the directory where you invoked AURGen
- **`RELEASE`**: Override automatic mode detection (1=release mode, 0=development mode)
- **`AURGEN_LIB_DIR`**: Set custom library directory path
- **`DEBUG_LEVEL`**: Set to 1 or higher to enable debug logging (set to 1 in development mode when unset; release mode sets it to 0)

[↑ Back to top](#aurgen-aur-packaging-automation-script)

## Variable Naming Conventions

- Local, mutable variables use lowercase (e.g., `dry_run`, `ascii_armor`, `color_enabled`).
- ALL-CAPS is reserved for readonly constants and exported variables (e.g., `PKGNAME`, `PROJECT_ROOT`).
- This helps quickly distinguish between constants/globals and local, mutable state.

[↑ Back to top](#aurgen-aur-packaging-automation-script)

## How It Works

### Tarball Creation
- `aur` mode builds the release tarball with `git archive` from the release tag, not the working tree. It holds every tracked file, non-ASCII names included, except `aur/`, key and secret files (such as `*.key`, `*.pem` and `.env`) and the paths in `package.exclude`. Each key or secret file left out is named on stderr; `package.keep` ships it ([full list](PKGBUILD-GENERATION.md#package-section)).
- `local` mode tars the same selection of tracked files, read from the working tree. Like `git archive`, it leaves out paths that `.gitattributes` marks `export-ignore`, so the local build tests what is published (not with `source: signed-tag`, whose recipe checks out the whole tag). `git` mode creates no tarball.
- **Source directory:** Every member of the release tarball is under one directory, `<pkgname>-<pkgver>/`, the tarball name without `.tar.gz`. The template has no influence on it. Each generated phase that uses the source starts with `cd "$srcdir/$pkgname-$pkgver"`, and the configured `package.prepare`, `build`, `check` and `post_package` lines run in that directory, so write project paths relative to it (`cd src`, not `cd "$srcdir/src"`). A `local` run with an `archive` or `signed-tag` source packs its tarball under `<repo>-<pkgver>/` or `<pkgname>/`, the directory those recipes enter. A hand-written `release` template (no `aur/.PKGBUILD.0.stamp`) has to enter the directory itself: when none of its `prepare()`, `build()`, `check()` and `package()` names `<pkgname>-<pkgver>` (as `$pkgname`, `${pkgname}`, `$pkgbase`, literal text or a variable that a top-level line sets), `local` and `aur` print one warning with the directory and the `cd` line to add, and build the tarball as usual. When such a template enters another directory by a literal name (`cd "$srcdir/Tool-$pkgver"`), they stop instead, before a tarball is written, unless a function also uses a variable of its own (`$_name`), which may hold the right name. The prefix is applied to member names only, so symlink targets stay as stored.
- **Reproducibility:** The tarball modification time comes from `SOURCE_DATE_EPOCH` when it is set, otherwise from the commit time of the ref, so repeated builds of the same commit produce identical tarballs. (See [reproducible-builds.org](https://reproducible-builds.org/docs/source-date-epoch/))
- **SOURCE_DATE_EPOCH Support:** You can set the `SOURCE_DATE_EPOCH` environment variable to control the tarball modification time for reproducible builds. If not set, AURgen uses the commit date of the current tag or HEAD.
- **.gitattributes Updates:** When the project already has a `.gitattributes`, every non-dry `local`, `aur` or `git` run recomputes a managed block from the tarball selection above, and rewrites the file only when the result differs. The block holds `export-ignore` lines for the tracked files the release tarball leaves out (`git archive` reads the lines committed in the tag, so commit a changed block before tagging), and `-export-ignore` overrides for `package.keep` paths. It does not depend on `PKGBUILD.0`: a current template and a hand-written `PKGBUILD.0` without `.PKGBUILD.0.stamp` get the same block. Each line is anchored to the repository root (`/path`, with `*`, `?`, `[` and `\` escaped; paths containing whitespace, quotes, or backslashes are C-quoted), so it matches only the file it names. These lines live between `# BEGIN aurgen export-ignore` and `# END aurgen export-ignore`, and the block is replaced on every such run, so a path that is shipped again or leaves `package.keep` loses its line and a hand edit inside the block is undone by the next run; change `package.keep` or `package.exclude` instead. Lines outside the block are never touched once a block exists; only the run that creates the block drops outside lines, and only those that equal a new block line. Unless the file holds exactly one BEGIN line followed later by one END line (no block at all is also fine), it is left unchanged with a warning. Dry runs (`--dry-run`, `aurgen test`) never change the file. AURGen never creates it: export-ignore would also drop tests from the GitHub archive that an `archive` PKGBUILD builds and checks.
- **Submodules:** AURGen cannot archive the contents of git submodules (see the [git-archive documentation](https://git-scm.com/docs/git-archive#_limitations)), so it does not silently omit them either. When a submodule is selected for the tarball, `local` mode and `aur` mode (the `release` and `archive` sources) refuse to build or accept the archive and exit with status `1` and `Cannot archive selected submodule "<path>".` A submodule under a built-in excluded directory (such as `doc/` or `build/`) is already left out; `tests/` is not one of them. Exclude any other submodule the package does not need with `package.exclude: [<path>/]` (with the trailing slash); a package that needs a submodule's files must ship them some other way.

### PKGBUILD Generation
- Copies and updates PKGBUILD from the template file (`PKGBUILD.0`).
- Extracts `pkgver` from `PKGBUILD.0` using `awk` without sourcing the file.
- For `aur` mode (`package.source: release`): Updates the `source` line to the GitHub release asset for one tag, `v<pkgver>` when that git tag or GitHub release exists, otherwise `<pkgver>` (`archive` and `signed-tag` keep their template tag URLs).
- For `git` mode: Updates the `source` line to the git repository, writes `b2sums=("SKIP")`, and drops `validpgpkeys` and `sha256sums`.
- **Source paths in `git` mode:** a clone of the repository takes the place of the release directory. AURGen knows that directory by its name, however the template spells it: written out, with expansions (`${_name,,}-${_tag#v}`), in a variable that a top-level line sets, or with a glob for the version (`"$srcdir/$pkgname-"*/`). For that it runs the top-level lines of the template in a shell of their own, as `makepkg` does. What the `-git` recipe looks like depends on how the functions use the name:
  - When they only enter the directory or name paths below it, they get the name of the clone. `cd "$srcdir/$pkgname-$pkgver"` becomes `cd "$srcdir/<repo>"`, and `"$srcdir/$pkgname-$pkgver/LICENSE"` becomes `"$srcdir/<repo>/LICENSE"`. `pushd`, `arch-meson`, `cmake -S`, `patch -d` and the `-C` of `make`, `git`, `tar`, `ninja`, `meson`, `go` and `env` count as entering, and the first command of a phase may leave out `$srcdir/`. Every generated template is of this kind.
  - After any other use, such as `cp -r "$pkgname-$pkgver" x`, `dir="$pkgname-$pkgver"` in a function, a loop over a glob or `basename "$PWD"`, the functions stay as they are, and the clone gets the name of the release directory instead, with the version of the `-git` package. Each phase starts with a call of `_name_clone`, a function at the end of the recipe that renames the clone and leaves a link at `$srcdir/<repo>`.

  Only after `prepare()` does `makepkg` write the new `pkgver`, and `pkgrel=1`, into the recipe and read it again. Where `prepare()` needs the new version, the `-git` recipe starts it with `local pkgver; pkgver=$(pkgver)`. Where it uses `pkgrel` or a variable that the top-level lines make from the version (`_dir=x-$pkgver`), or where such a variable is exported, it starts with a few lines that read the recipe again in the same way. So a name such as `stage-$pkgver` is the same in every function. A template with a `pkgver()` of its own keeps the version it has there.

  The source of a `signed-tag` template is a clone already, so its name stays. The first address in `source=` tells whether a hand-written template takes a clone (`git+`), an archive from GitHub or a release tarball, also without `package.source`. Another source, such as a Python sdist or an npm package, can have a directory of another name. AURGen takes the one that the functions enter or name in a path, below `$srcdir` or with the version in its name (`cd "$srcdir/$_name-$pkgver"`, `cd "$srcdir/package"`). Configured lines run in the source root in both packages, so a path relative to it needs no change. `package.local_sources` files, directories extracted from them and the files of `source_<arch>` arrays are beside the clone, as they are beside the release source. The version in their names and in the addresses of `source_<arch>` entries is written out (`fix-1.0.0.patch` for `fix-$pkgver.patch`), because `pkgver` changes while a `-git` package is built. AURGen recognizes a name that the line or a top-level variable gives in full, and a directory that is named like its archive. Write the version of any other yourself.

  Keep to these in a hand-written template, and compare the file lists of the two packages (`pacman -Qlp`) after its first `-git` build:
  - Spell the directory in one way. `$pkgname-$pkgver` and `demo-1.0.0` are the same name in the release package and two names in the `-git` package. AURGen warns about such a template, and one of the two is only a link.
  - The clone holds `.git` and the files that the release leaves out. A copy of the whole directory has them too, and so does a command that runs over it (`grep -r`, `find`).
  - `$pkgver` is the version of the `-git` package in every function. A command that looks for the release version in a project file, such as `sed "s/$pkgname-$pkgver/$pkgname/" README.md`, finds nothing there. After a use of the second kind a glob has to match that version, too: `"$srcdir/$pkgname-"?.?.?` finds `demo-1.0.0`, but not `demo-1.0.0.r1.gabc1234`.
  - `makepkg` reads the recipe again after `prepare()` when `pkgver()` gives a new version. A variable that a top-level line sets and `prepare()` changes has its first value again in `build()`. That reading starts in the directory in which `prepare()` ends, so for `build()` and `check()` a top-level line does not find a file beside the recipe by a relative name or `$PWD`.
  - After a use of the second kind `$srcdir` holds links to the clone, and `"$srcdir"/*` meets them, too. Do not use `$srcdir/<repo>` for a file or directory of the template's own. Where the functions go through a glob that matches the name of the repository as well (`cd "$srcdir"/*/`), the clone keeps that name and there are no links. Then name the directory only in paths, not alone as in `cp -r "$pkgname-$pkgver" x`.
  - AURGen reads the functions of the template itself. A function in a file that the template sources must not name the source directory.
  - A directory name without `$pkgver` (`demo-1.0.0`, `$pkgname-$_commit`) is the same in both packages. After a use of the second kind the release build and the `-git` build then meet in `aur/src`: build such a template with `AURGEN_MAKEPKG_FLAGS=--cleanbuild`.
- **Package name in `git` mode:** the `-git` package installs to the same paths as the release package. When a function of the template uses `$pkgname` for more than the license directory, each phase of the `-git` recipe starts with `local pkgname="${pkgname%-git}"` (and sets `pkgbase` the same way where a function uses it), so the name is that of the release package in copy rules (`usr/lib/$pkgname` is `usr/lib/<name>` in both packages), in the lines you configure (`package.prepare`, `build`, `check` and `post_package`) and in the functions of a hand-written template. Outside the functions `$pkgname` becomes `${pkgname%-git}`, and `$pkgbase` becomes `${pkgbase%-git}`, so `url`, `install`, `backup` and the like name what they name in the release package; an expansion such as `${pkgname#python-}` reads `_release_name` instead, a variable the recipe then defines. Only the license directory is per package: `package()` ends by renaming `usr/share/licenses/<name>` to `usr/share/licenses/<name>-git`.
- **File Locking:** Uses `flock` to prevent concurrent PKGBUILD updates, ensuring data integrity when multiple processes might be running simultaneously.
- **NEW:** The PKGBUILD generation now automatically scans the tracked project files for installable files and directories. The generated `package()` function includes a robust `copy_tree()` helper function that handles file installation with proper error handling and path resolution. It automatically installs files from common directories (`bin/`, `lib/`, `etc/`, `share/`, `include/`, `local/`, `var/`, `opt/`) with appropriate permissions, reducing the need for manual editing for common project layouts.
- **NEW:** Automatic makedepends detection: AURGen automatically detects and populates the `makedepends` array based on project files. It detects build systems (CMake, Make, Python PEP 517 `pyproject.toml` and `setup.py`, npm, Rust, Go, Java, Meson, Autotools), programming languages (C/C++, TypeScript, Vala, SCSS/SASS), and common build tools (pkg-config, gettext, asciidoc). This eliminates the need to manually specify build dependencies for most projects.
- `pkgname`, `arch`, `depends`, `check()`, `package()`, and `aur/.gitignore` follow the [Package section](PKGBUILD-GENERATION.md#package-section).

### Package Installation Mechanism

AURGen uses a standard directory installation procedure that follows the Linux Filesystem Hierarchy Standard (FHS). The generated `package()` function automatically installs files from common project directories to their appropriate system locations, ensuring proper organization and permissions according to Linux conventions.

#### Standard Directory Installation (FHS)
The generated `package()` function automatically installs files from common project directories:

- `bin/` → `usr/bin/` (mode 755 - executable)
- `lib/` → `usr/lib/$pkgname/` (mode 644 - library files)
- `etc/` → `etc/$pkgname/` (mode 644 - configuration files)
- `share/` → `usr/share/$pkgname/` (mode 644 - shared data)
- `include/` → `usr/include/$pkgname/` (mode 644 - header files)
- `local/` → `usr/local/$pkgname/` (mode 644 - local data)
- `var/` → `var/$pkgname/` (mode 644 - variable data)
- `opt/` → `opt/$pkgname/` (mode 644 - optional data)

#### Build System Integration
For projects with build systems, additional installation steps are automatically added. After the first Git commit, only tracked files selected for the release count. The usual order is `CMakeLists.txt`, `Makefile`, `pyproject.toml` (PEP 517), `setup.py`, `package.json`, `Cargo.toml`, `go.mod`, `meson.build`, then `configure.ac` or `configure.in`. A PEP 517 `pyproject.toml` that builds a compiled extension comes before `CMakeLists.txt`. A `Makefile` without an `install` rule usually holds developer shortcuts such as `make test`, so it does not count beside one of the later files that installs the project. A `package.json` without commands (`bin` or `directories.bin`) and without a `main` that names a tracked file usually holds developer tools, so it gives way to such a `Makefile`, `Cargo.toml`, `go.mod` or `meson.build`.

- **CMake**: `DESTDIR="$pkgdir" cmake --install build`
- **Make**: `build()` runs `make` only when the Makefile's default goal builds something (not empty, `install`, `uninstall`, `test`, `check`, `clean`, `help`, or `lint`); see the [Package section](PKGBUILD-GENERATION.md#package-section) for `package()`
- **Python (PEP 517 `pyproject.toml`)**: `build()` runs `python -m build --wheel --no-isolation`; `package()` runs `python -m installer --destdir="$pkgdir" dist/*.whl`
- **Python (`setup.py` without PEP 517 `[build-system]`/`[project]`)**: `python setup.py install --root="$pkgdir" --optimize=1 --skip-build`
- **Node.js**: `build()` runs `npm ci` when `package-lock.json` or `npm-shrinkwrap.json` is tracked by Git, committed or staged (else `npm install`) and `npm run build --if-present` (a failing `build` script stops the build; a missing script does not); when npm selects more than one workspace (`npm pkg get name` returns a map), both commands also get `--include-workspace-root`. `package()` runs `npm pack --pack-destination` into a temporary `.aurgen-npm-pack.*` directory under `$srcdir` (packing the workspace root by path when more than one workspace is selected), so the package's `files` and `.npmignore` filtering applies, then installs that single tarball with `npm install -g --prefix "$pkgdir/usr"` and removes the directory; runtime `depends` includes `nodejs` when Node is the active build system.
- **Rust**: `build()` runs `cargo build --release --locked` when `Cargo.lock` is tracked by Git, committed or staged (else `cargo build --release`), matching `check()` (`cargo test --release --locked` vs `cargo test --release`), with `--message-format=json-render-diagnostics` piped through `jq` to pick the one binary artifact (the target named `${pkgname%-git}`, else the only binary) and record its path in `$srcdir/.aurgen-cargo-executable`; `package()` reads that file and runs `install -Dm755 "$executable" "$pkgdir/usr/bin/${pkgname%-git}"`. The generated Rust recipe therefore adds `jq` to `makedepends` whenever Rust is the selected build system (detection itself reports only `rust`), and dropping it with `makedepends: ["!jq"]` breaks the build
- **Go**: `build()` uses `go list` to find the single `main` package: `.` when the module root is one, else the only `main` package under `./...` (for example `cmd/<app>`), or of several the one whose directory is named like the package, stopping with an error when there is none or the choice stays open; it then runs `go build -o "${pkgname%-git}" <package>`; `package()` runs `install -Dm755 "${pkgname%-git}" "$pkgdir/usr/bin/${pkgname%-git}"`
- **Meson**: `DESTDIR="$pkgdir" meson install -C build`

#### License File Installation
After the first Git commit, only tracked license files count. AURGen installs one root-level license file as `usr/share/licenses/$pkgname/LICENSE`, looking at these names in order: `LICENSE`, `LICENSE.txt`, `LICENSE.md`, `LICENCE`, `COPYING`, `COPYING.md`. The SPDX license id comes from the first of them whose text is recognized, and that same file is the one installed, so a short `LICENSE` that only points to a GPL `COPYING` gives a GPL id and installs `COPYING`. When no file is recognized, the first existing one is installed and the id is `LicenseRef-custom`. When none of those names exists, tracked root-level files matching `LICENSE-*`, `COPYING-*`, or `LICENCE-*` are collected in sorted order: detection takes the SPDX id from the first recognized one, and `package()` installs each under its own name in `usr/share/licenses/$pkgname/`.

### Makedepends Detection

AURGen automatically detects build dependencies through multiple methods, ensuring comprehensive coverage:

#### 1. README.md Analysis
AURGen checks exact root filenames (`README.md`, `README.txt`, `README.rst`, `README`) and matches dependency section headings case-insensitively:

**Package Manager Commands:**
- `pacman -S package1 package2` → detects `package1`, `package2`

README detection reads `pacman -S` names and dependency sections. A token that starts with `-` is ignored. apt, yum, and brew names are not read as Arch packages.

**Explicit Dependency Sections:**
- Sections titled "Installation", "Requirements", "Dependencies", "Prerequisites", "Build Dependencies", or "Make Dependencies"
- Package lists in markdown format with backticks: `` `package-name` ``
- Explicit `Required:` lines/blocks with package names or backticked names; `Optional` lines and `Optional:` sections stop or exclude optional tools from `makedepends`

#### 2. Project File Analysis
AURGen analyzes git-tracked project files, without build output, dot-paths and `package.exclude` paths (see [`keep`](PKGBUILD-GENERATION.md#package-section)):

**Build Systems:**
- `CMakeLists.txt` → `cmake`, `make`
- `Makefile` → `make`
- `pyproject.toml` (`[build-system]`/`[project]`) → `python-build`, `python-installer`, `python-wheel`, and the detected backend (`python-setuptools`, `python-hatchling`, `python-flit-core`, `python-poetry-core`, `python-pdm-backend`, `maturin`, `python-scikit-build-core`, or `meson-python`)
- `setup.py` → `python-setuptools`
- `package.json` → `npm`; in a Rust, Go or Meson project only when a `build.rs` or `meson.build` names `npm` or `npx`, or when you configure `prepare`, `build`, `check` or `post_package` commands, which may run it
- `Cargo.toml` → `rust`
- `go.mod` → `go`
- `pom.xml` → `maven`, `jdk-openjdk`
- `build.gradle` → `gradle`, `jdk-openjdk`
- `meson.build` → `meson`, `ninja`
- `configure.ac`/`configure.in` → `autoconf`, `automake`, `libtool`, `make`

**Programming Languages:**
- `*.C`, `*.cpp`, `*.cc`, `*.cxx`, `*.c++` → `gcc`
- `*.c` → `gcc`
- `*.ts`, `*.tsx` → `typescript`
- `*.vala` → `vala`
- `*.scss`, `*.sass` → `sassc`

**Frameworks and Tools:**
- Qt projects (`*.pro` or CMake with Qt) → `qt6-base`
- `*.pc.in` → `pkgconf`
- `*.po`, `*.pot` → `gettext`
- `*.adoc` → `asciidoc`

#### 3. Tool-to-Package Mapping
AURGen includes a comprehensive mapping system that converts common tool names to their containing packages:

**Core System Tools:**
- `getopt` → `util-linux`
- `updpkgsums` → `pacman-contrib`
- `makepkg` → `pacman`

**Development Tools:**
- `python` → `python`
- `node` → `nodejs`
- `rust` → `rust`
- `go` → `go`
- `java` → `jdk-openjdk`
- `npm` → `npm`
- `cargo` → `rust`
- `maven` → `maven`
- `gradle` → `gradle`

**Build Tools:**
- `cmake` → `cmake`
- `make` → `make`
- `gcc` → `gcc`
- `clang` → `clang`
- `meson` → `meson`
- `ninja` → `ninja`
- `autoconf` → `autoconf`
- `automake` → `automake`
- `libtool` → `libtool`

**Utilities:**
- `curl` → `curl`
- `jq` → `jq`
- `gpg` → `gnupg`
- `gh` → `github-cli`
- `shellcheck` → `shellcheck`
- `bash` → `bash`

The detection automatically removes duplicates, maps tool names to packages, and logs the detected dependencies for transparency. This multi-layered approach ensures comprehensive dependency detection while maintaining accuracy and performance.

### Checksums and .SRCINFO
- For a `release` or `archive` source, `aur` and `local` run `updpkgsums` and then generate `.SRCINFO`. `--dry-run` writes `b2sums=('SKIP')` instead. A `signed-tag` source keeps `b2sums=('SKIP')` and sets `validpgpkeys` from the key that signed the selected version tag (`v<pkgver>`, or bare `<pkgver>` when only the bare tag exists).
- For `git` mode: does not run `updpkgsums`. The generated PKGBUILD has `b2sums=("SKIP")` and no `sha256sums`.
- `.SRCINFO` comes from `makepkg --printsrcinfo`. If that fails, the mode stops and the partial `.SRCINFO` is removed. There is no `mksrcinfo` fallback.

> **Note for maintainers:**
> If you ever split sources by architecture (e.g., x86_64, aarch64), you must update the corresponding `b2sums_x86_64=()`, `b2sums_aarch64=()`, etc., arrays in addition to the generic `b2sums=()`. This script uses `b2sums` (BLAKE2) for checksums, not `sha256sums`. Adjust accordingly if you change the checksum type.

### GPG Signing (aur mode only)
- Checks for available GPG secret keys.
- Prompts for key selection or uses `GPG_KEY_ID` environment variable.
- Creates a detached signature for the tarball (binary `.sig` by default, ASCII-armored `.asc` with `--ascii-armor`). `--dry-run` writes an empty signature file and does not call `gpg`.
- In test mode, creates dummy signature files.

### GitHub Asset Upload
- Checks if release assets exist on GitHub.
- If not found and GitHub CLI is available, uploads the tarball and the signature. Either upload failing stops aur mode. A newly created GitHub release uses `--notes-file` / `AURGEN_RELEASE_NOTES_FILE` if set, else the matching `CHANGELOG.md` version section, and otherwise GitHub-generated notes.
- Uploads both tarball and signature files.
- Verifies upload success before proceeding.
- When reusing an existing release asset without uploading, downloads the published tarball and signature, verifies the published tarball with `cmp`, verifies the signature with `gpg --verify`, checks that its `VALIDSIG` signer matches the selected `GPG_KEY_ID`, and copies the published signature locally before updating `PKGBUILD` and running `updpkgsums`, stopping with an `--overwrite-assets` hint on any mismatch.

### Installation
- Only `local` mode installs: it runs `makepkg -sif`, or `makepkg -sf`, then namcap on the built package, then `makepkg -i` when namcap is installed (namcap errors stop the install). With `AURGEN_CHROOT_DIR` set it builds in that chroot instead and installs nothing.
- `aur` and `git` modes stop once PKGBUILD and .SRCINFO are ready.
- `--dry-run` skips the install.

## Requirements

### Required Tools
- `bash` **version 4.4 or newer** (the script will exit with an error if run on an older version)
- `makepkg` (from `pacman`)
- `updpkgsums` (from `pacman-contrib`)
- `curl` (for checking GitHub assets)
- `git` (the project has to be a Git repository with a GitHub `origin`)
- `jq` (required for `aur` and `golden`)
- `gpg` (required for `aur` and `golden`, and so for `aurgen test`, whatever `package.source` is)
- `getopt` (**GNU version from util-linux; BSD/macOS getopt is NOT supported. This script is only for GNU/Linux.**)
- **Tool Hints:** If a required tool is missing, the script will print a hint with an installation suggestion (e.g., pacman -S pacman-contrib for updpkgsums).

> **Warning:** `pacman-contrib` is not included in the `base-devel` group on Arch Linux. You must install it separately, or you will get a `updpkgsums: command not found` error when building or packaging.

### Optional Tools
- `gh` (GitHub CLI, for automatic asset upload)
- `shellcheck` (for lint mode)
- `namcap` (local install check, and PKGBUILD checks in test mode)
- `bwrap` (bubblewrap; needed to import an existing PKGBUILD, explicitly or on the first run, and used when runtime dependencies are taken from a sandboxed `make install`)

### Files
- `PKGBUILD.0` template file in `aur/` directory

#### The Role of PKGBUILD.0

- `PKGBUILD.0` is the canonical template for your package's build instructions.
- All automated PKGBUILD generation and updates are based on this file.
- AURGen checks `aur/.PKGBUILD.0.stamp` before reusing an existing `PKGBUILD.0`. For stamps that predate the tool mapping checksum, AURGen treats a newer template as hand-edited and leaves it in place. If that template fails validation, generation stops.
- A stamped (generated) `PKGBUILD.0` is regenerated, and the previous file is saved as `PKGBUILD.0.bak`, when `aurgen.install.yaml`, `PKGBUILD.HEADER`, `VERSION`, the project `Makefile` or `README.md` changes, when the configured `package.install` file appears or disappears, when scanned source files have working-tree, staged or committed changes, when the latest git tag (the `pkgver` source) moves, when the `origin` remote URL or `tool-mapping.sh` changes, or when aurgen itself is upgraded.
- A valid hand-written `PKGBUILD.0` without a stamp is left alone. `aur/.gitignore` ignores `PKGBUILD.0` and `PKGBUILD.HEADER`, so `git add aur` commits neither: a fresh clone, another machine or `git clean -fdx` gets a generated template and a header written from that machine's git identity. Commit the files you maintain with `git add -f aur/PKGBUILD.0` and `git add -f aur/PKGBUILD.HEADER`; the managed `aur/.gitignore` stays unchanged. A template with an `install=` line (a scriptlet generated from `install_messages` or detected systemd units) also needs that scriptlet committed: force-add it, or name it in `package.install`, or a fresh clone fails `aur-deploy` with `install file not found`. Naming it there re-includes it only in a managed `aur/.gitignore`; a custom one (any added project rule makes it custom) is left unchanged, so force-add the scriptlet or maintain your own `!/<file>` line in it. Check with `git ls-files --error-unmatch aur/<file>` before committing. See [aur/.gitignore](PKGBUILD-GENERATION.md#aurgitignore). A stamp-less template is used as written: no part of it, `pkgver=` included, is refreshed from tags, `VERSION` or the configuration any more, so update `pkgver=` by hand before each `aurgen aur`; an `aur-status` line `Release: <version> is not packaged yet` that running `aurgen aur` does not clear means it was missed. The `.gitattributes` export-ignore block is still maintained: every non-dry `local`, `aur` or `git` run rewrites it (see [.gitattributes Updates](#tarball-creation)).
- If the file is missing or invalid, AURGen regenerates it. A stamped (generated) file is backed up as `PKGBUILD.0.bak`.
- An invalid hand-written `PKGBUILD.0` (no stamp, for example a non-GitHub `url=` while `package.url` is unset) is saved as `PKGBUILD.0.handwritten` before the generated template replaces it, or as `PKGBUILD.0.handwritten.1`, `.2`, ... when that name is taken. AURGen never overwrites these files, and the warning names the saved file and the checks that failed. `aur/.gitignore` keeps them out of git, so move the file somewhere tracked if you want to keep it.
- Check `PKGBUILD.0.bak` to recover the previous generated template after a regeneration.

#### Automatic PKGBUILD.0 Generation

If `PKGBUILD.0` doesn't exist, AURGen can automatically generate a basic template with the following features:

- **Metadata Extraction**: Automatically extracts package name, version, description, and license from the project
- **Version Detection**: Automatically detects version from git tags, VERSION file, or falls back to default
- **Build System Detection**: Detects CMake, Make, Python setuptools, npm, Rust, Go, or Meson; scripts, configs, docs or data with no build files are detected as `none` (no build step)
- **Dependency Detection**: Automatically populates `makedepends` based on detected build systems and project files
- **Install Function Generation**: Creates basic install commands for common project layouts
- **GitHub Integration**: Sets up proper source URLs and GPG key validation
- **License Detection**: Reads an SPDX identifier from `SPDX-License-Identifier` when that line is present. Otherwise maps a recognized license text to an SPDX id (`AGPL-3.0-or-later`, `LGPL-3.0-or-later`, `LGPL-2.1-or-later`, `GPL-3.0-or-later`, `GPL-2.0-or-later`, `Apache-2.0`, `MIT`, `BSD-3-Clause`, `BSD-2-Clause`) or `LicenseRef-custom`
- **Header Generation**: Creates proper copyright headers in `PKGBUILD.HEADER` with maintainer information and license details

The generated `PKGBUILD.0` is customized for your specific project. Put further build changes into the `package:` section of `aurgen.install.yaml` (`prepare`, `post_package`, `check`, `install_vars`, `cmake_args`, and the dependency lists). A hand edit to a generated `PKGBUILD.0` lasts only while `aur/.PKGBUILD.0.stamp` matches: the next regeneration (a new version tag is enough) replaces it, and `PKGBUILD.0.bak` keeps only one generation. To maintain the template by hand, delete `aur/.PKGBUILD.0.stamp`; a valid `PKGBUILD.0` without a stamp is left alone. A stamp-less template is used as written: no part of it, `pkgver=` included, is refreshed from tags, `VERSION` or the configuration any more, so update `pkgver=` by hand before each `aurgen aur`; an `aur-status` line `Release: <version> is not packaged yet` that running `aurgen aur` does not clear means it was missed. The `.gitattributes` export-ignore block is still maintained: every non-dry `local`, `aur` or `git` run rewrites it (see [.gitattributes Updates](#tarball-creation)).

#### Version Detection

AURGen automatically detects the package version using the following priority order. The detected version reaches `pkgver=` only when AURGen writes a generated (stamped) `PKGBUILD.0`. Every mode reads `pkgver` from `PKGBUILD.0`, so a hand-written template without `aur/.PKGBUILD.0.stamp` keeps the `pkgver=` it was given, and a new tag does not change it.

1. **Git Tags** (highest priority): Extracts version from the most recent git tag
   - Uses `git describe --tags --abbrev=0` to find the latest version-shaped tag: one that starts with a digit, optionally after `v`, and has no hyphen, so tags such as `nightly` or `v2.0.0-rc1` are skipped in favour of an older release tag
   - Automatically removes 'v' prefix if present (e.g., `v1.0.0` → `1.0.0`)
   - Provides the most reliable version for release packages

2. **VERSION File** (first fallback): Reads version from `VERSION` file in project root
   - Looks for a `VERSION` file containing the version number
   - Automatically trims whitespace from the version
   - Useful for projects that don't use git tags or prefer file-based versioning
   - Shows warning if VERSION file exists but is empty

3. **Default Fallback** (last resort): Uses hardcoded version `1.0.0`
   - Applied when neither git tags nor VERSION file are available
   - Includes clear warning messages about the fallback

**Examples:**
```bash
# Git tag detection
git tag v2.1.0
# AURGen will use: 2.1.0

# VERSION file detection
echo "1.5.2" > VERSION
# AURGen will use: 1.5.2

# Fallback (no tags, no VERSION file)
# AURGen will use: 1.0.0 (with warning)
```

**GitHub Release Integration:**
- When using git tags, AURGen archives the matching tag (`v<pkgver>` or `<pkgver>`) and sets the GitHub release tarball URL for that tag
- For `VERSION` file or fallback versions with no matching tag, `aur` mode warns and archives `HEAD`, still setting the release tarball URL for `<pkgver>` (while `archive` and `signed-tag` default to `v<pkgver>`)
- Clear warnings indicate which version source is being used

[↑ Back to top](#aurgen-aur-packaging-automation-script)

## Release vs Development Mode

A source checkout uses its own `lib/` in development mode unless `RELEASE` is set. `AURGEN_LIB_DIR` is checked first and wins when it names a directory. An installed copy runs in release mode (system libraries and minimal logging). The `CI` environment variable does not change the mode. Set `RELEASE=1` or `RELEASE=0` to override.

[↑ Back to top](#aurgen-aur-packaging-automation-script)

## Notes for AUR Maintainers

- The package version comes from the latest git tag: commit, tag and push the release before `aurgen aur`. A generated (stamped) `PKGBUILD.0` needs no hand edit. A hand-written one (no `aur/.PKGBUILD.0.stamp`) keeps its own `pkgver=`: update `pkgver=` by hand before each `aurgen aur`. `aurgen doctor` still reports the tag version, and `aur-status` keeps printing `Release: <version> is not packaged yet` until the template's `pkgver=` is updated and `aurgen aur` runs again.
- `PKGBUILD.0` is generated when it is missing or invalid, and a generated one is regenerated when `aurgen.install.yaml`, `PKGBUILD.HEADER`, `VERSION`, the project `Makefile` or `README.md`, the presence of the configured `package.install` file, scanned source files (working-tree, staged or committed), the latest tag, `tool-mapping.sh`, the `origin` remote URL or the aurgen version changes.
- The script fails when a required tool is missing.
- For CI or automation, set `GPG_KEY_ID` to avoid interactive prompts.
- For a headless run, stdin is not a terminal, so prompts take their default (the overwrite default is no).
- `CI` turns color off and does not change the mode. It does not answer prompts.
- Use `/usr/bin/aurgen test` to dry-run the local, aur and git modes before making changes or releases.
- The release asset tag is `v<pkgver>` when that git tag or GitHub release exists, otherwise `<pkgver>`.
- VCS packages (`git` mode) write `b2sums=("SKIP")` and drop `validpgpkeys` and `sha256sums`.
- Environment variables are listed in [Environment Variables](#environment-variables). Running `aurgen` with no arguments prints modes and options, not those variables.
- Use `--ascii-armor` or `-a` to create ASCII-armored signatures (.asc) instead of binary signatures (.sig) for better compatibility with some AUR helpers. Options may come before or after the mode.

[↑ Back to top](#aurgen-aur-packaging-automation-script)

## Error Handling

- Comprehensive error checking for missing tools, files, and GPG keys.
- One release tag for the asset check, the upload, and the source URL.
- Clear error messages with actionable instructions.
- Test mode reports errors for each of the local, aur and git dry-runs.

[↑ Back to top](#aurgen-aur-packaging-automation-script)

## Argument Parsing: Why We Use 'eval set --'

The script uses GNU getopt for robust option parsing. To correctly handle quoted arguments and avoid subtle bugs (such as modes being passed with extra quotes), we use:

```bash
eval set -- "$getopt_output"
```

This is the recommended approach (see: https://mywiki.wooledge.org/BashFAQ/035) because it ensures that all arguments are split and quoted as the user intended, even if they contain spaces or special characters. Avoid using array-based splitting (e.g., `read -ra`) on getopt output, as it can introduce quoting bugs and break mode detection. This fix was introduced after a bug where the mode was parsed as `'lint'` (with quotes) instead of `lint`, causing the script to reject valid modes.

---
For more details, see the comments in `/usr/lib/aurgen/` and `/usr/bin/aurgen`.

[↑ Back to top](#aurgen-aur-packaging-automation-script)
