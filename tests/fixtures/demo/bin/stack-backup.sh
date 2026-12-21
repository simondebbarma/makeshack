#!/usr/bin/env bash
set -euo pipefail
umask 077

STACK_CFG="$HOME/.config/stack"
QUADLET_DIR="$HOME/.config/containers/systemd"
USER_SYSTEMD_DIR="$HOME/.config/systemd/user"
OCI_DIR="$HOME/.local/share/stack"
OCI_REL="images/demo-rails.oci.tar"
PUBKEY="$STACK_CFG/backup.pub"
RCLONE_CONF="$STACK_CFG/rclone.conf"

source "$STACK_CFG/backup.env"
: "${BACKUP_BUCKET:?BACKUP_BUCKET is not set in $STACK_CFG/backup.env}"

test -f "$PUBKEY" || { echo "Missing $PUBKEY" >&2; exit 1; }
test -f "$RCLONE_CONF" || { echo "Missing $RCLONE_CONF" >&2; exit 1; }
test -f "$OCI_DIR/$OCI_REL" || { echo "Missing $OCI_DIR/$OCI_REL" >&2; exit 1; }

mkdir -p "$HOME/.cache"
STAGE="$(mktemp -d "$HOME/.cache/stack-backup.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
PAYLOAD="$STAGE/payload"
ARCHIVE="$STAGE/stack-${STAMP}.tar.age"

mkdir -p "$PAYLOAD/config/containers/systemd" \
         "$PAYLOAD/config/stack" \
         "$PAYLOAD/config/systemd/user" \
         "$PAYLOAD/bin"

# 1. Logical Postgres dump (gzipped)
podman exec postgres pg_dump -U app -d app_production \
  | gzip -c > "$PAYLOAD/db.sql.gz"

# 2. Active Storage named volume archive
podman volume export storage -o "$PAYLOAD/storage.tar"

# 3. Runtime Quadlets, stack configs/secrets, backup script & timer
cp "$QUADLET_DIR"/*.{network,volume,container} "$PAYLOAD/config/containers/systemd/"
cp "$STACK_CFG"/{Caddyfile,postgres.env,rails.env,backup.pub,backup.env,rclone.conf} \
   "$PAYLOAD/config/stack/"
cp "$HOME/.local/bin/stack-backup.sh" "$PAYLOAD/bin/"
if [ -f "$USER_SYSTEMD_DIR/stack-backup.service" ]; then
  cp "$USER_SYSTEMD_DIR"/stack-backup.{service,timer} "$PAYLOAD/config/systemd/user/"
fi

# 4. Minimal manifest + checksums
{
  echo "timestamp=${STAMP}"
  echo "hostname=$(hostname)"
  echo "podman=$(podman --version)"
  (cd "$PAYLOAD" && sha256sum db.sql.gz storage.tar)
  (cd "$OCI_DIR" && sha256sum "$OCI_REL")
} > "$PAYLOAD/manifest.txt"

# 5. Bundle payload + OCI archive and encrypt with age public key(s)
tar -cf - \
  -C "$PAYLOAD" . \
  -C "$OCI_DIR" "$OCI_REL" \
  | age -R "$PUBKEY" > "$ARCHIVE"

# 6. Upload to immutable bucket under unique timestamped key
rclone --config "$RCLONE_CONF" copyto "$ARCHIVE" \
  "backups:${BACKUP_BUCKET}/backups/stack-${STAMP}.tar.age"

echo "Backup uploaded: backups/${BACKUP_BUCKET}/backups/stack-${STAMP}.tar.age ($(du -h "$ARCHIVE" | cut -f1))"
