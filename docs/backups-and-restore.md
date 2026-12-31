# Backups and Restore

Plain, encrypted POSIX archives pushed to S3-compatible object storage—with zero dependency on the `makeshack` binary for recovery.

## Trust model

- **Public key on the server, private key offline:** only `~/.config/stack/backup.pub` (`age1...`) lives on the host; `AGE-SECRET-KEY-...` stays offline.
- **Compromised server ≠ compromised history:** combined with Object Lock / immutability, root on the host can neither decrypt past backups nor delete locked archives.
- **Independent recovery:** a blank host needs only stock Linux tools (`podman`, `passt`, `uidmap`, `age`, `rclone`), your offline `age` key, and (when restoring external OCI archives) bucket read credentials.

---

## Manifest-driven workflow (`v0.2.0`)

Declare `[backup]` in `makeshack.toml` (`schema_version = "0.2.0"`), then run two steps:

1. **`makeshack apply`** renders three `# managed-by: makeshack` files:

   | File | Mode | Role |
   | :--- | :--- | :--- |
   | `~/.config/stack/backup.spec` | `0600` | Deterministic TSV manifest (`schema\t1`) of remotes, units, paths, volumes, DB hooks, images, and healthchecks |
   | `~/.config/systemd/user/stack-backup.service` | `0644` | `Type=oneshot` unit invoking `%h/.local/bin/stack-backup.sh` |
   | `~/.config/systemd/user/stack-backup.timer` | `0644` | User timer driven by `schedule`, `persistent`, and `randomized_delay` |

2. **`scripts/setup-backup.sh`** writes credentials and installs the runner:
   - Creates `backup.pub`, `rclone.conf`, and `backup.env` (`0600`).
   - When `backup.spec` exists, installs `stack-backup.sh` and `stack-restore.sh` (`0700`, verified against `SHA256SUMS.txt` when fetched remotely). Each backup includes a copy of both. Never overwrites existing unit files.
   - When both unit files exist **and are managed** (regular files starting with `# managed-by: makeshack`, not symlinks), offers `[Y/n]` to enable and start `stack-backup.timer`.
   - When `backup.spec` does **not** exist, keeps credentials, skips installing `stack-backup.sh`/units, and warns if unmanaged `v0.1.10` units are present.

See [Schema Reference](schema.md#backup-schema_version--020) and examples:
[`backup-static-site`](../examples/makeshack.backup-static-site.toml) · [`backup-app-db`](../examples/makeshack.backup-app-db.toml) · [`backup-multi-app`](../examples/makeshack.backup-multi-app.toml)

---

## Guided setup (`scripts/setup-backup.sh`)

Creates the three files probed by `makeshack check`: `~/.config/stack/backup.pub`, `rclone.conf`, and `backup.env` (all `0600`; `backup.env` holds `BACKUP_BUCKET=<bucket>`).

### `age` key modes

| Mode | Behavior |
| :--- | :--- |
| **1. Paste existing `age1...` public key *(recommended)*** | Generate offline (`age-keygen -o makeshack-backup.key`) and paste only the public key. Can be pasted directly at the `[1/2]` menu prompt. |
| **2. Generate on this host** | Runs `age-keygen` strictly in memory, prints the private key once with a scrollback/tmux warning, and requires `[y/N]` confirmation before writing `backup.pub`. |

Both modes validate the key with `printf '' | age -r "$PUBKEY" >/dev/null`. Invalid menu selections retry inline.

### Storage providers

`setup-backup.sh` writes the remote header as `[backups]` with `type = s3` and `env_auth = false`. *(If you customize `[backup].remote` in `makeshack.toml`, rename `[backups]` to `[<remote>]` in `rclone.conf`.)*

| Provider | Key settings written |
| :--- | :--- |
| **Cloudflare R2 *(default)*** | `provider = Cloudflare`, `region = auto`, `acl = private`, `endpoint = https://<account-id>.r2.cloudflarestorage.com` *(offers to strip trailing `/<bucket>`)* |
| **Backblaze B2 (S3 API)** | `provider = Other`, `endpoint = https://s3.<region>.backblazeb2.com` |
| **Generic S3** *(MinIO, Wasabi, Hetzner, …)* | `provider = Other`, optional `region`, custom `http://` or `https://` endpoint |

Secrets are read with `read -r -s` (no echo). Before writing, `setup-backup.sh` prints a summary (secret hidden) and asks `[Y/n]` (answering `n` lets you re-enter fields). Bucket-scoped tokens (default `Y`) add `no_check_bucket = true`.

> **Verification status:** Real-bucket compatibility of `provider = Cloudflare` and `no_check_bucket = true` on Ubuntu 26.04's `rclone v1.60.1-DEV` is **verified against Cloudflare R2** (smoke test, backup upload, and restore download, including `strategy = "save"` OCI archives and Postgres dump/restore). Backblaze B2 and generic S3 testing on `rclone v1.60.1-DEV` remain **pending**.

At the end, `setup-backup.sh` offers a smoke test (keeping config files on failure, since strictly write-only tokens may fail listing while uploads succeed):

```bash
rclone --config ~/.config/stack/rclone.conf lsf --max-depth 1 "backups:<bucket>"
```

---

## Migrating from `v0.1.10` to `v0.2.0`

1. **Bump `schema_version = "0.2.0"` and add `[backup]`** to `makeshack.toml`.
   - `makeshack apply` does **not** read `env_files`. If `POSTGRES_USER` or `POSTGRES_DB` lives only in `.env`, set `user` and `database` explicitly under `[backup.databases.<id>]`.
   - Review warnings about external bind mounts (`paths` / `exclude_paths`) or `localhost/*` images (`[backup.images.<id>]`).
2. **Remove the old unmanaged `v0.1.10` demo units:**
   ```bash
   rm -f ~/.config/systemd/user/stack-backup.service ~/.config/systemd/user/stack-backup.timer
   ```
   > Prefer targeted removal over `makeshack apply --force`, because `--force` applies globally to `Caddyfile` and Quadlets too.
3. **Apply and install the generic runner:**
   ```bash
   makeshack apply
   bash scripts/setup-backup.sh
   ```
   *(If `~/.local/bin` isn't on `PATH` yet, run `~/.local/bin/makeshack apply`.)*

Existing `v0.1.x` archives remain restorable with the pinned `v0.1.10` `stack-restore.sh` — see [RESTORE.md](../RESTORE.md).

---

## Changing the backup key

1. Run `setup-backup.sh` again, replace `backup.pub` when asked, and save the new private key offline.
2. Run `makeshack backup`. It uploads your local images again, encrypted with the new key, because image names include a fingerprint of the key.
3. **Keep the old private key** for as long as you keep backups made with it. They are not encrypted again.

**Runners up to `v0.2.1`** reused images encrypted with the old key, so a backup they made after a key change needs both private keys. Put both in the recovery key file, one per line, and restore as usual. After upgrading to a newer runner, the first backup uploads each local image once more under its new name.

---

## Postgres databases and roles

- **Declare every database.** The volume of a Postgres server is not in the backup, only the dumps are. `stack-backup.sh` stops, before it saves anything, if a server has a database without a `[backup.databases.<id>]` entry, and names it. Template databases are ignored, and so is the default `postgres` database while it has no tables of its own.
- **Several databases on one server:** add one entry for each, with the same `service` and a different `database`. A restore creates the ones that the image doesn't.
- **Roles** are saved with each dump, with their password hashes and memberships, and loaded before it. The hashes are only stored inside the encrypted archive. If `user` is not a superuser, the roles are saved without passwords, with a warning.

---

## Other databases

`makeshack apply` warns when a service runs MySQL, MariaDB, MongoDB, Redis, Valkey or Postgres and keeps data in a volume or folder without a `[backup.databases.<id>]` entry. Its files are then copied while the database uses them, and may not work after a restore. The backup still runs. To fix it, add an entry with `kind = "postgres"`, or `kind = "command"` with that database's own dump and restore commands. If you don't need the data, add the volume to `exclude_volumes`.

---

## Alerts when a backup fails

`makeshack check` shows whether the last backup worked, but only when you run it. systemd can also run something of yours when a backup fails. Create `~/.config/systemd/user/backup-alert.service`:

```ini
[Unit]
Description=Tell me that a backup failed

[Service]
Type=oneshot
ExecStart=/usr/bin/curl -fsS -m 30 -d "Backup failed on %H" https://ntfy.sh/<your-secret-topic>
```

Then create `~/.config/systemd/user/stack-backup.service.d/alert.conf`, which `makeshack apply` leaves alone:

```ini
[Unit]
OnFailure=backup-alert.service
```

Load both and send a test alert:

```bash
systemctl --user daemon-reload
systemctl --user start backup-alert.service
```

Replace the `curl` command with any service you use. This doesn't tell you when no backup runs at all, for example because the server is off: for that, let a monitoring service expect a regular ping. Backups don't include these two files, so create them again after a restore.

---

## SQLite in `v0.2.0`

`kind = "sqlite"` is [not supported yet](https://github.com/simondebbarma/makeshack/issues/41) and is rejected. For now, use `kind = "command"` with a WAL-safe temp-file backup (avoid `.backup '/dev/stdout'`, which fails on builds expecting a seekable file):

```toml
[backup.databases.app_sqlite]
kind = "command"
service = "app"
dump_cmd = ["sh", "-c", "tmp=$(mktemp) && trap 'rm -f \"$tmp\"' EXIT && sqlite3 /data/app.db \".backup '$tmp'\" && cat \"$tmp\""]
restore_cmd = ["sh", "-c", "tmp=$(mktemp /data/.app.db.XXXXXX) && trap 'rm -f \"$tmp\"' EXIT && cat > \"$tmp\" && rm -f /data/app.db-wal /data/app.db-shm && mv -f \"$tmp\" /data/app.db"]
```

> **WAL & volume ordering caveat:** Stop writers or use `.backup` for consistency with `-wal`/`-shm` sidecars. Named volume snapshots restore alongside logical dumps, so stale volume files can shadow `restore_cmd` output—either exclude a DB-only volume with `exclude_volumes` or remove `-wal`/`-shm` in `restore_cmd`.

> **Restart after a restore:** Once the dumps are loaded, `stack-restore.sh` restarts the services of `command` databases, so the app opens the restored file. Keep the database in a named volume or a mounted folder. One that is only inside the container is lost whenever the container restarts; the restore then skips the restart and warns.

---

## Bucket layout and archive structure

| Prefix | Contents |
| :--- | :--- |
| `backups/stack-<timestamp>.tar.age` | Encrypted data bundle (`format_version=2`, `spec_version=1`) |
| `images/<service_key>-k<key_id>-<sha256>.oci.tar.age` | Content-addressed OCI archive (`<key_id>` is a fingerprint of `backup.pub`; names made by runners up to `v0.2.1` don't have it) uploaded **before** the data bundle and deduplicated via `rclone lsf` (`<service_key>` is the `[services.<key>]` key) |

> **Critical retention rule:** Scope lifecycle expiry (e.g. 30–90 days) **strictly to `backups/`**. Expiring `images/` breaks restores of older backups. On Cloudflare R2, keep the **Default Multipart Abort Rule** enabled.

<details>
<summary>Decrypted archive layout</summary>

```text
meta/
  format.txt            # format_version=2, spec_version=1, timestamp=, hostname=, podman=
  images.tsv            # pinned digests, OCI archive keys/hashes, or skipped tags
  paths.tsv             # mapping of files/env/* and files/paths/* back to target paths
  checksums.sha256      # LC_ALL=C sorted SHA-256 checksums verified before restore
databases/
  <id>.sql.gz           # postgres dumps
  <id>.roles.gz         # roles of that Postgres server, with password hashes, and the database's owner
  <id>.dump.gz          # command hook dumps
volumes/
  <vol_key>.tar.gz      # exported Podman named volumes (excluding excluded volumes)
  <vol_key>.owner       # owner and mode of the volume's top folder, which Podman's export leaves out
files/
  stack/                # backup.spec, backup.pub, backup.env, optional Caddyfile, optional rclone.conf
  env/<index>-<name>    # service env_files
  paths/<index>.tar.gz  # auto-discovered %h/.config/stack/* and explicit paths
  paths/<index>.owners  # empty; says that the archive above holds owners as containers see them
  quadlets/*            # declared .network, .volume, .container units
  quadlets/*.d/*.conf   # your drop-ins for those units
  systemd-user/*        # stack-backup.service and stack-backup.timer
bin/
  stack-backup.sh       # copy of the runner script that produced the archive
  stack-restore.sh      # restore script, when it is installed beside the runner
```

</details>

> [!NOTE]
> **Older backups** without `<id>.roles.gz`, `<vol_key>.owner`, `paths/<index>.owners` or `bin/stack-restore.sh` still restore, but without what those files add. If an app can't write to a volume restored from one, set the owner of its top folder yourself: `podman unshare chown <uid>:<gid> "$(podman volume inspect --format '{{.Mountpoint}}' <volume>)"`.

> [!NOTE]
> **Folders and files in `paths`, and those your containers mount,** are saved with the owners that containers see, so a private folder of a container user comes back the same. If one holds files of other users of the server, everything in it is restored as your user instead, and must be readable by you.
>
> If a file changes while it is being saved, the backup finishes with a warning, and that copy may be damaged. Use a [database hook](#sqlite-in-v020) for files that are always in use.

> [!NOTE]
> **Quadlet drop-ins:** Backups include the `*.conf` drop-ins in `~/.config/containers/systemd/` that apply to your units (such as `app.container.d/`, `container.d/`, and prefix directories like `app-.container.d/`). Files or volumes that only a drop-in refers to are not found automatically: add files to `[backup].paths`, and declare volumes in `makeshack.toml`. Drop-ins under `/etc/containers/systemd/` and systemd's own `~/.config/systemd/user/*.service.d/` are not included. On restore, drop-ins already on the host that are not in the archive are kept and still apply.

---

## Restore safety checks & clean-room recovery

Follow [**RESTORE.md**](../RESTORE.md) on a blank host (zero dependency on `makeshack`). Before writing anything, `stack-restore.sh` enforces:

| Check | Guarantee |
| :--- | :--- |
| **Checksums** | Verifies `meta/checksums.sha256` against `databases/`, `volumes/`, `files/`, `bin/`, `meta/images.tsv`, and `meta/paths.tsv` (excluding `meta/format.txt`, validated separately, and `meta/checksums.sha256` itself). Requires core metadata, `backup.{spec,pub,env}`, `stack-backup.sh`, `rclone.conf` (when `include_rclone_conf = true`), and declared stack/volume/DB entries. Warns when a declared Quadlet is missing (`stack-backup.sh` refuses to create such a backup). |
| **Tarball safety** | Rejects absolute paths (`/*`), `..` traversal, unsafe hardlink targets, and device/FIFO/socket entries. Symlinks inside backed-up directories and volumes may point anywhere, but an entry that would be written through one is rejected; the outer archive also rejects symlinks with absolute or `..` targets. Single-file `files/paths/*` archives must contain one matching regular file. |
| **Writability pre-check** | Verifies every target dir, file, external absolute path, and OCI destination (`strategy = "file"` custom path or `strategy = "save"` default `~/.local/share/stack/images/<service_key>.oci.tar`) is writable by the unprivileged user. |
| **Modes & overwrites** | Restores `0600` on `backup.{spec,pub,env}`, `rclone.conf`, and `files/env/*`; `0700` on `stack-backup.sh` and `stack-restore.sh` (a `stack-restore.sh` already on the host is kept, even with `--force`); preserves original modes on `Caddyfile`, Quadlets, units, and `files/paths/*` under `umask 077`. Without `--force`: Quadlets and drop-ins refuse `-e`/`-L`; stack/env/file-paths/units/custom-OCI/`stack-backup.sh` refuse `-s`/`-L`; dirs refuse `-L`, including symlinks already on disk below a restored directory. Default `save` OCI paths replace via `mv -f`. With `--force`: uses `cp --remove-destination`, `tar --no-same-owner -xzpf`, `mv -f`, and unlinks directory symlinks first. |
| **Existing volumes** | Refuses a volume that isn't empty without `--force`. With `--force`, stops the declared services, **deletes everything in each volume in the backup** and fills it from the backup, so nothing newer is left in it. Your apps are down until step 7. Refuses if a container outside the backup uses the volume. |
| **Existing Postgres data** | Refuses, even with `--force`, when a `postgres` database's volume or directory already holds data, because a dump only loads into an empty database. Follows `Volume=`, `Mount=`, `PodmanArgs=`, `PGDATA` and drop-ins, but not a `PGDATA` built into a custom image. The error names what to remove. If the archive also holds a raw copy of that volume (data mounted at a non-default path), only the dump is restored, with a warning. `command` databases are not checked. |
| **Healthchecks & exit status** | Validates `http://`/`https://` URLs and clamps `curl` `--connect-timeout` (max 5s) and `--max-time` to `timeout_secs`. Set `service` on `[[backup.healthchecks]]` for targeted `journalctl` hints. **Exits `1`** when a post-start check fails, and writes the failure to the log; the data is restored and the backup timer is on by then. |
| **Rerun after a late failure** | If only step 7 or the checks after it failed, the same command without `--force` repeats just those. `~/.cache/stack/stack-restore.resume` records the archive checksum and the restored volumes and containers; if any of them changed, or a Postgres database has no data, the restore starts over. `--force` never resumes. |

---

## Logs and troubleshooting

Helper scripts stay quiet by default, accept `-v`/`--verbose` (`MAKESHACK_VERBOSE=1`), and write `0600` logs (overwritten per run):

| Script | Log file |
| :--- | :--- |
| `setup-host.sh` | `~/.cache/stack/setup-host.log`, or a new `/tmp/makeshack-setup-host.*` file when run with `sudo` or for another user *(skipped under `--check-only`)* |
| `stack-backup.sh` | `~/.cache/stack/stack-backup.log` |
| `stack-restore.sh` | `~/.cache/stack/stack-restore.log` |

On failure, each script prints the last 25 lines and full log path. `makeshack backup --verbose` streams step summaries via `journalctl --user -u stack-backup.service -f -n 0 --no-pager`.

| Symptom | Check |
| :--- | :--- |
| `stack-backup.sh` is older than `makeshack` | Updating the CLI doesn't update the scripts. Run `setup-backup.sh` again, from the same release, and keep your existing key and credentials when asked. |
| Runner / spec mismatch | `~/.local/bin/stack-backup.sh --spec-version` (expects `1`) vs `schema` in `~/.config/stack/backup.spec`; re-run `makeshack apply` if stale. |
| Backup failed | `makeshack check` shows the result of the last run. `~/.cache/stack/stack-backup.log` and `journalctl --user -u stack-backup.service -n 50 --no-pager`. |
| Restore failed | `~/.cache/stack/stack-restore.log`. For legacy `v0.1.x` archives (`manifest.txt`, no `backup.spec`), use pinned `v0.1.10` `stack-restore.sh`. |
| Missing `[rclone-conf]` | The restore stops before it changes anything. Required only when restoring `oci` image archives and `files/stack/rclone.conf` wasn't embedded (`include_rclone_conf = false`) or already present on the host. |
