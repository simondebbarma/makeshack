<div align="center">

<img src="assets/banner.gif" alt="Makeshack Banner" width="100%" />

**A self-hosted internet operating system built on standard Linux primitives.**  
Rootless Podman Quadlets · Static Caddy · Systemd Timers · Client-Side `age` Backups · Pure-Rust CLI

[![Release](https://img.shields.io/github/v/release/simondebbarma/makeshack?include_prereleases&style=flat-square)](https://github.com/simondebbarma/makeshack/releases)
[![Build](https://img.shields.io/github/actions/workflow/status/simondebbarma/makeshack/release.yml?style=flat-square&label=release%20build)](https://github.com/simondebbarma/makeshack/actions/workflows/release.yml)
[![License: MPL-2.0](https://img.shields.io/badge/License-MPL--2.0-blue.svg?style=flat-square)](LICENSE)
[![Rust: Static musl](https://img.shields.io/badge/Rust-static%20musl%20(~1.3MB)-orange.svg?style=flat-square)](#architecture)
[![Arch: x86_64 | aarch64](https://img.shields.io/badge/arch-x86__64%20%7C%20aarch64-lightgrey.svg?style=flat-square)](#verified-environments)

[The Independence Rule](#the-independence-rule) · [Quickstart](#quickstart) · [CLI](#cli-reference) · [Schema (`0.2.0`)](#makeshacktoml-schema) · [Docs](docs/getting-started.md) · [Backups & Recovery](#backups--clean-room-recovery)

</div>

---

<div align="center">
  <img src="assets/demo.gif" alt="Makeshack Terminal Showcase" width="90%" />
</div>

## 👩🏻‍💻 The Independence Rule

> **If Makeshack disappears tomorrow, your node keeps serving, backing up, and restoring with standard Linux tools.**

Most self-hosting tools wrap your server in a control-plane daemon, database, or proprietary lock-in. Makeshack enforces **one-way dependencies** by design:

* **Zero daemons, zero lock-in** — `makeshack` is a stateless single binary (~1.3 MB static `musl` build, 3 Rust crates: `serde`, `serde_json`, `toml`).
* **Standard runtime units** — emits plain rootless Podman Quadlets (`~/.config/containers/systemd/`) and a static `Caddyfile` (`admin off`).
* **Clean exit anytime** — `makeshack eject` strips `# managed-by: makeshack` headers with **zero container restarts**.
* **Encrypted, immutable backups** — plain POSIX archives encrypted with `age` (private key kept offline) and pushed via `rclone` to Object Lock storage.

---

## 🐇 Quickstart

### 1. Prepare the host (one-time)

Install `podman` (`>= 5.4.0`), `passt`, `uidmap`, `age`, and `rclone`, and enable systemd user lingering. Because host setup uses `sudo`, `apt-get`, and optional `sysctl`, download, verify, and inspect it before running:

```bash
# Latest stable release (replace latest/download with download/v0.2.0 to pin a tag)
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/setup-host.sh
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/SHA256SUMS.txt
sha256sum --ignore-missing -c SHA256SUMS.txt
less setup-host.sh
bash setup-host.sh                    # Add --set-low-ports for :80/:443 or --fix-pasta-apparmor on Ubuntu 26.04.1
```

Or run `./scripts/setup-host.sh` directly from a local clone (`--check-only` reports readiness without making changes).

### 2. Install `makeshack`

```bash
# Latest stable release
curl -fsSL https://raw.githubusercontent.com/simondebbarma/makeshack/main/scripts/install.sh | bash

# Or pin a specific version / pre-release (GitHub /latest skips pre-releases)
curl -fsSL https://raw.githubusercontent.com/simondebbarma/makeshack/v0.2.0/scripts/install.sh | MAKESHACK_VERSION=v0.2.0 bash
```

<details>
<summary>What <code>install.sh</code> does</summary>

* Detects `uname -m` (`x86_64` or `aarch64`)
* Downloads `makeshack-linux-<arch>` and `SHA256SUMS.txt` from GitHub Releases
* Verifies the SHA-256 checksum before installing to `~/.local/bin/makeshack` (`0755`)
* Prints `PATH` instructions if `~/.local/bin` isn't on your `PATH`
* Stays strictly non-interactive and prints next-step hints (`makeshack check && makeshack init` and optional `scripts/setup-backup.sh`)

</details>

### 3. Scaffold & launch in 30 seconds

```bash
makeshack check
makeshack init                       # Creates makeshack.toml + ~/.config/stack/site/index.html
makeshack apply
systemctl --user start caddy.service # Live at https://localhost:8443
```

Open `https://localhost:8443` (or check with `curl -kfsS https://localhost:8443`) to see the self-contained welcome page. Both generated files are user-owned (no `# managed-by: makeshack` header).

### 4. Swap in your own app or configure backups (optional)

* **Bring your own image:** scaffold a production pattern in place of the static site:
  ```bash
  makeshack init --template app --force       # Single container behind Caddy
  makeshack init --template app-db --force    # App + PostgreSQL + healthcheck
  makeshack init --template multi-app --force # Static site + isolated blog & API networks
  ```
* **Inspect, manage, or leave:** `makeshack status` checks container health, `makeshack backup` runs encrypted offsite backups, and `makeshack eject` strips `# managed-by: makeshack` headers with zero container restarts.
* **Offsite backups:** add `[backup]` to `makeshack.toml` (`schema_version = "0.2.0"`) and run `makeshack apply`, then run `setup-backup.sh` to write `~/.config/stack/backup.pub` (public key only), `rclone.conf` (`0600`), and `backup.env` (`0600`), install the generic `stack-backup.sh` runner (`0700`), and optionally enable `stack-backup.timer`.

```bash
# Latest stable release (replace latest/download with download/v0.2.0 to pin a tag)
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/setup-backup.sh
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/SHA256SUMS.txt
sha256sum --ignore-missing -c SHA256SUMS.txt
less setup-backup.sh
bash setup-backup.sh
```

Or run `./scripts/setup-backup.sh` directly from a local clone (`--version <tag>` pins remote `stack-backup.sh` if not run from a clone).

---

## 📚 CLI Reference

| Command | Description | Key Flags |
| :--- | :--- | :--- |
| `makeshack check` | Read-only host & runtime probes (`podman`, `pasta`, `netns`, `ports`, `linger`, `age`, `rclone`) plus backup readiness (`OK`/`WARN`, never `FAIL`). | — |
| `makeshack init` | Scaffolds user-owned `makeshack.toml` (and `~/.config/stack/site/index.html` for `static-site`) with zero repo clone. Fails closed on existing files/symlinks (including dangling ones) unless `--force`; always refuses directories. | `--template static-site\|app\|app-db\|multi-app`, `--dir <path>`, `--site-dir <path>`, `--force` |
| `makeshack status` | Inspects configured containers from `--config` / `./makeshack.toml` (reporting `status=missing` for uncreated ones), or falls back to `podman ps -aq`. Returns exit code `0` like `ps` even when containers are exited or missing (inspect output or systemd state for health checks). | `--config <path>`, `--fixture <path>` |
| `makeshack apply` | Atomically renders Quadlets, `Caddyfile` (`admin off`), and (when `[backup]` is enabled) `backup.spec` (`0600`) + `stack-backup.{service,timer}` with `# managed-by: makeshack` headers. Refuses to overwrite unmanaged files or symlinks without `--force` and warns on stale managed units and backup files. | `--config <path>`, `--systemd-dir <path>` + `--stack-dir <path>` (+ `--user-systemd-dir <path>` required with `[backup]`; disables reload), `--dry-run`, `--force`, `--no-reload` |
| `makeshack eject` | Atomically strips `# managed-by: makeshack` headers from regular managed files across `~/.config/containers/systemd`, `~/.config/stack`, and `~/.config/systemd/user` without touching `.env` secrets, symlinks, or restarting containers. | `--systemd-dir <path>`, `--stack-dir <path>`, `--user-systemd-dir <path>`, `--dry-run` |
| `makeshack backup` | Triggers `systemctl --user start stack-backup.service` with live elapsed progress and inline journal tail on error. With `--verbose`, streams step summaries via `journalctl --user -u stack-backup.service -f -n 0 --no-pager` while raw command logs remain in `~/.cache/stack/stack-backup.log` (falls back to `~/.local/bin/stack-backup.sh` with `MAKESHACK_VERBOSE=1` when the unit is not installed). | `--verbose`, `-v` |

> **Options & exit codes:** Top-level `-h`/`--help` and `-V`/`--version` are supported. `init`, `status`, `apply`, and `eject` accept inline `--flag=value` syntax. Unlike `apply` (which rejects partial overrides, including `--user-systemd-dir` alone, so staged runs never mix with `$HOME`), `eject` accepts `--systemd-dir`, `--stack-dir`, and `--user-systemd-dir` independently. General exit codes: `0` success, `1` runtime/check failure, `2` usage/parse/status-probe error.
>
> **Terminal output:** Interactive TTYs render compact symbols and colors (`✓` / `!` / `✗`). Set `NO_COLOR=1`, use `TERM=dumb`, or pipe output to emit plain ASCII lines with no ANSI escapes. Helper scripts (`setup-host.sh`, `stack-backup.sh`, `stack-restore.sh`) are quiet by default, accept `-v`/`--verbose` (or `MAKESHACK_VERBOSE=1`), and write detailed logs to `~/.cache/stack/*.log` (`0600`). Passing `-v`/`--verbose` (or `MAKESHACK_VERBOSE=1`)—or `--check-only` on `setup-host.sh`—skips creating or overwriting the log file.

<details>
<summary>Stale-unit warning behavior (safe by default)</summary>

When you rename or remove a service, volume, or network from `makeshack.toml` and run `makeshack apply`, Makeshack scans `~/.config/containers/systemd/` (or `--systemd-dir`) for files starting with `# managed-by: makeshack` that are no longer in your manifest:

```text
WARN stale managed unit (not deleted): /home/<user>/.config/containers/systemd/old-worker.container
```

Makeshack **never auto-deletes** stale units so running workloads and data stay safe. Stop and remove obsolete units manually once confirmed (`systemctl --user disable --now <unit>`, delete the file, then `systemctl --user daemon-reload`).

</details>

---

## 📋 `makeshack.toml` Schema

Makeshack accepts `schema_version = "0.2.0"` (manifest-driven backups via `[backup]`), `"0.1.1"`, `"1"`, or omitted (see [`docs/schema.md`](docs/schema.md)).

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
<summary>Full schema reference & example manifests</summary>

* **`[networks.<name>]`** — generates `<name>.network`.
* **`[volumes.<name>]`** — generates `<name>.volume`.
* **`[services.<name>]`** — generates `<name>.container`:
  * `container_name` (must be unique and not `"caddy"` when `[caddy]` is present), `description`, `image`, `networks`, `volumes`, `ports`
  * `env` (sorted deterministically), `env_files`, `depends_on`
  * `user`, `user_ns` (e.g. `"keep-id"`), `exec`, `restart`, `restart_sec`
  * `[services.<name>.healthcheck]` — `cmd`, `interval`, `retries`, `start_period`, `timeout`
* **`[caddy]` & `[[caddy.routes]]`** — `host`, optional `path`, optional `tls` (e.g. `"internal"`), and either `upstream` (`"api:3000"`) or `root` (`"/srv/static"`).
* **`[backup]` (`schema_version = "0.2.0"`)** — generates `backup.spec` (`0600`) and `stack-backup.{service,timer}` with optional `databases` (`postgres`, `command`), `images` (`file`, `save`, `skip`), and `healthchecks`.

**Examples:**
* [`examples/makeshack.static-site.toml`](examples/makeshack.static-site.toml) — Caddy-only static site with internal TLS
* [`examples/makeshack.generalized.toml`](examples/makeshack.generalized.toml) — Postgres + API + Caddy reverse proxy
* [`examples/makeshack.multi-app.toml`](examples/makeshack.multi-app.toml) — single Caddy bridging isolated `blog` and `api` networks plus static site
* [`examples/makeshack.backup-static-site.toml`](examples/makeshack.backup-static-site.toml) — opt-in `v0.2.0` backup manifest for a static site
* [`examples/makeshack.backup-app-db.toml`](examples/makeshack.backup-app-db.toml) — opt-in `v0.2.0` backup manifest for Postgres + API + Caddy
* [`examples/makeshack.backup-multi-app.toml`](examples/makeshack.backup-multi-app.toml) — opt-in `v0.2.0` backup manifest with `postgres` + `command` hooks, OCI strategies, and custom paths
* [`makeshack.toml`](makeshack.toml) — legacy Rails + PostgreSQL + Caddy demo reference (from `v0.1.0`; updated to `schema_version = "0.1.1"`)

</details>

---

## 🏗️ Architecture

<div align="center">
  <img src="assets/architecture.jpg" alt="Makeshack Architecture" width="100%" />

**Zero bloat:** Pure Rust (`serde`, `serde_json`, `toml` only) — no C, OpenSSL, HTTP, or TLS crates.

**Deterministic:** `BTreeMap`-ordered tables and fixture-tested output across `x86_64` and `aarch64`.

</div>

---

## ❤️‍🩹 Backups & Clean-Room Recovery

In `v0.2.0`, backups are manifest-driven: declare `[backup]` in `makeshack.toml` (`schema_version = "0.2.0"`) and run `makeshack apply` to generate `~/.config/stack/backup.spec` (`0600`) plus `~/.config/systemd/user/stack-backup.{service,timer}`. Then run [`scripts/setup-backup.sh`](scripts/setup-backup.sh) to configure an `age` **public key** (`age1...`, pasted from an offline keygen by default or generated in memory without writing the private key to disk), an S3-compatible `[backups]` remote (Cloudflare R2, Backblaze B2, or generic S3) with an optional `rclone lsf --max-depth 1` smoke test, and the generic [`scripts/stack-backup.sh`](scripts/stack-backup.sh) runner (`~/.local/bin/stack-backup.sh`, `0700`). Keep Object Lock / immutability enabled and scope any lifecycle expiry strictly to `backups/` so content-addressed archives under `images/` never expire out from under older backups.

See [Backups and Restore](docs/backups-and-restore.md) for the archive layout, `v0.1.10` → `v0.2.0` migration steps, and `command`-hook SQLite guidance.

If your server dies, **you do not need `makeshack` to recover.** Follow [**RESTORE.md**](RESTORE.md) on any blank Ubuntu 26.04+ or Debian 13+ host with your offline `age` private key and the generic [`scripts/stack-restore.sh`](scripts/stack-restore.sh) runner. (Legacy `v0.1.x` archives require the pinned `v0.1.10` `stack-restore.sh` release asset.)

---

## 🎋 Verified Environments

| Environment | Architecture | Podman | Status |
| :--- | :--- | :--- | :--- |
| Ubuntu 26.04 (WSL2) | `x86_64` | `5.7.0` | Verified (`check`, `apply`, `eject`, `backup`, `install.sh`) |
| Raspberry Pi 4 (Debian 13 / Trixie) | `aarch64` | `5.4.2` | Verified (`check`, `apply`, `eject`, `install.sh`) |
| Ubuntu 26.04.1 LTS (VPS) | `x86_64` | `5.7.0` | Verified (`setup-host.sh --fix-pasta-apparmor`, `install.sh`, `check`, `init`, `apply`, `status`, multi-container `app-db` reverse proxy, internal TLS, zero-restart `eject`, post-eject `restart` & reboot auto-start via `linger`, live Cloudflare R2 backup/restore with `rclone v1.60.1-DEV`, Postgres dump/restore, `strategy = "save"` OCI archive restore, embedded `rclone.conf` restore without `--force`); public `:80`/`:443` ACME, B2/generic S3 on `rclone v1.60.1-DEV`, and blank-user restore without `makeshack` pending |

<details>
<summary>Repository layout</summary>

* [`Cargo.toml`](Cargo.toml) / [`Cargo.lock`](Cargo.lock) — single-crate pure-Rust CLI manifest (`MPL-2.0`)
* [`src/`](src/) — CLI implementation (`main.rs`, `init.rs`, `apply.rs`, `backup.rs`, `eject.rs`, `ui.rs`, `templates/`)
* [`makeshack.toml`](makeshack.toml) — legacy `v0.1.0` Rails + Postgres + Caddy demo manifest
* [`examples/`](examples/) — static-site, generalized, multi-app, and opt-in `v0.2.0` backup TOML examples + legacy `rails-demo/` reference
* [`scripts/setup-host.sh`](scripts/setup-host.sh) — optional pre-CLI host setup (checks `podman >= 5.4.0`, packages, linger, optional low-port sysctl)
* [`scripts/install.sh`](scripts/install.sh) — cross-arch SHA-256-verified non-interactive binary installer
* [`scripts/setup-backup.sh`](scripts/setup-backup.sh) — guided `age` public-key, S3-compatible `[backups]` setup, and generic `stack-backup.sh` installer
* [`scripts/stack-backup.sh`](scripts/stack-backup.sh) / [`scripts/stack-restore.sh`](scripts/stack-restore.sh) — generic manifest-driven backup & clean-room restore runners (zero dependency on `makeshack`)
* [`scripts/stack-backup.service`](scripts/stack-backup.service) / [`scripts/stack-backup.timer`](scripts/stack-backup.timer) — static reference unit examples (superseded by `makeshack apply` in `v0.2.0`)
* [`.github/workflows/ci.yml`](.github/workflows/ci.yml) — push/PR checks (`fmt`, `clippy`, `test`, `shellcheck`, `tests/backup_restore_test.sh`, `tests/setup_backup_test.sh`)
* [`.github/workflows/release.yml`](.github/workflows/release.yml) — tag-triggered (`v*`) static `musl` binary & helper-script release pipeline with `SHA256SUMS.txt` (gated on checks)
* [`docs/`](docs/) — plain Markdown guides ([getting started](docs/getting-started.md), [schema](docs/schema.md), [backups & restore](docs/backups-and-restore.md), [quirks](docs/quirks.md), [conventions](docs/conventions.md))
* [`RESTORE.md`](RESTORE.md) — clean-room disaster recovery runbook
* [`tests/`](tests/) — CLI integration tests (`cli_args.rs`), mock-binary backup/restore and setup-backup tests (`backup_restore_test.sh`, `setup_backup_test.sh`), and byte-for-byte fixtures (`demo`, `generalized`, `static_site`, `backup_*`, `podman_inspect_5x.json`)

</details>

---

## 🪪 License

[**MPL-2.0**](LICENSE)

> Licensed under the Mozilla Public License 2.0. You can use, modify, and distribute this project commercially and combine it with proprietary code — just keep changes to MPL-covered files under MPL-2.0, preserve notices, and share modified sources when distributing. Includes an explicit patent grant and no warranty.
