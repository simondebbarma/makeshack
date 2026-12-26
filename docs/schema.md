# `makeshack.toml` Schema Reference

Makeshack uses `schema_version = "0.1.1"` (`"1"` is also accepted, and omitting it is allowed). All tables use strict parsing (`deny_unknown_fields`), so typos and legacy v0.1 keys fail immediately with line and field errors.

String fields cannot contain newlines (`\n`, `\r`) or NUL bytes (`\0`).

### Validation & escaping rules

- **Unit keys and names:** `[networks.<name>]`, `[volumes.<name>]`, and `[services.<name>]` keys—plus `name` and `container_name`—must match `^[A-Za-z0-9][A-Za-z0-9._-]*$` and cannot contain `..`. Duplicate `NetworkName` and `VolumeName` values are rejected.
- **Caddy route tokens:** `[[caddy.routes]]` fields `host`, `path`, `upstream`, and `root` cannot contain `{`, `}`, or whitespace. `tls` cannot contain `{`, `}`, or control characters. Duplicate `path` entries or multiple pathless routes for the same `host` are rejected.
- **Systemd escaping:** `%` is escaped to `%%` in `description`, `exec`, `podman_args`, `healthcheck.cmd`, and `env` keys/values. `env` entries containing whitespace, `"`, `'`, or `\` are quoted (with `\` and `"` escaped).

## Top-level structure

```toml
schema_version = "0.1.1"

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

## Example manifests

Multiple apps and static sites live in a single `makeshack.toml` per node, with per-app `[networks.<name>]` entries bridged only by `[caddy]`.

- [`examples/makeshack.static-site.toml`](../examples/makeshack.static-site.toml) — Caddy-only static site with internal TLS
- [`examples/makeshack.generalized.toml`](../examples/makeshack.generalized.toml) — PostgreSQL + API + Caddy reverse proxy
- [`examples/makeshack.multi-app.toml`](../examples/makeshack.multi-app.toml) — single Caddy bridging isolated `blog` and `api` networks plus static site
- [`makeshack.toml`](../makeshack.toml) — legacy Rails + PostgreSQL + Caddy demo reference (from `v0.1.0`; updated to `schema_version = "0.1.1"`)
