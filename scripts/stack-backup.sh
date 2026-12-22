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

VERBOSE=false
[[ "${MAKESHACK_VERBOSE:-0}" == "1" ]] && VERBOSE=true

while [[ $# -gt 0 ]]; do
  case "$1" in
    -v|--verbose)
      VERBOSE=true
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [-v|--verbose]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      echo "Usage: $0 [-v|--verbose]" >&2
      exit 1
      ;;
  esac
done

RUN_STARTED=$SECONDS
LOG_DIR="${HOME}/.cache/stack"
LOG_FILE="${LOG_DIR}/stack-backup.log"

USE_FANCY=false
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-}" != "dumb" ]]; then
  USE_FANCY=true
fi

human_dur() {
  local s="$1"
  if (( s < 60 )); then
    printf '%ss' "$s"
  elif (( s % 60 == 0 )); then
    printf '%sm' "$((s / 60))"
  else
    printf '%sm %ss' "$((s / 60))" "$((s % 60))"
  fi
}

print_ok() {
  if [[ "$USE_FANCY" == true ]]; then
    printf '\033[32m✓\033[0m %s\n' "$*"
  else
    printf 'OK   %s\n' "$*"
  fi
}

print_fail() {
  if [[ "$USE_FANCY" == true ]]; then
    printf '\033[31m✗\033[0m %s\n' "$*" >&2
  else
    printf 'FAIL %s\n' "$*" >&2
  fi
}

init_log() {
  mkdir -p "$LOG_DIR"
  chmod 700 "$LOG_DIR"
  printf '=== stack-backup.sh started at %s ===\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$LOG_FILE"
  chmod 600 "$LOG_FILE"
}

run_step() {
  local label="$1"
  shift
  local start=$SECONDS rc=0 dur

  if [[ "$VERBOSE" == true ]]; then
    printf '==> %s\n' "$label"
    "$@"
    return $?
  fi

  printf '\n--- %s ---\n' "$label" >> "$LOG_FILE"
  if [[ "$USE_FANCY" == true ]]; then
    printf '%s... ' "$label"
  fi

  set +e
  "$@" >> "$LOG_FILE" 2>&1
  rc=$?
  set -e

  dur="$(human_dur "$((SECONDS - start))")"
  if (( rc == 0 )); then
    if [[ "$USE_FANCY" == true ]]; then
      printf '\r\033[K\033[32m✓\033[0m %s (%s)\n' "$label" "$dur"
    else
      printf '%s... done (%s)\n' "$label" "$dur"
    fi
  else
    if [[ "$USE_FANCY" == true ]]; then
      printf '\r\033[K'
    fi
    print_fail "${label} (exit ${rc})"
    printf -- '--- last 25 lines of %s ---\n' "$LOG_FILE" >&2
    tail -n 25 "$LOG_FILE" >&2 || true
    printf 'Full log: %s\n' "$LOG_FILE" >&2
    exit "$rc"
  fi
}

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
if [[ "$VERBOSE" != true ]]; then
  init_log
fi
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
IMAGE_SIZE="$(du -h "$OCI_DIR/$OCI_REL" | cut -f1)"

step_check_upload_image() {
  local existing="" lsf_rc=0 image_archive=""
  set +e
  if [[ "$VERBOSE" == true ]]; then
    existing="$(rclone --config "$RCLONE_CONF" lsf --files-only \
      --include "$IMAGE_BASENAME" \
      "backups:${BACKUP_BUCKET}/images/")"
    lsf_rc=$?
  else
    existing="$(rclone --config "$RCLONE_CONF" lsf --files-only \
      --include "$IMAGE_BASENAME" \
      "backups:${BACKUP_BUCKET}/images/" 2>>"$LOG_FILE")"
    lsf_rc=$?
  fi
  set -e

  if [ "$lsf_rc" -eq 0 ] && [ -n "$existing" ]; then
    echo "Image already present remotely, skipping upload: ${IMAGE_KEY}"
  elif [ "$lsf_rc" -eq 0 ] || [ "$lsf_rc" -eq 3 ]; then
    echo "Uploading new image: ${IMAGE_KEY}"
    image_archive="$STAGE/${IMAGE_BASENAME}"
    age -R "$PUBKEY" "$OCI_DIR/$OCI_REL" > "$image_archive" && \
      rclone --config "$RCLONE_CONF" copyto "$image_archive" \
        "backups:${BACKUP_BUCKET}/${IMAGE_KEY}" || return $?
    echo "Image uploaded: backups/${BACKUP_BUCKET}/${IMAGE_KEY} ($(du -h "$image_archive" | cut -f1))"
  else
    echo "ERROR: rclone lsf failed (exit ${lsf_rc}) checking ${IMAGE_KEY}" >&2
    return "$lsf_rc"
  fi
}

step_dump_postgres() {
  podman exec postgres pg_dump -U app -d app_production \
    | gzip -c > "$PAYLOAD/db.sql.gz"
}

step_export_storage_and_configs() {
  podman volume export storage | gzip -c > "$PAYLOAD/storage.tar.gz" || return $?

  shopt -s nullglob
  local quadlets=("$QUADLET_DIR"/*.network "$QUADLET_DIR"/*.volume "$QUADLET_DIR"/*.container)
  shopt -u nullglob
  if [ "${#quadlets[@]}" -gt 0 ]; then
    cp "${quadlets[@]}" "$PAYLOAD/config/containers/systemd/" || return $?
  fi
  cp "$STACK_CFG"/{Caddyfile,postgres.env,rails.env,backup.pub,backup.env,rclone.conf} \
     "$PAYLOAD/config/stack/" || return $?
  if [ -f "$HOME/.local/bin/stack-backup.sh" ]; then
    cp "$HOME/.local/bin/stack-backup.sh" "$PAYLOAD/bin/stack-backup.sh" || return $?
  elif [ -f "$SCRIPT_PATH" ]; then
    cp "$SCRIPT_PATH" "$PAYLOAD/bin/stack-backup.sh" || return $?
  else
    echo "ERROR: could not locate stack-backup.sh to embed in backup" >&2
    return 1
  fi
  if [ -f "$USER_SYSTEMD_DIR/stack-backup.service" ]; then
    cp "$USER_SYSTEMD_DIR"/stack-backup.{service,timer} "$PAYLOAD/config/systemd/user/" || return $?
  fi

  local postgres_image_pin caddy_image_pin
  postgres_image_pin="$(resolve_repo_digest postgres docker.io/library/postgres)"
  caddy_image_pin="$(resolve_repo_digest caddy docker.io/library/caddy)"
  {
    echo "timestamp=${STAMP}"
    echo "hostname=$(hostname)"
    echo "podman=$(podman --version)"
    echo "image_key=${IMAGE_KEY}"
    echo "image_sha256=${IMAGE_SHA256}"
    if [ -n "$postgres_image_pin" ]; then
      echo "postgres_image=${postgres_image_pin}"
    fi
    if [ -n "$caddy_image_pin" ]; then
      echo "caddy_image=${caddy_image_pin}"
    fi
    (cd "$PAYLOAD" && sha256sum db.sql.gz storage.tar.gz)
  } > "$PAYLOAD/manifest.txt"
}

step_encrypt_and_upload_bundle() {
  tar -cf - -C "$PAYLOAD" . | age -R "$PUBKEY" > "$ARCHIVE" && \
    rclone --config "$RCLONE_CONF" copyto "$ARCHIVE" \
      "backups:${BACKUP_BUCKET}/backups/stack-${STAMP}.tar.age"
}

run_step "[1/4] Checking / uploading OCI image (${IMAGE_SIZE})" step_check_upload_image
run_step "[2/4] Dumping PostgreSQL database" step_dump_postgres
run_step "[3/4] Exporting storage volume & configs" step_export_storage_and_configs
run_step "[4/4] Encrypting & uploading backup archive" step_encrypt_and_upload_bundle

ARCHIVE_SIZE="$(du -h "$ARCHIVE" | cut -f1)"
TOTAL_DUR="$(human_dur "$((SECONDS - RUN_STARTED))")"
print_ok "Backup complete: backups/${BACKUP_BUCKET}/backups/stack-${STAMP}.tar.age (${ARCHIVE_SIZE}, ${TOTAL_DUR})"
