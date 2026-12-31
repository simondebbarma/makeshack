# Clean-Room Restore (No Makeshack Required)

Restores any backup made with Makeshack `v0.2.0` or newer, strictly from its embedded `files/stack/backup.spec` onto a blank Ubuntu 26.04+ or Debian 13+ host using only stock Linux tools.

## Prerequisites
- Stock packages: `podman`, `passt`, `uidmap`, `age`, `rclone`, `curl`, `ca-certificates`
- User lingering enabled: `sudo loginctl enable-linger "$USER"`
- Low ports allowed, if your stack publishes ports 80–1023 (such as `80:80` / `443:443`); otherwise the restore stops at step 7 (set it, then rerun the same command): `echo 'net.ipv4.ip_unprivileged_port_start=80' | sudo tee /etc/sysctl.d/99-makeshack-ports.conf && sudo sysctl --system`
- On Ubuntu 26.04, a working AppArmor profile for `pasta`: run `podman unshare --rootless-netns true`. If it fails with `kill network process: permission denied`, add `signal (receive) peer=podman,` just above the closing `}` of the `pasta` profile in `/etc/apparmor.d/usr.bin.pasta`, then run `sudo apparmor_parser -r /etc/apparmor.d/usr.bin.pasta`. The restore can finish without this, but services may fail when stopped later
- Offline `age` private key (`/tmp/recovery.key`, `0600`). If restoring an image fails with `no identity matched any of the recipients`, the backup key was changed before that backup: put the old private key in the same file too, on its own line
- Bucket name and R2/B2/S3 read credentials (`/tmp/rclone.conf`) to fetch the backup bundle (and any `oci` image archives)

> **Legacy `v0.1.x` archives:** Older archives containing `manifest.txt` without `files/stack/backup.spec` cannot be restored by this script. Download and verify the pinned `v0.1.10` `stack-restore.sh` from GitHub Releases to restore them.

## 1. Fetch `stack-restore.sh` and download the encrypted backup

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

*(Replace `backups` with your configured `[backup].remote` name if customized.)*

**Without GitHub:** backups also hold a copy of `stack-restore.sh`. Skip the `curl` commands, download the backup as above, then take the script out of it:

~~~bash
chmod 600 /tmp/recovery.key
age -d -i /tmp/recovery.key "/tmp/<BACKUP_FILE>.tar.age" | tar -xOf - ./bin/stack-restore.sh > /tmp/stack-restore.sh
less /tmp/stack-restore.sh
chmod 700 /tmp/stack-restore.sh
~~~

Backups made before `v0.2.2`, or by a server without `~/.local/bin/stack-restore.sh`, don't have it (`tar` says `Not found in archive`).

## 2. Decrypt and restore

```text
stack-restore.sh [-v|--verbose] [--force] <backup.tar.age> <age-private-key-file> [rclone-conf]
```

~~~bash
chmod 600 /tmp/recovery.key
/tmp/stack-restore.sh "/tmp/<BACKUP_FILE>.tar.age" /tmp/recovery.key /tmp/rclone.conf
~~~

What `stack-restore.sh` does:
- Verifies `meta/format.txt` (`format_version=2`, `spec_version=1`), `meta/checksums.sha256` (covering `databases/`, `volumes/`, `files/`, `bin/`, `meta/images.tsv`, and `meta/paths.tsv`, excluding `meta/format.txt` and `meta/checksums.sha256` itself; requires `files/stack/rclone.conf` when `include_rclone_conf = true`), and outer/inner tarball safety (rejects `/*`, `..` traversal, unsafe hardlinks, writes through symlinks, and special device files) before writing any file.
- Checks rootless writability for every restore target before proceeding. If your backup includes absolute external `paths` outside `$HOME` (for example `/etc/...`), they must already be writable by the unprivileged restore user (or adjusted before running restore).
- Restores Quadlets and their drop-ins (`~/.config/containers/systemd/*.d/*.conf`), `~/.config/stack/*`, env files, paths, `~/.config/systemd/user/stack-backup.{service,timer}`, `~/.local/bin/stack-backup.sh`, and `~/.local/bin/stack-restore.sh` (unless one is already there). Restores `0600` on `backup.spec`, `backup.pub`, `backup.env`, `rclone.conf`, and `files/env/*`, `0700` on `stack-backup.sh`, and preserves original modes (e.g. `0644`) on `Caddyfile`, Quadlets, systemd-user units, and `files/paths/*` via `cp -p` / `tar -xzpf` under `umask 077`. Without `--force`, Quadlets and drop-ins refuse any existing file or symlink (`-e` / `-L`, including 0-byte files); stack files, env files, file-kind `paths`, systemd-user units, custom `oci_dest` targets, and `stack-backup.sh` refuse non-empty files or symlinks (`-s` / `-L`); and directory targets, and directories below them, refuse symlinks (`-L`).
- Refuses, even with `--force`, when a Postgres data volume or directory already holds data, because the dump only loads into an empty database. Back up that data if you need it, then follow the error. Databases restored with your own commands (`kind = "command"`) are not checked.
- Pulls pinned image digests (re-tagging to the expected service tags, except for images your Quadlets already pin by digest, `image@<algorithm>:<digest>`) or downloads, decrypts, checksum-verifies, and loads `oci` archives from object storage.
  - The 3rd `[rclone-conf]` argument is **optional** when the backup contains zero `oci` archives, or when `files/stack/rclone.conf` was embedded in the archive (`include_rclone_conf = true`). There is no implicit `/tmp/rclone.conf` fallback. If it is needed and missing, the restore stops before it changes anything.
- Imports volumes with the owner and mode of their top folder (using `tar` for a volume with symlinks leading above that folder, which `podman volume import` refuses), starts services in order, runs database readiness/restore hooks (`postgres` and `command`), and verifies configured `[[backup.healthchecks]]`.
  - Without `--force`, refuses a volume that already has data in it, before it changes anything. With `--force`, stops every declared service, **deletes everything in each volume in the backup** and fills it from the backup.
  - For Postgres, creates declared databases that the image doesn't, and loads the saved roles before each dump. Messages in the log that a role already exists are normal.
  - Restarts the services of `command` databases once their data is loaded, so apps open the restored files. A database kept only inside its container would be lost by that, so its service is not restarted and you get a warning.
  - If a healthcheck fails, or a container is unhealthy or not running, `stack-restore.sh` **exits `1`** with a `journalctl` hint and writes the failure to the log. Your files and data are restored at that point, and the backup timer is on.
- **If only step 7 or the checks after it fail,** fix the cause and run the same command again without `--force`. It keeps the restored data and any files you fixed, and only starts the services, turns on the backup timer and repeats the checks. This works while that data is still in place; otherwise the restore starts over, with the usual overwrite checks. A `command` database also has to be in the same container as before.
- Writes logs to `~/.cache/stack/stack-restore.log` (`0600`); pass `-v` / `--verbose` to stream output directly.

> **Retention note:** Keep the R2 **Default Multipart Abort Rule** enabled, and scope any age-based expiry rule (e.g., 30–90 days) strictly to the `backups/` prefix so content-addressed archives under `images/` never expire out from under older backups.

## 3. Clean up temporary recovery material

~~~bash
rm -rf /tmp/recovery.key /tmp/rclone.conf /tmp/stack-restore.sh /tmp/SHA256SUMS.txt /tmp/*.tar.age
~~~
