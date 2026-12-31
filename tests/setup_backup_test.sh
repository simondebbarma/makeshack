#!/usr/bin/env bash
# =============================================================================
# tests/setup_backup_test.sh — Mock-binary tests for scripts/setup-backup.sh
#
# Runs scripts/setup-backup.sh against temporary $HOME directories and mock
# age, age-keygen, rclone, systemctl, curl, wget, and makeshack binaries.
# Requires only stock shell tools.
# =============================================================================

set -euo pipefail
umask 077

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SETUP_SCRIPT="${REPO_ROOT}/scripts/setup-backup.sh"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/makeshack-setup-backup-test.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT

PASS_COUNT=0

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'PASS: %s\n' "$*"
  PASS_COUNT=$((PASS_COUNT + 1))
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local msg="$3"
  if [[ "$expected" != "$actual" ]]; then
    fail "${msg}: expected '${expected}', got '${actual}'"
  fi
}

assert_file_exists() {
  local path="$1"
  local msg="${2:-expected file to exist: $1}"
  [[ -f "$path" ]] || fail "$msg"
}

assert_file_missing() {
  local path="$1"
  local msg="${2:-expected file NOT to exist: $1}"
  [[ ! -e "$path" && ! -L "$path" ]] || fail "$msg"
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    fail "${msg}: expected output to contain '${needle}'"
  fi
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    fail "${msg}: did not expect output to contain '${needle}'"
  fi
}

# Build a minimal system PATH directory containing only standard utilities
# (excluding real curl, wget, age, rclone, systemctl, makeshack).
SYS_BIN="${TEST_ROOT}/sys-bin"
mkdir -p "$SYS_BIN"
for tool in awk basename bash cat chmod cp dirname env grep head ls mkdir mktemp mv printf rm sed sha256sum shasum sort stat tail tr; do
  if tool_path="$(command -v "$tool" 2>/dev/null)"; then
    ln -sf "$tool_path" "${SYS_BIN}/${tool}"
  fi
done

create_setup_mocks() {
  local bin_dir="$1"
  local state_dir="$2"
  local mode="${3:-curl}" # curl | wget
  mkdir -p "$bin_dir" "$state_dir/assets"

  cat > "${bin_dir}/age" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
printf 'age %s\n' "$*" >> "${state}/age.log"
if [[ "${1:-}" == "-r" && -n "${2:-}" && "${2}" == age1* ]]; then
  cat >/dev/null
  exit 0
fi
exit 1
EOF
  chmod +x "${bin_dir}/age"

  cat > "${bin_dir}/age-keygen" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
printf 'age-keygen %s\n' "$*" >> "${state}/age-keygen.log"
printf '# created: 2026-01-01T00:00:00Z\n'
printf '# public key: age1generatedmockpubkey00000000000000000000000000000000000000000\n'
printf 'AGE-SECRET-KEY-1MOCKSECRETKEY0000000000000000000000000000000000000000\n'
EOF
  chmod +x "${bin_dir}/age-keygen"

  cat > "${bin_dir}/rclone" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
printf 'rclone %s\n' "$*" >> "${state}/rclone.log"
exit 0
EOF
  chmod +x "${bin_dir}/rclone"

  cat > "${bin_dir}/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
printf 'systemctl %s\n' "$*" >> "${state}/systemctl.log"
exit 0
EOF
  chmod +x "${bin_dir}/systemctl"

  cat > "${bin_dir}/makeshack" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
printf 'makeshack %s\n' "$*" >> "${state}/makeshack.log"
printf 'OK   mock makeshack check\n'
EOF
  chmod +x "${bin_dir}/makeshack"

  if [[ "$mode" == "curl" ]]; then
    cat > "${bin_dir}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
printf 'curl %s\n' "$*" >> "${state}/download.log"
url=""
out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o)
      out="$2"
      shift 2
      ;;
    -*)
      shift
      ;;
    *)
      url="$1"
      shift
      ;;
  esac
done
name="${url##*/}"
if [[ ! -f "${state}/assets/${name}" ]]; then
  printf 'mock curl 404: %s\n' "$url" >&2
  exit 22
fi
cp -- "${state}/assets/${name}" "$out"
EOF
    chmod +x "${bin_dir}/curl"
  elif [[ "$mode" == "wget" ]]; then
    cat > "${bin_dir}/wget" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
printf 'wget %s\n' "$*" >> "${state}/download.log"
url=""
out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -qO)
      out="$2"
      shift 2
      ;;
    -*)
      shift
      ;;
    *)
      url="$1"
      shift
      ;;
  esac
done
name="${url##*/}"
if [[ ! -f "${state}/assets/${name}" ]]; then
  printf 'mock wget 404: %s\n' "$url" >&2
  exit 8
fi
cp -- "${state}/assets/${name}" "$out"
EOF
    chmod +x "${bin_dir}/wget"
  fi
}

seed_creds() {
  local home_dir="$1"
  mkdir -p "${home_dir}/.config/stack"
  printf 'age1existingmockkey\n' > "${home_dir}/.config/stack/backup.pub"
  printf '[backups]\ntype = s3\n' > "${home_dir}/.config/stack/rclone.conf"
  printf 'BACKUP_BUCKET=test-bucket\n' > "${home_dir}/.config/stack/backup.env"
  chmod 600 \
    "${home_dir}/.config/stack/backup.pub" \
    "${home_dir}/.config/stack/rclone.conf" \
    "${home_dir}/.config/stack/backup.env"
}

seed_spec() {
  local home_dir="$1"
  mkdir -p "${home_dir}/.config/stack"
  cat > "${home_dir}/.config/stack/backup.spec" <<'EOF'
# managed-by: makeshack
schema	1
remote	backups
EOF
  chmod 600 "${home_dir}/.config/stack/backup.spec"
}

seed_units() {
  local home_dir="$1"
  local managed="$2"
  mkdir -p "${home_dir}/.config/systemd/user"
  if [[ "$managed" == "true" ]]; then
    printf '# managed-by: makeshack\n[Unit]\nDescription=backup\n' > "${home_dir}/.config/systemd/user/stack-backup.service"
    printf '# managed-by: makeshack\n[Timer]\nOnCalendar=daily\n' > "${home_dir}/.config/systemd/user/stack-backup.timer"
  else
    printf '[Unit]\nDescription=legacy backup\n' > "${home_dir}/.config/systemd/user/stack-backup.service"
    printf '[Timer]\nOnCalendar=daily\n' > "${home_dir}/.config/systemd/user/stack-backup.timer"
  fi
}

# -----------------------------------------------------------------------------
# Test 1: Missing backup.spec keeps creds, skips runner install, warns on
# legacy v0.1.10 unmanaged units
# -----------------------------------------------------------------------------
t1_home="${TEST_ROOT}/t1-home"
t1_bin="${TEST_ROOT}/t1-bin"
t1_state="${TEST_ROOT}/t1-state"
seed_creds "$t1_home"
seed_units "$t1_home" "false"
create_setup_mocks "$t1_bin" "$t1_state"

# Answers: keep backup.pub (n), keep rclone.conf/backup.env (n)
t1_out="$(printf 'n\nn\n' | HOME="$t1_home" PATH="${t1_bin}:${SYS_BIN}" MOCK_STATE_DIR="$t1_state" \
  bash "$SETUP_SCRIPT" 2>&1)"

assert_file_exists "${t1_home}/.config/stack/backup.pub" "backup.pub kept"
assert_file_exists "${t1_home}/.config/stack/rclone.conf" "rclone.conf kept"
assert_file_exists "${t1_home}/.config/stack/backup.env" "backup.env kept"
assert_file_missing "${t1_home}/.local/bin/stack-backup.sh" "runner must not be installed without backup.spec"
assert_file_missing "${t1_state}/systemctl.log" "systemctl must not be called without backup.spec"
assert_contains "$t1_out" "legacy v0.1.10" "warns on legacy v0.1.10 unmanaged units"
assert_contains "$t1_out" "stack-backup.service" "lists unmanaged service"
assert_contains "$t1_out" "stack-backup.timer" "lists unmanaged timer"
assert_not_contains "$t1_out" "Keep the old private key" "no key warning when backup.pub is kept"

# Answers: overwrite backup.pub (y), paste a key, keep rclone.conf/backup.env (n)
t1_out="$(printf 'y\nage1existingmockkey\nn\n' | HOME="$t1_home" PATH="${t1_bin}:${SYS_BIN}" MOCK_STATE_DIR="$t1_state" \
  bash "$SETUP_SCRIPT" 2>&1)"
assert_not_contains "$t1_out" "Keep the old private key" "no key warning for the same key"
t1_out="$(printf 'y\nage1newmockkey\nn\n' | HOME="$t1_home" PATH="${t1_bin}:${SYS_BIN}" MOCK_STATE_DIR="$t1_state" \
  bash "$SETUP_SCRIPT" 2>&1)"
assert_contains "$t1_out" "Keep the old private key" "warns when the key changes"
assert_eq "age1newmockkey" "$(cat "${t1_home}/.config/stack/backup.pub")" "new public key saved"
pass "missing backup.spec keeps creds, skips runner install, warns on legacy unmanaged units"

# -----------------------------------------------------------------------------
# Test 1b: Missing backup.spec with interactive age-keygen (option 2) and S3
# prompts writes 0600 credentials and never writes private key to disk
# -----------------------------------------------------------------------------
t1b_home="${TEST_ROOT}/t1b-home"
t1b_bin="${TEST_ROOT}/t1b-bin"
t1b_state="${TEST_ROOT}/t1b-state"
mkdir -p "$t1b_home"
create_setup_mocks "$t1b_bin" "$t1b_state"

# Answers:
#   age mode: 2 (generate), saved offline: y
#   S3 provider: 1 (R2), bucket, endpoint, access key, secret key, no_check_bucket: y, write: y, smoke test: y
t1b_out="$(printf '2\ny\n1\nmy-bucket\nhttps://acct.r2.cloudflarestorage.com\nAKIAEXAMPLE\nSECRETVALUE999\ny\ny\ny\n' \
  | HOME="$t1b_home" PATH="${t1b_bin}:${SYS_BIN}" MOCK_STATE_DIR="$t1b_state" \
    bash "$SETUP_SCRIPT" 2>&1)"

assert_file_exists "${t1b_state}/age-keygen.log" "age-keygen called for option 2"
assert_file_exists "${t1b_state}/rclone.log" "rclone smoke test executed"
assert_eq "600" "$(stat -c '%a' "${t1b_home}/.config/stack/backup.pub")" "backup.pub mode 0600"
assert_eq "600" "$(stat -c '%a' "${t1b_home}/.config/stack/rclone.conf")" "rclone.conf mode 0600"
assert_eq "600" "$(stat -c '%a' "${t1b_home}/.config/stack/backup.env")" "backup.env mode 0600"
assert_contains "$(cat "${t1b_home}/.config/stack/backup.pub")" "age1generatedmockpubkey" "public key saved"
assert_not_contains "$(cat "${t1b_home}/.config/stack/backup.pub")" "AGE-SECRET-KEY-" "private key never saved"
assert_contains "$t1b_out" "BACKUP" "prompted and proceeded through backup setup"
assert_file_missing "${t1b_home}/.local/bin/stack-backup.sh" "runner skipped when backup.spec absent"
pass "interactive age-keygen and S3 setup write 0600 public-only creds"

# -----------------------------------------------------------------------------
# Test 2: Unmanaged stack-backup.{service,timer} with backup.spec present
# installs runner, warns, and does NOT auto-enable timer
# -----------------------------------------------------------------------------
t2_home="${TEST_ROOT}/t2-home"
t2_bin="${TEST_ROOT}/t2-bin"
t2_state="${TEST_ROOT}/t2-state"
seed_creds "$t2_home"
seed_spec "$t2_home"
seed_units "$t2_home" "false"
create_setup_mocks "$t2_bin" "$t2_state"

t2_out="$(printf 'n\nn\n' | HOME="$t2_home" PATH="${t2_bin}:${SYS_BIN}" MOCK_STATE_DIR="$t2_state" \
  bash "$SETUP_SCRIPT" 2>&1)"

assert_file_exists "${t2_home}/.local/bin/stack-backup.sh" "runner installed when backup.spec present"
assert_eq "700" "$(stat -c '%a' "${t2_home}/.local/bin/stack-backup.sh")" "runner mode 0700"
cmp -- "${REPO_ROOT}/scripts/stack-restore.sh" "${t2_home}/.local/bin/stack-restore.sh" || fail "stack-restore.sh must be installed beside the runner"
assert_eq "700" "$(stat -c '%a' "${t2_home}/.local/bin/stack-restore.sh")" "stack-restore.sh mode 0700"
assert_file_missing "${t2_state}/systemctl.log" "must not auto-enable unmanaged timer"
assert_contains "$t2_out" "unmanaged" "warns about unmanaged units"
assert_contains "$t2_out" "Skipped automatic daemon-reload/enable" "explains timer was not auto-enabled"
assert_not_contains "$t2_out" "Next: makeshack backup" "does not print Next hint when units are unmanaged"
pass "unmanaged units with backup.spec warn and do not auto-enable timer"

# -----------------------------------------------------------------------------
# Test 3a: --version download + SHA256SUMS.txt verification via mock curl (OK)
# -----------------------------------------------------------------------------
t3_script_dir="${TEST_ROOT}/t3-standalone"
mkdir -p "$t3_script_dir"
cp -- "$SETUP_SCRIPT" "${t3_script_dir}/setup-backup.sh"

t3_home="${TEST_ROOT}/t3-home"
t3_bin="${TEST_ROOT}/t3-bin"
t3_state="${TEST_ROOT}/t3-state"
seed_creds "$t3_home"
seed_spec "$t3_home"
seed_units "$t3_home" "true"
create_setup_mocks "$t3_bin" "$t3_state" "curl"

printf '#!/usr/bin/env bash\necho 1\n' > "${t3_state}/assets/stack-backup.sh"
t3_sha="$(sha256sum "${t3_state}/assets/stack-backup.sh" | awk '{print $1}')"
printf '%s  stack-backup.sh\n' "$t3_sha" > "${t3_state}/assets/SHA256SUMS.txt"
printf '#!/usr/bin/env bash\necho 2\n' > "${t3_state}/assets/stack-restore.sh"
(cd "${t3_state}/assets" && sha256sum stack-restore.sh) >> "${t3_state}/assets/SHA256SUMS.txt"

t3_out="$(printf 'n\nn\nn\n' | HOME="$t3_home" PATH="${t3_bin}:${SYS_BIN}" MOCK_STATE_DIR="$t3_state" \
  bash "${t3_script_dir}/setup-backup.sh" --version v0.2.0 2>&1)"

assert_file_exists "${t3_home}/.local/bin/stack-backup.sh" "downloaded runner installed"
assert_eq "700" "$(stat -c '%a' "${t3_home}/.local/bin/stack-backup.sh")" "downloaded runner mode 0700"
assert_eq "$(cat "${t3_state}/assets/stack-backup.sh")" "$(cat "${t3_home}/.local/bin/stack-backup.sh")" "downloaded runner bytes match"
t3_dl="$(cat "${t3_state}/download.log")"
assert_contains "$t3_dl" "/releases/download/v0.2.0/SHA256SUMS.txt" "curl fetched v0.2.0 SHA256SUMS.txt"
assert_contains "$t3_dl" "/releases/download/v0.2.0/stack-backup.sh" "curl fetched v0.2.0 stack-backup.sh"
assert_contains "$t3_out" "Checksum OK for stack-backup.sh." "checksum verification reported"
assert_contains "$t3_out" "Checksum OK for stack-restore.sh." "stack-restore.sh checksum verified"
assert_eq "$(cat "${t3_state}/assets/stack-restore.sh")" "$(cat "${t3_home}/.local/bin/stack-restore.sh")" "downloaded stack-restore.sh bytes match"
pass "--version download + SHA256SUMS.txt verification via mock curl succeeds"

# -----------------------------------------------------------------------------
# Test 3b: --version download rejects mismatched SHA256SUMS.txt
# -----------------------------------------------------------------------------
t3b_home="${TEST_ROOT}/t3b-home"
t3b_bin="${TEST_ROOT}/t3b-bin"
t3b_state="${TEST_ROOT}/t3b-state"
seed_creds "$t3b_home"
seed_spec "$t3b_home"
seed_units "$t3b_home" "true"
create_setup_mocks "$t3b_bin" "$t3b_state" "curl"

printf '#!/usr/bin/env bash\necho tampered\n' > "${t3b_state}/assets/stack-backup.sh"
printf '0000000000000000000000000000000000000000000000000000000000000000  stack-backup.sh\n' > "${t3b_state}/assets/SHA256SUMS.txt"

if t3b_out="$(printf 'n\nn\n' | HOME="$t3b_home" PATH="${t3b_bin}:${SYS_BIN}" MOCK_STATE_DIR="$t3b_state" \
  bash "${t3_script_dir}/setup-backup.sh" --version v0.2.0 2>&1)"; then
  fail "expected checksum mismatch to fail"
fi
assert_contains "$t3b_out" "checksum mismatch for stack-backup.sh" "checksum mismatch reported"
assert_file_missing "${t3b_home}/.local/bin/stack-backup.sh" "tampered download must not be installed"
pass "--version download rejects mismatched SHA256SUMS.txt"

# -----------------------------------------------------------------------------
# Test 3c: --version download + SHA256SUMS.txt verification via mock wget
# -----------------------------------------------------------------------------
t3c_home="${TEST_ROOT}/t3c-home"
t3c_bin="${TEST_ROOT}/t3c-bin"
t3c_state="${TEST_ROOT}/t3c-state"
seed_creds "$t3c_home"
seed_spec "$t3c_home"
seed_units "$t3c_home" "true"
create_setup_mocks "$t3c_bin" "$t3c_state" "wget"

printf '#!/usr/bin/env bash\necho 1\n' > "${t3c_state}/assets/stack-backup.sh"
t3c_sha="$(sha256sum "${t3c_state}/assets/stack-backup.sh" | awk '{print $1}')"
printf '%s  ./stack-backup.sh\n' "$t3c_sha" > "${t3c_state}/assets/SHA256SUMS.txt"
printf '#!/usr/bin/env bash\necho 2\n' > "${t3c_state}/assets/stack-restore.sh"
(cd "${t3c_state}/assets" && sha256sum stack-restore.sh) >> "${t3c_state}/assets/SHA256SUMS.txt"

t3c_out="$(printf 'n\nn\nn\n' | HOME="$t3c_home" PATH="${t3c_bin}:${SYS_BIN}" MOCK_STATE_DIR="$t3c_state" \
  bash "${t3_script_dir}/setup-backup.sh" --version v0.2.0 2>&1)"

assert_file_exists "${t3c_home}/.local/bin/stack-backup.sh" "wget-downloaded runner installed"
t3c_dl="$(cat "${t3c_state}/download.log")"
assert_contains "$t3c_dl" "wget -qO" "fell back to wget when curl is absent"
assert_contains "$t3c_dl" "/releases/download/v0.2.0/stack-backup.sh" "wget fetched v0.2.0 stack-backup.sh"
assert_contains "$t3c_out" "Checksum OK for stack-backup.sh." "wget checksum verification reported"
pass "--version download + SHA256SUMS.txt verification via mock wget fallback succeeds"

# -----------------------------------------------------------------------------
# Test 4a: Managed units enable timer prompt (y)
# -----------------------------------------------------------------------------
t4a_home="${TEST_ROOT}/t4a-home"
t4a_bin="${TEST_ROOT}/t4a-bin"
t4a_state="${TEST_ROOT}/t4a-state"
seed_creds "$t4a_home"
seed_spec "$t4a_home"
seed_units "$t4a_home" "true"
create_setup_mocks "$t4a_bin" "$t4a_state"

t4a_out="$(printf 'n\nn\ny\n' | HOME="$t4a_home" PATH="${t4a_bin}:${SYS_BIN}" MOCK_STATE_DIR="$t4a_state" \
  bash "$SETUP_SCRIPT" 2>&1)"

t4a_sys="$(cat "${t4a_state}/systemctl.log")"
assert_contains "$t4a_sys" "systemctl --user daemon-reload" "daemon-reload called on y"
assert_contains "$t4a_sys" "systemctl --user enable --now stack-backup.timer" "timer enabled on y"
assert_contains "$t4a_out" "Enabled and started stack-backup.timer." "reports timer enabled"
assert_contains "$t4a_out" "Next: makeshack backup" "prints Next hint"
pass "managed units prompt 'y' reloads systemd and enables stack-backup.timer"

# -----------------------------------------------------------------------------
# Test 4b: Managed units skip timer prompt (n)
# -----------------------------------------------------------------------------
t4b_home="${TEST_ROOT}/t4b-home"
t4b_bin="${TEST_ROOT}/t4b-bin"
t4b_state="${TEST_ROOT}/t4b-state"
seed_creds "$t4b_home"
seed_spec "$t4b_home"
seed_units "$t4b_home" "true"
create_setup_mocks "$t4b_bin" "$t4b_state"

t4b_out="$(printf 'n\nn\nn\n' | HOME="$t4b_home" PATH="${t4b_bin}:${SYS_BIN}" MOCK_STATE_DIR="$t4b_state" \
  bash "$SETUP_SCRIPT" 2>&1)"

assert_file_missing "${t4b_state}/systemctl.log" "systemctl must not be called on n"
assert_contains "$t4b_out" "Skipped enabling stack-backup.timer." "reports timer skipped"
assert_contains "$t4b_out" "Next: makeshack backup" "prints Next hint when runner and managed units present"
pass "managed units prompt 'n' skips enabling stack-backup.timer"

printf '\nAll %d setup-backup test(s) passed.\n' "$PASS_COUNT"
