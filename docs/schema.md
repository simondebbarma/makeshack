# `makeshack.toml` Schema Reference

Makeshack accepts `schema_version = "0.2.0"`, `"0.1.1"`, `"1"`, or omitted (`"0.2.0"` is the documented convention when using `[backup]`; the parser accepts `[backup]` under any supported version or when omitted). All tables use strict parsing (`deny_unknown_fields`), so typos and legacy v0.1 keys fail immediately with line and field errors.

String fields cannot contain newlines (`\n`, `\r`) or NUL bytes (`\0`).

### Validation & escaping rules

- **Unit keys and names:** `[networks.<name>]`, `[volumes.<name>]`, and `[services.<name>]` keys—plus `name` and `container_name`—must match `^[A-Za-z0-9][A-Za-z0-9._-]*$` and cannot contain `..`. Duplicate `NetworkName` and `VolumeName` values are rejected.
- **Caddy route tokens:** `[[caddy.routes]]` fields `host`, `path`, `upstream`, and `root` cannot contain `{`, `}`, or whitespace. `tls` cannot contain `{`, `}`, or control characters. Duplicate `path` entries or multiple pathless routes for the same `host` are rejected.
- **Systemd escaping:** `%` is escaped to `%%` in `description`, `exec`, `podman_args`, `healthcheck.cmd`, and `env` keys/values. `env` entries containing whitespace, `"`, `'`, or `\` are quoted (with `\` and `"` escaped).

## Top-level structure

```toml
schema_version = "0.1.1" # Use "0.2.0" when adding [backup]

[networks.app]
[volumes.dbdata]

[services.db]
image = "docker.io/library/postgres:17-alpine"
# ...

[caddy]
image = "docker.io/library/caddy:2-alpine"
# ...
```

- Keyed tables (`[networks]`, `[volumes]`, `[services]`, and `env` maps) are stored in `BTreeMap`s so output is deterministic across runs and architectures.

## `[networks.<name>]`

Generates `<name>.network` in `~/.config/containers/systemd/`.

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `name` | string | `<name>` | Underlying Podman network name. |
| `driver` | string | omitted | Optional Podman network driver. |
| `internal` | bool | `false` | Restricts external network access. |

## `[volumes.<name>]`

Generates `<name>.volume` in `~/.config/containers/systemd/`.

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `name` | string | `<name>` | Underlying Podman volume name. |

## `[services.<name>]`

Generates `<name>.container` in `~/.config/containers/systemd/`.

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `image` | string | **required** | Container image reference (e.g. `docker.io/library/postgres:17-alpine` or `localhost/app:local`). |
| `container_name` | string | `<name>` | Must be unique across services and cannot be `"caddy"` when top-level `[caddy]` is present. |
| `description` | string | `"Makeshack <name>"` | Systemd `[Unit] Description=`. |
| `network` | string | omitted | Single network mode (e.g. `"host"`) or declared network name. Cannot be combined with `networks`. |
| `networks` | array of strings | `[]` | Each entry must match a declared `[networks.<id>]`. |
| `ports` | array of strings | `[]` | Published port specs (e.g. `"127.0.0.1:3000:3000"`). Cannot be combined with `network = "host"`. |
| `volumes` | array of strings | `[]` | Must be `<source>:<dest>[:opts]`. Named sources must match a declared `[volumes.<id>]`; path mounts start with `/` or `%` (e.g., `%h/...`). Relative `.`-prefixed host paths are rejected because Quadlet requires absolute paths or named volumes. |
| `env` | map of strings | `{}` | Inline environment variables (keys cannot contain `=`). Sorted deterministically. |
| `env_files` | array of strings | `[]` | Paths to secret/config env files (e.g. `"%h/.config/stack/db.env"`). |
| `depends_on` | array | `[]` | Each entry is either a service name string (`"db"`) or `{ service = "db", required = true/false }`. Self-dependencies, undeclared targets, and cycles are rejected. |
| `healthcheck` | table | omitted | See below. |
| `restart` | string | `"always"` | Systemd `Restart=` policy. |
| `restart_sec` | integer | omitted | Systemd `RestartSec=`. |
| `exec` | string | omitted | Overrides container command (`Exec=`). |
| `user` | string | omitted | Container user (e.g. `"1000:1000"`). |
| `user_ns` | string | omitted | User namespace mode (e.g. `"keep-id"`). |
| `devices` | array of strings | `[]` | Optional device mappings. |
| `podman_args` | string | omitted | Extra raw Podman arguments. |

### `[services.<name>.healthcheck]`

| Field | Type | Default |
| :--- | :--- | :--- |
| `cmd` | string | **required** |
| `interval` | string | omitted |
| `retries` | integer | omitted |
| `start_period` | string | omitted |
| `timeout` | string | omitted |

## `[caddy]`

Generates `caddy.container` and `~/.config/stack/Caddyfile` with `admin off` enforced. Cannot coexist with `[services.caddy]`.

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `image` | string | **required** | Caddy container image (e.g. `docker.io/library/caddy:2-alpine`). |
| `networks` | array of strings | `[]` | Each entry must match a declared `[networks.<id>]`. |
| `ports` | array of strings | `[]` | Published port specs (e.g. `["80:80", "443:443"]` or `["8443:8443"]`). |
| `volume` | string | omitted | Declared volume name for Caddy data/certs. |
| `volumes` | array of strings | `[]` | Additional `<source>:<dest>[:opts]` mounts (e.g. static site root). |
| `after` | array of strings | inferred | Declared service names for ordering. When omitted, inferred from `[[caddy.routes]].upstream` hosts matching a service key or `container_name`. |
| `disable_redirects` | bool | `false` | Disables automatic HTTP-to-HTTPS redirects in the generated `Caddyfile`. |
| `routes` | array of tables | `[]` | See `[[caddy.routes]]`. |

### `[[caddy.routes]]`

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `host` | string | **required** | Hostname (or `host:port`, e.g. `"localhost:8443"`). |
| `tls` | string | omitted | Optional TLS mode (e.g. `"internal"`). All routes sharing the same `host` must use the same `tls` value. |
| `path` | string | omitted | Optional path matcher (e.g. `"/v1/*"`). |
| `upstream` | string | omitted | Reverse-proxy target (e.g. `"api:3000"`). Mutually exclusive with `root`. |
| `root` | string | omitted | Static file root (e.g. `"/srv/static"`). Mutually exclusive with `upstream`. |

Every route must specify **either** `upstream` or `root`—never both, never neither. Combining `path` and `root` emits `handle <path> { root * ...; file_server }`, which preserves the path prefix in filesystem lookups (unlike `handle_path`).

## `[backup]` (`schema_version = "0.2.0"`)

Optional manifest-driven backup & restore configuration. Omitting `[backup]` or setting `enabled = false` renders zero backup files.

When enabled, `makeshack apply` renders three `# managed-by: makeshack` files:

- `~/.config/stack/backup.spec` — deterministic TSV manifest (`schema\t1`)
- `~/.config/systemd/user/stack-backup.service` — `Type=oneshot` unit invoking `%h/.local/bin/stack-backup.sh`
- `~/.config/systemd/user/stack-backup.timer` — systemd timer unit driven by `schedule`, `persistent`, and `randomized_delay`

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `enabled` | bool | `true` | Setting `false` renders zero backup files. |
| `remote` | string | `"backups"` | Matches `^[A-Za-z0-9][A-Za-z0-9._-]*$`, no `..`. |
| `include_rclone_conf` | bool | `true` | Controls whether `rclone.conf` is included in backups. |
| `schedule` | string | `"daily"` | Systemd `OnCalendar=`; single-line, non-empty, no `%`, no `\t`/`\r`/`\n`/`\0`. |
| `randomized_delay` | string | `"15m"` | Systemd `RandomizedDelaySec=`; same validation as `schedule`. |
| `persistent` | bool | `true` | Systemd `Persistent=`. |
| `exclude_volumes` | array of strings | `[]` | Each entry must match a declared `[volumes.<id>]`. |
| `paths` | array of strings | `[]` | Extra host paths (absolute or `%h/...`, no `..` segments, no `\`, no `\t`/`\r`/`\n`/`\0`). Normalized by collapsing trailing `/`, `//`, and `.` segments; unconditionally rejects `%h/.config/stack` and strict ancestors (`%h`, `%h/.config`, `/`). |
| `exclude_paths` | array of strings | `[]` | Excludes bind mounts from `%h/.config/stack/` auto-discovery or suppresses external-mount warnings (absolute or `%h/...` and non-empty after `%h/`, no `\`, no `..` segments, no `\t`/`\r`/`\n`/`\0`). |
| `databases` | map of tables | `{}` | Keyed by `<id>` (`^[A-Za-z0-9][A-Za-z0-9._-]*$`). See below. |
| `images` | map of tables | `{}` | Keyed by `<id>` (`^[A-Za-z0-9][A-Za-z0-9._-]*$`). See below. |
| `healthchecks` | array of tables | `[]` | See `[[backup.healthchecks]]`. |

### Auto-discovery & validation

- **Units:** all declared `.network`, `.volume`, and `.container` filenames (sorted).
- **Stack file:** `Caddyfile` when `[caddy]` is present.
- **`env_files`:** deduplicated and sorted across all `[services.*].env_files`. Must be absolute or `%h/...` with no `..` segments and no `\`.
- **Named volumes:** all `[volumes.*]` except `exclude_volumes` and volumes auto-excluded by Postgres hooks.
- **Bind mounts & backup paths:** host bind mounts under `%h/.config/stack/` (excluding `Caddyfile` and `exclude_paths`) must be valid backup paths (no `..` segments, no `\`) and are auto-included under `path`. Normalization collapses trailing `/`, repeated `//`, and `.` segments (e.g. `%h/./.config/stack/.`), and normalized-duplicate `paths` are deduplicated. Bind-mounting `%h/.config/stack` skips auto-discovery with a warning (already backed up via `files/stack/*`), while bind-mounting strict ancestors (`%h/.config`, `%h`, `/`) emits the external-bind-mount warning; adding the path to `exclude_paths` suppresses either warning. `[backup].paths` unconditionally rejects `%h/.config/stack` and strict ancestors (`%h`, `%h/.config`, `/`). External bind mounts not covered by `paths` or `exclude_paths` record a warning on `BackupIr`. `\` is rejected in all backup paths (`[backup].paths`, `[backup].exclude_paths`, `env_files`, `archive`, and auto-discovered bind mounts under `%h/.config/stack/`).
- **Local images:** `localhost/*` service images not covered by `[backup.images.*]` record a warning on `BackupIr`.
- **TSV safety:** `\t`, `\n`, `\r`, and `\0` are rejected in all `backup.spec` fields. Optional sentinel-bearing fields (`healthcheck.service`, `archive`) reject literal `"-"` because `"-"` encodes absence in `backup.spec`. Literal `"-"` remains allowed in `db_cmd_*` argv elements (e.g., `psql -f -`).

### `backup.spec` (`schema\t1`) record format

Generated at `~/.config/stack/backup.spec` (`0600`, prefixed with `# managed-by: makeshack`). Each non-comment line is tab-separated:

| Record tag | Columns (after tag) |
| :--- | :--- |
| `schema` | `1` |
| `remote` | `<remote>` |
| `include_rclone_conf` | `<true\|false>` |
| `schedule` | `<on_calendar>` |
| `randomized_delay` | `<duration>` |
| `persistent` | `<true\|false>` |
| `service` | `<svc_key>` `<container_name>` `<image>` |
| `caddy_image` | `<image>` |
| `volume` | `<vol_key>` `<vol_name>` |
| `exclude_volume` | `<vol_key>` `<reason>` (`explicit` or `database:<db_id>`) |
| `env_file` | `<path>` |
| `stack_file` | `<filename>` (`Caddyfile`) |
| `path` | `<normalized_path>` |
| `unit` | `<filename>` (`.network`, `.volume`, `.container`) |
| `image_local` | `<img_key>` `<svc_key>` `<image>` `<file\|save\|skip>` `<archive_or_->` |
| `db_postgres` | `<db_id>` `<container_name>` `<user>` `<database>` `<password_env>` `<ready_timeout_secs>` |
| `db_cmd_meta` | `<db_id>` `<container_name>` `<ready_timeout_secs>` |
| `db_cmd_dump` | `<db_id>` `<argv_element>` (one row per arg) |
| `db_cmd_restore` | `<db_id>` `<argv_element>` (one row per arg) |
| `db_cmd_ready` | `<db_id>` `<argv_element>` (one row per arg; optional) |
| `healthcheck` | `<url>` `<insecure>` `<expect_status>` `<timeout_secs>` `<service_or_->` |

### `[backup.databases.<id>]`

Tagged by `kind` (`"postgres"` or `"command"`; `"sqlite"` is deferred to `v0.2.1` and rejected cleanly).

- **`kind = "postgres"`:**
  - `service` (required): declared service key.
  - `user` (optional): inferred from `[services.<svc>].env.POSTGRES_USER` if omitted; must match `^[A-Za-z0-9][A-Za-z0-9._-]*$` (no `..`).
  - `database` (optional): inferred from `[services.<svc>].env.POSTGRES_DB` if omitted; must match `^[A-Za-z0-9][A-Za-z0-9._-]*$` (no `..`).
  - `password_env` (default `"POSTGRES_PASSWORD"`): matches `^[A-Za-z_][A-Za-z0-9_]*$`.
  - `ready_timeout_secs` (default `30`): must be `>= 1`.
  - `env_files` are intentionally not inspected — if `user` or `database` is missing from both `[backup.databases.<id>]` and inline `[services.<svc>].env`, parsing fails with an explicit error.
  - Any named volume mounted on `service` at `/var/lib/postgresql` or `/var/lib/postgresql/data` is auto-excluded with reason `database:<id>`.
- **`kind = "command"`:**
  - `service` (required): declared service key.
  - `dump_cmd` (required): non-empty argv array.
  - `restore_cmd` (required): non-empty argv array.
  - `ready_cmd` (optional): non-empty argv array when set.
  - `ready_timeout_secs` (default `30`): must be `>= 1`.

### `[backup.images.<id>]`

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `service` | string | **required** | Declared service key. At most one `[backup.images.*]` entry is allowed per service. |
| `strategy` | string | inferred | `"file"`, `"save"`, or `"skip"`. Inferred as `"file"` when `archive` is set; otherwise required. |
| `archive` | string | omitted | Required for `"file"`, forbidden for `"save"`/`"skip"`. Absolute or `%h/...`, no `..` segments, no `\`. |

> **`strategy = "skip"` behavior:** Records `none` in `meta/images.tsv` and causes `stack-restore.sh` to run `podman pull <expected_tag>` (with a warning). On a blank host, this fails for `localhost/*` images unless they are pre-loaded before running restore.
>
> **Restore destination:** `strategy = "file"` restores the decrypted `.oci.tar` to its configured `archive` path (refusing non-empty files or symlinks without `--force`). `strategy = "save"` restores to `~/.local/share/stack/images/<service_key>.oci.tar` (checked for writability, replaced via `mv -f` even without `--force`).

### `[[backup.healthchecks]]`

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `url` | string | **required** | Must start with `http://` or `https://`; no whitespace or control characters. |
| `insecure` | bool | `false` | Allows self-signed TLS certs when checking. |
| `expect_status` | integer | `200` | Must be in `100..=599`. |
| `timeout_secs` | integer | `30` | Must be `>= 1`. |
| `service` | string | omitted | Declared service key or `"caddy"` when `[caddy]` exists (literal `"-"` rejected). When set, restore prints a `journalctl` hint if this HTTP check fails while containers still appear `running`. |

## Example manifests

Multiple apps and static sites live in a single `makeshack.toml` per node, with per-app `[networks.<name>]` entries bridged only by `[caddy]`.

- [`examples/makeshack.static-site.toml`](../examples/makeshack.static-site.toml) — Caddy-only static site with internal TLS
- [`examples/makeshack.generalized.toml`](../examples/makeshack.generalized.toml) — PostgreSQL + API + Caddy reverse proxy
- [`examples/makeshack.multi-app.toml`](../examples/makeshack.multi-app.toml) — single Caddy bridging isolated `blog` and `api` networks plus static site
- [`examples/makeshack.backup-static-site.toml`](../examples/makeshack.backup-static-site.toml) — opt-in `v0.2.0` backup manifest for a static site
- [`examples/makeshack.backup-app-db.toml`](../examples/makeshack.backup-app-db.toml) — opt-in `v0.2.0` backup manifest for PostgreSQL + API + Caddy
- [`examples/makeshack.backup-multi-app.toml`](../examples/makeshack.backup-multi-app.toml) — opt-in `v0.2.0` backup manifest with `postgres` + `command` hooks, OCI strategies, and custom paths
- [`makeshack.toml`](../makeshack.toml) — legacy Rails + PostgreSQL + Caddy demo reference (from `v0.1.0`; updated to `schema_version = "0.1.1"`)
