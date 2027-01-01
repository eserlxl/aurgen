# AURGen Usage Guide

This document provides comprehensive usage information for AURGen, including all available modes, options, and workflows.

## Quick Start

```bash
# Options may come before or after the mode (examples put them first)
aurgen [options] <mode>

# Examples, each one independent of the others
aurgen local                    # Build and test locally
aurgen aur-push                 # Push a deployed clone to the AUR
aurgen aur-pull                 # Fast-forward a behind AUR clone from the AUR
aurgen aur-status               # Check AUR repository status
```

### Release to the AUR

Prepare the release, then deploy it. The `&&` runs the deploy only when generation
succeeded: a failed generation restores the previous `aur/` files, which can belong to an
older release or to the sibling package, and must not be published. A failed
[`--build-only`](#--build-only) build keeps the new files instead, which must not be published either.

```bash
aurgen aur &&                   # Prepare for AUR release
aurgen aur-deploy               # Deploy the freshly prepared aur/ to AUR
```

Or prepare and deploy in one run (a failed generation exits before the deploy):

```bash
aurgen --deploy aur             # Prepare for AUR release and deploy to AUR
```

### Deploying Reviewed Edits

To publish hand edits you reviewed in `aur/` after a successful generation, run the
deploy on its own. A regenerating `--deploy aur` would drop those edits.

```bash
aurgen aur-deploy               # Deploy aur/ to AUR, only after aur or git exited 0
```

When this deploy is refused because the clone is behind or has diverged from `origin`, do not
regenerate as the error suggests: recover as in
[Recovering a Refused Reviewed Deploy](#recovering-a-refused-reviewed-deploy).

## Modes

### Core Packaging Modes

#### `local`
Build and install the package from a local tarball for testing.

```bash
aurgen local
```

**What it does:**
- Creates a local tarball of the tracked files as they are in the working tree, so uncommitted edits to tracked files are included and untracked files are not (non-ASCII names included; a directory prefix does not rewrite symlink targets)
- Generates PKGBUILD and .SRCINFO
- Builds the package locally using `makepkg`
- When namcap is installed, checks the built package (not the `-debug` package makepkg adds to it) and stops the install on namcap `E:` findings
- Installs the package for testing, unless `--build-only` is passed or `AURGEN_CHROOT_DIR` is set: with the latter it builds in that clean chroot with `makechrootpkg -c -r` and installs nothing

**Use case:** Test your package locally before releasing

To catch undeclared build dependencies, set `AURGEN_CHROOT_DIR` to an existing
clean chroot. Install `devtools` (which provides `makechrootpkg` and `mkarchroot`),
then create the chroot once:

```bash
sudo pacman -S devtools
mkdir -p "$HOME/aurgen-chroot"
sudo mkarchroot "$HOME/aurgen-chroot/root" base-devel
AURGEN_CHROOT_DIR="$HOME/aurgen-chroot" aurgen local
```

With this variable non-empty, local mode requires its `root` directory and
`makechrootpkg` on PATH, then runs `makechrootpkg -c -r "$AURGEN_CHROOT_DIR"`.
A failed chroot build fails local mode. When namcap is available, the packages
listed by `makepkg --packagelist` are checked; this honors `PKGDEST`. `E:` findings fail local mode.
This path never installs the package on the host. Dry runs skip the build.
With the variable unset or empty, local mode builds and installs on the host
as usual, unless `--build-only` is passed.

#### `aur`
Update PKGBUILD for AUR upload; with `package.source: release` (the default), also prepare a release tarball and GPG signature.

```bash
aurgen aur
aurgen --json aur   # Machine-readable JSON release result on stdout
```

**What it does:**
- With `package.source: release`, creates a reproducible tarball from `v<pkgver>` or `<pkgver>` (tracked files, including non-ASCII names); if neither tag exists, warns and uses `HEAD` (`--push-tag` stops instead and pushes the tag before publishing; see [`--push-tag`](#--push-tag))
- With `package.source: release`, signs the tarball with GPG (dry runs create a dummy signature)
- With `package.source: release`, uploads tarball and signature to GitHub releases; a newly created GitHub release uses `--notes-file` / `AURGEN_RELEASE_NOTES_FILE` if set, else the matching `CHANGELOG.md` version section, and otherwise GitHub-generated notes. When the asset already exists on the release, prompts before overwriting (default: no; pass `--overwrite-assets` or set `AURGEN_OVERWRITE_ASSETS=1` to replace existing release assets without prompting). Reusing an existing release asset verifies the published tarball with `cmp`, verifies the signature with `gpg --verify`, and checks that its `VALIDSIG` signer matches the selected `GPG_KEY_ID` (and copies the published signature locally before `updpkgsums`). A failed tarball or signature upload stops the run. When `gh` is not logged in to github.com, the upload stops and names `gh auth login --hostname github.com`. Keeping an existing release does not check login
- For `package.source` archive and signed-tag, selects `v<pkgver>` when that local tag exists, else bare `<pkgver>` (defaulting to `v<pkgver>` when neither exists), and stops with a `git push origin <tag>` hint when the selected tag is not on GitHub yet. `AURGEN_PUSH_TAG=1` pushes the existing local tag to origin without `--force` and continues; a failed push stops the run, and a missing local tag keeps the hint. `--dry-run` skips that remote check
- With `package.source: signed-tag`, verifies the local tag's signature to fill `validpgpkeys`, including on `--dry-run`; the tag must exist locally (see [PKGBUILD generation](PKGBUILD-GENERATION.md))
- Reads the published version from `.SRCINFO` in the AUR clone of the configured package name. With no clone, queries the AUR RPC unless `--dry-run` is set. An unpublished package starts at `pkgrel=1`, regardless of local leftovers. If the RPC is unavailable or skipped for a dry run, falls back to local `aur/PKGBUILD`, and on a real run also to `aur/PKGBUILD.prev` (a dry run never counts its own earlier previews). Logs the chosen source
- Same published `pkgver` bumps `pkgrel` by one. When the AUR clone's PKGBUILD exists and the regenerated PKGBUILD matches that file once its first `pkgrel` line is the published value, the published `pkgrel` is kept and the run logs that the PKGBUILD is unchanged. If `install=` is set, that file must also exist and byte-match the copy beside the clone's PKGBUILD. A minor release such as `1.1` becomes `2`. A comment on a local fallback's `pkgrel` line is ignored. A new `pkgver` starts at `1`. Without a clone, an online run (`pkgrel` from the AUR RPC) still bumps `pkgrel`; offline or on a dry run the local fallback (`aur/PKGBUILD` or `aur/PKGBUILD.prev`) is compared the same way, so an unchanged one keeps its `pkgrel`. `AURGEN_BUMP_PKGREL=1` bumps it even for an unchanged PKGBUILD, for a rebuild after a dependency's soname change
- Updates PKGBUILD with correct checksums and URLs
- Generates .SRCINFO file

**Use case:** Prepare your package for AUR submission

#### `git`
Generate a PKGBUILD for the -git (VCS) AUR package.

```bash
aurgen git
```

**What it does:**
- Creates a PKGBUILD whose `pkgname` is `<name>-git`. Its `.SRCINFO` `pkgbase` is that name too, unless a hand-written `PKGBUILD.0` (no `aur/.PKGBUILD.0.stamp`) sets its own `pkgbase=`: Git mode keeps that line, so a release base such as `pkgbase=<name>` would make `aur-deploy` (and `--deploy git`) publish the VCS recipe into the release clone. Check the base before deploying, as in [Git-based Package](#git-based-package)
- Uses the git source (`package.git_branch` when set, else `origin/HEAD`, or the local branch when that ref is missing) instead of a release tarball. A `package.git_branch` that has no local `refs/remotes/origin/<branch>` gets one warning and is still written; nothing is fetched
- Keeps `build()`, `check()`, and `package()`, including when `source=` is one line
- Merges configured `provides` and `conflicts` with `<name>` instead of replacing them. `git` is added to `makedepends` unless `depends` or `makedepends` already has a `git` entry (`libgit2` and `git-lfs` do not count)
- Refuses a branch, owner, or repository name that is not safe to write into the source URL (every packaging mode refuses a GitHub owner that is not letters, digits and inner hyphens)
- Writes `b2sums=("SKIP")` and drops `validpgpkeys` and `sha256sums`
- Reads the published `pkgrel` from the AUR clone it deploys to, as `aur` does, and keeps the `pkgrel` of `PKGBUILD.0` when no clone publishes a version yet. What it reconciles, and when to compare the versions yourself, is in [Reviewing a Pulled VCS Release](#reviewing-a-pulled-vcs-release)
- Generates .SRCINFO for git packages

**Use case:** Create git-based AUR packages

`aurgen local`, `aurgen aur`, and `aurgen git` keep the previous `aur/PKGBUILD` and `aur/.SRCINFO` as `aur/PKGBUILD.prev` and `aur/.SRCINFO.prev`. Outside `--dry-run` (and when `AURGEN_KEEP_PREV` is not `1`), if generation fails before `.SRCINFO` is written, `aurgen` restores the pre-run `aur/PKGBUILD` and `aur/.SRCINFO` (or removes partial generated files when none existed beforehand) and deletes the tarball and signature that run created, never one that existed before; the older `aur/PKGBUILD.prev` and `aur/.SRCINFO.prev` and the earlier release tarballs and signatures that startup cleanup set aside (in `aur/.aurgen-recovery.*`) are put back too; once `.SRCINFO` is written, subsequent build, check, namcap, install, or `--deploy` failures leave the newly generated files in place (see [`--build-only`](#--build-only)). `aurgen clean` removes those `.prev` files. Before removing or replacing recipes and their backups, AURGen saves unrecognized or edited files under names such as `PKGBUILD.saved` and `SRCINFO.saved`. It prints each path and adds a number when needed. A run killed before that restore could finish (`SIGKILL`, out of memory, power loss) or whose restore failed leaves `aur/.aurgen-recovery.*` behind; [`aurgen recover`](#recover) puts those backups back.
If a restore fails, AURGen reports the recovery directory containing the remaining backups. A release blocked by a missing GitHub CLI can retain a separate archive and signature for manual upload.

### AUR Integration Modes

#### `aur-init`
Initialize a new AUR repository for package deployment.

```bash
aurgen aur-init
```

**What it does:**
- Uses the package in `aur/.SRCINFO` (its `pkgbase`: `<name>-git` after `aurgen git`, `<name>` after `aurgen aur`). With no `.SRCINFO` yet it uses the configured package name
- Refuses a name that is empty, contains `/`, or starts with `.`
- Clones `https://aur.archlinux.org/<name>.git` into the configured AUR directory and sets the push URL to `ssh://aur@aur.archlinux.org/<name>.git`
- Detects existing clones and colliding non-git paths at the destination; when confirmed outside `--dry-run`, temporarily stages the existing path aside and restores it if `git clone` fails (removing the backup only after the fresh clone succeeds)
- `--dry-run` prints the clone it would make and does not clone. A yes answer to reinitialize or replace does not move or delete the existing path in a dry run
- Ends with a `Next:` line on stdout naming the next command (preserving `-c <file>` when set): `aurgen aur-deploy` when both `aur/PKGBUILD` and `aur/.SRCINFO` exist, else `aurgen aur` to generate them first, also after skipping an existing clone; `aurgen aur-init` after `--dry-run`. A refused collision or a failed clone prints no `Next:` line

**Requirements:**
- Git must be installed
- An AUR SSH key is required to push. The clone uses https and does not need the key

**Use case:** First-time setup of AUR repository

#### `aur-deploy`
Deploy your package to AUR.

```bash
aurgen aur-deploy
```

**What it does:**
- Ensures PKGBUILD and .SRCINFO exist (run `aurgen aur` or `aurgen git` first)
- Regenerates .SRCINFO from the PKGBUILD before copying, so a hand-edited PKGBUILD is published with matching metadata. A dry run leaves the files in `aur/` unchanged
- Deploys the package named by `aur/.SRCINFO` `pkgbase` (else `pkgname`)
- Checks if AUR repository exists (initializes if missing)
- Copies PKGBUILD, .SRCINFO, and, when `install=` names a file in `aur/`, that install file, then each file in `aur/` that `aur_integration.extra_files` or `package.local_sources` lists (a missing one stops the deploy, `--dry-run` included; a name dropped from the list stays in the clone unless `aur_integration.prune_extra_files: true`, which removes it with `git rm` in the same commit; a dropped root `*.install` file that `.SRCINFO` does not name as `install=`, `changelog=` or a local `source=` entry is still deleted with `git rm` even when `prune_extra_files` is `false`)
- Commits with the configured message (`{version}` is `[epoch:]pkgver-pkgrel` from `.SRCINFO`, with `epoch:` only when the package sets one)
- Refuses a `pkgrel` lower than the one `origin`'s `master` publishes for the same `epoch` and `pkgver`, naming both versions. Raise `pkgrel` in `aur/PKGBUILD` and rerun `aurgen [-c <file>] aur-deploy`, as in [Reviewing a Pulled VCS Release](#reviewing-a-pulled-vcs-release); `aur` and `git` read the published `pkgrel` from the clone, so a generated recipe meets this only after a hand edit, a stale clone, or a `--build-only` rebuild
- When `auto_push` is true (the generated default), pushes the validated commit by its id with `git push origin <commit>:refs/heads/master`. A commit made in the clone after validation is not published
- When `auto_push` is false, the commit stays in the local clone. `aurgen aur-push` performs the push
- If that commit has nothing new and an earlier commit was never pushed, pushes that commit instead
- When the push fails, the commit stays in the clone. The error names the clone and the retry, `aurgen aur-push --package <name>`. It also names the rollback preview `aurgen aur-deploy --rollback --dry-run --package <name>` before the real rollback, and says what the real rollback discards (every unpushed commit, uncommitted changes and untracked files). The error keeps `-c <file>` when the run used it. A clone without a valid upstream tracking branch is reported as one the rollback cannot rewind. `--package` is used only for the configured package or its `-git` sibling; for any other package base, the error says `aur/.SRCINFO` must still name the failed clone
- Refuses a clone with uncommitted changes to tracked files (`... before deploying`). Commit or discard them in the clone, then rerun the same deploy (`aurgen [-c <file>] aur-deploy`, `aurgen [-c <file>] --deploy aur` or `aurgen [-c <file>] --deploy git`), not `aur-push`: a push publishes the hand edit and any commit `auto_push: false` left for review, but not the new release
- After a successful push, prints the version the AUR website reports (`AUR web: ...`). A package the index has not listed yet says the index can lag a few minutes. A numeric `OutOfDate` appends ` (flagged out of date since YYYY-MM-DD)`; a null `Maintainer` appends ` (orphaned)`

**Requirements:**
- PKGBUILD and .SRCINFO must exist (run `aurgen aur` first)
- Git must be installed
- SSH access to AUR (if auto-push is enabled)

**Use case:** Deploy your package to AUR after preparation

#### `aur-push`
Push commits that are already in a deployed AUR clone.

```bash
aurgen aur-push
```

**What it does:**
- Loads the AUR integration configuration the same way `aur-deploy` does
- Uses the package in `aur/.SRCINFO` (`pkgbase`, else `pkgname`), or the sibling clone `--package` names
- Exits non-zero when that clone does not exist
- Counts commits ahead of `origin/master` (always `origin`'s `master`, whatever the local branch tracks, since the push always goes to `refs/heads/master` on `origin`); a clone with a local `HEAD` and no `origin/master` counts as ahead
- Exits 0 without pushing when nothing is ahead
- Refuses a clone with uncommitted changes to tracked files and prints the retry, `aurgen [-c <file>] aur-push [--package <name>]`, keeping the `-c <file>` and `--package <name>` of the refused run, so the retry acts on the same clone
- With `--dry-run`, prints how many commits it would push and pushes nothing
- Otherwise validates when `validate_before_push` is true, applies the configured SSH key, and pushes the validated commit by its id with `git push origin <commit>:refs/heads/master`
- With `aur_integration.keywords` set, runs `ssh aur@aur.archlinux.org set-keywords <pkgbase> <words...>` after the push. With nothing to push it does so only when the AUR RPC lists the package with different keywords; `--dry-run` prints `would set AUR keywords: ...` instead. A failed call is a warning and does not change the exit status

**Requirements:**
- Git must be installed
- A local AUR clone from `aurgen aur-init` or `aurgen aur-deploy`
- SSH access to the AUR

**Use case:** Push after `auto_push: false`, or from a machine that holds the AUR SSH key

#### `aur-pull`
Fast-forward a local AUR clone to the AUR's `master` after a co-maintainer or another workstation pushed to it.

```bash
aurgen aur-pull
aurgen --dry-run aur-pull
aurgen --package demopkg-git aur-pull
```

**What it does:**
- Uses the package in `aur/.SRCINFO` (`pkgbase`, else `pkgname`), or the sibling clone `--package` names, under the same per-package clone lock as `aur-deploy` and `aur-push`
- Refuses, without changing the clone, a missing or symlinked clone, a leftover `index.lock`, a rebase, `git am`, merge, cherry-pick or revert in progress (naming its `--abort` and `--continue`), uncommitted changes to tracked files and a detached `HEAD`
- Fetches `origin`'s `master` with the configured `ssh_key` and fast-forwards `HEAD` with `git merge --ff-only`; an unborn branch takes `origin`'s `master` as it is
- Exits 0 without changing anything when the clone is up to date or only ahead (it then names `aurgen aur-push`), or when `origin` has no `master` yet
- Exits non-zero for a clone that has diverged from `origin` (unpushed commits on a base `origin` has moved past), naming `aurgen aur-deploy --rollback`
- With `--dry-run`, queries `origin` with `git ls-remote` and changes no refs, `FETCH_HEAD` or index. A tip the clone already holds is counted; one it has not fetched yet is previewed as a fast-forward when the last fetched `origin/master` contains `HEAD`, and otherwise exits non-zero, since only the real run can fetch the history and tell a fast-forward from a divergence
- [`--pull`](#--pull) runs the same pull as the first step of `aur` or `git`, so `aurgen --pull --deploy aur` pulls, regenerates and deploys in one command (`aurgen --pull --deploy git` for a `-git` package, as in [Reviewing a Pulled VCS Release](#reviewing-a-pulled-vcs-release)), but only on the configured package's clone (`<name>` or `<name>-git`). For a hand-written `PKGBUILD.0` whose `pkgbase` differs, check that `aur/.SRCINFO` names that base (`grep -Fx 'pkgbase = <package>' aur/.SRCINFO`), preview with `aurgen [-c <file>] --dry-run aur-pull`, run `aurgen [-c <file>] aur-pull` only when the preview names `<aur_repo_dir>/<package>`, then regenerate with `aurgen [-c <file>] --deploy aur` without `--pull` (for a VCS recipe `aurgen [-c <file>] git`, which reads the `pkgrel` the same way, then `aurgen [-c <file>] aur-deploy`). Keep the refused run's `-c <file>` on every command: without it the preview, the pull and the deploy use the default configuration's `aur_repo_dir` and settings, and act on another clone

**Requirements:**
- Git must be installed
- A local AUR clone from `aurgen aur-init` or `aurgen aur-deploy`
- SSH access to the AUR

**Use case:** Bring the clone up to date after `aur-deploy`, `aur-push` or `aur-status` reports it behind origin, instead of running `git pull` past aurgen's lock and SSH key

#### `aur-status`
Check the status of your AUR repository.

```bash
aurgen aur-status
aurgen --diff aur-status   # Show unified diffs against the local AUR clone
aurgen --json aur-status   # Machine-readable JSON status on stdout
```

**What it does:**
- Uses the package in `aur/.SRCINFO` (`pkgbase`, so the `-git` package after `aurgen git`)
- Displays repository existence status
- Shows git working directory status, with modified paths indented
- Reports remote branch status
- Shows current AUR integration configuration
- Prints `Version: AUR <pkgver>-<pkgrel>, generated <pkgver>-<pkgrel> (up to date)` or `(deploy pending)` when both `.SRCINFO` files have those fields. With equal versions it also compares `.SRCINFO`, the `install=` scriptlet and the `PKGBUILD`, and prints `(deploy pending; ...)` naming the first one that differs, for example `(deploy pending; PKGBUILD differs)`. A file listed in `aur_integration.extra_files` or `package.local_sources` that differs from the clone or is missing prints `(deploy pending; extra file <name> differs or is missing)` whatever the versions. With `aur_integration.prune_extra_files: true`, a tracked clone file that deploy would prune prints `(deploy pending; dropped extra file <name> will be deleted)`, and `Prune Extra Files:` shows the setting
- Prints `AUR web:` from the AUR RPC even when there is no local clone (`not published` or `unavailable`; omitted without `curl` and `jq`). A numeric `OutOfDate` appends ` (flagged out of date since YYYY-MM-DD)`; a null `Maintainer` appends ` (orphaned)`
- With `package.source: release` (the default), when `aur/.SRCINFO` provides `pkgver` and `remote.origin.url` points to GitHub, probes the release tag named in the `/releases/download/<tag>/` URL of the `.SRCINFO` source (falling back to the local `v<pkgver>` or `<pkgver>` tag when no such URL exists) for `<pkgname>-<pkgver>.tar.gz` and its `.sig`/`.asc` signature via `gh release view` / `curl -I` and prints `GitHub release: <tag> (tarball: <state>, signature: <state>)` (and `"github_release"` in `--json`, with `"present"`, `"missing"`, or `"unknown"` when offline) without changing exit codes
- Prints `Index lock:` when the clone has a leftover `.git/index.lock` and `Push URL:` when its push URL is the anonymous `https://` URL (`"index_lock"` and `"https_push_url"` in `--json`); neither changes the exit code
- Prints `Operation: <op> in progress; run git -C <path> <op> --abort ...` when a rebase, `git am`, merge, cherry-pick or revert stopped in the clone (`"git_operation"` in `--json`, otherwise `null`); it does not change the exit code. `aur-deploy --rollback` cannot end a rebase or `git am`; for a merge, cherry-pick or revert on the branch it clears the operation but also discards unpushed commits
- Exits 0 when the clone matches the generated files or when no clone exists (a clone that is only behind its upstream also exits 0 and prints a `Behind:` line; if diverged with unpushed commits, it prints a diverged `Behind:` line naming `aurgen aur-deploy --rollback` and exits 3), and exits 3 when a deploy is pending, a newer project version is not packaged yet (a `Release:` line; `release_pending` in `--json`), or the clone has commits ahead of `origin/master` (the commits `aur-push` would publish, whatever the local branch tracks; `@{u}` is used only when `origin/master` has not been fetched; a first commit to an empty AUR repo counts as ahead)

**Use case:** Check the health of your AUR repository

### Utility Modes

#### `doctor`
Inspect required/optional tools, Git repository and GitHub `origin`, detected package metadata, configuration validity, GPG signing key readiness, and local AUR clone state without mutating the repository or creating `aur/`.

```bash
aurgen doctor
aurgen --json doctor                   # Machine-readable JSON readiness report on stdout
aurgen --online doctor   # Also probe GitHub and AUR SSH authentication (same as AURGEN_DOCTOR_ONLINE=1)
```

**What it does:**
- Reports `[PASS]`, `[WARN]`, `[FAIL]`, and `[INFO]` diagnostics with `pacman -S` and workflow remediation hints (or structured JSON with `--json`)
- Detects unimported or incomplete `aur/PKGBUILD` (missing `aur/.SRCINFO`), missing `VERSION`/`LICENSE`/build manifests, and invalid `-c/--config` or `aur/aurgen.install.yaml` settings
- Inspects the local AUR clone path for missing initialization, colliding non-git paths, broken `.git` repositories, a leftover `index.lock` and an anonymous `https://` push URL (both `[FAIL]`, since `aur-deploy` and `aur-push` refuse them), a rebase or merge stopped on a conflict (`[WARN] AUR clone operation`, with a `git <op> --abort` or `--continue` hint; the rollback hint stays for a merge, cherry-pick or revert, which its reset clears with the unpushed commits, and is dropped for a rebase or `git am`), dirty working trees, and unpushed commits with `aur-init`, `aur-push`, and `aur-deploy --rollback` recovery hints
- Reports backups an interrupted run left behind as `[WARN] Leftover backups`: each `aur/.aurgen-recovery.*` directory (the pre-run `PKGBUILD`/`.SRCINFO`, `prev/` copies and earlier release tarballs and signatures under `assets/`) and each `.aur-init-backup.*` directory beside the AUR clones (an old clone moved aside by `aur-init`). `aurgen clean` never removes them; `aurgen recover` restores a single `aur/.aurgen-recovery.*` directory (or compare and restore the files by hand, then delete the directory). While another run holds `aur/.aurgen.lock`, its recovery directory is reported as `[INFO]` instead. `.aurgen-upload.*` manual-upload directories are not reported
- With `package.source: archive` or `signed-tag`, checks the local version tag those sources build from: a missing `v<pkgver>` tag is a warning with the `git tag` command to run, and an unsigned tag under `signed-tag` is a failure
- Fails when `check()` in `PKGBUILD.0` runs a `make` target that the release's Makefile does not define (the same check `aur` applies; a target an included makefile may define is a warning), and fails a `VERSION` or tag that is not a valid `pkgver`
- Reports `Build system: none (no-build project)` only when `PKGBUILD.0` generation agrees: compiled C, C++, Rust, Go or Vala sources without a build system are `unknown`, since they get placeholder build steps
- Warns when the `VERSION` file names a newer version than the latest version tag (the tag wins, so the new version would not be packaged) and gives the `git tag` command
- When nothing fails, ends with a `Next:` line (and `"next"` in `--json`) naming the next command: `aurgen config import` when `aur/PKGBUILD` exists and the config is missing or has no `package:` section, `aurgen config init` when neither config nor `aur/PKGBUILD` exists, else `aurgen -d local` (preserving `-c <file>` when set)
- With `--online` and `package.source: archive` or `signed-tag`, also checks that the release tag is on `origin` (the AUR build downloads it from there) and hints `git push origin <tag>` when it is not. When `GH_USER` overrides the origin owner, the check and the hint use `GH_USER`'s repository instead, as `aur` does; a hand-written `PKGBUILD.0` (no `.PKGBUILD.0.stamp`) whose `source=` does not name that repository is never regenerated and keeps `origin`
- Stays offline by default; with `--online` (or `AURGEN_DOCTOR_ONLINE=1`), also checks `GitHub auth` via `gh auth status --hostname github.com` (when `gh` is installed) and `AUR SSH auth` via `aur_probe_ssh` (`AUR_SSH_PROBE`: `ok`, `denied`, `hostkey`, `unreachable`) with remediation hints in both text and `--json` reports. When `denied` and `aur_integration.ssh_key` resolves to a file with a `<key>.pub` beside it, the hint (and the matching `aur-init` warning) names `<key>.pub` as the public key to add and `ssh-add <key>`; otherwise it keeps the generic text
- With `--online`, also reports who owns the AUR package name in an `AUR package` check, before `aurgen aur` creates a GitHub release that could not be published: it reads the `Maintainer` from the AUR RPC (`https://aur.archlinux.org/rpc/v5/info/<name>`, needs `curl` and `jq`) and the bases your account maintains from `ssh aur@aur.archlinux.org list-repos` (same ssh options and key as the `help` probe). `[PASS]` when the name is in `list-repos`; `[INFO] not published yet; the first push creates it` when the RPC has no result; `[WARN] ... [<repo>] already has a package with that name; the AUR refuses such a push` instead, with a hint to set another `package.name`, when the RPC has no result but the local pacman sync database of `core`, `extra` or `multilib` lists a package with exactly that name (read with `pacman -Sl <repo>`, no network or root; third-party repositories are not consulted, and without `pacman` or a readable database the `[INFO]` line stays); `[WARN] orphaned` with the hint `ssh aur@aur.archlinux.org adopt <name>`; `[WARN] maintained by <name>; a push is refused unless you are a co-maintainer` when another account maintains it (`list-repos` lists only packages you maintain, so a co-maintainer sees this warning too); `[INFO] skipped (...)` when `curl` or `jq` is missing, the RPC fails, the package name is invalid, or `AUR SSH auth` is not `ok` (then naming the maintainer the RPC returned). It never reports `[FAIL]`, so it does not change the exit code
- With `aur_integration.ssh_key` set, an `AUR SSH key` check is `[PASS]` naming the resolved file, or `[WARN]` when the file does not exist (pushes fall back to `~/.ssh/config`), with a hint to create it with `ssh-keygen -t ed25519 -f <path>` and add `<path>.pub` at https://aur.archlinux.org/account, or to remove `aur_integration.ssh_key`. Without the key, the check is not shown
- With `aur_integration.extra_files` or `package.local_sources` set, checks each listed file the way `aur-deploy` resolves it, so a file deploy would refuse is caught before `aurgen aur` publishes a release: an `AUR extra files` check is `[PASS]` listing the names, or one `[FAIL]` per unresolvable file (missing from `aur/`, or resolving outside the project) with a hint to add it or drop it from the list. Without the key, or when the configuration is invalid (reported once under `Configuration`), the check is not shown
- Exits 0 when blocking prerequisites pass (even with optional warnings) and 1 when any `[FAIL]` check is reported

**Use case:** Verify host and repository readiness before generating or deploying packages

#### `clean`
Remove all generated files and directories in the output folder.

```bash
aurgen clean
```

**What it does:**
- Removes generated `aur/PKGBUILD`, `aur/PKGBUILD.git`, `aur/.SRCINFO`, `aur/PKGBUILD.prev`, `aur/.SRCINFO.prev`, tarballs, signatures, built packages, and `aur/golden/PKGBUILD.*.golden`
- Removes the lint reports under `aur/lint/` (`*.shellcheck.txt`, `*.bashn.txt`) and the directories they leave empty. Other files there stay, and a tree there that holds a repository or backup is left whole
- Removes the same generated files under `aur/dry-run/`, then the directory when nothing else is left in it
- Removes `aur/<pkgname>-*` build directories
- Leaves `PKGBUILD.0`, `PKGBUILD.HEADER`, `aurgen.install.yaml`, and `*.install` in place in `aur/`; under `aur/dry-run/` it removes them too, with `PKGBUILD.0.bak`, `.PKGBUILD.0.stamp` and `aurgen.install.yaml.example`. The dry-run copies of `package.local_sources` files are removed from `aur/dry-run/`; the files in `aur/` stay
- Treats `aur/PKGBUILD` as a hand-written recipe aurgen has not imported when the configuration (`aur/aurgen.install.yaml`, or the `-c` file) has no `package:` section and neither `aur/PKGBUILD.0` nor `aur/.PKGBUILD.0.stamp` exists. With no configuration file it always keeps such a recipe. Beside a configuration it keeps it only when Git cannot restore it: `aur/PKGBUILD`, or `aur/.SRCINFO` when present, is untracked, differs from the committed version, or lies outside a Git work tree. A kept recipe leaves `aur/PKGBUILD`, `aur/PKGBUILD.git`, `aur/.SRCINFO`, their `.prev` copies and their link targets in place. Clean names `aurgen config import` and still removes the other generated files. A recipe Git can restore unchanged (a fresh clone of a project that commits its generated recipe) is removed
- Has no dry run: `aurgen --dry-run clean` (or `DRY_RUN=1`) stops with an error and deletes nothing

If a packaging run or dry run holds its output lock, `clean` exits before deleting generated files. Retry after that run finishes.

**Use case:** Clean up after testing or before a fresh build

#### `recover`
Put back the backups an interrupted `local`, `aur` or `git` run left in `aur/.aurgen-recovery.*`.

```bash
aurgen --dry-run recover   # List what would be restored; changes nothing
aurgen recover
```

**What it does:**
- Every non-dry `local`, `aur` or `git` run first moves the pre-run `aur/PKGBUILD`, `aur/.SRCINFO`, their `.prev` copies, the earlier release tarballs and signatures, and any replaced `.install` hook into a new `aur/.aurgen-recovery.*` directory. A run that fails while generating the packaging files or their metadata restores them on exit; a later build, check or namcap failure (`local`, or `aur` and `git` with [`--build-only`](#--build-only)) keeps the newly generated `PKGBUILD` and `.SRCINFO` and drops the backup. A run killed before that cleanup (`SIGKILL`, out of memory, power loss), or whose restore failed, leaves the directory behind, and `aurgen doctor` reports it as `[WARN] Leftover backups`
- Restores `PKGBUILD`, `.SRCINFO`, `prev/PKGBUILD.prev` and `prev/.SRCINFO.prev` into `aur/` (each through a fresh file, so a link at the destination is replaced, not written through), and moves the tarballs, signatures and hooks under `assets/` back into `aur/`. Files the backup does not hold are left as they are
- Before it replaces a file in `aur/` that differs from the backup (a newer `PKGBUILD` from a later run or a manual repair, or the partial output of the killed run), it copies that file, a link kept as a link, into a new `aur/.aurgen-recover-saved.*` directory and names it at the end. Files equal to the backup are not copied. Compare the saved files with `aur/`, keep the ones you need, then remove the directory
- When it restores a `*.install` hook and `aur/.PKGBUILD.0.stamp` exists, empties the stamp so the next run regenerates `PKGBUILD.0`
- Removes the recovery directory once every file is restored. If a restore fails, it keeps the backups it could not put back, exits 1, and a later `aurgen recover` retries only those
- Takes `aur/.aurgen.lock` and refuses (exit 1) while another run holds it, since that run's recovery directory is still in use
- Refuses (exit 1) when there is more than one recovery directory, listing each with its files: keep the one to restore and move the others out of `aur/`. Also refuses a symlinked `aur/`, and a backup whose `PKGBUILD`, `.SRCINFO`, `prev/` or `assets/`, or a file in `prev/`, is a symlink, so it never copies a file from outside the backup into `aur/`. A symlinked `aur/.aurgen-recovery.*` itself is skipped with a warning
- Exits 0 without changing anything when there is no `aur/` or no recovery directory; it never creates `aur/`, `aur/.gitignore` or `PKGBUILD.0`
- With `--dry-run`, prints each planned restore and each file it would save first, and creates nothing: not the lock file, and no `run.*` log directory under the state directory unless `AURGEN_LOG` or `AURGEN_ERROR_LOG` names one (it prunes none either)

The backup normally holds the state from before the interrupted run started. If there was no complete recipe and metadata pair, `git --build-only` keeps the pair it generated before starting makepkg. A recovery directory holding both files blocks the next packaging run until you recover or move it aside. If the interrupted run had already finished its work when it was killed, recover rolls those files back, keeping the newer ones in `aur/.aurgen-recover-saved.*`; check the `--dry-run` list first.

**Use case:** Restore `aur/` after a packaging run was killed

#### `test`
Dry-run the local, aur and git modes, then check that invalid arguments are rejected. The bash test suite is a separate command: `bash tests/run.sh`.

```bash
aurgen test
aurgen --json test   # Machine-readable JSON test summary on stdout
```

**What it does:**
- Dry-runs local, aur, and git, then checks that invalid arguments are rejected
- Child dry runs write generated files to `aur/dry-run/`; `AURGEN_KEEP_PREV=1` preserves test logs and skips creating `PKGBUILD.prev`
- Saves each child's combined output under `aur/test/` and appends it to the run's output log
- Compares each generated PKGBUILD with `aur/golden/PKGBUILD.<mode>.golden` when that file exists
- When namcap is installed, namcap E: findings fail the run and W: findings are shown

**Use case:** Validate your setup and configuration

#### `lint`
Check Bash scripts within `--maxdepth` (default 5), excluding `aur/`, `Backups/`, and Git-ignored files in Git work trees.

```bash
aurgen lint
aurgen --json lint   # Machine-readable JSON lint summary on stdout
```

**What it does:**
- Runs shellcheck on the selected scripts when installed, and on the install scriptlet `package.install` names (else the one `aur/PKGBUILD.0`, then `aur/dry-run/PKGBUILD.0`, names) (as bash). Sourced files are not followed; a project that wants that adds `external-sources=true` to a `.shellcheckrc`
- Validates the selected scripts' syntax with `bash -n`
- Writes each script's reports under `aur/lint/`, mirroring its path in the project (`<path>.shellcheck.txt`, `<path>.bashn.txt`). A run first clears only the reports earlier runs left there; other files stay
- Exits 1 without writing reports when `aur/lint` is a symlink or not a directory, holds a symlink, or holds a repository or backup (a tree clean also keeps). Move it away, then rerun `aurgen lint`
- Reports code quality issues and suggestions (or structured per-file JSON with `--json`)

**Use case:** Ensure code quality and catch potential issues

#### `golden`
Regenerate the golden PKGBUILD files for test comparison.

```bash
aurgen golden
```

**What it does:**
- Regenerates reference PKGBUILD files in `aur/golden`
- Reports each one as `Created`, `Unchanged`, or `Changed` followed by a unified diff of the old and new golden
- Collects stdout and stderr from every child in the run's output and error logs, including children that fail
- Ensures test accuracy

**Use case:** Update test fixtures after changes

#### `config`
Manage AURGen configuration for directory copying behavior.

```bash
aurgen config <action>
```

Actions (short forms in parentheses):
- `init`: write a project-tailored starter `aurgen.install.yaml` from detected repository settings (or import `aur/PKGBUILD` automatically if already present)
- `generate` (`gen`, `g`): write a default `aurgen.install.yaml`
- `edit` (`e`): open it in `$EDITOR`, falling back to nano, then vim, then vi; generates it first when missing, restores the pre-edit state if the editor exits non-zero, validates modified edits, and saves a recovery backup under `${XDG_STATE_HOME:-$HOME/.local/state}/aurgen` if validation fails (with an interactive restore prompt)
- `show` (`s`, `list`, `l`): print it; `show effective` prints the settings after defaults are applied (supports `--json` for structured output)
- `detect`: print detected package metadata, dependencies, the dependency names no package mapping covers (`unmapped`), systemd units, copy rules, and `aur/PKGBUILD` import state without creating `aur/` (supports `--json` for structured output)
- With `--dry-run`, only `show`, `validate` and `detect` run; `generate`, `edit`, `reset`, `import` and `init` write `aur/aurgen.install.yaml` and stop with an error instead (use `config detect` to preview)
- `validate` (`v`): check syntax, copy rules, `package` metadata (`name`, `source`, `git_branch`, `keep`, `install`, `install_vars`, `build_vars`, `gpg_key`, package names with an optional version constraint in `depends`, `makedepends`, `checkdepends`, `provides` and `conflicts` (plus `!name` drops in `depends` and `makedepends`), `cmake_args`, `meson_args`), and `aur_integration` settings
- `reset` (`r`): write the default again only when the existing file is tracked and clean in a Git work tree; otherwise, commit the file or delete it by hand first. No `.bak` copy is created; after resetting an existing file, reset prints a `Restore the previous version with: git checkout -- <path>` line naming the file it reset, so run that command to restore the committed version. For the default configuration this is `git checkout -- aur/aurgen.install.yaml`; for a configuration selected with `-c <file>` or `AURGEN_CONFIG_FILE`, restore that file instead (quote a path containing spaces, for example `git checkout -- 'aur/alt config.yaml'`), because checking out the default path would leave the selected file reset and discard unrelated unstaged edits in `aur/aurgen.install.yaml`. When the file is missing, reset generates it and prints no restore command, since there is no previous version; delete the generated file to undo it.
- `import` (`i`) `[PKGBUILD]`: derive it from an existing PKGBUILD (default `aur/PKGBUILD`), whose `package()` must run `make install` (see [Import from a PKGBUILD](PKGBUILD-GENERATION.md#import-from-a-pkgbuild))
- `help` (`h`): print the action list
- After `init` or `import` writes the configuration, it ends with a `Next: aurgen -d local` line on stdout naming the next first-run step (preserving `-c <file>` when set; omitted with `--json`). A refused or failed write prints no `Next:` line

`aurgen config` with no action prints an error.

**What it does:**
- Manages `aurgen.install.yaml` configuration
- Handles directory copying rules
- Configures package installation behavior

**Use case:** Customize package installation behavior

## Options

### Global Options

Options may come before or after the mode (examples put them first).

```bash
aurgen [OPTIONS] <mode>
```

#### `-n, --no-color`
Disable colored output.

```bash
aurgen --no-color aur
```

#### `-a, --ascii-armor`
Use ASCII-armored GPG signatures (.asc).

```bash
aurgen --ascii-armor aur
```

#### `-c, --config FILE`
Use an alternate YAML configuration file instead of `aur/aurgen.install.yaml` (overrides the `AURGEN_CONFIG_FILE` environment variable). Relative paths are resolved against the caller's working directory.

```bash
aurgen -c /path/to/custom.yaml config validate
AURGEN_CONFIG_FILE=ci/aurgen.install.yaml aurgen --dry-run local
```

#### `-d, --dry-run`
Dry run: write PKGBUILD, .SRCINFO, tarballs and signatures under `aur/dry-run/` (no package is built) and leave the published files in `aur/` unchanged. Checksums are `b2sums=('SKIP')` instead of `updpkgsums` (one `SKIP` per `source=` entry when `package.local_sources` adds files, which are copied beside the dry-run PKGBUILD). `aur-init` does not clone or delete.

What a dry run leaves alone:
- Nothing remote changes: no tag push (even with `--push-tag` or `AURGEN_PUSH_TAG=1`), no GitHub release or asset upload, no AUR clone, commit or push.
- No package is built or installed.
- The published `aur/PKGBUILD`, `aur/.SRCINFO`, `aur/PKGBUILD.0`, `aur/aurgen.install.yaml` and the project's `.gitattributes` are not touched.

What it still writes:
- Preview files under `aur/dry-run/`. On a first run with an `aur/PKGBUILD` and no config, the import goes to `aur/dry-run/aurgen.install.yaml` instead of `aur/aurgen.install.yaml`.
- `aur/` and `aur/.gitignore`, created at startup if missing. This is general startup behavior for every mode except `aur-status`, `doctor`, `recover`, the read-only `config` actions, and a writing `config` action whose `-c` / `AURGEN_CONFIG_FILE` points outside `aur/`; it is not something only a dry run does.
- By default, each run except `doctor` and `--dry-run recover` keeps `aurgen.log` and `aurgen-error.log` in its own `run.*` directory under `${XDG_STATE_HOME:-$HOME/.local/state}/aurgen`. When either log uses a default destination, AURGen prints both paths on stderr at startup. Those paths remain readable after later runs for 30 days: a run that allocates a new `run.*` directory removes `run.*` directories there that are older than that. Symlinks and the `*.recovery.*` backups in the same directory are never removed.

`clean`, `golden` and the config actions that write (`generate`, `edit`, `reset`, `import`, `init`) have no dry run: with `--dry-run` or `DRY_RUN=1` they stop with an error and exit 1.

```bash
aurgen --dry-run aur
```

#### `--build-only`
Build and check the final PKGBUILD in `local`, `aur`, or `git` mode without
installing the candidate package or deploying to AUR. In `aur` mode,
`package.source` must be `archive` or `signed-tag`: `release` (also the default)
is refused before creating, signing, or uploading a release tarball.
Runs `makepkg -sf`, which may install missing build dependencies, then checks the
listed packages with namcap when it is available. Namcap `E:` findings fail the
run. Without namcap, only the build runs. Other modes and combinations with
`--deploy` reject this option.
`AURGEN_CHROOT_DIR` still takes priority, and `--dry-run` still skips the build.

A failure while generating the `PKGBUILD` or `.SRCINFO` restores the pre-run files. A failed
build, `check()` or namcap check does not: `aur/` then holds the newly generated `PKGBUILD` and
`.SRCINFO` pair that failed, not the previous recipe. Do not deploy that pair; run `aur-deploy`
only after the run exited `0`. In `git` mode `.SRCINFO` is generated again after a successful
build; if that fails, the pre-run pair is restored when both files existed, otherwise the newly
generated pair stays.

```bash
aurgen --build-only local
aurgen --build-only aur  # package.source: archive or signed-tag
aurgen --build-only git
```

#### `--nocheck`
Skip the PKGBUILD `check()` function by forwarding `--nocheck` to `makepkg` (or after `--` to `makechrootpkg` when `AURGEN_CHROOT_DIR` is set). Only valid with `local`, `aur`/`git` combined with `--build-only`, or with `--verify-build`.

```bash
aurgen --nocheck local
aurgen --build-only --nocheck git
aurgen --verify-build --nocheck aur-deploy
```

#### `--verify-build`
Before `aur-deploy` (or `aur`/`git` with `--deploy`) copies anything into the AUR
clone, copy exactly the files it would commit (`PKGBUILD`, `.SRCINFO`, the install
scriptlet and `extra_files`) into a scratch directory under `TMPDIR`, build them
there with `makepkg -sf` (or `makechrootpkg -c -r` when `AURGEN_CHROOT_DIR` is set),
and check every built package with namcap. A failed build or a namcap `E:` finding
stops the deploy with the clone unchanged and no commit. Sources are fetched into
and reused from `SRCDEST` (`aur/` unless set); the built packages and the build
tree (`BUILDDIR`) stay in the scratch directory, which is removed afterwards, so no
`.pkg.tar.*` reaches `aur/` or the clone and the trees an earlier build left in
your own `BUILDDIR` are kept. `--nocheck` and `AURGEN_MAKEPKG_FLAGS` apply to this build, with the
same refusals as `--build-only`. namcap must be installed. `--dry-run` only reports
that the build would run. Other modes, `--rollback` and `--build-only` refuse it
before anything runs. Without the flag, deploys build nothing.

```bash
aurgen --verify-build aur-deploy
aurgen --deploy --verify-build git
```

#### `--no-wait`
Skip post-upload wait for asset availability (for CI/advanced users).

```bash
aurgen --no-wait aur
```

#### `--overwrite-assets`
Overwrite existing GitHub release tarball and signature assets without prompting (`aur` mode only; equivalent to `AURGEN_OVERWRITE_ASSETS=1`). Refused with other modes. On `--dry-run`, reports that existing release assets would be overwritten and uploaded without prompting while mutating nothing.

```bash
aurgen --overwrite-assets --no-wait aur
AURGEN_OVERWRITE_ASSETS=1 AURGEN_NON_INTERACTIVE=1 aurgen --no-wait aur
```

#### `--push-tag`
Push the local release tag (`v<pkgver>`, or bare `<pkgver>` when only that tag exists) to GitHub before publishing, so the release keeps the local tag object (annotation and GPG tag signature) instead of a lightweight tag that `gh release create --target` would create (`aur` mode only; refused with other modes before `aur/` is created). The push never uses `--force`: a remote tag on another commit stops the run. With `package.source: release` a missing local tag stops the run before the tarball is made (instead of falling back to `HEAD`), and the push runs after `gh` login and the recipe check pass, just before the release is created or its assets are uploaded; when release assets already exist and are reused, `--push-tag` still checks the remote tag and pushes it if missing. With `archive` and `signed-tag` it acts like `AURGEN_PUSH_TAG=1` and also requires the local tag. On `--dry-run`, checks that the local tag points to a commit and logs `(dry run) Would push tag <tag> to <remote>` without contacting the remote.

```bash
aurgen --push-tag aur
aurgen --push-tag --dry-run aur
```

#### `--deploy`
After a successful `aur` or `git` run, deploys the generated PKGBUILD and `.SRCINFO` to the AUR. With `--json`, the run prints one document: the mode's fields plus a nested `deploy` object (see [`--json`](#--json)). It deploys to the clone the generated `pkgbase` names: with a hand-written `PKGBUILD.0` that sets `pkgbase=`, `--deploy git` would publish the VCS recipe under that base, so run `aurgen git`, check the base and deploy as in [Git-based Package](#git-based-package) instead.

```bash
aurgen --deploy git
aurgen --json --deploy git
```

#### `--rollback`
Inspect and revert unpushed local commits and uncommitted/untracked working tree changes in the local AUR clone back to its tracked upstream (`@{u}`), without rewriting pushed upstream history (`aur-deploy` mode only). Refuses to rewind commit history when no valid `@{u}` tracking ref exists; combine with `--dry-run` to preview what would be reverted.

Keep the `-c <file>` of the run that failed, since a `-c` configuration can set its own `aur_repo_dir`, and pin the refused clone with `--package <package>`, where `<package>` is the configured package `<name>` or its `<name>-git` sibling. Preview first, check that the preview names `<aur_repo_dir>/<package>`, then run the real rollback. Never drop `--package`: without it the rollback picks the clone `aur/.SRCINFO` names, and a refused `aurgen --pull --deploy git` stops before `aur/` is regenerated, so `aur/.SRCINFO` can still name `<name>`, and the rollback then resets the release clone's unpushed commits and deletes its untracked files while the diverged `<name>-git` clone stays as it was. For any other package base `--package` is refused, and the rollback picks the clone `aur/.SRCINFO` names: its `pkgbase`, else its first `pkgname`, else, when the file is absent, the configured package name. Check that first, literally: `grep -Fx 'pkgbase = <package>' aur/.SRCINFO` must match, or, when the file has no `pkgbase` line, its first `pkgname` line must read `pkgname = <package>` (the pattern form `grep -x` would also take `my.tool` for `myxtool`). When it names the package, it is already selected: do not regenerate, since a successful `aurgen aur` or `aurgen git` run rebuilds `aur/PKGBUILD`, dropping reviewed edits, and deletes the release tarball and signature in `aur/`. Only when it names another package or is absent, regenerate `aur/.SRCINFO` for that package with the same `-c <file>` and without `--deploy` and check again. Then drop `--package` from both commands and run the real rollback only when the preview names `<aur_repo_dir>/<package>`; a preview that names no clone has nothing to roll back.

```bash
aurgen [-c <file>] --dry-run aur-deploy --rollback --package <package>
aurgen [-c <file>] aur-deploy --rollback --package <package>
```

#### `--package NAME`
The AUR clone `aur-push` pushes, `aur-pull` fast-forwards or `aur-deploy --rollback` rolls back, instead of the one `aur/.SRCINFO` names. A maintainer who publishes both `<name>` and `<name>-git` can push, pull or roll back either clone without running `aur` or `git` again first. Only the configured package name and its `-git` sibling are accepted; any other name stops the run. Every other mode, a plain `aur-deploy` and an empty name are refused before anything runs, since `aur-status` and a deploy compare or copy the generated files of one package.

```bash
aurgen --package demopkg aur-push
aurgen --package demopkg-git aur-pull
aurgen --dry-run --package demopkg-git aur-deploy --rollback
```

#### `--diff`
Show unified `diff -u` output comparing the local AUR clone against generated `aur/` files (`aur-status` mode only). Cannot be combined with `--json`.

```bash
aurgen --diff aur-status
```

#### `--notes-file FILE`
Release notes for a GitHub release that `aur` creates (`aur` mode only, same as `AURGEN_RELEASE_NOTES_FILE`); passed to `gh release create --notes-file` instead of `--generate-notes`. A relative path is resolved from the start directory, and a file that is not readable stops `aur` before any upload. Without it, the `CHANGELOG.md` section under the first Markdown heading (outside ```` ``` ```` or `~~~` fences) whose first whitespace-separated token is `<version>`, `v<version>`, `[<version>]`, `[v<version>]`, or a `[<version>](...)` / `[v<version>](...)` link becomes the notes; without such a section the notes are generated.

```bash
aurgen --notes-file CHANGELOG-latest.md aur
```

#### `--message TEXT`
Commit message for this AUR deploy instead of the configured `aur_integration.commit_message` (`aur-deploy`, or `aur`/`git` with `--deploy`; same as `AURGEN_COMMIT_MESSAGE`). It takes the same `{version}`, `{pkgname}`, `{pkgver}`, `{pkgrel}` and `{epoch}` placeholders, `--dry-run aur-deploy` prints it as the message it would use, and the config file is not changed. Any other mode, `--rollback` and an empty text are refused before anything runs.

```bash
AURGEN_BUMP_PKGREL=1 aurgen --deploy --message 'Rebuild for libfoo 3 ({version})' aur
```

#### `--online`
Also check GitHub login and AUR SSH authentication (`doctor` mode only, same as `AURGEN_DOCTOR_ONLINE=1`). Any other mode refuses it.

```bash
aurgen --online doctor
```

#### `--json`
Emit a single JSON document to stdout and send informational/debug messages to stderr. Cannot be combined with `--diff` or `--rollback`.
- `aur`: emits `package`, `version` (`[epoch:]pkgver-pkgrel` as written), `release_tag`, `tarball_url`, `release` (`"created"`, `"existing"`, or `"none"` when no release was created or reused), `uploaded` (array of asset filenames uploaded this run), and `dry_run` (bool).
- `git`: emits `package` (`<name>-git`), `version` (`[epoch:]pkgver-pkgrel` as written; after `--build-only`, the `pkgver` the build wrote back), `branch` (the `#branch=` written into the source, or `null` on a detached checkout that leaves it out) and `dry_run` (bool). Build output goes to stderr; a failed run prints no document.
- `aur --deploy`, `git --deploy`: emit the mode's fields plus `deploy`, the `aur-deploy` document below, in one line. If generation or the deploy fails, the run prints no document and exits non-zero.
- `aur-deploy`: emits `package`, `version` (`[epoch:]pkgver-pkgrel` from the deployed `.SRCINFO`), `committed` (bool: this run created a commit), `commit` (the clone's `HEAD`, or `null` when it has none, as on a dry run without a clone), `pushed` (bool: this run pushed) and `dry_run` (bool). Pushing an earlier unpushed commit reports `committed: false, pushed: true`; `auto_push: false` reports `pushed: false`. Git output, the dry-run diff and the `AUR web:` line go to stderr; a failed run prints no document.
- `aur-push`: emits `package`, `commit` (the clone's `HEAD`, or `null`), `pushed` (bool; `false` for `Nothing to push` and for `--dry-run`) and `dry_run` (bool). A failed run prints no document.
- `aur-pull`: emits `package`, `previous_commit` and `commit` (the clone's `HEAD` before and after the run, or `null` on an unborn branch; on `--dry-run` both are the unchanged `HEAD`), `updated` (bool: this run moved `HEAD`), `pulled_commits` (the commits the fast-forward took or would take; `0` when up to date, `null` when a `--dry-run` cannot count commits it has not fetched) and `dry_run` (bool). `before`, `after` and `commits` repeat `previous_commit`, `commit` and `pulled_commits` for scripts written against the first release. A failed run, a diverged clone included, prints no document.
- `aur-status`: preserves `0`/`3` exit codes for up-to-date/missing clone vs deploy/push pending.
- `doctor`: emits `ready`, `next` (the next command, or `null` when a check fails), `result`, `summary`, and `checks` (with `hints`) while preserving `0`/`1` exit codes.
- `config detect`: emits detected metadata, dependencies, `systemd_units`, `copy_rules`, and `next` without creating `aur/`. `depends.unmapped` holds the names the scan found but could not map to a package, which `depends.packages` therefore lacks, in two lists: `commands` (called by shipped shell scripts) and `pyproject` (`[project] dependencies` entries). Add the Arch package for each to `package.depends` if needed.
- `config show effective`: emits resolved `package` metadata (scalars, arrays, `install_messages`), parsed `copy_rules` (`source`, `destination`, octal `permissions`, `excludes`), and `aur_integration` settings.
- `lint`: emits `ok`, `shellcheck_available`, `maxdepth`, `report_dir`, `summary`, and `files` while preserving `0`/`1` exit codes.
- `test`: emits `ok`, `errors`, `namcap_available` (bool; `false` means the namcap checks were skipped), and `modes` (`mode`, `ok`, `golden_status`) while preserving `0`/`1` exit codes. `golden_status` is `matched` (the dry-run PKGBUILD equals `aur/golden/PKGBUILD.<mode>.golden`), `mismatched` (the golden file exists and the comparison failed), or `skipped_missing` (no golden file, so no regression comparison ran; `aurgen golden` creates them). On an entry with `ok: false`, `mismatched` can also mean the dry-run child failed before any comparison was made; its log holds the cause.

```bash
aurgen --json aur
aurgen --json git
aurgen --json --deploy aur
aurgen --json aur-deploy
aurgen --json aur-push
aurgen --json aur-pull
aurgen --json aur-status
aurgen --json doctor
aurgen --json config detect
aurgen --json config show effective
aurgen --json lint
aurgen --json test
```

#### `--strict`
Only valid with `test`, `lint` and `aur`; any other mode is refused before `aur/` is created. Only the command-line flag turns it on: an inherited `AURGEN_STRICT=1` is ignored. Without it, the gates skip a check they cannot run and still pass, and `aur` warns and goes on; with it, a skipped check or a release hazard is an error:
- `test`: each missing `aur/golden/PKGBUILD.<mode>.golden` (the mode keeps `golden_status: skipped_missing` and gets `ok: false`; `aurgen golden` creates the files) and a missing `namcap` count as errors, so the run exits `1` with `"ok": false`.
- `lint`: a missing `shellcheck` is an error. `bash -n` still runs on every file, so syntax reports stay complete, and the run exits `1` with `"ok": false`, also when no bash files are found.
- `aur` (also with `--dry-run` and `--json`): uncommitted changes to tracked files stop the run before `aur/` or `.gitattributes` is touched (untracked files are allowed); a missing local tag `v<pkgver>` or `<pkgver>` (a default run archives `HEAD` with a warning) and a `VERSION` file newer than the latest tag (a default run packages the older tag again) stop it before any tarball, signature or GitHub call. With `--deploy` the AUR clone is checked before the release is built or uploaded: `aur_integration.extra_files` must exist, and an existing clone must be a real clone (no symlink or stray directory), without a leftover `index.lock` or an unfinished rebase, merge, cherry-pick, revert or `git am`, without uncommitted tracked changes, with a valid push URL and a git identity, and, outside `--dry-run`, not behind or diverged from `origin`. These checks run before the cleanup of `aur/`, so a refused run leaves the previous `aur/` files, built packages included, as they were; the `origin` check uses `git ls-remote` and fetches nothing into the clone.

```bash
aurgen --strict test
aurgen --strict --json lint
aurgen --strict --deploy aur
```

#### `--pull`
Only valid with `aur` and `git` (also with `--deploy`, `--build-only`, `--strict`, `--dry-run` and `--json`); any other mode, `aur-deploy`, `aur-push` and `aur-pull` included, is refused before `aur/` is created. Only the command-line flag turns it on. Before `aur/` is cleaned and before the `--strict` checks, it runs the [`aur-pull`](#aur-pull) fast-forward on the AUR clone named after the configured package (`package.name`): `<name>` for `aur`, `<name>-git` for `git`. That is the clone the run publishes to unless a hand-written `PKGBUILD.0` sets another `pkgbase` (configured `foo-bin`, `pkgbase=foo`): an `aur` run then reads the published `pkgrel` from `<aur_repo_dir>/foo`, and either mode deploys there, while `--pull` fast-forwards `<aur_repo_dir>/foo-bin`, or skips it when it does not exist, so a behind `foo` clone still stops the deploy after the release was prepared again. For such a recipe do not use `--pull`: check that `aur/.SRCINFO` names the base (`grep -Fx 'pkgbase = foo' aur/.SRCINFO`; regenerate with the same `-c <file>` and without `--deploy` when it does not), preview with `aurgen [-c <file>] --dry-run aur-pull`, run `aurgen [-c <file>] aur-pull` only when the preview names `<aur_repo_dir>/foo`, then run `aurgen [-c <file>] --deploy aur` without `--pull` (for a VCS recipe `aurgen [-c <file>] git`, which reads the `pkgrel` the same way, then `aurgen [-c <file>] aur-deploy`), keeping the refused run's `-c <file>` on every command so each one uses that configuration's `aur_repo_dir`. For the configured package's own clone, `--pull` lets `aur` and `git` read `pkgver` and `pkgrel` from what a co-maintainer or another workstation pushed and the `--deploy` step finds the clone up to date instead of refusing it as behind `origin`; `git` reconciles only the `pkgrel`, as in [Reviewing a Pulled VCS Release](#reviewing-a-pulled-vcs-release). A clone that does not exist yet is skipped. A diverged or dirty clone, a leftover `index.lock`, an unfinished git operation, a detached `HEAD`, a symlink or a stray directory at the clone path stop the run before `aur/` is touched and before any tarball, signature or GitHub call. With `--dry-run` the pull is only previewed: the clone's refs and `aur/` are left as they were, so an `aur` preview still reads the clone's current `pkgrel`. With `--json` the pull's messages go to stderr and stdout keeps the one result document. `aur-deploy` alone takes no `--pull`: it copies the `aur/` files generated before the pull, which could carry an older `pkgrel` than the one pulled; run `aurgen [-c <file>] aur-pull` and then `aur` or `git` again with the same `-c <file>` instead. For changes you reviewed in `aur/PKGBUILD`, which a new `aur` or `git` run would drop, recover as in [Recovering a Refused Reviewed Deploy](#recovering-a-refused-reviewed-deploy).

```bash
aurgen --pull --deploy aur
aurgen --pull --deploy git
aurgen --dry-run --pull --deploy aur
```

#### `--non-interactive`
Disable interactive prompts and editors even when stdin is a terminal (`AURGEN_NON_INTERACTIVE=1`). Interactive prompts take their defaults, multi-key GPG selection fails immediately instead of pausing for 10 seconds, `aurgen config edit` refuses to run without touching configuration files, and `aurgen aur` fails rather than prompting if post-upload CDN retries exhaust.

```bash
aurgen --non-interactive doctor
AURGEN_NON_INTERACTIVE=1 aurgen --no-wait aur
```

#### `--maxdepth N`
Set maximum search depth for lint and clean (default: 5). The value must be a positive integer (`1`, `2`, `3`, …). `0`, a negative number, and any other text are refused before a mode runs.

```bash
aurgen --maxdepth 10 lint
```

#### `-h, --help`
Print the usage text (as `--usage`) plus three notes, on missing-tool hints, on lint mode, and a `First run:` walkthrough (start with `aurgen doctor`, then follow each step's `Next:` line: `config init` or `config import`, `-d local`, `local`, `aur`, `aur-init`, `aur-deploy`), and exit.

```bash
aurgen --help
```

#### `-v, --version`
Show version and exit.

```bash
aurgen --version
```

#### `--usage`
Show minimal usage and exit.

```bash
aurgen --usage
```

## Workflows

### Complete AUR Release Workflow

1. **Test locally first:**
   ```bash
   aurgen local
   ```

2. **Prepare for AUR release:**
   ```bash
   aurgen aur
   ```

3. **Initialize AUR repository (first time only):**
   ```bash
   aurgen aur-init
   ```

4. **Deploy to AUR**, only when step 2 exited `0` (a failed generation restores the previous `aur/` files, and a failed `--build-only` build keeps the new, failing ones; `aur-deploy` would publish either; `aurgen --deploy aur` runs steps 2 and 4 and stops after a failed generation):
   ```bash
   aurgen aur-deploy
   ```

### Git Package Workflow

1. **Generate git package:**
   ```bash
   aurgen git
   ```

2. **Deploy to AUR**, only when step 1 exited `0` (a failed generation restores the previous `aur/` files, which can be the release package, and a failed `--build-only` build keeps the new, failing ones; `aur-deploy` would publish either; `aurgen --deploy git` runs both steps and stops after a failed generation):
   ```bash
   aurgen aur-deploy
   ```

### Testing and Validation Workflow

1. **Run comprehensive tests:**
   ```bash
   aurgen test
   ```

2. **Check code quality:**
   ```bash
   aurgen lint
   ```

`aurgen test` writes only under `aur/dry-run/` and `aur/test/`, so a test run needs no cleanup. `aurgen clean` is not a test cleanup step: it also deletes the published `aur/PKGBUILD` and `aur/.SRCINFO`, their `.prev` copies, and the `aur/golden/PKGBUILD.*.golden` reference files, with no backup. Only `aurgen golden` (the goldens) and `aurgen aur` (the published files) recreate them, and the next `aurgen test` skips every regression comparison until the goldens exist again.

## Configuration

### Directory copy rules

`aurgen.install.yaml` maps repository directories into the package. A copy section names a `source` directory, a `destination` path, and `permissions` (`executable`, `read-only`, or a three- or four-digit octal mode).

The fixed sources are `bin`, `lib`, `etc`, `share`, `include`, `local`, `var`, and `opt`. A section may also name any other repository-relative directory. Each path component uses ASCII letters, digits, `.`, `_`, or `-`. Components are separated by `/`. No component is `.` or `..`. Sources such as `data` and `scripts/hooks` are copied with the section's destination and permissions. A source that leaves the repository (`../x`) or an absolute source (`/abs`) is rejected, and loading stops.

Without a configuration file the fixed sources are copied by default, except when CMake, Meson, Autotools, Python or a Makefile `install` rule installs the project: then nothing is copied, and a generated configuration has its copy sections commented out (see [Default Configuration](PKGBUILD-GENERATION.md#default-configuration)). Once a configuration file exists, only the copy sections in it count: a file that holds nothing but `package:` copies nothing. `aurgen config init` writes the file with the default sections in place.

```yaml
project_data:
  source: data
  destination: usr/share/$pkgname/data
  permissions: read-only
  exclude: []
```

### AUR Integration Configuration

Configure AUR integration in your `aurgen.install.yaml`:

```yaml
aur_integration:
  aur_repo_dir: ~/.local/share/aurgen/aur
  auto_push: true
  commit_message: "Update to version {version}"
  # git_user_name: "Your Name"
  # git_user_email: "your.email@example.com"
  # When unset, ~/.ssh/config is used.
  # ssh_key: ~/.ssh/aur
  # AUR search keywords, set after each push. When unset, the AUR keeps its own.
  # keywords: [cli, packaging]
  # Files in aur/ committed beside PKGBUILD and .SRCINFO; track them with git add -f.
  # extra_files: [fix.patch]
  # git rm files dropped from extra_files or package.local_sources on deploy.
  # prune_extra_files: false
  validate_before_push: true
```

### Package keys

The `package:` mapping holds package metadata. A key the parser does not recognize stops loading. The message names that key, the config file, and the line, then lists the accepted keys: `name`, `description`, `url`, `epoch`, `gpg_key`, `install`, `check`, `source`, `git_branch`, `install_messages`, `arch`, `depends`, `optdepends`, `makedepends`, `checkdepends`, `conflicts`, `groups`, `provides`, `replaces`, `options`, `backup`, `install_vars`, `build_vars`, `cmake_args`, `meson_args`, `keep`, `exclude`, `license`, `post_package`, `prepare`, `build`, and `local_sources`. `install_messages` is a block mapping of `post_install`, `post_upgrade`, and `pre_remove`. The check applies inside `package:` only.

### Test Dependencies

List tools needed by `check()` under `package.checkdepends` in `aurgen.install.yaml`:

```yaml
package:
  checkdepends: [bats, python-pytest]
```

Block lists are also supported. A non-empty list becomes `checkdepends=(...)` in `PKGBUILD.0` and survives `aurgen config import`. makepkg installs these dependencies when running checks and skips them with `--nocheck`; keep build dependencies in `makedepends` and runtime dependencies in `depends`.

### Signing Key

With several secret keys, name the one this project signs with in `aurgen.install.yaml`:

```yaml
package:
  gpg_key: 0123456789ABCDEF0123456789ABCDEF01234567
```

The value is a 40-hex fingerprint or a hex suffix of one (16 characters or more), compared case-insensitively. It must match exactly one secret key that can sign and is not expired, revoked, disabled, or invalid; otherwise aurgen stops with an error instead of prompting. `GPG_KEY_ID` wins over `gpg_key`.

### Environment Variables

- `NO_COLOR`: Disable colored output on a terminal. Piped or redirected output is already plain
- `GPG_KEY_ID`: Set to a 16..40 hex key id or fingerprint suffix (0x allowed) that matches exactly one usable secret key to skip interactive selection. It wins over `package.gpg_key`
- `CI`: Turn color off. It does not change the mode: a source checkout runs in development mode (`RELEASE=0`) and an installed aurgen in release mode, unless `RELEASE` is set. Prompts follow the terminal; without one they take their default
- `AURGEN_NON_INTERACTIVE`: Set to `1` (`0` to leave default behavior; any other non-empty value exits `1`) to fail fast on `config edit`, `select_gpg_key`, and exhausted CDN waits while taking prompt defaults even on a terminal (same as `--non-interactive`)
- `AURGEN_OVERWRITE_ASSETS`: Set to `1` (`0` to leave default behavior; any other non-empty value exits `1`) to replace existing GitHub release tarball and signature assets in `aur` mode without prompting (same as `--overwrite-assets`, including when `AURGEN_NON_INTERACTIVE=1`)
- `NO_WAIT`: Set to `1` to skip the post-upload wait for asset availability
- `AURGEN_BUMP_PKGREL`: Set to `1` to bump `pkgrel` in aur mode even when the PKGBUILD matches the one `pkgrel` was read from (the AUR clone's, or the local fallback offline and on dry runs)
- `AURGEN_DOCTOR_ONLINE`: Set to `1` to have `aurgen doctor` probe GitHub login (`gh auth status --hostname github.com`, when `gh` is installed) and AUR SSH authentication (`aur_probe_ssh`); `--online` does the same. Only `doctor` reads it: unset or `0` keeps it offline, and any other non-empty value makes `doctor` exit 1 unless `--online` is given
- `AURGEN_PUSH_TAG`: Set to `1` to push the selected local version tag (`v<pkgver>`, or bare `<pkgver>` when only the bare tag exists) to origin when archive or signed-tag aur mode finds it missing there. A missing local tag, or any value other than `1`, keeps the push hint and stops. A failed push stops the run
- `AURGEN_CONFIG_FILE`: Path to an alternate YAML configuration file to use instead of `aur/aurgen.install.yaml` (overridden by `-c, --config FILE`)
- `AURGEN_CHROOT_DIR`: An existing makechrootpkg chroot. `local`, `aur` or `git` with `--build-only`, and the `--verify-build` deploy check build there with `makechrootpkg -c -r` and install nothing; see [`local`](#local). A relative path is resolved from the directory aurgen was started in.
- `AURGEN_RELEASE_NOTES_FILE`: File with release notes for `aur` mode (or `--notes-file FILE`). Passed to `gh release create --notes-file` instead of `--generate-notes`. A relative path is resolved against the start directory; an unreadable path stops `aur` mode before any upload. Without it, the `CHANGELOG.md` section under the first Markdown heading (outside ```` ``` ```` or `~~~` fences) whose first whitespace-separated token is `<version>`, `v<version>`, `[<version>]`, `[v<version>]`, or a `[<version>](...)` / `[v<version>](...)` link becomes the notes; without such a section the notes are generated.
- `AURGEN_COMMIT_MESSAGE`: Commit message for an AUR deploy instead of `aur_integration.commit_message` (or `--message TEXT`), with the same placeholders. Only the deploy commit reads it; unset or empty uses the configured template
- `AURGEN_MAKEPKG_FLAGS`: Space-separated extra flags (each matching `^-[A-Za-z0-9-]+$`, such as `--cleanbuild --noconfirm`) forwarded to `makepkg` (and after `--` to `makechrootpkg`) during `local`, `--build-only` and `--verify-build` builds. `--noconfirm` is also forwarded to the post-namcap `makepkg -i` step; invalid tokens fail before any package command runs
- `ASCII_ARMOR_DEFAULT`: Set to `1` to sign with `.asc` signatures by default, the same as `--ascii-armor`
- `SOURCE_DATE_EPOCH`: Unix timestamp used for reproducible release and local tarball member modification times when set
- `DRY_RUN`: Set to `1` to enable dry-run mode, the same as `--dry-run` (see [`-d, --dry-run`](#-d---dry-run) for what it writes and leaves alone)
- `RELEASE`: Override automatic mode detection
- `AURGEN_LIB_DIR`: Set custom library directory path
- `COLOR`: `1` or `0` forces color on or off, after `--no-color` and `CI` are applied. Output that is not a terminal stays plain, and `NO_COLOR` still turns color off. Any other non-empty value exits with status `1` (`Invalid COLOR`)
- `GH_USER`: GitHub owner to use instead of the one taken from the project's `remote.origin.url`. The `url` in `PKGBUILD.0` is the homepage and does not select the owner, so a fork whose recipe keeps the upstream homepage still points its sources at the fork. With `package.source: archive` or `signed-tag`, a `GH_USER` that differs from the origin owner writes `https://github.com/<GH_USER>/<repo>` into `source=` instead of `$url`, `aur` checks (and with `AURGEN_PUSH_TAG=1` pushes) the version tag on that repository instead of `origin`, `doctor --online` checks it there too, and a later run without it regenerates `PKGBUILD.0` for the origin owner; a hand-written `PKGBUILD.0` (no `.PKGBUILD.0.stamp`) whose `source=` does not name that repository is never regenerated and keeps `origin`. `GH_USER` only overrides the owner: every mode except `doctor` and `config help` still requires a GitHub origin and stops when `remote.origin.url` is not a GitHub repository, whether or not `GH_USER` is set
- `AURGEN_LOG` and `AURGEN_ERROR_LOG` override the output and error log paths independently. AURGen and its children append to these files. Relative paths start in the directory where you invoked AURGen.
- `MAXDEPTH`: Positive integer search depth for lint and clean (default 5)
- `DEBUG_LEVEL`: Set to `1` or higher to enable debug logging (defaults to `1` in development mode and `0` in release mode)

## Examples

### Basic Package Development

```bash
# Test your package locally, prepare the AUR release, then deploy it.
# Each step runs only when the one before it succeeded.
aurgen local &&
aurgen aur &&
aurgen aur-deploy
```

### Git-based Package

```bash
# Generate the git package, check its package base, then deploy it;
# a failed generation or a release package base deploys nothing
root=$(git rev-parse --show-toplevel) &&
aurgen git &&
grep -q '^pkgbase = .*-git$' "$root/aur/.SRCINFO" &&
aurgen aur-deploy
```

A generated `PKGBUILD.0` sets no `pkgbase`, so `aurgen git` always names `<name>-git` and the
check passes. A hand-written `PKGBUILD.0` that sets `pkgbase=` keeps that line in Git mode, and
`aur-deploy` publishes to the clone that `pkgbase` names. When the check stops the workflow, fix the
base as below before deploying. An intentional VCS base that ends in `-git` passes and deploys as written.
aurgen works from the Git root, so the check reads `aur/.SRCINFO` there too and the workflow runs
from any directory of the project.

#### Correcting a Release Package Base

When `aur/.SRCINFO` names a release base (`pkgbase = <name>`) after `aurgen git`, nothing was
deployed yet. Remove the base from the generated `aur/PKGBUILD`, so makepkg takes it from `pkgname`
(`<name>-git`), and deploy that reviewed edit on its own: `aur-deploy` regenerates `.SRCINFO` from the
edited PKGBUILD and picks the clone from it. To see the clone first, run `aurgen --dry-run aur-deploy`
after the edit: its `Deploying to AUR repository:` line must name `<aur_repo_dir>/<name>-git`.

```bash
root=$(git rev-parse --show-toplevel) &&                    # The project root aurgen works from
sed -i '/^[[:space:]]*pkgbase=/d' "$root/aur/PKGBUILD" &&   # Drop the release base; pkgbase becomes <name>-git
aurgen aur-deploy                                           # Deploy to <aur_repo_dir>/<name>-git
```

The edit lasts until the next `aurgen git`. To keep it, delete the `pkgbase=` line from
`aur/PKGBUILD.0` when it equals `pkgname` (makepkg then takes `pkgbase` from `pkgname`, so `aurgen aur`
still publishes `<name>`). When the release needs its own base (configured `foo-bin`,
`pkgbase=foo`), repeat the edit after each `aurgen git`. Do not use `--deploy git` with such a
template: it deploys before the base can be checked.

### Reviewing a Pulled VCS Release

`aurgen git` takes `pkgrel` from the AUR clone it deploys to (`<aur_repo_dir>/<name>-git`, or the
`pkgbase` of a hand-written `PKGBUILD.0`), as `aur` does: at the published `pkgver` an unchanged
recipe keeps the published `pkgrel` and a changed one gets the next, and another `pkgver` starts at
`1`. It reads only the clone's `.SRCINFO`, never the AUR RPC, so without a clone, or with one that
publishes nothing yet, it keeps the `pkgrel` of `PKGBUILD.0`. The offline dry runs of `aurgen test`
and `aurgen golden` never read the clone. After a co-maintainer's rebuild raised the published
`pkgrel`, pull, regenerate and deploy in one command:

```bash
aurgen [-c <file>] --pull --deploy git   # Fast-forward <aur_repo_dir>/<name>-git, take its pkgrel, deploy
```

`--deploy git` and `aur-deploy` still refuse a `pkgrel` below the one on `origin`'s `master` at the
same `epoch` and `pkgver`, which pacman would treat as older: the deploy stops before anything is
copied, and the error names both versions. A dry run and an offline deploy compare with the last
fetched `master`; when the clone lacks commits of that `master`, the refusal names `aurgen aur-pull`
instead of raising `pkgrel`, since the real deploy refuses a behind clone and the pull and
regeneration drop a hand edit. Only `pkgrel` is reconciled: an older `pkgver` and an older `epoch`
are not refused, and `--build-only git` lets makepkg reset `pkgrel` to `1` when `pkgver()` changes
`pkgver`. When the pulled release may differ in those, generate without `--deploy` and compare the
versions:

```bash
aurgen [-c <file>] --pull git     # Fast-forward <aur_repo_dir>/<name>-git, generate aur/, deploy nothing
aurgen [-c <file>] aur-status     # Version: AUR <published>, generated <generated>
vercmp <generated> <published>    # Must print 1 before you deploy
```

`aur-status` exits `3` while a deploy is pending, so do not chain these commands with `&&`. When a
hand-written `PKGBUILD.0` sets another `pkgbase`, `--pull` does not pull its clone: run
`aurgen [-c <file>] aur-pull` as under [`--pull`](#--pull), then `aurgen [-c <file>] git`.

- `1`: the generated version is newer. Deploy it with the last command below.
- `0`, or `-1` with the same `pkgver` (after `--build-only`): when the pulled recipe already holds
  your changes, deploy nothing. Otherwise set `pkgrel` above the published one in `aur/PKGBUILD`, as
  below.
- `-1` with an older `pkgver`: a plain `aurgen git` writes the `pkgver` of `PKGBUILD.0` and does not
  run `pkgver()`. Generate with `aurgen [-c <file>] --build-only git`, which writes the built version
  back, and compare again.
- `-1` because the co-maintainer added or raised `epoch`: set the same `epoch` in `aur/PKGBUILD` and
  in `PKGBUILD.0`, then compare the rest of the version as above.

Carry over any other change of the co-maintainer that the package should keep, too. Make the
correction in `aur/PKGBUILD`, where `<pkgrel>` is higher than the published one, and preview it. The
`Deploying to AUR repository:` line must name the pulled clone, and the diff must raise `pkgrel`:

```bash
root=$(git rev-parse --show-toplevel) &&                          # The project root aurgen works from
sed -i 's/^pkgrel=.*/pkgrel=<pkgrel>/' "$root/aur/PKGBUILD" &&    # Above the published pkgrel
aurgen [-c <file>] --dry-run aur-deploy                           # Check the clone and the diff
```

Then deploy the reviewed files on their own. `aur-deploy` regenerates `.SRCINFO` from the corrected
PKGBUILD; another `aurgen git`, with or without `--deploy`, would rebuild `aur/PKGBUILD` and drop the
correction:

```bash
aurgen [-c <file>] aur-deploy     # Publish the reviewed aur/PKGBUILD
```

Once deployed, the corrected `pkgrel` is the published one, and later `aurgen git` runs at the same
`pkgver` read it from the clone, so the correction does not have to be repeated.

### Recovering a Refused Reviewed Deploy

A standalone `aurgen aur-deploy` that is refused because the clone is behind or has diverged from
`origin` changes neither `aur/PKGBUILD` nor `aur/.SRCINFO`: it computes the metadata of the reviewed
PKGBUILD in a temporary file and keeps the saved `aur/.SRCINFO`, which still names the package of the
last generation. This is unlike a refused `--deploy aur` or `--deploy git`, whose generation had
already written `aur/.SRCINFO` (see **AUR clone is behind origin** in
[AUR-INTEGRATION.md](AUR-INTEGRATION.md#common-issues)). Do not follow the error's ending:
`re-run aurgen aur --deploy` for a release package, or `re-run aurgen git --deploy (if the pulled release has another epoch or pkgver, run aurgen git first and check the versions aurgen aur-status prints)`
for a `-git` package (with `aurgen -c <file>` when the run used `-c`), which regenerates
`aur/PKGBUILD` as well. Do
not run `aurgen aur`, `aurgen git`, `--deploy` or `--pull` either: they
regenerate `aur/PKGBUILD` from `aur/PKGBUILD.0` and drop the reviewed changes, a changed `pkgbase`
included, so the original package would be published instead. Until `aur/.SRCINFO` is rewritten,
`aur-pull` and `aur-deploy --rollback` without `--package` would act on the clone of the last
generation, not on the refused one.

First write `aur/.SRCINFO` from the reviewed PKGBUILD, which makepkg reads without changing it, and
preview the pull. The `pkgbase` line (or the first `pkgname` line when there is no `pkgbase`) must
name the package the deploy refused, and the preview must name `<aur_repo_dir>/<package>`, the clone
the refusal named:

```bash
root=$(git rev-parse --show-toplevel) &&                            # The project root aurgen works from
(cd "$root/aur" && makepkg --printsrcinfo >| .SRCINFO.reviewed) &&  # Metadata of the reviewed aur/PKGBUILD
mv -f -- "$root/aur/.SRCINFO.reviewed" "$root/aur/.SRCINFO" &&      # aur-pull now picks the refused clone
grep -E '^pkg(base|name) = ' "$root/aur/.SRCINFO" &&                # Check the package name
aurgen --dry-run aur-pull                                           # Check the clone path
```

When the preview reports a diverged clone, drop its unpushed commits first: preview with
`aurgen --dry-run aur-deploy --rollback`, check that it names the same clone, then run
`aurgen aur-deploy --rollback`. Then pull:

```bash
aurgen aur-pull                 # Fast-forward <aur_repo_dir>/<package> to origin's master
```

Reconcile the version before deploying again: `git -C <aur_repo_dir>/<package> show HEAD:.SRCINFO`
prints what `origin` publishes now. When its `epoch`, `pkgver` and `pkgrel` are the same as or newer
than those of `aur/PKGBUILD`, raise `pkgrel` (or the version) in `aur/PKGBUILD` above them, and carry
over any change of the other maintainer that the release should keep. Edit only `aur/PKGBUILD`:
`aur-deploy` regenerates `.SRCINFO` from it. Run `aurgen --dry-run aur-deploy` and check that its
`Deploying to AUR repository:` line names `<aur_repo_dir>/<package>` and its diff shows the reviewed
edits, then deploy:

```bash
aurgen aur-deploy               # Deploy the reviewed aur/PKGBUILD to <aur_repo_dir>/<package>
```

None of these commands touches the clone of the package the old `aur/.SRCINFO` named. Keep the
refused run's `-c <file>` on every `aurgen` command: without it they read the default
configuration's `aur_repo_dir` and act on another clone.

### Testing and Validation

```bash
# Dry-run the local, aur and git modes
aurgen test

# Check code quality
aurgen lint
```

### AUR Repository Management

```bash
# Check AUR repository status
aurgen aur-status

# Initialize new AUR repository
aurgen aur-init

# Deploy package to AUR
aurgen aur-deploy
```

## Troubleshooting

### Common Issues

**Missing Dependencies**
- AURGen will provide installation hints for missing tools
- Install required packages: `sudo pacman -S <package>`

**SSH Authentication Issues**
- Ensure your SSH key is added to your AUR account
- Test SSH access: `ssh aur@aur.archlinux.org help`

**Repository Not Found**
- Verify the package name exists on AUR
- Check that you have maintainer access

**Permission Denied**
- Ensure you have write access to the AUR repository directory
- Check SSH key permissions

### Debug Mode

Enable debug logging for detailed information:

```bash
DEBUG_LEVEL=1 aurgen <mode>
```

### Getting Help

```bash
# Show help
aurgen --help

# Show usage
aurgen --usage
```

## Best Practices

1. **Always test locally first** using `aurgen local`
2. **Use meaningful commit messages** in AUR integration configuration
3. **Enable validation** to catch issues early
4. **Monitor AUR status** regularly with `aurgen aur-status`
5. **Run tests** before deploying with `aurgen test`
6. **Check code quality** with `aurgen lint`

## Security Considerations

- Store AUR SSH keys securely with appropriate permissions
- Only maintain packages you have permission to maintain
- Always review generated PKGBUILD and .SRCINFO files before deployment
- Use validation features to ensure package integrity
