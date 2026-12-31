#!/usr/bin/env bash
# Back up a real stack, delete it, restore it and compare. See lib.sh.
set -euo pipefail
umask 077

# shellcheck source=tests/e2e/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

step "Creating the stack"
create_stack
snapshot > "${E2E_ROOT}/before.txt"
grep -q "^500$(printf '\t')note 500$" "${E2E_ROOT}/before.txt" || fail "the test data is missing"

step "Backing it up"
run_backup
if grep -aq 'note 500' "$ARCHIVE"; then
  fail "the archive is not encrypted"
fi
pass "backup finished"

step "Deleting it"
wipe_stack
if podman volume exists appdata || podman image exists localhost/e2e-app:1 || [[ -e "$STACK_CFG" ]]; then
  fail "the stack is still here"
fi

step "Restoring it with the script inside the backup"
age -d -i "$KEY" "$ARCHIVE" | tar -xOf - ./bin/stack-restore.sh > "${E2E_ROOT}/stack-restore.sh"
bash "${E2E_ROOT}/stack-restore.sh" "$ARCHIVE" "$KEY"
snapshot > "${E2E_ROOT}/after.txt"
diff -u "${E2E_ROOT}/before.txt" "${E2E_ROOT}/after.txt" || fail "the restored stack differs from the original"
systemctl --user is-active --quiet stack-backup.timer || fail "the backup timer is not running"
pass "the restored stack is the same as the original"

step "Restoring over it without --force"
if out="$(bash "${E2E_ROOT}/stack-restore.sh" "$ARCHIVE" "$KEY" 2>&1)"; then
  fail "a restore over an existing stack must be refused"
fi
[[ "$out" == *"without --force"* ]] || fail "unexpected refusal: ${out}"
snapshot | diff -u "${E2E_ROOT}/before.txt" - || fail "a refused restore changed the stack"
pass "an existing stack is not overwritten"

step "Backing up the restored stack"
run_backup
pass "the restored stack can be backed up again"
