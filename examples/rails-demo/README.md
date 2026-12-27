# Rails Demo

Legacy reference Rails + PostgreSQL + Caddy demo app used with the root [`makeshack.toml`](../../makeshack.toml) manifest (`schema_version = "0.1.1"`). In `v0.2.0`, `scripts/stack-backup.sh` and `scripts/stack-restore.sh` are generic manifest-driven runners driven by `~/.config/stack/backup.spec`—backing up this demo with `v0.2.0` requires adding a `[backup]` section (and running `makeshack apply`), or using the pinned `v0.1.10` backup/restore scripts.

## 1. Build the local OCI image

From the repository root:

```bash
podman build -t localhost/demo-rails:local examples/rails-demo
```

## 2. Export the OCI archive (optional, for backup/restore drills)

The generic `v0.2.0` `stack-backup.sh` runner does not read `~/.local/share/stack/images/demo-rails.oci.tar` automatically; if you add a `[backup]` section for this demo, point `[backup.images.rails]` (`strategy = "file"`) at `%h/.local/share/stack/images/demo-rails.oci.tar`:

```bash
mkdir -p ~/.local/share/stack/images
podman save -o ~/.local/share/stack/images/demo-rails.oci.tar localhost/demo-rails:local
```

## 3. Create runtime env files

Copy the example files into `~/.config/stack/`, replace every placeholder value, and restrict permissions to `0600`:

```bash
mkdir -p ~/.config/stack
cp examples/rails-demo/postgres.env.example ~/.config/stack/postgres.env
cp examples/rails-demo/rails.env.example ~/.config/stack/rails.env
chmod 600 ~/.config/stack/postgres.env ~/.config/stack/rails.env
```

Generate a random secret for `SECRET_KEY_BASE` (for example, `openssl rand -hex 64`) and make sure the password in `DATABASE_URL` matches `POSTGRES_PASSWORD` in `postgres.env`. Never commit real `.env` files.

## 4. Apply and start

From the repository root:

```bash
makeshack apply
systemctl --user start postgres.service rails.service caddy.service
curl -kfsS https://localhost:8443/up
```
