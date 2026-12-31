#!/usr/bin/env bash
# Restore over existing data, with and without --force, and a folder that
# belongs to a container user. See lib.sh.
set -euo pipefail
umask 077

# shellcheck source=tests/e2e/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

# restore_and_compare: a forced restore must bring back exactly the backup
restore_and_compare() {
  bash "${REPO_ROOT}/scripts/stack-restore.sh" --force "$ARCHIVE" "$KEY"
  snapshot | diff -u "${E2E_ROOT}/before.txt" - || fail "the restored stack differs from the original"
  systemctl --user is-active --quiet db.service app.service caddy.service || fail "a service is not running"
}

step "Creating the stack, with a private folder of a container user"
create_stack
podman exec app sh -c 'mkdir /private/sub && echo mine > /private/sub/file && ln -s sub /private/link && chown -Rh 999:999 /private'
if ls "${STACK_CFG}/private" >/dev/null 2>&1; then
  fail "this user must not be able to read the folder"
fi
snapshot > "${E2E_ROOT}/before.txt"
run_backup
pass "a folder of a container user is backed up"

step "Restoring where only a volume with newer data is left"
podman exec app sh -c 'echo newer > /data/newer'
systemctl --user stop caddy.service app.service db.service
podman volume rm dbdata >/dev/null
podman unshare rm -rf -- "$STACK_CFG"
rm -rf -- "$QUADLET_DIR" "${HOME}/.config/systemd/user/"stack-backup.* "${HOME}/.local/bin/"stack-{backup,restore}.sh
systemctl --user daemon-reload
if out="$(bash "${REPO_ROOT}/scripts/stack-restore.sh" "$ARCHIVE" "$KEY" 2>&1)"; then
  fail "data in a volume must be refused without --force"
fi
[[ "$out" == *"Refusing to replace the data in volume 'appdata' without --force"* ]] || fail "unexpected refusal: ${out}"
[[ ! -e "$STACK_CFG" ]] || fail "a refused restore must not write files"
[[ "$(podman unshare cat "$(podman volume inspect --format '{{.Mountpoint}}' appdata)/newer")" == newer ]] || fail "newer data was lost"
pass "newer data in a volume is kept without --force"

# None of the services exist at this point
restore_and_compare
pass "--force replaces the volume, on a server without the services"

step "Restoring with --force while a service runs"
podman exec app sh -c 'echo newer > /data/newer'
systemctl --user stop db.service
podman volume rm dbdata >/dev/null
systemctl --user is-active --quiet caddy.service || fail "caddy should still run and use its volume"
restore_and_compare
pass "--force stops running services and replaces their volumes and folders"
