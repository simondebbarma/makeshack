# shellcheck shell=bash
# =============================================================================
# tests/e2e/lib.sh — helpers for backup and restore tests on a real host, with
# real systemd, Podman, Postgres, age and rclone. A local folder is the bucket.
#
# These tests write to $HOME and DELETE the stack in it, so they only run when
# MAKESHACK_E2E=1 is set, as a user without a Makeshack stack. CI does that.
# =============================================================================

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
MAKESHACK="${MAKESHACK_BIN:-${REPO_ROOT}/target/debug/makeshack}"
QUADLET_DIR="${HOME}/.config/containers/systemd"
STACK_CFG="${HOME}/.config/stack"
RESTORE_LOG="${HOME}/.cache/stack/stack-restore.log"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'PASS: %s\n' "$*"
}

step() {
  printf '\n==> %s\n' "$*"
}

if [[ "${MAKESHACK_E2E:-0}" != 1 ]]; then
  fail "this test deletes the Makeshack stack of the user running it. Set MAKESHACK_E2E=1 on a throwaway host to run it"
fi
for path in "$STACK_CFG" "$QUADLET_DIR"; do
  if [[ -n "$(ls -A "$path" 2>/dev/null)" ]]; then
    fail "${path} is not empty: refusing to run where a stack already exists"
  fi
done
[[ -x "$MAKESHACK" ]] || fail "missing ${MAKESHACK}: run 'cargo build' first, or set MAKESHACK_BIN"

E2E_ROOT="$(mktemp -d)"
KEY="${E2E_ROOT}/recovery.key"
STORE="${E2E_ROOT}/store"

on_exit() {
  local rc=$?
  if (( rc != 0 )); then
    printf '\n--- containers ---\n'
    podman ps -a || true
    printf '\n--- user journal ---\n'
    # Without Podman's own event lines, which are most of it
    journalctl --user -n 1000 --no-pager | grep -vE ' (podman|conmon)\[' | tail -n 60 || true
    if [[ -f "$RESTORE_LOG" ]]; then
      printf '\n--- %s ---\n' "$RESTORE_LOG"
      tail -n 40 "$RESTORE_LOG"
    fi
  fi
  wipe_stack
  rm -rf -- "$E2E_ROOT"
  exit "$rc"
}

# Remove everything a restore must bring back. Images from a registry stay, so
# a run downloads them only once; the image that exists only here goes.
wipe_stack() {
  systemctl --user disable --now stack-backup.timer 2>/dev/null || true
  systemctl --user stop caddy.service app.service db.service 2>/dev/null || true
  podman rm -f -t 2 caddy app db >/dev/null 2>&1 || true
  podman volume rm -f appdata caddydata dbdata >/dev/null 2>&1 || true
  podman rmi -f localhost/e2e-app:1 >/dev/null 2>&1 || true
  # Files of container users can only be removed as root of the user namespace
  podman unshare rm -rf -- "$STACK_CFG"
  rm -rf -- "${QUADLET_DIR:?}" "${HOME}/.config/systemd/user/"stack-backup.* \
    "${HOME}/.local/bin/"stack-{backup,restore}.sh "${HOME}/.local/share/stack" "${HOME}/.cache/stack"
  systemctl --user daemon-reload
  systemctl --user reset-failed 2>/dev/null || true
}

psql_db() {
  podman exec -i db psql -v ON_ERROR_STOP=1 -h 127.0.0.1 -U api -d api_prod -AtX "$@"
}

wait_for_db() {
  local _
  for _ in {1..60}; do
    if psql_db -c 'SELECT 1' >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  fail "Postgres did not become ready"
}

# Write the manifest and credentials, apply them, start the stack and fill it
create_stack() {
  mkdir -p "${STACK_CFG}/private" "${STACK_CFG}/site" "${STORE}/bucket" "${HOME}/.local/bin"
  cp -- "${REPO_ROOT}/tests/e2e/makeshack.toml" "${E2E_ROOT}/makeshack.toml"

  age-keygen -o "$KEY" 2>/dev/null
  chmod 600 "$KEY"
  age-keygen -y "$KEY" > "${STACK_CFG}/backup.pub"
  printf 'BACKUP_BUCKET=bucket\n' > "${STACK_CFG}/backup.env"
  printf '[backups]\ntype = alias\nremote = %s\n' "$STORE" > "${STACK_CFG}/rclone.conf"
  printf 'POSTGRES_PASSWORD=e2e-secret\n' > "${STACK_CFG}/db.env"
  chmod 600 "${STACK_CFG}/"*.*
  printf 'hello from the site\n' > "${STACK_CFG}/site/index.html"
  printf 'private\n' > "${STACK_CFG}/private/note"
  chmod 700 "${STACK_CFG}/private"
  chmod 600 "${STACK_CFG}/private/note"
  install -m 700 "${REPO_ROOT}/scripts/"stack-{backup,restore}.sh "${HOME}/.local/bin/"

  podman pull -q docker.io/library/alpine:3 >/dev/null
  podman tag docker.io/library/alpine:3 localhost/e2e-app:1

  "$MAKESHACK" apply --config "${E2E_ROOT}/makeshack.toml"
  # Downloading here keeps a slow registry from looking like a failed start
  podman pull -q docker.io/library/postgres:17-alpine docker.io/library/caddy:2-alpine >/dev/null
  systemctl --user start db.service app.service caddy.service
  wait_for_db

  psql_db >/dev/null <<'SQL'
CREATE ROLE web LOGIN PASSWORD 'web-secret';
CREATE TABLE notes (id serial PRIMARY KEY, body text NOT NULL);
INSERT INTO notes (body) SELECT 'note ' || n FROM generate_series(1, 500) n;
ALTER TABLE notes OWNER TO web;
SQL
  # A volume and files that belong to a container user other than root
  podman exec app sh -c '
    mkdir /data/sub && echo one > /data/sub/file && ln -s sub/file /data/link &&
    chown -R 1000:1000 /data && chmod 600 /data/sub/file && chmod 2770 /data'
}

# Everything a restore must bring back, as text that can be compared
snapshot() {
  printf -- '--- database\n'
  # pg_dump writes a random key on these lines
  podman exec db pg_dump -h 127.0.0.1 -U api -d api_prod | grep -v '^\\\(un\)\?restrict '
  psql_db -c "SELECT rolname, rolcanlogin, rolpassword FROM pg_authid WHERE rolname IN ('api', 'web') ORDER BY 1"
  printf -- '--- volume and folders, as the containers see them\n'
  podman exec app sh -c 'find /data /private | sort | while read -r f; do stat -c "%N %u:%g %a" "$f"; done
    find /data /private -type f | sort | xargs sha256sum'
  printf -- '--- site\n'
  curl -ksS --max-time 5 --retry 10 --retry-delay 1 --retry-all-errors https://localhost:8443/
  printf -- '--- files\n'
  (cd "$HOME" && find .config/stack .config/containers/systemd -path '*/private' -prune -o -type f -printf '%p %m\n' -exec sha256sum {} + | sort)
}

# Back up through the systemd unit; sets ARCHIVE to the new archive
run_backup() {
  "$MAKESHACK" backup || {
    tail -n 40 "${HOME}/.cache/stack/stack-backup.log" || true
    fail "backup failed"
  }
  ARCHIVE="$(find "${STORE}/bucket/backups" -name 'stack-*.tar.age' | sort | tail -n 1)"
  [[ -n "$ARCHIVE" ]] || fail "no archive in the bucket"
}

trap on_exit EXIT
printf 'Podman: %s\n' "$(podman --version)"
