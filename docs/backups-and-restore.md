# Backups and Restore

Makeshack treats backups as plain, encrypted POSIX archives pushed to S3-compatible object storage—with zero dependency on the `makeshack` binary for recovery.

## Trust model

- **Public key on the server, private key offline.** Only `~/.config/stack/backup.pub` (`age1...`) belongs on the host. Your `age` private key (`AGE-SECRET-KEY-...`) stays offline in a password manager, encrypted USB, or paper copy.
- **Compromised server ≠ compromised backup history.** Combined with Object Lock / immutability on the bucket, an attacker with root on the server can neither decrypt past backups nor delete locked archives.
- **Independent recovery.** A blank host needs only stock Linux tools (`podman`, `passt`, `uidmap`, `age`, `rclone`), your offline `age` private key, and bucket read credentials.

## Guided setup (`scripts/setup-backup.sh`)

Run `scripts/setup-backup.sh` to create the three files that `makeshack check` probes:

- `~/.config/stack/backup.pub` (`0600`) — `age` public key only
- `~/.config/stack/rclone.conf` (`0600`) — S3-compatible `[backups]` remote
- `~/.config/stack/backup.env` (`0600`) — `BACKUP_BUCKET=<bucket>`

### `age` key modes

1. **Paste an existing `age1...` public key (recommended default).** Generate the keypair offline on your own machine (`age-keygen -o makeshack-backup.key`) and paste only the public key. The private key never touches the server. You can even paste an `age1...` key directly at the `[1/2]` menu prompt—`setup-backup.sh` detects and validates it automatically.
2. **Generate a new keypair on this host.** `age-keygen` runs strictly in memory (never written to disk), prints the private key once, warns about terminal scrollback / SSH / tmux logs, and requires `[y/N]` confirmation before writing `backup.pub`. Answering anything other than `y` aborts without writing any file.

Both modes verify the public key with `printf '' | age -r "$PUBKEY" >/dev/null`. Invalid menu selections retry inline instead of aborting.

### Storage providers

`setup-backup.sh` configures the `[backups]` remote using `type = s3` and `env_auth = false`:

- **Cloudflare R2 (default):** `provider = Cloudflare`, `region = auto`, `acl = private`, `endpoint = https://<account-id>.r2.cloudflarestorage.com`. If you paste an endpoint with a trailing `/<bucket>` path, `setup-backup.sh` offers to strip it automatically.
- **Backblaze B2 (S3-compatible API):** `provider = Other`, `endpoint = https://s3.<region>.backblazeb2.com`.
- **Generic S3-compatible (MinIO, Wasabi, Hetzner, etc.):** `provider = Other`, optional `region`, custom `http://` or `https://` endpoint.

Secrets are entered with `read -r -s` (no echo). Before writing `rclone.conf` and `backup.env`, `setup-backup.sh` prints a summary (with the secret hidden) and asks for `[Y/n]` confirmation; answering `n` lets you re-enter the fields without exiting. When using a bucket-scoped token (default `Y`), `no_check_bucket = true` is added so `rclone` doesn't fail on missing account-level bucket creation/check permissions.

At the end of remote setup, `setup-backup.sh` offers an optional connectivity smoke test:

```bash
rclone --config ~/.config/stack/rclone.conf lsf --max-depth 1 "backups:<bucket>"
```

If the test fails, your config files are kept (strictly write-only tokens may fail listing while uploads still work).

## Bucket layout and retention rules

The reference backup script stores two distinct prefixes:

- `backups/stack-<timestamp>.tar.age` — DB dump, volume tarball, Quadlets, `Caddyfile`, configs/secrets, backup unit, and `manifest.txt`.
- `images/<name>-<sha256>.oci.tar.age` — content-addressed app OCI archive, uploaded once and pinned by `image_key` / `image_sha256` in `manifest.txt`.

> **Critical retention rule:** Scope any age-based lifecycle expiry (e.g. 30–90 days) **strictly to the `backups/` prefix**. Never expire `images/` on the same schedule, or older backups will point to missing OCI archives. On Cloudflare R2, keep the **Default Multipart Abort Rule** enabled.

## Demo backup templates (opt-in)

`scripts/stack-backup.sh`, `scripts/stack-backup.service`, and `scripts/stack-backup.timer` are **demo/reference templates** hardcoded to the demo stack:

- Container: `postgres` (user `app`, database `app_production`)
- Volume: `storage`
- Env files: `postgres.env`, `rails.env`
- OCI archive: `~/.local/share/stack/images/demo-rails.oci.tar`

During `setup-backup.sh`, installing and enabling them defaults to **NO (`[y/N]`)** with an explicit warning. If you skip them, `makeshack check` honestly reports `WARN stack-backup.timer` until you install your own backup unit.

When opted in, `setup-backup.sh` copies templates from the local clone directory if present, or downloads them from GitHub Releases (`latest` by default, or `--version <tag>` / `MAKESHACK_VERSION`) and verifies each file against `SHA256SUMS.txt` before installing.

## Clean-room restore

When you need to restore onto a blank host, follow the standalone runbook at the repository root:

- [**RESTORE.md**](../RESTORE.md) — zero dependency on the `makeshack` binary.

`scripts/stack-restore.sh` is also a demo/reference template matching the names above; customize them before restoring a non-demo stack. It validates `BACKUP_BUCKET`, `image_key`, `image_sha256`, and optional pinned `postgres_image` / `caddy_image` digests from `manifest.txt` (re-tagging pulled digests back to the expected Quadlet tags), and requires an explicit `[rclone-conf]` argument if not using `~/.config/stack/rclone.conf` (no implicit `/tmp/rclone.conf` fallback). After starting services, it polls `https://localhost:8443/up` for up to 30s and only reports healthy once HTTP 200 arrives (otherwise it prints a warning with log-inspection commands).

## Quiet output and logs

`scripts/setup-host.sh`, `scripts/stack-backup.sh`, and `scripts/stack-restore.sh` stay quiet by default and capture detailed command output to `0600` log files under `~/.cache/stack/` (with `umask 077`, overwritten on each run):

- `~/.cache/stack/setup-host.log` (never created during `--check-only`)
- `~/.cache/stack/stack-backup.log`
- `~/.cache/stack/stack-restore.log`

On failure, each script automatically prints the last 25 lines of its log and the full log path. Pass `-v` / `--verbose` (or set `MAKESHACK_VERBOSE=1`) to stream output directly instead. `makeshack backup --verbose` streams step summaries via `journalctl --user -u stack-backup.service -f -n 0 --no-pager` while raw command logs remain in `~/.cache/stack/stack-backup.log` (falling back to running `~/.local/bin/stack-backup.sh` with `MAKESHACK_VERBOSE=1` when the unit is not installed).
