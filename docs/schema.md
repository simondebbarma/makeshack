# `makeshack.toml` Schema Reference

Accepts `schema_version = "0.2.0"` (recommended with `[backup]`), `"0.1.1"`, `"1"`, or omitted. All tables use strict parsing (`deny_unknown_fields`), so typos and legacy v0.1 keys fail immediately with line and field errors.

**Jump to:** [Validation & escaping](#validation--escaping-rules) · [`[networks]`](#networksname) · [`[volumes]`](#volumesname) · [`[services]`](#servicesname) · [`[caddy]`](#caddy) · [`[backup]`](#backup-schema_version--020) · [Examples](#example-manifests)

---

## Validation & escaping rules

| Area | Rule |
| :--- | :--- |
| **Control characters** | String fields reject `\n`, `\r`, and `\0`. |
| **Unit keys & names** | `[networks.<name>]`, `[volumes.<name>]`, `[services.<name>]`, `name`, and `container_name` must match `^[A-Za-z0-9][A-Za-z0-9._-]*$` (no `..`). Duplicate `NetworkName` / `VolumeName` values are rejected. |
| **Caddy route tokens** | `host`, `path`, `upstream`, and `root` reject `{`, `}`, and whitespace. `tls` rejects `{`, `}`, and control chars. Duplicate `path` entries or multiple pathless routes for one `host` are rejected. |
| **Systemd escaping** | `%` becomes `%%` in `description`, `exec`, `podman_args`, `healthcheck.cmd`, and `env` keys/values, and `$` becomes `$$` in all of them except `description`. So what you write reaches Podman unchanged: `pa$$word` stays `pa$$word`, and only a shell in the container expands `$NAME`. (Up to `v0.2.1`, `$` was not escaped: if you doubled it yourself, undo that.) `env` entries with whitespace, `"`, `'`, or `\` are quoted (with `\` and `"` escaped). |

---

## Top-level structure

```toml
schema_version = "0.1.1" # Use "0.2.0" when adding [backup]

[networks.app]
[volumes.dbdata]

[services.db]
image = "docker.io/library/postgres:17-alpine"

[caddy]
image = "docker.io/library/caddy:2-alpine"
```

Keyed tables (`networks`, `volumes`, `services`, inline `env`) are stored in `BTreeMap`s for byte-for-byte determinism across runs and architectures.

---

## `[networks.<name>]`

Generates `<name>.network` in `~/.config/containers/systemd/`.

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `name` | string | `<name>` | Underlying Podman network name. |
| `driver` | string | omitted | Optional Podman network driver. |
| `internal` | bool | `false` | Restricts external network access. |

---

## `[volumes.<name>]`

Generates `<name>.volume` in `~/.config/containers/systemd/`.

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `name` | string | `<name>` | Underlying Podman volume name. |

---

## `[services.<name>]`

Generates `<name>.container` in `~/.config/containers/systemd/`, with `TimeoutStartSec=900`: the first start also downloads the image, which can take longer than systemd's usual 90 seconds.

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `image` | string | **required** | Container image ref (e.g. `docker.io/library/postgres:17-alpine` or `localhost/app:local`). |
| `container_name` | string | `<name>` | Must be unique; cannot be `"caddy"` when top-level `[caddy]` exists. |
| `description` | string | `"Makeshack <name>"` | Systemd `[Unit] Description=`. |
| `network` | string | omitted | Single mode (`"host"`) or declared network. Mutually exclusive with `networks`. |
| `networks` | string[] | `[]` | Each entry must match a declared `[networks.<id>]`. |
| `ports` | string[] | `[]` | Published specs (e.g. `"127.0.0.1:3000:3000"`). Disallowed with `network = "host"`. |
| `volumes` | string[] | `[]` | `<source>:<dest>[:opts]`. Named sources must be declared; path mounts start with `/` or `%` (relative `.`-prefixed paths rejected). |
| `env` | map | `{}` | Inline env vars (keys cannot contain `=`). Sorted deterministically. |
| `env_files` | string[] | `[]` | Secret/config env file paths (e.g. `"%h/.config/stack/db.env"`). |
| `depends_on` | array | `[]` | Service name string or `{ service = "db", required = true/false }`. Self-deps, undeclared targets, and cycles rejected. |
| `healthcheck` | table | omitted | See below. |
| `restart` | string | `"always"` | Systemd `Restart=` policy. |
| `restart_sec` | integer | omitted | Systemd `RestartSec=`. |
| `exec` | string | omitted | Overrides container command (`Exec=`). |
| `user` | string | omitted | Container user (e.g. `"1000:1000"`). |
| `user_ns` | string | omitted | User namespace mode (e.g. `"keep-id"`). |
| `devices` | string[] | `[]` | Optional device mappings. |
| `podman_args` | string | omitted | Extra raw Podman arguments. |

### `[services.<name>.healthcheck]`

| Field | Type | Default |
| :--- | :--- | :--- |
| `cmd` | string | **required** |
| `interval` | string | omitted |
| `retries` | integer | omitted |
| `start_period` | string | omitted |
| `timeout` | string | omitted |

---

## `[caddy]`

Generates `caddy.container` and `~/.config/stack/Caddyfile` with `admin off` enforced. Cannot coexist with `[services.caddy]`.

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `image` | string | **required** | Caddy image (e.g. `docker.io/library/caddy:2-alpine`). |
| `networks` | string[] | `[]` | Each entry must match a declared `[networks.<id>]`. |
| `ports` | string[] | `[]` | Published specs (e.g. `["80:80", "443:443"]` or `["8443:8443"]`). |
| `volume` | string | omitted | Declared volume for Caddy data/certs. |
| `volumes` | string[] | `[]` | Additional `<source>:<dest>[:opts]` mounts (e.g. static root). |
| `after` | string[] | inferred | Ordering units; inferred from `upstream` hosts matching service keys or `container_name` when omitted. |
| `disable_redirects` | bool | `false` | Disables automatic HTTP-to-HTTPS redirects. |
| `routes` | table[] | `[]` | See `[[caddy.routes]]`. |

### `[[caddy.routes]]`

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `host` | string | **required** | Hostname or `host:port` (e.g. `"localhost:8443"`). |
| `tls` | string | omitted | Optional TLS mode (e.g. `"internal"`). Routes sharing a `host` must share the same `tls`. |
| `path` | string | omitted | Optional path matcher (e.g. `"/v1/*"`). |
| `upstream` | string | omitted | Reverse-proxy target (e.g. `"api:3000"`). Mutually exclusive with `root`. |
| `root` | string | omitted | Static root (e.g. `"/srv/static"`). Mutually exclusive with `upstream`. |

Every route must set **either** `upstream` or `root`. Combining `path` and `root` emits `handle <path> { root * ...; file_server }`, preserving the path prefix (unlike `handle_path`).

---

## `[backup]` (`schema_version = "0.2.0"`)

Optional manifest-driven backup & restore config. Omitting `[backup]` or setting `enabled = false` renders zero backup files. When enabled, `makeshack apply` renders:

- `~/.config/stack/backup.spec` — deterministic TSV manifest (`schema\t1`)
- `~/.config/systemd/user/stack-backup.service` — `Type=oneshot` unit invoking `%h/.local/bin/stack-backup.sh`
- `~/.config/systemd/user/stack-backup.timer` — timer driven by `schedule`, `persistent`, and `randomized_delay`

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `enabled` | bool | `true` | `false` renders zero backup files. |
| `remote` | string | `"backups"` | Matches `^[A-Za-z0-9][A-Za-z0-9._-]*$`, no `..`. |
| `include_rclone_conf` | bool | `true` | Embeds `rclone.conf` in backups. |
| `schedule` | string | `"daily"` | Systemd `OnCalendar=` (single-line, non-empty, no `%`, `\t`, `\r`, `\n`, `\0`). |
| `randomized_delay` | string | `"15m"` | Systemd `RandomizedDelaySec=` (same rules as `schedule`). |
| `persistent` | bool | `true` | Systemd `Persistent=`. |
| `exclude_volumes` | string[] | `[]` | Each entry must match a declared `[volumes.<id>]`. |
| `paths` | string[] | `[]` | Extra host paths (absolute or `%h/...`, no `..` or `\`). Rejects `%h/.config/stack` and strict ancestors (`%h`, `%h/.config`, `/`). |
| `exclude_paths` | string[] | `[]` | Excludes `%h/.config/stack/` bind mounts from auto-discovery or suppresses external-mount warnings (absolute or non-empty `%h/...`, no `..` or `\`). |
| `databases` | map | `{}` | Keyed by `<id>` (`^[A-Za-z0-9][A-Za-z0-9._-]*$`). |
| `images` | map | `{}` | Keyed by `<id>` (`^[A-Za-z0-9][A-Za-z0-9._-]*$`). |
| `healthchecks` | table[] | `[]` | See `[[backup.healthchecks]]`. |

### Auto-discovery & validation

| Item | Behavior |
| :--- | :--- |
| **Units & stack file** | All declared `.network`, `.volume`, `.container` files (sorted), plus `Caddyfile` when `[caddy]` exists. |
| **`env_files`** | Deduplicated and sorted across services; must be absolute or `%h/...` with no `..` or `\`. |
| **Named volumes** | All `[volumes.*]` except `exclude_volumes` and volumes auto-excluded by Postgres hooks. |
| **Bind mounts & paths** | Paths under `%h/.config/stack/` (excluding `Caddyfile` and `exclude_paths`) are auto-included and normalized (collapses trailing `/`, `//`, `.`; deduplicates). Mounting `%h/.config/stack` skips auto-discovery with a warning; strict ancestors (`%h/.config`, `%h`, `/`) and uncovered external mounts warn (suppressed via `exclude_paths`). `[backup].paths` rejects `%h/.config/stack` and strict ancestors unconditionally. `\` is rejected in all backup paths. |
| **Local images** | `localhost/*` images without a `[backup.images.*]` entry emit a warning on `BackupIr`. |
| **TSV safety** | Rejects `\t`, `\n`, `\r`, `\0` in all `backup.spec` fields. Optional sentinel fields (`healthcheck.service`, `archive`) reject literal `"-"` (allowed in `db_cmd_*` argv, e.g. `psql -f -`). |

<details>
<summary><code>backup.spec</code> (<code>schema\t1</code>) TSV record format</summary>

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
| `db_cmd_dump` | `<db_id>` `<argv_element>` *(one row per arg)* |
| `db_cmd_restore` | `<db_id>` `<argv_element>` *(one row per arg)* |
| `db_cmd_ready` | `<db_id>` `<argv_element>` *(one row per arg; optional)* |
| `healthcheck` | `<url>` `<insecure>` `<expect_status>` `<timeout_secs>` `<service_or_->` |

</details>

### `[backup.databases.<id>]`

Tagged by `kind` (`"postgres"` or `"command"`; `"sqlite"` is [not supported yet](https://github.com/simondebbarma/makeshack/issues/41) and rejected).

| Kind | Fields & rules |
| :--- | :--- |
| **`postgres`** | `service` (**required**); `user` / `database` (inferred from inline `[services.<svc>].env.POSTGRES_USER` / `POSTGRES_DB` if omitted; `env_files` are **not** inspected; must match unit-name pattern); `password_env` (default `"POSTGRES_PASSWORD"`, matches `^[A-Za-z_][A-Za-z0-9_]*$`); `ready_timeout_secs` (default `30`, `>= 1`). Auto-excludes named volumes mounted at `/var/lib/postgresql` or `/var/lib/postgresql/data` with reason `database:<id>`. Every database on the server needs its own entry, or the backup stops. |
| **`command`** | `service` (**required**); `dump_cmd` (**required**, non-empty argv); `restore_cmd` (**required**, non-empty argv); `ready_cmd` (optional non-empty argv); `ready_timeout_secs` (default `30`, `>= 1`). |

### `[backup.images.<id>]`

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `service` | string | **required** | Declared service key (max one entry per service). |
| `strategy` | string | inferred | `"file"`, `"save"`, or `"skip"`. Inferred as `"file"` when `archive` is set; otherwise required. |
| `archive` | string | omitted | Required for `"file"`, forbidden for `"save"`/`"skip"`. Absolute or `%h/...`, no `..` or `\`. |

| Strategy | Restore behavior |
| :--- | :--- |
| **`file`** | Restores decrypted `.oci.tar` to configured `archive` path (refuses non-empty files or symlinks without `--force`). |
| **`save`** | Restores to `~/.local/share/stack/images/<service_key>.oci.tar` (writability checked; replaced via `mv -f` even without `--force`). |
| **`skip`** | Records `none` in `meta/images.tsv` and runs `podman pull <expected_tag>` with a warning (fails on blank hosts for `localhost/*` unless pre-loaded). |

### `[[backup.healthchecks]]`

| Field | Type | Default | Notes |
| :--- | :--- | :--- | :--- |
| `url` | string | **required** | Starts with `http://` or `https://`; no whitespace or control chars. |
| `insecure` | bool | `false` | Allows self-signed TLS certs. |
| `expect_status` | integer | `200` | Must be in `100..=599`. |
| `timeout_secs` | integer | `30` | Must be `>= 1`. |
| `service` | string | omitted | Declared service key or `"caddy"` (literal `"-"` rejected). Adds a `journalctl` hint if the HTTP check fails while containers appear `running`. |

---

## Example manifests

- [`makeshack.static-site.toml`](../examples/makeshack.static-site.toml) — Caddy-only static site with internal TLS
- [`makeshack.generalized.toml`](../examples/makeshack.generalized.toml) — PostgreSQL + API + Caddy reverse proxy
- [`makeshack.multi-app.toml`](../examples/makeshack.multi-app.toml) — isolated `blog` and `api` networks + static site
- [`makeshack.backup-static-site.toml`](../examples/makeshack.backup-static-site.toml) — opt-in `v0.2.0` backup manifest (static site)
- [`makeshack.backup-app-db.toml`](../examples/makeshack.backup-app-db.toml) — opt-in `v0.2.0` backup manifest (PostgreSQL + API + Caddy)
- [`makeshack.backup-multi-app.toml`](../examples/makeshack.backup-multi-app.toml) — opt-in `v0.2.0` backup manifest (`postgres` + `command` hooks, OCI strategies, custom paths)
- [`makeshack.toml`](../makeshack.toml) — legacy Rails + PostgreSQL + Caddy demo reference (`schema_version = "0.1.1"`)
