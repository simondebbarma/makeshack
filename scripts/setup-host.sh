#!/usr/bin/env bash
# =============================================================================
# setup-host.sh — Makeshack Host Setup (Pre-CLI)
#
# Prepares a Linux user account for rootless Podman Quadlets, static Caddy,
# age + rclone backups, and the standalone `makeshack` CLI.
# Does NOT install Makeshack, write Quadlets, or manage secrets/backups.
#
# Usage:
#   ./scripts/setup-host.sh [--user <name>] [--set-low-ports] [--check-only]
# =============================================================================

set -Eeuo pipefail

TARGET_USER="${USER:-$(id -un)}"
SET_LOW_PORTS=false
CHECK_ONLY=false

usage() {
  cat <<'EOF'
Usage: setup-host.sh [options]

Options:
  --user <name>      Target Linux user for lingering & subuid/subgid (default: current user)
  --set-low-ports    Configure net.ipv4.ip_unprivileged_port_start=80 via sudo sysctl.d
  --check-only       Report readiness without installing packages or mutating sysctl
  -h, --help         Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user)
      [[ $# -ge 2 ]] || { echo "error: --user requires a value" >&2; exit 1; }
      TARGET_USER="$2"
      shift 2
      ;;
    --set-low-ports)
      SET_LOW_PORTS=true
      shift
      ;;
    --check-only)
      CHECK_ONLY=true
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

log()  { printf '==> %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

id -u "$TARGET_USER" >/dev/null 2>&1 || die "user does not exist: $TARGET_USER"

if [[ ! -d /run/systemd/system ]]; then
  warn "systemd not detected under /run/systemd/system; Quadlets require systemd"
fi

if [[ -r /sys/fs/cgroup/cgroup.controllers ]]; then
  log "cgroup v2 controllers detected"
else
  warn "cgroup v2 not clearly detected; rootless Podman Quadlets may fail"
fi

if [[ "$CHECK_ONLY" != true ]]; then
  SUDO=()
  [[ $EUID -ne 0 ]] && SUDO=(sudo)

  if command -v apt-get >/dev/null 2>&1; then
    log "Installing stock runtime packages (podman, passt, uidmap, age, rclone)..."
    "${SUDO[@]}" apt-get update -q
    "${SUDO[@]}" apt-get install -y -q podman passt uidmap age rclone
  else
    warn "apt-get not found; install podman (>=5.4), passt/pasta, uidmap, age, and rclone manually"
  fi

  if command -v loginctl >/dev/null 2>&1; then
    log "Enabling systemd lingering for ${TARGET_USER}..."
    "${SUDO[@]}" loginctl enable-linger "$TARGET_USER"
  fi

  if [[ "$SET_LOW_PORTS" == true ]]; then
    log "Setting net.ipv4.ip_unprivileged_port_start=80..."
    printf 'net.ipv4.ip_unprivileged_port_start=80\n' | "${SUDO[@]}" tee /etc/sysctl.d/99-makeshack-ports.conf >/dev/null
    "${SUDO[@]}" sysctl --system >/dev/null
  fi
fi

# Read-only readiness summary
FAILED=false

check_podman_version() {
  local raw token major minor patch
  raw="$(podman --version 2>/dev/null || true)"
  token="$(printf '%s\n' "$raw" | awk '{ for (i=1; i<=NF; i++) if ($i ~ /^[0-9]+\.[0-9]+/) { print $i; exit } }')"
  if [[ -z "$token" ]]; then
    printf 'ERROR: could not parse podman version from "%s" (requires >= 5.4.0)\n' "${raw:-<empty>}" >&2
    FAILED=true
    return
  fi

  IFS='.' read -r major minor patch <<< "${token%%-*}"
  major="${major%%[!0-9]*}"
  minor="${minor%%[!0-9]*}"
  patch="${patch%%[!0-9]*}"
  patch="${patch:-0}"

  if [[ -z "$major" || -z "$minor" ]]; then
    printf 'ERROR: could not parse podman version from "%s" (requires >= 5.4.0)\n' "$raw" >&2
    FAILED=true
    return
  fi

  if (( major > 5 || (major == 5 && minor >= 4) )); then
    printf 'ok: podman %s.%s.%s (%s, >= 5.4.0)\n' "$major" "$minor" "$patch" "$(command -v podman)"
  else
    printf 'ERROR: podman %s is too old (requires >= 5.4.0; Ubuntu 26.04+ or Debian 13+ required)\n' "$token" >&2
    FAILED=true
  fi
}

if command -v podman >/dev/null 2>&1; then
  check_podman_version
else
  printf 'missing: podman (requires >= 5.4.0)\n'
  FAILED=true
fi

for bin in age rclone; do
  if command -v "$bin" >/dev/null 2>&1; then
    printf 'ok: %s (%s)\n' "$bin" "$(command -v "$bin")"
  else
    printf 'missing: %s\n' "$bin"
    FAILED=true
  fi
done

if command -v pasta >/dev/null 2>&1; then
  printf 'ok: pasta (%s)\n' "$(command -v pasta)"
else
  echo "missing: pasta (from the 'passt' package)"
  FAILED=true
fi

TARGET_UID="$(id -u "$TARGET_USER")"
for map_file in /etc/subuid /etc/subgid; do
  if [[ -r "$map_file" ]] && awk -F: -v u="$TARGET_USER" -v id="$TARGET_UID" '$1 == u || $1 == id { found = 1 } END { exit !found }' "$map_file"; then
    printf 'ok: %s entry present for %s\n' "$map_file" "$TARGET_USER"
  elif [[ -r "$map_file" ]]; then
    warn "no entry for ${TARGET_USER} (uid ${TARGET_UID}) in ${map_file}; rootless Podman requires subordinate ID ranges"
  else
    warn "could not read ${map_file}; verify subordinate ID ranges for ${TARGET_USER}"
  fi
done

if [[ -r /proc/sys/net/ipv4/ip_unprivileged_port_start ]]; then
  printf 'info: ip_unprivileged_port_start=%s\n' "$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start)"
fi

if command -v loginctl >/dev/null 2>&1; then
  linger="$(loginctl show-user "$TARGET_USER" -p Linger --value 2>/dev/null || echo unknown)"
  printf 'info: linger(%s)=%s\n' "$TARGET_USER" "$linger"
fi

if [[ "$FAILED" == true ]]; then
  exit 1
fi
