# AUR Integration

AURGen now includes comprehensive AUR (Arch User Repository) integration that automates the entire workflow from PKGBUILD generation to AUR submission.

## Overview

The AUR integration system provides:

- **Automatic AUR repository management**: Initialize and manage local AUR repositories
- **Seamless deployment**: Deploy PKGBUILD, .SRCINFO, and the `install=` file when the PKGBUILD has one
- **Configurable workflow**: Customize behavior through configuration files
- **Validation and safety**: Built-in validation before push

## Configuration

AUR integration is configured through the `aur_integration` section in your `aurgen.install.yaml` file. This section is automatically included when you generate a new configuration file using `aurgen config generate` or when AURGen creates configuration files for the first time. `aurgen config init` writes it only as a commented block, so its defaults apply (`auto_push: true`).

```yaml
aur_integration:
  # Local AUR repositories directory
  aur_repo_dir: ~/.local/share/aurgen/aur
  # Auto-push to AUR after deployment
  auto_push: true
  # Commit message template ({version}, {pkgname}, {pkgver}, {pkgrel}, {epoch})
  commit_message: "Update to version {version}"
  # Git user for AUR commits. Leave commented so the clone uses the existing git identity.
  # git_user_name: "Your Name"
  # git_user_email: "your.email@example.com"
  # SSH key for AUR authentication. When unset, ~/.ssh/config is used.
  # ssh_key: ~/.ssh/aur
  # AUR search keywords, set with ssh set-keywords after each push. When unset,
  # the keywords on the AUR are left alone.
  # keywords: [cli, packaging]
  # Files in aur/ that each deploy commits beside PKGBUILD and .SRCINFO, such as a patch
  # named in source=. Plain file names only; track them with git add -f, since the
  # generated aur/.gitignore ignores the rest of aur/.
  # extra_files: [fix.patch]
  # true lets each deploy git rm a tracked file in the AUR clone that extra_files,
  # package.local_sources and .SRCINFO no longer name (dotfiles are never pruned).
  # prune_extra_files: false
  # Validate AUR repository before pushing
  validate_before_push: true
```

### Configuration Options

| Option | Default | Description |
|--------|---------|-------------|
| `aur_repo_dir` | `${XDG_DATA_HOME:-~/.local/share}/aurgen/aur` when the key is absent; `config generate`, first-run generation and `config import` write `~/.local/share/aurgen/aur` | Directory where local AUR repositories are stored; only `~` and `~/...` are expanded (any other leading `~`, such as `~bob/`, is a config error) and a relative path resolves against the project root |
| `auto_push` | `true` | Automatically push changes to AUR after deployment |
| `commit_message` | `"Update to version {version}"` | Template for commit messages (placeholders: `{version}`, `{pkgname}`, `{pkgver}`, `{pkgrel}`, `{epoch}`) |
| `git_user_name` | (empty, commented out) | Git user name for AUR commits. Empty uses the clone's `user.name`, then `GIT_AUTHOR_NAME`, then `GIT_COMMITTER_NAME` |
| `git_user_email` | (empty, commented out) | Git user email for AUR commits. Empty uses the clone's `user.email`, then `GIT_AUTHOR_EMAIL`, then `GIT_COMMITTER_EMAIL`, then `EMAIL` |
| `ssh_key` | (empty) | Path to an SSH key. When empty, ssh uses ~/.ssh/config. Only `~` and `~/...` are expanded; any other leading `~` is a config error |
| `validate_before_push` | `true` | Validate repository before pushing to AUR |
| `keywords` | (empty) | AUR search keywords, as a flow list `[a, b]` or a space- or comma-separated value. Words are lowercased and de-duplicated; each must match `[a-z0-9][a-z0-9._+-]*`. When set, a successful push runs `ssh aur@aur.archlinux.org set-keywords <pkgbase> <words...>` (with `ssh_key` applied as for `help`). Empty or absent leaves the AUR keywords alone. See [AUR keywords](#aur-keywords) |
| `extra_files` | (empty) | Files in `aur/` that `aur-deploy` commits beside PKGBUILD, `.SRCINFO` and the install scriptlet, as a flow list `[a, b]` or a space- or comma-separated value. Each must be a plain file name matching `[A-Za-z0-9][A-Za-z0-9._+-]*` other than `PKGBUILD`. See [Extra files](#extra-files) |
| `prune_extra_files` | `false` | `true` or `false`. When `true`, `aur-deploy` runs `git rm` on each tracked root file of the clone that is no longer named: not `PKGBUILD`, not a dotfile, not an `install=`, `changelog=` or local `source=` entry of the incoming `.SRCINFO`, and not in `extra_files` or `package.local_sources`. See [Extra files](#extra-files) |

Deploy stops before copying if the name or email is still empty.

## Commands

### `aurgen aur-init`

Initialize a new AUR repository for your package.

```bash
aurgen aur-init
```

This command:
- Uses the package in `aur/.SRCINFO` (its pkgbase: `<name>-git` after `aurgen git`, `<name>` after `aurgen aur`, or the `pkgbase=` a hand-written `PKGBUILD.0` sets, which Git mode keeps), the same one aur-deploy deploys to; with no `.SRCINFO` yet it uses the configured package name. Run `aurgen aur` or `aurgen git` first to switch between the two. `aurgen aur-push` and `aurgen aur-deploy --rollback` read only the clone, so `--package <name>` or `--package <name>-git` picks the other one without regenerating
- Refuses a name that is empty, contains `/`, or starts with `.` (the name is one directory under `aur_repo_dir`)
- Creates the AUR repository directory if it doesn't exist
- Clones the AUR repository from `https://aur.archlinux.org/<name>.git` and sets the push URL to `ssh://aur@aur.archlinux.org/<name>.git`
- After a successful clone, probes `ssh -o BatchMode=yes -o ConnectTimeout=10 aur@aur.archlinux.org help`, adding `-i` when `ssh_key` resolves to a key file. Prints `AUR SSH: ok`, or one warning: `AUR SSH: permission denied: add your public key at https://aur.archlinux.org/account, or load the key into ssh-agent (ssh-add)`, `AUR SSH: host key verification failed: connect once with ssh aur@aur.archlinux.org to verify the key`, or `AUR SSH: unreachable:` plus the first line of ssh output. The probe does not fail initialization and does not accept an unknown host key
- `--dry-run` prints that clone and does not clone or connect. Confirming reinitialize does not delete the existing directory in a dry run; outside one, it moves the existing clone to a backup under `<aur_repo_dir>/.aur-init-backup.XXXXXX/`, clones again, restores the backup if `git clone` fails, and deletes the backup only after the fresh clone succeeds
- Ends with a `Next:` line naming the next command, keeping `-c <file>` when set: `aurgen aur-deploy` when `aur/PKGBUILD` and `aur/.SRCINFO` both exist, otherwise `aurgen aur` (or run `aurgen git` for a `-git` package), and `aurgen aur-init` after `--dry-run`. Declining to reinitialize an existing clone ends with the same line; a refused collision or a failed clone prints none

**Requirements:**
- Git must be installed
- An AUR SSH key is required to push. The clone uses https and does not need the key. After the clone, initialization reports whether SSH authentication works

### `aurgen aur-deploy`

Deploy your package to AUR.

```bash
aurgen aur-deploy
aurgen --dry-run aur-deploy
aurgen --dry-run --package demopkg aur-deploy --rollback
aurgen --package demopkg aur-deploy --rollback
aurgen --dry-run --package demopkg-git aur-deploy --rollback
aurgen --package demopkg-git aur-deploy --rollback
aurgen --message 'Rebuild for libfoo 3 ({version})' aur-deploy
aurgen --verify-build aur-deploy
```

`aurgen --dry-run aur-deploy` prints a per-file diff, each root `*.install` file that would be removed, and the commit message. Nothing is copied, committed, or pushed.

`aurgen aur-deploy --rollback` cleans dirty/untracked files and rewinds only unpushed local commits in the local AUR clone back to its upstream tracking branch (`@{u}`), leaving pushed upstream commits intact. It refuses to rewrite commits when no valid `@{u}` tracking branch exists, and `--dry-run` previews planned resets without mutating the clone. It rolls back the clone `aur/.SRCINFO` names; `--package <name>` or `--package <name>-git` rolls back that sibling clone instead, and any other name is refused. To recover a refused deploy, push or pull, always pass the `--package` of the clone the error named, together with the `-c <file>` the refused run used: a refused `aurgen --pull --deploy git` stops before `aur/` is regenerated, so `aur/.SRCINFO` can still name `<name>`, and a rollback without `--package` then resets the release clone and deletes its untracked files while the refused `<name>-git` clone stays diverged.

This command:
- Ensures PKGBUILD and .SRCINFO exist (run `aurgen aur` first if needed)
- Checks if AUR repository exists (initializes if missing)
- Fetches `origin` in an existing clone and refuses to deploy, before anything is copied, when the clone is behind `origin/master` (always `origin`'s `master`, whatever the local branch tracks); when the clone has also diverged with unpushed commits, it fails with a diverged error naming `aurgen aur-deploy --rollback` with the `--package` that pins the refused clone. This happens when you deploy from two machines or with a co-maintainer: run `aurgen [-c <file>] --package <package> aur-pull` rather than the `git -C <path> pull --ff-only` the error quotes, since `aur-pull` fast-forwards to `origin`'s `master` and never replaces an ignored local file (if diverged, first preview with `aurgen [-c <file>] --dry-run aur-deploy --rollback --package <package>` and roll back with `aurgen [-c <file>] aur-deploy --rollback --package <package>`; see **AUR clone is behind origin** under [Troubleshooting](#troubleshooting)), then `aurgen [-c <file>] --deploy aur` for a release package, or `aurgen [-c <file>] --deploy git` for a `-git` package, so the pkgrel is read from the updated clone (both modes read it; see [Reviewing a Pulled VCS Release](USAGE.md#reviewing-a-pulled-vcs-release) for what `git` mode does not reconcile); keep `-c <file>` on each `aurgen` command when the refused run used it. A refused standalone `aurgen [-c <file>] aur-deploy` of reviewed hand edits is recovered without regenerating, as in [Recovering a Refused Reviewed Deploy](USAGE.md#recovering-a-refused-reviewed-deploy). When the fetch fails (offline), a warning is printed and the check uses the last fetched state. That needs an earlier fetch: while `origin` cannot be reached, a clone without a fetched `origin/master`, as before a first deploy, is refused with `Cannot verify ancestry in <path>: origin could not be reached ...`, with `auto_push: false` too, and nothing is copied or committed; retry with a connection
- Refuses to deploy, before anything is copied, when `epoch` and `pkgver` equal those `origin`'s `master` publishes and `pkgrel` is lower, since pacman would treat the package as older. The error names both versions: raise `pkgrel` above the published one in `aur/PKGBUILD` and run `aurgen [-c <file>] aur-deploy` (another `aurgen git` would drop the edit). Unpushed commits in the clone do not count as published. `--dry-run` applies the same rule to the last fetched state without fetching
- Copies PKGBUILD, .SRCINFO, and the file named by `install=`. The file is read beside the PKGBUILD being deployed, otherwise from `aur/`, where a generated scriptlet is written. A path, a leading `.`, or a missing file stops the deploy
- Refuses to deploy when `.SRCINFO` has a `SKIP` checksum for a downloaded (`http`, `https`, or `ftp`) source; run `aurgen aur` so the checksum is pinned. `SKIP` stays valid for `git+` sources and for signature files (`.sig`, `.sign`, `.asc`), which makepkg itself leaves as `SKIP` because gpg verifies them
- With `--verify-build`, after every other check passes and before anything is copied into the clone, copies the files it would commit into a scratch directory under `TMPDIR`, builds them with `makepkg -sf` (or `makechrootpkg -c -r` when `AURGEN_CHROOT_DIR` is set; `--nocheck` and `AURGEN_MAKEPKG_FLAGS` apply) and runs `namcap` on every built package except the `-debug` one makepkg adds. A failed build or a namcap `E:` finding stops the deploy with the clone unchanged and no commit. Sources come from `SRCDEST` (`aur/` unless set); the packages and the build tree (`BUILDDIR`) stay in the scratch directory, which is removed afterwards, so trees an earlier build left in your `BUILDDIR` are kept. `--dry-run` reports that the build would run and builds nothing. `aurgen --deploy --verify-build aur` and `aurgen --deploy --verify-build git` run the same check
- Commits changes with the configured commit message, or with `--message TEXT` (`AURGEN_COMMIT_MESSAGE`) for this deploy only; the config file is not changed. Both take the same placeholders (`{version}` is `[epoch:]pkgver-pkgrel` from `.SRCINFO`, with `epoch:` only when the package sets one; `{pkgname}` is the AUR package name, `{pkgver}`, `{pkgrel}` and `{epoch}` are the single `.SRCINFO` fields, `{epoch}` empty when unset; any other `{word}` stays as written)
- When `auto_push` is true, pushes the validated commit by its id with `git push origin <commit>:refs/heads/master` (the local branch name does not matter). A commit made in the clone after validation is not published
- When the files match the checkout, so the new commit is empty, and an earlier commit is still unpushed, pushes that commit instead
- After a successful push, prints the version the AUR website reports (`AUR web: ...`). A package the index has not listed yet says the index can lag a few minutes
- With `--json`, prints one JSON line on stdout after a successful run and sends everything else (git output, the dry-run diff, the `AUR web:` line) to stderr: `package`, `version` (`[epoch:]pkgver-pkgrel` from the deployed `.SRCINFO`), `committed` (whether this run created a commit), `commit` (the clone's `HEAD`, or `null` when it has none), `pushed` (whether this run pushed) and `dry_run`. A run that only pushes an earlier unpushed commit reports `committed: false, pushed: true`; `auto_push: false` reports `pushed: false`. A failed run prints no document and exits non-zero. `--json` cannot be combined with `--rollback`

**Requirements:**
- PKGBUILD and .SRCINFO must exist (run `aurgen aur` first)
- Git must be installed
- With `--verify-build`: `makepkg` and `namcap` (and `makechrootpkg` with `AURGEN_CHROOT_DIR`)
- SSH access to AUR (if auto-push is enabled)

### `aurgen aur-push`

Push an already-committed local AUR clone to `aur.archlinux.org`.

```bash
aurgen aur-push
aurgen --dry-run aur-push
```

This command:
- Uses the package in `aur/.SRCINFO` (or the configured package name when `.SRCINFO` is absent) and requires an existing clone under `aur_repo_dir`
- Exits `0` with `Nothing to push` when `HEAD` is not ahead of `origin/master` (always `origin`'s `master`, whatever the local branch tracks, since the push always goes to `refs/heads/master` on `origin`); a fresh clone with a local `HEAD` and no `origin/master` counts as ahead
- For a pending push, `--dry-run` checks the clone and push URL, then queries the upstream branch with `git ls-remote`. It uses local commit history to report divergence or count the commits to push. The clone's refs, `FETCH_HEAD`, and index stay intact
- If the remote query fails or the clone lacks the history needed to verify ancestry, the preview exits with an error. Fetch the upstream and retry the preview. A first push to a missing remote branch includes all local commits reachable from `HEAD`
- Refuses to push when tracked files in the clone have uncommitted modifications
- A real push validates PKGBUILD and `.SRCINFO` when `validate_before_push` is `true`, then pushes the validated commit by its id with `git push origin <commit>:refs/heads/master` (applying `ssh_key` if configured)
- After a successful push, prints the `AUR web:` status line from the AUR RPC
- With `keywords` set, sets the AUR keywords after a successful push. With `Nothing to push` it sets them only when the AUR RPC lists the package with a different `Keywords` set, so a keywords-only config change is applied by `aurgen aur-push`. See [AUR keywords](#aur-keywords)
- With `--json`, prints one JSON line on stdout after a successful run, everything else on stderr: `package`, `commit` (the clone's `HEAD`, or `null`), `pushed` (`false` for `Nothing to push` and for `--dry-run`) and `dry_run`. A failed run prints no document and exits non-zero

**Requirements:**
- Existing local AUR clone with committed changes (for example after `aurgen aur-deploy` with `auto_push: false`)
- Git and SSH access to AUR

### `aurgen aur-pull`

Fast-forward a local AUR clone to what a co-maintainer or another workstation pushed to the AUR.

```bash
aurgen aur-pull
aurgen --dry-run aur-pull
aurgen --json --package <name>-git aur-pull
```

This command:
- Uses the package in `aur/.SRCINFO` (or the configured package name when `.SRCINFO` is absent), or the `<name>` / `<name>-git` sibling `--package` names, and takes the same per-package clone lock as `aur-deploy` and `aur-push`. A writable clone under a read-only `aur_repo_dir` still pulls: an existing shared lock is honored, and when none can be created the pull locks through `aurgen-pull.lock` in the clone's Git directory
- Refuses a missing or symlinked clone, a leftover `index.lock`, a rebase, `git am`, merge, cherry-pick or revert in progress (with its `--abort` / `--continue` hint), uncommitted changes to tracked files and a detached `HEAD`, before it contacts `origin`
- Fetches `master` from `origin` into `origin/master` (applying `ssh_key` if configured, with the clone isolated from a calling Git hook's environment) and fast-forwards `HEAD` with `git merge --ff-only --no-overwrite-ignore`, so an ignored local file (a patch being prepared) is never replaced by an incoming one; an unborn branch takes `origin`'s `master` as it is
- Exits `0` without changes when `HEAD` already contains `origin`'s `master` (an ahead clone is told to run `aurgen aur-push`) or when `origin` has no `master` yet
- Exits non-zero for a diverged clone, naming the rollback preview and `aurgen aur-deploy --rollback` (with the run's `-c <file>` and `--package <name>`, when given) to drop the local commits before pulling again; keep that `--package`, since without it the rollback resets the clone `aur/.SRCINFO` names
- `--dry-run` queries `origin` with `git ls-remote` under a read-only lock and leaves the clone's refs, `FETCH_HEAD` and index intact. A tip already in the clone is counted (`Would fast-forward <path> by N commit(s)`) or reported as diverged; a tip not fetched yet is previewed as a fast-forward when the last fetched `origin/master` contains `HEAD` (the AUR refuses non-fast-forward pushes), and otherwise the preview exits non-zero and leaves the decision to the real run
- With `--json`, prints one JSON line on stdout after a successful run, everything else on stderr: `package`, `previous_commit` and `commit` (the clone's `HEAD` before and after the run, `null` on an unborn branch), `updated`, `pulled_commits` (`null` when a preview cannot count unfetched commits) and `dry_run`, plus `before`, `after` and `commits` as aliases of the first three for older scripts. A failed run prints no document and exits non-zero

To pull, regenerate and deploy in one command, pass `--pull` to `aur`: `aurgen --pull --deploy aur` runs this pull before `aur/` is cleaned, skips a clone that does not exist yet, and stops before `aur/` is touched when the pull is refused. `aurgen --pull --deploy git` does the same for the `<name>-git` clone: `git` mode reads the `pkgrel` from the pulled clone as `aur` does, as in [Reviewing a Pulled VCS Release](USAGE.md#reviewing-a-pulled-vcs-release). The rollback and pull a refused `--pull` prints keep `--package`, because `aur/.SRCINFO` can still name the other package: run them as printed. `aur-deploy` takes no `--pull`, since it would deploy `aur/` files generated from the older `pkgrel`. `--pull` names its clone after the configured package (`<name>` or `<name>-git`), not after the recipe's `pkgbase`: when a hand-written `PKGBUILD.0` sets another `pkgbase`, run `aurgen [-c <file>] aur-pull` (checked as under [AUR clone is behind origin](#common-issues)) and then `aurgen [-c <file>] --deploy aur` without `--pull` (for a VCS recipe `aurgen [-c <file>] git`, which reads the `pkgrel` the same way, then `aurgen [-c <file>] aur-deploy`), keeping the refused run's `-c <file>` on every command. See [USAGE.md](USAGE.md#--pull).

**Requirements:**
- Existing local AUR clone (from `aurgen aur-init` or `aurgen aur-deploy`)
- Git and SSH access to AUR

### `aurgen aur-status`

Check the status of your AUR repository.

```bash
aurgen aur-status
aurgen --diff aur-status   # Show unified diffs against the local AUR clone
aurgen --json aur-status   # Print machine-readable JSON status on stdout
```

This command displays:
- Repository existence status
- Git working directory status
- Remote branch status (and a `Behind: <N> commit(s) behind upstream; run git -C ... pull --ff-only` line, or `Behind: <N> commit(s) behind upstream and <M> unpushed: the clone has diverged; run aurgen aur-deploy --rollback [--package <name>], then git -C <path> pull --ff-only` when unpushed commits exist, plus `"behind_count"` alongside `"ahead_count"` in `--json`)
- Current AUR integration configuration
- Uses the package in `aur/.SRCINFO` (its pkgbase: `<name>-git` after `aurgen git`, `<name>` after `aurgen aur`, or the `pkgbase=` a hand-written `PKGBUILD.0` sets, which Git mode keeps), the same one aur-deploy deploys to; with no `.SRCINFO` yet it uses the configured package name. Run `aurgen aur` or `aurgen git` first to switch between the two. `aurgen aur-push` and `aurgen aur-deploy --rollback` read only the clone, so `--package <name>` or `--package <name>-git` picks the other one without regenerating
- A Version line when both the generated `.SRCINFO` and the AUR checkout's `.SRCINFO` have `pkgver` and `pkgrel`: `Version: AUR <pkgver>-<pkgrel>, generated <pkgver>-<pkgrel> (up to date)` or `(deploy pending)`. When both versions match, it also compares the two `.SRCINFO` files, the `install=` scriptlet and the `PKGBUILD`, and reports `(deploy pending; only metadata differs)`, `(deploy pending; install scriptlet differs or is missing)` or `(deploy pending; PKGBUILD differs)` when one of them differs. A file listed in `extra_files` that differs from the clone or is missing adds `extra file <name> differs or is missing`, whatever the versions
- An `AUR web:` line from the AUR RPC (`https://aur.archlinux.org/rpc/v5/info/<pkgname>`), shown even when there is no local AUR clone. It needs `curl` and `jq`. Without them the line is omitted. When the package is not on the AUR it prints `AUR web: not published`; when the request fails it prints `AUR web: unavailable`. A package flagged out of date gets ` (flagged out of date since <YYYY-MM-DD>)` and an orphaned one ` (orphaned)`. `--json` reports the same facts as `"aur_out_of_date"` (the flag date, or `null`) and `"aur_orphaned"` (`true`, `false`, or `null` when unknown)
- A `GitHub release: <tag> (tarball: <state>, signature: <state>)` line when `package.source` is `release` (the default), `aur/.SRCINFO` has `pkgver`, and `remote.origin.url` is a GitHub repository. Takes `<tag>` from the `/releases/download/<tag>/` URL in the `.SRCINFO` source (falling back to the local `v<pkgver>` or `<pkgver>` tag when no such URL exists) and checks `<pkgname>-<pkgver>.tar.gz` and its `.sig`/`.asc` detached signature with `asset_exists` (`gh release view`, falling back to `curl -I`), reporting each as `present`, `missing`, or `unknown` (offline or failed probe) without failing `aur-status` or changing its exit codes. `--json` includes `"github_release": {"tag": "<tag>", "tarball": "<state>", "signature": "<state>"}` (or `null` when not applicable, such as `package.source` `archive` or `signed-tag`)
- A `Release: <version> is not packaged yet; run aurgen aur` line (and `"release_pending": "<version>"` in `--json`, otherwise `null`) when the project's version (its latest version tag, or `VERSION` in a project without tags) is newer than the generated `pkgver` (checked with `vercmp`; never for a `-git` package)
- An `Index lock: <path> is left over ...` line when the clone has a leftover `.git/index.lock`, and a `Push URL: <url> does not accept pushes; run: git -C <path> remote set-url --push origin ssh://aur@aur.archlinux.org/<pkgname>.git` line when its push URL is the anonymous https URL (`"index_lock"` and `"https_push_url"` in `--json`, otherwise `null`); `aur-deploy` and `aur-push` refuse both, and neither changes the exit code
- An `Operation: <op> in progress; run git -C <path> <op> --abort to cancel it, or resolve the conflicts and run git -C <path> <op> --continue` line when a `git pull`, `git rebase`, `git merge`, `git am`, `git cherry-pick` or `git revert` in the clone stopped on a conflict (`"git_operation"` in `--json`: `"rebase"`, `"am"`, `"merge"`, `"cherry-pick"`, `"revert"`, otherwise `null`); it does not change the exit code. Use git's own `--abort` or `--continue` first; `--abort` can fail when a resolved file was edited again after staging. `aurgen aur-deploy --rollback` cannot end a rebase (it leaves `HEAD` detached, without `@{u}`) or a `git am`; for a merge, cherry-pick or revert on the branch, its reset still clears the operation, but it also discards every unpushed commit and uncommitted change. `aurgen doctor` reports the same state as `[WARN] AUR clone operation`, and keeps its rollback hint only for a merge, cherry-pick or revert
- Exits `0` when up to date or when no local clone exists, and exits `3` when a deploy is pending, a newer project version is not packaged yet, or the local clone has commits ahead of `origin/master` (the commits `aur-push` would publish, whatever the local branch tracks; `@{u}` is used only when `origin/master` has not been fetched). A clone that is only behind its upstream still exits `0`; the `Behind:` line is the signal to pull

## Workflow

### Complete AUR Deployment Workflow

1. **Prepare your package**:
   ```bash
   aurgen aur
   ```
   This generates PKGBUILD and .SRCINFO files. Go on only when it exits `0`: a failed run restores
   the previous PKGBUILD and .SRCINFO, which can be an older release or the `-git` package.

2. **Initialize AUR repository** (first time only):
   ```bash
   aurgen aur-init
   ```
   This sets up your local AUR repository.

3. **Deploy to AUR**, after reviewing the files in `aur/`:
   ```bash
   aurgen aur-deploy
   ```
   This deploys whatever `aur/` holds, so never run it after a failed step 1: it would publish
   the restored files.

### Alternative: One-Step Deployment

You can also run the complete workflow in sequence. The `&&` stops the deploy when generation
fails, so the restored files of a previous run are never published:

```bash
aurgen aur && aurgen aur-deploy
```

Or in one run, with the same steps (a failed generation exits before the deploy):

```bash
aurgen --deploy aur
```

With `--dry-run`, only the one-step `aurgen --dry-run --deploy aur` previews the freshly generated PKGBUILD; a separate `--dry-run aur-deploy` previews the files in `aur/`.

### VCS (`-git`) Package Workflow

`aurgen git` names the package `<name>-git`, and with a generated `PKGBUILD.0` its `.SRCINFO`
`pkgbase` follows. A hand-written `PKGBUILD.0` that sets `pkgbase=` keeps that line, and the deploy
goes to the clone it names, so check the base between generation and deploy:

```bash
root=$(git rev-parse --show-toplevel) &&
aurgen git &&
grep -q '^pkgbase = .*-git$' "$root/aur/.SRCINFO" &&
aurgen aur-deploy
```

aurgen works from the Git root, so the check reads `aur/.SRCINFO` there too and the workflow runs
from any directory of the project.

When the check stops the workflow, nothing was deployed: correct the release base as in
[USAGE.md](USAGE.md#correcting-a-release-package-base) and deploy then. With such a template, do not
use `aurgen --deploy git`, which deploys before the base can be checked.

`aurgen git` reads the published `pkgrel` from the `<name>-git` AUR clone, as `aur` does, but only
at the same `pkgver`. The deploy refuses a `pkgrel` below the published one at the same version, but
not an older `pkgver`: when a co-maintainer's release has another `pkgver` or `epoch`, compare the
versions before the deploy, as in
[Reviewing a Pulled VCS Release](USAGE.md#reviewing-a-pulled-vcs-release).

### Scheduled Release Check

`aur-status --json` exits `3` whenever something is pending, and its `release_pending` field names a
version that was tagged (or written to `VERSION`) but never packaged. A timer or CI job can use that
to release and deploy without a person in the loop.

The job needs a persistent project checkout whose `aur/` outputs survive between runs, and an
existing AUR clone (`aurgen aur-init`). A fresh CI checkout has neither: `aur/PKGBUILD` and
`aur/.SRCINFO` are git-ignored, and with no AUR clone `aur-status` exits `0`, so the job does
nothing. Give the job a checkout of its own: the script deploys only what it generated itself, so
outputs left by a hand-run `aurgen aur`, `aurgen git` or `aurgen local` are not published, but they
are replaced when the next release is generated. `release_pending` reads the checkout's local tags
(or its local `VERSION`), so the script first updates the checkout with
`git pull --ff-only --force --tags`: the checkout must track the release branch, a pull that cannot
fast-forward ends the job non-zero, and `--force` lets an upstream tag that was moved replace the
local one instead of failing every run. That pull needs git read access to the project's remote
without a prompt (an SSH key the job can use, or `gh auth setup-git` for an HTTPS remote), and a
run that cannot reach the remote ends non-zero. Before pulling, the script discards its own changes
to a tracked `.gitattributes`: `aurgen aur` rewrites the export-ignore block there whenever the
tracked files changed, and that local edit would otherwise stop the pull once upstream commits its
own version; the next `aurgen aur` writes the block again. Before releasing a pending version, the script
previews it with `aurgen --dry-run aur`, which uploads nothing and leaves `aur/PKGBUILD` and
`aur/.SRCINFO` alone, and compares two versions with `release_pending`: the one in the JSON output,
which names the release tag and tarball, and the `pkgver` in `aur/dry-run/.SRCINFO`, which `makepkg`
evaluated from the whole recipe. It stops non-zero, before any upload, when either differs (a
`PKGBUILD.0` without a version stamp keeps a stale `pkgver=`, or a later line assigns `pkgver`
again). After the real run it checks the JSON output and `aur/.SRCINFO` in the same way and stops
before writing its marker or deploying; the GitHub release exists by then, so review it together
with `aur/`. `release_pending` is only
computed when the generated `aur/.SRCINFO` exists, so the script also regenerates when
`generated_version` is null (after `aurgen clean`, for example); it then reads the expected version
from `aurgen --json config detect` before generating, and a version taken from a tag or `VERSION`
must match in the same way. A detection it cannot read, a missing or unknown
version source, or a tag or `VERSION` source without a version ends the job non-zero before
generating; an empty `VERSION` file and the fallback version name no release, so nothing is
previewed or compared, as in `aur-status`. It keeps checksums of the release inputs it generated in
`aur/.scheduled-release` until `aur-deploy` succeeds, so a deploy that failed on an earlier run is
retried rather than skipped. Those inputs are the files `aur-deploy` publishes or reads from `aur/`:
the PKGBUILD, the `aurgen.install.yaml` configuration, the install scriptlets `.SRCINFO` names, and
the `extra_files` and `local_sources` the configuration lists (read with
`aurgen --json config show effective`), hashed through symlinks. The marker also records the resolved
`aur_integration` settings from that command, so a retry notices another clone directory or push
setting even when it comes from outside `aur/`: a configuration selected with `AURGEN_CONFIG_FILE`,
or a changed `XDG_DATA_HOME`. Other files in `aur/`, such as `PKGBUILD.HEADER` or a README, are not
inputs, and `.SRCINFO` is left out because `aur-deploy` regenerates it from the PKGBUILD. A retry
deploys only when all inputs and settings still match; a marker written before the settings were
recorded does not match either. If a later update changed one of them, for example a tracked install
scriptlet, while the PKGBUILD stayed the same, the old recipe would go out with files from another
revision, and with other settings it could go to another clone. The retry then stops non-zero,
keeps the marker and deploys nothing. The marker also records the checkout revision the release was
generated from, and the refusal names it, so `git diff <revision>` shows what the updates changed.
The revision is not compared: commits that change no input leave the retry free to deploy. Review
`aur/`, deploy or regenerate by hand, then remove the marker. A new pending release replaces the
marker by itself. A marker an earlier version of this script left holds a copy of the PKGBUILD
instead of checksums; while it still matches `aur/PKGBUILD` the job stops non-zero and keeps
it, since its inputs cannot be checked. Review `aur/`, then run
`aurgen --non-interactive aur-deploy` by hand and remove the marker, or remove the marker and let
the next release regenerate:

```bash
#!/bin/bash
# Run from a persistent project checkout dedicated to this job, with an existing AUR clone. Needs
# git read access to the project's remote without a prompt (an SSH key the job can use, or
# `gh auth setup-git`), a usable GPG signing key, gh logged in to github.com, and SSH access to the
# AUR (see AUR Setup Requirements below).
set -euo pipefail
marker=aur/.scheduled-release   # revision, inputs and deploy settings of the release not yet deployed
status=0
# What aur-deploy publishes or reads from aur/: the PKGBUILD, the configuration, the install
# scriptlets .SRCINFO names, and the configured extra files and local sources, hashed through
# symlinks. A listed file that is missing is recorded as missing. Deploy regenerates .SRCINFO itself.
# The resolved deploy settings come first: they select the clone, wherever they are configured.
release_inputs() {
    local effective names name
    effective=$(aurgen --json config show effective) || return
    jq -r '.aur_integration | to_entries[] | "aur_integration.\(.key) \(.value | tojson)"' <<< "$effective" || return
    names=$(jq -r '.package.local_sources[]?, .aur_integration.extra_files[]?' <<< "$effective") || return
    if [[ -f aur/.SRCINFO ]]; then
        names+=$'\n'$(sed -n 's/^[[:space:]]*install = //p' aur/.SRCINFO) || return
    fi
    printf '%s\n' PKGBUILD aurgen.install.yaml "$names" | LC_ALL=C sort -u | while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        if [[ -f "aur/$name" ]]; then sha256sum -- "aur/$name" || return; else printf 'missing  aur/%s\n' "$name"; fi
    done
}
# Usage: check_version <aurgen --json aur output> <.SRCINFO it wrote>. The JSON version names the
# release tag and tarball; the pkgver makepkg evaluated into .SRCINFO is what the AUR gets.
check_version() {
    local built effective
    built=$(jq -r '.version // empty' <<< "$1") || return   # [epoch:]pkgver-pkgrel
    built=${built#*:}
    built=${built%-*}
    effective=$(sed -n 's/^[[:space:]]*pkgver = //p' "$2") || return
    [[ "$built" != "$expected" || "$effective" != "$expected" ]] || return 0
    echo "aur packaged ${built:-no version} (pkgver ${effective:-missing} in $2), not $expected: stale or reassigned pkgver= in a PKGBUILD.0 without a version stamp?" >&2
    return 1
}
inputs=""
# aurgen aur rewrites a tracked .gitattributes; drop that edit so the pull can fast-forward.
git diff --quiet HEAD -- .gitattributes || git restore --staged --worktree -- .gitattributes
git pull --ff-only --force --tags    # see tags and VERSION bumps pushed from elsewhere
json=$(aurgen --json aur-status) || status=$?
(( status == 0 )) && exit 0      # up to date, or no AUR clone to deploy into
(( status == 3 )) || exit "$status"
pending=$(jq -r '.release_pending // empty' <<< "$json")
generated=$(jq -r '.generated_version // empty' <<< "$json")
if [[ -n "$pending" || -z "$generated" ]]; then
    expected=$pending
    revision=$(git rev-parse HEAD)
    if [[ -z "$generated" ]]; then
        # Without a generated .SRCINFO aur-status leaves release_pending null: ask for the version.
        detected=$(aurgen --json config detect)
        # jq -e fails on unreadable output, a missing source and a tag or VERSION without a value.
        source_kind=$(jq -er '.version.source | strings' <<< "$detected") ||
            { echo "aurgen config detect reported no version source" >&2; exit 1; }
        case $source_kind in
            tag|version-file)
                expected=$(jq -er '.version.value | strings | select(. != "")' <<< "$detected") ||
                    { echo "aurgen config detect reported no version for source $source_kind" >&2; exit 1; } ;;
            empty-version-file|fallback) ;;   # names no release, as in aur-status: nothing to compare
            *) echo "aurgen config detect reported an unknown version source: $source_kind" >&2; exit 1 ;;
        esac
    fi
    # Keep the JSON in a variable: a file in the checkout could overwrite one the project tracks.
    if [[ -n "$expected" ]]; then
        # The real run uploads to GitHub, so check the version on a preview first.
        preview=$(aurgen --non-interactive --no-wait --json --dry-run aur)
        check_version "$preview" aur/dry-run/.SRCINFO
    fi
    release=$(aurgen --non-interactive --no-wait --json aur)   # tag, tarball URL, uploads
    if [[ -n "$expected" ]]; then check_version "$release" aur/.SRCINFO; fi
    inputs=$(release_inputs)
    printf 'revision %s\n%s\n' "$revision" "$inputs" >| "$marker"
fi
if [[ -f "$marker" && -f aur/PKGBUILD ]] && cmp -s -- "$marker" aur/PKGBUILD; then
    # A PKGBUILD copy an earlier version of this script left: its other inputs cannot be checked.
    echo "$marker holds a PKGBUILD copy from an earlier version of this job, not checksums of its inputs:" >&2
    echo "review aur/, then run aurgen --non-interactive aur-deploy by hand and remove $marker, or remove it to regenerate on the next release" >&2
    exit 1
fi
# The PKGBUILD this job generated is still in place: deploy it only with the inputs it was made with.
if [[ -f "$marker" && -f aur/PKGBUILD ]] && grep -Fxq -- "$(sha256sum -- aur/PKGBUILD)" "$marker"; then
    [[ -n "$inputs" ]] || inputs=$(release_inputs)
    # The revision only helps a review: commits that change no input do not block the retry.
    recorded=$(sed '/^revision /d' "$marker")
    if [[ "$inputs" != "$recorded" ]]; then
        echo "aur/ or the deploy settings changed since this job generated the release (a pulled install scriptlet, extra file or configuration, or another clone directory?):" >&2
        diff <(printf '%s\n' "$recorded") - <<< "$inputs" >&2 || true
        sed -n 's/^revision \(.*\)/the release was generated from revision \1 (git diff \1 shows the tracked changes since)/p' "$marker" >&2
        echo "review aur/ and the settings, deploy or regenerate by hand, then remove $marker" >&2
        exit 1
    fi
    aurgen --non-interactive aur-deploy   # a failure keeps the marker, so the next run retries
fi
rm -f "$marker"                      # deployed, or aur/ now holds files this job did not generate
aurgen --non-interactive aur-push    # pushes deployed commits; with nothing to push it says so
```

Any failing step (a diverged clone, validation, signing) ends the script non-zero, so the timer or
CI job reports it. `aurgen --json aur` prints `package`, `version`, `release_tag`, `tarball_url`,
`release` and `uploaded` (see [USAGE.md](USAGE.md#--json)). This job keeps the deploy as its own step
so a failed deploy can be retried without a new release; a job that does not need the retry can run
`aurgen --json --deploy aur` (or `aurgen --json --deploy git`), which prints one document with the
mode's fields and a nested `deploy` object, and nothing when either step fails. `aurgen --json aur-deploy` and `aurgen --json aur-push`
report `committed`, `commit` and `pushed`, so a wrapper can tell a new commit from "nothing to
commit" and a pushed commit from one `auto_push: false` left in the clone.

## AUR Setup Requirements

Before using AUR integration, you must:

1. **Create an AUR account** at https://aur.archlinux.org/
2. **Add your SSH public key** to your AUR account
3. **Configure SSH** to use your AUR SSH key

### SSH Configuration

Add to your `~/.ssh/config`:

```
Host aur.archlinux.org
    IdentityFile ~/.ssh/aur
    User aur
```

### Testing SSH Access

Test your SSH access:

```bash
ssh aur@aur.archlinux.org help
```

You should see AUR help information if your SSH key is properly configured.

`aur-init` runs that command non-interactively after a successful clone (`BatchMode=yes`, `ConnectTimeout=10`, and `-i` when `ssh_key` is set). A working key prints `AUR SSH: ok`. A failure prints a warning and initialization still succeeds. An unknown host key is reported, not accepted. `--dry-run` does not connect.

### Extra files

An AUR repository can need files beyond PKGBUILD, `.SRCINFO` and the install scriptlet: a patch or other local `source=` entry, a `changelog=` file, or a LICENSE for the packaging sources. List their names in `aur_integration.extra_files` and keep the files in `aur/`:

```yaml
aur_integration:
  extra_files: [fix.patch, LICENSE]
```

`aur-deploy` copies each one into the clone and commits it with PKGBUILD and `.SRCINFO`, so a `.SRCINFO` that names `source = fix.patch` passes the local-source check. A `.gitignore` in the clone does not block it: the deploy stages the files it selected with `git add -f`. Each name must resolve to a regular file inside the project; a missing file stops the deploy before anything is copied, in a `--dry-run` too. A name that `install=` already stages is staged once. The same refusals as for PKGBUILD apply in the clone: a symlink, an untracked file at the same path, or an assume-unchanged or skip-worktree flag stops the deploy. `--dry-run` prints `new file: <name>` or the file's diff, and `aur-status` reports `deploy pending; extra file <name> differs or is missing` (exit 3) until the clone matches `aur/`. `aurgen doctor` resolves the list the same way in an `AUR extra files` check: `[PASS]` with the names, or one `[FAIL]` per file that is missing or resolves outside the project, and exit 1. It is silent without the key or when the configuration is invalid.

A file that `source=` should list, such as a patch applied in `prepare()`, belongs in `package.local_sources` instead: generation then writes it into `source=` with its `b2sums=` entry, and deploy, `--verify-build`, `aur-status` and `doctor` handle it as an extra file, so it is not listed twice (see [PKGBUILD-GENERATION.md](PKGBUILD-GENERATION.md#package-section)). `doctor` names the key in a failure (`listed in package.local_sources`).

By default a name dropped from the list is not deleted from the clone: remove it there with `git rm` and commit. A dropped root `*.install` file is the exception: unless the incoming `.SRCINFO` names it as `install=`, `changelog=` or a local `source=` entry, the next deploy removes it with `git rm` as a stale install scriptlet, still deleted even when `prune_extra_files` is `false`, and `aur-status` reports `deploy pending; stale install scriptlet <name> will be deleted` (exit 3). With `aur_integration.prune_extra_files: true`, the deploy does that itself, the way it deletes a stale `*.install` scriptlet: a tracked root file of the clone that is not `PKGBUILD`, not a dotfile (`.gitignore`, `.nvchecker.toml` stay), not named by the incoming `.SRCINFO` as `install=`, `changelog=` or a local `source=` entry, and not listed in `extra_files` or `package.local_sources` is removed with `git rm` in the same commit. `--dry-run aur-deploy` prints `deleted file: <name>` and changes nothing, `aur-status` reports `deploy pending; dropped extra file <name> will be deleted` (exit 3) and `--diff` prints `Diff (<name>): pending deletion from AUR clone`. An assume-unchanged or skip-worktree flag on the file stops the deploy, and a failed commit restores it. Any value other than `true` or `false` is a config error. The generated `aur/.gitignore` ignores everything in `aur/` except the config, so track the files in the project with `git add -f aur/<name>`.

### AUR keywords

AUR search keywords are not part of PKGBUILD or `.SRCINFO`: the AUR sets them through its web page or `ssh aur@aur.archlinux.org set-keywords <pkgbase> <words...>`. With `aur_integration.keywords` set, `aur-deploy` (after its push) and `aur-push` run that command with the same ssh options and key as `help`. `aur-push` with `Nothing to push` runs it only when the AUR RPC lists the package and its `Keywords` differ from the configured set; an unpublished package or an unavailable RPC skips it. `--dry-run` prints `would set AUR keywords: ...` and connects to nothing. A failed call prints a warning naming the command to run by hand; the push already succeeded, so the exit status and the `--json` document do not change. Without the key nothing is called.

`aurgen --online doctor` runs the same probe as its `AUR SSH auth` check, then an `AUR package` check that says who owns the package name before anything is uploaded. It compares the AUR RPC `Maintainer` with `ssh aur@aur.archlinux.org list-repos` (the package bases your account maintains, sent with the same ssh options and key as `help`): `[PASS]` when the name is yours, `[INFO]` when it is not published yet (the first push creates it), `[WARN]` with an `ssh aur@aur.archlinux.org adopt <name>` hint when it is orphaned, and `[WARN] maintained by <name>; a push is refused unless you are a co-maintainer` when another account owns it. It reports `[INFO] skipped (...)` when `curl` or `jq` is missing, the RPC fails, or the SSH probe is not `ok`, and never `[FAIL]`. Offline `doctor` makes no such call.

## Safety Features

### Validation

When `validate_before_push` is enabled, AURGen validates:
- PKGBUILD syntax (`bash -n PKGBUILD`)
- .SRCINFO syntax and required files exist
- .SRCINFO byte-matches `makepkg --printsrcinfo` from the clone's PKGBUILD before push
- .SRCINFO defines non-empty `pkgbase`/`pkgname` and pins checksums for non-VCS downloaded sources
- Any referenced `install=` script exists in the clone root and passes `bash -n`
- The clone's push URL is not the anonymous `https://aur.archlinux.org/...` URL, which cannot push (set it with `git remote set-url --push origin ssh://aur@aur.archlinux.org/<pkg>.git`)
- Every push URL of the clone's `origin` is the package's AUR repository, so a second push URL, such as a mirror, stops the push. `ssh://`, `git+ssh://`, `ssh+git://` and `aur@aur.archlinux.org:<pkg>.git` URLs are accepted, also through an `ssh_config` host alias. This check runs even when `validate_before_push` is off
- When `namcap` is installed, the clone's PKGBUILD has no namcap error (`E:` lines stop the push; `W:` lines are printed as warnings)

A leftover `.git/index.lock` stops `aur-deploy`, rollback, and any pending `aur-push`, including a push preview. Each reports the lock's path. Remove the file once no Git process is using the clone.

`aur-deploy` regenerates .SRCINFO from the PKGBUILD before copying it to the clone, and automatically rolls back copied/staged clone changes if an intermediate copy, stale `.install` removal, `git add`, or `git commit` step fails (leaving pre-existing files on an unborn repository intact).

### Dry Run Support

`aurgen --dry-run aur-deploy` prints a per-file diff, each root `*.install` file that would be removed, and the commit message. Nothing is copied, committed, or pushed.

`auto_push: false` still copies and commits in the local clone. The push is the step it skips. `aurgen aur-push` pushes that clone: validation when `validate_before_push` is enabled, the configured SSH key, and `git push origin <commit>:refs/heads/master` with the validated commit's id. A pending real push fetches origin and refuses a clone that has diverged (unpushed commits on a base origin has moved past), naming `aurgen aur-deploy --rollback` (with the `--package <name>` the push used, which the rollback needs to reset that clone rather than the one `aur/.SRCINFO` names) and `git pull --ff-only` as the way back; run `aurgen [-c <file>] --package <name> aur-pull` for that pull (see **AUR clone is behind origin** under [Troubleshooting](#troubleshooting)). Nothing ahead of `origin/master` (always `origin`'s `master`, whatever the local branch tracks) exits 0 without pushing. A missing clone exits non-zero. A tracked file changed in the clone but not committed also stops the push, since validation reads the files and the push sends the commit, not the checkout files: commit the change in the clone and rerun `aurgen aur-push` (keeping any `--package <name>` the refusal names), or discard it there (`git -C <path> restore --source=HEAD --staged --worktree -- <file>`, which drops a staged and an unstaged edit of that file and keeps unpushed commits, edits of other tracked files, and untracked files, except a file written at the path of a staged deletion: after `git rm <file>`, a new `<file>` shows as untracked but the restore replaces it with HEAD's copy, so move it aside first) before rerunning `aurgen aur-deploy`, which refuses a clone with uncommitted changes.

## Troubleshooting

### Common Issues

Every `aurgen` command in these recovery steps needs the `-c <file>` of the run that failed, written here as `aurgen [-c <file>] ...` where it matters most. A `-c` config can set its own `aur_repo_dir`, and without `-c` aurgen loads `aur/aurgen.install.yaml` (or runs the first-run import), so a recovery command without it acts on another clone: a rollback there resets that clone's unpushed commits and deletes its untracked files. The commands aurgen itself prints already keep `-c <file>`.

**SSH Authentication Failed**
- Ensure your SSH key is added to your AUR account
- Check SSH configuration in `~/.ssh/config`
- Test SSH access manually

**Repository Not Found**
- A package that is not on the AUR yet still clones as an empty repository
- Maintainer access is required before a push; `aurgen --online doctor` names the current maintainer in its `AUR package` check
- The package name comes from the PKGBUILD

**AUR clone is behind origin**
- Error: `[aur-integration] AUR clone <path> is behind origin; run git -C <path> pull --ff-only, then re-run aurgen aur --deploy`; for a `-git` package it ends `then re-run aurgen git --deploy (if the pulled release has another epoch or pkgver, run aurgen git first and check the versions aurgen aur-status prints)` instead: git mode takes `pkgrel` from the pulled clone but writes the `pkgver` of the local checkout, and the deploy compares `pkgrel` only at the same `pkgver`, so a co-maintainer's build at another version gets the [version review](USAGE.md#reviewing-a-pulled-vcs-release) first. When unpushed commits also exist, it fails with `[aur-integration] AUR clone <path> has diverged from origin ...; run aurgen aur-deploy --rollback --package <name>, then git -C <path> pull --ff-only and re-run aurgen aur --deploy`, with the same `-git` ending (with `aurgen -c <file>` when the run used `-c`; `--package` pins the clone when it is the configured package or its `-git` sibling). `aurgen aur-status` and `aurgen doctor` print their rollback and `aur-push` hints with the same `--package`
- These messages, and the `Behind:` line of `aurgen aur-status`, quote `git -C <path> pull --ff-only` as aurgen prints it. Do not run that plain pull: it follows the branch's upstream, which need not be `origin`'s `master`, and it replaces an ignored local file (a patch being prepared) when an incoming commit starts tracking the same path. Use `aurgen aur-pull` as below
- Another machine or a co-maintainer pushed since your last pull
- Preview the pull with `aurgen [-c <file>] --dry-run --package <package> aur-pull`, check that it names `<aur_repo_dir>/<package>`, then run `aurgen [-c <file>] --package <package> aur-pull`, and regenerate and deploy a release package with `aurgen [-c <file>] --deploy aur`, or a `-git` package with `aurgen [-c <file>] --deploy git`, as the error says (both modes read the pkgrel from the updated clone; for a `-git` release whose `pkgver` or `epoch` differs, see [Reviewing a Pulled VCS Release](USAGE.md#reviewing-a-pulled-vcs-release)). `aur-pull` always fast-forwards to `origin`'s `master` and refuses an incoming file that would replace an ignored local one, naming it and leaving the file and `HEAD` unchanged: move the file aside (`mv <aur_repo_dir>/<package>/<file> <somewhere-else>`) and rerun the same `aur-pull`
- Or pull and deploy in one command: `aurgen [-c <file>] --pull --deploy aur` when the refused clone is `<aur_repo_dir>/<name>`, which runs the same guarded pull and stops before `aur/` is touched when it is refused. When it is `<aur_repo_dir>/<name>-git`, run `aurgen [-c <file>] --pull --deploy git`, which reads the `pkgrel` from the pulled clone the same way. `--pull` picks its clone from the configured package name (`package.name`), never from the recipe: for a hand-written `PKGBUILD.0` whose `pkgbase` differs (configured `foo-bin`, `pkgbase=foo`), it fast-forwards `<aur_repo_dir>/foo-bin` (or skips it when it does not exist) while the run reads the published `pkgrel` from `<aur_repo_dir>/foo` and deploys there, so the deploy stops on the same behind clone after the release was prepared again. Recover such a clone with the standalone pull below instead
- A diverged clone needs a rollback first, pinned to the refused clone: preview with `aurgen [-c <file>] --dry-run aur-deploy --rollback --package <package>`, check that it names `<aur_repo_dir>/<package>`, then run `aurgen [-c <file>] aur-deploy --rollback --package <package>` and pull and deploy as above (`aur-pull` itself refuses a diverged clone and names this rollback). This works for the release clone (`<package>` is `<name>`) as well as for `<name>-git`. Never drop `--package`: a refused `aurgen --pull --deploy git` stops before `aur/` is regenerated, so `aur/.SRCINFO` can still name `<name>`, and a rollback without `--package` then resets the release clone and deletes its untracked files while the diverged `<name>-git` clone stays as it was
- When the refused package is neither the configured package nor its `-git` sibling, `--package` is refused (`--package must name <name> or <name>-git`) and the error prints no runnable rollback: the rollback and `aur-pull` pick the clone `aur/.SRCINFO` names: its `pkgbase`, else its first `pkgname` (pkgname-only metadata), else, when the file is absent, the configured package name, which is never such a package. Check that `aur/.SRCINFO` names it, literally: `grep -Fx 'pkgbase = <package>' aur/.SRCINFO` must match, or, when the file has no `pkgbase` line, the first `pkgname` line that `grep -m 1 -F 'pkgname = ' aur/.SRCINFO` prints must read exactly `pkgname = <package>` after its leading tab. Never use the pattern form `grep -x 'pkgbase = <package>' aur/.SRCINFO`: its `.` matches any character, so for `my.tool` it also accepts `pkgbase = myxtool`. A `--deploy aur` or `--deploy git` run refused as behind or diverged after its generation has already regenerated the file, a run refused by `--strict` has not, and a standalone `aurgen [-c <file>] aur-deploy` keeps the old file when refused: recover reviewed edits as described in the next item instead. When the check passes, the package is already selected: do not regenerate, since a successful `aur` or `git` run regenerates `aur/PKGBUILD`, dropping reviewed edits, and deletes the release tarball and signature that its startup cleanup finds in `aur/`. Only when it fails, regenerate `aur/.SRCINFO` for that package with the same `-c <file>` and without `--deploy` and check again. Then drop `--package` from the commands above: preview with `aurgen [-c <file>] --dry-run aur-pull` (or `aurgen [-c <file>] --dry-run aur-deploy --rollback` for a diverged clone) and run `aurgen [-c <file>] aur-pull` (or the rollback) only when the preview names `<aur_repo_dir>/<package>`. Regenerate and deploy afterwards with `aurgen [-c <file>] --deploy aur` without `--pull`, which reads the `pkgrel` from the updated clone (for a VCS recipe, run `aurgen [-c <file>] git`, which reads it the same way, then `aurgen [-c <file>] aur-deploy`); `--pull` would pull the configured package's clone instead, as described above. Keep the refused run's `-c <file>` on every one of these commands: without it they read the default configuration's `aur_repo_dir` and settings, so the preview, the pull and the deploy act on another clone
- After a refused standalone `aurgen [-c <file>] aur-deploy` of changes you reviewed in `aur/PKGBUILD`, do not regenerate: `aur/.SRCINFO` still names the package of the last generation, since the refused deploy computed the reviewed metadata in a temporary file, and `aurgen aur`, `aurgen git`, `--deploy` or `--pull` would rebuild `aur/PKGBUILD` from `PKGBUILD.0` and drop the reviewed changes, a changed `pkgbase` included. Write `aur/.SRCINFO` from the reviewed `aur/PKGBUILD` with `makepkg --printsrcinfo`, check that it names the refused package and that `aurgen [-c <file>] --dry-run aur-pull` names its clone, pull, reconcile the pulled `pkgrel` in `aur/PKGBUILD`, and run `aurgen [-c <file>] aur-deploy` again, as in [Recovering a Refused Reviewed Deploy](USAGE.md#recovering-a-refused-reviewed-deploy)
- When the clone has no valid upstream tracking branch, the rollback refuses (`No valid upstream tracking branch (@{u})`) and changes nothing; if its `master` was already pushed, set the upstream with the `git -C <path> branch --set-upstream-to=origin/master` the error prints and preview the rollback again

**Failed to push to AUR**
- Error: `[aur-integration] Failed to push to AUR`. After a deploy's own push (`aurgen --deploy aur`, `aurgen --deploy git`, or `aurgen aur-deploy` with `auto_push: true`) it is followed by `[aur-integration] The commit stays in <path>; run 'aurgen aur-push --package <name>' to retry` (with `aurgen -c <file>` when the run used `-c`); a failed `aurgen aur-push` prints only the first line
- The next line names the rollback: `To drop it, preview with 'aurgen aur-deploy --rollback --dry-run --package <name>', then run 'aurgen aur-deploy --rollback --package <name>'`, and says the real rollback resets every unpushed commit, discards uncommitted changes and untracked files in the clone, and refuses unless `@{u}` matches origin's master. When the clone has no valid upstream tracking branch, it says instead that `aur-deploy --rollback` cannot drop the commit
- `--package` pins the failed clone when it is the configured package or its `-git` sibling. For any other package base, the hint has no `--package` and says that `aur-push` and `aur-deploy --rollback` pick the clone from `aur/.SRCINFO`, which must still name the failed package
- The commit is already in the local clone, but pushing to the AUR failed (e.g., connection drops, SSH authentication issues, or remote errors)
- Retry with `aurgen [-c <file>] aur-push --package <name>` without recommitting or regenerating, keeping the `-c <file>` and `--package <name>` of the run that failed: the retry line a deploy printed, or the command line of a failed standalone `aurgen [-c <file>] --package <name> aur-push`, which prints no retry line. Keep them even when nothing was generated since and when `aur/.SRCINFO` is absent. Without `--package`, `aur-push` picks the clone that `aur/.SRCINFO` names, so after a failed `aurgen --package <name>-git aur-push` while `aur/.SRCINFO` names `<name>`, a bare retry publishes the release clone's pending commit, or prints `Nothing to push` and exits 0, while the `-git` commit stays unpublished. Without `-c <file>`, it pushes the clone under another config's `aur_repo_dir`
- When the failed package is the configured one or its `-git` sibling, retry with `aurgen [-c <file>] aur-push --package <package>` even after a failed standalone `aurgen [-c <file>] aur-push` that had no `--package`, and never regenerate to switch clones: a successful `aurgen git` or `aurgen aur` run deletes the release tarball and signature that its startup cleanup finds in `aur/`
- Retry without `--package` only for a package base outside that sibling pair, where `--package` is refused and the deploy's retry line omits it. A bare `aur-push` picks the clone named by the `pkgbase` of `aur/.SRCINFO`, else by its first `pkgname` (pkgname-only metadata), else, when `aur/.SRCINFO` is absent (as after `aurgen clean`), by the configured package name. Preview it with `aurgen [-c <file>] --dry-run aur-push` and run `aurgen [-c <file>] aur-push` only when the preview prints `Would push <n> commit(s) from <aur_repo_dir>/<package>`. `Nothing to push` names no clone and does not mean another one: check `aur/.SRCINFO` literally as described under **AUR clone is behind origin** above (`grep -Fx 'pkgbase = <package>' aur/.SRCINFO`, or the first `pkgname` line for pkgname-only metadata). When it names the failed package, the commit can already be on the AUR (a push whose response was lost, or a retry already run): run `git -C <aur_repo_dir>/<package> fetch origin`, then `git -C <aur_repo_dir>/<package> merge-base --is-ancestor HEAD origin/master`; exit status `0` means the commit is published and nothing is left to do, so do not regenerate. Regenerate `aur/.SRCINFO` for the failed package without `--deploy` as described there, and preview again, only when the preview names another path or the check shows that `aur/.SRCINFO` names another package: a successful `aurgen aur` or `aurgen git` run rebuilds `aur/PKGBUILD` and deletes the release tarball and signature in `aur/`
- If you need to revert unpushed commits instead, run the rollback the error printed, `aurgen [-c <file>] aur-deploy --rollback --package <name>` (preview with `aurgen [-c <file>] --dry-run aur-deploy --rollback --package <name>`), keeping `-c <file>` and `--package <name>`: without `--package` it resets the clone `aur/.SRCINFO` names, which can be the sibling. For a package base outside that sibling pair, check `aur/.SRCINFO` first as described under **AUR clone is behind origin** above. Note that `--rollback` cannot rewind when there is no upstream yet (refuses with `[aur-integration] No valid upstream tracking branch (@{u}) in <path>; refusing history rollback to protect pushed commits`)

**AUR clone has uncommitted changes**
- Error: `[aur-integration] AUR clone <path> has uncommitted changes, or git status failed there; commit or discard the changes there before deploying` from a deploy, or `commit or discard the changes in <path>, then re-run aurgen [-c <file>] aur-push [--package <name>]` from `aur-push`
- Only tracked changes trigger it, staged or not: the check runs `git status --porcelain --untracked-files=no`, so an untracked file (such as a patch that is not added yet) does not
- The error names the refused clone; after `aurgen --package <name> aur-push` the retry it prints keeps `--package <name>`
- If `aurgen aur-status` prints an `Operation:` line, a rebase or merge stopped on a conflict: run the `git -C <path> <op> --abort` (or `--continue`) it names first. `--rollback` cannot end a rebase or `git am`; it does clear a merge, cherry-pick or revert on the branch, together with the unpushed commits
- Either commit the changes manually (`git -C <aur_repo_dir>/<package> commit -am "..."`), or discard one edited file with `git -C <aur_repo_dir>/<package> restore --source=HEAD --staged --worktree -- <file>`, which drops its staged and unstaged edits and keeps unpushed commits, edits of other tracked files, and untracked files, except a file written at the path of a staged deletion: after `git rm <file>`, a new `<file>` shows as untracked but the restore replaces it with HEAD's copy, so move it aside first
- `aurgen aur-deploy --rollback` is a separate, destructive step, not a way to discard one edit: it resets every unpushed commit to origin's master (including a deploy commit `auto_push: false` left for review and any commit made by hand in the clone), discards all uncommitted changes and deletes untracked files (`git clean -fd`). Without `--package` it picks the clone that `aur/.SRCINFO` names, which can be the sibling clone, so pass `--package <name>` for the clone the error named. Preview it first with `aurgen [-c <file>] --dry-run aur-deploy --rollback --package <name>`, then run `aurgen [-c <file>] aur-deploy --rollback --package <name>`, keeping `-c <file>` when the refused run used it
- After a deploy refusal (the error ends in `before deploying`), rerun the deploy that was refused: `aurgen [-c <file>] --deploy aur` or `aurgen [-c <file>] --deploy git` to match the package, or `aurgen [-c <file>] aur-deploy`, keeping `-c <file>` when the refused run used it. Never push the clone in its place: a push publishes the committed hand edit and any deploy commit `auto_push: false` left for review, but the new release never reaches the clone
- After an `aur-push` refusal (the error ends in a re-run of `aur-push`), run the retry the error printed, `aurgen [-c <file>] aur-push --package <name>`, keeping `-c <file>` and `--package <name>` when it names them. Without `--package <name>`, `aur-push` picks the clone that `aur/.SRCINFO` names, so after a refused `aurgen --package <name>-git aur-push` it pushes the sibling clone, or prints `Nothing to push` and exits 0 while the refused clone stays unpublished

**.SRCINFO is out of date**
- Error: `[aur-integration] .SRCINFO is out of date; run (cd <path> && makepkg --printsrcinfo >| .SRCINFO)`
- Occurs during pre-push validation when `.SRCINFO` does not match `makepkg --printsrcinfo`
- Running the printed hint `(cd <aur_repo_dir>/<package> && makepkg --printsrcinfo >| .SRCINFO)` regenerates the file, but leaves the clone dirty with uncommitted changes
- The check also runs on `aurgen --package <name> aur-push`, when `aur/.SRCINFO` may name the sibling package, so a retry must keep the selection that failed
- To proceed: commit the regenerated file (`git -C <aur_repo_dir>/<package> commit -am "Update .SRCINFO"`) and retry with the same command that failed: `aurgen [-c <file>] aur-push [--package <name>]`, keeping `--package <name>` when the refused run used it (without it `aur-push` acts on the clone `aur/.SRCINFO` names, which can print `Nothing to push` and exit 0 while the refused package stays unpublished, or publish the sibling clone's pending commit), or the same `aurgen --deploy aur` or `aurgen --deploy git` when a deploy's own push failed validation. Or discard it: `git -C <aur_repo_dir>/<package> restore --worktree -- .SRCINFO` drops only the unstaged regeneration and keeps a staged `.SRCINFO` update (commit that one, since a staged change is refused too), while `git -C <aur_repo_dir>/<package> restore --source=HEAD --staged --worktree -- .SRCINFO` drops both; then redeploy with `aurgen --deploy aur` or `aurgen --deploy git`

**Permission Denied**
- Ensure you have write access to the AUR repository directory
- Check that your SSH key has the correct permissions

### Debug Mode

Enable debug logging to see detailed information:

```bash
DEBUG_LEVEL=1 aurgen aur-deploy
```

## Integration with Existing Workflow

The AUR integration seamlessly integrates with AURGen's existing workflow:

1. **`aurgen aur`** - Generates PKGBUILD and .SRCINFO, uploads to GitHub
2. **`aurgen aur-deploy`** - Deploys the generated files to AUR, once `aurgen aur` has exited `0`

The integration is designed to be non-intrusive - existing workflows continue to work unchanged, with AUR deployment as an optional additional step.

## Best Practices

1. **Always test locally first**: Use `aurgen local` to test your package before AUR deployment
2. **Use meaningful commit messages**: Customize the commit message template to include relevant information
3. **Enable validation**: Keep `validate_before_push` enabled to catch issues early
4. **Monitor AUR status**: Use `aurgen aur-status` to check repository health

## Security Considerations

- **SSH keys**: Store your AUR SSH key securely and use appropriate permissions
- **Repository access**: Only maintain packages you have permission to maintain
- **Validation**: Always review generated PKGBUILD and .SRCINFO files before deployment
