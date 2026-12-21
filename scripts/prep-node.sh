#!/usr/bin/env bash
# =============================================================================
# prep-node.sh — Makeshack v0.1 Host Preparation (Pre-CLI)
#
# Prepares a Linux user account for rootless Podman Quadlets, static Caddy,
# age + rclone backups, and the standalone `makeshack` CLI.
# Does NOT install Makeshack, write Quadlets, or manage secrets/backups.
#
# Usage:
#   ./scripts/prep-node.sh [--user <name>] [--set-low-ports] [--check-only]
# =============================================================================

set -Eeuo pipefail

TARGET_USER="${USER:-$(id -un)}"
SET_LOW_PORTS=false
CHECK_ONLY=false

usage() {
  cat <<'EOF'
Usage: prep-node.sh [options]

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
  if command -v apt-get >/dev/null 2>&1; then
    SUDO=""
    [[ $EUID -ne 0 ]] && SUDO="sudo"
    log "Installing stock runtime packages (podman, passt, uidmap, age, rclone)..."
    $SUDO apt-get update -q
    $SUDO apt-get install -y -q podman passt uidmap age rclone
  else
    warn "apt-get not found; install podman (>=5.4), passt/pasta, uidmap, age, and rclone manually"
  fi

  if command -v loginctl >/dev/null 2>&1; then
    log "Enabling systemd lingering for ${TARGET_USER}..."
    if [[ $EUID -eq 0 ]]; then
      loginctl enable-linger "$TARGET_USER"
    else
      sudo loginctl enable-linger "$TARGET_USER"
    fi
  fi

  if [[ "$SET_LOW_PORTS" == true ]]; then
    log "Setting net.ipv4.ip_unprivileged_port_start=80..."
    printf 'net.ipv4.ip_unprivileged_port_start=80\n' | sudo tee /etc/sysctl.d/99-makeshack-ports.conf >/dev/null
    sudo sysctl --system >/dev/null
  fi
fi

# Read-only readiness summary
for bin in podman age rclone; do
  if command -v "$bin" >/dev/null 2>&1; then
    printf 'ok: %s (%s)\n' "$bin" "$(command -v "$bin")"
  else
    printf 'missing: %s\n' "$bin"
  fi
done

if command -v pasta >/dev/null 2>&1 || command -v passt >/dev/null 2>&1; then
  echo "ok: pasta/passt present"
else
  echo "missing: pasta/passt"
fi

if [[ -r /proc/sys/net/ipv4/ip_unprivileged_port_start ]]; then
  printf 'info: ip_unprivileged_port_start=%s\n' "$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start)"
fi

if command -v loginctl >/dev/null 2>&1; then
  linger="$(loginctl show-user "$TARGET_USER" -p Linger --value 2>/dev/null || echo unknown)"
  printf 'info: linger(%s)=%s\n' "$TARGET_USER" "$linger"
fi