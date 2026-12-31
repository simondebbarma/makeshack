#!/usr/bin/env bash
# `makeshack check` shows the result of the last backup, and the alert from
# docs/backups-and-restore.md runs when one fails. See lib.sh.
set -euo pipefail
umask 077

# shellcheck source=tests/e2e/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

UNITS="${HOME}/.config/systemd/user"

# expect_check <text>: a line of makeshack check
expect_check() {
  local out
  out="$("$MAKESHACK" check 2>&1 || true)"
  [[ "$out" == *"$1"* ]] || fail "'${1}' is missing from makeshack check: ${out}"
}

step "Checking after a backup that works"
create_stack
expect_check "OK   stack-backup.service: no result yet"
systemctl --user enable --now stack-backup.timer
expect_check "OK   stack-backup.sh: version "
run_backup
expect_check "OK   stack-backup.service: the last backup succeeded on "
pass "a backup that worked is shown"

step "Checking after a backup that fails"
mkdir -p "${UNITS}/stack-backup.service.d"
printf '[Service]\nType=oneshot\nExecStart=/usr/bin/touch %s/alert\n' "$E2E_ROOT" > "${UNITS}/backup-alert.service"
printf '[Unit]\nOnFailure=backup-alert.service\n' > "${UNITS}/stack-backup.service.d/alert.conf"
"$MAKESHACK" apply --config "${E2E_ROOT}/makeshack.toml" >/dev/null
systemctl --user daemon-reload
mv -- "${STACK_CFG}/backup.pub" "${E2E_ROOT}/backup.pub"
if "$MAKESHACK" backup >/dev/null 2>&1; then
  fail "a backup without backup.pub must fail"
fi
expect_check "WARN stack-backup.service: the last backup failed on "
for _ in {1..20}; do
  if [[ -e "${E2E_ROOT}/alert" ]]; then break; fi
  sleep 0.5
done
rm -- "${UNITS}/backup-alert.service"
[[ -e "${E2E_ROOT}/alert" ]] || fail "the alert did not run"
pass "a failed backup is shown, and the alert runs"
