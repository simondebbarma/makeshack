#!/usr/bin/env bash
# =============================================================================
# install.sh — Makeshack Binary Installer
#
# Detects host architecture (x86_64 / aarch64), downloads the matching static
# binary and SHA256SUMS.txt from GitHub Releases, verifies the SHA-256
# checksum, and installs to ~/.local/bin/makeshack (0755).
#
# Usage:
#   ./scripts/install.sh [--version <tag>]
#   MAKESHACK_VERSION=v0.1.10 ./scripts/install.sh
# =============================================================================

set -Eeuo pipefail

REPO="${MAKESHACK_REPO:-simondebbarma/makeshack}"
VERSION="${MAKESHACK_VERSION:-latest}"
INSTALL_DIR="${MAKESHACK_INSTALL_DIR:-${HOME}/.local/bin}"

usage() {
  cat <<'EOF'
Usage: install.sh [options]

Options:
  --version <tag>    Release tag to install (e.g. v0.1.10; default: latest)
  -h, --help         Show this help

Environment variables:
  MAKESHACK_VERSION      Same as --version (overridden by --version flag)
  MAKESHACK_INSTALL_DIR  Destination directory (default: ~/.local/bin)
  MAKESHACK_REPO         GitHub repo owner/name (default: simondebbarma/makeshack)
EOF
}

log()  { printf '==> %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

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

detect_arch() {
  local machine
  machine="$(uname -m)"
  case "$machine" in
    x86_64|amd64)   printf 'x86_64\n' ;;
    aarch64|arm64)  printf 'aarch64\n' ;;
    *)              die "unsupported architecture: ${machine} (supported: x86_64, aarch64)" ;;
  esac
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

ARCH="$(detect_arch)"
ASSET="makeshack-linux-${ARCH}"
SUMS_FILE="SHA256SUMS.txt"

if [[ "$VERSION" == "latest" ]]; then
  BASE_URL="https://github.com/${REPO}/releases/latest/download"
else
  BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"
fi

WORK_DIR="$(mktemp -d)"
TMP_BIN=""
cleanup() {
  rm -rf "$WORK_DIR"
  if [[ -n "$TMP_BIN" ]]; then
    rm -f "$TMP_BIN"
  fi
}
trap cleanup EXIT

log "Detected architecture: ${ARCH}"
log "Fetching ${ASSET} (${VERSION}) from ${REPO}..."
download "${BASE_URL}/${ASSET}" "${WORK_DIR}/${ASSET}" \
  || die "failed to download ${BASE_URL}/${ASSET}"
download "${BASE_URL}/${SUMS_FILE}" "${WORK_DIR}/${SUMS_FILE}" \
  || die "failed to download ${BASE_URL}/${SUMS_FILE}"

log "Verifying SHA-256 checksum..."
verify_sha256 "${WORK_DIR}/${SUMS_FILE}" "$ASSET" "${WORK_DIR}/${ASSET}"
log "Checksum OK."

mkdir -p "$INSTALL_DIR"
INSTALL_PATH="${INSTALL_DIR}/makeshack"
TMP_BIN="$(mktemp "${INSTALL_DIR}/.makeshack.tmp.XXXXXX")"
cp "${WORK_DIR}/${ASSET}" "$TMP_BIN"
chmod 0755 "$TMP_BIN"
mv -f "$TMP_BIN" "$INSTALL_PATH"
TMP_BIN=""
log "Installed ${INSTALL_PATH} (0755)."

case ":${PATH}:" in
  *":${INSTALL_DIR}:"*)
    log "Ready! Run: makeshack check && makeshack init"
    ;;
  *)
    warn "${INSTALL_DIR} is not on your PATH."
    printf '  Add it for this shell: export PATH="%s:%s"\n' "$INSTALL_DIR" "\$PATH"
    printf '  To persist, add that line to ~/.bashrc (or log out and back in on Ubuntu/Debian once ~/.local/bin exists).\n'
    printf '  Then run:              makeshack check && makeshack init\n'
    ;;
esac
printf '  Optional: configure offsite backups with scripts/setup-backup.sh (see GitHub Releases).\n'
