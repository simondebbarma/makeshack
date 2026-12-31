#!/usr/bin/env bash
# =============================================================================
# stack-backup.sh — Makeshack Generic Encrypted Backup Runner
#
# Driven strictly by ~/.config/stack/backup.spec (schema 1) and
# ~/.config/stack/backup.env. Zero dependency on makeshack, jq, or python3.
# =============================================================================

set -euo pipefail
umask 077

# The Makeshack release this script belongs to; `makeshack check` compares it
RUNNER_VERSION="0.2.2"
SPEC_VERSION="1"
FORMAT_VERSION="2"
VERBOSE=false
[[ "${MAKESHACK_VERBOSE:-0}" == "1" ]] && VERBOSE=true

while [[ $# -gt 0 ]]; do
  case "$1" in
    -v|--verbose)
      VERBOSE=true
      shift
      ;;
    --version)
      printf 'stack-backup.sh %s\n' "$RUNNER_VERSION"
      exit 0
      ;;
    --spec-version)
      printf '%s\n' "$SPEC_VERSION"
      exit 0
      ;;
    -h|--help)
      printf 'Usage: %s [-v|--verbose] [--version] [--spec-version] [-h|--help]\n' "$0"
      exit 0
      ;;
    *)
      printf 'Unknown argument: %s\n' "$1" >&2
      printf 'Usage: %s [-v|--verbose] [--version] [--spec-version] [-h|--help]\n' "$0" >&2
      exit 1
      ;;
  esac
done

RUN_STARTED=$SECONDS
LOG_DIR="${HOME}/.cache/stack"
LOG_FILE="${LOG_DIR}/stack-backup.log"
OCI_SAVE_CACHE="${LOG_DIR}/oci-save-cache.tsv"
REMOTE_OCI_STATUS=""

USE_FANCY=false
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-}" != "dumb" ]]; then
  USE_FANCY=true
fi

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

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

STEP_ACTIVE=false
STEP_LABEL=""
STAGE=""

on_exit() {
  local rc=$?
  if (( rc != 0 )) && [[ "$STEP_ACTIVE" == true && "$VERBOSE" != true ]]; then
    exec 1>&3 2>&4
    if [[ "$USE_FANCY" == true ]]; then
      printf '\r\033[K'
    fi
    print_fail "${STEP_LABEL} (exit ${rc})"
    printf -- '--- last 25 lines of %s ---\n' "$LOG_FILE" >&2
    tail -n 25 "$LOG_FILE" >&2 || true
    printf 'Full log: %s\n' "$LOG_FILE" >&2
  fi
  if [[ -n "$STAGE" ]]; then
    rm -rf "$STAGE"
  fi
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

  exec 3>&1 4>&2
  STEP_ACTIVE=true
  STEP_LABEL="$label"
  set +e
  "$@" >> "$LOG_FILE" 2>&1
  rc=$?
  set -e
  STEP_ACTIVE=false
  exec 3>&- 4>&-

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

# -----------------------------------------------------------------------------
# Paths & script identity
# -----------------------------------------------------------------------------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PATH="${SCRIPT_DIR}/$(basename -- "${BASH_SOURCE[0]}")"

STACK_CFG="${HOME}/.config/stack"
QUADLET_DIR="${HOME}/.config/containers/systemd"
USER_SYSTEMD_DIR="${HOME}/.config/systemd/user"
SPEC_FILE="${STACK_CFG}/backup.spec"
BACKUP_ENV="${STACK_CFG}/backup.env"
PUBKEY="${STACK_CFG}/backup.pub"
RCLONE_CONF="${STACK_CFG}/rclone.conf"

# -----------------------------------------------------------------------------
# Validation & parsing helpers (never source or eval config files)
# -----------------------------------------------------------------------------
declare -a COLS=()

split_tsv() {
  local rest="$1"
  COLS=()
  while :; do
    if [[ "$rest" == *$'\t'* ]]; then
      COLS+=("${rest%%$'\t'*}")
      rest="${rest#*$'\t'}"
    else
      COLS+=("$rest")
      break
    fi
  done
}

validate_id() {
  local field="$1"
  local val="$2"
  local lineno="$3"
  if [[ ! "$val" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ || "$val" == *".."* ]]; then
    die "backup.spec:${lineno}: invalid ${field}: ${val}"
  fi
}

validate_env_name() {
  local field="$1"
  local val="$2"
  local lineno="$3"
  if [[ ! "$val" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    die "backup.spec:${lineno}: invalid ${field}: ${val}"
  fi
}

validate_non_empty() {
  local field="$1"
  local val="$2"
  local lineno="$3"
  if [[ -z "$val" ]]; then
    die "backup.spec:${lineno}: ${field} must not be empty"
  fi
}

validate_bool() {
  local field="$1"
  local val="$2"
  local lineno="$3"
  if [[ "$val" != "true" && "$val" != "false" ]]; then
    die "backup.spec:${lineno}: invalid ${field} (expected true|false): ${val}"
  fi
}

validate_uint() {
  local field="$1"
  local val="$2"
  local lineno="$3"
  if [[ ! "$val" =~ ^[0-9]+$ ]]; then
    die "backup.spec:${lineno}: invalid ${field} (expected unsigned integer): ${val}"
  fi
}

validate_uint_min() {
  local field="$1"
  local val="$2"
  local min="$3"
  local lineno="$4"
  validate_uint "$field" "$val" "$lineno"
  if (( 10#$val < min )); then
    die "backup.spec:${lineno}: invalid ${field} (expected >= ${min}): ${val}"
  fi
}

validate_uint_range() {
  local field="$1"
  local val="$2"
  local min="$3"
  local max="$4"
  local lineno="$5"
  validate_uint "$field" "$val" "$lineno"
  if (( 10#$val < min || 10#$val > max )); then
    die "backup.spec:${lineno}: invalid ${field} (expected ${min}..${max}): ${val}"
  fi
}

has_dotdot_segment() {
  local p="$1"
  [[ "/${p}/" == *"/../"* ]]
}

validate_path_spec() {
  local field="$1"
  local val="$2"
  local lineno="$3"
  if [[ -z "$val" ]]; then
    die "backup.spec:${lineno}: ${field} must not be empty"
  fi
  if [[ "$val" == *\\* ]]; then
    die "backup.spec:${lineno}: ${field} must not contain '\\': ${val}"
  fi
  if [[ "$val" != /* && "$val" != %h/* ]]; then
    die "backup.spec:${lineno}: ${field} must be absolute or start with %h/: ${val}"
  fi
  if [[ "$val" == "%h/" ]]; then
    die "backup.spec:${lineno}: ${field} must not be empty after %h/"
  fi
  if has_dotdot_segment "$val"; then
    die "backup.spec:${lineno}: ${field} must not contain '..' segments: ${val}"
  fi
}

resolve_path_spec() {
  local val="$1"
  local lineno="$2"
  local resolved
  if [[ "$val" == %h/* ]]; then
    resolved="${HOME}/${val#%h/}"
  else
    resolved="$val"
  fi
  if has_dotdot_segment "$resolved"; then
    die "backup.spec:${lineno}: resolved path contains '..' segment: ${resolved}"
  fi
  printf '%s\n' "$resolved"
}

require_cols() {
  local tag="$1"
  local expected="$2"
  local lineno="$3"
  if (( ${#COLS[@]} != expected )); then
    die "backup.spec:${lineno}: '${tag}' expects ${expected} tab-separated columns, got ${#COLS[@]}"
  fi
}

load_backup_bucket() {
  local env_file="$1"
  local line count=0 val=""

  [[ -f "$env_file" ]] || die "Missing $env_file"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:space:]]*$ || "$line" =~ ^[[:space:]]*# ]]; then
      continue
    fi
    if [[ "$line" =~ ^BACKUP_BUCKET=([A-Za-z0-9._-]+)$ ]]; then
      count=$((count + 1))
      val="${BASH_REMATCH[1]}"
    else
      die "Invalid line in $env_file: $line"
    fi
  done < "$env_file"

  if (( count == 0 )); then
    die "BACKUP_BUCKET is not set in $env_file"
  fi
  if (( count > 1 )); then
    die "Multiple BACKUP_BUCKET entries in $env_file"
  fi
  BACKUP_BUCKET="$val"
}

# -----------------------------------------------------------------------------
# Spec state
# -----------------------------------------------------------------------------
SPEC_SCHEMA=""
REMOTE=""
INCLUDE_RCLONE_CONF="true"
INCLUDE_RCLONE_CONF_SEEN=false
CADDY_IMAGE=""

declare -a SVC_KEYS=()
declare -A SVC_CONTAINERS=()
declare -A CONTAINER_TO_SVC=()
declare -A SVC_IMAGES=()

declare -a VOL_KEYS=()
declare -A VOL_NAMES=()
declare -A EXCLUDED_VOLS=()

declare -a ENV_FILES=()
declare -a STACK_FILES=()
declare -a BACKUP_PATHS=()
declare -a UNITS=()
declare -a PENDING_WARNINGS=()

declare -A IMG_LOCAL_SVC_SEEN=()
declare -A IMG_LOCAL_KEY_SEEN=()
declare -A IMG_LOCAL_STRATEGY=()
declare -A IMG_LOCAL_IMAGE=()
declare -A IMG_LOCAL_ARCHIVE=()

declare -a DB_PG_IDS=()
declare -a DB_PG_CONTAINERS=()
declare -a DB_PG_USERS=()
declare -a DB_PG_NAMES=()
declare -a DB_PG_PW_ENVS=()

declare -a DB_CMD_IDS=()
declare -a DB_CMD_CONTAINERS=()
declare -A DB_CMD_DECLARED=()
declare -A DB_CMD_DUMP_COUNT=()
declare -A DB_CMD_RESTORE_COUNT=()
declare -a DB_CMD_DUMP_IDS=()
declare -a DB_CMD_DUMP_ARGS=()
declare -a DB_CMD_REF_IDS=()
declare -a DB_CMD_REF_LINES=()
declare -A DB_ALL_IDS=()

load_backup_spec() {
  local spec_file="$1"
  local line lineno=0 tag i db_id svc_key container

  if [[ -L "$spec_file" ]]; then
    die "backup.spec must not be a symlink: ${spec_file}"
  fi
  if [[ ! -f "$spec_file" ]]; then
    die "Missing ${spec_file} — run 'makeshack apply' with [backup] configured (or create ${spec_file}) before running stack-backup.sh"
  fi

  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))

    if [[ "$line" == *$'\r'* ]]; then
      die "backup.spec:${lineno}: CR character is not allowed"
    fi
    if [[ -z "$line" || "$line" == \#* ]]; then
      continue
    fi

    split_tsv "$line"
    tag="${COLS[0]}"

    case "$tag" in
      schema)
        require_cols "$tag" 2 "$lineno"
        if [[ -n "$SPEC_SCHEMA" ]]; then
          die "backup.spec:${lineno}: duplicate schema line"
        fi
        if [[ "${COLS[1]}" != "1" ]]; then
          die "backup.spec:${lineno}: unsupported schema '${COLS[1]}' (expected 1)"
        fi
        SPEC_SCHEMA="${COLS[1]}"
        ;;
      remote)
        require_cols "$tag" 2 "$lineno"
        if [[ -n "$REMOTE" ]]; then
          die "backup.spec:${lineno}: duplicate remote line"
        fi
        validate_id "remote" "${COLS[1]}" "$lineno"
        REMOTE="${COLS[1]}"
        ;;
      include_rclone_conf)
        require_cols "$tag" 2 "$lineno"
        if [[ "$INCLUDE_RCLONE_CONF_SEEN" == true ]]; then
          die "backup.spec:${lineno}: duplicate include_rclone_conf line"
        fi
        validate_bool "include_rclone_conf" "${COLS[1]}" "$lineno"
        INCLUDE_RCLONE_CONF="${COLS[1]}"
        INCLUDE_RCLONE_CONF_SEEN=true
        ;;
      schedule)
        require_cols "$tag" 2 "$lineno"
        validate_non_empty "schedule" "${COLS[1]}" "$lineno"
        ;;
      randomized_delay)
        require_cols "$tag" 2 "$lineno"
        validate_non_empty "randomized_delay" "${COLS[1]}" "$lineno"
        ;;
      persistent)
        require_cols "$tag" 2 "$lineno"
        validate_bool "persistent" "${COLS[1]}" "$lineno"
        ;;
      service)
        require_cols "$tag" 4 "$lineno"
        validate_id "service id" "${COLS[1]}" "$lineno"
        validate_id "service container" "${COLS[2]}" "$lineno"
        validate_non_empty "service image" "${COLS[3]}" "$lineno"
        if [[ -n "${SVC_CONTAINERS[${COLS[1]}]+x}" ]]; then
          die "backup.spec:${lineno}: duplicate service '${COLS[1]}'"
        fi
        if [[ -n "${CONTAINER_TO_SVC[${COLS[2]}]+x}" ]]; then
          die "backup.spec:${lineno}: duplicate container_name '${COLS[2]}' (mapped to '${CONTAINER_TO_SVC[${COLS[2]}]}' and '${COLS[1]}')"
        fi
        SVC_KEYS+=("${COLS[1]}")
        SVC_CONTAINERS["${COLS[1]}"]="${COLS[2]}"
        CONTAINER_TO_SVC["${COLS[2]}"]="${COLS[1]}"
        SVC_IMAGES["${COLS[1]}"]="${COLS[3]}"
        ;;
      caddy_image)
        require_cols "$tag" 2 "$lineno"
        if [[ -n "$CADDY_IMAGE" ]]; then
          die "backup.spec:${lineno}: duplicate caddy_image line"
        fi
        validate_non_empty "caddy_image" "${COLS[1]}" "$lineno"
        CADDY_IMAGE="${COLS[1]}"
        ;;
      volume)
        require_cols "$tag" 3 "$lineno"
        validate_id "volume key" "${COLS[1]}" "$lineno"
        validate_id "volume name" "${COLS[2]}" "$lineno"
        if [[ -n "${VOL_NAMES[${COLS[1]}]+x}" ]]; then
          die "backup.spec:${lineno}: duplicate volume '${COLS[1]}'"
        fi
        VOL_KEYS+=("${COLS[1]}")
        VOL_NAMES["${COLS[1]}"]="${COLS[2]}"
        ;;
      exclude_volume)
        require_cols "$tag" 3 "$lineno"
        validate_id "exclude_volume key" "${COLS[1]}" "$lineno"
        validate_non_empty "exclude_volume reason" "${COLS[2]}" "$lineno"
        EXCLUDED_VOLS["${COLS[1]}"]="${COLS[2]}"
        ;;
      env_file)
        require_cols "$tag" 2 "$lineno"
        validate_path_spec "env_file" "${COLS[1]}" "$lineno"
        resolve_path_spec "${COLS[1]}" "$lineno" >/dev/null
        ENV_FILES+=("${COLS[1]}")
        ;;
      stack_file)
        require_cols "$tag" 2 "$lineno"
        validate_id "stack_file" "${COLS[1]}" "$lineno"
        STACK_FILES+=("${COLS[1]}")
        ;;
      path)
        require_cols "$tag" 2 "$lineno"
        validate_path_spec "path" "${COLS[1]}" "$lineno"
        resolve_path_spec "${COLS[1]}" "$lineno" >/dev/null
        BACKUP_PATHS+=("${COLS[1]}")
        ;;
      unit)
        require_cols "$tag" 2 "$lineno"
        validate_id "unit" "${COLS[1]}" "$lineno"
        UNITS+=("${COLS[1]}")
        ;;
      image_local)
        require_cols "$tag" 6 "$lineno"
        validate_id "image_local key" "${COLS[1]}" "$lineno"
        validate_id "image_local service" "${COLS[2]}" "$lineno"
        validate_non_empty "image_local image" "${COLS[3]}" "$lineno"
        if [[ -n "${IMG_LOCAL_KEY_SEEN[${COLS[1]}]+x}" ]]; then
          die "backup.spec:${lineno}: duplicate image_local key '${COLS[1]}'"
        fi
        if [[ -n "${IMG_LOCAL_SVC_SEEN[${COLS[2]}]+x}" ]]; then
          die "backup.spec:${lineno}: duplicate image_local for service '${COLS[2]}'"
        fi
        case "${COLS[4]}" in
          file)
            if [[ "${COLS[5]}" == "-" ]]; then
              die "backup.spec:${lineno}: image_local strategy 'file' requires an archive path"
            fi
            validate_path_spec "image_local archive" "${COLS[5]}" "$lineno"
            resolve_path_spec "${COLS[5]}" "$lineno" >/dev/null
            ;;
          save|skip)
            if [[ "${COLS[5]}" != "-" ]]; then
              die "backup.spec:${lineno}: image_local strategy '${COLS[4]}' requires '-' for archive"
            fi
            ;;
          *)
            die "backup.spec:${lineno}: invalid image_local strategy '${COLS[4]}'"
            ;;
        esac
        IMG_LOCAL_KEY_SEEN["${COLS[1]}"]=1
        IMG_LOCAL_SVC_SEEN["${COLS[2]}"]=1
        IMG_LOCAL_STRATEGY["${COLS[2]}"]="${COLS[4]}"
        IMG_LOCAL_IMAGE["${COLS[2]}"]="${COLS[3]}"
        IMG_LOCAL_ARCHIVE["${COLS[2]}"]="${COLS[5]}"
        ;;
      db_postgres)
        require_cols "$tag" 7 "$lineno"
        validate_id "db_postgres id" "${COLS[1]}" "$lineno"
        validate_id "db_postgres container" "${COLS[2]}" "$lineno"
        validate_id "db_postgres user" "${COLS[3]}" "$lineno"
        validate_id "db_postgres database" "${COLS[4]}" "$lineno"
        validate_env_name "db_postgres password_env" "${COLS[5]}" "$lineno"
        validate_uint_min "db_postgres ready_timeout" "${COLS[6]}" 1 "$lineno"
        if [[ -n "${DB_ALL_IDS[${COLS[1]}]+x}" ]]; then
          die "backup.spec:${lineno}: duplicate database id '${COLS[1]}'"
        fi
        DB_ALL_IDS["${COLS[1]}"]=1
        DB_PG_IDS+=("${COLS[1]}")
        DB_PG_CONTAINERS+=("${COLS[2]}")
        DB_PG_USERS+=("${COLS[3]}")
        DB_PG_NAMES+=("${COLS[4]}")
        DB_PG_PW_ENVS+=("${COLS[5]}")
        ;;
      db_cmd_meta)
        require_cols "$tag" 4 "$lineno"
        validate_id "db_cmd_meta id" "${COLS[1]}" "$lineno"
        validate_id "db_cmd_meta container" "${COLS[2]}" "$lineno"
        validate_uint_min "db_cmd_meta ready_timeout" "${COLS[3]}" 1 "$lineno"
        if [[ -n "${DB_ALL_IDS[${COLS[1]}]+x}" ]]; then
          die "backup.spec:${lineno}: duplicate database id '${COLS[1]}'"
        fi
        DB_ALL_IDS["${COLS[1]}"]=1
        DB_CMD_DECLARED["${COLS[1]}"]=1
        DB_CMD_IDS+=("${COLS[1]}")
        DB_CMD_CONTAINERS+=("${COLS[2]}")
        ;;
      db_cmd_dump)
        require_cols "$tag" 3 "$lineno"
        validate_id "db_cmd_dump id" "${COLS[1]}" "$lineno"
        validate_non_empty "db_cmd_dump arg" "${COLS[2]}" "$lineno"
        DB_CMD_DUMP_IDS+=("${COLS[1]}")
        DB_CMD_DUMP_ARGS+=("${COLS[2]}")
        DB_CMD_REF_IDS+=("${COLS[1]}")
        DB_CMD_REF_LINES+=("$lineno")
        DB_CMD_DUMP_COUNT["${COLS[1]}"]=$(( ${DB_CMD_DUMP_COUNT["${COLS[1]}"]:-0} + 1 ))
        ;;
      db_cmd_restore)
        require_cols "$tag" 3 "$lineno"
        validate_id "db_cmd_restore id" "${COLS[1]}" "$lineno"
        validate_non_empty "db_cmd_restore arg" "${COLS[2]}" "$lineno"
        DB_CMD_REF_IDS+=("${COLS[1]}")
        DB_CMD_REF_LINES+=("$lineno")
        DB_CMD_RESTORE_COUNT["${COLS[1]}"]=$(( ${DB_CMD_RESTORE_COUNT["${COLS[1]}"]:-0} + 1 ))
        ;;
      db_cmd_ready)
        require_cols "$tag" 3 "$lineno"
        validate_id "${tag} id" "${COLS[1]}" "$lineno"
        validate_non_empty "db_cmd_ready arg" "${COLS[2]}" "$lineno"
        DB_CMD_REF_IDS+=("${COLS[1]}")
        DB_CMD_REF_LINES+=("$lineno")
        ;;
      healthcheck)
        require_cols "$tag" 6 "$lineno"
        validate_non_empty "healthcheck url" "${COLS[1]}" "$lineno"
        if [[ ! "${COLS[1]}" =~ ^https?://[^[:space:][:cntrl:]/]+ ]]; then
          die "backup.spec:${lineno}: invalid healthcheck url (expected http:// or https://): ${COLS[1]}"
        fi
        if [[ "${COLS[1]}" =~ [[:space:][:cntrl:]] ]]; then
          die "backup.spec:${lineno}: healthcheck url must not contain whitespace or control characters"
        fi
        validate_bool "healthcheck insecure" "${COLS[2]}" "$lineno"
        validate_uint_range "healthcheck expect_status" "${COLS[3]}" 100 599 "$lineno"
        validate_uint_min "healthcheck timeout_secs" "${COLS[4]}" 1 "$lineno"
        if [[ "${COLS[5]}" != "-" ]]; then
          validate_id "healthcheck service" "${COLS[5]}" "$lineno"
        fi
        ;;
      *)
        die "backup.spec:${lineno}: unknown record type '${tag}'"
        ;;
    esac
  done < "$spec_file"

  if [[ "$SPEC_SCHEMA" != "1" ]]; then
    die "backup.spec: missing required 'schema' line"
  fi
  if [[ -z "$REMOTE" ]]; then
    die "backup.spec: missing required 'remote' line"
  fi

  # Disallow a volume key listed as both included and excluded
  for i in "${!VOL_KEYS[@]}"; do
    if [[ -n "${EXCLUDED_VOLS[${VOL_KEYS[$i]}]+x}" ]]; then
      die "backup.spec: volume '${VOL_KEYS[$i]}' is also listed in exclude_volume"
    fi
  done

  # Disallow service id or container_name 'caddy' colliding with caddy_image row in meta/images.tsv
  if [[ -n "$CADDY_IMAGE" && -n "${SVC_CONTAINERS[caddy]+x}" ]]; then
    die "backup.spec: service id 'caddy' conflicts with caddy_image"
  fi
  if [[ -n "$CADDY_IMAGE" && -n "${CONTAINER_TO_SVC[caddy]+x}" ]]; then
    die "backup.spec: container_name 'caddy' (service '${CONTAINER_TO_SVC[caddy]}') conflicts with caddy_image"
  fi

  # Ensure every image_local references a declared service
  for svc_key in "${!IMG_LOCAL_SVC_SEEN[@]}"; do
    if [[ -z "${SVC_CONTAINERS[$svc_key]+x}" ]]; then
      die "backup.spec: image_local references undeclared service '${svc_key}'"
    fi
  done

  # Ensure every db_cmd_* line references a declared db_cmd_meta
  for i in "${!DB_CMD_REF_IDS[@]}"; do
    db_id="${DB_CMD_REF_IDS[$i]}"
    if [[ -z "${DB_CMD_DECLARED[$db_id]+x}" ]]; then
      die "backup.spec:${DB_CMD_REF_LINES[$i]}: command hook references undeclared db_cmd_meta '${db_id}'"
    fi
  done

  # Ensure every db_cmd_meta has at least one dump and restore argument
  for db_id in "${DB_CMD_IDS[@]}"; do
    if (( ${DB_CMD_DUMP_COUNT[$db_id]:-0} == 0 )); then
      die "backup.spec: db_cmd_meta '${db_id}' has no db_cmd_dump arguments"
    fi
    if (( ${DB_CMD_RESTORE_COUNT[$db_id]:-0} == 0 )); then
      die "backup.spec: db_cmd_meta '${db_id}' has no db_cmd_restore arguments"
    fi
  done

  # Strictly verify every db_postgres and db_cmd_meta container_name maps to a declared service
  for i in "${!DB_PG_IDS[@]}"; do
    db_id="${DB_PG_IDS[$i]}"
    container="${DB_PG_CONTAINERS[$i]}"
    if [[ -z "${CONTAINER_TO_SVC[$container]+x}" ]]; then
      die "backup.spec: db_postgres '${db_id}' references unmapped container_name '${container}' (no matching service record)"
    fi
  done

  for i in "${!DB_CMD_IDS[@]}"; do
    db_id="${DB_CMD_IDS[$i]}"
    container="${DB_CMD_CONTAINERS[$i]}"
    if [[ -z "${CONTAINER_TO_SVC[$container]+x}" ]]; then
      die "backup.spec: db_cmd_meta '${db_id}' references unmapped container_name '${container}' (no matching service record)"
    fi
  done
}

# -----------------------------------------------------------------------------
# Image helpers
# -----------------------------------------------------------------------------
extract_image_repo() {
  local ref="$1"
  local last_seg
  ref="${ref%%@*}"
  last_seg="${ref##*/}"
  if [[ "$last_seg" == *:* ]]; then
    ref="${ref%:*}"
  fi
  printf '%s\n' "$ref"
}

resolve_repo_digest() {
  local container="$1"
  local expected_repo="$2"
  local image_id digest_ref

  image_id="$(podman inspect --format '{{.Image}}' "$container" 2>/dev/null || true)"
  [[ -n "$image_id" ]] || return 0

  digest_ref="$(podman image inspect --format '{{range .RepoDigests}}{{.}}{{"\n"}}{{end}}' "$image_id" 2>/dev/null \
    | awk -v repo="$expected_repo" 'index($0, repo "@sha256:") == 1 { print; exit }' || true)"

  if [[ "$digest_ref" =~ ^[A-Za-z0-9._/:-]+@sha256:[0-9a-f]{64}$ ]]; then
    printf '%s\n' "$digest_ref"
  fi
}

get_local_image_id() {
  local image_ref="$1"
  local raw=""
  raw="$(podman image inspect --format '{{.Id}}' "$image_ref" 2>/dev/null || true)"
  raw="${raw#sha256:}"
  if [[ "$raw" =~ ^[0-9a-f]{64}$ ]]; then
    printf '%s\n' "$raw"
  fi
}

lookup_oci_save_cache() {
  local target_svc="$1"
  local target_id="$2"
  [[ -f "$OCI_SAVE_CACHE" && ! -L "$OCI_SAVE_CACHE" ]] || return 1
  awk -F'\t' -v svc="$target_svc" -v id="$target_id" '
    NF == 4 && $1 == svc && $2 == id {
      print $3 "\t" $4
      found = 1
      exit
    }
    END { exit (found ? 0 : 1) }
  ' "$OCI_SAVE_CACHE"
}

update_oci_save_cache() {
  local target_svc="$1"
  local target_id="$2"
  local target_sha="$3"
  local target_key="$4"
  local tmp_file=""

  if [[ -L "$OCI_SAVE_CACHE" ]]; then
    printf 'WARN: refusing to update symlinked OCI cache %s\n' "$OCI_SAVE_CACHE" >&2
    return 0
  fi

  mkdir -p "$LOG_DIR"
  chmod 700 "$LOG_DIR"
  tmp_file="$(mktemp "${LOG_DIR}/.oci-save-cache.tmp.XXXXXX")"
  if [[ -f "$OCI_SAVE_CACHE" && ! -L "$OCI_SAVE_CACHE" ]]; then
    awk -F'\t' -v svc="$target_svc" 'NF == 4 && $1 != svc { print }' "$OCI_SAVE_CACHE" > "$tmp_file"
  fi
  printf '%s\t%s\t%s\t%s\n' "$target_svc" "$target_id" "$target_sha" "$target_key" >> "$tmp_file"
  LC_ALL=C sort -o "$tmp_file" "$tmp_file"
  chmod 600 "$tmp_file"
  mv -f -- "$tmp_file" "$OCI_SAVE_CACHE"
}

check_remote_oci_status() {
  local oci_basename="$1"
  local existing="" lsf_rc=0
  REMOTE_OCI_STATUS="error"

  if [[ "$VERBOSE" == true ]]; then
    existing="$(rclone --config "$RCLONE_CONF" lsf --files-only \
      --include "$oci_basename" \
      "${REMOTE}:${BACKUP_BUCKET}/images/")" || lsf_rc=$?
  else
    existing="$(rclone --config "$RCLONE_CONF" lsf --files-only \
      --include "$oci_basename" \
      "${REMOTE}:${BACKUP_BUCKET}/images/" 2>>"$LOG_FILE")" || lsf_rc=$?
  fi

  if (( lsf_rc == 0 )) && [[ -n "$existing" ]]; then
    if printf '%s\n' "$existing" | awk -v t="$oci_basename" '$0 == t { found=1 } END { exit (found ? 0 : 1) }'; then
      REMOTE_OCI_STATUS="present"
      return 0
    fi
  fi

  if (( lsf_rc == 0 || lsf_rc == 3 )); then
    REMOTE_OCI_STATUS="missing"
    return 0
  fi

  REMOTE_OCI_STATUS="error"
  return "$lsf_rc"
}

# Short fingerprint of the public key(s) in backup.pub, ignoring comments
backup_key_id() {
  awk '{ sub(/\r$/, "") } !/^[[:space:]]*(#|$)/' "$PUBKEY" | LC_ALL=C sort -u | sha256sum | cut -c1-16
}

# Remote name of an image. It has the key's fingerprint, because an image that
# was encrypted with another key must not be reused: the backup would need both.
oci_key_for() {
  printf 'images/%s-k%s-%s.oci.tar.age\n' "$1" "$KEY_ID" "$2"
}

upload_oci_if_missing() {
  local svc_key="$1"
  local src_tar="$2"
  local sha256="$3"
  local oci_key=""
  oci_key="$(oci_key_for "$svc_key" "$sha256")"
  local oci_basename="${oci_key#images/}"
  local lsf_rc=0 enc_path=""

  check_remote_oci_status "$oci_basename" || lsf_rc=$?

  if [[ "$REMOTE_OCI_STATUS" == "present" ]]; then
    printf 'Image already present remotely, skipping upload: %s\n' "$oci_key"
    return 0
  fi

  if [[ "$REMOTE_OCI_STATUS" == "missing" ]]; then
    printf 'Uploading new image: %s\n' "$oci_key"
    enc_path="${STAGE}/oci/${oci_basename}"
    age -R "$PUBKEY" "$src_tar" > "$enc_path" || return $?
    rclone --config "$RCLONE_CONF" copyto "$enc_path" \
      "${REMOTE}:${BACKUP_BUCKET}/${oci_key}" || return $?
    printf 'Image uploaded: %s:%s/%s (%s)\n' "$REMOTE" "$BACKUP_BUCKET" "$oci_key" "$(du -h "$enc_path" | cut -f1)"
    rm -f -- "$enc_path"
  else
    printf 'ERROR: rclone lsf failed (exit %d) checking %s\n' "$lsf_rc" "$oci_key" >&2
    return "$lsf_rc"
  fi
}

# -----------------------------------------------------------------------------
# Pre-flight validation
# -----------------------------------------------------------------------------
load_backup_spec "$SPEC_FILE"
load_backup_bucket "$BACKUP_ENV"

[[ -f "$PUBKEY" ]] || die "Missing $PUBKEY"
KEY_ID="$(backup_key_id)" || die "Could not read $PUBKEY"
[[ -f "$RCLONE_CONF" ]] || die "Missing $RCLONE_CONF"

# Validate local image archive paths exist before starting backup steps
for svc_key in "${SVC_KEYS[@]}"; do
  if [[ "${IMG_LOCAL_STRATEGY[$svc_key]:-}" == "file" ]]; then
    img_archive_resolved="$(resolve_path_spec "${IMG_LOCAL_ARCHIVE[$svc_key]}" 0)"
    [[ -f "$img_archive_resolved" ]] || die "Missing local image archive for '${svc_key}': ${img_archive_resolved}"
  fi
done

# A backup without a declared Quadlet cannot restore that service
for unit in "${UNITS[@]}"; do
  [[ -f "${QUADLET_DIR}/${unit}" ]] || die "Missing Quadlet declared in backup.spec: ${QUADLET_DIR}/${unit} (run 'makeshack apply' to regenerate units and backup.spec)"
done

mkdir -p "${HOME}/.cache"
if [[ "$VERBOSE" != true ]]; then
  init_log
fi

STAGE="$(mktemp -d "${HOME}/.cache/stack-backup.XXXXXX")"
trap on_exit EXIT

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
PAYLOAD="${STAGE}/payload"
ARCHIVE="${STAGE}/stack-${STAMP}.tar.age"

mkdir -p \
  "${STAGE}/oci" \
  "${PAYLOAD}/meta" \
  "${PAYLOAD}/databases" \
  "${PAYLOAD}/volumes" \
  "${PAYLOAD}/files/stack" \
  "${PAYLOAD}/files/env" \
  "${PAYLOAD}/files/paths" \
  "${PAYLOAD}/files/quadlets" \
  "${PAYLOAD}/files/systemd-user" \
  "${PAYLOAD}/bin"

LOCAL_IMAGES_TSV="${STAGE}/images_local.tsv"
: > "$LOCAL_IMAGES_TSV"

# -----------------------------------------------------------------------------
# Step 1: Ensure content-addressed local OCI archives exist remotely
# -----------------------------------------------------------------------------
step_check_upload_images() {
  local svc_key strategy image_ref archive_spec src_tar sha256 oci_key handled=0
  local image_id cache_hit cached_entry cached_sha cached_key cached_base check_rc

  for svc_key in "${SVC_KEYS[@]}"; do
    strategy="${IMG_LOCAL_STRATEGY[$svc_key]:-}"
    [[ -n "$strategy" ]] || continue
    image_ref="${IMG_LOCAL_IMAGE[$svc_key]}"
    archive_spec="${IMG_LOCAL_ARCHIVE[$svc_key]}"
    handled=$((handled + 1))

    case "$strategy" in
      file)
        src_tar="$(resolve_path_spec "$archive_spec" 0)" || return $?
        sha256="$(sha256sum "$src_tar" | awk '{print $1}')" || return $?
        oci_key="$(oci_key_for "$svc_key" "$sha256")"
        upload_oci_if_missing "$svc_key" "$src_tar" "$sha256" || return $?
        printf '%s\t%s\toci\t%s\t%s\t%s\n' \
          "$svc_key" "$image_ref" "$oci_key" "$sha256" "$archive_spec" >> "$LOCAL_IMAGES_TSV"
        ;;
      save)
        image_id="$(get_local_image_id "$image_ref")"
        cache_hit=0
        if [[ -n "$image_id" ]]; then
          cached_entry="$(lookup_oci_save_cache "$svc_key" "$image_id" || true)"
          if [[ -n "$cached_entry" ]]; then
            cached_sha="${cached_entry%%$'\t'*}"
            cached_key="${cached_entry#*$'\t'}"
            cached_base="${cached_key#images/}"
            if [[ "$cached_sha" =~ ^[0-9a-f]{64}$ && "$cached_key" == "$(oci_key_for "$svc_key" "$cached_sha")" ]]; then
              check_rc=0
              check_remote_oci_status "$cached_base" || check_rc=$?
              if [[ "$REMOTE_OCI_STATUS" == "present" ]]; then
                printf 'Image unchanged (id %s) and already present remotely, skipping save & upload: %s\n' "${image_id:0:12}" "$cached_key"
                printf '%s\t%s\toci\t%s\t%s\t-\n' \
                  "$svc_key" "$image_ref" "$cached_key" "$cached_sha" >> "$LOCAL_IMAGES_TSV"
                cache_hit=1
              elif [[ "$REMOTE_OCI_STATUS" == "error" ]]; then
                printf 'ERROR: rclone lsf failed (exit %d) checking %s\n' "$check_rc" "$cached_key" >&2
                return "$check_rc"
              fi
            fi
          fi
        fi

        if (( cache_hit == 0 )); then
          src_tar="${STAGE}/oci/${svc_key}.oci.tar"
          rm -f -- "$src_tar"
          printf 'Saving local image %s (%s)\n' "$svc_key" "$image_ref"
          podman save --format oci-archive -o "$src_tar" "$image_ref" || return $?
          sha256="$(sha256sum "$src_tar" | awk '{print $1}')" || return $?
          oci_key="$(oci_key_for "$svc_key" "$sha256")"
          upload_oci_if_missing "$svc_key" "$src_tar" "$sha256" || return $?
          rm -f -- "$src_tar"
          if [[ -n "$image_id" ]]; then
            update_oci_save_cache "$svc_key" "$image_id" "$sha256" "$oci_key" || return $?
          fi
          printf '%s\t%s\toci\t%s\t%s\t-\n' \
            "$svc_key" "$image_ref" "$oci_key" "$sha256" >> "$LOCAL_IMAGES_TSV"
        fi
        ;;
      skip)
        printf 'Skipping local OCI upload for service %s (%s)\n' "$svc_key" "$image_ref"
        printf '%s\t%s\tnone\t-\t-\t-\n' "$svc_key" "$image_ref" >> "$LOCAL_IMAGES_TSV"
        ;;
    esac
  done

  if (( handled == 0 )); then
    printf 'No local OCI images configured\n'
  fi
}

# -----------------------------------------------------------------------------
# Step 2: Dump databases
# -----------------------------------------------------------------------------
# pg_run <container> <password_env> <command...>: run a Postgres client command
# in the container, with the password from the container's own environment
pg_run() {
  local container="$1"
  shift
  podman exec "$container" sh -c \
    'pw="$(printenv "$1" 2>/dev/null || true)"; shift; PGPASSWORD="$pw" exec "$@"' _ "$@"
}

# The volume of a Postgres server is not in the backup, only the dumps are. So a
# database without a [backup.databases] entry would be lost without a word.
check_undeclared_databases() {
  local i j container user pw_env db_name listed found
  local -a undeclared=()
  local -A seen=()

  for i in "${!DB_PG_IDS[@]}"; do
    container="${DB_PG_CONTAINERS[$i]}"
    if [[ -n "${seen[$container]+x}" ]]; then
      continue
    fi
    seen["$container"]=1
    user="${DB_PG_USERS[$i]}"
    pw_env="${DB_PG_PW_ENVS[$i]}"
    listed="$(pg_run "$container" "$pw_env" psql -w -AtX -U "$user" -d "${DB_PG_NAMES[$i]}" \
      -c 'SELECT datname FROM pg_database WHERE NOT datistemplate ORDER BY 1')" || return $?
    undeclared=()
    while IFS= read -r db_name; do
      [[ -n "$db_name" ]] || continue
      for j in "${!DB_PG_IDS[@]}"; do
        if [[ "${DB_PG_CONTAINERS[$j]}" == "$container" && "${DB_PG_NAMES[$j]}" == "$db_name" ]]; then
          continue 2
        fi
      done
      if [[ "$db_name" == postgres ]]; then
        # Every server has this one; it only matters when someone put tables in it
        found="$(pg_run "$container" "$pw_env" psql -w -AtX -U "$user" -d postgres -c \
          "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
           WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f')
             AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg\\_%'
             AND NOT EXISTS (SELECT 1 FROM pg_depend d
               WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')")" || return $?
        if [[ "$found" == 0 ]]; then
          continue
        fi
      fi
      undeclared+=("'${db_name}'")
    done <<< "$listed"
    if (( ${#undeclared[@]} > 0 )); then
      printf "ERROR: Postgres container '%s' has databases that would not be in this backup: %s\n" \
        "$container" "${undeclared[*]}" >&2
      printf 'Add a [backup.databases.<id>] entry for each one to makeshack.toml and run makeshack apply, or drop those you do not need. Nothing was backed up.\n' >&2
      return 1
    fi
  done
}

# Save the server's roles, which pg_dump leaves out, and the database's owner.
# This holds password hashes: it must only ever go into the encrypted archive.
dump_postgres_roles() {
  local db_id="$1" container="$2" user="$3" db_name="$4" pw_env="$5"
  local superuser
  local -a args=(--roles-only)

  superuser="$(pg_run "$container" "$pw_env" psql -w -AtX -U "$user" -d "$db_name" \
    -c 'SELECT rolsuper FROM pg_roles WHERE rolname = current_user')" || return $?
  if [[ "$superuser" == f ]]; then
    # Only a superuser can read password hashes
    args+=(--no-role-passwords)
    PENDING_WARNINGS+=("Postgres user '${user}' is not a superuser, so this backup has the roles of container '${container}' without their passwords")
  fi
  {
    pg_run "$container" "$pw_env" pg_dumpall -w -U "$user" -l "$db_name" "${args[@]}" || return $?
    pg_run "$container" "$pw_env" psql -w -AtX -U "$user" -d "$db_name" -c \
      "SELECT format('ALTER DATABASE %I OWNER TO %I;', datname, pg_get_userbyid(datdba)) FROM pg_database WHERE datname = current_database()" || return $?
  } | gzip -c > "${PAYLOAD}/databases/${db_id}.roles.gz"
}

step_dump_databases() {
  local i j db_id container user db_name pw_env dumped=0
  local -a dump_argv=()

  check_undeclared_databases || return $?

  for i in "${!DB_PG_IDS[@]}"; do
    db_id="${DB_PG_IDS[$i]}"
    container="${DB_PG_CONTAINERS[$i]}"
    user="${DB_PG_USERS[$i]}"
    db_name="${DB_PG_NAMES[$i]}"
    pw_env="${DB_PG_PW_ENVS[$i]}"
    dumped=$((dumped + 1))
    printf 'Dumping Postgres database %s from container %s\n' "$db_id" "$container"
    podman exec "$container" sh -c \
      'PGPASSWORD="$(printenv "$1" 2>/dev/null || true)" pg_dump -U "$2" -d "$3"' \
      _ "$pw_env" "$user" "$db_name" \
      | gzip -c > "${PAYLOAD}/databases/${db_id}.sql.gz" || return $?
    dump_postgres_roles "$db_id" "$container" "$user" "$db_name" "$pw_env" || return $?
  done

  for i in "${!DB_CMD_IDS[@]}"; do
    db_id="${DB_CMD_IDS[$i]}"
    container="${DB_CMD_CONTAINERS[$i]}"
    dump_argv=()
    for j in "${!DB_CMD_DUMP_IDS[@]}"; do
      if [[ "${DB_CMD_DUMP_IDS[$j]}" == "$db_id" ]]; then
        dump_argv+=("${DB_CMD_DUMP_ARGS[$j]}")
      fi
    done
    dumped=$((dumped + 1))
    printf 'Dumping command database %s from container %s\n' "$db_id" "$container"
    podman exec "$container" "${dump_argv[@]}" \
      | gzip -c > "${PAYLOAD}/databases/${db_id}.dump.gz" || return $?
  done

  if (( dumped == 0 )); then
    printf 'No databases configured\n'
  fi
}

# Print the drop-in directories Quadlet reads for a unit, highest precedence
# first: app-web.container uses app-web.container.d, app-.container.d, container.d.
unit_dropin_dirs() {
  local stem="${1%.*}" type="${1##*.}"
  printf '%s.%s.d\n' "$stem" "$type"
  while [[ "$stem" == *-* ]]; do
    stem="${stem%-*}"
    printf '%s-.%s.d\n' "$stem" "$type"
  done
  printf '%s.d\n' "$type"
}

# Copy the user's Quadlet drop-ins for the declared units into the payload.
copy_quadlet_dropins() {
  local unit dir src dest
  local -A seen=()

  for unit in "${UNITS[@]}"; do
    while IFS= read -r dir; do
      if [[ -n "${seen[$dir]+x}" ]]; then
        continue
      fi
      seen["$dir"]=1
      for src in "${QUADLET_DIR}/${dir}/"*.conf; do
        dest="${PAYLOAD}/files/quadlets/${dir}/${src##*/}"
        if [[ -f "$src" ]]; then
          mkdir -p -- "${dest%/*}" || return $?
          cp -p -- "$src" "$dest" || return $?
        elif [[ -L "$src" && "$(readlink -f -- "$src")" == /dev/null ]]; then
          # A link to /dev/null masks a drop-in of the same name; so does an empty file
          mkdir -p -- "${dest%/*}" || return $?
          : > "$dest" || return $?
          chmod 644 -- "$dest" || return $?
        elif [[ -L "$src" && ! -e "$src" ]]; then
          PENDING_WARNINGS+=("Quadlet drop-in is a broken symlink and is not in this backup: ${src}")
        fi
      done
    done < <(unit_dropin_dirs "$unit")
  done
}

# -----------------------------------------------------------------------------
# Step 3: Export volumes, files, units, script, and metadata
# -----------------------------------------------------------------------------
# Set PATH_OWNER_TEST to a find test for files whose owner or group containers
# can't see: those that belong to other users of this server.
PATH_OWNER_TEST=()
load_path_owner_test() {
  local kind map inside outside count
  for kind in uid gid; do
    map="$(podman unshare cat "/proc/self/${kind}_map")" || return $?
    PATH_OWNER_TEST+=(${PATH_OWNER_TEST[@]+-o} "(")
    while read -r inside outside count; do
      # No range starts at 0: that would be root, who has no user namespace here
      [[ "$inside" =~ ^[0-9]+$ && "$outside" =~ ^[1-9][0-9]*$ && "$count" =~ ^[1-9][0-9]*$ ]] || return 1
      PATH_OWNER_TEST+=(! "(" "-${kind}" "+$((outside - 1))" "-${kind}" "-$((outside + count))" ")")
    done <<< "$map"
    PATH_OWNER_TEST+=(")")
  done
}

# archive_path <path> <archive> <directory> <entry>: save a file or folder.
# A path that is itself a link is followed; links inside a folder stay links.
# When containers can see all its owners, save them the way containers do, and
# mark that with a .owners file. Otherwise everything is restored as this user.
archive_path() {
  local path="$1" archive="$2" dir="$3" entry="$4" rc=0
  local -a tar_cmd=(tar) follow=()

  if [[ "$entry" != . ]]; then
    follow=(--dereference) # a single file
  fi
  if (( ${#PATH_OWNER_TEST[@]} > 0 )) && [[ -z "$(find -H "$path" "(" "${PATH_OWNER_TEST[@]}" ")" -print -quit 2>/dev/null)" ]]; then
    tar_cmd=(podman unshare tar --numeric-owner)
    : > "${archive%.tar.gz}.owners" || return $?
  fi
  "${tar_cmd[@]}" ${follow[@]+"${follow[@]}"} -czf "$archive" -C "$dir" -- "$entry" || rc=$?
  if (( rc == 1 )); then
    # The archive is complete, but a file changed while tar was reading it
    PENDING_WARNINGS+=("Files changed while they were being saved, so their copies in this backup may be damaged: ${path}. ${LOG_FILE} names them")
    return 0
  fi
  return "$rc"
}

step_export_volumes_and_configs() {
  local i vol_key vol_name sf ef resolved base parent idx_str rel path_spec unit
  local svc_key container image_ref expected_repo digest_ref
  local podman_ver host_name mountpoint restore_script
  local -a sum_files=()
  local d f

  # Volumes (excluded volumes were already rejected if duplicated in volume)
  for i in "${!VOL_KEYS[@]}"; do
    vol_key="${VOL_KEYS[$i]}"
    vol_name="${VOL_NAMES[$vol_key]}"
    printf 'Exporting volume %s (%s)\n' "$vol_key" "$vol_name"
    podman volume export "$vol_name" | gzip -c > "${PAYLOAD}/volumes/${vol_key}.tar.gz" || return $?
    # The export leaves out the owner and mode of the volume's top folder
    mountpoint="$(podman volume inspect --format '{{.Mountpoint}}' "$vol_name")" || return $?
    podman unshare stat -c '%u:%g %a' -- "$mountpoint" > "${PAYLOAD}/volumes/${vol_key}.owner" || return $?
  done

  # files/stack/
  cp -- "$SPEC_FILE" "${PAYLOAD}/files/stack/backup.spec" || return $?
  cp -- "$PUBKEY" "${PAYLOAD}/files/stack/backup.pub" || return $?
  cp -- "$BACKUP_ENV" "${PAYLOAD}/files/stack/backup.env" || return $?
  for sf in "${STACK_FILES[@]}"; do
    [[ -f "${STACK_CFG}/${sf}" ]] || {
      printf 'ERROR: Missing stack_file: %s/%s\n' "$STACK_CFG" "$sf" >&2
      return 1
    }
    cp -p -- "${STACK_CFG}/${sf}" "${PAYLOAD}/files/stack/${sf}" || return $?
  done
  if [[ "$INCLUDE_RCLONE_CONF" == "true" ]]; then
    cp -- "$RCLONE_CONF" "${PAYLOAD}/files/stack/rclone.conf" || return $?
  fi

  # meta/paths.tsv (populated from env_file and path entries)
  local paths_raw="${STAGE}/paths_raw.tsv"
  : > "$paths_raw"

  # files/env/<index>-<basename>
  for i in "${!ENV_FILES[@]}"; do
    ef="${ENV_FILES[$i]}"
    resolved="$(resolve_path_spec "$ef" 0)" || return $?
    [[ -f "$resolved" ]] || {
      printf 'ERROR: Missing env_file: %s (from %s)\n' "$resolved" "$ef" >&2
      return 1
    }
    base="$(basename -- "$resolved")"
    printf -v idx_str '%03d' "$i"
    rel="files/env/${idx_str}-${base}"
    cp -- "$resolved" "${PAYLOAD}/${rel}" || return $?
    printf '%s\tfile\t%s\n' "$rel" "$ef" >> "$paths_raw"
  done

  # files/paths/<index>.tar.gz
  if (( ${#BACKUP_PATHS[@]} > 0 )) && ! load_path_owner_test; then
    PATH_OWNER_TEST=()
    PENDING_WARNINGS+=("Could not read this user's container user IDs, so the owners of files in backup paths are not saved")
  fi
  for i in "${!BACKUP_PATHS[@]}"; do
    path_spec="${BACKUP_PATHS[$i]}"
    resolved="$(resolve_path_spec "$path_spec" 0)" || return $?
    if [[ "$resolved" != "/" && "$resolved" == */ ]]; then
      resolved="${resolved%/}"
    fi
    printf -v idx_str '%03d' "$i"
    rel="files/paths/${idx_str}.tar.gz"
    if [[ -d "$resolved" ]]; then
      archive_path "$resolved" "${PAYLOAD}/${rel}" "$resolved" . || return $?
      printf '%s\tdir\t%s\n' "$rel" "$path_spec" >> "$paths_raw"
    elif [[ -f "$resolved" ]]; then
      parent="$(dirname -- "$resolved")"
      base="$(basename -- "$resolved")"
      archive_path "$resolved" "${PAYLOAD}/${rel}" "$parent" "$base" || return $?
      printf '%s\tfile\t%s\n' "$rel" "$path_spec" >> "$paths_raw"
    else
      printf 'ERROR: Missing backup path: %s (from %s)\n' "$resolved" "$path_spec" >&2
      return 1
    fi
  done

  LC_ALL=C sort "$paths_raw" > "${PAYLOAD}/meta/paths.tsv" || return $?

  # files/quadlets/
  for unit in "${UNITS[@]}"; do
    cp -p -- "${QUADLET_DIR}/${unit}" "${PAYLOAD}/files/quadlets/${unit}" || return $?
  done
  copy_quadlet_dropins || return $?

  # files/systemd-user/
  if [[ -f "${USER_SYSTEMD_DIR}/stack-backup.service" ]]; then
    cp -p -- "${USER_SYSTEMD_DIR}/stack-backup.service" "${PAYLOAD}/files/systemd-user/stack-backup.service" || return $?
  fi
  if [[ -f "${USER_SYSTEMD_DIR}/stack-backup.timer" ]]; then
    cp -p -- "${USER_SYSTEMD_DIR}/stack-backup.timer" "${PAYLOAD}/files/systemd-user/stack-backup.timer" || return $?
  fi

  # bin/stack-backup.sh (copy of running script)
  [[ -f "$SCRIPT_PATH" ]] || {
    printf 'ERROR: Could not locate running script at %s\n' "$SCRIPT_PATH" >&2
    return 1
  }
  cp -- "$SCRIPT_PATH" "${PAYLOAD}/bin/stack-backup.sh" || return $?

  # bin/stack-restore.sh, so a restore does not depend on a download
  restore_script="${SCRIPT_PATH%/*}/stack-restore.sh"
  if [[ -f "$restore_script" ]]; then
    cp -- "$restore_script" "${PAYLOAD}/bin/stack-restore.sh" || return $?
  else
    PENDING_WARNINGS+=("This backup has no copy of stack-restore.sh, because ${restore_script} is missing. Run setup-backup.sh again to install it")
  fi

  # meta/images.tsv
  local images_raw="${STAGE}/images_raw.tsv"
  cp -- "$LOCAL_IMAGES_TSV" "$images_raw" || return $?

  for svc_key in "${SVC_KEYS[@]}"; do
    if [[ -n "${IMG_LOCAL_STRATEGY[$svc_key]+x}" ]]; then
      continue
    fi
    container="${SVC_CONTAINERS[$svc_key]}"
    image_ref="${SVC_IMAGES[$svc_key]}"
    expected_repo="$(extract_image_repo "$image_ref")"
    digest_ref="$(resolve_repo_digest "$container" "$expected_repo")"
    if [[ -n "$digest_ref" ]]; then
      printf '%s\t%s\tdigest\t%s\t-\t-\n' "$svc_key" "$image_ref" "$digest_ref" >> "$images_raw"
    else
      printf '%s\t%s\tnone\t-\t-\t-\n' "$svc_key" "$image_ref" >> "$images_raw"
    fi
  done

  if [[ -n "$CADDY_IMAGE" ]]; then
    expected_repo="$(extract_image_repo "$CADDY_IMAGE")"
    digest_ref="$(resolve_repo_digest "caddy" "$expected_repo")"
    if [[ -n "$digest_ref" ]]; then
      printf 'caddy\t%s\tdigest\t%s\t-\t-\n' "$CADDY_IMAGE" "$digest_ref" >> "$images_raw"
    else
      printf 'caddy\t%s\tnone\t-\t-\t-\n' "$CADDY_IMAGE" >> "$images_raw"
    fi
  fi

  LC_ALL=C sort "$images_raw" > "${PAYLOAD}/meta/images.tsv" || return $?

  # meta/format.txt
  host_name="$(hostname)" || return $?
  podman_ver="$(podman --version)" || return $?
  {
    printf 'format_version=%s\n' "$FORMAT_VERSION"
    printf 'spec_version=%s\n' "$SPEC_VERSION"
    printf 'timestamp=%s\n' "$STAMP"
    printf 'hostname=%s\n' "$host_name"
    printf 'podman=%s\n' "$podman_ver"
  } > "${PAYLOAD}/meta/format.txt" || return $?

  # meta/checksums.sha256
  local find_list="${STAGE}/sum_files.nul"
  for d in databases volumes files bin; do
    if [[ -d "${PAYLOAD}/${d}" ]]; then
      (cd "$PAYLOAD" && find "$d" -type f -print0) > "$find_list" || return $?
      while IFS= read -r -d '' f; do
        sum_files+=("${f#./}")
      done < "$find_list"
    fi
  done
  rm -f -- "$find_list"
  sum_files+=("meta/images.tsv" "meta/paths.tsv")

  (
    cd "$PAYLOAD" || exit $?
    LC_ALL=C sha256sum "${sum_files[@]}" | LC_ALL=C sort
  ) > "${PAYLOAD}/meta/checksums.sha256" || return $?
}

# -----------------------------------------------------------------------------
# Step 4: Encrypt and upload bundle
# -----------------------------------------------------------------------------
step_encrypt_and_upload_bundle() {
  tar -cf - -C "$PAYLOAD" . | age -R "$PUBKEY" > "$ARCHIVE" || return $?
  rclone --config "$RCLONE_CONF" copyto "$ARCHIVE" \
    "${REMOTE}:${BACKUP_BUCKET}/backups/stack-${STAMP}.tar.age" || return $?
}

run_step "[1/4] Checking / uploading local OCI images" step_check_upload_images
run_step "[2/4] Dumping databases" step_dump_databases
run_step "[3/4] Exporting volumes, configs & metadata" step_export_volumes_and_configs
run_step "[4/4] Encrypting & uploading backup archive" step_encrypt_and_upload_bundle

for warning in "${PENDING_WARNINGS[@]}"; do
  printf 'WARN %s\n' "$warning" >&2
done

ARCHIVE_SIZE="$(du -h "$ARCHIVE" | cut -f1)"
TOTAL_DUR="$(human_dur "$((SECONDS - RUN_STARTED))")"
print_ok "Backup complete: ${REMOTE}:${BACKUP_BUCKET}/backups/stack-${STAMP}.tar.age (${ARCHIVE_SIZE}, ${TOTAL_DUR})"
