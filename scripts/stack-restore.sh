#!/usr/bin/env bash
# =============================================================================
# stack-restore.sh — Makeshack Demo / Reference Clean-Room Restore Script
#
# Demo/reference template hardcoded to the default demo stack:
#   - containers: postgres, rails, caddy
#   - database:   app_production (user: app)
#   - volume:     storage
#   - OCI tar:    ~/.local/share/stack/images/demo-rails.oci.tar
#
# Customize those names before restoring a non-demo stack.
# =============================================================================

set -euo pipefail
umask 077

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
  echo "Usage: $0 <backup.tar.age> <age-private-key-file> [rclone-conf]" >&2
  exit 1
fi

ARCHIVE="$1"
KEY_FILE="$2"
RCLONE_CONF_ARG="${3:-}"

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

shopt -s nullglob
USER_UNITS=("$WORK/config/systemd/user/"*)
shopt -u nullglob
if [ "${#USER_UNITS[@]}" -gt 0 ]; then
  cp "${USER_UNITS[@]}" "$HOME/.config/systemd/user/"
fi

echo "[4/6] Fetching, verifying, and loading pinned app OCI image..."
IMAGE_KEY="$(grep '^image_key=' "$WORK/manifest.txt" | cut -d= -f2-)"
IMAGE_SHA256="$(grep '^image_sha256=' "$WORK/manifest.txt" | cut -d= -f2-)"
test -n "$IMAGE_KEY" || { echo "Missing image_key in manifest.txt" >&2; exit 1; }
test -n "$IMAGE_SHA256" || { echo "Missing image_sha256 in manifest.txt" >&2; exit 1; }

if [ -n "$RCLONE_CONF_ARG" ]; then
  RCLONE_CONF="$RCLONE_CONF_ARG"
elif [ -f /tmp/rclone.conf ]; then
  RCLONE_CONF="/tmp/rclone.conf"
else
  RCLONE_CONF="$HOME/.config/stack/rclone.conf"
fi
test -f "$RCLONE_CONF" || { echo "Missing rclone config: $RCLONE_CONF" >&2; exit 1; }

# shellcheck source=/dev/null
source "$HOME/.config/stack/backup.env"
: "${BACKUP_BUCKET:?BACKUP_BUCKET is not set in $HOME/.config/stack/backup.env}"

IMAGE_ARCHIVE="$WORK/image.oci.tar.age"
IMAGE_STAGED="$WORK/demo-rails.oci.tar"
IMAGE_TAR="$HOME/.local/share/stack/images/demo-rails.oci.tar"
rclone --config "$RCLONE_CONF" copyto \
  "backups:${BACKUP_BUCKET}/${IMAGE_KEY}" \
  "$IMAGE_ARCHIVE"
age -d -i "$KEY_FILE" "$IMAGE_ARCHIVE" > "$IMAGE_STAGED"
echo "${IMAGE_SHA256}  ${IMAGE_STAGED}" | sha256sum -c -
mv -f "$IMAGE_STAGED" "$IMAGE_TAR"
podman load -i "$IMAGE_TAR"
podman pull docker.io/library/postgres:17-alpine docker.io/library/caddy:2-alpine

echo "[5/6] Restoring PostgreSQL database and Active Storage volume..."
systemctl --user daemon-reload
systemctl --user start storage-volume.service
gzip -dc "$WORK/storage.tar.gz" | podman volume import storage -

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
