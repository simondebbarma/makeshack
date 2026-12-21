# Makeshack v0.1

A self-hosted internet operating system built on standard Linux primitives—rootless Podman Quadlets, static Caddy, standalone systemd backup timers, client-side `age` encryption, and a single-crate pure-Rust CLI (`check`, `status`, `apply`, `eject`).

> **Status: Pre-v0.1 (Phase 1–2 verified, Phase 3 in progress).** The reference Quadlet stack, `age`/R2 immutable backups, and clean-room restore runbook are verified. The `makeshack` Rust CLI is currently being built.

## The Independence Rule

One-way dependencies by design: **if Makeshack disappears tomorrow, your node keeps serving, backing up, and restoring with standard Linux tools.**

* No control-plane daemon, license keys, or proprietary lock-in.
* Runtime units are standard systemd user services generated from Podman Quadlets.
* Backups are plain POSIX bundles encrypted with `age` (private key kept offline) and stored in Object Lock–enabled object storage (Cloudflare R2 / Backblaze B2).
* Recovery is documented end-to-end in [RESTORE.md](RESTORE.md) using standard Linux tooling—no Makeshack binary required.

## Architecture (v0.1 Target)

* **Containers & supervision:** Rootless Podman 5.x + systemd user units with lingering (`postgres`, `rails`, `caddy`, network, and volume units).
* **Reverse proxy:** Static `Caddyfile` with the admin API disabled.
* **Backups:** Standalone `stack-backup.sh` + `stack-backup.timer` (`pg_dump`, Active Storage, Quadlets, `Caddyfile`, secrets, and OCI image archive) encrypted with an `age` public key and pushed via `rclone` to an immutable bucket.
* **CLI (in progress):** Single-crate Rust binary (`serde` + `serde_json`, zero C/OpenSSL/network/TLS crates) targeting static `musl` builds for `x86_64` and `aarch64`:
  * `makeshack check` — host & runtime probe checks
  * `makeshack status` — read-only unit/container inspection
  * `makeshack apply` — emit Quadlets and config with `# managed-by: makeshack` headers
  * `makeshack eject` — strip management headers cleanly with zero container restarts

## Prerequisites & Testing Today

- **Host:** Linux with systemd user services and lingering enabled (tested on Ubuntu 26.04 WSL2; target hosts include Ubuntu 26.04 VPS and Raspberry Pi 4).
- **Container runtime:** Podman 5.x (rootless Quadlets, `pasta`/rootless networking).
- **Backup/restore tools (optional):** `age` (public key on node, private key offline) and `rclone` configured for an Object Lock–capable bucket (e.g., Cloudflare R2).
- **Current flow:** Use [RESTORE.md](RESTORE.md) to validate clean-room recovery, and treat `examples/rails-demo/` plus `tests/fixtures/demo/` as the reference inputs for the upcoming Rust CLI. CLI quickstart docs will land with `v0.1.0`.

## Repository Layout

* `RESTORE.md` — clean-room disaster-recovery runbook (no Makeshack CLI required).
* `examples/rails-demo/` — reference Rails + PostgreSQL + Active Storage app used to validate the stack and OCI archive restore flow.
* `tests/fixtures/` — Quadlet templates, `Caddyfile`, reference backup/restore scripts, and the Podman 5.x inspect fixture (`podman_inspect_5x.json`).
* `src/Cargo.toml` — single-crate Rust CLI (starting at Step 14).

## Current Progress (13 / 19)

* [x] **Phase 1 — Host Baseline & Golden Stack (8/8):** Ubuntu 26.04 WSL2 baseline, Podman 5.x Quadlets, static Caddyfile, Rails + Active Storage demo, OCI export, and fixtures.
* [x] **Phase 2 — Backups, Immutability & Restore (5/5):** `age`-encrypted R2 Object Lock backups, timer, tamper verification, and clean-room restore test.
* [ ] **Phase 3 — Single-Crate Rust CLI (0/3):** `check`/`status`, `apply`, and `eject`.
* [ ] **Phase 4 — Target Hardware & v0.1 Release (0/3):** static `musl` binaries, Ubuntu 26.04 VPS + Raspberry Pi 4 verification, full drill, and `v0.1.0`.

## Recovery

See [RESTORE.md](RESTORE.md) for full restore steps, offline key handling, and verification checks.

## License
**MPL-2.0**