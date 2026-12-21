# AUR Integration Quick Reference

## Commands

| Command | Description | Use Case |
|---------|-------------|----------|
| `aurgen aur-init` | Initialize AUR repository | First-time setup |
| `aurgen aur-deploy` | Deploy package to AUR | After `aurgen aur` or `aurgen git` |
| `aurgen aur-push` | Push a deployed clone to AUR | After `aur-deploy` with `auto_push: false` |
| `aurgen aur-pull` | Fast-forward the AUR clone to origin's master; a diverged clone is refused without changing it | AUR clone behind origin |
| `aurgen aur-status` | Check AUR repository status | Monitor health |
| `aurgen --deploy aur` | Prepare the release and deploy in one step (also `--deploy git`) | One-step release |
| `aurgen aur-deploy --rollback` | Destructive: resets every unpushed commit to origin's master, discards uncommitted changes and deletes untracked files in the AUR clone (preview with `--dry-run`; pass `--package <name>` for the sibling clone and the failed run's `-c <file>`) | Recover a diverged clone |
| `aurgen --diff aur-status` | Show unified diffs against the AUR clone | Review before deploy |
| `aurgen --json aur-status` | JSON status on stdout; exit `3` when something is pending | Scheduled checks |
| `aurgen --json aur` | JSON release result on stdout; `--json --deploy aur` (also `git`) prints one document with a nested `deploy` object | CI release step |

Every command takes `-c, --config FILE` to use another configuration file.

## Configuration

`aurgen config generate` (and first-run generation) writes this section into `aurgen.install.yaml`; `aurgen config init` writes it commented, so the defaults below apply. You can customize these settings:

```yaml
aur_integration:
  aur_repo_dir: ~/.local/share/aurgen/aur
  auto_push: true
  commit_message: "Update to version {version}"
  validate_before_push: true
```

## Workflow

Each step runs only when the one before it succeeded (`&&`): a failed `aur` or `git` restores the
previous `aur/` files, which a separate `aur-deploy` would publish. `aurgen --deploy aur` (or
`--deploy git`) does the same in one run.

### Complete AUR Release
```bash
aurgen local &&       # Test locally
aurgen aur &&         # Prepare release
aurgen aur-init &&    # Setup AUR repo (first time)
aurgen aur-deploy     # Deploy to AUR
```

### Git Package
```bash
root=$(git rev-parse --show-toplevel) &&               # The project root aurgen works from
aurgen git &&                                          # Generate git package
grep -q '^pkgbase = .*-git$' "$root/aur/.SRCINFO" &&   # Stop unless the package base is a -git name
aurgen aur-deploy                                      # Deploy to AUR
```

A hand-written `PKGBUILD.0` that sets `pkgbase=` keeps it in Git mode, and the deploy follows that
base. When the check stops here, correct the base as in
[USAGE.md](USAGE.md#correcting-a-release-package-base); a generated template always passes.

## Requirements

- **Git**: `sudo pacman -S git`
- **AUR Account**: Create at https://aur.archlinux.org/
- **SSH Key**: Add to AUR account and configure SSH

## SSH Setup

Add to `~/.ssh/config`:
```
Host aur.archlinux.org
    IdentityFile ~/.ssh/aur
    User aur
```

Test: `ssh aur@aur.archlinux.org help`

## Safety Features

- ✅ **Validation**: PKGBUILD and .SRCINFO syntax checking
- ✅ **Error Handling**: Comprehensive error checking
- ✅ **Dry Run**: `--dry-run` prints the diff, each root `*.install` file that would be removed, and the commit message, and does not copy, commit, or push. A generated config has `auto_push: true`, so a real `aur-deploy` pushes the validated commit by its id with `git push origin <commit>:refs/heads/master`. A commit made in the clone after validation is not published

## Troubleshooting

| Issue | Solution |
|-------|----------|
| SSH Auth Failed | Check SSH key in AUR account |
| Repository Not Found | Verify package name and access |
| Permission Denied | Check SSH key permissions |

## Debug Mode

```bash
DEBUG_LEVEL=1 aurgen aur-status
```

## Documentation

- **Complete Guide**: [doc/AUR-INTEGRATION.md](AUR-INTEGRATION.md)
- **Usage Guide**: [doc/USAGE.md](USAGE.md)
- **Configuration**: `aur/aurgen.install.yaml.example` 