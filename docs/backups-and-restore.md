# Backups and Restore

Makeshack treats backups as plain, encrypted POSIX archives pushed to S3-compatible object storage—with zero dependency on the `makeshack` binary for recovery.

## Trust model

- **Public key on the server, private key offline.** Only `~/.config/stack/backup.pub` (`age1...`) belongs on the host. Your `age` private key (`AGE-SECRET-KEY-...`) stays offline in a password manager, encrypted USB, or paper copy.
- **Compromised server ≠ compromised backup history.** Combined with Object Lock / immutability on the bucket, an attacker with root on the server can neither decrypt past backups nor delete locked archives.
- **Independent recovery.** A blank host needs only stock Linux tools (`podman`, `passt`, `uidmap`, `age`, `rclone`), your offline `age` private key, and (when restoring OCI archives) bucket read credentials.

## Manifest-driven workflow (`v0.2.0`)

Backups are declared under `[backup]` in `makeshack.toml` (`schema_version = "0.2.0"`):

1. **`makeshack apply`** renders three `# managed-by: makeshack` files:
   - `~/.config/stack/backup.spec` — deterministic TSV manifest (`schema\t1`) listing remote settings, units, env files, paths, volumes, database hooks, image strategies, and healthchecks.
   - `~/.config/systemd/user/stack-backup.service` — `Type=oneshot` unit invoking `%h/.local/bin/stack-backup.sh`.
   - `~/.config/systemd/user/stack-backup.timer` — daily (or custom `OnCalendar=`) user timer driven by `schedule`, `persistent`, and `randomized_delay`.
2. **`scripts/setup-backup.sh`** sets up credentials and installs the generic runner:
   - Creates `~/.config/stack/backup.pub`, `rclone.conf`, and `backup.env` (`0600`).
   - When `~/.config/stack/backup.spec` exists, installs the generic `stack-backup.sh` to `~/.local/bin/stack-backup.sh` (`0700`, from the local clone or verified against `SHA256SUMS.txt` on GitHub Releases). It never overwrites existing `stack-backup.{service,timer}` files (managed or unmanaged).
   - When both unit files exist **and are managed** (regular files starting with `# managed-by: makeshack`, not symlinks), offers `[Y/n]` to run `systemctl --user daemon-reload && systemctl --user enable --now stack-backup.timer`; otherwise warns and skips the prompt.
   - When `backup.spec` does **not** exist, keeps existing credentials, skips installing `stack-backup.sh` and units (legacy demo templates are no longer installed), and warns if unmanaged `v0.1.10` `stack-backup.{service,timer}` files are present.

See the [Schema Reference](schema.md#backup-schema_version--020) and opt-in examples:

- [`examples/makeshack.backup-static-site.toml`](../examples/makeshack.backup-static-site.toml)
- [`examples/makeshack.backup-app-db.toml`](../examples/makeshack.backup-app-db.toml)
- [`examples/makeshack.backup-multi-app.toml`](../examples/makeshack.backup-multi-app.toml)

## Guided setup (`scripts/setup-backup.sh`)

Run `scripts/setup-backup.sh` to create the three credential/config files that `makeshack check` probes:

- `~/.config/stack/backup.pub` (`0600`) — `age` public key only
- `~/.config/stack/rclone.conf` (`0600`) — S3-compatible `[backups]` remote
- `~/.config/stack/backup.env` (`0600`) — `BACKUP_BUCKET=<bucket>`

### `age` key modes

1. **Paste an existing `age1...` public key (recommended default).** Generate the keypair offline on your own machine (`age-keygen -o makeshack-backup.key`) and paste only the public key. The private key never touches the server. You can even paste an `age1...` key directly at the `[1/2]` menu prompt—`setup-backup.sh` detects and validates it automatically.
2. **Generate a new keypair on this host.** `age-keygen` runs strictly in memory (never written to disk), prints the private key once, warns about terminal scrollback / SSH / tmux logs, and requires `[y/N]` confirmation before writing `backup.pub`. Answering anything other than `y` aborts without writing any file.

Both modes verify the public key with `printf '' | age -r "$PUBKEY" >/dev/null`. Invalid menu selections retry inline instead of aborting.

### Storage providers

`setup-backup.sh` always configures the remote header as `[backups]` using `type = s3` and `env_auth = false` (if you customize `[backup].remote` in `makeshack.toml`—for example `remote = "offsite"` or `remote = "b2-prod"`—rename `[backups]` to `[<remote>]` in `~/.config/stack/rclone.conf` and in any `/tmp/rclone.conf` used during restore):

- **Cloudflare R2 (default):** `provider = Cloudflare`, `region = auto`, `acl = private`, `endpoint = https://<account-id>.r2.cloudflarestorage.com`. If you paste an endpoint with a trailing `/<bucket>` path, `setup-backup.sh` offers to strip it automatically.
- **Backblaze B2 (S3-compatible API):** `provider = Other`, `endpoint = https://s3.<region>.backblazeb2.com`.
- **Generic S3-compatible (MinIO, Wasabi, Hetzner, etc.):** `provider = Other`, optional `region`, custom `http://` or `https://` endpoint.

Secrets are entered with `read -r -s` (no echo). Before writing `rclone.conf` and `backup.env`, `setup-backup.sh` prints a summary (with the secret hidden) and asks for `[Y/n]` confirmation; answering `n` lets you re-enter the fields without exiting. When using a bucket-scoped token (default `Y`), `no_check_bucket = true` is added so `rclone` doesn't fail on missing account-level bucket creation/check permissions.

> **Verification status:** Real-bucket compatibility of `provider = Cloudflare` and `no_check_bucket = true` on Ubuntu 26.04's `rclone v1.60.1-DEV` is **verified against Cloudflare R2** (smoke test, backup upload, and restore download, including `strategy = "save"` OCI archives and Postgres dump/restore). Backblaze B2 and generic S3 testing on `rclone v1.60.1-DEV` remain **pending**.

At the end of remote setup, `setup-backup.sh` offers an optional connectivity smoke test:

```bash
rclone --config ~/.config/stack/rclone.conf lsf --max-depth 1 "backups:<bucket>"
```

If the test fails, your config files are kept (strictly write-only tokens may fail listing while uploads still work).

## Migrating from `v0.1.10` to `v0.2.0`

1. **Bump `schema_version = "0.2.0"` and add `[backup]`** to `makeshack.toml`.
   - `makeshack apply` intentionally does **not** read `env_files` during validation/rendering. If `POSTGRES_USER` or `POSTGRES_DB` lives only inside a `.env` file rather than inline `[services.<svc>].env`, set `user` and `database` explicitly under `[backup.databases.<id>]`.
   - Review any warnings about external bind mounts (cover them with `paths` or `exclude_paths`) or `localhost/*` images (declare them under `[backup.images.<id>]`).
2. **Inspect and remove the old unmanaged `v0.1.10` demo units** before running `makeshack apply`:
   ```bash
   rm -f ~/.config/systemd/user/stack-backup.service ~/.config/systemd/user/stack-backup.timer
   ```
   Prefer targeted removal of those two files over `makeshack apply --force`, because `--force` applies globally to **all** target files—including `Caddyfile` and Quadlets. If you do use `--force`, run `makeshack apply --dry-run` first to review every file it would replace.
3. **Apply and install the generic runner:**
   ```bash
   makeshack apply
   bash scripts/setup-backup.sh
   ```
   (On fresh logins where `~/.local/bin` is not yet on `PATH`, run `~/.local/bin/makeshack apply`.)

Existing `v0.1.x` archives remain restorable with the pinned `v0.1.10` `stack-restore.sh`—see [RESTORE.md](../RESTORE.md).

## SQLite in `v0.2.0`

First-class `kind = "sqlite"` is planned for `v0.2.1` and is currently rejected during schema validation. In `v0.2.0`, use `kind = "command"` with a WAL-safe backup into a cleaned-up temp file (avoid `.backup '/dev/stdout'`, since SQLite's `.backup` expects a seekable file path on many builds) or use `.dump` for SQL text:

```toml
[backup.databases.app_sqlite]
kind = "command"
service = "app"
dump_cmd = ["sh", "-c", "tmp=$(mktemp) && trap 'rm -f \"$tmp\"' EXIT && sqlite3 /data/app.db \".backup '$tmp'\" && cat \"$tmp\""]
restore_cmd = ["sh", "-c", "tmp=$(mktemp /data/.app.db.XXXXXX) && trap 'rm -f \"$tmp\"' EXIT && cat > \"$tmp\" && rm -f /data/app.db-wal /data/app.db-shm && mv -f \"$tmp\" /data/app.db"]
```

> **WAL & volume ordering caveat:**
> - Either stop the writer before dumping or use a WAL-safe online backup mechanism (`.backup`), so the dump is consistent with active `-wal`/`-shm` sidecar files.
> - Remember that `volumes/` snapshots happen alongside `databases/` dumps. If the SQLite database lives inside a backed-up named volume, raw database and `-wal`/`-shm` files restored from that volume can **shadow** the logical dump restored by `restore_cmd`. Either exclude that volume (`exclude_volumes`) when it holds only the SQLite DB, or ensure `restore_cmd` replaces/removes stale `-wal` and `-shm` files cleanly.

## Bucket layout and archive structure

Object storage uses two distinct prefixes:

- `backups/stack-<timestamp>.tar.age` — encrypted data bundle (`format_version=2`, `spec_version=1`).
- `images/<service_key>-<sha256>.oci.tar.age` — content-addressed OCI archive uploaded **before** the data bundle and deduplicated via `rclone lsf`. `<service_key>` is the `[services.<key>]` key (not `[backup.images.<key>]` if those differ).

> **Critical retention rule:** Scope any age-based lifecycle expiry (e.g. 30–90 days) **strictly to the `backups/` prefix**. Never expire `images/` on the same schedule, or older backups will point to missing OCI archives. On Cloudflare R2, keep the **Default Multipart Abort Rule** enabled.

Inside a decrypted `v0.2.0` bundle:

```text
meta/
  format.txt            # format_version=2, spec_version=1, timestamp=, hostname=, podman=
  images.tsv            # pinned digests, OCI archive keys/hashes, or skipped tags
  paths.tsv             # mapping of files/env/* and files/paths/* back to target paths
  checksums.sha256      # LC_ALL=C sorted SHA-256 checksums verified before restore
databases/
  <id>.sql.gz           # postgres dumps
  <id>.dump.gz          # command hook dumps
volumes/
  <vol_key>.tar.gz      # exported Podman named volumes (excluding excluded volumes)
files/
  stack/                # backup.spec, backup.pub, backup.env, optional Caddyfile, optional rclone.conf
  env/<index>-<name>    # service env_files
  paths/<index>.tar.gz  # auto-discovered %h/.config/stack/* and explicit paths
  quadlets/*            # declared .network, .volume, .container units
  systemd-user/*        # stack-backup.service and stack-backup.timer
bin/
  stack-backup.sh       # copy of the runner script that produced the archive
```

## Restore safety checks and clean-room recovery

Follow the standalone runbook at the repository root when restoring onto a blank host:

- [**RESTORE.md**](../RESTORE.md) — zero dependency on the `makeshack` binary.

Before writing anything to `$HOME` or external paths, `stack-restore.sh` enforces:

- **Checksum verification:** validates `meta/checksums.sha256` against every file under `databases/`, `volumes/`, `files/`, and `bin/` plus `meta/images.tsv` and `meta/paths.tsv` (excluding `meta/format.txt`, which is validated separately, and `meta/checksums.sha256` itself), and verifies required entries (`meta/images.tsv`, `meta/paths.tsv`, `files/stack/backup.spec`, `files/stack/backup.pub`, `files/stack/backup.env`, `bin/stack-backup.sh`, `files/stack/rclone.conf` when `include_rclone_conf = true`, and declared stack/volume/database files) are listed before restoration starts.
- **Outer and inner tarball checks:** rejects absolute paths (`/*`), `..` traversal components, unsafe symlink/hardlink targets, and forbidden special file types (block/char devices, FIFOs, sockets). Single-file `files/paths/*` archives must contain exactly one matching regular file entry.
- **Rootless writability pre-check:** verifies every target directory, file, and OCI destination (both custom `archive` paths for `strategy = "file"` and default `~/.local/share/stack/images/<service_key>.oci.tar` for `strategy = "save"`, including absolute `paths` outside `$HOME`) is writable by the unprivileged user before modifying the filesystem.
- **File modes, no silent overwrites, and symlink traversal:** restores `0600` on `backup.spec`, `backup.pub`, `backup.env`, `rclone.conf`, and `files/env/*`, `0700` on `stack-backup.sh`, and preserves original modes (e.g. `0644`) on `Caddyfile`, Quadlets, systemd-user units, and `files/paths/*` via `cp -p` / `tar -xzpf` under `umask 077`. Without `--force`, Quadlets refuse any existing file or symlink (`-e` / `-L`, including 0-byte files); stack files, env files, file-kind `paths`, systemd-user units, custom `oci_dest` targets (`strategy = "file"`), and `stack-backup.sh` refuse non-empty files or symlinks (`-s` / `-L`); and directory targets refuse symlinks (`-L`). Default `~/.local/share/stack/images/<service_key>.oci.tar` targets (`strategy = "save"`) are replaced via `mv -f` even without `--force`. When `--force` is passed, copied files (Quadlets, `files/stack/*`, `files/env/*`, `files/systemd-user/*`, `bin/stack-backup.sh`) are replaced with `cp --remove-destination`, file-kind `files/paths/*` extract with `tar --no-same-owner -xzpf`, OCI targets move with `mv -f`, and existing directory symlinks are unlinked before extraction so `--force` never writes through symlinks. Note that restoring with `--force` onto a host with running containers imports volumes without stopping those containers first.
- **Bounded HTTP healthchecks and exit status:** validates `http://`/`https://` URLs and clamps `curl`'s `--connect-timeout` (max 5s) and `--max-time` to the remaining `timeout_secs` budget. Set `service` on `[[backup.healthchecks]]` to get a targeted `journalctl` hint if an HTTP check fails while containers still appear `running`. Note that `stack-restore.sh` **exits `0`** (with warnings and targeted `journalctl` hints) when post-start HTTP healthchecks fail or containers appear unhealthy/not running after restore, so automated callers should inspect output/logs or run their own readiness check.

## Quiet output, logs, and troubleshooting

`scripts/setup-host.sh`, `scripts/stack-backup.sh`, and `scripts/stack-restore.sh` stay quiet by default and capture detailed output to `0600` log files under `~/.cache/stack/` (with `umask 077`, overwritten on each run):

- `~/.cache/stack/setup-host.log` (never created during `--check-only`)
- `~/.cache/stack/stack-backup.log`
- `~/.cache/stack/stack-restore.log`

On failure, each script prints the last 25 lines of its log and the full log path. Pass `-v` / `--verbose` (or set `MAKESHACK_VERBOSE=1`) to stream output directly. `makeshack backup --verbose` streams step summaries via `journalctl --user -u stack-backup.service -f -n 0 --no-pager` while raw command logs remain in `~/.cache/stack/stack-backup.log`.

Common checks:

- **Runner / spec mismatch:** run `~/.local/bin/stack-backup.sh --spec-version` (expects `1`) and inspect the `schema` line in `~/.config/stack/backup.spec`. Re-run `makeshack apply` if `backup.spec` is missing or stale.
- **Backup failure details:** inspect `~/.cache/stack/stack-backup.log` and `journalctl --user -u stack-backup.service -n 50 --no-pager`.
- **Restore failure details:** inspect `~/.cache/stack/stack-restore.log`. For legacy `v0.1.x` archives containing `manifest.txt` without `files/stack/backup.spec`, use the pinned `v0.1.10` `stack-restore.sh` release asset.
- **Missing `[rclone-conf]` on restore:** required only when the archive references `oci` image archives and `files/stack/rclone.conf` was not embedded (`include_rclone_conf = false`) (or already present at `~/.config/stack/rclone.conf` on an existing host).
