<div align="center">

<img src="assets/banner.gif" alt="Makeshack Banner" width="100%" />

**A self-hosted internet operating system built on standard Linux primitives.**  
Rootless Podman Quadlets · Static Caddy · Systemd Timers · Client-Side `age` Backups · Pure-Rust CLI

[![Release](https://img.shields.io/github/v/release/simondebbarma/makeshack?include_prereleases&style=flat-square)](https://github.com/simondebbarma/makeshack/releases)
[![Build](https://img.shields.io/github/actions/workflow/status/simondebbarma/makeshack/release.yml?style=flat-square&label=release%20build)](https://github.com/simondebbarma/makeshack/actions/workflows/release.yml)
[![License: MPL-2.0](https://img.shields.io/badge/License-MPL--2.0-blue.svg?style=flat-square)](LICENSE)
[![Rust: Static musl](https://img.shields.io/badge/Rust-static%20musl%20(%3C2MB)-orange.svg?style=flat-square)](#architecture)
[![Arch: x86_64 | aarch64](https://img.shields.io/badge/arch-x86__64%20%7C%20aarch64-lightgrey.svg?style=flat-square)](#verified-environments)

[The Independence Rule](#the-independence-rule) · [Quickstart](#quickstart) · [CLI](#cli-reference) · [Schema (`0.2.0`)](#makeshacktoml-schema) · [Docs](docs/getting-started.md) · [Backups](#backups--clean-room-recovery)

</div>

---

<div align="center">
  <img src="assets/demo.gif" alt="Makeshack Terminal Showcase" width="90%" />
</div>

<a id="the-independence-rule"></a>

## 👩🏻‍💻 The Independence Rule

> **If Makeshack disappears tomorrow, your node keeps serving, backing up, and restoring with standard Linux tools.**

| Principle | What it means |
| :--- | :--- |
| **Zero daemons** | Stateless single binary (under 2 MB, static `musl`, 3 Rust crates: `serde`, `serde_json`, `toml`). |
| **Standard runtime units** | Emits plain rootless Podman Quadlets (`~/.config/containers/systemd/`) and a static `Caddyfile` (`admin off`). |
| **Clean exit anytime** | `makeshack eject` strips `# managed-by: makeshack` headers with **zero container restarts**. |
| **Encrypted backups** | Plain POSIX archives encrypted with `age` (private key kept offline), pushed via `rclone` to R2, B2 or other S3-compatible storage. |

---

<a id="quickstart"></a>

## 🐇 Quickstart

### 1. Prepare the host (one-time)

Installs `podman >= 5.4.0`, `passt`, `uidmap`, `age`, and `rclone`, and enables systemd user lingering. Because host setup uses `sudo`, `apt-get`, and optional `sysctl`, download, verify, and inspect it first:

```bash
# Latest stable release (replace latest/download with download/v0.2.2 to pin a tag)
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/setup-host.sh
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/SHA256SUMS.txt
sha256sum --ignore-missing -c SHA256SUMS.txt
less setup-host.sh
bash setup-host.sh                    # Add --set-low-ports (:80/:443) or --fix-pasta-apparmor (Ubuntu 26.04.1)
```

Run it as your regular user; it calls `sudo` itself. Or run `./scripts/setup-host.sh` from a local clone (`--check-only` reports readiness without changing the host).

### 2. Install `makeshack`

```bash
# Latest stable release
curl -fsSL https://raw.githubusercontent.com/simondebbarma/makeshack/main/scripts/install.sh | bash

# Pin a specific version / pre-release (GitHub /latest skips pre-releases)
curl -fsSL https://raw.githubusercontent.com/simondebbarma/makeshack/v0.2.2/scripts/install.sh | MAKESHACK_VERSION=v0.2.2 bash
```

<details>
<summary>What <code>install.sh</code> does</summary>

- Detects `uname -m` (`x86_64` or `aarch64`)
- Downloads `makeshack-linux-<arch>` and `SHA256SUMS.txt` from GitHub Releases
- Verifies SHA-256 checksum before installing to `~/.local/bin/makeshack` (`0755`)
- Prints `PATH` instructions if `~/.local/bin` isn't on your `PATH`
- Stays strictly non-interactive and prints next-step hints

</details>

### 3. Scaffold & launch

```bash
makeshack check
makeshack init                       # Writes makeshack.toml + ~/.config/stack/site/index.html
makeshack apply
systemctl --user start caddy.service # Live at https://localhost:8443
```

Open `https://localhost:8443` (or run `curl -kfsS https://localhost:8443`). Both generated files are user-owned (no `# managed-by: makeshack` header).

### 4. Swap in your own app or add backups (optional)

```bash
makeshack init --template app --force       # Single container behind Caddy
makeshack init --template app-db --force    # App + PostgreSQL + healthcheck
makeshack init --template multi-app --force # Static site + isolated blog & API networks
```

To enable offsite backups: add `[backup]` to `makeshack.toml` (`schema_version = "0.2.0"`), run `makeshack apply`, then run `setup-backup.sh`:

```bash
# Latest stable release (replace latest/download with download/v0.2.2 to pin a tag)
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/setup-backup.sh
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/SHA256SUMS.txt
sha256sum --ignore-missing -c SHA256SUMS.txt
less setup-backup.sh
bash setup-backup.sh                  # Add --version <tag> to pin remote stack-backup.sh
```

`setup-backup.sh` writes `~/.config/stack/backup.pub` (public key only), `rclone.conf` (`0600`), and `backup.env` (`0600`), installs `stack-backup.sh` and `stack-restore.sh` (`0700`), and optionally enables `stack-backup.timer`.

---

<a id="cli-reference"></a>

## 📚 CLI Reference

| Command | Purpose | Key Flags |
| :--- | :--- | :--- |
| `makeshack check` | Read-only host probes (`podman`, `pasta`, `netns`, `ports`, `linger`, `age`, `rclone`) + backup readiness (`OK`/`WARN`, never `FAIL`). | — |
| `makeshack init` | Scaffolds user-owned `makeshack.toml` (and `index.html` for `static-site`). Fails closed on existing files/symlinks unless `--force`; always refuses directories. | `--template static-site\|app\|app-db\|multi-app`, `--dir <path>`, `--site-dir <path>`, `--force` |
| `makeshack status` | Inspects containers from `--config` / `./makeshack.toml` (`status=missing` for uncreated ones), or falls back to `podman ps -aq`. Exits `0` like `ps`. | `--config <path>`, `--fixture <path>` |
| `makeshack apply` | Atomically renders Quadlets, `Caddyfile` (`admin off`), and (with `[backup]`) `backup.spec` (`0600`) + `stack-backup.{service,timer}`. Refuses unmanaged files/symlinks without `--force`. Always reloads systemd, unless `--no-reload` or another directory is given. | `--config <path>`, `--systemd-dir <path>`, `--stack-dir <path>`, `--user-systemd-dir <path>`, `--dry-run`, `--force`, `--no-reload` |
| `makeshack eject` | Strips `# managed-by: makeshack` headers across `~/.config/containers/systemd`, `~/.config/stack`, and `~/.config/systemd/user`. Never touches `.env` secrets, symlinks, or running containers. | `--systemd-dir <path>`, `--stack-dir <path>`, `--user-systemd-dir <path>`, `--dry-run` |
| `makeshack backup` | Starts `stack-backup.service` with live elapsed time and journal tail on error (falls back to `~/.local/bin/stack-backup.sh` if the unit isn't installed). | `--verbose`, `-v` |

<details>
<summary>Options, exit codes, terminal output & stale-unit warnings</summary>

- **Flags:** Top-level `-h`/`--help` and `-V`/`--version` are supported. `init`, `status`, `apply`, and `eject` accept `--flag=value` syntax.
- **Directory overrides:** `apply` rejects partial overrides (`--systemd-dir` + `--stack-dir`, plus `--user-systemd-dir` when `[backup]` is enabled; disables reload). `eject` accepts all three independently.
- **Exit codes:** `0` success; `1` failed check or command, also when `apply` finds a mistake in `makeshack.toml`; `2` wrong options, or `status` could not read the manifest or ask Podman.
- **Output & logs:** Interactive TTYs use symbols and color (`✓` / `!` / `✗`). Set `NO_COLOR=1`, `TERM=dumb`, or pipe output for plain ASCII. Helper scripts (`setup-host.sh`, `stack-backup.sh`, `stack-restore.sh`) accept `-v`/`--verbose` (or `MAKESHACK_VERBOSE=1`) and write detailed logs to `~/.cache/stack/*.log` (`0600`; skipped under verbose mode or `setup-host.sh --check-only`; `setup-host.sh` logs to `/tmp` when run with `sudo` or for another user). `makeshack backup --verbose` streams summaries via `journalctl --user -u stack-backup.service -f -n 0 --no-pager`.
- **Stale managed units:** `apply` warns about removed `# managed-by: makeshack` units and backup files instead of auto-deleting them:
  ```text
  WARN stale managed unit (not deleted): /home/<user>/.config/containers/systemd/old-worker.container
  ```
  Disable and remove obsolete units manually (`systemctl --user disable --now <unit>`, delete file, `systemctl --user daemon-reload`).

</details>

---

<a id="makeshacktoml-schema"></a>

## 📋 `makeshack.toml` Schema

Accepts `schema_version = "0.2.0"` (recommended with `[backup]`), `"0.1.1"`, `"1"`, or omitted. See [`docs/schema.md`](docs/schema.md) for the full specification.

```toml
schema_version = "0.2.0"

[networks.app]

[volumes.dbdata]
[volumes.caddydata]

[services.db]
description = "PostgreSQL"
image = "docker.io/library/postgres:17-alpine"
networks = ["app"]
volumes = ["dbdata:/var/lib/postgresql/data"]
env = { POSTGRES_USER = "app", POSTGRES_DB = "app_production" }
env_files = ["%h/.config/stack/db.env"]
restart = "always"

[services.api]
description = "API Service"
image = "localhost/my-api:local"
networks = ["app"]
depends_on = ["db"]
env_files = ["%h/.config/stack/api.env"]
restart = "always"

[caddy]
image = "docker.io/library/caddy:2-alpine"
networks = ["app"]
ports = ["8443:8443"]
volume = "caddydata"
disable_redirects = true

[[caddy.routes]]
host = "localhost:8443"
tls = "internal"
upstream = "api:3000"

[backup]
schedule = "03:30"

[backup.databases.main]
kind = "postgres"
service = "db"

[backup.images.api]
service = "api"
strategy = "save"

[[backup.healthchecks]]
url = "https://localhost:8443/"
insecure = true
service = "api"
```

<details>
<summary>Schema overview & example manifests</summary>

| Section | Renders | Key Fields |
| :--- | :--- | :--- |
| `[networks.<name>]` | `<name>.network` | `name`, `driver`, `internal` |
| `[volumes.<name>]` | `<name>.volume` | `name` |
| `[services.<name>]` | `<name>.container` | `image`, `container_name`, `description`, `networks`, `volumes`, `ports`, `env`, `env_files`, `depends_on`, `user`, `user_ns`, `exec`, `restart`, `restart_sec`, `healthcheck` |
| `[caddy]` / `[[caddy.routes]]` | `caddy.container` + `Caddyfile` | `image`, `networks`, `ports`, `volume`, `disable_redirects`, `host`, `path`, `tls`, `upstream` or `root` |
| `[backup]` (`0.2.0`) | `backup.spec` + `stack-backup.{service,timer}` | `remote`, `schedule`, `databases` (`postgres`, `command`), `images` (`file`, `save`, `skip`), `healthchecks` |

**Examples:**
- [`makeshack.static-site.toml`](examples/makeshack.static-site.toml) — Caddy-only static site with internal TLS
- [`makeshack.generalized.toml`](examples/makeshack.generalized.toml) — Postgres + API + Caddy reverse proxy
- [`makeshack.multi-app.toml`](examples/makeshack.multi-app.toml) — isolated `blog` and `api` networks + static site
- [`makeshack.backup-static-site.toml`](examples/makeshack.backup-static-site.toml) — backups for a static site
- [`makeshack.backup-app-db.toml`](examples/makeshack.backup-app-db.toml) — backups for Postgres + API + Caddy
- [`makeshack.backup-multi-app.toml`](examples/makeshack.backup-multi-app.toml) — backups with `postgres` + `command` hooks and OCI strategies
- [`makeshack.toml`](makeshack.toml) — legacy `v0.1.0` Rails + Postgres + Caddy demo reference (`schema_version = "0.1.1"`)

</details>

---

<a id="architecture"></a>

## 🏗️ Architecture

<div align="center">
  <img src="assets/architecture.jpg" alt="Makeshack Architecture" width="100%" />

**Zero bloat:** Pure Rust (`serde`, `serde_json`, `toml` only) — no C, OpenSSL, HTTP, or TLS crates.  
**Deterministic:** `BTreeMap`-ordered tables and fixture-tested output across `x86_64` and `aarch64`.

</div>

---

<a id="backups--clean-room-recovery"></a>

## ❤️‍🩹 Backups & Clean-Room Recovery

Backups are manifest-driven:

1. Declare `[backup]` in `makeshack.toml` (`schema_version = "0.2.0"`) and run `makeshack apply` to generate `~/.config/stack/backup.spec` (`0600`) and `~/.config/systemd/user/stack-backup.{service,timer}`.
2. Run [`scripts/setup-backup.sh`](scripts/setup-backup.sh) to store an `age` **public key** (`age1...`, private key kept offline), configure an S3-compatible `[backups]` remote (R2, B2, or generic S3), and install [`scripts/stack-backup.sh`](scripts/stack-backup.sh) (`~/.local/bin/stack-backup.sh`, `0700`) with `stack-restore.sh` beside it, so every backup includes a copy.

> **Retention rule:** Scope any lifecycle expiry strictly to `backups/` so content-addressed OCI archives under `images/` never expire out from under older backups.

- **Guides:** [Backups and Restore](docs/backups-and-restore.md) (archive layout, `v0.1.10` → `v0.2.0` migration, SQLite recipe)
- **Updating:** [Updating](docs/updating.md) the CLI, the backup scripts and your apps
- **Disaster recovery (no `makeshack` required):** [**RESTORE.md**](RESTORE.md) with [`scripts/stack-restore.sh`](scripts/stack-restore.sh) *(legacy `v0.1.x` archives require the pinned `v0.1.10` `stack-restore.sh` asset)*

---

<a id="verified-environments"></a>

## 🎋 Verified Environments

| Environment | Arch | Podman | Verified | Pending |
| :--- | :--- | :--- | :--- | :--- |
| Ubuntu 26.04 (WSL2) | `x86_64` | `5.7.0` | `check`, `apply`, `eject`, `backup`, `install.sh` | — |
| Raspberry Pi 4 (Debian 13 / Trixie) | `aarch64` | `5.4.2` | `check`, `apply`, `eject`, `install.sh` | — |
| Ubuntu 26.04.1 LTS (VPS) | `x86_64` | `5.7.0` | See the list below | Public domain with automatic certificates; B2/generic S3 on `rclone v1.60.1-DEV` |

<details>
<summary>Ubuntu 26.04.1 LTS (VPS) verified checklist</summary>

- `setup-host.sh --fix-pasta-apparmor` (see [AppArmor quirk](docs/quirks.md#apparmor--rootless-user-namespaces))
- `install.sh`, `check`, `init`, `apply`, `status`
- Multi-container `app-db` reverse proxy with internal TLS
- Zero-restart `eject`, post-eject `restart`, and reboot auto-start via `linger`
- Live Cloudflare R2 backup/restore with `rclone v1.60.1-DEV` (`provider = Cloudflare`, `no_check_bucket = true`)
- With the `v0.2.2` scripts: restore from R2 to a second, blank server without `makeshack`: Postgres, volumes, a `strategy = "save"` image and the embedded `rclone.conf`
- After that restore: rootless ports `80` and `443`, a reboot, and a new backup from the restored server

</details>

<details>
<summary>Repository layout</summary>

| Path | Role |
| :--- | :--- |
| [`Cargo.toml`](Cargo.toml) / [`Cargo.lock`](Cargo.lock) | Single-crate pure-Rust CLI manifest (`MPL-2.0`) |
| [`src/`](src/) | CLI implementation (`main.rs`, `init.rs`, `apply.rs`, `backup.rs`, `eject.rs`, `ui.rs`, `templates/`) |
| [`examples/`](examples/) | Static-site, generalized, multi-app, and backup TOML examples + legacy `rails-demo/` |
| [`scripts/setup-host.sh`](scripts/setup-host.sh) | Pre-CLI host setup (`podman >= 5.4.0`, packages, linger, low ports, pasta AppArmor fix) |
| [`scripts/install.sh`](scripts/install.sh) | Cross-arch SHA-256-verified non-interactive binary installer |
| [`scripts/setup-backup.sh`](scripts/setup-backup.sh) | Guided `age` public-key, S3-compatible remote, and `stack-backup.sh` installer |
| [`scripts/stack-backup.sh`](scripts/stack-backup.sh) / [`stack-restore.sh`](scripts/stack-restore.sh) | Generic manifest-driven backup & clean-room restore runners |
| [`scripts/stack-backup.service`](scripts/stack-backup.service) / [`.timer`](scripts/stack-backup.timer) | Static reference units (`makeshack apply` generates yours) |
| [`.github/workflows/`](.github/workflows/) | `ci.yml` (push/PR checks) and `release.yml` (tag-triggered static `musl` release pipeline) |
| [`docs/`](docs/) | [Getting Started](docs/getting-started.md) · [Schema](docs/schema.md) · [Backups & Restore](docs/backups-and-restore.md) · [Updating](docs/updating.md) · [Quirks](docs/quirks.md) · [Conventions](docs/conventions.md) |
| [`RESTORE.md`](RESTORE.md) | Standalone clean-room disaster recovery runbook |
| [`CHANGELOG.md`](CHANGELOG.md) | What changed in each release |
| [`tests/`](tests/) | CLI integration tests, mock-binary backup/restore tests, a real backup and restore ([`tests/e2e/`](tests/e2e/), run in CI), and byte-for-byte fixtures |

</details>

---

## 🪪 License

[**MPL-2.0**](LICENSE) — commercial use and combining with proprietary code are allowed; keep changes to MPL-covered files under MPL-2.0, preserve notices, and share modified sources when distributing. Includes an explicit patent grant and no warranty.
