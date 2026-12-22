#!/usr/bin/env bash
# =============================================================================
# stack-backup.sh — Makeshack Demo / Reference Encrypted Backup Script
#
# Demo/reference template hardcoded to the default demo stack:
#   - container: postgres (user: app, db: app_production)
#   - volume:    storage
#   - env files: postgres.env, rails.env
#   - OCI tar:   ~/.local/share/stack/images/demo-rails.oci.tar
#
# Customize those names before deploying on a non-demo stack.
# =============================================================================

set -euo pipefail
umask 077

STACK_CFG="$HOME/.config/stack"
QUADLET_DIR="$HOME/.config/containers/systemd"
USER_SYSTEMD_DIR="$HOME/.config/systemd/user"
OCI_DIR="$HOME/.local/share/stack"
OCI_REL="images/demo-rails.oci.tar"
PUBKEY="$STACK_CFG/backup.pub"
RCLONE_CONF="$STACK_CFG/rclone.conf"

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

load_backup_bucket "$STACK_CFG/backup.env"

SCRIPT_PATH="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/$(basename -- "${BASH_SOURCE[0]}")"

resolve_repo_digest() {
  local container="$1"
  local expected_repo="$2"
  local image_id digest_ref

  image_id="$(podman inspect --format '{{.Image}}' "$container" 2>/dev/null || true)"
  [[ -n "$image_id" ]] || return 0

  digest_ref="$(podman image inspect --format '{{range .RepoDigests}}{{.}}{{"\n"}}{{end}}' "$image_id" 2>/dev/null \
    | awk -v repo="$expected_repo" 'index($0, repo "@sha256:") == 1 { print; exit }' || true)"

  if [[ "$digest_ref" =~ ^[A-Za-z0-9._/-]+@sha256:[0-9a-f]{64}$ ]]; then
    printf '%s\n' "$digest_ref"
  fi
}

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

# 1. Ensure content-addressed OCI archive exists in R2 BEFORE creating/uploading data bundle
IMAGE_SHA256="$(sha256sum "$OCI_DIR/$OCI_REL" | awk '{print $1}')"
IMAGE_BASENAME="demo-rails-${IMAGE_SHA256}.oci.tar.age"
IMAGE_KEY="images/${IMAGE_BASENAME}"

set +e
EXISTING_IMAGE="$(rclone --config "$RCLONE_CONF" lsf --files-only \
  --include "$IMAGE_BASENAME" \
  "backups:${BACKUP_BUCKET}/images/")"
LSF_RC=$?
set -e

if [ "$LSF_RC" -eq 0 ] && [ -n "$EXISTING_IMAGE" ]; then
  echo "Image already present in R2, skipping upload: ${IMAGE_KEY}"
elif [ "$LSF_RC" -eq 0 ] || [ "$LSF_RC" -eq 3 ]; then
  IMAGE_ARCHIVE="$STAGE/${IMAGE_BASENAME}"
  age -R "$PUBKEY" "$OCI_DIR/$OCI_REL" > "$IMAGE_ARCHIVE"
  rclone --config "$RCLONE_CONF" copyto "$IMAGE_ARCHIVE" \
    "backups:${BACKUP_BUCKET}/${IMAGE_KEY}"
  echo "Image uploaded: backups/${BACKUP_BUCKET}/${IMAGE_KEY} ($(du -h "$IMAGE_ARCHIVE" | cut -f1))"
else
  echo "ERROR: rclone lsf failed (exit ${LSF_RC}) checking ${IMAGE_KEY}" >&2
  exit "$LSF_RC"
fi

# 2. Logical Postgres dump (gzipped)
podman exec postgres pg_dump -U app -d app_production \
  | gzip -c > "$PAYLOAD/db.sql.gz"

# 3. Active Storage named volume archive (gzipped)
podman volume export storage | gzip -c > "$PAYLOAD/storage.tar.gz"

# 4. Runtime Quadlets, stack configs/secrets, backup script & timer
shopt -s nullglob
QUADLETS=("$QUADLET_DIR"/*.network "$QUADLET_DIR"/*.volume "$QUADLET_DIR"/*.container)
shopt -u nullglob
if [ "${#QUADLETS[@]}" -gt 0 ]; then
  cp "${QUADLETS[@]}" "$PAYLOAD/config/containers/systemd/"
fi
cp "$STACK_CFG"/{Caddyfile,postgres.env,rails.env,backup.pub,backup.env,rclone.conf} \
   "$PAYLOAD/config/stack/"
if [ -f "$HOME/.local/bin/stack-backup.sh" ]; then
  cp "$HOME/.local/bin/stack-backup.sh" "$PAYLOAD/bin/stack-backup.sh"
elif [ -f "$SCRIPT_PATH" ]; then
  cp "$SCRIPT_PATH" "$PAYLOAD/bin/stack-backup.sh"
else
  echo "ERROR: could not locate stack-backup.sh to embed in backup" >&2
  exit 1
fi
if [ -f "$USER_SYSTEMD_DIR/stack-backup.service" ]; then
  cp "$USER_SYSTEMD_DIR"/stack-backup.{service,timer} "$PAYLOAD/config/systemd/user/"
fi

# 5. Minimal manifest + checksums (pinning decoupled OCI archive and base image digests)
POSTGRES_IMAGE_PIN="$(resolve_repo_digest postgres docker.io/library/postgres)"
CADDY_IMAGE_PIN="$(resolve_repo_digest caddy docker.io/library/caddy)"
{
  echo "timestamp=${STAMP}"
  echo "hostname=$(hostname)"
  echo "podman=$(podman --version)"
  echo "image_key=${IMAGE_KEY}"
  echo "image_sha256=${IMAGE_SHA256}"
  if [ -n "$POSTGRES_IMAGE_PIN" ]; then
    echo "postgres_image=${POSTGRES_IMAGE_PIN}"
  fi
  if [ -n "$CADDY_IMAGE_PIN" ]; then
    echo "caddy_image=${CADDY_IMAGE_PIN}"
  fi
  (cd "$PAYLOAD" && sha256sum db.sql.gz storage.tar.gz)
} > "$PAYLOAD/manifest.txt"

# 6. Bundle payload (without OCI archive) and encrypt with age public key(s)
tar -cf - -C "$PAYLOAD" . | age -R "$PUBKEY" > "$ARCHIVE"

# 7. Upload to immutable bucket under unique timestamped key
rclone --config "$RCLONE_CONF" copyto "$ARCHIVE" \
  "backups:${BACKUP_BUCKET}/backups/stack-${STAMP}.tar.age"

echo "Backup uploaded: backups/${BACKUP_BUCKET}/backups/stack-${STAMP}.tar.age ($(du -h "$ARCHIVE" | cut -f1))"
