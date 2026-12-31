#!/usr/bin/env bash
# =============================================================================
# setup-backup.sh — Makeshack Guided Offsite Backup Setup
#
# Interactively configures:
#   - ~/.config/stack/backup.pub   (age public key ONLY; private key stays offline)
#   - ~/.config/stack/rclone.conf  (0600, S3-compatible [backups] remote)
#   - ~/.config/stack/backup.env   (0600, BACKUP_BUCKET)
#
# Installs the generic manifest-driven stack-backup.sh runner into
# ~/.local/bin/stack-backup.sh (0700) when ~/.config/stack/backup.spec exists,
# with stack-restore.sh beside it, so that every backup includes a copy.
# Never installs hardcoded demo units and never overwrites makeshack apply-
# managed ~/.config/systemd/user/stack-backup.{service,timer} files.
#
# Usage:
#   ./scripts/setup-backup.sh [--version <tag>]
#   MAKESHACK_VERSION=v0.2.2 ./scripts/setup-backup.sh
# =============================================================================

set -Eeuo pipefail
umask 077

REPO="${MAKESHACK_REPO:-simondebbarma/makeshack}"
VERSION="${MAKESHACK_VERSION:-latest}"

STACK_CFG="${HOME}/.config/stack"
BIN_DIR="${HOME}/.local/bin"
USER_SYSTEMD_DIR="${HOME}/.config/systemd/user"
PUBKEY_FILE="${STACK_CFG}/backup.pub"
RCLONE_CONF="${STACK_CFG}/rclone.conf"
BACKUP_SPEC="${STACK_CFG}/backup.spec"
BACKUP_ENV="${STACK_CFG}/backup.env"
BACKUP_SERVICE="${USER_SYSTEMD_DIR}/stack-backup.service"
BACKUP_TIMER="${USER_SYSTEMD_DIR}/stack-backup.timer"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SUMS_WORK_DIR=""

cleanup() {
  if [[ -n "$SUMS_WORK_DIR" && -d "$SUMS_WORK_DIR" ]]; then
    rm -rf "$SUMS_WORK_DIR"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: setup-backup.sh [options]

Options:
  --version <tag>    Release tag for fetching stack-backup.sh if not run from a local clone
                     (default: latest)
  -h, --help         Show this help

Environment variables:
  MAKESHACK_VERSION  Same as --version (overridden by --version flag)
  MAKESHACK_REPO     GitHub repo owner/name (default: simondebbarma/makeshack)
EOF
}

USE_FANCY=false
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-}" != "dumb" ]]; then
  USE_FANCY=true
fi

log() {
  if [[ "$USE_FANCY" == true ]]; then
    printf '\033[32m✓\033[0m %s\n' "$*"
  else
    printf '==> %s\n' "$*"
  fi
}

warn() {
  if [[ "$USE_FANCY" == true ]]; then
    printf '\033[33m!\033[0m %s\n' "$*" >&2
  else
    printf 'WARN: %s\n' "$*" >&2
  fi
}

die() {
  if [[ "$USE_FANCY" == true ]]; then
    printf '\033[31m✗\033[0m %s\n' "$*" >&2
  else
    printf 'ERROR: %s\n' "$*" >&2
  fi
  exit 1
}

trim_ws() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || die "--version requires a value"
      VERSION="$2"
      shift 2
      ;;
    --version=*)
      VERSION="${1#*=}"
      [[ -n "$VERSION" ]] || die "--version requires a non-empty value"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ ! "$VERSION" =~ ^[A-Za-z0-9._-]+$ || "$VERSION" == *..* ]]; then
  die "invalid version '${VERSION}' (expected letters, digits, '.', '_', or '-' without '..')"
fi

prompt_yes_no() {
  local prompt="$1"
  local default="${2:-n}"
  local reply=""
  read -r -p "$prompt" reply || die "input aborted"
  reply="${reply:-$default}"
  case "$reply" in
    [Yy]|[Yy][Ee][Ss]) return 0 ;;
    *) return 1 ;;
  esac
}

has_control_chars() {
  local value="$1"
  [[ "$value" == *$'\n'* || "$value" == *$'\r'* || "$value" =~ [[:cntrl:]] ]]
}

prompt_non_empty() {
  local var_name="$1"
  local prompt="$2"
  local secret="${3:-false}"
  local value=""

  while true; do
    if [[ "$secret" == "true" ]]; then
      read -r -s -p "$prompt" value || die "input aborted"
      printf '\n'
    else
      read -r -p "$prompt" value || die "input aborted"
    fi
    # Trim leading/trailing whitespace on non-secret values
    if [[ "$secret" != "true" ]]; then
      value="${value#"${value%%[![:space:]]*}"}"
      value="${value%"${value##*[![:space:]]}"}"
    fi
    if [[ -z "$value" ]]; then
      warn "value cannot be empty"
      continue
    fi
    if has_control_chars "$value"; then
      warn "value must not contain newlines or control characters"
      continue
    fi
    printf -v "$var_name" '%s' "$value"
    return 0
  done
}

write_atomic() {
  local dest="$1"
  local mode="$2"
  local content="$3"
  local dir tmp
  dir="$(dirname "$dest")"
  mkdir -p "$dir"
  tmp="$(mktemp "${dir}/.setup-backup.XXXXXX")"
  chmod "$mode" "$tmp"
  if ! printf '%s' "$content" > "$tmp"; then
    rm -f "$tmp"
    die "failed to write ${dest}"
  fi
  mv -f "$tmp" "$dest"
}

download() {
  local url="$1"
  local dest="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$url" -o "$dest"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$dest" "$url"
  else
    die "neither curl nor wget is installed"
  fi
}

validate_age_pubkey() {
  local key="$1"
  [[ "$key" == age1* ]] || return 1
  printf '' | age -r "$key" >/dev/null 2>&1
}

# Pre-flight tool checks
for bin in age rclone; do
  command -v "$bin" >/dev/null 2>&1 \
    || die "${bin} not found (run scripts/setup-host.sh first)"
done

mkdir -p "$STACK_CFG"

# -----------------------------------------------------------------------------
# 1. age public key setup (private key NEVER written to disk)
# -----------------------------------------------------------------------------
setup_age_key() {
  if [[ -f "$PUBKEY_FILE" ]]; then
    if ! prompt_yes_no "Existing ${PUBKEY_FILE} found. Overwrite it? [y/N]: " "n"; then
      log "Keeping existing ${PUBKEY_FILE}."
      return 0
    fi
  fi

  printf '\n'
  log "Step 1/3: age encryption public key"
  cat <<'EOF'
  Backups are encrypted client-side with age. Only the PUBLIC key (age1...)
  belongs on this server; keep the PRIVATE key offline.

  Choose an option:
    1) Paste an existing age1... public key (Recommended)
       Generate offline on your own machine: age-keygen -o makeshack-backup.key
    2) Generate a new keypair on this host
       (private key is held in memory, printed once, and never written to disk)
EOF

  local mode="" pubkey=""
  while true; do
    read -r -p "Select [1/2] (default: 1): " mode || die "input aborted"
    mode="$(trim_ws "$mode")"
    mode="${mode:-1}"

    if [[ "$mode" == age1* ]]; then
      if validate_age_pubkey "$mode"; then
        pubkey="$mode"
        log "Detected age public key — using option 1."
        break
      fi
      warn "detected an age1... key, but it is not accepted by 'age -r' — please re-paste"
      mode="1"
    fi

    case "$mode" in
      1)
        while true; do
          read -r -p "Paste age1... public key: " pubkey || die "input aborted"
          pubkey="$(trim_ws "$pubkey")"
          if validate_age_pubkey "$pubkey"; then
            break
          fi
          warn "invalid age public key (expected a valid age1... recipient accepted by 'age -r')"
        done
        break
        ;;
      2)
        command -v age-keygen >/dev/null 2>&1 \
          || die "age-keygen not found (run scripts/setup-host.sh first)"

        local keygen_out="" privkey=""
        keygen_out="$(age-keygen 2>/dev/null)" || die "age-keygen failed"
        pubkey="$(printf '%s\n' "$keygen_out" | awk '/^# public key: /{print $4; exit}')"
        privkey="$(printf '%s\n' "$keygen_out" | awk '/^AGE-SECRET-KEY-/{print; exit}')"

        if [[ -z "$pubkey" || -z "$privkey" ]] || ! validate_age_pubkey "$pubkey"; then
          unset keygen_out privkey
          die "failed to generate or validate age keypair"
        fi

        printf '\n'
        printf '==================== OFFLINE BACKUP KEY (SAVE NOW) ====================\n'
        printf 'Public key:  %s\n' "$pubkey"
        printf 'Private key: %s\n' "$privkey"
        printf '=======================================================================\n'
        warn "Save the private key offline now (password manager, paper, or encrypted USB)."
        warn "Without it, your backups cannot be decrypted."
        warn "Clearing the terminal does NOT reliably erase scrollback, SSH, or tmux logs."

        if ! prompt_yes_no "Have you saved the private key offline? [y/N]: " "n"; then
          unset keygen_out privkey
          die "aborted without writing ${PUBKEY_FILE}"
        fi

        unset keygen_out privkey
        if [[ -t 1 ]]; then
          printf '\033[3J\033[2J\033[H' || true
        fi
        break
        ;;
      *)
        warn "invalid selection '${mode}' — please enter 1 or 2"
        ;;
    esac
  done

  if [[ -f "$PUBKEY_FILE" ]] && ! grep -Fxq -- "$pubkey" "$PUBKEY_FILE"; then
    warn "The backup key is changing. Keep the old private key: backups made before now can only be restored with it."
  fi
  write_atomic "$PUBKEY_FILE" 0600 "${pubkey}"$'\n'
  log "Wrote ${PUBKEY_FILE} (public key only)."
}

# -----------------------------------------------------------------------------
# 2. S3-compatible [backups] remote (R2 / B2 / generic S3)
#
# Follow-up live-VPS check: verify `provider = Cloudflare` and
# `no_check_bucket = true` work cleanly on Ubuntu 26.04.1's rclone v1.60.1-DEV
# against real R2/B2/S3 buckets.
# -----------------------------------------------------------------------------
setup_s3_remote() {
  if [[ -f "$RCLONE_CONF" || -f "$BACKUP_ENV" ]]; then
    if ! prompt_yes_no "Existing rclone.conf / backup.env found in ${STACK_CFG}. Overwrite them? [y/N]: " "n"; then
      log "Keeping existing ${RCLONE_CONF} and ${BACKUP_ENV}."
      return 0
    fi
  fi

  printf '\n'
  log "Step 2/3: S3-compatible offsite backup bucket"
  cat <<'EOF'
  Choose your storage provider:
    1) Cloudflare R2 (default)
    2) Backblaze B2 (S3-compatible API)
    3) Other S3-compatible (MinIO, Wasabi, Hetzner Object Storage, etc.)
EOF

  local choice="" provider="Other" region="" acl="" endpoint_hint=""
  local bucket="" endpoint="" access_key="" secret_key="" no_check_bucket="true"

  while true; do
    provider="Other"
    region=""
    acl=""
    endpoint_hint=""

    while true; do
      read -r -p "Select [1/2/3] (default: 1): " choice || die "input aborted"
      choice="$(trim_ws "$choice")"
      choice="${choice:-1}"

      case "$choice" in
        1)
          provider="Cloudflare"
          region="auto"
          acl="private"
          endpoint_hint="https://<account-id>.r2.cloudflarestorage.com"
          cat <<'EOF'

  Cloudflare R2 — grab these 4 values from your R2 dashboard:
    1. Bucket name
    2. S3 API endpoint (e.g. https://<account-id>.r2.cloudflarestorage.com)
    3. Access Key ID (from an R2 API token scoped to this bucket)
    4. Secret Access Key

  Bucket safety reminders:
    - Enable Object Lock / bucket lock rules for ransomware resistance if available.
    - Keep the Default Multipart Abort Rule enabled.
    - Scope any lifecycle expiry rule (e.g. 30-90 days) strictly to the `backups/`
      prefix so content-addressed archives under `images/` never expire out from
      under older backups.
EOF
          break
          ;;
        2)
          provider="Other"
          endpoint_hint="https://s3.<region>.backblazeb2.com"
          cat <<'EOF'

  Backblaze B2 — grab these 4 values from your B2 dashboard:
    1. Bucket name
    2. S3 Endpoint (e.g. https://s3.us-west-004.backblazeb2.com)
    3. Application Key ID (keyID, scoped to this bucket)
    4. Application Key (applicationKey)

  Bucket safety reminders:
    - Enable Object Lock on the bucket at creation time for immutable backups.
    - Keep lifecycle rules scoped strictly to the `backups/` prefix so
      content-addressed archives under `images/` never expire out from under
      older backups.
EOF
          break
          ;;
        3)
          provider="Other"
          endpoint_hint="https://s3.example.com"
          cat <<'EOF'

  Generic S3-compatible — grab these values from your provider:
    1. Bucket name
    2. S3 endpoint URL (include https:// or http://)
    3. Region (optional; leave blank if unused)
    4. Access Key ID
    5. Secret Access Key

  Bucket safety reminders:
    - Enable Object Lock / immutability if your provider supports it.
    - Scope any lifecycle expiry strictly to `backups/`, not `images/`.
EOF
          break
          ;;
        *)
          warn "invalid provider selection '${choice}' — please enter 1, 2, or 3"
          ;;
      esac
    done

    printf '\n'
    while true; do
      prompt_non_empty bucket "Bucket name: "
      if [[ "$bucket" =~ ^[A-Za-z0-9._-]+$ ]]; then
        break
      fi
      warn "bucket name may only contain letters, digits, dots, underscores, and hyphens"
    done

    while true; do
      prompt_non_empty endpoint "S3 endpoint (${endpoint_hint}): "
      if [[ "$endpoint" != http://* && "$endpoint" != https://* ]]; then
        endpoint="https://${endpoint}"
      fi
      if [[ "$choice" == "1" ]]; then
        local scheme="${endpoint%%://*}://"
        local rest="${endpoint#*://}"
        local authority="${rest%%/*}"
        local ep_path=""
        if [[ "$rest" != "$authority" ]]; then
          ep_path="/${rest#*/}"
        fi
        if [[ -n "$ep_path" && "$ep_path" != "/" ]]; then
          local clean_endpoint="${scheme}${authority}"
          warn "R2 expects the host endpoint without the bucket path; using ${clean_endpoint}"
          if prompt_yes_no "Use ${clean_endpoint}? [Y/n]: " "y"; then
            endpoint="$clean_endpoint"
            break
          fi
          continue
        elif [[ "$ep_path" == "/" ]]; then
          endpoint="${scheme}${authority}"
        fi
      fi
      break
    done

    if [[ "$choice" == "3" ]]; then
      while true; do
        read -r -p "Region (optional, press Enter to skip): " region || die "input aborted"
        region="$(trim_ws "$region")"
        if has_control_chars "$region"; then
          warn "region must not contain newlines or control characters"
          continue
        fi
        break
      done
    fi

    prompt_non_empty access_key "Access Key ID: "
    prompt_non_empty secret_key "Secret Access Key (input hidden): " "true"

    if prompt_yes_no "Is this a bucket-scoped token? Sets no_check_bucket = true [Y/n]: " "y"; then
      no_check_bucket="true"
    else
      no_check_bucket="false"
    fi

    printf '\n'
    printf '  Summary:\n'
    printf '    provider:        %s\n' "$provider"
    printf '    bucket:          %s\n' "$bucket"
    printf '    endpoint:        %s\n' "$endpoint"
    if [[ -n "$region" ]]; then
      printf '    region:          %s\n' "$region"
    fi
    printf '    access_key_id:   %s\n' "$access_key"
    printf '    secret_key:      (hidden)\n'
    printf '    no_check_bucket: %s\n' "$no_check_bucket"
    printf '\n'

    if prompt_yes_no "Write ${RCLONE_CONF} and ${BACKUP_ENV}? [Y/n]: " "y"; then
      break
    fi
    unset secret_key
    warn "Discarded entries — re-entering Step 2."
    printf '\n'
  done

  local rclone_content
  rclone_content="[backups]
type = s3
provider = ${provider}
env_auth = false
"
  if [[ -n "$region" ]]; then
    rclone_content+="region = ${region}"$'\n'
  fi
  if [[ -n "$acl" ]]; then
    rclone_content+="acl = ${acl}"$'\n'
  fi
  rclone_content+="endpoint = ${endpoint}
access_key_id = ${access_key}
secret_access_key = ${secret_key}
"
  if [[ "$no_check_bucket" == "true" ]]; then
    rclone_content+="no_check_bucket = true"$'\n'
  fi

  write_atomic "$RCLONE_CONF" 0600 "$rclone_content"
  write_atomic "$BACKUP_ENV" 0600 "BACKUP_BUCKET=${bucket}"$'\n'
  unset secret_key rclone_content

  log "Wrote ${RCLONE_CONF} (0600) and ${BACKUP_ENV} (0600)."

  if prompt_yes_no "Run connectivity smoke test (rclone lsf --max-depth 1 backups:${bucket})? [Y/n]: " "y"; then
    log "Running rclone smoke test..."
    if rclone --config "$RCLONE_CONF" lsf --max-depth 1 "backups:${bucket}"; then
      log "Smoke test succeeded."
    else
      warn "rclone smoke test failed. Config files were kept; double-check endpoint, bucket, and token permissions."
      warn "(Note: strictly write-only tokens may fail listing while uploads still succeed.)"
    fi
  fi
}

# -----------------------------------------------------------------------------
# 3. Manifest-driven stack-backup.sh runner install (never overwrites units)
# -----------------------------------------------------------------------------
verify_sha256() {
  local sums_file="$1"
  local asset_name="$2"
  local target_file="$3"
  local expected actual

  expected="$(awk -v name="$asset_name" '
    {
      file = $2
      sub(/^\*/, "", file)
      sub(/^\.\//, "", file)
      if (file == name) {
        print $1
        found = 1
        exit
      }
    }
    END { if (!found) exit 1 }
  ' "$sums_file")" || die "checksum entry for ${asset_name} not found in SHA256SUMS.txt"

  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$target_file" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 256 "$target_file" | awk '{print $1}')"
  else
    die "neither sha256sum nor shasum is installed"
  fi

  if [[ "$actual" != "$expected" ]]; then
    die "checksum mismatch for ${asset_name}: expected ${expected}, got ${actual}"
  fi
}

release_base_url() {
  if [[ "$VERSION" == "latest" ]]; then
    printf 'https://github.com/%s/releases/latest/download\n' "$REPO"
  else
    printf 'https://github.com/%s/releases/download/%s\n' "$REPO" "$VERSION"
  fi
}

ensure_sums_file() {
  local base_url="$1"
  if [[ -z "$SUMS_WORK_DIR" ]]; then
    SUMS_WORK_DIR="$(mktemp -d)"
  fi
  local sums_path="${SUMS_WORK_DIR}/SHA256SUMS.txt"
  if [[ ! -f "$sums_path" ]]; then
    log "Fetching SHA256SUMS.txt (${VERSION})..."
    download "${base_url}/SHA256SUMS.txt" "$sums_path" \
      || die "failed to download ${base_url}/SHA256SUMS.txt"
  fi
}

fetch_template() {
  local name="$1"
  local dest="$2"
  local mode="$3"
  local local_src="${SCRIPT_DIR}/${name}"
  local dir tmp
  dir="$(dirname "$dest")"
  mkdir -p "$dir"
  tmp="$(mktemp "${dir}/.setup-backup.XXXXXX")"

  if [[ -f "$local_src" ]]; then
    if ! cp "$local_src" "$tmp"; then
      rm -f "$tmp"
      die "failed to copy ${local_src}"
    fi
  else
    local base_url url sums_path
    base_url="$(release_base_url)"
    ensure_sums_file "$base_url"
    sums_path="${SUMS_WORK_DIR}/SHA256SUMS.txt"
    url="${base_url}/${name}"
    log "Fetching ${name} (${VERSION})..."
    if ! download "$url" "$tmp"; then
      rm -f "$tmp"
      die "failed to download ${url}"
    fi
    if ! (verify_sha256 "$sums_path" "$name" "$tmp"); then
      rm -f "$tmp"
      exit 1
    fi
    log "Checksum OK for ${name}."
  fi

  chmod "$mode" "$tmp"
  mv -f "$tmp" "$dest"
}

is_managed_unit() {
  local file="$1"
  local first_line=""
  [[ -f "$file" && ! -L "$file" ]] || return 1
  IFS= read -r first_line < "$file" 2>/dev/null || true
  [[ "$first_line" == "# managed-by: makeshack" ]]
}

detect_makeshack_bin() {
  if command -v makeshack >/dev/null 2>&1; then
    printf 'makeshack\n'
  elif [[ -x "${BIN_DIR}/makeshack" ]]; then
    printf '%s/makeshack\n' "$BIN_DIR"
  else
    printf '\n'
  fi
}

MAKESHACK_BIN="$(detect_makeshack_bin)"
MAKESHACK_HINT="${MAKESHACK_BIN:-${BIN_DIR}/makeshack}"
RUNNER_INSTALLED=false
UNITS_PRESENT=false

setup_backup_runner() {
  printf '\n'
  log "Step 3/3: Manifest-driven backup runner"

  if [[ -L "$BACKUP_SPEC" ]]; then
    die "${BACKUP_SPEC} must not be a symlink"
  fi
  if [[ ! -f "$BACKUP_SPEC" ]]; then
    warn "No ${BACKUP_SPEC} found."
    cat <<EOF
  Makeshack v0.2.0 backups are manifest-driven. Add a [backup] section to
  makeshack.toml and run \`${MAKESHACK_HINT} apply\` first, then re-run
  setup-backup.sh to install stack-backup.sh and enable the timer.

  Your backup.pub, rclone.conf, and backup.env have been kept.
  Skipped installing stack-backup.sh and systemd units (legacy demo templates
  are no longer installed).
EOF

    local legacy_service=false legacy_timer=false
    if [[ -e "$BACKUP_SERVICE" || -L "$BACKUP_SERVICE" ]] && ! is_managed_unit "$BACKUP_SERVICE"; then
      legacy_service=true
    fi
    if [[ -e "$BACKUP_TIMER" || -L "$BACKUP_TIMER" ]] && ! is_managed_unit "$BACKUP_TIMER"; then
      legacy_timer=true
    fi
    if [[ "$legacy_service" == true || "$legacy_timer" == true ]]; then
      printf '\n'
      warn "Detected existing unmanaged systemd backup unit(s) (possibly legacy v0.1.10):"
      [[ "$legacy_service" == true ]] && printf '    - %s\n' "$BACKUP_SERVICE" >&2
      [[ "$legacy_timer" == true ]] && printf '    - %s\n' "$BACKUP_TIMER" >&2
      printf '  Inspect and remove the listed file(s) before running %s apply.\n' "$MAKESHACK_HINT" >&2
    fi
    return 0
  fi

  fetch_template "stack-backup.sh" "${BIN_DIR}/stack-backup.sh" 0700
  # Beside the runner, which puts a copy in every backup
  fetch_template "stack-restore.sh" "${BIN_DIR}/stack-restore.sh" 0700
  RUNNER_INSTALLED=true
  log "Installed generic backup runner at ${BIN_DIR}/stack-backup.sh (0700)."

  if [[ ( -e "$BACKUP_SERVICE" || -L "$BACKUP_SERVICE" ) && ( -e "$BACKUP_TIMER" || -L "$BACKUP_TIMER" ) ]]; then
    local unmanaged_service=false unmanaged_timer=false
    if ! is_managed_unit "$BACKUP_SERVICE"; then
      unmanaged_service=true
    fi
    if ! is_managed_unit "$BACKUP_TIMER"; then
      unmanaged_timer=true
    fi
    if [[ "$unmanaged_service" == true || "$unmanaged_timer" == true ]]; then
      warn "Existing systemd backup unit(s) are unmanaged (missing '# managed-by: makeshack' or symlink; keeping them unchanged):"
      [[ "$unmanaged_service" == true ]] && printf '    - %s\n' "$BACKUP_SERVICE" >&2
      [[ "$unmanaged_timer" == true ]] && printf '    - %s\n' "$BACKUP_TIMER" >&2
      printf '  To adopt manifest-driven units, inspect/remove them and run %s apply.\n' "$MAKESHACK_HINT" >&2
      printf '  Skipped automatic daemon-reload/enable of stack-backup.timer.\n' >&2
      printf '  To enable the existing units manually: systemctl --user daemon-reload && systemctl --user enable --now stack-backup.timer\n' >&2
    else
      UNITS_PRESENT=true
      log "Keeping existing ${BACKUP_SERVICE} and ${BACKUP_TIMER}."

      if command -v systemctl >/dev/null 2>&1; then
        if prompt_yes_no "Reload systemd and enable stack-backup.timer? [Y/n]: " "y"; then
          if systemctl --user daemon-reload && systemctl --user enable --now stack-backup.timer; then
            log "Enabled and started stack-backup.timer."
          else
            warn "could not enable stack-backup.timer automatically (is systemd user session running?)"
            printf '  Run manually: systemctl --user daemon-reload && systemctl --user enable --now stack-backup.timer\n'
          fi
        else
          log "Skipped enabling stack-backup.timer."
          printf '  Enable later: systemctl --user daemon-reload && systemctl --user enable --now stack-backup.timer\n'
        fi
      else
        warn "systemctl not found; enable stack-backup.timer manually on a systemd host."
      fi
    fi
  else
    warn "Missing systemd backup unit file(s) in ${USER_SYSTEMD_DIR}:"
    [[ -e "$BACKUP_SERVICE" || -L "$BACKUP_SERVICE" ]] || printf '    - %s\n' "$BACKUP_SERVICE" >&2
    [[ -e "$BACKUP_TIMER" || -L "$BACKUP_TIMER" ]] || printf '    - %s\n' "$BACKUP_TIMER" >&2
    if [[ -e "$BACKUP_SERVICE" || -L "$BACKUP_SERVICE" ]] && ! is_managed_unit "$BACKUP_SERVICE"; then
      warn "Unmanaged systemd backup unit (missing '# managed-by: makeshack' or symlink): ${BACKUP_SERVICE}"
    fi
    if [[ -e "$BACKUP_TIMER" || -L "$BACKUP_TIMER" ]] && ! is_managed_unit "$BACKUP_TIMER"; then
      warn "Unmanaged systemd backup unit (missing '# managed-by: makeshack' or symlink): ${BACKUP_TIMER}"
    fi
    printf '  Run %s apply first to generate stack-backup.{service,timer}, then re-run setup-backup.sh (or enable the timer manually).\n' "$MAKESHACK_HINT" >&2
  fi
}

setup_age_key
setup_s3_remote
setup_backup_runner

printf '\n'
if command -v makeshack >/dev/null 2>&1; then
  log "Running makeshack check..."
  makeshack check || true
elif [[ -x "${BIN_DIR}/makeshack" ]]; then
  log "Running ${BIN_DIR}/makeshack check..."
  "${BIN_DIR}/makeshack" check || true
else
  log "Backup setup complete. Run \`${BIN_DIR}/makeshack check\` after installing makeshack to verify readiness."
fi

if [[ "$RUNNER_INSTALLED" == true && "$UNITS_PRESENT" == true ]]; then
  printf '\nNext: %s backup\n' "$MAKESHACK_HINT"
fi
