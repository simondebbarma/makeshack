#!/usr/bin/env bash
# =============================================================================
# setup-host.sh — Makeshack Host Setup (Pre-CLI)
#
# Prepares a Linux user account for rootless Podman Quadlets, static Caddy,
# age + rclone backups, and the standalone `makeshack` CLI.
# Does NOT install Makeshack, write Quadlets, or manage secrets/backups.
#
# Usage:
#   ./scripts/setup-host.sh [--user <name>] [--set-low-ports] [--fix-pasta-apparmor] [--check-only] [-v|--verbose]
# =============================================================================

set -Eeuo pipefail

TARGET_USER="${SUDO_USER:-${USER:-$(id -un)}}"
USER_FLAG_SET=false
SET_LOW_PORTS=false
FIX_PASTA_APPARMOR=false
CHECK_ONLY=false
VERBOSE=false
[[ "${MAKESHACK_VERBOSE:-0}" == "1" ]] && VERBOSE=true

RUN_STARTED=$SECONDS
LOG_DIR=""
LOG_FILE=""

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

resolve_user_home() {
  local user="$1"
  local home=""
  if command -v getent >/dev/null 2>&1; then
    home="$(getent passwd "$user" | cut -d: -f6 || true)"
  fi
  if [[ -z "$home" && -r /etc/passwd ]]; then
    home="$(awk -F: -v u="$user" '$1 == u { print $6; exit }' /etc/passwd || true)"
  fi
  if [[ -z "$home" ]]; then
    die "could not resolve home directory for user: $user"
  fi
  printf '%s' "$home"
}

init_log() {
  umask 077
  local parent_dir parent_existed=false
  parent_dir="$(dirname "$LOG_DIR")"
  [[ -d "$parent_dir" ]] && parent_existed=true
  mkdir -p "$LOG_DIR"
  chmod 700 "$LOG_DIR"
  printf '=== setup-host.sh started at %s ===\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$LOG_FILE"
  chmod 600 "$LOG_FILE"
  if [[ $EUID -eq 0 && "$TARGET_USER" != "root" ]]; then
    local target_uid target_gid
    target_uid="$(id -u "$TARGET_USER")"
    target_gid="$(id -g "$TARGET_USER")"
    if [[ "$parent_existed" != true ]]; then
      chown "${target_uid}:${target_gid}" "$parent_dir" || true
    fi
    chown "${target_uid}:${target_gid}" "$LOG_DIR" "$LOG_FILE" || true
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

usage() {
  cat <<'EOF'
Usage: setup-host.sh [options]

Options:
  --user <name>         Target Linux user for lingering & subuid/subgid (default: $SUDO_USER or current user)
  --set-low-ports       Configure net.ipv4.ip_unprivileged_port_start=80 via sudo sysctl.d
  --fix-pasta-apparmor  Add 'signal (receive) peer=podman,' to /etc/apparmor.d/usr.bin.pasta and reload it
  --check-only          Report readiness without installing packages or mutating sysctl
  -v, --verbose         Stream full command output instead of capturing to log
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user)
      [[ $# -ge 2 ]] || { echo "error: --user requires a value" >&2; exit 1; }
      TARGET_USER="$2"
      USER_FLAG_SET=true
      shift 2
      ;;
    --set-low-ports)
      SET_LOW_PORTS=true
      shift
      ;;
    --fix-pasta-apparmor)
      FIX_PASTA_APPARMOR=true
      shift
      ;;
    --check-only)
      CHECK_ONLY=true
      shift
      ;;
    -v|--verbose)
      VERBOSE=true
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

warn() { print_warn "$*"; }
die()  { print_fail "$*"; exit 1; }

if [[ "$CHECK_ONLY" == true && "$FIX_PASTA_APPARMOR" == true ]]; then
  die "--fix-pasta-apparmor cannot be used with --check-only"
fi

if [[ "$USER_FLAG_SET" != true ]] && { [[ $EUID -eq 0 && -z "${SUDO_USER:-}" ]] || [[ "$TARGET_USER" == "root" ]]; }; then
  die "do not run setup-host.sh as root directly; run as your regular user (or via sudo), or pass --user <name> explicitly"
fi

id -u "$TARGET_USER" >/dev/null 2>&1 || die "user does not exist: $TARGET_USER"

TARGET_HOME="$(resolve_user_home "$TARGET_USER")"
LOG_DIR="${TARGET_HOME}/.cache/stack"
LOG_FILE="${LOG_DIR}/setup-host.log"

if [[ ! -d /run/systemd/system ]]; then
  warn "systemd not detected under /run/systemd/system; Quadlets require systemd"
fi

if [[ ! -r /sys/fs/cgroup/cgroup.controllers ]]; then
  warn "cgroup v2 not clearly detected; rootless Podman Quadlets may fail"
fi

PACKAGES=(podman passt uidmap age rclone)

packages_installed() {
  local pkg
  for pkg in "${PACKAGES[@]}"; do
    [[ "$(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null)" == installed ]] || return 1
  done
}

install_packages() {
  "${SUDO[@]}" apt-get update -q && \
    "${SUDO[@]}" apt-get install -y -q "${PACKAGES[@]}"
}

configure_low_ports() {
  printf 'net.ipv4.ip_unprivileged_port_start=80\n' \
    | "${SUDO[@]}" tee /etc/sysctl.d/99-makeshack-ports.conf >/dev/null && \
    "${SUDO[@]}" sysctl --system >/dev/null
}

if [[ "$CHECK_ONLY" != true ]]; then
  SUDO=()
  if [[ $EUID -ne 0 ]]; then
    SUDO=(sudo)
    if command -v sudo >/dev/null 2>&1; then
      sudo -v
    fi
  fi

  if [[ "$VERBOSE" != true ]]; then
    init_log
  fi

  if packages_installed; then
    print_ok "Runtime packages already installed (podman, passt, uidmap, age, rclone)"
  elif command -v apt-get >/dev/null 2>&1; then
    run_step "Installing runtime packages (podman, passt, uidmap, age, rclone)" install_packages
  else
    warn "apt-get not found; install podman (>=5.4), passt/pasta, uidmap, age, and rclone manually"
  fi

  if command -v loginctl >/dev/null 2>&1; then
    run_step "Enabling systemd lingering for ${TARGET_USER}" "${SUDO[@]}" loginctl enable-linger "$TARGET_USER"
  fi

  if [[ "$SET_LOW_PORTS" == true ]]; then
    run_step "Configuring unprivileged low ports (<=80)" configure_low_ports
  fi
fi

# Read-only readiness summary
FAILED=false

check_podman_version() {
  local raw token major minor patch
  raw="$(podman --version 2>/dev/null || true)"
  token="$(printf '%s\n' "$raw" | awk '{ for (i=1; i<=NF; i++) if ($i ~ /^[0-9]+\.[0-9]+/) { print $i; exit } }')"
  if [[ -z "$token" ]]; then
    print_fail "podman: could not parse version from \"${raw:-<empty>}\" (requires >= 5.4.0)"
    FAILED=true
    return
  fi

  IFS='.' read -r major minor patch <<< "${token%%-*}"
  major="${major%%[!0-9]*}"
  minor="${minor%%[!0-9]*}"
  patch="${patch%%[!0-9]*}"
  patch="${patch:-0}"

  if [[ -z "$major" || -z "$minor" ]]; then
    print_fail "podman: could not parse version from \"${raw}\" (requires >= 5.4.0)"
    FAILED=true
    return
  fi

  if (( major > 5 || (major == 5 && minor >= 4) )); then
    print_ok "podman ${major}.${minor}.${patch} ($(command -v podman))"
  else
    print_fail "podman ${token} is too old (requires >= 5.4.0; Ubuntu 26.04+ or Debian 13+)"
    FAILED=true
  fi
}

if command -v podman >/dev/null 2>&1; then
  check_podman_version
else
  print_fail "podman: missing (requires >= 5.4.0)"
  FAILED=true
fi

for bin in age rclone; do
  if command -v "$bin" >/dev/null 2>&1; then
    print_ok "${bin} ($(command -v "$bin"))"
  else
    print_fail "${bin}: missing"
    FAILED=true
  fi
done

if command -v pasta >/dev/null 2>&1; then
  print_ok "pasta ($(command -v pasta))"
else
  print_fail "pasta: missing (from the 'passt' package)"
  FAILED=true
fi

TARGET_UID="$(id -u "$TARGET_USER")"
for map_file in /etc/subuid /etc/subgid; do
  if [[ -r "$map_file" ]] && awk -F: -v u="$TARGET_USER" -v id="$TARGET_UID" '$1 == u || $1 == id { found = 1 } END { exit !found }' "$map_file"; then
    print_ok "${map_file} entry present for ${TARGET_USER}"
  elif [[ -r "$map_file" ]]; then
    warn "no entry for ${TARGET_USER} (uid ${TARGET_UID}) in ${map_file}; rootless Podman requires subordinate ID ranges"
  else
    warn "could not read ${map_file}; verify subordinate ID ranges for ${TARGET_USER}"
  fi
done

check_rootless_netns() {
  local netns_out="" netns_rc=0
  local -a netns_env=("HOME=${TARGET_HOME}" "USER=${TARGET_USER}" "LOGNAME=${TARGET_USER}")
  if [[ -d "/run/user/${TARGET_UID}" ]]; then
    netns_env+=("XDG_RUNTIME_DIR=/run/user/${TARGET_UID}")
  fi

  if [[ "$(id -un)" == "$TARGET_USER" ]]; then
    set +e
    netns_out="$(podman unshare --rootless-netns true 2>&1)"
    netns_rc=$?
    set -e
  elif [[ $EUID -eq 0 ]]; then
    if command -v runuser >/dev/null 2>&1; then
      set +e
      netns_out="$(cd / && runuser -u "$TARGET_USER" -- env "${netns_env[@]}" podman unshare --rootless-netns true 2>&1)"
      netns_rc=$?
      set -e
    elif command -v sudo >/dev/null 2>&1; then
      set +e
      netns_out="$(cd / && sudo -H -u "$TARGET_USER" env "${netns_env[@]}" podman unshare --rootless-netns true 2>&1)"
      netns_rc=$?
      set -e
    else
      warn "skipping rootless netns canary for ${TARGET_USER} (neither runuser nor sudo found)"
      return
    fi
  else
    warn "skipping rootless netns canary for ${TARGET_USER} (run as ${TARGET_USER} or root to test)"
    return
  fi

  if (( netns_rc == 0 )); then
    print_ok "netns: podman unshare --rootless-netns passed"
  elif [[ "$netns_out" == *"kill network process: permission denied"* ]]; then
    print_fail "netns: ${netns_out}"
    print_fail "netns hint: /etc/apparmor.d/usr.bin.pasta is likely missing 'signal (receive) peer=podman,'."
    print_fail "netns hint: Ubuntu 26.04.1 has no local/usr.bin.pasta include, so edit the profile directly:"
    print_fail "netns hint:   1. Inspect: tail -n 10 /etc/apparmor.d/usr.bin.pasta"
    print_fail "netns hint:   2. Add '  signal (receive) peer=podman,' inside the pasta profile block just above its closing '}'."
    print_fail "netns hint:   3. Reload:  sudo apparmor_parser -r /etc/apparmor.d/usr.bin.pasta"
    print_fail "netns hint:   4. Verify:  podman unshare --rootless-netns true"
    print_fail "netns hint: Or re-run this script with --fix-pasta-apparmor to apply and verify it automatically."
    print_fail "netns hint: Note: future 'passt' package upgrades can overwrite /etc/apparmor.d/usr.bin.pasta."
    print_fail "netns hint: see docs/quirks.md for details."
    FAILED=true
  else
    print_fail "netns: ${netns_out:-podman unshare --rootless-netns true failed (exit ${netns_rc})} (check AppArmor userns profile or kernel support)"
    FAILED=true
  fi
}

fix_pasta_apparmor() {
  local profile="/etc/apparmor.d/usr.bin.pasta"
  local current close_line tmp_file backup_file parser="apparmor_parser"

  if ! "${SUDO[@]}" test -f "$profile"; then
    die "cannot fix pasta AppArmor: ${profile} does not exist"
  fi
  if ! "${SUDO[@]}" test -r "$profile" || ! "${SUDO[@]}" test -w "$profile"; then
    die "cannot fix pasta AppArmor: ${profile} is not readable and writable"
  fi

  current="$("${SUDO[@]}" cat "$profile")"
  if grep -E '^[[:space:]]*signal[[:space:]]+\(receive\)[[:space:]]+peer=podman,[[:space:]]*(#.*)?$' <<< "$current" >/dev/null; then
    print_ok "apparmor: ${profile} already contains 'signal (receive) peer=podman,' (skipped edit)"
    return 0
  fi

  if ! close_line="$(printf '%s\n' "$current" | awk '
    BEGIN { depth = 0; pasta_count = 0; in_pasta = 0; close_line = 0; bad = 0 }
    {
      code = $0
      sub(/#.*/, "", code)
      sub(/^[ \t\r]+/, "", code)
      sub(/[ \t\r]+$/, "", code)

      if (close_line > 0) {
        if (code != "") {
          bad = 1
          bad_msg = "unexpected content after closing brace at line " NR
          exit 1
        }
        next
      }

      prev_depth = depth
      n = length(code)
      for (i = 1; i <= n; i++) {
        ch = substr(code, i, 1)
        if (ch == "{") {
          depth++
        } else if (ch == "}") {
          depth--
          if (depth < 0) {
            bad = 1
            bad_msg = "unmatched closing brace at line " NR
            exit 1
          }
          if (in_pasta && depth == 0) {
            if (code == "}") {
              close_line = NR
              in_pasta = 0
            } else {
              bad = 1
              bad_msg = "closing brace is not on its own line at line " NR
              exit 1
            }
          }
        }
      }

      if (prev_depth == 0 && depth == 1 && !in_pasta && close_line == 0) {
        if (code ~ /(^|[ \t])profile[ \t]+pasta([ \t{]|$)/ || code ~ /(^|[ \t])\/usr\/bin\/pasta([ \t{]|$)/) {
          pasta_count++
          in_pasta = 1
        }
      } else if (prev_depth == 0 && depth > 1) {
        bad = 1
        bad_msg = "unexpected nested opening brace at line " NR
        exit 1
      }
    }
    END {
      if (bad) {
        print bad_msg > "/dev/stderr"
        exit 1
      }
      if (depth != 0) {
        print "unclosed profile block (brace depth " depth " at EOF)" > "/dev/stderr"
        exit 1
      }
      if (pasta_count != 1 || close_line == 0) {
        print "expected exactly one cleanly closed pasta profile block (found " pasta_count ")" > "/dev/stderr"
        exit 1
      }
      print close_line
    }
  ')"; then
    die "refusing to edit ${profile}: file does not end cleanly inside the pasta profile block"
  fi

  tmp_file="$("${SUDO[@]}" mktemp /etc/apparmor.d/.usr.bin.pasta.tmp.XXXXXX)"
  backup_file="$("${SUDO[@]}" mktemp /etc/apparmor.d/.usr.bin.pasta.bak.XXXXXX)"
  if ! "${SUDO[@]}" cp --preserve=mode,ownership "$profile" "$backup_file" \
    || ! "${SUDO[@]}" cp --preserve=mode,ownership "$profile" "$tmp_file"; then
    "${SUDO[@]}" rm -f "$tmp_file" "$backup_file"
    die "failed to stage temporary files for ${profile}"
  fi

  if ! "${SUDO[@]}" awk -v target="$close_line" 'NR == target { print "  signal (receive) peer=podman," } { print }' "$profile" \
    | "${SUDO[@]}" tee "$tmp_file" >/dev/null; then
    "${SUDO[@]}" rm -f "$tmp_file" "$backup_file"
    die "failed to write updated ${profile}"
  fi

  if ! "${SUDO[@]}" mv -f "$tmp_file" "$profile"; then
    "${SUDO[@]}" rm -f "$tmp_file" "$backup_file"
    die "failed to replace ${profile}"
  fi

  if ! command -v apparmor_parser >/dev/null 2>&1 && [[ -x /usr/sbin/apparmor_parser ]]; then
    parser="/usr/sbin/apparmor_parser"
  fi
  if ! "${SUDO[@]}" "$parser" -r "$profile"; then
    "${SUDO[@]}" mv -f "$backup_file" "$profile" || true
    die "apparmor_parser -r ${profile} failed; restored original profile"
  fi
  "${SUDO[@]}" rm -f "$backup_file"

  print_ok "apparmor: added 'signal (receive) peer=podman,' to ${profile} and reloaded it"
  print_warn "apparmor: future 'passt' package upgrades can overwrite ${profile}; re-run --fix-pasta-apparmor if needed"
}

if [[ "$FIX_PASTA_APPARMOR" == true ]]; then
  fix_pasta_apparmor
  if command -v podman >/dev/null 2>&1 && command -v pasta >/dev/null 2>&1; then
    check_rootless_netns
  else
    print_fail "netns: cannot re-run rootless netns canary (podman or pasta missing)"
    FAILED=true
  fi
elif command -v podman >/dev/null 2>&1 && command -v pasta >/dev/null 2>&1; then
  check_rootless_netns
fi

if [[ -r /proc/sys/net/ipv4/ip_unprivileged_port_start ]]; then
  port_start="$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start)"
  if (( port_start <= 80 )); then
    print_ok "ip_unprivileged_port_start=${port_start}"
  else
    print_warn "ip_unprivileged_port_start=${port_start} (re-run with --set-low-ports for :80/:443)"
  fi
fi

if command -v loginctl >/dev/null 2>&1; then
  linger="$(loginctl show-user "$TARGET_USER" -p Linger --value 2>/dev/null || echo unknown)"
  if [[ "$linger" == "yes" ]]; then
    print_ok "linger enabled for ${TARGET_USER}"
  else
    print_warn "linger(${TARGET_USER})=${linger}"
  fi
fi

if [[ "$FAILED" == true ]]; then
  exit 1
fi

if [[ -n "${MAKESHACK_INSTALL_DIR:-}" ]]; then
  printf -v CHECK_BIN '%q' "${MAKESHACK_INSTALL_DIR%/}/makeshack"
else
  # Printed literally as a copy-paste hint (do not expand ~ when run via sudo).
  # shellcheck disable=SC2088
  CHECK_BIN="~/.local/bin/makeshack"
fi

if [[ -x ./scripts/install.sh ]]; then
  NEXT_CMD="./scripts/install.sh && ${CHECK_BIN} check"
else
  NEXT_CMD="curl -fsSLO https://github.com/simondebbarma/makeshack/releases/download/v0.2.1/install.sh && curl -fsSLO https://github.com/simondebbarma/makeshack/releases/download/v0.2.1/SHA256SUMS.txt && sha256sum --ignore-missing -c SHA256SUMS.txt && MAKESHACK_VERSION=v0.2.1 bash install.sh && ${CHECK_BIN} check"
fi

if [[ "$CHECK_ONLY" != true ]]; then
  printf '\nHost ready (%s). Next: %s\n' "$(human_dur "$((SECONDS - RUN_STARTED))")" "$NEXT_CMD"
else
  printf '\nNext: %s\n' "$NEXT_CMD"
fi
