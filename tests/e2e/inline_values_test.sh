#!/usr/bin/env bash
# "$" and "%" in makeshack.toml reach the container unchanged, and a first start
# has time to download the image. See lib.sh.
set -euo pipefail
umask 077

# shellcheck source=tests/e2e/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

cat > "${E2E_ROOT}/makeshack.toml" <<'TOML'
[services.app]
image = "docker.io/library/alpine:3"
exec = "sh -c 'echo \"exec $VALUE $((1 + 1)) 5%\" > /tmp/exec; exec sleep infinity' ${HOME} $HOME $$"
podman_args = "--stop-timeout=1 --label=e2e=${HOME}$$x"
env = { VALUE = 'pa$$word ${HOME} $HOME a$b 100%h', PLAIN = 'x$$y' }
healthcheck = { cmd = "test \"$PLAIN\" = 'x$$y'" }
TOML

step "Start a service with dollar and percent signs in its values"
"$MAKESHACK" apply --config "${E2E_ROOT}/makeshack.toml"
systemctl --user start app.service

# expect <expected> <actual> <what>
expect() {
  [[ "$2" == "$1" ]] || fail "${3}: expected '${1}', got '${2}'"
}

# The dollar signs below are the literal text that is expected
# shellcheck disable=SC2016
{
  expect 'pa$$word ${HOME} $HOME a$b 100%h' "$(podman exec app printenv VALUE)" "env"
  expect 'x$$y' "$(podman exec app printenv PLAIN)" "env without spaces"
  for _ in {1..20}; do
    podman exec app test -s /tmp/exec && break
    sleep 0.5
  done
  expect 'exec pa$$word ${HOME} $HOME a$b 100%h 2 5%' "$(podman exec app cat /tmp/exec)" "exec"
  expect '["${HOME}","$HOME","$$"]' "$(podman inspect app | jq -c '.[0].Config.Cmd[3:]')" "exec arguments"
  expect '${HOME}$$x' "$(podman inspect app | jq -r '.[0].Config.Labels.e2e')" "podman_args"
}
podman healthcheck run app || fail "the health check must see the same value"
expect 15min "$(systemctl --user show app.service --property=TimeoutStartUSec --value)" "start timeout"
pass 'values with "$" and "%" reach the container unchanged'
