# Makeshack v0.1

A self-hosted internet operating system built on standard Linux primitives—rootless Podman Quadlets, static Caddy, standalone systemd backup timers, client-side `age` encryption, and a single-crate pure-Rust CLI (`check`, `status`, `apply`, `eject`, `backup`).

> **Status: `v0.1.1` (in progress).** The reference Quadlet stack, `age`/R2 immutable backups, clean-room restore runbook, generalized `makeshack.toml` schema (`schema_version = "0.1.1"`), backup readiness probes / `makeshack backup`, cross-arch `scripts/install.sh` (verified on `x86_64` WSL2 and `aarch64` Raspberry Pi 4), and `.github/workflows/release.yml` are complete.

## The Independence Rule

One-way dependencies by design: **if Makeshack disappears tomorrow, your node keeps serving, backing up, and restoring with standard Linux tools.**

* No control-plane daemon, license keys, or proprietary lock-in.
* Runtime units are standard systemd user services generated from Podman Quadlets.
* Backups are plain POSIX bundles encrypted with `age` (private key kept offline) and stored in Object Lock-enabled object storage (Cloudflare R2 / Backblaze B2).
* Recovery is documented end-to-end in [RESTORE.md](RESTORE.md) using standard Linux tooling—no Makeshack binary required.

## Architecture

* **Containers & supervision:** Rootless Podman 5.x + systemd user units with lingering (Quadlet `.network`, `.volume`, and `.container` units under `~/.config/containers/systemd/`).
* **Reverse proxy:** Static `Caddyfile` under `~/.config/stack/` with `admin off` enforced by default.
* **Backups:** Standalone `stack-backup.sh` + `stack-backup.timer` (`pg_dump`, content-addressed OCI image archive, gzip storage volume, Quadlets, `Caddyfile`, and secrets) encrypted with an `age` public key and pushed via `rclone` to an immutable bucket.
* **CLI:** Single-crate pure-Rust binary (`serde`, `serde_json`, `toml`—zero C/OpenSSL/network/TLS crates) built as ~1.2–1.3M static `musl` binaries for `x86_64` and `aarch64`:
  * `makeshack check` — read-only host & runtime probes (`podman`, `pasta`, `netns`, `ports`, `linger`, `age`, `rclone`) plus backup readiness probes (`~/.config/stack/{backup.pub,rclone.conf,backup.env}` and `stack-backup.timer`, reported as `OK`/`WARN` only—never `FAIL`).
  * `makeshack status [--config <path>] [--fixture <path>]` — read-only unit/container inspection. Uses container names from `--config` (or `./makeshack.toml` when present); otherwise falls back to `podman ps -aq`.
  * `makeshack apply [--config <path>] [--dry-run] [--force] [--no-reload]` — renders Quadlets and `Caddyfile` with `# managed-by: makeshack` headers. Refuses to overwrite unmanaged files without `--force`, and warns (never auto-deletes) on stale managed units left in `~/.config/containers/systemd/`.
  * `makeshack eject [--dry-run]` — strips management headers cleanly with zero container restarts.
  * `makeshack backup` — triggers `systemctl --user start stack-backup.service` (falling back to `~/.local/bin/stack-backup.sh` if the unit is not found) and prints a `journalctl` hint on failure.

## Quickstart

1. **Prepare the host (one-time):** Run `scripts/prep-node.sh` (or install stock `podman`, `passt`, `uidmap`, `age`, and `rclone` and enable `loginctl enable-linger "$USER"`). Add `--set-low-ports` if you want `net.ipv4.ip_unprivileged_port_start=80`.
2. **Install the static binary:**
   ```bash
   # Latest stable release:
   curl -fsSL https://raw.githubusercontent.com/simondebbarma/makeshack/main/scripts/install.sh | bash

   # Pin a specific version or pre-release (note: /releases/latest skips pre-releases):
   curl -fsSL https://raw.githubusercontent.com/simondebbarma/makeshack/main/scripts/install.sh | MAKESHACK_VERSION=v0.1.0-rc1 bash

   # Or from a local checkout:
   ./scripts/install.sh --version v0.1.0-rc1
   ```
   `scripts/install.sh` detects `uname -m` (`x86_64` / `aarch64`), verifies `SHA256SUMS.txt`, installs to `~/.local/bin/makeshack` (`0755`), and prints `PATH` guidance if `~/.local/bin` is not already on your `PATH`.
3. **Verify the host:** `makeshack check`
4. **Apply & inspect:** Configure `makeshack.toml`, provide host-only secrets (e.g., `postgres.env`, `rails.env`, and `rclone.conf` + `backup.pub` + `backup.env`), and load/build your app image for the host architecture, then run `makeshack apply --dry-run`, `makeshack apply`, and `makeshack status`.
5. **Run a backup anytime:** `makeshack backup`
6. **Exit cleanly anytime:** `makeshack eject`

## Stale-Unit Warning Behavior

When you rename or remove a service, volume, or network from `makeshack.toml` and run `makeshack apply`, Makeshack checks `~/.config/containers/systemd/` for any existing file that still starts with `# managed-by: makeshack` but is no longer rendered by the current manifest. It prints:

```text
WARN stale managed unit (not deleted): /home/<user>/.config/containers/systemd/old-worker.container
```

Makeshack **never auto-deletes** stale units so running workloads and data stay safe. Remove or stop obsolete units manually once you confirm they are no longer needed (for example, `systemctl --user disable --now <unit>` and deleting the file, followed by `systemctl --user daemon-reload`).

## Generalized `makeshack.toml` Schema (`schema_version = "0.1.1"`)

The generalized schema supports arbitrary multi-service stacks and static sites while remaining backwards-compatible with the legacy v0.1 manifest (`network`, `[postgres]`, `[app]`, `[caddy]`, as used in [makeshack.toml](makeshack.toml)).

### Top-level & Resource Tables
* `schema_version = "0.1.1"`
* `[networks.<name>]` — defines a Podman network Quadlet (`<name>.network`).
* `[volumes.<name>]` — defines a Podman volume Quadlet (`<name>.volume`).
* `[services.<name>]` — defines a container Quadlet (`<name>.container`):
  * `description` — systemd unit description.
  * `image` — container image reference.
  * `networks` — list of network names.
  * `volumes` — list of volume/bind mounts (e.g., `"dbdata:/var/lib/postgresql/data"`).
  * `ports` — list of published ports (e.g., `"127.0.0.1:3000:3000"`).
  * `env` — inline environment map (rendered deterministically in sorted key order).
  * `env_files` — list of host env file paths (e.g., `"%h/.config/stack/db.env"`).
  * `depends_on` — list of service names this unit depends on.
  * `user`, `user_ns`, `exec` — optional container user, user namespace mode (e.g., `"keep-id"`), and command override.
  * `restart`, `restart_sec` — systemd restart policy (e.g., `"always"`, `"on-failure"`) and delay in seconds.
  * `[services.<name>.healthcheck]` — optional `cmd`, `interval`, `retries`, `start_period`, `timeout`.
* `[caddy]` — optional reverse proxy / static file server:
  * `image`, `networks`, `ports`, `volume`, `volumes`, `disable_redirects`.
  * `[[caddy.routes]]` — list of routes with `host`, optional `path`, optional `tls` (e.g., `"internal"`), and either `upstream` (e.g., `"api:3000"`) or `root` (e.g., `"/srv/static"`).

### Example Manifests
* [examples/makeshack.generalized.toml](examples/makeshack.generalized.toml) — Postgres + API service + Caddy reverse proxy using `schema_version = "0.1.1"`.
* [examples/makeshack.static-site.toml](examples/makeshack.static-site.toml) — Caddy-only static site with internal TLS.
* [makeshack.toml](makeshack.toml) — legacy v0.1 reference manifest for the Rails + Postgres + Caddy demo stack.

## Prerequisites & Verified Environments

* **Host:** Linux with systemd user services, cgroup v2, and lingering enabled (verified on Ubuntu 26.04 WSL2 with Podman 5.7.0 and Raspberry Pi 4 / Raspberry Pi OS Lite Debian 13 with Podman 5.4.2; Ubuntu 26.04 VPS HTTPS + AppArmor still pending).
* **Container runtime:** Podman 5.x (rootless Quadlets, `pasta`/rootless networking).
* **Backup/restore tools (optional):** `age` (public key on node, private key offline) and `rclone` configured for an Object Lock-capable bucket (e.g., Cloudflare R2).
* **Cross-arch note:** Multi-arch deploys need matching OCI archives per architecture (e.g., separate `x86_64` and `aarch64` images).

## Repository Layout

* `Cargo.toml` / `Cargo.lock` — single-crate pure-Rust CLI manifest (`makeshack`, MPL-2.0).
* `src/` — CLI implementation (`main.rs`, `apply.rs`, `eject.rs`).
* `makeshack.toml` — legacy v0.1 reference stack manifest for the demo Rails + Postgres + Caddy stack.
* `examples/` — generalized (`schema_version = "0.1.1"`) and static-site TOML examples plus `rails-demo/`.
* `scripts/prep-node.sh` — optional pre-CLI host-preparation script (packages, linger, optional low-port sysctl).
* `scripts/install.sh` — cross-arch (`x86_64` / `aarch64`) SHA-256-verified binary installer.
* `.github/workflows/release.yml` — tag-triggered (`v*`) static `musl` build, verification, checksum, and GitHub Release workflow.
* `RESTORE.md` — clean-room disaster-recovery runbook (no Makeshack CLI required).
* `tests/fixtures/` — byte-for-byte reference outputs (demo, generalized, static site), backup/restore scripts, and the Podman 5.x inspect fixture (`podman_inspect_5x.json`).

## Recovery

See [RESTORE.md](RESTORE.md) for full restore steps, offline key handling, and verification checks.

## License

**MPL-2.0**
