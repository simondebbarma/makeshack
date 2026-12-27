# Conventions and Design Rules

These conventions keep Makeshack small, predictable, and easy to walk away from.

## The Independence Rule

One-way dependencies only: if `makeshack` is removed tomorrow, the node keeps serving, backing up, and restoring with standard Linux tools.

- **Runtime configs and secrets** live under `~/.config/stack/` (never `~/.config/makeshack/`).
- **Runtime units** are plain rootless Podman Quadlets under `~/.config/containers/systemd/`.
- **Caddy** runs from a static `Caddyfile` with `admin off`.
- **Clean exit:** `makeshack eject` strips `# managed-by: makeshack` headers with zero container restarts and no dependency on `makeshack.toml`.
- **Unprivileged CLI:** `makeshack` never runs `sudo`, `apt-get`, or `sysctl`. Privileged host setup stays isolated in [`scripts/setup-host.sh`](../scripts/setup-host.sh).

## Single-crate pure Rust

`Cargo.toml` stays limited to `serde`, `serde_json`, and `toml`—no C bindings, OpenSSL, HTTP, or TLS crates. The CLI shells out to stock binaries (`podman`, `systemctl`, `age`, `rclone`) so static `musl` builds for `x86_64` and `aarch64` stay ~1.2–1.3 MB.

## Why shell scripts instead of CLI subcommands?

Tasks that only happen once (or require `sudo`, interactive prompts, or clean-room execution without the binary) live in standalone Bash scripts under `scripts/`:

- `setup-host.sh` — requires `sudo`, `apt-get`, `loginctl`, and optional `sysctl`.
- `install.sh` — runs before `makeshack` exists; stays strictly non-interactive.
- `setup-backup.sh` — interactive onboarding for `age` + S3-compatible credentials; works even without `makeshack`.
- `stack-backup.sh` / `stack-restore.sh` — must run on cron/systemd timers and blank recovery hosts with zero dependency on `makeshack`.

All `scripts/*.sh` files are checked by `shellcheck` in CI.

## Download-verify-inspect-run

Scripts that touch `sudo`, secrets, or systemd units (`setup-host.sh`, `setup-backup.sh`, `stack-backup.*`, `stack-restore.sh`) are attached to GitHub Releases alongside `SHA256SUMS.txt`. Documentation recommends downloading, verifying with `sha256sum --ignore-missing -c SHA256SUMS.txt`, inspecting with `less`, and then running—never blind `curl | sudo bash`.

## Safety and file ownership

- **Managed header:** `makeshack apply` prefixes generated units, `Caddyfile`, `backup.spec` (`0600`), and `stack-backup.{service,timer}` with `# managed-by: makeshack` and refuses to overwrite unmanaged files or symlinks without `--force`. By contrast, `makeshack init` creates **user-owned** files (`makeshack.toml`, `index.html`) without `# managed-by: makeshack`.
- **Atomic writes:** generated files (and `eject` updates) write to a sibling temp file and rename into place.
- **No auto-deletion:** stale managed units and stale managed backup files emit warnings instead of being deleted.
- **No secrets in git or logs:** never commit real keys, `.env` files, or unredacted `podman inspect` output. Interactive secret prompts use `read -r -s` and `umask 077` (`0600` files).
- **Quiet-by-default UX:** interactive TTYs show concise status lines with ANSI color and Unicode symbols (`✓` / `!` / `✗`). Non-TTY output, `NO_COLOR`, and `TERM=dumb` fall back to plain ASCII with no ANSI escapes or `\r` overwrites. Helper scripts capture detailed step output under `~/.cache/stack/*.log` (`0600`, never `~/.cache/makeshack/`), dump the tail on failure, and support `-v` / `--verbose` (`MAKESHACK_VERBOSE=1`).

## Determinism and fixtures

- Keyed tables (`networks`, `volumes`, `services`, inline `env`) use `BTreeMap` so output matches byte-for-byte across runs and architectures.
- Expected Quadlet, `Caddyfile`, backup, and TOML outputs live under `tests/fixtures/` (`demo`, `generalized`, `static_site`, `backup_static_site`, `backup_app_db`, `backup_multi_app`, and redacted `podman_inspect_5x.json`).
- Define fixture changes before changing `src/`, and treat `tests/fixtures/demo/` parity as a hard regression check.
- Release builds run with `--locked` and are gated on `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo test --locked`, `shellcheck scripts/*.sh`, `bash tests/backup_restore_test.sh`, and `bash tests/setup_backup_test.sh`.

## Documentation habits

- Keep plain Markdown under `docs/` so code changes and doc updates ship in the same commit with zero JS/Node tooling inside this repository.
- Keep `README.md` concise as the entry point and keep [`RESTORE.md`](../RESTORE.md) at the repository root as a standalone clean-room runbook (link to it rather than duplicating it).
