#!/usr/bin/env bash
# =============================================================================
# tests/setup_host_test.sh — Mock-binary tests for scripts/setup-host.sh
#
# Needs root, because the script behaves differently for it. The mocks keep it
# from changing the host: nothing is installed, and lingering is not enabled.
# =============================================================================

set -euo pipefail
umask 077

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SETUP_SCRIPT="${REPO_ROOT}/scripts/setup-host.sh"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

(( EUID == 0 )) || fail "run this test as root: sudo bash tests/setup_host_test.sh"

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/makeshack-setup-host-test.XXXXXX")"
LOG_FILE=""
cleanup() {
  rm -rf -- "$TEST_ROOT"
  if [[ "$LOG_FILE" == /tmp/makeshack-setup-host.* ]]; then
    rm -f -- "$LOG_FILE"
  fi
}
trap cleanup EXIT

BIN="${TEST_ROOT}/bin"
TEST_HOME="${TEST_ROOT}/home"
mkdir -p "$BIN"
cat > "${BIN}/getent" <<EOF2
#!/usr/bin/env bash
printf '%s:x:0:0::${TEST_HOME}:/bin/sh\n' "\$2"
EOF2
printf '#!/usr/bin/env bash\nprintf installed\n' > "${BIN}/dpkg-query"
# This step fails, so the script stops here and prints where its log is
printf '#!/usr/bin/env bash\nprintf "mock loginctl %%s\\n" "$*"\nexit 7\n' > "${BIN}/loginctl"
chmod +x "${BIN}/"*

# run_setup <user>: sets LOG_FILE to the log the script reports
run_setup() {
  local out rc=0
  rm -rf -- "$TEST_HOME"
  mkdir -p "$TEST_HOME"
  out="$(PATH="${BIN}:${PATH}" bash "$SETUP_SCRIPT" --user "$1" 2>&1)" || rc=$?
  [[ "$rc" == 7 ]] || fail "expected the mock step to fail with 7, got ${rc}: ${out}"
  LOG_FILE="$(sed -n 's/^Full log: //p' <<< "$out")"
  [[ -f "$LOG_FILE" ]] || fail "no log at '${LOG_FILE}': ${out}"
  grep -q "mock loginctl enable-linger $1" "$LOG_FILE" || fail "the log misses the output of the failed step"
  [[ "$(stat -c '%u %a' "$LOG_FILE")" == "0 600" ]] || fail "the log must belong to root, with mode 600"
}

# Root's log is written outside the user's home
run_setup nobody
[[ "$LOG_FILE" == /tmp/makeshack-setup-host.* ]] || fail "unexpected log path: ${LOG_FILE}"
[[ -z "$(ls -A "$TEST_HOME")" ]] || fail "nothing may be written in the user's home"
rm -f -- "$LOG_FILE"
printf 'PASS: the log for another user is written outside their home\n'

# Your own log stays in your own home
run_setup root
[[ "$LOG_FILE" == "${TEST_HOME}/.cache/stack/setup-host.log" ]] || fail "unexpected log path: ${LOG_FILE}"
printf 'PASS: your own log is written in your home\n'

printf '\nAll setup-host tests passed.\n'
