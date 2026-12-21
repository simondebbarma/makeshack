# Makeshack v0.1

A self-hosted internet operating system built on standard Linux primitives—rootless Podman Quadlets, static Caddy, standalone systemd backup timers, client-side `age` encryption, and a single-crate pure-Rust CLI (`check`, `status`, `apply`, `eject`).

> **Status: `v0.1.0-rc1` (17 / 19 complete).** The reference Quadlet stack, `age`/R2 immutable backups, clean-room restore runbook, pure-Rust CLI, static `musl` binaries (`x86_64` & `aarch64`), and Raspberry Pi 4 cross-verification (Debian 13 / Trixie) are complete. Ubuntu 26.04 VPS verification (real HTTPS + AppArmor) and the final `Tamper -> Eject -> Kill -> Clean-Room Restore` sequence remain before tagging `v0.1.0`.

## The Independence Rule

One-way dependencies by design: **if Makeshack disappears tomorrow, your node keeps serving, backing up, and restoring with standard Linux tools.**

* No control-plane daemon, license keys, or proprietary lock-in.
* Runtime units are standard systemd user services generated from Podman Quadlets.
* Backups are plain POSIX bundles encrypted with `age` (private key kept offline) and stored in Object Lock-enabled object storage (Cloudflare R2 / Backblaze B2).
* Recovery is documented end-to-end in [RESTORE.md](RESTORE.md) using standard Linux tooling—no Makeshack binary required.

## Architecture (v0.1)

* **Containers & supervision:** Rootless Podman 5.x + systemd user units with lingering (`postgres`, `rails`, `caddy`, network, and volume units).
* **Reverse proxy:** Static `Caddyfile` with the admin API disabled.
* **Backups:** Standalone `stack-backup.sh` + `stack-backup.timer` (`pg_dump`, Active Storage, Quadlets, `Caddyfile`, secrets, and OCI image archive) encrypted with an `age` public key and pushed via `rclone` to an immutable bucket.
* **CLI (`v0.1.0-alpha.1`):** Single-crate pure-Rust binary (`serde`, `serde_json`, `toml`—zero C/OpenSSL/network/TLS crates) built as 1.3M static `musl` binaries for `x86_64` and `aarch64`:
  * `makeshack check` — read-only host & runtime probe checks
  * `makeshack status [--fixture <path>]` — read-only unit/container inspection
  * `makeshack apply [--config <path>] [--dry-run] [--force] [--no-reload]` — emit Quadlets and `Caddyfile` with `# managed-by: makeshack` headers (refuses to overwrite unmanaged files without `--force`)
  * `makeshack eject [--dry-run]` — strip management headers cleanly with zero container restarts

## Quickstart

1. **Prepare the host (one-time):** Run `scripts/prep-node.sh` (or install stock `podman`, `passt`, `uidmap`, `age`, and `rclone` and enable `loginctl enable-linger "$USER"`). Add `--set-low-ports` if you want `net.ipv4.ip_unprivileged_port_start=80`.
2. **Install the static binary:** Copy the matching `x86_64` or `aarch64` binary into `~/.local/bin/makeshack` (making sure `~/.local/bin` is on your `PATH`).
3. **Verify the host:** `makeshack check`
4. **Apply & inspect:** Configure `makeshack.toml`, provide host-only secrets (`postgres.env`, `rails.env`, and `rclone.conf` + `age` public key), and load/build your app image for the host architecture, then run `makeshack apply --dry-run`, `makeshack apply`, and `makeshack status`.
5. **Exit cleanly anytime:** `makeshack eject`

## Prerequisites & Verified Environments

* **Host:** Linux with systemd user services, cgroup v2, and lingering enabled (verified on Ubuntu 26.04 WSL2 with Podman 5.7.0 and Raspberry Pi 4 / Raspberry Pi OS Lite Debian 13 with Podman 5.4.2; Ubuntu 26.04 VPS HTTPS + AppArmor still pending).
* **Container runtime:** Podman 5.x (rootless Quadlets, `pasta`/rootless networking).
* **Backup/restore tools (optional):** `age` (public key on node, private key offline) and `rclone` configured for an Object Lock-capable bucket (e.g., Cloudflare R2).
* **Cross-arch note:** Multi-arch deploys need matching OCI archives per architecture (e.g., separate `x86_64` and `aarch64` images).

## Repository Layout

* `Cargo.toml` / `Cargo.lock` — single-crate pure-Rust CLI manifest (`makeshack`, MPL-2.0).
* `src/` — CLI implementation (`main.rs`, `apply.rs`, `eject.rs`).
* `makeshack.toml` — reference stack manifest for the demo Rails + Postgres + Caddy stack.
* `scripts/prep-node.sh` — optional pre-CLI host-preparation script (packages, linger, optional low-port sysctl).
* `RESTORE.md` — clean-room disaster-recovery runbook (no Makeshack CLI required).
* `examples/rails-demo/` — reference Rails + PostgreSQL + Active Storage app used to validate the stack and OCI archive restore flow.
* `tests/fixtures/` — Quadlet templates, `Caddyfile`, reference backup/restore scripts, and the Podman 5.x inspect fixture (`podman_inspect_5x.json`).

## Current Progress (17 / 19)

* [x] **Phase 1 — Host Baseline & Golden Stack (8/8):** Ubuntu 26.04 WSL2 baseline, Podman 5.x Quadlets, static Caddyfile, Rails + Active Storage demo, OCI export, and fixtures.
* [x] **Phase 2 — Backups, Immutability & Restore (5/5):** `age`-encrypted R2 Object Lock backups, timer, tamper verification, and clean-room restore test.
* [x] **Phase 3 — Single-Crate Rust CLI (3/3):** `check`/`status`, `apply`, and `eject` with fixture-backed unit tests and zero-restart verification.
* [ ] **Phase 4 — Target Hardware & v0.1 Release (1/3):** static `musl` binaries built (`x86_64` & `aarch64`); Ubuntu 26.04 VPS HTTPS + AppArmor check and full `Tamper -> Eject -> Kill -> Clean-Room Restore` + `v0.1.0` tag pending.

## Recovery

See [RESTORE.md](RESTORE.md) for full restore steps, offline key handling, and verification checks.

## License

**MPL-2.0**