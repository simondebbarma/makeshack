# Changelog

<!--
Add changes for the next release under "## Unreleased", in words a user understands, with the pull request number.
To release, rename that heading to the version, such as "## v0.3.0". The section becomes the text of the GitHub release,
and the tests fail while the version in Cargo.toml has none.
-->

For versions up to `v0.2.1`, see [GitHub Releases](https://github.com/simondebbarma/makeshack/releases).

## v0.2.2

Makes backups complete and restores dependable, and fixes three problems in the generated systemd units.

### Before you update

- **Run `setup-backup.sh` again** if you use backups. Most fixes are in the backup scripts, which the CLI doesn't update.
- **Dollar signs:** if you wrote `$$` in `makeshack.toml` to get one `$`, change it back before you run `makeshack apply`. (#57)
- **Backups can now stop** where they used to leave data out silently: when a Postgres server has a database without a `[backup.databases.<id>]` entry, or when a declared Quadlet is missing. (#36, #42)
- **`stack-restore.sh --force` replaces volumes completely.** It stops your apps first, and deletes files that aren't in the backup. (#55)
- **`stack-restore.sh` exits with `1`** when a health check fails after a restore. It used to exit with `0`. (#36)
- **The first backup uploads your local images once more,** under new names. Older backups still need the old ones, so keep them. (#46)

### Added

- `makeshack check` shows the result of the last backup, and warns when it failed. (#56)
- `makeshack check` and `makeshack apply` warn when the backup script is older than the CLI. (#56)
- `makeshack apply` warns when a database keeps data in a volume or folder but has no backup entry. (#56)
- Backups include Postgres roles and database owners, the owner of each volume's top folder, Quadlet drop-ins, and the restore script itself. (#36, #42)
- If only the last step of a restore fails, run the same command again to finish it. (#36)

### Fixed: backup

- After a change of the backup key, images encrypted with the old key are no longer reused. (#46)
- A file that changes while it is saved no longer cancels the whole backup. (#55)
- Files and folders owned by a container's user are saved with the right owner. (#55)
- A path in `[backup].paths` that is a link to a file is saved with the file's content, not only as a link. (#62)

### Fixed: restore

- Images pinned by digest, and folders with absolute or `../` symlinks, can be restored. (#36)
- Volumes with symlinks leading above their top folder can be restored, also from older backups. (#44)
- Existing data in Postgres or in a volume is no longer overwritten without `--force`. Postgres data is refused even with it. (#36, #55)
- Apps are restarted after a restore, so they don't keep using old settings or an old SQLite file. (#36, #42)
- Backups with an env file such as `app..env`, or with a Quadlet drop-in that has a backslash in its name, are no longer refused. (#62)

### Fixed: apps and setup

- `$` in `env`, `exec`, `podman_args` and `healthcheck.cmd` reaches the container unchanged. (#57)
- The first start of an app may take 15 minutes, so systemd no longer stops it while a large image downloads. (#57)
- `makeshack apply` always reloads systemd, also after an earlier reload failed. (#57)
- `setup-host.sh` skips `apt-get` when everything is installed, and no longer leaves a log owned by root in your home folder. (#37, #54)
- `RESTORE.md` lists the low-ports setting and the AppArmor fix that a new Ubuntu server needs. (#36)
