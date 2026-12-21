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
~~~bash
chmod 600 /tmp/recovery.key
./stack-restore.sh "/tmp/<BACKUP_FILE>.tar.age" /tmp/recovery.key
~~~

## 3. Clean up temporary recovery material
~~~bash
rm -rf /tmp/recovery.key /tmp/rclone.conf /tmp/*.tar.age
~~~
