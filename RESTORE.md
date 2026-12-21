# Clean-Room Restore (No Makeshack Required)

Restores PostgreSQL, Active Storage uploads, Rails OCI image, Quadlets, Caddyfile, secrets, and the backup timer onto a blank Ubuntu 26.04+ or Debian 13+ host using only stock Linux tools.

## Prerequisites
- Stock packages: `podman`, `passt`, `uidmap`, `age`, `rclone`, `curl`, `ca-certificates`
- User lingering enabled: `sudo loginctl enable-linger "$USER"`
- Offline `age` private key (`/tmp/recovery.key`)
- Bucket name and R2/B2 read credentials (`/tmp/rclone.conf`)

## 1. Download the latest encrypted backup
~~~bash
rclone --config /tmp/rclone.conf ls "backups:<BUCKET>/backups/"
rclone --config /tmp/rclone.conf copyto \
  "backups:<BUCKET>/backups/<BACKUP_FILE>.tar.age" \
  "/tmp/<BACKUP_FILE>.tar.age"
~~~

## 2. Decrypt and restore
`stack-restore.sh` extracts `db.sql.gz` and `storage.tar.gz`, reads the pinned `image_key` and `image_sha256` from `manifest.txt`, fetches the matching encrypted OCI archive from `backups:<BUCKET>/images/` via `/tmp/rclone.conf` (or an optional 3rd `[rclone-conf]` argument), and verifies its SHA-256 checksum before calling `podman load`.
~~~bash
chmod 600 /tmp/recovery.key
./stack-restore.sh "/tmp/<BACKUP_FILE>.tar.age" /tmp/recovery.key /tmp/rclone.conf
~~~

> **Retention note:** Keep the R2 **Default Multipart Abort Rule** enabled, and scope any age-based expiry rule (e.g., 30–90 days) strictly to the `backups/` prefix so content-addressed archives under `images/` never expire out from under older backups.

## 3. Clean up temporary recovery material
~~~bash
rm -rf /tmp/recovery.key /tmp/rclone.conf /tmp/*.tar.age
~~~
