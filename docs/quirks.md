# Quirks and Sharp Edges

Known platform, runtime, and tooling behaviors to expect when running Makeshack.

## Host & Podman

### Podman `>= 5.4.0` required
Makeshack checks `podman --version` in both `setup-host.sh` and `makeshack check`. Older distro packages (such as Ubuntu 24.04's Podman 4.x) are too old for the Quadlet features Makeshack relies on; use Ubuntu 26.04+ or Debian 13+ (Trixie).

### AppArmor & rootless user namespaces
On newer Ubuntu hosts, AppArmor restrictions on unprivileged user namespaces can break `pasta` networking. `makeshack check` runs a canary check:

```bash
podman unshare --rootless-netns true
```

On Ubuntu 26.04.1 LTS (`podman 5.7.0`, `pasta 0.0~git20260120.386b5f5-1ubuntu0.1`, kernel `7.0.0-48-generic x86_64`), this can fail during cleanup with:

```text
Error: rootless netns: cleanup: 1 error occurred: * rootless netns: kill network process: permission denied
```

Cause: the shipped `/etc/apparmor.d/usr.bin.pasta` profile lacks the rule allowing `podman` to signal `pasta`:

```text
signal (receive) peer=podman,
```

> **Important (Ubuntu 26.04.1):** The shipped `/etc/apparmor.d/usr.bin.pasta` only includes:
>
> ```text
> include <tunables/global>
> include <abstractions/pasta>
> ```
>
> There is **no** `local/usr.bin.pasta` include, so creating `/etc/apparmor.d/local/usr.bin.pasta` alone silently does nothing.

To fix:
1. Inspect `/etc/apparmor.d/usr.bin.pasta` to locate the `pasta` profile block (avoid blind `sed -i` edits that assume a single column-0 closing brace).
2. Add `signal (receive) peer=podman,` inside that profile block.
3. Reload the profile:

```bash
sudo apparmor_parser -r /etc/apparmor.d/usr.bin.pasta
```

4. Re-run `makeshack check` to verify `podman unshare --rootless-netns true` passes.

Alternatively, `scripts/setup-host.sh --fix-pasta-apparmor` applies this edit automatically with brace-depth validation and restores the original profile if `apparmor_parser -r` fails. (It cannot be combined with `--check-only`.)

This fix survives reboots, but a future `passt` package upgrade can overwrite `/etc/apparmor.d/usr.bin.pasta`—re-run `makeshack check` after upgrades.

If `podman unshare --rootless-netns true` fails with a different error, adjust or install the AppArmor userns profile for your host before expecting containers to start.

### Rootless low ports (`:80` / `:443`)
By default, Linux restricts unprivileged users from binding ports below `1024` (`net.ipv4.ip_unprivileged_port_start=1024`).
- `makeshack check` emits `WARN ports` (never `FAIL`) if the value is `> 80`.
- Pass `--set-low-ports` to `setup-host.sh` to write `/etc/sysctl.d/99-makeshack-ports.conf` (`net.ipv4.ip_unprivileged_port_start=80`).
- Local/dev stacks like `makeshack.toml` bind `8443:8443` so low ports aren't required.

### WSL2 notes
- Ensure systemd is enabled in `/etc/wsl.conf` (`[boot]\nsystemd=true`), because Quadlets require systemd user units.
- Be careful with shared Windows mounts (`/mnt/c/...`) for database volumes or secrets—file permissions (`0600`) and ownership behave differently than native Linux ext4 filesystems. Keep `~/.config/stack/` and Podman volumes inside the WSL2 Linux filesystem.
- `loginctl enable-linger` behavior can vary across WSL2 restarts compared to a bare-metal host or VPS.
- `systemctl --user start caddy.service` can pause for up to 90s while Podman's `podman-user-wait-network-online.service` waits on system-level `network-online.target`, which WSL2 does not always activate. Confirm with `systemctl --user list-jobs`. On a dev WSL2 host you can skip the wait with `systemctl --user mask podman-user-wait-network-online.service` (undo with `unmask`); leave it untouched on production VPS/Pi hosts.

## CLI behavior (`init`, `apply`, `eject`, `status`)

### `makeshack init` creates user-owned files and fails closed
- `makeshack init` never prepends `# managed-by: makeshack` to `makeshack.toml` or `index.html`.
- It checks only the exact target paths (not directory emptiness) via `fs::symlink_metadata`, catching regular files, directories, and symlinks including dangling ones. It pre-flights all targets before creating directories or writing any file, lists conflicts to stderr with a `--force` hint, and **always** refuses directories even with `--force`.
- For `static-site`, passing `--dir <path>` without `--site-dir` leaves `$HOME` untouched, writes only `<path>/makeshack.toml`, and prints a note explaining how to scaffold `index.html` with `--site-dir`. Passing a custom `--site-dir` prints a reminder to update `volumes = ["%h/.config/stack/site:/srv/static:ro,Z"]` in `makeshack.toml` if it differs from `~/.config/stack/site`.

### Static `Caddyfile` enforces `admin off`
Makeshack never enables Caddy's runtime admin API. Reloading Caddy config happens through standard unit restarts/reloads, keeping runtime state strictly equal to the file on disk.

### Stale managed units are warned, never auto-deleted
If you rename or remove a network, volume, or service in `makeshack.toml` and re-run `makeshack apply`, Makeshack scans `~/.config/containers/systemd/` (or `--systemd-dir`) for files starting with `# managed-by: makeshack` that are no longer in your manifest and prints:

```text
WARN stale managed unit (not deleted): /home/<user>/.config/containers/systemd/old-worker.container
```

It never deletes them automatically so running workloads and data stay safe. Disable, remove, and run `systemctl --user daemon-reload` yourself once verified.

### `--systemd-dir`, `--stack-dir`, and `--user-systemd-dir` pairing on `apply`
`makeshack apply` refuses partial overrides (passing only `--systemd-dir`, only `--stack-dir`, or `--user-systemd-dir` without `--systemd-dir` and `--stack-dir`) so a test or staging run cannot accidentally mix temporary output with live defaults under `$HOME`. When `[backup]` is enabled, `--user-systemd-dir` is also required alongside `--systemd-dir` and `--stack-dir` so staged runs never touch `$HOME/.config/systemd/user`. Passing `--systemd-dir` or `--user-systemd-dir` disables automatic `systemctl --user daemon-reload`, and staged runs skip probing `$HOME/.local/bin/stack-backup.sh`.

Note that the generated `caddy.container` always mounts `%h/.config/stack/Caddyfile:/etc/caddy/Caddyfile:ro` regardless of `--stack-dir`, so staged units still point at the standard runtime path once installed.

### Unmanaged files and symlinks
- `makeshack apply` refuses to overwrite existing files without `# managed-by: makeshack`—and refuses symlinks (including dangling ones)—unless `--force` is passed.
- `makeshack eject` only strips the header from regular managed files. It skips symlinks, temp files, and unmanaged files (such as `.env` secrets), and never restarts containers.

### `makeshack check` warns on backups, never fails
Missing `backup.pub`, `rclone.conf`, `backup.env`, a missing/mismatched/symlinked `stack-backup.sh` (`--spec-version`, refusing to execute symlinks or non-regular files), a malformed/symlinked `backup.spec` (when present), or an inactive `stack-backup.timer` emit `WARN` rather than `FAIL`, so fresh hosts without backups configured still pass core runtime checks.

### `makeshack apply` rejects `services.caddy` with top-level `[caddy]`
Both target `caddy.container`, so defining `[services.caddy]` (or `container_name = "caddy"`) alongside top-level `[caddy]` is rejected as an error.

## Backups & object storage

### Terminal scrollback on in-host `age-keygen`
If you choose mode 2 in `setup-backup.sh` (generate keypair on host), clearing the screen with escape codes does **not** reliably erase terminal scrollback, SSH session logs, or `tmux` buffers. Prefer mode 1: generate the keypair offline on your laptop and paste only the `age1...` public key.

### Bucket-scoped tokens & `no_check_bucket = true`
Cloudflare R2 and Backblaze B2 tokens scoped to a single bucket often lack account-level bucket check/create permissions. Setting `no_check_bucket = true` in `[backups]` (enabled by default in `setup-backup.sh` for scoped tokens) prevents spurious `rclone` failures. On Ubuntu 26.04's `rclone v1.60.1-DEV`, `provider = Cloudflare` with `no_check_bucket = true` is verified against Cloudflare R2 (smoke test, upload, and restore download); Backblaze B2 and generic S3 remain pending live-VPS testing.

### Write-only tokens vs smoke test
`setup-backup.sh`'s optional smoke test runs `rclone lsf --max-depth 1`. A strictly write-only token may fail `lsf` even though backups upload fine; `setup-backup.sh` keeps your config files and notes this clearly.

### Lifecycle expiry on `backups/` vs `images/`
Content-addressed OCI archives live under `images/` and are referenced by SHA-256 from `meta/images.tsv` inside `backups/stack-*.tar.age`. Expiring `images/` breaks restores of older backups.

### `env_files` are not read during `apply`
Makeshack intentionally does not inspect `.env` files during manifest parsing or rendering. Under `[backup.databases.<id>]` with `kind = "postgres"`, if `POSTGRES_USER` or `POSTGRES_DB` lives only inside `env_files` (not inline `[services.<svc>].env`), specify `user` and `database` explicitly in `makeshack.toml`.

### External bind mounts and `localhost/*` images
- Host bind mounts outside `%h/.config/stack/` are not auto-discovered into `backup.spec`; `makeshack apply` warns unless you cover them with `paths` or `exclude_paths`.
- Service images prefixed with `localhost/` trigger a warning unless declared under `[backup.images.<id>]` (`strategy = "file"`, `"save"`, or `"skip"`).

### `kind = "sqlite"` deferred to `v0.2.1`
`kind = "sqlite"` is rejected by `v0.2.0` schema validation. Use `kind = "command"` in `v0.2.0`, stopping writers or using WAL-safe `.backup`, and watch for raw volume snapshots shadowing logical dumps on restore. See [Backups and Restore](backups-and-restore.md#sqlite-in-v020).

### `v0.1.10` unmanaged backup unit migration
`v0.1.10` installed unmanaged `stack-backup.{service,timer}` demo templates without `# managed-by: makeshack`. Before running `makeshack apply` on a `v0.2.0` manifest with `[backup]`, inspect and remove those two files (`rm -f ~/.config/systemd/user/stack-backup.service ~/.config/systemd/user/stack-backup.timer`) rather than reaching for global `--force`, which applies to `Caddyfile` and Quadlets as well. Legacy `v0.1.x` archives require the pinned `v0.1.10` `stack-restore.sh`—see [RESTORE.md](../RESTORE.md).
