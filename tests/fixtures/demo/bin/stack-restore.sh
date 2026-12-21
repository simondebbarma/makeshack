#!/usr/bin/env bash
set -euo pipefail
umask 077

if [ "$#" -ne 2 ]; then
  echo "Usage: $0 <backup.tar.age> <age-private-key-file>" >&2
  exit 1
fi

ARCHIVE="$1"
KEY_FILE="$2"

test -f "$ARCHIVE" || { echo "Missing archive: $ARCHIVE" >&2; exit 1; }
test -f "$KEY_FILE" || { echo "Missing key file: $KEY_FILE" >&2; exit 1; }

mkdir -p "$HOME/.cache"
WORK="$(mktemp -d "$HOME/.cache/stack-restore.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

echo "[1/6] Decrypting and extracting backup..."
age -d -i "$KEY_FILE" "$ARCHIVE" | tar -C "$WORK" -xf -

echo "[2/6] Verifying checksums..."
(cd "$WORK" && grep -E '^[0-9a-f]{64}  ' manifest.txt | sha256sum -c -)

echo "[3/6] Restoring Quadlets, stack configs, secrets, and backup timer..."
mkdir -p "$HOME/.config/containers/systemd" \
         "$HOME/.config/stack" \
         "$HOME/.config/systemd/user" \
         "$HOME/.local/bin" \
         "$HOME/.local/share/stack/images"

cp "$WORK/config/containers/systemd/"* "$HOME/.config/containers/systemd/"
cp "$WORK/config/stack/"* "$HOME/.config/stack/"
chmod 600 "$HOME/.config/stack/"*.env "$HOME/.config/stack/rclone.conf"
cp "$WORK/bin/stack-backup.sh" "$HOME/.local/bin/"
chmod 700 "$HOME/.local/bin/stack-backup.sh"
if [ -d "$WORK/config/systemd/user" ] && [ -n "$(ls -A "$WORK/config/systemd/user")" ]; then
  cp "$WORK/config/systemd/user/"* "$HOME/.config/systemd/user/"
fi

echo "[4/6] Loading app OCI image and pulling base images..."
cp "$WORK/images/demo-rails.oci.tar" "$HOME/.local/share/stack/images/"
podman load -i "$HOME/.local/share/stack/images/demo-rails.oci.tar"
podman pull docker.io/library/postgres:17-alpine docker.io/library/caddy:2-alpine

echo "[5/6] Restoring PostgreSQL database and Active Storage volume..."
systemctl --user daemon-reload
systemctl --user start storage-volume.service
podman volume import storage "$WORK/storage.tar"

systemctl --user start postgres.service
for _ in $(seq 1 30); do
  if podman exec postgres pg_isready -U app -d app_production >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
podman exec postgres pg_isready -U app -d app_production >/dev/null

gunzip -c "$WORK/db.sql.gz" \
  | podman exec -i postgres psql -v ON_ERROR_STOP=1 -U app -d app_production >/dev/null

echo "[6/6] Starting Rails, Caddy, and backup timer..."
systemctl --user start rails.service caddy.service
if [ -f "$HOME/.config/systemd/user/stack-backup.timer" ]; then
  systemctl --user enable --now stack-backup.timer
fi

echo "Restore complete. Check health with: curl -k -i https://localhost:8443/up"
