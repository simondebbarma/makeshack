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
bash setup-host.sh                    # Add --set-low-ports to allow rootless :80/:443
```

To inspect host readiness without installing packages or changing `sysctl`:

```bash
bash setup-host.sh --check-only
```

What `setup-host.sh` does:
- Installs `podman`, `passt`, `uidmap`, `age`, and `rclone` (via `apt-get`; warns on other distros)
- Enables systemd user lingering (`loginctl enable-linger`)
- Optionally writes `/etc/sysctl.d/99-makeshack-ports.conf` with `net.ipv4.ip_unprivileged_port_start=80` when `--set-low-ports` is passed
- Checks that installed `podman` is `>= 5.4.0`

## 2. Install `makeshack`

`install.sh` is strictly non-interactive, downloads the static `musl` binary for your architecture, verifies its SHA-256 checksum, and installs to `~/.local/bin/makeshack` (`0755`):

```bash
# Latest stable release
curl -fsSL https://raw.githubusercontent.com/simondebbarma/makeshack/main/scripts/install.sh | bash

# Or pin a specific tag / pre-release (GitHub /latest skips pre-releases)
curl -fsSL https://raw.githubusercontent.com/simondebbarma/makeshack/main/scripts/install.sh | MAKESHACK_VERSION=v0.1.3 bash
```

If `~/.local/bin` isn't on your `PATH`, add it as printed at the end of the script.

## 3. Configure offsite backups (optional)

`setup-backup.sh` writes `~/.config/stack/backup.pub` (public key only), `~/.config/stack/rclone.conf` (`0600`), and `~/.config/stack/backup.env` (`0600`):

```bash
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/setup-backup.sh
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/SHA256SUMS.txt
sha256sum --ignore-missing -c SHA256SUMS.txt
less setup-backup.sh
bash setup-backup.sh
```

See [Backups and Restore](backups-and-restore.md) for `age` key handling, R2/B2 quirks, and why the demo backup script/timer are opt-in.

## 4. Check, apply, and verify

```bash
makeshack check                   # Read-only host + backup readiness checks
makeshack apply --dry-run         # Preview generated Quadlets and Caddyfile
makeshack apply                   # Atomically write units and reload systemd --user
makeshack status                  # Inspect configured containers and health
```

Start and enable your units with standard `systemctl --user` commands (or inspect logs with `journalctl --user -u <unit>`).

## 5. Run backups or eject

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
