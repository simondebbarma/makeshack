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

VERBOSE=false
[[ "${MAKESHACK_VERBOSE:-0}" == "1" ]] && VERBOSE=true

while [[ $# -gt 0 ]]; do
  case "$1" in
    -v|--verbose)
      VERBOSE=true
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [-v|--verbose] <backup.tar.age> <age-private-key-file> [rclone-conf]"
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "Unknown option: $1" >&2
      echo "Usage: $0 [-v|--verbose] <backup.tar.age> <age-private-key-file> [rclone-conf]" >&2
      exit 1
      ;;
    *)
      break
      ;;
  esac
done

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
  echo "Usage: $0 [-v|--verbose] <backup.tar.age> <age-private-key-file> [rclone-conf]" >&2
  exit 1
fi

ARCHIVE="$1"
KEY_FILE="$2"
RCLONE_CONF_ARG="${3:-}"

RUN_STARTED=$SECONDS
LOG_DIR="${HOME}/.cache/stack"
LOG_FILE="${LOG_DIR}/stack-restore.log"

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

print_warn() {
  if [[ "$USE_FANCY" == true ]]; then
    printf '\033[33m!\033[0m %s\n' "$*" >&2
  else
    printf 'WARN %s\n' "$*" >&2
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
  printf '=== stack-restore.sh started at %s ===\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$LOG_FILE"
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

test -f "$ARCHIVE" || { echo "Missing archive: $ARCHIVE" >&2; exit 1; }
test -f "$KEY_FILE" || { echo "Missing key file: $KEY_FILE" >&2; exit 1; }

mkdir -p "$HOME/.cache"
if [[ "$VERBOSE" != true ]]; then
  init_log
fi
WORK="$(mktemp -d "$HOME/.cache/stack-restore.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

step_decrypt_extract() {
  age -d -i "$KEY_FILE" "$ARCHIVE" | tar -C "$WORK" -xf -
}

step_verify_checksums() {
  (cd "$WORK" && grep -E '^[0-9a-f]{64}  ' manifest.txt | sha256sum -c -)
}

step_restore_files() {
  mkdir -p "$HOME/.config/containers/systemd" \
           "$HOME/.config/stack" \
           "$HOME/.config/systemd/user" \
           "$HOME/.local/bin" \
           "$HOME/.local/share/stack/images" && \
  cp "$WORK/config/containers/systemd/"* "$HOME/.config/containers/systemd/" && \
  cp "$WORK/config/stack/"* "$HOME/.config/stack/" && \
  chmod 600 "$HOME/.config/stack/"*.env "$HOME/.config/stack/rclone.conf" && \
  cp "$WORK/bin/stack-backup.sh" "$HOME/.local/bin/" && \
  chmod 700 "$HOME/.local/bin/stack-backup.sh" || return $?

  shopt -s nullglob
  local user_units=("$WORK/config/systemd/user/"*)
  shopt -u nullglob
  if [ "${#user_units[@]}" -gt 0 ]; then
    cp "${user_units[@]}" "$HOME/.config/systemd/user/" || return $?
  fi
}

run_step "[1/6] Decrypting and extracting backup" step_decrypt_extract
run_step "[2/6] Verifying checksums" step_verify_checksums
run_step "[3/6] Restoring Quadlets, stack configs, secrets, and backup timer" step_restore_files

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
      return 1
    fi
    podman pull "$pinned_ref" && podman tag "$pinned_ref" "$expected_tag"
  else
    podman pull "$expected_tag"
  fi
}

IMAGE_ARCHIVE="$WORK/image.oci.tar.age"
IMAGE_STAGED="$WORK/demo-rails.oci.tar"
IMAGE_TAR="$HOME/.local/share/stack/images/demo-rails.oci.tar"

step_fetch_load_images() {
  rclone --config "$RCLONE_CONF" copyto \
    "backups:${BACKUP_BUCKET}/${IMAGE_KEY}" \
    "$IMAGE_ARCHIVE" && \
  age -d -i "$KEY_FILE" "$IMAGE_ARCHIVE" > "$IMAGE_STAGED" && \
  echo "${IMAGE_SHA256}  ${IMAGE_STAGED}" | sha256sum -c - && \
  mv -f "$IMAGE_STAGED" "$IMAGE_TAR" && \
  podman load -i "$IMAGE_TAR" && \
  pull_and_tag_image "postgres_image" "$POSTGRES_IMAGE_PIN" "docker.io/library/postgres:17-alpine" && \
  pull_and_tag_image "caddy_image" "$CADDY_IMAGE_PIN" "docker.io/library/caddy:2-alpine"
}

step_restore_db_and_volume() {
  systemctl --user daemon-reload && \
  systemctl --user restart storage-volume.service && \
  gzip -dc "$WORK/storage.tar.gz" | podman volume import storage - && \
  systemctl --user start postgres.service || return $?

  local ready=false
  for _ in $(seq 1 30); do
    if podman exec postgres pg_isready -h 127.0.0.1 -U app -d app_production >/dev/null 2>&1 \
      && podman exec postgres sh -c 'PGPASSWORD="${POSTGRES_PASSWORD:-}" psql -w -h 127.0.0.1 -U app -d app_production -c "SELECT 1"' >/dev/null 2>&1; then
      ready=true
      break
    fi
    sleep 1
  done
  if [[ "$ready" != true ]]; then
    podman exec postgres pg_isready -h 127.0.0.1 -U app -d app_production >/dev/null || return $?
    podman exec postgres sh -c 'PGPASSWORD="${POSTGRES_PASSWORD:-}" psql -w -h 127.0.0.1 -U app -d app_production -c "SELECT 1"' >/dev/null || return $?
    return 1
  fi

  gunzip -c "$WORK/db.sql.gz" \
    | podman exec -i postgres psql -v ON_ERROR_STOP=1 -U app -d app_production >/dev/null
}

step_start_services() {
  systemctl --user start rails.service caddy.service || return $?
  if [ -f "$HOME/.config/systemd/user/stack-backup.timer" ]; then
    systemctl --user enable --now stack-backup.timer || return $?
  fi
}

run_step "[4/6] Fetching, verifying, and loading pinned app OCI image" step_fetch_load_images
run_step "[5/6] Restoring PostgreSQL database and Active Storage volume" step_restore_db_and_volume
run_step "[6/6] Starting Rails, Caddy, and backup timer" step_start_services

HEALTHY=false
if command -v curl >/dev/null 2>&1; then
  if [[ "$USE_FANCY" == true ]]; then
    printf 'Waiting for https://localhost:8443/up... '
  fi
  for _ in $(seq 1 30); do
    if curl -kfsS https://localhost:8443/up >/dev/null 2>&1; then
      HEALTHY=true
      break
    fi
    sleep 1
  done
  if [[ "$USE_FANCY" == true ]]; then
    printf '\r\033[K'
  fi
fi

TOTAL_DUR="$(human_dur "$((SECONDS - RUN_STARTED))")"
if [[ "$HEALTHY" == true ]]; then
  print_ok "Restore complete — https://localhost:8443/up is healthy (${TOTAL_DUR})"
else
  print_warn "Restore finished (${TOTAL_DUR}), but https://localhost:8443/up did not respond healthy within 30s."
  printf 'Check status with: makeshack status\n' >&2
  printf 'Inspect logs with: journalctl --user -u rails.service -n 50 --no-pager\n' >&2
fi
