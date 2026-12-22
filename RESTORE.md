# Clean-Room Restore (No Makeshack Required)

Restores PostgreSQL, Active Storage uploads, Rails OCI image, Quadlets, Caddyfile, secrets, and the backup timer onto a blank Ubuntu 26.04+ or Debian 13+ host using only stock Linux tools.

## Prerequisites
- Stock packages: `podman`, `passt`, `uidmap`, `age`, `rclone`, `curl`, `ca-certificates`
- User lingering enabled: `sudo loginctl enable-linger "$USER"`
- Offline `age` private key (`/tmp/recovery.key`)
- Bucket name and R2/B2 read credentials (`/tmp/rclone.conf`)

## 1. Fetch `stack-restore.sh` and download the latest encrypted backup
> **Template note:** [`scripts/stack-restore.sh`](scripts/stack-restore.sh) (along with [`scripts/stack-backup.sh`](scripts/stack-backup.sh), [`scripts/stack-backup.service`](scripts/stack-backup.service), and [`scripts/stack-backup.timer`](scripts/stack-backup.timer)) is a **demo/reference template** hardcoded to the default demo stack (`postgres`, `app_production`, `storage`, `rails`, `caddy`, `demo-rails`). Adjust those names if restoring a customized stack.

~~~bash
curl -fsSL https://github.com/simondebbarma/makeshack/releases/latest/download/stack-restore.sh \
  -o /tmp/stack-restore.sh
curl -fsSL https://github.com/simondebbarma/makeshack/releases/latest/download/SHA256SUMS.txt \
  -o /tmp/SHA256SUMS.txt
(cd /tmp && sha256sum --ignore-missing -c SHA256SUMS.txt)
less /tmp/stack-restore.sh
chmod 700 /tmp/stack-restore.sh

rclone --config /tmp/rclone.conf ls "backups:<BUCKET>/backups/"
rclone --config /tmp/rclone.conf copyto \
  "backups:<BUCKET>/backups/<BACKUP_FILE>.tar.age" \
  "/tmp/<BACKUP_FILE>.tar.age"
~~~

## 2. Decrypt and restore
`stack-restore.sh` extracts `db.sql.gz` and `storage.tar.gz`, reads the pinned `image_key` and `image_sha256` from `manifest.txt`, fetches the matching encrypted OCI archive from `backups:<BUCKET>/images/` via `/tmp/rclone.conf` (or an optional 3rd `[rclone-conf]` argument), decrypts and verifies its SHA-256 checksum in a temporary directory, moves it into `~/.local/share/stack/images/`, and calls `podman load`.
~~~bash
chmod 600 /tmp/recovery.key
/tmp/stack-restore.sh "/tmp/<BACKUP_FILE>.tar.age" /tmp/recovery.key /tmp/rclone.conf
~~~

> **Retention note:** Keep the R2 **Default Multipart Abort Rule** enabled, and scope any age-based expiry rule (e.g., 30–90 days) strictly to the `backups/` prefix so content-addressed archives under `images/` never expire out from under older backups.

## 3. Clean up temporary recovery material
~~~bash
rm -rf /tmp/recovery.key /tmp/rclone.conf /tmp/stack-restore.sh /tmp/SHA256SUMS.txt /tmp/*.tar.age
~~~
