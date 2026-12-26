# Rails Demo

Legacy reference Rails + PostgreSQL + Caddy demo app used with the root [`makeshack.toml`](../../makeshack.toml) manifest and the demo backup/restore templates (`scripts/stack-backup.sh`, `scripts/stack-restore.sh`).

## 1. Build the local OCI image

From the repository root:

```bash
podman build -t localhost/demo-rails:local examples/rails-demo
```

## 2. Export the OCI archive (optional, for backup/restore drills)

The demo `stack-backup.sh` template reads `~/.local/share/stack/images/demo-rails.oci.tar` so it can upload a content-addressed archive to your backup bucket:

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
