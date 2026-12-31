#!/usr/bin/env bash
# =============================================================================
# stack-restore.sh — Makeshack Generic Clean-Room Restore Script (v0.2.0)
#
# Restores any v0.2.0 backup archive strictly from its embedded
# files/stack/backup.spec (schema 1). Zero dependency on makeshack, jq, or
# python3 — uses stock Linux tools only.
# =============================================================================

set -euo pipefail
umask 077

EXPECTED_FORMAT_VERSION="2"
EXPECTED_SPEC_VERSION="1"

VERBOSE=false
FORCE=false
[[ "${MAKESHACK_VERBOSE:-0}" == "1" ]] && VERBOSE=true

usage() {
  printf 'Usage: %s [-v|--verbose] [--force] <backup.tar.age> <age-private-key-file> [rclone-conf]\n' "$0"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -v|--verbose)
      VERBOSE=true
      shift
      ;;
    --force)
      FORCE=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      printf 'Unknown option: %s\n' "$1" >&2
      usage >&2
      exit 1
      ;;
    *)
      break
      ;;
  esac
done

if (( $# < 2 || $# > 3 )); then
  usage >&2
  exit 1
fi

ARCHIVE="$1"
KEY_FILE="$2"
RCLONE_CONF_ARG="${3:-}"

RUN_STARTED=$SECONDS
LOG_DIR="${HOME}/.cache/stack"
LOG_FILE="${LOG_DIR}/stack-restore.log"
RESUME_FILE="${LOG_DIR}/stack-restore.resume"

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

STEP_ACTIVE=false
STEP_LABEL=""
WORK=""
declare -a PENDING_WARNINGS=()

# Steps log their output, so they queue warnings here. They are shown as soon
# as the step ends, or right after its error if it fails.
print_pending_warnings() {
  local w
  for w in "${PENDING_WARNINGS[@]}"; do
    print_warn "$w"
  done
  PENDING_WARNINGS=()
}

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
  if (( rc != 0 )); then
    print_pending_warnings
  fi
  if [[ -n "$WORK" ]]; then
    rm -rf "$WORK"
  fi
}

run_step() {
  local label="$1"
  shift
  local start=$SECONDS rc=0 dur

  if [[ "$VERBOSE" == true ]]; then
    printf '==> %s\n' "$label"
    "$@"
    print_pending_warnings
    return 0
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
    print_pending_warnings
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
# Validation & parsing helpers (never source or eval config/metadata files)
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
  local ctx="$3"
  if [[ ! "$val" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ || "$val" == *".."* ]]; then
    die "${ctx}: invalid ${field}: ${val}"
  fi
}

validate_env_name() {
  local field="$1"
  local val="$2"
  local ctx="$3"
  if [[ ! "$val" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    die "${ctx}: invalid ${field}: ${val}"
  fi
}

validate_non_empty() {
  local field="$1"
  local val="$2"
  local ctx="$3"
  if [[ -z "$val" ]]; then
    die "${ctx}: ${field} must not be empty"
  fi
}

validate_bool() {
  local field="$1"
  local val="$2"
  local ctx="$3"
  if [[ "$val" != "true" && "$val" != "false" ]]; then
    die "${ctx}: invalid ${field} (expected true|false): ${val}"
  fi
}

validate_uint() {
  local field="$1"
  local val="$2"
  local ctx="$3"
  if [[ ! "$val" =~ ^[0-9]+$ ]]; then
    die "${ctx}: invalid ${field} (expected unsigned integer): ${val}"
  fi
}

validate_uint_min() {
  local field="$1"
  local val="$2"
  local min="$3"
  local ctx="$4"
  validate_uint "$field" "$val" "$ctx"
  if (( 10#$val < min )); then
    die "${ctx}: invalid ${field} (expected >= ${min}): ${val}"
  fi
}

validate_uint_range() {
  local field="$1"
  local val="$2"
  local min="$3"
  local max="$4"
  local ctx="$5"
  validate_uint "$field" "$val" "$ctx"
  if (( 10#$val < min || 10#$val > max )); then
    die "${ctx}: invalid ${field} (expected ${min}..${max}): ${val}"
  fi
}

has_dotdot_segment() {
  local p="$1"
  [[ "/${p}/" == *"/../"* ]]
}

validate_path_spec() {
  local field="$1"
  local val="$2"
  local ctx="$3"
  if [[ -z "$val" ]]; then
    die "${ctx}: ${field} must not be empty"
  fi
  if [[ "$val" == *\\* ]]; then
    die "${ctx}: ${field} must not contain '\\': ${val}"
  fi
  if [[ "$val" != /* && "$val" != %h/* ]]; then
    die "${ctx}: ${field} must be absolute or start with %h/: ${val}"
  fi
  if [[ "$val" == "%h/" ]]; then
    die "${ctx}: ${field} must not be empty after %h/"
  fi
  if has_dotdot_segment "$val"; then
    die "${ctx}: ${field} must not contain '..' segments: ${val}"
  fi
}

resolve_path_spec() {
  local val="$1"
  local ctx="$2"
  local resolved
  if [[ "$val" == %h/* ]]; then
    resolved="${HOME}/${val#%h/}"
  else
    resolved="$val"
  fi
  if has_dotdot_segment "$resolved"; then
    die "${ctx}: resolved path contains '..' segment: ${resolved}"
  fi
  printf '%s\n' "$resolved"
}

require_cols() {
  local tag="$1"
  local expected="$2"
  local ctx="$3"
  if (( ${#COLS[@]} != expected )); then
    die "${ctx}: '${tag}' expects ${expected} tab-separated columns, got ${#COLS[@]}"
  fi
}

validate_regular_file() {
  local path="$1"
  local label="$2"
  if [[ -L "$path" ]]; then
    die "${label} must not be a symlink: ${path}"
  fi
  if [[ ! -f "$path" ]]; then
    die "Missing ${label}: ${path}"
  fi
}

normalize_entry_name() {
  local p="/$1/"
  while [[ "$p" == *"/./"* ]]; do p="${p//\/.\//\/}"; done
  while [[ "$p" == *"//"* ]]; do p="${p//\/\//\/}"; done
  p="${p#/}"
  NORMALIZED_ENTRY="${p%/}"
}

# Pre-validate a tar archive (.tar or .tar.gz) before extraction.
#
# With links=any, symlinks may point anywhere, because backed-up directories
# legitimately contain absolute and '../' links. That is safe only because no
# entry may be extracted *through* a symlink from the same archive (checked
# below), so a link can never redirect a write outside the destination.
validate_tar_archive() {
  local archive="$1"
  local mode="$2"
  local label="$3"
  local links="${4:-strict}"
  local list_flag="-tf"
  local verb_flag="-tvf"
  local list_tmp="${WORK}/tar-list.tmp"
  local verb_tmp="${WORK}/tar-verb.tmp"
  local entry line ftype target rest ancestor i=0
  local -a entries=()
  local -A symlinks=() dirs=()

  if [[ "$mode" == "gzip" ]]; then
    list_flag="-tzf"
    verb_flag="-tvzf"
  fi

  tar "$list_flag" "$archive" > "$list_tmp" || die "Failed to list ${label}: ${archive}"
  tar "$verb_flag" "$archive" > "$verb_tmp" || die "Failed to inspect ${label}: ${archive}"

  while IFS= read -r entry; do
    if [[ "$entry" == /* ]]; then
      die "Unsafe absolute path in ${label}: ${entry}"
    fi
    if has_dotdot_segment "$entry"; then
      die "Unsafe '..' path component in ${label}: ${entry}"
    fi
    normalize_entry_name "$entry"
    entries+=("$NORMALIZED_ENTRY")
  done < "$list_tmp"

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    ftype="${line:0:1}"
    # Both listings print one line per entry in the same order.
    if (( i >= ${#entries[@]} )); then
      die "Inconsistent tar listings for ${label}"
    fi
    entry="${entries[$i]}"
    i=$((i + 1))
    case "$ftype" in
      -)
        ;;
      d)
        if [[ -n "$entry" ]]; then
          dirs["$entry"]=1
        fi
        ;;
      l)
        if [[ -z "$entry" ]]; then
          die "Unsafe symlink at archive root in ${label}: ${line}"
        fi
        symlinks["$entry"]=1
        if [[ "$links" == "any" ]]; then
          continue
        fi
        if [[ "$line" != *" -> "* ]]; then
          die "Malformed symlink entry in ${label}: ${line}"
        fi
        target="${line#* -> }"
        if [[ -z "$target" || "$target" == /* ]] || has_dotdot_segment "$target"; then
          die "Unsafe symlink target in ${label}: ${line}"
        fi
        rest="${line##* -> }"
        if [[ -z "$rest" || "$rest" == /* ]] || has_dotdot_segment "$rest"; then
          die "Unsafe symlink target in ${label}: ${line}"
        fi
        ;;
      h)
        if [[ "$line" != *" link to "* ]]; then
          die "Malformed hardlink entry in ${label}: ${line}"
        fi
        target="${line#* link to }"
        if [[ -z "$target" || "$target" == /* ]] || has_dotdot_segment "$target"; then
          die "Unsafe hardlink target in ${label}: ${line}"
        fi
        rest="${line##* link to }"
        if [[ -z "$rest" || "$rest" == /* ]] || has_dotdot_segment "$rest"; then
          die "Unsafe hardlink target in ${label}: ${line}"
        fi
        ;;
      b|c|p|s)
        die "Forbidden special file type '${ftype}' in ${label}: ${line}"
        ;;
      *)
        die "Unsupported tar entry type '${ftype}' in ${label}: ${line}"
        ;;
    esac
  done < "$verb_tmp"

  if (( i != ${#entries[@]} )); then
    die "Inconsistent tar listings for ${label}"
  fi
  for entry in "${entries[@]}"; do
    ancestor="$entry"
    while [[ "$ancestor" == */* ]]; do
      ancestor="${ancestor%/*}"
      if [[ -n "${symlinks[$ancestor]+x}" ]]; then
        die "Unsafe entry below symlink '${ancestor}' in ${label}: ${entry}"
      fi
      dirs["$ancestor"]=1
    done
  done
  ARCHIVE_DIRS=("${!dirs[@]}")

  rm -f -- "$list_tmp" "$verb_tmp"
}

# Whether a volume archive has a symlink that leads above the volume's top
# folder, which 'podman volume import' refuses. Like Podman, this looks only at
# the names, and counts an absolute target from the link's own folder.
has_escaping_symlink() {
  local found
  found="$(tar --numeric-owner -tvzf "$1" | awk '
    /^l/ {
      sub(/^[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ /, "")
      if (split($0, link, " -> ") != 2) { found = 1; next } # unclear: assume so
      depth = -1
      n = split(link[1], part, "/")
      for (i = 1; i <= n; i++) if (part[i] != "" && part[i] != ".") depth++
      n = split(link[2], part, "/")
      for (i = 1; i <= n; i++) {
        if (part[i] == "..") { if (--depth < 0) found = 1 }
        else if (part[i] != "" && part[i] != ".") depth++
      }
    }
    END { print found + 0 }')" || die "Failed to inspect volume archive: $1"
  [[ "$found" == 1 ]]
}

# Find symlinks on disk where the archive (ARCHIVE_DIRS) has a real directory.
# Extraction must not write through them: refuse, or with --force queue them
# for removal, the same as for the destination directory itself.
# has_saved_owners <archive path>: whether a files/paths/* archive holds owners
# as containers see them. Archives from older runners do not.
has_saved_owners() {
  [[ -f "${EXTRACT}/${1%.tar.gz}.owners" ]]
}

# can_write <path> <archive path> <tests...>: whether this user can replace it.
# With saved owners it may belong to a container user, so ask in its namespace,
# with the test of a shell: /usr/bin/test on Ubuntu 26.04 only looks at the mode.
# shellcheck disable=SC2016
can_write() {
  local target="$1" rel="$2" t
  shift 2
  for t in "$@"; do
    if ! test "$t" "$target" && ! { has_saved_owners "$rel" && podman unshare sh -c 'test "$1" "$2"' _ "$t" "$target"; }; then
      return 1
    fi
  done
}

check_stale_dir_links() {
  local dest="$1"
  local rel="$2"
  local d prefix rest
  local -A disk_links=()

  if [[ -L "$dest" ]]; then
    return 0 # replaced as a whole with --force, refused earlier without it
  fi
  if has_saved_owners "$rel" && [[ -d "$dest" ]]; then
    # Links in folders of container users are only visible in their namespace
    podman unshare find "$dest" -type l -print0 > "${WORK}/disk-links.tmp" || die "Could not inspect ${dest} (from ${rel})"
    while IFS= read -r -d '' prefix; do
      disk_links["$prefix"]=1
    done < "${WORK}/disk-links.tmp"
    rm -f -- "${WORK}/disk-links.tmp"
  fi
  for d in "${ARCHIVE_DIRS[@]}"; do
    prefix="$dest"
    rest="${d}/"
    while [[ -n "$rest" ]]; do
      prefix="${prefix%/}/${rest%%/*}"
      rest="${rest#*/}"
      if [[ -L "$prefix" || -n "${disk_links[$prefix]+x}" ]]; then
        if [[ "$FORCE" != true ]]; then
          die "Refusing to extract directory through symlink without --force: ${prefix} (from ${rel})"
        fi
        STALE_DIR_LINKS+=("$prefix")
        break # anything deeper is outside the destination
      fi
    done
  done
}

check_dir_writability() {
  local target="$1"
  local label="$2"
  local probe

  if [[ -L "$target" ]]; then
    # When --force replaces a symlink with a directory, we only need write access to its parent.
    probe="$(dirname -- "$target")"
    while [[ ! -e "$probe" && "$probe" != "/" ]]; do
      probe="$(dirname -- "$probe")"
    done
    if [[ ! -d "$probe" || ! -w "$probe" || ! -x "$probe" ]]; then
      die "Cannot restore ${label}: parent directory is not writable by current user: ${probe} for target ${target} (create/chown it first or run as the owning user)"
    fi
    return 0
  fi

  if [[ -e "$target" ]]; then
    if [[ ! -d "$target" ]]; then
      die "Cannot restore ${label}: ${target} exists and is not a directory"
    fi
    if ! can_write "$target" "$label" -w -x; then
      die "Cannot restore ${label}: directory is not writable by current user: ${target} (create/chown it first or run as the owning user)"
    fi
    return 0
  fi

  probe="$(dirname -- "$target")"
  while [[ ! -e "$probe" && "$probe" != "/" ]]; do
    probe="$(dirname -- "$probe")"
  done
  if [[ ! -d "$probe" || ! -w "$probe" || ! -x "$probe" ]]; then
    die "Cannot restore ${label}: parent directory is not writable by current user: ${probe} for target ${target} (create/chown it first or run as the owning user)"
  fi
}

check_file_writability() {
  local target="$1"
  local label="$2"
  local probe

  if [[ -L "$target" ]]; then
    # Replacing a symlink via cp --remove-destination or mv -f only needs write access to its parent.
    probe="$(dirname -- "$target")"
    while [[ ! -e "$probe" && "$probe" != "/" ]]; do
      probe="$(dirname -- "$probe")"
    done
    if [[ ! -d "$probe" || ! -w "$probe" || ! -x "$probe" ]]; then
      die "Cannot restore ${label}: parent directory is not writable by current user: ${probe} for target ${target} (create/chown it first or run as the owning user)"
    fi
    return 0
  fi

  if [[ -e "$target" ]]; then
    if [[ -d "$target" ]]; then
      die "Cannot restore ${label}: ${target} exists and is a directory"
    fi
    if ! can_write "$target" "$label" -w; then
      die "Cannot restore ${label}: target file is not writable by current user: ${target} (create/chown it first or run as the owning user)"
    fi
    return 0
  fi

  probe="$(dirname -- "$target")"
  while [[ ! -e "$probe" && "$probe" != "/" ]]; do
    probe="$(dirname -- "$probe")"
  done
  if [[ ! -d "$probe" || ! -w "$probe" || ! -x "$probe" ]]; then
    die "Cannot restore ${label}: parent directory is not writable by current user: ${probe} for target ${target} (create/chown it first or run as the owning user)"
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
# Parsed archive state
# -----------------------------------------------------------------------------
SPEC_SCHEMA=""
REMOTE=""
INCLUDE_RCLONE_CONF="true"
INCLUDE_RCLONE_CONF_SEEN=false
CADDY_IMAGE=""

declare -a SVC_KEYS=()
declare -A SVC_CONTAINERS=()
declare -A CONTAINER_TO_SVC=()

declare -a VOL_KEYS=()
declare -A VOL_NAMES=()
declare -A EXCLUDED_VOLS=()

declare -a STACK_FILES=()
declare -a UNITS=()
declare -a QUADLET_FILES=() # relative to files/quadlets: units and <dir>.d/*.conf drop-ins

declare -A IMG_LOCAL_SVC_SEEN=()
declare -A IMG_LOCAL_KEY_SEEN=()

declare -a DB_PG_IDS=()
declare -a DB_PG_CONTAINERS=()
declare -a DB_PG_USERS=()
declare -a DB_PG_NAMES=()
declare -a DB_PG_PW_ENVS=()
declare -a DB_PG_TIMEOUTS=()

declare -a DB_CMD_IDS=()
declare -a DB_CMD_CONTAINERS=()
declare -a DB_CMD_TIMEOUTS=()
declare -A DB_CMD_DECLARED=()
declare -A DB_CMD_DUMP_COUNT=()
declare -A DB_CMD_RESTORE_COUNT=()
declare -a DB_CMD_RESTORE_IDS=()
declare -a DB_CMD_RESTORE_ARGS=()
declare -a DB_CMD_READY_IDS=()
declare -a DB_CMD_READY_ARGS=()
declare -a DB_CMD_REF_IDS=()
declare -a DB_CMD_REF_LINES=()
declare -A DB_ALL_IDS=()

declare -a HC_URLS=()
declare -a HC_INSECURES=()
declare -a HC_EXPECTS=()
declare -a HC_TIMEOUTS=()
declare -a HC_SERVICES=()

declare -a IMG_IDS=()
declare -a IMG_TAGS=()
declare -a IMG_KINDS=()
declare -a IMG_REFS=()
declare -a IMG_SHAS=()
declare -a IMG_DESTS=()
HAS_OCI_IMAGES=false

declare -a PATH_RELS=()
declare -a PATH_KINDS=()
declare -a PATH_SPECS=()
declare -a PATH_DESTS=()

RCLONE_CONF=""
BACKUP_BUCKET=""
declare -A STARTED_SERVICES=()
declare -a ARCHIVE_DIRS=()
declare -a STALE_DIR_LINKS=()
declare -A RAW_PG_VOLS=()
declare -A TAR_VOLS=() # volumes that 'podman volume import' refuses

# Set by load_unit_settings / split_quoted / collect_unit_*
declare -a WORDS=()
declare -a PGDATAS=()
declare -a UNIT_VOLUMES=()
declare -a UNIT_MOUNTS=()
declare -a UNIT_ENVS=()
declare -a UNIT_ENV_FILES=()
declare -a UNIT_ARGS=()
UNIT_VOLUME_NAME=""
declare -a MOUNT_SRCS=()
declare -a MOUNT_DESTS=()

validate_format_txt() {
  local format_file="$1"
  local line lineno=0 fmt_ver="" spec_ver="" key val

  validate_regular_file "$format_file" "meta/format.txt"
  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    if [[ "$line" == *$'\r'* ]]; then
      die "meta/format.txt:${lineno}: CR character is not allowed"
    fi
    [[ -n "$line" ]] || continue
    if [[ "$line" != *=* ]]; then
      die "meta/format.txt:${lineno}: invalid line (expected key=value)"
    fi
    key="${line%%=*}"
    val="${line#*=}"
    case "$key" in
      format_version)
        if [[ -n "$fmt_ver" ]]; then
          die "meta/format.txt:${lineno}: duplicate format_version"
        fi
        fmt_ver="$val"
        ;;
      spec_version)
        if [[ -n "$spec_ver" ]]; then
          die "meta/format.txt:${lineno}: duplicate spec_version"
        fi
        spec_ver="$val"
        ;;
      *)
        ;;
    esac
  done < "$format_file"

  if [[ "$fmt_ver" != "$EXPECTED_FORMAT_VERSION" ]]; then
    die "Unsupported backup format_version='${fmt_ver}' (expected ${EXPECTED_FORMAT_VERSION})"
  fi
  if [[ "$spec_ver" != "$EXPECTED_SPEC_VERSION" ]]; then
    die "Unsupported backup spec_version='${spec_ver}' (expected ${EXPECTED_SPEC_VERSION})"
  fi
}

load_backup_spec() {
  local spec_file="$1"
  local line lineno=0 ctx tag i db_id svc_key container

  validate_regular_file "$spec_file" "files/stack/backup.spec"

  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    ctx="backup.spec:${lineno}"

    if [[ "$line" == *$'\r'* ]]; then
      die "${ctx}: CR character is not allowed"
    fi
    if [[ -z "$line" || "$line" == \#* ]]; then
      continue
    fi

    split_tsv "$line"
    tag="${COLS[0]}"

    case "$tag" in
      schema)
        require_cols "$tag" 2 "$ctx"
        if [[ -n "$SPEC_SCHEMA" ]]; then
          die "${ctx}: duplicate schema line"
        fi
        if [[ "${COLS[1]}" != "1" ]]; then
          die "${ctx}: unsupported schema '${COLS[1]}' (expected 1)"
        fi
        SPEC_SCHEMA="${COLS[1]}"
        ;;
      remote)
        require_cols "$tag" 2 "$ctx"
        if [[ -n "$REMOTE" ]]; then
          die "${ctx}: duplicate remote line"
        fi
        validate_id "remote" "${COLS[1]}" "$ctx"
        REMOTE="${COLS[1]}"
        ;;
      include_rclone_conf)
        require_cols "$tag" 2 "$ctx"
        if [[ "$INCLUDE_RCLONE_CONF_SEEN" == true ]]; then
          die "${ctx}: duplicate include_rclone_conf line"
        fi
        validate_bool "include_rclone_conf" "${COLS[1]}" "$ctx"
        INCLUDE_RCLONE_CONF="${COLS[1]}"
        INCLUDE_RCLONE_CONF_SEEN=true
        ;;
      schedule)
        require_cols "$tag" 2 "$ctx"
        validate_non_empty "schedule" "${COLS[1]}" "$ctx"
        ;;
      randomized_delay)
        require_cols "$tag" 2 "$ctx"
        validate_non_empty "randomized_delay" "${COLS[1]}" "$ctx"
        ;;
      persistent)
        require_cols "$tag" 2 "$ctx"
        validate_bool "persistent" "${COLS[1]}" "$ctx"
        ;;
      service)
        require_cols "$tag" 4 "$ctx"
        validate_id "service id" "${COLS[1]}" "$ctx"
        validate_id "service container" "${COLS[2]}" "$ctx"
        validate_non_empty "service image" "${COLS[3]}" "$ctx"
        if [[ -n "${SVC_CONTAINERS[${COLS[1]}]+x}" ]]; then
          die "${ctx}: duplicate service '${COLS[1]}'"
        fi
        if [[ -n "${CONTAINER_TO_SVC[${COLS[2]}]+x}" ]]; then
          die "${ctx}: duplicate container_name '${COLS[2]}' (mapped to '${CONTAINER_TO_SVC[${COLS[2]}]}' and '${COLS[1]}')"
        fi
        SVC_KEYS+=("${COLS[1]}")
        SVC_CONTAINERS["${COLS[1]}"]="${COLS[2]}"
        CONTAINER_TO_SVC["${COLS[2]}"]="${COLS[1]}"
        ;;
      caddy_image)
        require_cols "$tag" 2 "$ctx"
        if [[ -n "$CADDY_IMAGE" ]]; then
          die "${ctx}: duplicate caddy_image line"
        fi
        validate_non_empty "caddy_image" "${COLS[1]}" "$ctx"
        CADDY_IMAGE="${COLS[1]}"
        ;;
      volume)
        require_cols "$tag" 3 "$ctx"
        validate_id "volume key" "${COLS[1]}" "$ctx"
        validate_id "volume name" "${COLS[2]}" "$ctx"
        if [[ -n "${VOL_NAMES[${COLS[1]}]+x}" ]]; then
          die "${ctx}: duplicate volume '${COLS[1]}'"
        fi
        VOL_KEYS+=("${COLS[1]}")
        VOL_NAMES["${COLS[1]}"]="${COLS[2]}"
        ;;
      exclude_volume)
        require_cols "$tag" 3 "$ctx"
        validate_id "exclude_volume key" "${COLS[1]}" "$ctx"
        validate_non_empty "exclude_volume reason" "${COLS[2]}" "$ctx"
        EXCLUDED_VOLS["${COLS[1]}"]="${COLS[2]}"
        ;;
      env_file)
        require_cols "$tag" 2 "$ctx"
        validate_path_spec "env_file" "${COLS[1]}" "$ctx"
        resolve_path_spec "${COLS[1]}" "$ctx" >/dev/null
        ;;
      stack_file)
        require_cols "$tag" 2 "$ctx"
        validate_id "stack_file" "${COLS[1]}" "$ctx"
        STACK_FILES+=("${COLS[1]}")
        ;;
      path)
        require_cols "$tag" 2 "$ctx"
        validate_path_spec "path" "${COLS[1]}" "$ctx"
        resolve_path_spec "${COLS[1]}" "$ctx" >/dev/null
        ;;
      unit)
        require_cols "$tag" 2 "$ctx"
        validate_id "unit" "${COLS[1]}" "$ctx"
        UNITS+=("${COLS[1]}")
        ;;
      image_local)
        require_cols "$tag" 6 "$ctx"
        validate_id "image_local key" "${COLS[1]}" "$ctx"
        validate_id "image_local service" "${COLS[2]}" "$ctx"
        validate_non_empty "image_local image" "${COLS[3]}" "$ctx"
        if [[ -n "${IMG_LOCAL_KEY_SEEN[${COLS[1]}]+x}" ]]; then
          die "${ctx}: duplicate image_local key '${COLS[1]}'"
        fi
        if [[ -n "${IMG_LOCAL_SVC_SEEN[${COLS[2]}]+x}" ]]; then
          die "${ctx}: duplicate image_local for service '${COLS[2]}'"
        fi
        case "${COLS[4]}" in
          file)
            if [[ "${COLS[5]}" == "-" ]]; then
              die "${ctx}: image_local strategy 'file' requires an archive path"
            fi
            validate_path_spec "image_local archive" "${COLS[5]}" "$ctx"
            resolve_path_spec "${COLS[5]}" "$ctx" >/dev/null
            ;;
          save|skip)
            if [[ "${COLS[5]}" != "-" ]]; then
              die "${ctx}: image_local strategy '${COLS[4]}' requires '-' for archive"
            fi
            ;;
          *)
            die "${ctx}: invalid image_local strategy '${COLS[4]}'"
            ;;
        esac
        IMG_LOCAL_KEY_SEEN["${COLS[1]}"]=1
        IMG_LOCAL_SVC_SEEN["${COLS[2]}"]=1
        ;;
      db_postgres)
        require_cols "$tag" 7 "$ctx"
        validate_id "db_postgres id" "${COLS[1]}" "$ctx"
        validate_id "db_postgres container" "${COLS[2]}" "$ctx"
        validate_id "db_postgres user" "${COLS[3]}" "$ctx"
        validate_id "db_postgres database" "${COLS[4]}" "$ctx"
        validate_env_name "db_postgres password_env" "${COLS[5]}" "$ctx"
        validate_uint_min "db_postgres ready_timeout" "${COLS[6]}" 1 "$ctx"
        if [[ -n "${DB_ALL_IDS[${COLS[1]}]+x}" ]]; then
          die "${ctx}: duplicate database id '${COLS[1]}'"
        fi
        DB_ALL_IDS["${COLS[1]}"]=1
        DB_PG_IDS+=("${COLS[1]}")
        DB_PG_CONTAINERS+=("${COLS[2]}")
        DB_PG_USERS+=("${COLS[3]}")
        DB_PG_NAMES+=("${COLS[4]}")
        DB_PG_PW_ENVS+=("${COLS[5]}")
        DB_PG_TIMEOUTS+=("${COLS[6]}")
        ;;
      db_cmd_meta)
        require_cols "$tag" 4 "$ctx"
        validate_id "db_cmd_meta id" "${COLS[1]}" "$ctx"
        validate_id "db_cmd_meta container" "${COLS[2]}" "$ctx"
        validate_uint_min "db_cmd_meta ready_timeout" "${COLS[3]}" 1 "$ctx"
        if [[ -n "${DB_ALL_IDS[${COLS[1]}]+x}" ]]; then
          die "${ctx}: duplicate database id '${COLS[1]}'"
        fi
        DB_ALL_IDS["${COLS[1]}"]=1
        DB_CMD_DECLARED["${COLS[1]}"]=1
        DB_CMD_IDS+=("${COLS[1]}")
        DB_CMD_CONTAINERS+=("${COLS[2]}")
        DB_CMD_TIMEOUTS+=("${COLS[3]}")
        ;;
      db_cmd_dump)
        require_cols "$tag" 3 "$ctx"
        validate_id "db_cmd_dump id" "${COLS[1]}" "$ctx"
        validate_non_empty "db_cmd_dump arg" "${COLS[2]}" "$ctx"
        DB_CMD_REF_IDS+=("${COLS[1]}")
        DB_CMD_REF_LINES+=("$lineno")
        DB_CMD_DUMP_COUNT["${COLS[1]}"]=$(( ${DB_CMD_DUMP_COUNT["${COLS[1]}"]:-0} + 1 ))
        ;;
      db_cmd_restore)
        require_cols "$tag" 3 "$ctx"
        validate_id "db_cmd_restore id" "${COLS[1]}" "$ctx"
        validate_non_empty "db_cmd_restore arg" "${COLS[2]}" "$ctx"
        DB_CMD_RESTORE_IDS+=("${COLS[1]}")
        DB_CMD_RESTORE_ARGS+=("${COLS[2]}")
        DB_CMD_REF_IDS+=("${COLS[1]}")
        DB_CMD_REF_LINES+=("$lineno")
        DB_CMD_RESTORE_COUNT["${COLS[1]}"]=$(( ${DB_CMD_RESTORE_COUNT["${COLS[1]}"]:-0} + 1 ))
        ;;
      db_cmd_ready)
        require_cols "$tag" 3 "$ctx"
        validate_id "db_cmd_ready id" "${COLS[1]}" "$ctx"
        validate_non_empty "db_cmd_ready arg" "${COLS[2]}" "$ctx"
        DB_CMD_READY_IDS+=("${COLS[1]}")
        DB_CMD_READY_ARGS+=("${COLS[2]}")
        DB_CMD_REF_IDS+=("${COLS[1]}")
        DB_CMD_REF_LINES+=("$lineno")
        ;;
      healthcheck)
        require_cols "$tag" 6 "$ctx"
        validate_non_empty "healthcheck url" "${COLS[1]}" "$ctx"
        if [[ ! "${COLS[1]}" =~ ^https?://[^[:space:][:cntrl:]/]+ ]]; then
          die "${ctx}: invalid healthcheck url (expected http:// or https://): ${COLS[1]}"
        fi
        if [[ "${COLS[1]}" =~ [[:space:][:cntrl:]] ]]; then
          die "${ctx}: healthcheck url must not contain whitespace or control characters"
        fi
        validate_bool "healthcheck insecure" "${COLS[2]}" "$ctx"
        validate_uint_range "healthcheck expect_status" "${COLS[3]}" 100 599 "$ctx"
        validate_uint_min "healthcheck timeout_secs" "${COLS[4]}" 1 "$ctx"
        if [[ "${COLS[5]}" != "-" ]]; then
          validate_id "healthcheck service" "${COLS[5]}" "$ctx"
        fi
        HC_URLS+=("${COLS[1]}")
        HC_INSECURES+=("${COLS[2]}")
        HC_EXPECTS+=("${COLS[3]}")
        HC_TIMEOUTS+=("${COLS[4]}")
        HC_SERVICES+=("${COLS[5]}")
        ;;
      *)
        die "${ctx}: unknown record type '${tag}'"
        ;;
    esac
  done < "$spec_file"

  if [[ "$SPEC_SCHEMA" != "1" ]]; then
    die "backup.spec: missing required 'schema' line"
  fi
  if [[ -z "$REMOTE" ]]; then
    die "backup.spec: missing required 'remote' line"
  fi

  for i in "${!VOL_KEYS[@]}"; do
    if [[ -n "${EXCLUDED_VOLS[${VOL_KEYS[$i]}]+x}" ]]; then
      die "backup.spec: volume '${VOL_KEYS[$i]}' is also listed in exclude_volume"
    fi
  done

  if [[ -n "$CADDY_IMAGE" && -n "${SVC_CONTAINERS[caddy]+x}" ]]; then
    die "backup.spec: service id 'caddy' conflicts with caddy_image"
  fi
  if [[ -n "$CADDY_IMAGE" && -n "${CONTAINER_TO_SVC[caddy]+x}" ]]; then
    die "backup.spec: container_name 'caddy' (service '${CONTAINER_TO_SVC[caddy]}') conflicts with caddy_image"
  fi

  for svc_key in "${!IMG_LOCAL_SVC_SEEN[@]}"; do
    if [[ -z "${SVC_CONTAINERS[$svc_key]+x}" ]]; then
      die "backup.spec: image_local references undeclared service '${svc_key}'"
    fi
  done

  for i in "${!DB_CMD_REF_IDS[@]}"; do
    db_id="${DB_CMD_REF_IDS[$i]}"
    if [[ -z "${DB_CMD_DECLARED[$db_id]+x}" ]]; then
      die "backup.spec:${DB_CMD_REF_LINES[$i]}: command hook references undeclared db_cmd_meta '${db_id}'"
    fi
  done

  for i in "${!DB_CMD_IDS[@]}"; do
    db_id="${DB_CMD_IDS[$i]}"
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

load_images_tsv() {
  local images_file="$1"
  local line lineno=0 ctx img_id expected_tag kind ref sha dest

  validate_regular_file "$images_file" "meta/images.tsv"

  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    ctx="meta/images.tsv:${lineno}"

    if [[ "$line" == *$'\r'* ]]; then
      die "${ctx}: CR character is not allowed"
    fi
    [[ -n "$line" ]] || die "${ctx}: empty line"

    split_tsv "$line"
    require_cols "image" 6 "$ctx"
    img_id="${COLS[0]}"
    expected_tag="${COLS[1]}"
    kind="${COLS[2]}"
    ref="${COLS[3]}"
    sha="${COLS[4]}"
    dest="${COLS[5]}"

    validate_id "image id" "$img_id" "$ctx"
    validate_non_empty "expected_tag" "$expected_tag" "$ctx"

    case "$kind" in
      oci)
        if [[ ! "$ref" =~ ^images/[A-Za-z0-9._-]+-[0-9a-f]{64}\.oci\.tar\.age$ ]]; then
          die "${ctx}: invalid OCI image_key: ${ref}"
        fi
        if [[ ! "$sha" =~ ^[0-9a-f]{64}$ ]]; then
          die "${ctx}: invalid OCI sha256: ${sha}"
        fi
        if [[ "$dest" != "-" ]]; then
          validate_path_spec "oci_dest" "$dest" "$ctx"
          resolve_path_spec "$dest" "$ctx" >/dev/null
        fi
        HAS_OCI_IMAGES=true
        ;;
      digest)
        if [[ ! "$ref" =~ ^[A-Za-z0-9._/:-]+@sha256:[0-9a-f]{64}$ ]]; then
          die "${ctx}: invalid digest reference: ${ref}"
        fi
        if [[ "$sha" != "-" ]]; then
          die "${ctx}: digest entry expects '-' for sha256, got '${sha}'"
        fi
        if [[ "$dest" != "-" ]]; then
          die "${ctx}: digest entry expects '-' for oci_dest, got '${dest}'"
        fi
        ;;
      none)
        if [[ "$ref" != "-" || "$sha" != "-" || "$dest" != "-" ]]; then
          die "${ctx}: 'none' entry expects '-' for ref, sha256, and oci_dest"
        fi
        ;;
      *)
        die "${ctx}: invalid image kind '${kind}' (expected oci|digest|none)"
        ;;
    esac

    IMG_IDS+=("$img_id")
    IMG_TAGS+=("$expected_tag")
    IMG_KINDS+=("$kind")
    IMG_REFS+=("$ref")
    IMG_SHAS+=("$sha")
    IMG_DESTS+=("$dest")
  done < "$images_file"
}

load_paths_tsv() {
  local paths_file="$1"
  local line lineno=0 ctx rel rel_base kind spec resolved

  validate_regular_file "$paths_file" "meta/paths.tsv"

  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    ctx="meta/paths.tsv:${lineno}"

    if [[ "$line" == *$'\r'* ]]; then
      die "${ctx}: CR character is not allowed"
    fi
    [[ -n "$line" ]] || continue

    split_tsv "$line"
    require_cols "path" 3 "$ctx"
    rel="${COLS[0]}"
    kind="${COLS[1]}"
    spec="${COLS[2]}"

    if [[ "$rel" == files/env/* ]]; then
      rel_base="${rel#files/env/}"
      if [[ -z "$rel_base" || "$rel_base" == */* || "$rel_base" == -* || "$rel_base" == "." || "$rel_base" == ".." || "$rel_base" == *"\\"* || "$rel_base" =~ [[:cntrl:]] ]]; then
        die "${ctx}: invalid archive path: ${rel}"
      fi
    elif [[ ! "$rel" =~ ^files/paths/[A-Za-z0-9._-]+$ ]] || has_dotdot_segment "$rel"; then
      die "${ctx}: invalid archive path: ${rel}"
    fi
    if [[ "$kind" != "file" && "$kind" != "dir" ]]; then
      die "${ctx}: invalid kind '${kind}' (expected file|dir)"
    fi
    if [[ "$rel" == files/env/* && "$kind" != "file" ]]; then
      die "${ctx}: env archive '${rel}' must have kind 'file'"
    fi
    validate_path_spec "destination" "$spec" "$ctx"
    resolved="$(resolve_path_spec "$spec" "$ctx")"
    if [[ "$resolved" != "/" && "$resolved" == */ ]]; then
      resolved="${resolved%/}"
    fi
    validate_regular_file "${EXTRACT}/${rel}" "$rel"

    PATH_RELS+=("$rel")
    PATH_KINDS+=("$kind")
    PATH_SPECS+=("$spec")
    PATH_DESTS+=("$resolved")
  done < "$paths_file"
}

check_no_overwrites() {
  local f base target i rel kind dest oci_dest

  if [[ "$FORCE" == true ]]; then
    return 0
  fi

  for rel in "${QUADLET_FILES[@]}"; do
    target="${HOME}/.config/containers/systemd/${rel}"
    if [[ "$rel" == */* && -L "${target%/*}" ]]; then
      die "Refusing to write Quadlet drop-ins through symlink without --force: ${target%/*}"
    fi
    if [[ -e "$target" || -L "$target" ]]; then
      die "Refusing to overwrite existing Quadlet without --force: ${target}"
    fi
  done

  if [[ -d "${EXTRACT}/files/stack" ]]; then
    shopt -s nullglob
    for f in "${EXTRACT}/files/stack/"*; do
      [[ -f "$f" ]] || continue
      base="$(basename -- "$f")"
      target="${HOME}/.config/stack/${base}"
      if [[ -s "$target" || -L "$target" ]]; then
        die "Refusing to overwrite non-empty target file without --force: ${target}"
      fi
    done
    shopt -u nullglob
  fi

  for i in "${!PATH_RELS[@]}"; do
    rel="${PATH_RELS[$i]}"
    kind="${PATH_KINDS[$i]}"
    dest="${PATH_DESTS[$i]}"
    if [[ "$kind" == "file" ]]; then
      if [[ -s "$dest" || -L "$dest" ]]; then
        die "Refusing to overwrite non-empty target file without --force: ${dest} (from ${rel})"
      fi
    elif [[ -L "$dest" ]]; then
      die "Refusing to extract directory through symlink without --force: ${dest} (from ${rel})"
    fi
  done

  for i in "${!IMG_IDS[@]}"; do
    if [[ "${IMG_KINDS[$i]}" == "oci" && "${IMG_DESTS[$i]}" != "-" ]]; then
      oci_dest="$(resolve_path_spec "${IMG_DESTS[$i]}" "meta/images.tsv:${IMG_IDS[$i]}")"
      if [[ -s "$oci_dest" || -L "$oci_dest" ]]; then
        die "Refusing to overwrite non-empty OCI image target without --force: ${oci_dest}"
      fi
    fi
  done

  if [[ -s "${HOME}/.local/bin/stack-backup.sh" || -L "${HOME}/.local/bin/stack-backup.sh" ]]; then
    die "Refusing to overwrite non-empty target file without --force: ${HOME}/.local/bin/stack-backup.sh"
  fi

  if [[ -d "${EXTRACT}/files/systemd-user" ]]; then
    shopt -s nullglob
    for f in "${EXTRACT}/files/systemd-user/"*; do
      [[ -f "$f" ]] || continue
      base="$(basename -- "$f")"
      target="${HOME}/.config/systemd/user/${base}"
      if [[ -s "$target" || -L "$target" ]]; then
        die "Refusing to overwrite non-empty target file without --force: ${target}"
      fi
    done
    shopt -u nullglob
  fi
}

# A volume is replaced as a whole, so what is in it now would be lost
check_volumes_replaceable() {
  local vol_key vol_name mountpoint content ctr ctrs rc

  for vol_key in "${VOL_KEYS[@]}"; do
    [[ -z "${RAW_PG_VOLS[$vol_key]+x}" ]] || continue # not restored
    vol_name="${VOL_NAMES[$vol_key]}"
    rc=0
    podman volume exists "$vol_name" || rc=$?
    if (( rc == 1 )); then
      continue
    elif (( rc != 0 )); then
      die "Could not check for existing volume '${vol_name}' (podman exit ${rc})"
    fi
    if [[ "$FORCE" == true ]]; then
      ctrs="$(podman ps -a --filter "volume=${vol_name}" --format '{{.Names}}')" || die "Could not list the containers that use volume '${vol_name}'"
      while IFS= read -r ctr; do
        if [[ -n "$ctr" && -z "${CONTAINER_TO_SVC[$ctr]+x}" && ! ( "$ctr" == caddy && -n "$CADDY_IMAGE" ) ]]; then
          die "Cannot replace volume '${vol_name}': container '${ctr}', which is not in this backup, uses it. Remove that container first. Nothing was changed"
        fi
      done <<< "$ctrs"
    else
      mountpoint="$(podman volume inspect --format '{{.Mountpoint}}' "$vol_name")" \
        || die "Could not inspect volume '${vol_name}'"
      content="$(podman unshare ls -A -- "$mountpoint")" || die "Could not look into volume '${vol_name}'"
      if [[ -n "$content" ]]; then
        die "Refusing to replace the data in volume '${vol_name}' without --force. Nothing was changed. With --force, everything in it is deleted first"
      fi
    fi
  done
}

# -----------------------------------------------------------------------------
# Pre-flight validation
# -----------------------------------------------------------------------------
test -f "$ARCHIVE" || die "Missing archive: $ARCHIVE"
test -f "$KEY_FILE" || die "Missing key file: $KEY_FILE"
if has_dotdot_segment "$HOME"; then
  die "HOME must not contain '..' segments: ${HOME}"
fi
if [[ -n "$RCLONE_CONF_ARG" && ! -f "$RCLONE_CONF_ARG" ]]; then
  die "Missing rclone config: $RCLONE_CONF_ARG"
fi

mkdir -p "${HOME}/.cache"
if [[ "$VERBOSE" != true ]]; then
  init_log
fi

WORK="$(mktemp -d "${HOME}/.cache/stack-restore.XXXXXX")"
trap on_exit EXIT
PAYLOAD_TAR="${WORK}/payload.tar"
EXTRACT="${WORK}/extract"

# -----------------------------------------------------------------------------
# Step 1: Decrypt & pre-validate outer archive
# -----------------------------------------------------------------------------
step_decrypt_validate_outer() {
  age -d -i "$KEY_FILE" "$ARCHIVE" > "$PAYLOAD_TAR" || return $?
  validate_tar_archive "$PAYLOAD_TAR" plain "outer backup archive"
  mkdir -p "$EXTRACT" || return $?
  tar --no-same-owner -xpf "$PAYLOAD_TAR" -C "$EXTRACT" || return $?
  rm -f -- "$PAYLOAD_TAR"

  if [[ -f "${EXTRACT}/manifest.txt" && ! -f "${EXTRACT}/files/stack/backup.spec" ]]; then
    die "Detected legacy v0.1.x backup archive (manifest.txt without files/stack/backup.spec). Download the pinned v0.1.10 stack-restore.sh from GitHub Releases to restore this archive."
  fi

  validate_format_txt "${EXTRACT}/meta/format.txt"
  validate_regular_file "${EXTRACT}/files/stack/backup.spec" "files/stack/backup.spec"
}

# Split a systemd-style value into words, honouring quotes and backslashes.
split_quoted() {
  local s="$1" c quote="" word="" have=false i
  WORDS=()
  for (( i = 0; i < ${#s}; i++ )); do
    c="${s:i:1}"
    if [[ "$c" == \\ && "$quote" != "'" ]] && (( i + 1 < ${#s} )); then
      i=$((i + 1))
      word+="${s:i:1}"
      have=true
    elif [[ -n "$quote" ]]; then
      if [[ "$c" == "$quote" ]]; then quote=""; else word+="$c"; fi
    elif [[ "$c" == '"' || "$c" == "'" ]]; then
      quote="$c"
      have=true
    elif [[ "$c" == [[:space:]] ]]; then
      if [[ "$have" == true ]]; then WORDS+=("$word"); fi
      word=""
      have=false
    else
      word+="$c"
      have=true
    fi
  done
  if [[ "$have" == true ]]; then WORDS+=("$word"); fi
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

# Read the settings that decide where a unit keeps its data into the UNIT_*
# globals: the archived Quadlet (or the one on disk if the archive lacks it),
# then the drop-ins Quadlet will merge after the restore, archived or on disk.
# Returns 1 when the unit exists in neither place.
load_unit_settings() {
  local unit="$1"
  local section="$2"
  local quadlet_dir="${HOME}/.config/containers/systemd"
  local file base root dir raw joined current key val dropin
  local -a files=() dropins=() sources=()
  local -A seen=()

  UNIT_VOLUMES=()
  UNIT_MOUNTS=()
  UNIT_ENVS=()
  UNIT_ENV_FILES=()
  UNIT_ARGS=()
  UNIT_VOLUME_NAME=""

  if [[ -f "${EXTRACT}/files/quadlets/${unit}" ]]; then
    files+=("${EXTRACT}/files/quadlets/${unit}")
  elif [[ -f "${quadlet_dir}/${unit}" ]]; then
    files+=("${quadlet_dir}/${unit}")
  else
    return 1
  fi

  # Of several drop-ins with the same name, Quadlet only reads the first
  for root in "$quadlet_dir" "/etc/containers/systemd/users/${UID}" /etc/containers/systemd/users; do
    while IFS= read -r dir; do
      sources=()
      if [[ "$root" == "$quadlet_dir" ]]; then
        sources+=("${EXTRACT}/files/quadlets/${dir}/"*.conf)
      fi
      # A symlinked directory is replaced when the archive has its own
      if [[ ! -L "${root}/${dir}" || ! -d "${EXTRACT}/files/quadlets/${dir}" || "$root" != "$quadlet_dir" ]]; then
        sources+=("${root}/${dir}/"*.conf)
      fi
      for dropin in "${sources[@]}"; do
        base="${dropin##*/}"
        if [[ -e "$dropin" && ! -d "$dropin" && -z "${seen[$base]+x}" ]]; then
          seen["$base"]=1
          dropins+=("${base}"$'\t'"$dropin")
        fi
      done
    done < <(unit_dropin_dirs "$unit")
  done
  if (( ${#dropins[@]} > 0 )); then
    while IFS=$'\t' read -r base file; do
      files+=("$file")
    done < <(printf '%s\n' "${dropins[@]}" | LC_ALL=C sort -s -t $'\t' -k1,1)
  fi

  for file in "${files[@]}"; do
    current=""
    joined=""
    while IFS= read -r raw || [[ -n "$raw" ]]; do
      raw="${raw#"${raw%%[![:space:]]*}"}"
      raw="${raw%"${raw##*[![:space:]]}"}"
      if [[ "$raw" == \#* || "$raw" == \;* ]]; then
        continue
      fi
      # Unlike systemd, Quadlet also continues the line after a double backslash
      if [[ "$raw" == *\\ ]]; then
        joined+="${raw%\\} "
        continue
      fi
      raw="${joined}${raw}"
      joined=""
      if [[ "$raw" == \[*\] ]]; then
        current="${raw:1:${#raw}-2}"
        continue
      fi
      [[ "$current" == "$section" && "$raw" == *=* ]] || continue
      key="${raw%%=*}"
      key="${key%"${key##*[![:space:]]}"}"
      val="${raw#*=}"
      val="${val#"${val%%[![:space:]]*}"}"
      # An empty value resets a list, as in systemd
      case "$key" in
        Volume)          if [[ -n "$val" ]]; then UNIT_VOLUMES+=("$val"); else UNIT_VOLUMES=(); fi ;;
        Mount)           if [[ -n "$val" ]]; then UNIT_MOUNTS+=("$val"); else UNIT_MOUNTS=(); fi ;;
        Environment)     if [[ -n "$val" ]]; then UNIT_ENVS+=("$val"); else UNIT_ENVS=(); fi ;;
        EnvironmentFile) if [[ -n "$val" ]]; then UNIT_ENV_FILES+=("$val"); else UNIT_ENV_FILES=(); fi ;;
        PodmanArgs)      if [[ -n "$val" ]]; then UNIT_ARGS+=("$val"); else UNIT_ARGS=(); fi ;;
        VolumeName)      UNIT_VOLUME_NAME="$val" ;;
      esac
    done < "$file"
  done
}

# Print an env file as the unit will see it after the restore: the archived
# copy if there is one, otherwise the file on disk.
read_env_file() {
  local file="$1"
  local i src dest member

  for i in "${!PATH_DESTS[@]}"; do
    src="${EXTRACT}/${PATH_RELS[$i]}"
    dest="${PATH_DESTS[$i]%/}"
    if [[ "${PATH_KINDS[$i]}" == file && "$file" == "$dest" ]]; then
      member="${file##*/}"
    elif [[ "${PATH_KINDS[$i]}" == dir && "$file" == "$dest"/* ]]; then
      member="${file#"$dest"/}"
    else
      continue
    fi
    if [[ "${PATH_RELS[$i]}" == files/env/* ]]; then
      cat -- "$src"
      return 0
    elif tar -xOzf "$src" -- "./${member}" 2>/dev/null || tar -xOzf "$src" -- "$member" 2>/dev/null; then
      return 0
    fi
  done
  if [[ -f "$file" ]]; then cat -- "$file"; fi
}

# Collect the PGDATA values the loaded unit may use into PGDATAS; an empty one
# means the image decides. As in podman, explicit variables win over env files.
collect_unit_pgdata() {
  local val word next j file line
  local export_re='^export[[:space:]]+PGDATA='
  local -a explicit=() files=()

  for val in "${UNIT_ENV_FILES[@]}"; do
    split_quoted "${val//%%/%}"
    for word in "${WORDS[@]}"; do files+=("${word#-}"); done
  done
  for val in "${UNIT_ENVS[@]}"; do
    split_quoted "${val//%%/%}"
    for word in "${WORDS[@]}"; do
      if [[ "$word" == PGDATA=* ]]; then explicit=("${word#PGDATA=}"); fi
    done
  done
  for val in "${UNIT_ARGS[@]}"; do
    split_quoted "${val//%%/%}"
    for j in "${!WORDS[@]}"; do
      word="${WORDS[$j]}"
      next="${WORDS[$((j + 1))]:-}"
      case "$word" in
        -e|--env) if [[ "$next" == PGDATA=* ]]; then explicit=("${next#PGDATA=}"); fi ;;
        --env=PGDATA=*) explicit=("${word#--env=PGDATA=}") ;;
        -ePGDATA=*) explicit=("${word#-ePGDATA=}") ;;
        --env-file) files+=("$next") ;;
        --env-file=*) files+=("${word#--env-file=}") ;;
      esac
    done
  done

  PGDATAS=("")
  if (( ${#explicit[@]} > 0 )); then
    PGDATAS=("${explicit[0]}")
    return 0
  fi
  for file in "${files[@]}"; do
    file="${file/#%h\//"${HOME}/"}"
    if [[ "$file" != /* ]]; then
      file="${HOME}/.config/containers/systemd/${file#./}"
    fi
    # Podman takes quotes, comments and 'export' in env files literally. Where
    # a shell would read the line differently, keep both values to check.
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      line="${line#"${line%%[![:space:]]*}"}"
      if [[ "$line" == PGDATA=* ]]; then
        PGDATAS=("${line#PGDATA=}")
      elif [[ ! "$line" =~ $export_re ]]; then
        continue
      fi
      split_quoted "${line#*PGDATA=}"
      if [[ "${WORDS[0]:-}" != "${PGDATAS[0]}" ]]; then
        PGDATAS=("${PGDATAS[0]}" "${WORDS[0]:-}")
      fi
    done < <(read_env_file "$file")
  done
}

# Collect the loaded unit's mounts into MOUNT_SRCS / MOUNT_DESTS, from
# Volume=, Mount= and the equivalent PodmanArgs= flags.
collect_unit_mounts() {
  local val word next j field src dest rest
  local -a specs=() mounts=() fields=()

  MOUNT_SRCS=()
  MOUNT_DESTS=()
  specs=("${UNIT_VOLUMES[@]//%%/%}")
  mounts=("${UNIT_MOUNTS[@]//%%/%}")
  for val in "${UNIT_ARGS[@]}"; do
    split_quoted "${val//%%/%}"
    for j in "${!WORDS[@]}"; do
      word="${WORDS[$j]}"
      next="${WORDS[$((j + 1))]:-}"
      case "$word" in
        -v|--volume) specs+=("$next") ;;
        --volume=*)  specs+=("${word#--volume=}") ;;
        -v?*)        specs+=("${word#-v}") ;;
        --mount)     mounts+=("$next") ;;
        --mount=*)   mounts+=("${word#--mount=}") ;;
      esac
    done
  done

  for val in "${specs[@]}"; do
    [[ "$val" == *:* ]] || continue # anonymous volume: always starts empty
    rest="${val#*:}"
    MOUNT_SRCS+=("${val%%:*}")
    MOUNT_DESTS+=("${rest%%:*}")
  done
  for val in "${mounts[@]}"; do
    src=""
    dest=""
    IFS=, read -r -a fields <<< "$val"
    for field in "${fields[@]}"; do
      case "$field" in
        source=*|src=*) src="${field#*=}" ;;
        destination=*|dst=*|target=*) dest="${field#*=}" ;;
      esac
    done
    if [[ -n "$src" && -n "$dest" ]]; then
      MOUNT_SRCS+=("$src")
      MOUNT_DESTS+=("$dest")
    fi
  done
}

die_missing_db_unit() {
  die "Postgres database '$1' needs the Quadlet '$2', which is neither in this archive nor in ~/.config/containers/systemd. Nothing was changed. Recreate it there${3:-}, then run this restore again"
}

# Refuse if a Postgres mount already holds data. $4 is the data directory
# inside the mount, or '?' when it depends on the image version.
check_postgres_mount() {
  local db_id="$1"
  local svc_key="$2"
  local src="$3"
  local subdir="$4"
  local name dir where hint state vol_key rc=0

  if [[ "$src" == ./* ]]; then
    src="${HOME}/.config/containers/systemd/${src#./}"
  fi
  if [[ "$src" == /* || "$src" == %h/* ]]; then
    dir="$(resolve_path_spec "$src" "Postgres mount for '${db_id}'")" || exit $?
    [[ -d "$dir" ]] || return 0
    where="directory '${dir}'"
    hint="move its contents away"
  elif [[ "$src" == *%* ]]; then
    PENDING_WARNINGS+=("Could not check whether Postgres database '${db_id}' already has data: unsupported mount source '${src}'")
    return 0
  else
    name="$src"
    if [[ "$src" == *.volume ]]; then
      load_unit_settings "$src" Volume \
        || die_missing_db_unit "$db_id" "$src" ", with its original VolumeName="
      name="${UNIT_VOLUME_NAME:-systemd-${src%.volume}}"
    fi
    # The runner only knows the default data paths, so for others the archive
    # holds a raw copy of the live files too. The dump would clash with it.
    for vol_key in "${VOL_KEYS[@]}"; do
      if [[ "${VOL_NAMES[$vol_key]}" == "$name" && -z "${RAW_PG_VOLS[$vol_key]+x}" ]] \
        && tar -tzf "${EXTRACT}/volumes/${vol_key}.tar.gz" 2>/dev/null | grep -E '(^|/)PG_VERSION$' >/dev/null; then
        RAW_PG_VOLS["$vol_key"]="$db_id"
        PENDING_WARNINGS+=("Volume '${name}' holds the raw files of Postgres database '${db_id}'; restoring the dump instead of the volume. Any other files in it stay in the archive (volumes/${vol_key}.tar.gz)")
      fi
    done
    podman volume exists "$name" || rc=$?
    if (( rc == 1 )); then
      return 0
    elif (( rc != 0 )); then
      die "Could not check for existing Postgres volume '${name}' (podman exit ${rc})"
    fi
    dir="$(podman volume inspect --format '{{.Mountpoint}}' "$name")" \
      || die "Could not inspect Postgres volume '${name}'"
    where="volume '${name}'"
    hint="run: podman volume rm ${name}"
  fi

  # Data files belong to a mapped container user, so look in its namespace.
  # PG_VERSION marks a database; initdb refuses any other non-empty directory.
  # shellcheck disable=SC2016
  state="$(podman unshare sh -c '
    if [ "$2" = "?" ]; then
      found=$(find "$1" -maxdepth 3 -name PG_VERSION -print) || exit 1
      [ -z "$found" ] || echo data
      exit 0
    fi
    dir=$1${2:+/$2}
    [ -d "$dir" ] || exit 0
    if [ -e "$dir/PG_VERSION" ]; then echo data; exit 0; fi
    found=$(ls -A "$dir") || exit 1
    [ -z "$found" ] || echo other
  ' _ "$dir" "$subdir")" || die "Could not look inside Postgres ${where}"

  case "$state" in
    data)
      PG_WITH_DATA["$db_id"]=1
      [[ "$RESUMING" != true ]] || return 0
      if [[ "$FORCE" == true ]] && resume_file_matches; then
        hint+=". Or, to finish the earlier restore of this backup and keep that data, run this again without --force"
      fi
      die "Postgres database '${db_id}' already has data in ${where}, and its dump can only be restored into an empty database (even with --force). Nothing was changed. Back up that data if you need it, stop ${svc_key}.service, then ${hint}"
      ;;
    other)
      die "Postgres database '${db_id}' cannot be created in ${where}: its data directory is not empty (for example lost+found on a mount point), and Postgres refuses that. Nothing was changed. Empty the directory, or point PGDATA at a subdirectory"
      ;;
  esac
}

# Logical dumps only load into an empty database. Refuse up front when a
# Postgres service would start on existing data, instead of failing in step 6
# after files and volumes were already replaced. Applies with --force too.
# A PGDATA built into a custom image is not visible here.
check_postgres_targets_empty() {
  local i m db_id svc_key unit dest pgdata subdir
  local -a srcs=() dests=()

  for i in "${!DB_PG_IDS[@]}"; do
    db_id="${DB_PG_IDS[$i]}"
    svc_key="${CONTAINER_TO_SVC[${DB_PG_CONTAINERS[$i]}]}"
    unit="${svc_key}.container"
    load_unit_settings "$unit" Container || die_missing_db_unit "$db_id" "$unit"
    collect_unit_pgdata
    collect_unit_mounts
    srcs=("${MOUNT_SRCS[@]}")
    dests=("${MOUNT_DESTS[@]}")

    for pgdata in "${PGDATAS[@]}"; do
      pgdata="${pgdata%/}"
      for m in "${!srcs[@]}"; do
        dest="${dests[$m]%/}"
        if [[ -n "$pgdata" ]]; then
          if [[ "$pgdata" == "$dest" ]]; then
            subdir=""
          elif [[ "$pgdata" == "$dest"/* ]]; then
            subdir="${pgdata#"$dest"/}"
          else
            continue
          fi
        elif [[ "$dest" == /var/lib/postgresql/data ]]; then
          subdir=""
        elif [[ "$dest" == /var/lib/postgresql ]]; then
          subdir="?"
        else
          continue
        fi
        check_postgres_mount "$db_id" "$svc_key" "${srcs[$m]}" "$subdir"
      done
    done
  done
}

# -----------------------------------------------------------------------------
# Finishing an earlier restore of the same backup
#
# Once every volume and database is restored, only starting the remaining
# services is left. If that fails (say, a port is not allowed), a rerun must
# not load the data again, so record what was restored and pick up from there.
# -----------------------------------------------------------------------------
RESUMING=false
declare -A PG_WITH_DATA=()

# Identifies the backup and the volumes and containers its data went into. A
# removed or recreated one no longer matches, so the restore starts over.
print_resume_state() {
  local sum vol_key i container id
  sum="$(sha256sum < "$ARCHIVE")" || return 1
  printf 'archive\t%s\n' "${sum%% *}"
  for vol_key in "${VOL_KEYS[@]}"; do
    [[ -z "${RAW_PG_VOLS[$vol_key]+x}" ]] || continue
    id="$(podman volume inspect --format '{{.CreatedAt}}' "${VOL_NAMES[$vol_key]}" 2>/dev/null)" || return 1
    printf 'volume\t%s\t%s\n' "${VOL_NAMES[$vol_key]}" "$id"
  done
  # Command databases may live inside the container itself. Postgres data is
  # looked up in its volume or directory instead.
  for i in "${!DB_CMD_IDS[@]}"; do
    container="${DB_CMD_CONTAINERS[$i]}"
    id="$(podman inspect --format '{{.Id}}' "$container" 2>/dev/null)" || return 1
    printf 'container\t%s\t%s\n' "$container" "$id"
  done
}

resume_file_matches() {
  local state
  [[ -f "$RESUME_FILE" && ! -L "$RESUME_FILE" ]] || return 1
  state="$(print_resume_state)" || return 1
  [[ "$state" == "$(cat -- "$RESUME_FILE")" ]]
}

write_resume_file() {
  local state
  state="$(print_resume_state)" || return 1
  mkdir -p "$LOG_DIR" || return 1
  rm -f -- "$RESUME_FILE" || return 1
  printf '%s\n' "$state" > "$RESUME_FILE"
}

# --force asks for everything to be replaced, so it never resumes.
check_resume() {
  local db_id
  local -a warnings=("${PENDING_WARNINGS[@]}")

  [[ "$FORCE" != true ]] || return 0
  [[ -f "$RESUME_FILE" ]] || return 0
  RESUMING=true
  check_postgres_targets_empty # with RESUMING, only notes which have data
  for db_id in "${DB_PG_IDS[@]}"; do
    [[ -n "${PG_WITH_DATA[$db_id]+x}" ]] || RESUMING=false
  done
  resume_file_matches || RESUMING=false
  if [[ "$RESUMING" != true ]]; then
    RAW_PG_VOLS=()
  fi
  PENDING_WARNINGS=("${warnings[@]}")
}

# -----------------------------------------------------------------------------
# Step 2: Verify checksums & validate spec/metadata
# -----------------------------------------------------------------------------
step_verify_checksums_and_spec() {
  local csum_file="${EXTRACT}/meta/checksums.sha256"
  local find_list="${WORK}/extracted-files.nul"
  local bad_list="${WORK}/extracted-unexpected.nul"
  local plain_sums="${WORK}/plain.sha256"
  local line lineno=0 csum_path sf i vol_key db_id req_rel d found_path rel unit f sum
  local -A csum_seen=()
  local -a escaped_sums=() escaped_paths=()

  validate_regular_file "$csum_file" "meta/checksums.sha256"
  : > "$plain_sums" || return $?
  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    if [[ "$line" =~ ^[0-9a-f]{64}\ \ (.+)$ ]]; then
      csum_path="${BASH_REMATCH[1]}"
      printf '%s\n' "$line" >> "$plain_sums" || return $?
    elif [[ "$line" =~ ^\\([0-9a-f]{64})\ \ (([^\\]|\\[\\nr])+)$ ]]; then
      # sha256sum starts the line with a backslash when it escaped the name.
      # Not every `sha256sum -c` reads such lines (uutils skips them), so these
      # files are compared below.
      printf -v csum_path '%b' "${BASH_REMATCH[2]}"
      escaped_sums+=("${BASH_REMATCH[1]}")
      escaped_paths+=("$csum_path")
    else
      die "meta/checksums.sha256:${lineno}: invalid checksum line"
    fi
    if [[ "$csum_path" == /* ]] || has_dotdot_segment "$csum_path"; then
      die "meta/checksums.sha256:${lineno}: unsafe path '${csum_path}'"
    fi
    csum_seen["$csum_path"]=1
  done < "$csum_file"

  (cd "$EXTRACT" && sha256sum -c "$plain_sums") || return $?
  for i in "${!escaped_paths[@]}"; do
    sum="$(sha256sum < "${EXTRACT}/${escaped_paths[$i]}")" || return $?
    if [[ "${sum%% *}" != "${escaped_sums[$i]}" ]]; then
      printf '%q: FAILED\n' "${escaped_paths[$i]}" >&2
      return 1
    fi
    printf '%q: OK\n' "${escaped_paths[$i]}"
  done
  rm -f -- "$plain_sums"

  for req_rel in \
    meta/images.tsv \
    meta/paths.tsv \
    files/stack/backup.spec \
    files/stack/backup.pub \
    files/stack/backup.env \
    bin/stack-backup.sh; do
    if [[ -z "${csum_seen[$req_rel]+x}" ]]; then
      die "meta/checksums.sha256: missing required entry '${req_rel}'"
    fi
  done

  for d in databases volumes files bin; do
    if [[ -e "${EXTRACT}/${d}" || -L "${EXTRACT}/${d}" ]]; then
      if [[ -L "${EXTRACT}/${d}" || ! -d "${EXTRACT}/${d}" ]]; then
        die "Extracted top-level entry '${d}' must be a directory"
      fi
      (cd "$EXTRACT" && find "$d" ! -type d ! -type f -print0) > "$bad_list" \
        || die "Failed to inspect extracted entries under '${d}'"
      if [[ -s "$bad_list" ]]; then
        IFS= read -r -d '' found_path < "$bad_list" || true
        die "Unexpected non-regular entry in backup archive: '${found_path}'"
      fi
      (cd "$EXTRACT" && find "$d" -type f -print0) > "$find_list" \
        || die "Failed to enumerate extracted files under '${d}'"
      while IFS= read -r -d '' found_path; do
        rel="${found_path#./}"
        if [[ -z "${csum_seen[$rel]+x}" ]]; then
          die "meta/checksums.sha256: missing entry for extracted file '${rel}'"
        fi
      done < "$find_list"
    fi
  done
  rm -f -- "$find_list" "$bad_list"

  load_backup_spec "${EXTRACT}/files/stack/backup.spec"
  load_images_tsv "${EXTRACT}/meta/images.tsv"
  load_paths_tsv "${EXTRACT}/meta/paths.tsv"

  validate_regular_file "${EXTRACT}/files/stack/backup.pub" "files/stack/backup.pub"
  validate_regular_file "${EXTRACT}/files/stack/backup.env" "files/stack/backup.env"
  validate_regular_file "${EXTRACT}/bin/stack-backup.sh" "bin/stack-backup.sh"

  if [[ "$INCLUDE_RCLONE_CONF" == "true" ]]; then
    validate_regular_file "${EXTRACT}/files/stack/rclone.conf" "files/stack/rclone.conf"
    if [[ -z "${csum_seen[files/stack/rclone.conf]+x}" ]]; then
      die "meta/checksums.sha256: missing required entry 'files/stack/rclone.conf'"
    fi
  fi

  for sf in "${STACK_FILES[@]}"; do
    validate_regular_file "${EXTRACT}/files/stack/${sf}" "files/stack/${sf}"
    if [[ -z "${csum_seen[files/stack/${sf}]+x}" ]]; then
      die "meta/checksums.sha256: missing required entry 'files/stack/${sf}'"
    fi
  done
  for i in "${!VOL_KEYS[@]}"; do
    vol_key="${VOL_KEYS[$i]}"
    validate_regular_file "${EXTRACT}/volumes/${vol_key}.tar.gz" "volumes/${vol_key}.tar.gz"
    if [[ -z "${csum_seen[volumes/${vol_key}.tar.gz]+x}" ]]; then
      die "meta/checksums.sha256: missing required entry 'volumes/${vol_key}.tar.gz'"
    fi
  done
  for i in "${!DB_PG_IDS[@]}"; do
    db_id="${DB_PG_IDS[$i]}"
    validate_regular_file "${EXTRACT}/databases/${db_id}.sql.gz" "databases/${db_id}.sql.gz"
    if [[ -z "${csum_seen[databases/${db_id}.sql.gz]+x}" ]]; then
      die "meta/checksums.sha256: missing required entry 'databases/${db_id}.sql.gz'"
    fi
  done
  for i in "${!DB_CMD_IDS[@]}"; do
    db_id="${DB_CMD_IDS[$i]}"
    validate_regular_file "${EXTRACT}/databases/${db_id}.dump.gz" "databases/${db_id}.dump.gz"
    if [[ -z "${csum_seen[databases/${db_id}.dump.gz]+x}" ]]; then
      die "meta/checksums.sha256: missing required entry 'databases/${db_id}.dump.gz'"
    fi
  done

  for f in "${EXTRACT}/files/quadlets/"* "${EXTRACT}/files/quadlets/"*.d/*.conf; do
    if [[ -f "$f" ]]; then
      QUADLET_FILES+=("${f#"${EXTRACT}/files/quadlets/"}")
    fi
  done

  # Archives from older runners may lack a declared Quadlet. Warn rather than
  # refuse, so the data in them can still be recovered.
  for unit in "${UNITS[@]}"; do
    if [[ ! -f "${EXTRACT}/files/quadlets/${unit}" && ! -f "${HOME}/.config/containers/systemd/${unit}" ]]; then
      PENDING_WARNINGS+=("Quadlet '${unit}' is declared in backup.spec but missing from this archive; services that use it will not start until you recreate it in ~/.config/containers/systemd")
    fi
  done

  check_resume
  if [[ "$RESUMING" == true ]]; then
    printf 'This backup was already restored up to step 6; only step 7 is left\n'
    return 0
  fi
  if [[ "$HAS_OCI_IMAGES" == true && -z "$RCLONE_CONF_ARG" && ! -f "${EXTRACT}/files/stack/rclone.conf" \
    && ! -f "${HOME}/.config/stack/rclone.conf" ]]; then
    die "Missing rclone config required for OCI image download: pass it as the 3rd argument. Nothing was changed"
  fi
  check_no_overwrites
  check_postgres_targets_empty
  check_volumes_replaceable
}

# -----------------------------------------------------------------------------
# Step 3: Pre-check inner tarballs & target writability, then restore files
# -----------------------------------------------------------------------------
step_restore_files() {
  local i rel kind dest src dest_dir expected_base entry entry_count f base vol_key
  local -a env_dests=() tar_cmd=()
  local oci_dest_resolved

  # 1. Pre-validate all inner tarballs and verify writability BEFORE writing anything
  for i in "${!PATH_RELS[@]}"; do
    rel="${PATH_RELS[$i]}"
    kind="${PATH_KINDS[$i]}"
    dest="${PATH_DESTS[$i]}"
    src="${EXTRACT}/${rel}"

    if [[ "$rel" == files/paths/* ]]; then
      validate_tar_archive "$src" gzip "$rel" any
      if [[ "$kind" == "file" ]]; then
        expected_base="$(basename -- "$dest")"
        entry_count=0
        tar -tzf "$src" > "${WORK}/single-list.tmp" || die "Failed to list ${rel}"
        while IFS= read -r entry; do
          entry_count=$((entry_count + 1))
          if [[ "$entry" != "$expected_base" && "$entry" != "./${expected_base}" ]]; then
            die "Single-file archive ${rel} contains unexpected entry '${entry}' (expected '${expected_base}')"
          fi
        done < "${WORK}/single-list.tmp"
        rm -f -- "${WORK}/single-list.tmp"
        if (( entry_count != 1 )); then
          die "Single-file archive ${rel} expected 1 entry, got ${entry_count}"
        fi
        tar -tvzf "$src" > "${WORK}/single-verb.tmp" || die "Failed to inspect ${rel}"
        while IFS= read -r entry; do
          [[ -n "$entry" ]] || continue
          if [[ "${entry:0:1}" != "-" ]]; then
            die "Single-file archive ${rel} must contain a regular file, got entry '${entry}'"
          fi
        done < "${WORK}/single-verb.tmp"
        rm -f -- "${WORK}/single-verb.tmp"
      fi
    fi

    if [[ "$kind" == "dir" ]]; then
      check_dir_writability "$dest" "$rel"
      check_stale_dir_links "$dest" "$rel"
    else
      check_file_writability "$dest" "$rel"
    fi
  done

  for vol_key in "${VOL_KEYS[@]}"; do
    rel="volumes/${vol_key}.tar.gz"
    if [[ -z "${RAW_PG_VOLS[$vol_key]+x}" ]] && has_escaping_symlink "${EXTRACT}/${rel}"; then
      validate_tar_archive "${EXTRACT}/${rel}" gzip "$rel" any
      TAR_VOLS["$vol_key"]=1
    fi
  done

  # Pre-check target writability for quadlets, stack files, systemd user units, and backup runner
  for rel in "${QUADLET_FILES[@]}"; do
    dest="${HOME}/.config/containers/systemd/${rel}"
    if [[ "$rel" == */* && -L "${dest%/*}" ]]; then
      dest="${dest%/*}" # the link itself is replaced
    fi
    check_file_writability "$dest" "files/quadlets/${rel}"
  done

  if [[ -d "${EXTRACT}/files/stack" ]]; then
    shopt -s nullglob
    for f in "${EXTRACT}/files/stack/"*; do
      [[ -f "$f" && ! -L "$f" ]] || continue
      base="$(basename -- "$f")"
      check_file_writability "${HOME}/.config/stack/${base}" "files/stack/${base}"
    done
    shopt -u nullglob
  fi

  if [[ -d "${EXTRACT}/files/systemd-user" ]]; then
    shopt -s nullglob
    for f in "${EXTRACT}/files/systemd-user/"*; do
      [[ -f "$f" && ! -L "$f" ]] || continue
      base="$(basename -- "$f")"
      check_file_writability "${HOME}/.config/systemd/user/${base}" "files/systemd-user/${base}"
    done
    shopt -u nullglob
  fi

  check_file_writability "${HOME}/.local/bin/stack-backup.sh" "bin/stack-backup.sh"
  if [[ -f "${EXTRACT}/bin/stack-restore.sh" ]]; then
    check_file_writability "${HOME}/.local/bin/stack-restore.sh" "bin/stack-restore.sh"
  fi

  # Pre-check OCI destination writability (custom or default)
  for i in "${!IMG_IDS[@]}"; do
    if [[ "${IMG_KINDS[$i]}" == "oci" ]]; then
      if [[ "${IMG_DESTS[$i]}" != "-" ]]; then
        oci_dest_resolved="$(resolve_path_spec "${IMG_DESTS[$i]}" "meta/images.tsv:${IMG_IDS[$i]}")"
      else
        oci_dest_resolved="${HOME}/.local/share/stack/images/${IMG_IDS[$i]}.oci.tar"
      fi
      check_file_writability "$oci_dest_resolved" "OCI image destination (${IMG_IDS[$i]})"
    fi
  done

  # From here on, files and data change
  rm -f -- "$RESUME_FILE" || return $?

  # 2. Create base directories
  mkdir -p \
    "${HOME}/.config/containers/systemd" \
    "${HOME}/.config/stack" \
    "${HOME}/.config/systemd/user" \
    "${HOME}/.local/bin" \
    "${HOME}/.local/share/stack/images" || return $?

  # 3. Restore files/quadlets/*
  for rel in "${QUADLET_FILES[@]}"; do
    dest="${HOME}/.config/containers/systemd/${rel}"
    if [[ "$rel" == */* ]]; then
      if [[ -L "${dest%/*}" ]]; then
        rm -f -- "${dest%/*}" || return $?
      fi
      mkdir -p -- "${dest%/*}" || return $?
    fi
    cp --remove-destination -p -- "${EXTRACT}/files/quadlets/${rel}" "$dest" || return $?
  done

  # 4. Restore files/stack/*
  shopt -s nullglob
  for f in "${EXTRACT}/files/stack/"*; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    cp --remove-destination -p -- "$f" "${HOME}/.config/stack/$(basename -- "$f")" || return $?
  done
  shopt -u nullglob

  # 5. Restore files/env/* and files/paths/*
  if (( ${#STALE_DIR_LINKS[@]} > 0 )); then
    rm -f -- "${STALE_DIR_LINKS[@]}" 2>/dev/null || podman unshare rm -f -- "${STALE_DIR_LINKS[@]}" || return $?
  fi
  for i in "${!PATH_RELS[@]}"; do
    rel="${PATH_RELS[$i]}"
    kind="${PATH_KINDS[$i]}"
    dest="${PATH_DESTS[$i]}"
    src="${EXTRACT}/${rel}"
    tar_cmd=(tar --no-same-owner)
    if has_saved_owners "$rel"; then
      tar_cmd=(podman unshare tar --numeric-owner --same-owner)
    fi

    if [[ "$rel" == files/env/* ]]; then
      dest_dir="$(dirname -- "$dest")"
      mkdir -p "$dest_dir" || return $?
      cp --remove-destination -- "$src" "$dest" || return $?
      env_dests+=("$dest")
    elif [[ "$kind" == "dir" ]]; then
      if [[ "$FORCE" == true && -L "$dest" ]]; then
        rm -f -- "$dest" || return $?
      fi
      mkdir -p "$dest" || return $?
      "${tar_cmd[@]}" -xzpf "$src" -C "$dest" || return $?
    else
      dest_dir="$(dirname -- "$dest")"
      mkdir -p "$dest_dir" || return $?
      "${tar_cmd[@]}" -xzpf "$src" -C "$dest_dir" || return $?
    fi
  done

  # 6. Restore bin/stack-backup.sh (0700)
  cp --remove-destination -- "${EXTRACT}/bin/stack-backup.sh" "${HOME}/.local/bin/stack-backup.sh" || return $?
  chmod 700 "${HOME}/.local/bin/stack-backup.sh" || return $?
  # A copy that is already here may be newer, or the one running now: keep it
  dest="${HOME}/.local/bin/stack-restore.sh"
  if [[ -f "${EXTRACT}/bin/stack-restore.sh" && ! -e "$dest" && ! -L "$dest" ]]; then
    cp -- "${EXTRACT}/bin/stack-restore.sh" "$dest" || return $?
    chmod 700 "$dest" || return $?
  fi

  # 7. Restore files/systemd-user/*
  if [[ -d "${EXTRACT}/files/systemd-user" ]]; then
    shopt -s nullglob
    for f in "${EXTRACT}/files/systemd-user/"*; do
      [[ -f "$f" && ! -L "$f" ]] || continue
      cp --remove-destination -p -- "$f" "${HOME}/.config/systemd/user/$(basename -- "$f")" || return $?
    done
    shopt -u nullglob
  fi

  # 8. Enforce chmod 600 on secrets and spec files
  for base in backup.spec backup.pub backup.env rclone.conf; do
    if [[ -f "${HOME}/.config/stack/${base}" ]]; then
      chmod 600 "${HOME}/.config/stack/${base}" || return $?
    fi
  done
  for dest in "${env_dests[@]}"; do
    chmod 600 "$dest" || return $?
  done

  # 9. Resolve RCLONE_CONF (3rd CLI arg > restored ~/.config/stack/rclone.conf)
  #    and parse BACKUP_BUCKET strictly only if oci entries exist.
  if [[ -n "$RCLONE_CONF_ARG" ]]; then
    RCLONE_CONF="$RCLONE_CONF_ARG"
  elif [[ -f "${HOME}/.config/stack/rclone.conf" ]]; then
    RCLONE_CONF="${HOME}/.config/stack/rclone.conf"
  else
    RCLONE_CONF=""
  fi

  if [[ "$HAS_OCI_IMAGES" == true ]]; then
    if [[ -z "$RCLONE_CONF" || ! -f "$RCLONE_CONF" ]]; then
      die "Missing rclone config required for OCI image download (pass as 3rd argument or include files/stack/rclone.conf in archive)"
    fi
    load_backup_bucket "${HOME}/.config/stack/backup.env"
  fi
}

# -----------------------------------------------------------------------------
# Step 4: Fetch, verify & load images
# -----------------------------------------------------------------------------
step_fetch_load_images() {
  local i img_id expected_tag kind ref sha dest_spec image_archive image_staged image_tar

  if (( ${#IMG_IDS[@]} == 0 )); then
    printf 'No images listed in meta/images.tsv\n'
    return 0
  fi

  for i in "${!IMG_IDS[@]}"; do
    img_id="${IMG_IDS[$i]}"
    expected_tag="${IMG_TAGS[$i]}"
    kind="${IMG_KINDS[$i]}"
    ref="${IMG_REFS[$i]}"
    sha="${IMG_SHAS[$i]}"
    dest_spec="${IMG_DESTS[$i]}"

    # Digest-pinned service images: pull exactly that digest. Podman refuses to
    # tag a digest reference, and the Quadlet resolves it without a tag. The
    # Quadlet wins over the recorded digest: that one is read from the running
    # container, and may name the same image by its per-platform digest.
    if [[ "$kind" != "oci" && "$expected_tag" == *@*:* ]]; then
      if [[ "$kind" == "digest" && "${ref#*@}" != "${expected_tag#*@}" ]]; then
        printf 'Note: image %s was recorded as %s; using the digest pinned in its Quadlet\n' "$img_id" "$ref"
      fi
      ref="${expected_tag%%@*}"
      if [[ "${ref##*/}" == *:* ]]; then
        ref="${ref%:*}"
      fi
      ref="${ref}@${expected_tag#*@}"
      printf 'Pulling digest-pinned image %s: %s\n' "$img_id" "$ref"
      podman pull "$ref" || return $?
      continue
    fi

    case "$kind" in
      oci)
        image_archive="${WORK}/${img_id}.oci.tar.age"
        image_staged="${WORK}/${img_id}.oci.tar"
        if [[ "$dest_spec" != "-" ]]; then
          image_tar="$(resolve_path_spec "$dest_spec" "meta/images.tsv:${img_id}")"
        else
          image_tar="${HOME}/.local/share/stack/images/${img_id}.oci.tar"
        fi

        printf 'Fetching OCI image %s from %s:%s/%s\n' "$img_id" "$REMOTE" "$BACKUP_BUCKET" "$ref"
        rclone --config "$RCLONE_CONF" copyto \
          "${REMOTE}:${BACKUP_BUCKET}/${ref}" \
          "$image_archive" || return $?
        age -d -i "$KEY_FILE" "$image_archive" > "$image_staged" || return $?
        printf '%s  %s\n' "$sha" "$image_staged" | sha256sum -c - || return $?
        mkdir -p "$(dirname -- "$image_tar")" || return $?
        mv -f -- "$image_staged" "$image_tar" || return $?
        podman load -i "$image_tar" || return $?
        rm -f -- "$image_archive"
        ;;
      digest)
        printf 'Pulling pinned digest image %s: %s\n' "$img_id" "$ref"
        podman pull "$ref" || return $?
        podman tag "$ref" "$expected_tag" || return $?
        ;;
      none)
        printf 'WARN: image %s has no pinned digest or OCI archive; pulling mutable tag %s\n' "$img_id" "$expected_tag"
        PENDING_WARNINGS+=("Image '${img_id}' has no pinned digest or OCI archive; using mutable tag ${expected_tag}")
        podman pull "$expected_tag" || return $?
        ;;
    esac
  done
}

# -----------------------------------------------------------------------------
# Step 5: Restore named volumes
# -----------------------------------------------------------------------------
# Podman's export leaves out the owner and mode of the volume's top folder.
# Archives from older runners do not have them.
restore_volume_owner() {
  local vol_name="$1" owner_file="$2"
  local line mountpoint

  if [[ ! -f "$owner_file" ]]; then
    printf 'This archive has no owner and mode for the top folder of volume %s\n' "$vol_name"
    return 0
  fi
  line="$(< "$owner_file")"
  if [[ ! "$line" =~ ^([0-9]+:[0-9]+)\ ([0-7]{1,4})$ ]]; then
    printf 'ERROR: Invalid owner and mode for volume %s in the archive\n' "$vol_name" >&2
    return 1
  fi
  mountpoint="$(podman volume inspect --format '{{.Mountpoint}}' "$vol_name")" || return $?
  # chown can clear setgid, so the mode comes second
  podman unshare chown -- "${BASH_REMATCH[1]}" "$mountpoint" || return $?
  podman unshare chmod -- "${BASH_REMATCH[2]}" "$mountpoint" || return $?
}

# Running containers keep a volume in use, and would write to it meanwhile.
# On a new server the services don't run, or don't exist: nothing to stop then.
stop_declared_services() {
  local unit state
  local -a units=()

  for unit in "${SVC_KEYS[@]/%/.service}" ${CADDY_IMAGE:+caddy.service}; do
    state="$(systemctl --user show --property=ActiveState --value "$unit")" || return $?
    if [[ "$state" != inactive && "$state" != failed ]]; then
      units+=("$unit")
    fi
  done
  if (( ${#units[@]} > 0 )); then
    printf 'Stopping services while their volumes are replaced: %s\n' "${units[*]}"
    systemctl --user stop "${units[@]}" || return $?
  fi
}

step_restore_volumes() {
  local vol_key vol_name mountpoint
  local -a sorted_keys=()

  systemctl --user daemon-reload || return $?

  if (( ${#VOL_KEYS[@]} == 0 )); then
    printf 'No named volumes to restore\n'
    return 0
  fi

  if [[ "$FORCE" == true ]]; then
    stop_declared_services || return $?
  fi

  mapfile -t sorted_keys < <(printf '%s\n' "${VOL_KEYS[@]}" | LC_ALL=C sort)
  for vol_key in "${sorted_keys[@]}"; do
    vol_name="${VOL_NAMES[$vol_key]}"
    if [[ -n "${RAW_PG_VOLS[$vol_key]+x}" ]]; then
      printf 'Skipping volume %s: database %s is restored from its dump\n' "$vol_key" "${RAW_PG_VOLS[$vol_key]}"
      continue
    fi
    printf 'Restoring volume %s (%s)\n' "$vol_key" "$vol_name"
    if [[ "$FORCE" == true ]] && podman volume exists "$vol_name"; then
      podman volume rm "$vol_name" || return $?
    fi
    systemctl --user restart "${vol_key}-volume.service" || return $?
    if [[ -n "${TAR_VOLS[$vol_key]+x}" ]]; then
      printf 'Volume %s has symlinks leading above its top folder: extracting it with tar\n' "$vol_key"
      mountpoint="$(podman volume inspect --format '{{.Mountpoint}}' "$vol_name")" || return $?
      gzip -dc "${EXTRACT}/volumes/${vol_key}.tar.gz" \
        | podman unshare tar --numeric-owner --xattrs --xattrs-include='*' -xpf - -C "$mountpoint" || return $?
    else
      gzip -dc "${EXTRACT}/volumes/${vol_key}.tar.gz" | podman volume import "$vol_name" - || return $?
    fi
    restore_volume_owner "$vol_name" "${EXTRACT}/volumes/${vol_key}.owner" || return $?
  done
}

# -----------------------------------------------------------------------------
# Step 6: Start DB/command services, wait for readiness & restore logical dumps
# -----------------------------------------------------------------------------
wait_for_container_running() {
  local container="$1"
  local timeout="$2"
  local attempts="$timeout" info status health n

  (( attempts < 1 )) && attempts=1
  for (( n = 0; n < attempts; n++ )); do
    info="$(podman inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container" 2>/dev/null || true)"
    if [[ -n "$info" ]]; then
      status="${info%% *}"
      health="${info#* }"
      if [[ "$status" == "running" && ( "$health" == "healthy" || "$health" == "none" ) ]]; then
        return 0
      fi
    fi
    if (( n + 1 < attempts )); then
      sleep 1
    fi
  done
  return 1
}

# Services whose databases are restored in step 6, one <service_key> per line
print_db_services() {
  local container
  for container in "${DB_PG_CONTAINERS[@]}" "${DB_CMD_CONTAINERS[@]}"; do
    printf '%s\n' "${CONTAINER_TO_SVC[$container]}"
  done | LC_ALL=C sort -u
}

# wait_for_command_db <index into DB_CMD_*>
wait_for_command_db() {
  local db_id="${DB_CMD_IDS[$1]}" container="${DB_CMD_CONTAINERS[$1]}" timeout="${DB_CMD_TIMEOUTS[$1]}"
  local j n attempts="$timeout"
  local -a ready_argv=()

  (( attempts < 1 )) && attempts=1
  for j in "${!DB_CMD_READY_IDS[@]}"; do
    if [[ "${DB_CMD_READY_IDS[$j]}" == "$db_id" ]]; then
      ready_argv+=("${DB_CMD_READY_ARGS[$j]}")
    fi
  done

  printf 'Waiting for command database %s in container %s (timeout %ss)\n' "$db_id" "$container" "$timeout"
  if (( ${#ready_argv[@]} == 0 )); then
    if ! wait_for_container_running "$container" "$attempts"; then
      die "Container '${container}' (database '${db_id}') did not become running/healthy within ${timeout}s"
    fi
    return 0
  fi
  for (( n = 0; n < attempts; n++ )); do
    if podman exec "$container" "${ready_argv[@]}" >/dev/null 2>&1; then
      return 0
    fi
    if (( n + 1 < attempts )); then
      sleep 1
    fi
  done
  podman exec "$container" "${ready_argv[@]}" >/dev/null || return $?
  return 1
}

# An app that was running while its database file was replaced (SQLite) still
# has the old one open. The restart replaces the container, so it would lose a
# database that is only inside it.
restart_command_dbs() {
  local i container mounts mount keeps_data
  local -a units=() waits=()
  local -A seen=()

  for i in "${!DB_CMD_IDS[@]}"; do
    container="${DB_CMD_CONTAINERS[$i]}"
    if [[ -z "${seen[$container]+x}" ]]; then
      # Unnamed volumes (64 hex digits) are deleted with the container
      mounts="$(podman inspect --format '{{range .Mounts}}{{if .RW}}{{.Type}}:{{.Name}}{{println}}{{end}}{{end}}' "$container")" || return $?
      keeps_data=false
      while IFS= read -r mount; do
        if [[ -n "$mount" && ! "$mount" =~ ^volume:[0-9a-f]{64}$ ]]; then
          keeps_data=true
        fi
      done <<< "$mounts"
      seen["$container"]="$keeps_data"
      if [[ "$keeps_data" == true ]]; then
        units+=("${CONTAINER_TO_SVC[$container]}.service")
      else
        PENDING_WARNINGS+=("Container '${container}' has no writable named volume or folder, so database '${DB_CMD_IDS[$i]}' is only inside the container and is lost when it restarts. It was not restarted after the restore and may still use its old data")
      fi
    fi
    if [[ "${seen[$container]}" == true ]]; then
      waits+=("$i")
    fi
  done
  if (( ${#units[@]} == 0 )); then
    return 0
  fi

  printf 'Restarting command database services so they open the restored data: %s\n' "${units[*]}"
  systemctl --user restart "${units[@]}" || return $?
  for i in "${waits[@]}"; do
    wait_for_command_db "$i" || return $?
  done
}

# Load the roles saved with a Postgres dump, so its owners and grants exist.
# Archives from older runners do not have them.
restore_postgres_roles() {
  local roles_file="$1" container="$2" user="$3" db_name="$4" pw_env="$5"

  if [[ ! -f "$roles_file" ]]; then
    return 0
  fi
  printf "Restoring Postgres roles into container %s ('already exists' errors are normal here)\n" "$container"
  # The SET lines keep password hashes out of the server's log
  {
    printf "SET log_statement = 'none';\nSET log_min_duration_statement = -1;\nSET log_min_error_statement = 'panic';\n"
    gunzip -c "$roles_file"
  } | podman exec -i "$container" sh -c \
    'PGPASSWORD="$(printenv "$1" 2>/dev/null || true)" psql -w -X -h 127.0.0.1 -U "$2" -d "$3"' \
    _ "$pw_env" "$user" "$db_name" >/dev/null || return $?
}

step_restore_databases() {
  local i j n db_id container user db_name pw_env timeout svc_key attempts ready
  local -a db_svc_keys=()
  local -a restore_argv=()

  if (( ${#DB_PG_IDS[@]} == 0 && ${#DB_CMD_IDS[@]} == 0 )); then
    printf 'No databases to restore\n'
    return 0
  fi

  mapfile -t db_svc_keys < <(print_db_services)
  # Restart, so a service that is already running picks up the restored files.
  # One call, so services that depend on each other restart only once.
  printf 'Starting database/command services: %s\n' "${db_svc_keys[*]}"
  systemctl --user restart "${db_svc_keys[@]/%/.service}" || return $?
  for svc_key in "${db_svc_keys[@]}"; do
    STARTED_SERVICES["$svc_key"]=1
  done

  # Restore PostgreSQL logical dumps
  for i in "${!DB_PG_IDS[@]}"; do
    db_id="${DB_PG_IDS[$i]}"
    container="${DB_PG_CONTAINERS[$i]}"
    user="${DB_PG_USERS[$i]}"
    db_name="${DB_PG_NAMES[$i]}"
    pw_env="${DB_PG_PW_ENVS[$i]}"
    timeout="${DB_PG_TIMEOUTS[$i]}"
    attempts="$timeout"
    (( attempts < 1 )) && attempts=1
    ready=false

    printf 'Waiting for Postgres database %s in container %s (timeout %ss)\n' "$db_id" "$container" "$timeout"
    for (( n = 0; n < attempts; n++ )); do
      if podman exec "$container" pg_isready -h 127.0.0.1 -U "$user" -d "$db_name" >/dev/null 2>&1 \
        && podman exec "$container" sh -c \
          'PGPASSWORD="$(printenv "$1" 2>/dev/null || true)" psql -w -h 127.0.0.1 -U "$2" -d "$3" -c "SELECT 1"' \
          _ "$pw_env" "$user" "$db_name" >/dev/null 2>&1; then
        ready=true
        break
      fi
      # The image creates only POSTGRES_DB; any other database is created here
      if podman exec "$container" sh -c \
        '[ "$3" != "${POSTGRES_DB:-${POSTGRES_USER:-$2}}" ] && PGPASSWORD="$(printenv "$1" 2>/dev/null || true)" createdb -w -h 127.0.0.1 -U "$2" -- "$3"' \
        _ "$pw_env" "$user" "$db_name" >/dev/null 2>&1; then
        printf 'Created Postgres database %s in container %s\n' "$db_name" "$container"
        ready=true
        break
      fi
      if (( n + 1 < attempts )); then
        sleep 1
      fi
    done
    if [[ "$ready" != true ]]; then
      podman exec "$container" pg_isready -h 127.0.0.1 -U "$user" -d "$db_name" >/dev/null || return $?
      podman exec "$container" sh -c \
        'PGPASSWORD="$(printenv "$1" 2>/dev/null || true)" psql -w -h 127.0.0.1 -U "$2" -d "$3" -c "SELECT 1"' \
        _ "$pw_env" "$user" "$db_name" >/dev/null || return $?
      return 1
    fi

    restore_postgres_roles "${EXTRACT}/databases/${db_id}.roles.gz" "$container" "$user" "$db_name" "$pw_env" || return $?

    printf 'Restoring Postgres database %s into container %s\n' "$db_id" "$container"
    gunzip -c "${EXTRACT}/databases/${db_id}.sql.gz" \
      | podman exec -i "$container" sh -c \
        'PGPASSWORD="$(printenv "$1" 2>/dev/null || true)" psql -w -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$2" -d "$3"' \
        _ "$pw_env" "$user" "$db_name" >/dev/null || return $?
  done

  # Restore command-hook logical dumps
  for i in "${!DB_CMD_IDS[@]}"; do
    db_id="${DB_CMD_IDS[$i]}"
    container="${DB_CMD_CONTAINERS[$i]}"
    restore_argv=()
    for j in "${!DB_CMD_RESTORE_IDS[@]}"; do
      if [[ "${DB_CMD_RESTORE_IDS[$j]}" == "$db_id" ]]; then
        restore_argv+=("${DB_CMD_RESTORE_ARGS[$j]}")
      fi
    done

    wait_for_command_db "$i" || return $?

    printf 'Restoring command database %s into container %s\n' "$db_id" "$container"
    gunzip -c "${EXTRACT}/databases/${db_id}.dump.gz" \
      | podman exec -i "$container" "${restore_argv[@]}" >/dev/null || return $?
  done

  restart_command_dbs || return $?
}

# -----------------------------------------------------------------------------
# Step 7: Start remaining services & enable backup timer
# -----------------------------------------------------------------------------
start_remaining_services() {
  local svc_key
  local -a db_svcs=()
  local -a sorted_svcs=()
  local -a start_units=()

  if [[ "$RESUMING" == true ]] && (( ${#DB_PG_IDS[@]} + ${#DB_CMD_IDS[@]} > 0 )); then
    # 'start' leaves running databases alone, with the data restored earlier
    mapfile -t db_svcs < <(print_db_services)
    printf 'Starting database/command services if stopped: %s\n' "${db_svcs[*]}"
    systemctl --user start "${db_svcs[@]/%/.service}" || return $?
    for svc_key in "${db_svcs[@]}"; do
      STARTED_SERVICES["$svc_key"]=1
    done
  fi

  if (( ${#SVC_KEYS[@]} > 0 )); then
    mapfile -t sorted_svcs < <(printf '%s\n' "${SVC_KEYS[@]}" | LC_ALL=C sort)
    for svc_key in "${sorted_svcs[@]}"; do
      if [[ -z "${STARTED_SERVICES[$svc_key]+x}" ]]; then
        start_units+=("${svc_key}.service")
        STARTED_SERVICES["$svc_key"]=1
      fi
    done
  fi

  if [[ -n "$CADDY_IMAGE" ]]; then
    start_units+=("caddy.service")
    STARTED_SERVICES["caddy"]=1
  fi

  if (( ${#start_units[@]} > 0 )); then
    printf 'Starting remaining services: %s\n' "${start_units[*]}"
    # As above: 'start' would leave a running container on its old settings
    systemctl --user restart "${start_units[@]}" || return $?
  else
    printf 'All declared services already started\n'
  fi

  if [[ -f "${HOME}/.config/systemd/user/stack-backup.timer" ]]; then
    systemctl --user enable --now stack-backup.timer || return $?
  fi
}

step_start_remaining_services() {
  local rc=0
  start_remaining_services || rc=$?
  if (( rc != 0 )) && [[ -f "$RESUME_FILE" ]]; then
    printf '\nAll files, volumes and databases were restored, but not every service started and the backup timer may be off.\n'
    printf 'Fix the cause, then run the same command again without --force. It will only repeat this step.\n'
  fi
  return "$rc"
}

# -----------------------------------------------------------------------------
# Execute 7-step restore
# -----------------------------------------------------------------------------
run_step "[1/7] Decrypting and pre-validating archive" step_decrypt_validate_outer
run_step "[2/7] Verifying checksums and validating spec/metadata" step_verify_checksums_and_spec
if [[ "$RESUMING" == true ]]; then
  printf 'Finishing the earlier restore of this backup: its files, images, volumes and databases are already in place, so steps 3 to 6 are skipped.\n'
else
  run_step "[3/7] Pre-checking archives, writability, and restoring files" step_restore_files
  run_step "[4/7] Fetching, verifying, and loading images" step_fetch_load_images
  run_step "[5/7] Restoring named volumes" step_restore_volumes
  run_step "[6/7] Starting databases, waiting for readiness, and restoring dumps" step_restore_databases
  # Without it a rerun starts over, so failing to write it is no reason to stop
  write_resume_file || true
fi
run_step "[7/7] Starting remaining services and enabling backup timer" step_start_remaining_services

# -----------------------------------------------------------------------------
# Post-start verification: healthchecks & container state
# -----------------------------------------------------------------------------
ALL_OK=true
declare -a FAIL_UNITS=()
declare -A FAIL_UNIT_SEEN=()

# These run outside the steps, so add them to the log here
log_line() {
  if [[ "$VERBOSE" != true ]]; then
    printf '%s\n' "$*" >> "$LOG_FILE"
  fi
}

check_failed() {
  ALL_OK=false
  print_warn "$*"
  log_line "WARN: $*"
}

log_line ""
log_line "--- Verifying healthchecks and containers ---"

record_fail_unit() {
  local unit="$1"
  if [[ -n "$unit" && "$unit" != "-" && -z "${FAIL_UNIT_SEEN[$unit]+x}" ]]; then
    FAIL_UNIT_SEEN["$unit"]=1
    FAIL_UNITS+=("$unit")
  fi
}

if (( ${#HC_URLS[@]} > 0 )); then
  if command -v curl >/dev/null 2>&1; then
    for i in "${!HC_URLS[@]}"; do
      hc_url="${HC_URLS[$i]}"
      hc_insecure="${HC_INSECURES[$i]}"
      hc_expect="${HC_EXPECTS[$i]}"
      hc_timeout="${HC_TIMEOUTS[$i]}"
      hc_svc="${HC_SERVICES[$i]}"
      hc_attempts="$hc_timeout"
      (( hc_attempts < 1 )) && hc_attempts=1

      curl_args=(-sS -g -o /dev/null -w '%{http_code}')
      if [[ "$hc_insecure" == "true" ]]; then
        curl_args+=(-k)
      fi

      if [[ "$USE_FANCY" == true ]]; then
        printf 'Waiting for %s (expect %s)... ' "$hc_url" "$hc_expect"
      fi

      hc_ok=false
      last_code="none"
      deadline=$((SECONDS + hc_attempts))
      while true; do
        remaining=$((deadline - SECONDS))
        if (( remaining < 1 )); then
          break
        fi
        connect_timeout=5
        if (( remaining < connect_timeout )); then
          connect_timeout="$remaining"
        fi
        code="$(curl "${curl_args[@]}" --connect-timeout "$connect_timeout" --max-time "$remaining" "$hc_url" 2>/dev/null || true)"
        if [[ -n "$code" ]]; then
          last_code="$code"
        fi
        if [[ "$code" == "$hc_expect" ]]; then
          hc_ok=true
          break
        fi
        if (( SECONDS >= deadline )); then
          break
        fi
        sleep 1
      done

      if [[ "$USE_FANCY" == true ]]; then
        printf '\r\033[K'
      fi

      if [[ "$hc_ok" != true ]]; then
        check_failed "Healthcheck failed: ${hc_url} (expected HTTP ${hc_expect}, got ${last_code}, timeout ${hc_timeout}s)"
        record_fail_unit "$hc_svc"
      fi
    done
  else
    check_failed "curl not found; skipping HTTP healthcheck verification"
  fi
fi

# Verify every declared container is running and not unhealthy
declare -a CHECK_CONTAINERS=()
declare -a CHECK_SVCS=()
for svc_key in "${SVC_KEYS[@]}"; do
  CHECK_CONTAINERS+=("${SVC_CONTAINERS[$svc_key]}")
  CHECK_SVCS+=("$svc_key")
done
if [[ -n "$CADDY_IMAGE" ]]; then
  CHECK_CONTAINERS+=("caddy")
  CHECK_SVCS+=("caddy")
fi

for i in "${!CHECK_CONTAINERS[@]}"; do
  ctr="${CHECK_CONTAINERS[$i]}"
  svc_key="${CHECK_SVCS[$i]}"
  info="$(podman inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$ctr" 2>/dev/null || printf 'missing unknown')"
  c_status="${info%% *}"
  c_health="${info#* }"
  if [[ "$c_status" != "running" || "$c_health" == "unhealthy" ]]; then
    check_failed "Container '${ctr}' (service ${svc_key}.service) is not healthy (status=${c_status}, health=${c_health})"
    record_fail_unit "$svc_key"
  fi
done

TOTAL_DUR="$(human_dur "$((SECONDS - RUN_STARTED))")"
if [[ "$ALL_OK" == true ]]; then
  rm -f -- "$RESUME_FILE"
  log_line "Restore complete (${TOTAL_DUR})"
  print_ok "Restore complete (${TOTAL_DUR})"
else
  check_failed "Restore finished (${TOTAL_DUR}) with failing verification checks."
  for unit in "${FAIL_UNITS[@]}"; do
    printf 'Inspect logs with: journalctl --user -u %s.service -n 50 --no-pager\n' "$unit" >&2
  done
  exit 1
fi
