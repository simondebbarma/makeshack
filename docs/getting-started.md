# Getting Started

This guide takes a fresh Ubuntu 26.04+ or Debian 13+ Linux host from zero to running rootless Podman Quadlets, static Caddy, and encrypted offsite backups—without handing root control to a daemon.

## Prerequisites

- Linux host with **systemd** and **cgroup v2**
- Architecture: `x86_64` or `aarch64`
- `podman >= 5.4.0` (installed by `setup-host.sh` on Debian/Ubuntu)

## 1. Prepare the host (one-time)

Because host setup uses `sudo`, `apt-get`, `loginctl`, and optional `sysctl`, download, verify, and inspect `setup-host.sh` before running it:

```bash
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/setup-host.sh
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/SHA256SUMS.txt
sha256sum --ignore-missing -c SHA256SUMS.txt
less setup-host.sh
bash setup-host.sh                    # Add --set-low-ports for :80/:443 or --fix-pasta-apparmor on Ubuntu 26.04.1
```

To inspect host readiness without installing packages or changing `sysctl`:

```bash
bash setup-host.sh --check-only
```

What `setup-host.sh` does:
- Installs `podman`, `passt`, `uidmap`, `age`, and `rclone` (via `apt-get`; warns on other distros)
- Enables systemd user lingering (`loginctl enable-linger`)
- Optionally writes `/etc/sysctl.d/99-makeshack-ports.conf` with `net.ipv4.ip_unprivileged_port_start=80` when `--set-low-ports` is passed
- Optionally adds `signal (receive) peer=podman,` to `/etc/apparmor.d/usr.bin.pasta` and reloads it (with brace-depth checks and rollback on `apparmor_parser` failure) when `--fix-pasta-apparmor` is passed
- Checks that installed `podman` is `>= 5.4.0`

## 2. Install `makeshack`

`install.sh` is strictly non-interactive, downloads the static `musl` binary for your architecture, verifies its SHA-256 checksum, and installs to `~/.local/bin/makeshack` (`0755`):

```bash
# Latest stable release
curl -fsSL https://raw.githubusercontent.com/simondebbarma/makeshack/main/scripts/install.sh | bash

# Or pin a specific version / pre-release (GitHub /latest skips pre-releases)
curl -fsSL https://raw.githubusercontent.com/simondebbarma/makeshack/v0.1.11/scripts/install.sh | MAKESHACK_VERSION=v0.1.11 bash
```

If `~/.local/bin` isn't on your `PATH`, add it as printed at the end of the script.

## 3. Check, scaffold, and launch

```bash
makeshack check                        # Read-only host + backup readiness checks
makeshack init                         # Writes makeshack.toml + ~/.config/stack/site/index.html
makeshack apply --dry-run              # Preview generated Quadlets and Caddyfile
makeshack apply                        # Atomically write units and reload systemd --user
systemctl --user start caddy.service   # Live at https://localhost:8443
makeshack status                       # Inspect configured containers and health
```

Open `https://localhost:8443` (or run `curl -kfsS https://localhost:8443`) to confirm the welcome page is serving over internal TLS.

When using `--dir <path>` with `static-site` without `--site-dir`, `makeshack init` leaves `$HOME` untouched, writes only `<path>/makeshack.toml`, and prints a note explaining how to scaffold `index.html` with `--site-dir`.

Inspect unit logs anytime with `journalctl --user -u <unit>`.

## 4. Going to production (your own app & domain)

Pick the starter template that matches your node—everything for one node lives in a single `makeshack.toml`:

- **Single app (`--template app`):** one pre-packaged container image, one network, and one volume behind Caddy.
- **App + database (`--template app-db`):** API container + PostgreSQL with healthcheck and `depends_on` ordering on one network.
- **Multi-app node (`--template multi-app`):** one Caddy bridging isolated per-app networks (`blog` and `api`) plus a static site root, so separate apps cannot reach each other's databases.

To move from local testing to a public domain:

1. Run `setup-host.sh --set-low-ports` (or set `net.ipv4.ip_unprivileged_port_start=80`) so rootless Caddy can bind `:80` and `:443`.
2. In `makeshack.toml`, replace `ports = ["8443:8443"]` with `ports = ["80:80", "443:443"]`, remove `disable_redirects = true`, set `host = "app.example.com"`, and remove `tls = "internal"`. Caddy will automatically obtain and renew TLS certificates.
3. Create any referenced secret files (such as `~/.config/stack/db.env` or `~/.config/stack/api.env`) with restrictive permissions:
   ```bash
   chmod 600 ~/.config/stack/*.env
   ```
4. Apply changes and start your services:
   ```bash
   makeshack apply --dry-run
   makeshack apply
   ```

Makeshack also coexists cleanly with plain unmanaged `.container` files dropped directly into `~/.config/containers/systemd/`—it only touches files it manages and never deletes unmanaged units.

## 5. Configure offsite backups (optional)

In `v0.2.0`, backups are manifest-driven:

1. Bump `schema_version = "0.2.0"`, add a `[backup]` section to `makeshack.toml`, and run `makeshack apply` to generate `~/.config/stack/backup.spec` and `~/.config/systemd/user/stack-backup.{service,timer}`.
   - Opt-in examples: [`backup-static-site`](../examples/makeshack.backup-static-site.toml), [`backup-app-db`](../examples/makeshack.backup-app-db.toml), [`backup-multi-app`](../examples/makeshack.backup-multi-app.toml).
2. Run `setup-backup.sh` to write `~/.config/stack/backup.pub` (public key only), `~/.config/stack/rclone.conf` (`0600`), and `~/.config/stack/backup.env` (`0600`), install the generic `stack-backup.sh` runner (`0700`), and offer to enable the backup timer:

```bash
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/setup-backup.sh
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/SHA256SUMS.txt
sha256sum --ignore-missing -c SHA256SUMS.txt
less setup-backup.sh
bash setup-backup.sh                  # Add --version <tag> to pin remote stack-backup.sh
```

See [Backups and Restore](backups-and-restore.md) for `age` key handling, R2/B2 quirks, `v0.1.10` → `v0.2.0` migration, and archive layout.

## 6. Run backups or eject

```bash
makeshack backup                  # Starts stack-backup.service (or falls back to ~/.local/bin/stack-backup.sh)
makeshack eject                   # Strips # managed-by: makeshack headers; zero container restarts
```

After `makeshack eject`, your node keeps running strictly on plain Quadlets, a static `Caddyfile`, and stock Linux tools.

## Next reading

- [`makeshack.toml` Schema Reference](schema.md)
- [Backups and Restore](backups-and-restore.md) and the standalone [RESTORE.md](../RESTORE.md)
- [Quirks and Sharp Edges](quirks.md)
- [Conventions and Design Rules](conventions.md)
