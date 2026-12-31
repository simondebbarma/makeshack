# Getting Started

Take a fresh Ubuntu 26.04+ or Debian 13+ host from zero to rootless Podman Quadlets, static Caddy, and encrypted offsite backups—with no root daemon.

## Prerequisites

- **OS:** Linux with **systemd** and **cgroup v2**
- **Arch:** `x86_64` or `aarch64`
- **Runtime:** `podman >= 5.4.0` (installed by `setup-host.sh` on Debian/Ubuntu)

---

## 1. Prepare the host (one-time)

Because host setup uses `sudo`, `apt-get`, `loginctl`, and optional `sysctl`, download, verify, and inspect `setup-host.sh` before running it:

```bash
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/setup-host.sh
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/SHA256SUMS.txt
sha256sum --ignore-missing -c SHA256SUMS.txt
less setup-host.sh
bash setup-host.sh                    # Add --set-low-ports (:80/:443) or --fix-pasta-apparmor (Ubuntu 26.04.1)
```

Run it as your regular user, without `sudo`: it asks for `sudo` itself when it needs to. `sudo bash setup-host.sh` from that same user also works, but a root login needs `--user <name>`.

For a read-only readiness check (no installs or `sysctl` changes):

```bash
bash setup-host.sh --check-only
```

| Flag / Action | What `setup-host.sh` does |
| :--- | :--- |
| *(default)* | Installs `podman`, `passt`, `uidmap`, `age`, `rclone` via `apt-get`, or skips `apt-get` if all five are already there (warns on other distros); enables `loginctl enable-linger`; checks `podman >= 5.4.0`. |
| `--set-low-ports` | Writes `/etc/sysctl.d/99-makeshack-ports.conf` (`net.ipv4.ip_unprivileged_port_start=80`). |
| `--fix-pasta-apparmor` | Adds `signal (receive) peer=podman,` to `/etc/apparmor.d/usr.bin.pasta` and reloads it (brace-depth validated, rolls back on `apparmor_parser` failure). |
| `--check-only` | Reports readiness without mutating packages, `sysctl`, or logs. |

---

## 2. Install `makeshack`

Downloads the static `musl` binary for your architecture, verifies its SHA-256 checksum, and installs to `~/.local/bin/makeshack` (`0755`). Strictly non-interactive.

```bash
# Latest stable release
curl -fsSL https://raw.githubusercontent.com/simondebbarma/makeshack/main/scripts/install.sh | bash

# Pin a specific version / pre-release (GitHub /latest skips pre-releases)
curl -fsSL https://raw.githubusercontent.com/simondebbarma/makeshack/v0.2.1/scripts/install.sh | MAKESHACK_VERSION=v0.2.1 bash
```

If `~/.local/bin` isn't on your `PATH`, add it using the command printed at the end of the install.

---

## 3. Check, scaffold, and launch

```bash
makeshack check                        # Read-only host + backup readiness checks
makeshack init                         # Writes makeshack.toml + ~/.config/stack/site/index.html
makeshack apply --dry-run              # Preview generated Quadlets and Caddyfile
makeshack apply                        # Atomically write units and reload systemd --user
systemctl --user start caddy.service   # Live at https://localhost:8443
makeshack status                       # Inspect configured containers and health
```

Open `https://localhost:8443` (or run `curl -kfsS https://localhost:8443`) to confirm the welcome page over internal TLS. View unit logs anytime with `journalctl --user -u <unit>`.

> **Note:** When using `--dir <path>` with `static-site` without `--site-dir`, `makeshack init` leaves `$HOME` untouched, writes only `<path>/makeshack.toml`, and prints a note explaining how to scaffold `index.html` with `--site-dir`.

---

## 4. Going to production

Everything for a node lives in a single `makeshack.toml`. Choose the starter template that fits:

| Template | Layout |
| :--- | :--- |
| `--template static-site` *(default)* | Caddy serving `~/.config/stack/site` over internal TLS |
| `--template app` | One container image, network, and volume behind Caddy |
| `--template app-db` | API container + PostgreSQL with healthcheck and `depends_on` |
| `--template multi-app` | One Caddy bridging isolated `blog` and `api` networks + static site |

### Switch from local testing to a public domain

1. **Allow low ports:** run `setup-host.sh --set-low-ports` (or set `net.ipv4.ip_unprivileged_port_start=80`).
2. **Update `makeshack.toml`:**
   - Replace `ports = ["8443:8443"]` with `ports = ["80:80", "443:443"]`
   - Remove `disable_redirects = true`
   - Set `host = "app.example.com"` and remove `tls = "internal"` *(Caddy handles TLS automatically)*
3. **Restrict secret permissions** for any referenced `env_files`:
   ```bash
   chmod 600 ~/.config/stack/*.env
   ```
4. **Preview and apply:**
   ```bash
   makeshack apply --dry-run
   makeshack apply
   ```

> Makeshack coexists cleanly with plain unmanaged `.container` files dropped directly into `~/.config/containers/systemd/`—it only modifies files it manages and never deletes unmanaged units.

---

## 5. Configure offsite backups (optional)

1. Set `schema_version = "0.2.0"`, add `[backup]` to `makeshack.toml`, and run `makeshack apply` to generate `~/.config/stack/backup.spec` and `~/.config/systemd/user/stack-backup.{service,timer}`.
   - Examples: [`backup-static-site`](../examples/makeshack.backup-static-site.toml) · [`backup-app-db`](../examples/makeshack.backup-app-db.toml) · [`backup-multi-app`](../examples/makeshack.backup-multi-app.toml)
2. Download, verify, inspect, and run `setup-backup.sh` to create `backup.pub`, `rclone.conf` (`0600`), and `backup.env` (`0600`), install `stack-backup.sh` and `stack-restore.sh` (`0700`), and optionally enable the backup timer:

```bash
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/setup-backup.sh
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/SHA256SUMS.txt
sha256sum --ignore-missing -c SHA256SUMS.txt
less setup-backup.sh
bash setup-backup.sh                  # Add --version <tag> to pin remote stack-backup.sh
```

See [Backups and Restore](backups-and-restore.md) for `age` key handling, R2/B2 quirks, `v0.1.10` → `v0.2.0` migration, and archive layout.

---

## 6. Run backups or eject

```bash
makeshack backup                  # Starts stack-backup.service (or runs ~/.local/bin/stack-backup.sh)
makeshack eject                   # Strips # managed-by: makeshack headers; zero container restarts
```

After `makeshack eject`, your node keeps running strictly on plain Quadlets, a static `Caddyfile`, and stock Linux tools.

---

## Next reading

- [`makeshack.toml` Schema Reference](schema.md)
- [Backups and Restore](backups-and-restore.md) and standalone [RESTORE.md](../RESTORE.md)
- [Updating](updating.md)
- [Quirks and Sharp Edges](quirks.md)
- [Conventions and Design Rules](conventions.md)
