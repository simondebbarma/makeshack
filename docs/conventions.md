# Conventions and Design Rules

These conventions keep Makeshack small, predictable, and easy to walk away from.

---

## The Independence Rule

One-way dependencies only: if `makeshack` is removed tomorrow, the node keeps serving, backing up, and restoring with standard Linux tools.

| Boundary | Standard primitive |
| :--- | :--- |
| **Configs & secrets** | `~/.config/stack/` (never `~/.config/makeshack/`) |
| **Runtime units** | Plain rootless Podman Quadlets under `~/.config/containers/systemd/` |
| **Reverse proxy** | Static `Caddyfile` with `admin off` |
| **Clean exit** | `makeshack eject` strips `# managed-by: makeshack` with zero restarts and no `makeshack.toml` |
| **Privileges** | CLI never runs `sudo`, `apt-get`, or `sysctl` — host setup lives in [`scripts/setup-host.sh`](../scripts/setup-host.sh) |

---

## Single-crate pure Rust

`Cargo.toml` stays limited to `serde`, `serde_json`, and `toml` — no C bindings, OpenSSL, HTTP, or TLS crates. The CLI shells out to stock binaries (`podman`, `systemctl`, `age`, `rclone`) so static `musl` builds for `x86_64` and `aarch64` stay under 2 MB.

---

## Why shell scripts instead of CLI subcommands?

Tasks that run once, need `sudo`, prompt interactively, or execute on blank recovery hosts stay in standalone Bash scripts under `scripts/` (all checked by `shellcheck` in CI):

| Script | Why it's outside the CLI |
| :--- | :--- |
| `setup-host.sh` | Needs `sudo`, `apt-get`, `loginctl`, and optional `sysctl`. |
| `install.sh` | Runs before `makeshack` exists; strictly non-interactive. |
| `setup-backup.sh` | Interactive `age` + S3 onboarding; works without `makeshack`. |
| `stack-backup.sh` / `stack-restore.sh` | Must run on systemd timers and blank recovery hosts without `makeshack`. |

### Download-verify-inspect-run

Scripts touching `sudo`, secrets, or systemd units ship on GitHub Releases alongside `SHA256SUMS.txt`. Docs recommend downloading, verifying with `sha256sum --ignore-missing -c SHA256SUMS.txt`, inspecting with `less`, and then running — never blind `curl | sudo bash`.

---

## Safety and file ownership

| Rule | Detail |
| :--- | :--- |
| **Managed header** | `apply` prefixes units, `Caddyfile`, `backup.spec` (`0600`), and `stack-backup.{service,timer}` with `# managed-by: makeshack` and refuses unmanaged files or symlinks without `--force`. `init` creates **user-owned** files without the header. |
| **Atomic writes** | Generated files and `eject` updates write to a sibling temp file and rename into place. |
| **No auto-deletion** | Stale managed units and backup files warn instead of being deleted. |
| **No secrets in git/logs** | Never commit real keys, `.env` files, or unredacted `podman inspect` output. Interactive secret prompts use `read -r -s` and `umask 077` (`0600`). |
| **Quiet-by-default UX** | TTYs show concise ANSI/Unicode status (`✓` / `!` / `✗`); non-TTY, `NO_COLOR`, and `TERM=dumb` fall back to plain ASCII. Helper scripts log under `~/.cache/stack/*.log` (`0600`, never `~/.cache/makeshack/`), print the tail on failure, and accept `-v` / `--verbose` (`MAKESHACK_VERBOSE=1`). |

---

## Determinism and fixtures

- Keyed tables (`networks`, `volumes`, `services`, inline `env`) use `BTreeMap` for byte-for-byte determinism across runs and architectures.
- Expected outputs live under `tests/fixtures/` (`demo`, `generalized`, `static_site`, `backup_static_site`, `backup_app_db`, `backup_multi_app`, redacted `podman_inspect_5x.json`).
- Update fixtures **before** changing `src/`, and treat `tests/fixtures/demo/` parity as a hard regression check.
- Release builds run with `--locked` and are gated on `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo test --locked`, ShellCheck, `tests/setup_host_test.sh`, `tests/backup_restore_test.sh`, `tests/setup_backup_test.sh`, and `tests/e2e/*_test.sh` (a real backup and restore, with systemd, Podman and Postgres, on Ubuntu 26.04).

---

## Documentation habits

- Keep plain Markdown under `docs/` so code and docs ship in the same commit with zero JS/Node tooling.
- Keep `README.md` concise as the entry point and keep [`RESTORE.md`](../RESTORE.md) standalone at the repo root (link rather than duplicate).
