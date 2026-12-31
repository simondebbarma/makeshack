# Updating

Makeshack, its backup scripts and your apps are updated separately. Updating one doesn't change the others, and nothing updates itself.

If you use backups, make one first with `makeshack backup`.

---

## 1. Update the CLI

Run the installer again. It replaces `~/.local/bin/makeshack`:

```bash
curl -fsSL https://raw.githubusercontent.com/simondebbarma/makeshack/main/scripts/install.sh | bash
makeshack --version
```

Then write the units again, since a new version can generate them differently:

```bash
makeshack apply --dry-run              # Lists the files that would change
makeshack apply
```

`apply` never restarts containers. Changed units take effect at the next restart, for example `systemctl --user restart app.service`.

---

## 2. Update the backup scripts

The CLI doesn't update `stack-backup.sh` and `stack-restore.sh` in `~/.local/bin`. Run `setup-backup.sh` from the new release:

```bash
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/setup-backup.sh
curl -fsSLO https://github.com/simondebbarma/makeshack/releases/latest/download/SHA256SUMS.txt
sha256sum --ignore-missing -c SHA256SUMS.txt
less setup-backup.sh
bash setup-backup.sh
```

Answer **no** (the default) when it asks to overwrite the existing `backup.pub`, `rclone.conf` and `backup.env`. Then make sure that backups still work:

```bash
makeshack check
makeshack backup
```

---

## 3. Update an app

1. Change the tag of `image` in `makeshack.toml`, for example from `ghcr.io/acme/app:1.4` to `ghcr.io/acme/app:1.5`.
2. Download the image first, so the app is only down for the restart:

   ```bash
   podman pull ghcr.io/acme/app:1.5
   makeshack apply
   systemctl --user restart app.service
   makeshack status
   ```

- **Tags that move, such as `latest`:** `makeshack.toml` stays the same, so run only `podman pull` and the restart. A restart alone keeps using the image that is already on the server.
- **Going back:** set the old tag again and repeat the steps. If the new version changed its data, you also need the backup from before the update.
- **Postgres major versions,** such as 17 to 18: a new major version can't read the old data files, so changing the tag isn't enough. Follow the [PostgreSQL upgrade guide](https://www.postgresql.org/docs/current/upgrading.html).

---

## Notes for each version

### From `v0.2.1` or older to `v0.2.2`

- **Run `setup-backup.sh` again** (step 2). Most backup and restore fixes are in the scripts.
- **Dollar signs:** `$` in `env`, `exec`, `podman_args` and `healthcheck.cmd` now reaches the container unchanged. If you wrote `$$` to get one `$`, change it back before you run `apply`. systemd no longer fills in `$NAME` and `${NAME}` there.
- **More than one database on a Postgres server:** each one now needs its own `[backup.databases.<id>]` entry. The backup stops and names any that is missing, where it used to leave them out silently.
- **`stack-restore.sh --force`** now stops the apps and replaces each volume completely. Files that aren't in the backup are deleted.
