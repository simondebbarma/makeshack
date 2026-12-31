# Quirks and Sharp Edges

Known platform, runtime, and tooling behaviors to expect when running Makeshack.

## Quick index

| Symptom / Topic | Short answer |
| :--- | :--- |
| [Podman `< 5.4.0`](#podman--540-required) | Use Ubuntu 26.04+ or Debian 13+. |
| [`kill network process: permission denied`](#apparmor--rootless-user-namespaces) | Run `setup-host.sh --fix-pasta-apparmor` (Ubuntu 26.04.1). |
| [Low ports (`:80` / `:443`)](#rootless-low-ports-80--443) | Pass `--set-low-ports` to `setup-host.sh`. |
| [WSL2 hangs on `start caddy.service`](#wsl2-notes) | Mask `podman-user-wait-network-online.service` (dev WSL2 only). |
| [`apply` rejects partial dir overrides](#--systemd-dir---stack-dir-and---user-systemd-dir-pairing-on-apply) | Pass `--systemd-dir` + `--stack-dir` (+ `--user-systemd-dir` with `[backup]`). |
| [`rclone` bucket-scoped token errors](#bucket-scoped-tokens--no_check_bucket--true) | Keep `no_check_bucket = true` in `[backups]`. |
| [`POSTGRES_USER` missing with `[backup]`](#env_files-are-not-read-during-apply) | Set `user` / `database` explicitly under `[backup.databases.<id>]`. |
| [`kind = "sqlite"` rejected](#kind--sqlite-is-not-supported-yet) | Use `kind = "command"` with WAL-safe `.backup`. |

---

## Host & Podman

### Podman `>= 5.4.0` required

Both `setup-host.sh` and `makeshack check` enforce `podman >= 5.4.0`. Older distro packages (e.g. Ubuntu 24.04's Podman 4.x) lack required Quadlet features—use Ubuntu 26.04+ or Debian 13+ (Trixie).

### AppArmor & rootless user namespaces

`makeshack check` runs a canary: `podman unshare --rootless-netns true`.

On Ubuntu 26.04.1 LTS (`podman 5.7.0`, `pasta 0.0~git20260120.386b5f5-1ubuntu0.1`, kernel `7.0.0-48-generic x86_64`), cleanup can fail with:

```text
Error: rootless netns: cleanup: 1 error occurred: * rootless netns: kill network process: permission denied
```

- **Cause:** `/etc/apparmor.d/usr.bin.pasta` lacks `signal (receive) peer=podman,`. Ubuntu 26.04.1 ships **no** `local/usr.bin.pasta` include, so creating `/etc/apparmor.d/local/usr.bin.pasta` silently does nothing.
- **Fast fix:** run `scripts/setup-host.sh --fix-pasta-apparmor` (brace-depth validated, rolls back if `apparmor_parser -r` fails; cannot be combined with `--check-only`).
- **Manual fix:**
  1. Inspect `/etc/apparmor.d/usr.bin.pasta` to locate the `pasta` profile block (avoid blind `sed -i` edits assuming one column-0 `}`).
  2. Add `signal (receive) peer=podman,` inside that profile block.
  3. Reload with `sudo apparmor_parser -r /etc/apparmor.d/usr.bin.pasta`.
  4. Verify with `makeshack check` (`podman unshare --rootless-netns true`).

> Survives reboots and normal `passt` upgrades. If a new `passt` version changes this file, `apt` asks which copy to keep: choose `N` (the default) to keep the fix, then run `makeshack check`. Ubuntu's automatic updates can't ask, so they **skip** that `passt` upgrade, including security fixes, until you run `sudo apt upgrade` yourself. Purging and reinstalling `passt` removes the fix. For other userns errors, adjust your host AppArmor profile before starting containers.

### Rootless low ports (`:80` / `:443`)

Linux blocks unprivileged binds below `1024` by default (`net.ipv4.ip_unprivileged_port_start=1024`).

- `makeshack check` emits `WARN ports` (never `FAIL`) when `> 80`.
- Pass `--set-low-ports` to `setup-host.sh` to write `/etc/sysctl.d/99-makeshack-ports.conf` (`net.ipv4.ip_unprivileged_port_start=80`).
- Local/dev manifests bind `8443:8443` so low ports aren't required.

### WSL2 notes

- Enable systemd in `/etc/wsl.conf` (`[boot]\nsystemd=true`) — Quadlets require systemd user units.
- Keep `~/.config/stack/` and Podman volumes inside the Linux ext4 filesystem, not `/mnt/c/...` (`0600` permissions and ownership differ).
- `loginctl enable-linger` can behave differently across WSL2 restarts than on bare metal or VPS.
- `systemctl --user start caddy.service` can stall up to 90s waiting on `podman-user-wait-network-online.service` (check with `systemctl --user list-jobs`). On dev WSL2 only, mask it with `systemctl --user mask podman-user-wait-network-online.service` (undo with `unmask`); leave untouched on VPS/Pi hosts.

---

## CLI behavior (`init`, `apply`, `eject`, `status`)

### `makeshack init` creates user-owned files and fails closed

- Never adds `# managed-by: makeshack` to `makeshack.toml` or `index.html`.
- Checks exact target paths via `fs::symlink_metadata` (catches files, dirs, and dangling symlinks) before creating directories or writing files. Lists conflicts with a `--force` hint and **always** refuses directories even with `--force`.
- For `static-site`, `--dir <path>` without `--site-dir` leaves `$HOME` untouched, writes only `<path>/makeshack.toml`, and notes how to scaffold `index.html`. A custom `--site-dir` reminds you to update `volumes = ["%h/.config/stack/site:/srv/static:ro,Z"]`.

### Static `Caddyfile` enforces `admin off`

Caddy's runtime admin API is never enabled. That also means Caddy can't reload its config: after `apply` changes the `Caddyfile`, run `systemctl --user restart caddy.service`.

### Stale managed units are warned, never auto-deleted

Removing or renaming a unit in `makeshack.toml` prints a warning instead of deleting it:

```text
WARN stale managed unit (not deleted): /home/<user>/.config/containers/systemd/old-worker.container
```

Disable, remove, and run `systemctl --user daemon-reload` yourself once verified.

### `--systemd-dir`, `--stack-dir`, and `--user-systemd-dir` pairing on `apply`

`makeshack apply` rejects partial overrides so staged runs never mix temp output with `$HOME`:

- Pass `--systemd-dir` and `--stack-dir` together.
- When `[backup]` is enabled, `--user-systemd-dir` is also required.
- Passing `--systemd-dir` or `--user-systemd-dir` disables automatic `daemon-reload` and skips probing `$HOME/.local/bin/stack-backup.sh`.

> Generated `caddy.container` always mounts `%h/.config/stack/Caddyfile:/etc/caddy/Caddyfile:ro` regardless of `--stack-dir`.

### Unmanaged files and symlinks

- `makeshack apply` refuses files without `# managed-by: makeshack` and all symlinks (including dangling ones) unless `--force` is passed.
- `makeshack eject` strips headers only from regular managed files; skips symlinks, temp files, and unmanaged files (such as `.env` secrets); never restarts containers.

### `makeshack check` warns on backups, never fails

Missing `backup.pub`, `rclone.conf`, `backup.env`, missing/mismatched/symlinked `stack-backup.sh` (`--spec-version`, refusing non-regular files), a `stack-backup.sh` older than the CLI (`--version`), malformed/symlinked `backup.spec`, an inactive `stack-backup.timer`, or a failed last backup emit `WARN` rather than `FAIL`.

The result of the last backup comes from systemd, which forgets it at a reboot, and forgets a successful one while the timer is off. To hear about a failure when it happens, see [Alerts when a backup fails](backups-and-restore.md#alerts-when-a-backup-fails).

### `makeshack apply` rejects `services.caddy` with top-level `[caddy]`

Both target `caddy.container`, so defining `[services.caddy]` (or `container_name = "caddy"`) alongside top-level `[caddy]` fails immediately.

---

## Backups & object storage

### Terminal scrollback on in-host `age-keygen`

Mode 2 in `setup-backup.sh` clears the terminal, which does **not** reliably wipe scrollback, SSH session logs, or `tmux` buffers. Prefer mode 1: generate keys offline and paste only `age1...`.

### Bucket-scoped tokens & `no_check_bucket = true`

Single-bucket R2/B2 tokens often lack account-level bucket check/create permissions. `no_check_bucket = true` (default in `setup-backup.sh` for scoped tokens) prevents spurious `rclone` failures.

> **Status:** On Ubuntu 26.04's `rclone v1.60.1-DEV`, `provider = Cloudflare` with `no_check_bucket = true` is **verified against Cloudflare R2** (smoke test, upload, and restore download); Backblaze B2 and generic S3 remain **pending**.

### Write-only tokens vs smoke test

`setup-backup.sh` tests with `rclone lsf --max-depth 1`. Strictly write-only tokens may fail listing while uploads succeed; config files are kept either way.

### Lifecycle expiry on `backups/` vs `images/`

`meta/images.tsv` inside `backups/stack-*.tar.age` references content-addressed archives under `images/` by SHA-256. Never expire `images/` on the same schedule as `backups/`.

### `env_files` are not read during `apply`

If `POSTGRES_USER` or `POSTGRES_DB` lives only in `env_files` (not inline `[services.<svc>].env`), set `user` and `database` explicitly under `[backup.databases.<id>]`.

### External bind mounts and `localhost/*` images

- Host bind mounts outside `%h/.config/stack/` are not auto-discovered into `backup.spec`; `apply` warns unless covered by `paths` or `exclude_paths`.
- `localhost/*` service images warn unless declared under `[backup.images.<id>]` (`file`, `save`, or `skip`).

### `kind = "sqlite"` is not supported yet

Rejected by `apply`; see [issue 41](https://github.com/simondebbarma/makeshack/issues/41). Use `kind = "command"` with stopped writers or WAL-safe `.backup`, and guard against volume snapshots shadowing restored logical dumps. See [Backups and Restore](backups-and-restore.md#sqlite-in-v020).

### `v0.1.10` unmanaged backup unit migration

`v0.1.10` installed unmanaged `stack-backup.{service,timer}` files (no `# managed-by: makeshack`). Remove those two files explicitly before running `makeshack apply` with `[backup]` rather than using global `--force` (which also touches `Caddyfile` and Quadlets). Legacy `v0.1.x` archives require pinned `v0.1.10` `stack-restore.sh` — see [RESTORE.md](../RESTORE.md).
