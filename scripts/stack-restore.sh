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
IMAGE_KEY="$({ grep '^image_key=' "$WORK/manifest.txt" || true; } | head -n1 | cut -d= -f2-)"
IMAGE_SHA256="$({ grep '^image_sha256=' "$WORK/manifest.txt" || true; } | head -n1 | cut -d= -f2-)"
POSTGRES_IMAGE_PIN="$({ grep '^postgres_image=' "$WORK/manifest.txt" || true; } | head -n1 | cut -d= -f2-)"
CADDY_IMAGE_PIN="$({ grep '^caddy_image=' "$WORK/manifest.txt" || true; } | head -n1 | cut -d= -f2-)"

test -n "$IMAGE_KEY" || { echo "Missing image_key in manifest.txt" >&2; exit 1; }
test -n "$IMAGE_SHA256" || { echo "Missing image_sha256 in manifest.txt" >&2; exit 1; }
if [[ ! "$IMAGE_KEY" =~ ^images/[A-Za-z0-9._-]+-[0-9a-f]{64}\.oci\.tar\.age$ ]]; then
  echo "Invalid image_key in manifest.txt: $IMAGE_KEY" >&2
  exit 1
fi
if [[ ! "$IMAGE_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  echo "Invalid image_sha256 in manifest.txt: $IMAGE_SHA256" >&2
  exit 1
fi

if [ -n "$RCLONE_CONF_ARG" ]; then
  RCLONE_CONF="$RCLONE_CONF_ARG"
else
  RCLONE_CONF="$HOME/.config/stack/rclone.conf"
fi
test -f "$RCLONE_CONF" || { echo "Missing rclone config: $RCLONE_CONF" >&2; exit 1; }

load_backup_bucket() {
  local env_file="$1"
  local line count=0 val=""

  test -f "$env_file" || { echo "Missing $env_file" >&2; exit 1; }
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:space:]]*$ || "$line" =~ ^[[:space:]]*# ]]; then
      continue
    fi
    if [[ "$line" =~ ^BACKUP_BUCKET=([A-Za-z0-9._-]+)$ ]]; then
      count=$((count + 1))
      val="${BASH_REMATCH[1]}"
    else
      echo "Invalid line in $env_file: $line" >&2
      exit 1
    fi
  done < "$env_file"

  if (( count == 0 )); then
    echo "BACKUP_BUCKET is not set in $env_file" >&2
    exit 1
  fi
  if (( count > 1 )); then
    echo "Multiple BACKUP_BUCKET entries in $env_file" >&2
    exit 1
  fi
  BACKUP_BUCKET="$val"
}

load_backup_bucket "$HOME/.config/stack/backup.env"

pull_and_tag_image() {
  local label="$1"
  local pinned_ref="$2"
  local expected_tag="$3"

  if [ -n "$pinned_ref" ]; then
    if [[ ! "$pinned_ref" =~ ^[A-Za-z0-9._/-]+@sha256:[0-9a-f]{64}$ ]]; then
      echo "Invalid ${label} digest in manifest.txt: ${pinned_ref}" >&2
      exit 1
    fi
    podman pull "$pinned_ref"
    podman tag "$pinned_ref" "$expected_tag"
  else
    podman pull "$expected_tag"
  fi
}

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
pull_and_tag_image "postgres_image" "$POSTGRES_IMAGE_PIN" "docker.io/library/postgres:17-alpine"
pull_and_tag_image "caddy_image" "$CADDY_IMAGE_PIN" "docker.io/library/caddy:2-alpine"

echo "[5/6] Restoring PostgreSQL database and Active Storage volume..."
systemctl --user daemon-reload
systemctl --user restart storage-volume.service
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
