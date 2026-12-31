#!/usr/bin/env bash
# =============================================================================
# tests/backup_restore_test.sh — Mock-binary tests for stack-backup.sh and
# stack-restore.sh
#
# Runs scripts/stack-backup.sh and scripts/stack-restore.sh against temporary
# $HOME directories and mock podman, systemctl, age, rclone, and curl binaries
# in PATH. Requires only stock shell tools.
# =============================================================================

set -euo pipefail
umask 077

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BACKUP_SCRIPT="${REPO_ROOT}/scripts/stack-backup.sh"
RESTORE_SCRIPT="${REPO_ROOT}/scripts/stack-restore.sh"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/makeshack-backup-test.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT

PASS_COUNT=0
FAIL_COUNT=0

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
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
  [[ ! -e "$path" ]] || fail "$msg"
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    fail "${msg}: expected output to contain '${needle}'"
  fi
}

assert_not_contains_file() {
  local file="$1"
  local needle="$2"
  local msg="$3"
  if grep -Fq "$needle" "$file"; then
    fail "${msg}: found forbidden string '${needle}' in ${file}"
  fi
}

# Validate meta/images.tsv has exactly 6 non-empty tab-separated columns per line
assert_valid_images_tsv() {
  local file="$1"
  local line lineno=0 rest col col_count
  assert_file_exists "$file" "meta/images.tsv missing"
  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    [[ -n "$line" ]] || fail "meta/images.tsv:${lineno}: empty line"
    rest="$line"
    col_count=0
    while :; do
      if [[ "$rest" == *$'\t'* ]]; then
        col="${rest%%$'\t'*}"
        rest="${rest#*$'\t'}"
      else
        col="$rest"
        col_count=$((col_count + 1))
        [[ -n "$col" ]] || fail "meta/images.tsv:${lineno}: empty column ${col_count}"
        break
      fi
      col_count=$((col_count + 1))
      [[ -n "$col" ]] || fail "meta/images.tsv:${lineno}: empty column ${col_count}"
    done
    assert_eq "6" "$col_count" "meta/images.tsv:${lineno}: column count"
  done < "$file"
}

# Validate meta/checksums.sha256 is sorted, verifies cleanly, and covers all required files
assert_valid_checksums() {
  local extract_dir="$1"
  local csum_file="${extract_dir}/meta/checksums.sha256"
  local expected_list actual_list

  assert_file_exists "$csum_file" "meta/checksums.sha256 missing"
  LC_ALL=C sort -c "$csum_file" || fail "meta/checksums.sha256 is not LC_ALL=C sorted"
  (cd "$extract_dir" && sha256sum -c meta/checksums.sha256 >/dev/null) \
    || fail "meta/checksums.sha256 verification failed"

  expected_list="$(
    cd "$extract_dir"
    for d in databases volumes files bin; do
      if [[ -d "$d" ]]; then
        find "$d" -type f
      fi
    done
    printf '%s\n' "meta/images.tsv" "meta/paths.tsv"
  )"
  expected_list="$(printf '%s\n' "$expected_list" | LC_ALL=C sort)"
  actual_list="$(awk '{ print substr($0, 67) }' "$csum_file" | LC_ALL=C sort)"
  assert_eq "$expected_list" "$actual_list" "meta/checksums.sha256 file coverage mismatch"
}

# Build mock bin directory in $1 with state dir $2
create_mocks() {
  local bin_dir="$1"
  local state_dir="$2"
  mkdir -p "$bin_dir" "$state_dir/remote" "$state_dir/argv"

  cat > "${bin_dir}/podman" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
{
  printf 'CALL:'
  for arg in "$@"; do
    printf ' [%s]' "$arg"
  done
  printf '\n'
} >> "${state}/podman.log"

# Exact NUL-delimited argv log for strict splitting/expansion checks
if [[ "${1:-}" == "exec" ]]; then
  for arg in "$@"; do
    printf '%s\0' "$arg"
  done > "${state}/last_exec_argv.nul"
fi

case "${1:-}" in
  --version)
    printf 'podman version 5.4.0\n'
    ;;
  inspect)
    # podman inspect --format '{{.Image}}' <container>
    container="${4:-}"
    printf 'sha256-img-%s\n' "$container"
    ;;
  image)
    # podman image inspect --format '...' <image_id>
    img_id="${5:-}"
    case "$img_id" in
      sha256-img-caddy)
        printf 'docker.io/library/caddy@sha256:1111111111111111111111111111111111111111111111111111111111111111\n'
        ;;
      sha256-img-api)
        printf 'ghcr.io/example/api@sha256:2222222222222222222222222222222222222222222222222222222222222222\n'
        ;;
      sha256-img-db|sha256-img-pg-main)
        printf 'docker.io/library/postgres@sha256:3333333333333333333333333333333333333333333333333333333333333333\n'
        ;;
      sha256-img-reg-c)
        printf 'localhost:5000/team/app@sha256:4444444444444444444444444444444444444444444444444444444444444444\n'
        ;;
      *)
        ;;
    esac
    ;;
  save)
    # podman save --format oci-archive -o <out> <ref>
    if [[ "${2:-}" != "--format" || "${3:-}" != "oci-archive" || "${4:-}" != "-o" ]]; then
      printf 'unexpected podman save args: %s\n' "$*" >&2
      exit 2
    fi
    out="$5"
    ref="$6"
    printf 'MOCK-OCI-ARCHIVE:%s\n' "$ref" > "$out"
    ;;
  exec)
    container="${2:-}"
    case " $* " in
      *" psql "*"SELECT datname FROM pg_database"*)
        # The databases on the server; every server has "postgres"
        printf '%s\n' ${MOCK_PG_DATABASES:-postgres}
        ;;
      *" psql "*"FROM pg_class"*)
        printf '%s\n' "${MOCK_PG_POSTGRES_TABLES:-0}"
        ;;
      *" psql "*rolsuper*)
        printf '%s\n' "${MOCK_PG_SUPERUSER:-t}"
        ;;
      *" psql "*"OWNER TO"*)
        printf 'ALTER DATABASE api_prod OWNER TO web;\n'
        ;;
      *" pg_dumpall "*)
        printf "CREATE ROLE web;\nALTER ROLE web WITH LOGIN PASSWORD 'SCRAM-MOCK-HASH';\n"
        ;;
      *)
        printf 'MOCK-DUMP:%s\n' "$container"
        ;;
    esac
    ;;
  unshare)
    if [[ "${2:-}" == stat ]]; then
      # podman unshare stat -c <format> -- <mountpoint>
      printf '%s\n' "${MOCK_VOLUME_OWNER:-0:0 755}"
    elif [[ "${2:-}" == cat && "${3:-}" == /proc/self/[ug]id_map ]]; then
      id=1000000
      if [[ "${MOCK_FOREIGN_OWNER:-0}" != 1 ]]; then
        [[ "$3" == *uid_map ]] && id="$(id -u)" || id="$(id -g)"
      fi
      # Two ranges; root (0) has none in a real map
      printf '%10s %10s %10s\n' 0 "$((id > 0 ? id : 1))" 1 1 2000000 65536
    elif [[ "${2:-}" == tar ]]; then
      shift
      "$@"
    else
      exit 2
    fi
    ;;
  volume)
    if [[ "${2:-}" == "inspect" ]]; then
      printf '/mock/volumes/%s/_data\n' "${5:-}"
    elif [[ "${2:-}" == "export" ]]; then
      vol="${3:-}"
      if [[ "${MOCK_FAIL_VOLUME_EXPORT:-0}" == "1" ]]; then
        printf 'simulated volume export failure for %s\n' "$vol" >&2
        exit 42
      fi
      printf '%s\n' "$vol" >> "${state}/exported_volumes.log"
      printf 'MOCK-VOLUME-TAR:%s\n' "$vol"
    else
      exit 2
    fi
    ;;
  *)
    printf 'unexpected podman subcommand: %s\n' "$*" >&2
    exit 2
    ;;
esac
EOF
  chmod +x "${bin_dir}/podman"

  cat > "${bin_dir}/age" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
{
  printf 'CALL:'
  for arg in "$@"; do
    printf ' [%s]' "$arg"
  done
  printf '\n'
} >> "${state}/age.log"

# Support: age -R <pubkey> [input]  (writes raw payload to stdout so tests can extract)
if [[ "${1:-}" != "-R" ]]; then
  printf 'unexpected age args: %s\n' "$*" >&2
  exit 2
fi
shift 2
if [[ $# -eq 1 ]]; then
  cat -- "$1"
elif [[ $# -eq 0 ]]; then
  cat
else
  printf 'unexpected age trailing args: %s\n' "$*" >&2
  exit 2
fi
EOF
  chmod +x "${bin_dir}/age"

  cat > "${bin_dir}/rclone" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
{
  printf 'CALL:'
  for arg in "$@"; do
    printf ' [%s]' "$arg"
  done
  printf '\n'
} >> "${state}/rclone.log"

if [[ "${1:-}" != "--config" ]]; then
  printf 'missing --config in rclone call: %s\n' "$*" >&2
  exit 2
fi
shift 2
cmd="${1:-}"
shift

case "$cmd" in
  lsf)
    # rclone lsf --files-only --include <name> <remote:bucket/images/>
    if [[ -n "${MOCK_RCLONE_LSF_EXIT:-}" ]]; then
      printf 'simulated rclone lsf error (%s)\n' "$MOCK_RCLONE_LSF_EXIT" >&2
      exit "$MOCK_RCLONE_LSF_EXIT"
    fi
    if [[ "${1:-}" != "--files-only" || "${2:-}" != "--include" ]]; then
      printf 'unexpected rclone lsf args: %s\n' "$*" >&2
      exit 2
    fi
    inc="$3"
    target="$4"
    rel="${target#*:}"
    dir="${state}/remote/${target%%:*}/${rel}"
    if [[ ! -d "$dir" ]]; then
      exit 3
    fi
    if [[ -f "${dir}${inc}" ]]; then
      printf '%s\n' "$inc"
    fi
    ;;
  copyto)
    src="$1"
    dest="$2"
    remote="${dest%%:*}"
    path="${dest#*:}"
    full="${state}/remote/${remote}/${path}"
    mkdir -p "$(dirname -- "$full")"
    cp -- "$src" "$full"
    printf '%s\n' "$dest" >> "${state}/uploads.log"
    ;;
  *)
    printf 'unexpected rclone command: %s\n' "$cmd" >&2
    exit 2
    ;;
esac
EOF
  chmod +x "${bin_dir}/rclone"
}

setup_base_home() {
  local home_dir="$1"
  mkdir -p \
    "${home_dir}/.config/stack" \
    "${home_dir}/.config/containers/systemd" \
    "${home_dir}/.config/systemd/user" \
    "${home_dir}/.cache"
  printf 'BACKUP_BUCKET=test-bucket\n' > "${home_dir}/.config/stack/backup.env"
  printf 'age1mockpublickey\n' > "${home_dir}/.config/stack/backup.pub"
  printf '[backups]\ntype = s3\n' > "${home_dir}/.config/stack/rclone.conf"
  printf ':8443 {\n}\n' > "${home_dir}/.config/stack/Caddyfile"
  printf '[Unit]\nDescription=backup\n' > "${home_dir}/.config/systemd/user/stack-backup.service"
  printf '[Timer]\nOnCalendar=daily\n' > "${home_dir}/.config/systemd/user/stack-backup.timer"
}

# -----------------------------------------------------------------------------
# Test 1: --spec-version outputs 1 without requiring backup.spec
# -----------------------------------------------------------------------------
spec_ver="$(HOME="${TEST_ROOT}/empty-home" "$BACKUP_SCRIPT" --spec-version)"
assert_eq "1" "$spec_ver" "--spec-version output"
pass "--spec-version prints 1"
runner_ver="$(HOME="${TEST_ROOT}/empty-home" "$BACKUP_SCRIPT" --version)"
[[ "$runner_ver" =~ ^stack-backup\.sh\ [0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "--version output: '${runner_ver}'"
pass "--version prints the release"

# -----------------------------------------------------------------------------
# Test 2: Missing backup.spec fails loudly
# -----------------------------------------------------------------------------
t2_home="${TEST_ROOT}/t2-home"
setup_base_home "$t2_home"
if t2_out="$(HOME="$t2_home" "$BACKUP_SCRIPT" 2>&1)"; then
  fail "expected failure when backup.spec is missing"
fi
assert_contains "$t2_out" "backup.spec" "missing spec error mentions backup.spec"
pass "missing backup.spec fails loudly"

# -----------------------------------------------------------------------------
# Test 3: Malformed / invalid backup.spec cases fail loudly
# -----------------------------------------------------------------------------
assert_spec_rejected() {
  local name="$1"
  local content="$2"
  local h="${TEST_ROOT}/bad-${name}"
  setup_base_home "$h"
  printf '%b' "$content" > "${h}/.config/stack/backup.spec"
  if HOME="$h" "$BACKUP_SCRIPT" >/dev/null 2>&1; then
    fail "expected invalid spec '${name}' to fail"
  fi
}

assert_spec_rejected "schema2" "schema\t2\nremote\tbackups\n"
assert_spec_rejected "missing_schema" "remote\tbackups\n"
assert_spec_rejected "bad_remote" "schema\t1\nremote\tbad..name\n"
assert_spec_rejected "bad_remote_space" "schema\t1\nremote\tbad name\n"
assert_spec_rejected "bad_pw_env" "schema\t1\nremote\tbackups\ndb_postgres\tdb1\tdb\tuser\tdbname\t1INVALID\t30\n"
assert_spec_rejected "bad_pw_env_dash" "schema\t1\nremote\tbackups\ndb_postgres\tdb1\tdb\tuser\tdbname\tBAD-VAR\t30\n"
assert_spec_rejected "dotdot_path" "schema\t1\nremote\tbackups\npath\t%h/../secret\n"
assert_spec_rejected "dotdot_env" "schema\t1\nremote\tbackups\nenv_file\t%h/.config/../secret.env\n"
assert_spec_rejected "bad_cols" "schema\t1\nremote\tbackups\nvolume\tonlyone\n"
assert_spec_rejected "unknown_tag" "schema\t1\nremote\tbackups\nbogus\tfoo\n"
assert_spec_rejected "vol_and_exclude" "schema\t1\nremote\tbackups\nvolume\tdata\tdata\nexclude_volume\tdata\texplicit\n"
assert_spec_rejected "cmd_before_meta" "schema\t1\nremote\tbackups\ndb_cmd_dump\thook\techo\n"
assert_spec_rejected "cr_line" "schema\t1\r\nremote\tbackups\n"
assert_spec_rejected "unmapped_pg_container" "schema\t1\nremote\tbackups\nservice\tapi\tapi\tghcr.io/example/api:1\ndb_postgres\tmain\tghost-pg\tuser\tdbname\tPOSTGRES_PASSWORD\t30\n"
assert_spec_rejected "unmapped_cmd_container" "schema\t1\nremote\tbackups\nservice\tapi\tapi\tghcr.io/example/api:1\ndb_cmd_meta\thook\tghost-cmd\t30\ndb_cmd_dump\thook\ttrue\ndb_cmd_restore\thook\ttrue\n"
assert_spec_rejected "dup_container_name" "schema\t1\nremote\tbackups\nservice\ta\tshared\talpine\nservice\tb\tshared\talpine\n"
assert_spec_rejected "caddy_container_collision" "schema\t1\nremote\tbackups\nservice\tproxy\tcaddy\talpine\ncaddy_image\tdocker.io/library/caddy:2-alpine\n"
assert_spec_rejected "cmd_missing_restore" "schema\t1\nremote\tbackups\nservice\tapp\tapp\talpine\ndb_cmd_meta\thook\tapp\t30\ndb_cmd_dump\thook\ttrue\n"
assert_spec_rejected "bad_healthcheck_scheme" "schema\t1\nremote\tbackups\nhealthcheck\tfile:///etc/passwd\tfalse\t200\t5\t-\n"
assert_spec_rejected "backslash_path" "schema\t1\nremote\tbackups\npath\t%h/.config/stack/a\\\\b\n"
assert_spec_rejected "backslash_env" "schema\t1\nremote\tbackups\nenv_file\t%h/.config/stack/a\\\\b.env\n"
assert_spec_rejected "backslash_image_archive" "schema\t1\nremote\tbackups\nservice\tapp\tapp\tlocalhost/app:1\nimage_local\tapp\tapp\tlocalhost/app:1\tfile\t%h/.config/stack/a\\\\b.tar\n"
assert_spec_rejected "pg_zero_timeout" "schema\t1\nremote\tbackups\nservice\tdb\tdb\tpostgres\ndb_postgres\tmain\tdb\tuser\tdbname\tPOSTGRES_PASSWORD\t0\n"
assert_spec_rejected "cmd_zero_timeout" "schema\t1\nremote\tbackups\nservice\tapp\tapp\talpine\ndb_cmd_meta\thook\tapp\t0\ndb_cmd_dump\thook\ttrue\ndb_cmd_restore\thook\ttrue\n"
assert_spec_rejected "hc_zero_timeout" "schema\t1\nremote\tbackups\nhealthcheck\thttps://example.com\tfalse\t200\t0\t-\n"
assert_spec_rejected "hc_status_99" "schema\t1\nremote\tbackups\nhealthcheck\thttps://example.com\tfalse\t99\t5\t-\n"
assert_spec_rejected "hc_status_600" "schema\t1\nremote\tbackups\nhealthcheck\thttps://example.com\tfalse\t600\t5\t-\n"
assert_spec_rejected "cmd_empty_dump_arg" "schema\t1\nremote\tbackups\nservice\tapp\tapp\talpine\ndb_cmd_meta\thook\tapp\t30\ndb_cmd_dump\thook\t\ndb_cmd_restore\thook\ttrue\n"
assert_spec_rejected "cmd_empty_restore_arg" "schema\t1\nremote\tbackups\nservice\tapp\tapp\talpine\ndb_cmd_meta\thook\tapp\t30\ndb_cmd_dump\thook\ttrue\ndb_cmd_restore\thook\t\n"
assert_spec_rejected "cmd_empty_ready_arg" "schema\t1\nremote\tbackups\nservice\tapp\tapp\talpine\ndb_cmd_meta\thook\tapp\t30\ndb_cmd_dump\thook\ttrue\ndb_cmd_restore\thook\ttrue\ndb_cmd_ready\thook\t\n"
pass "invalid specs rejected"

# -----------------------------------------------------------------------------
# Test 4: static_site fixture
# -----------------------------------------------------------------------------
t4_home="${TEST_ROOT}/t4-home"
t4_bin="${TEST_ROOT}/t4-bin"
t4_state="${TEST_ROOT}/t4-state"
setup_base_home "$t4_home"
create_mocks "$t4_bin" "$t4_state"
cp -- "${REPO_ROOT}/tests/fixtures/backup_static_site/stack/backup.spec" "${t4_home}/.config/stack/backup.spec"
mkdir -p "${t4_home}/.config/stack/site"
printf '<h1>Hello</h1>\n' > "${t4_home}/.config/stack/site/index.html"
for u in caddy.container caddydata.volume web.network; do
  printf '# unit %s\n' "$u" > "${t4_home}/.config/containers/systemd/${u}"
done

HOME="$t4_home" PATH="${t4_bin}:${PATH}" MOCK_STATE_DIR="$t4_state" "$BACKUP_SCRIPT" >/dev/null

# Verify log permissions 0600
t4_log="${t4_home}/.cache/stack/stack-backup.log"
assert_file_exists "$t4_log" "stack-backup.log missing"
t4_mode="$(stat -c '%a' "$t4_log")"
assert_eq "600" "$t4_mode" "stack-backup.log mode"

# Find uploaded archive and extract
t4_upload="$(cat "${t4_state}/uploads.log")"
assert_contains "$t4_upload" "backups:test-bucket/backups/stack-" "static_site upload prefix"
t4_bundle="$(find "${t4_state}/remote/backups/test-bucket/backups" -type f -name 'stack-*.tar.age')"
t4_extract="${TEST_ROOT}/t4-extract"
mkdir -p "$t4_extract"
tar -xf "$t4_bundle" -C "$t4_extract"

assert_file_exists "${t4_extract}/meta/format.txt"
assert_contains "$(cat "${t4_extract}/meta/format.txt")" "format_version=2" "format_version"
assert_contains "$(cat "${t4_extract}/meta/format.txt")" "spec_version=1" "spec_version"
assert_valid_images_tsv "${t4_extract}/meta/images.tsv"
assert_contains "$(cat "${t4_extract}/meta/images.tsv")" $'caddy\tdocker.io/library/caddy:2-alpine\tdigest\tdocker.io/library/caddy@sha256:1111111111111111111111111111111111111111111111111111111111111111\t-\t-' "caddy digest pin"
assert_file_exists "${t4_extract}/volumes/caddydata.tar.gz"
assert_file_exists "${t4_extract}/files/stack/backup.spec"
assert_file_exists "${t4_extract}/files/stack/backup.pub"
assert_file_exists "${t4_extract}/files/stack/backup.env"
assert_file_exists "${t4_extract}/files/stack/Caddyfile"
assert_file_exists "${t4_extract}/files/stack/rclone.conf"
assert_file_exists "${t4_extract}/files/paths/000.tar.gz"
assert_contains "$(cat "${t4_extract}/meta/paths.tsv")" $'files/paths/000.tar.gz\tdir\t%h/.config/stack/site' "paths.tsv dir entry"
assert_file_exists "${t4_extract}/files/quadlets/caddy.container"
assert_file_exists "${t4_extract}/files/quadlets/caddydata.volume"
assert_file_exists "${t4_extract}/files/quadlets/web.network"
assert_file_exists "${t4_extract}/files/systemd-user/stack-backup.service"
assert_file_exists "${t4_extract}/files/systemd-user/stack-backup.timer"
assert_file_exists "${t4_extract}/bin/stack-backup.sh"
assert_valid_checksums "$t4_extract"
pass "static_site fixture backup layout & checksums"

# -----------------------------------------------------------------------------
# Test 5: app_db fixture (postgres dump, excluded volume, secret safety)
# -----------------------------------------------------------------------------
t5_home="${TEST_ROOT}/t5-home"
t5_bin="${TEST_ROOT}/t5-bin"
t5_state="${TEST_ROOT}/t5-state"
setup_base_home "$t5_home"
create_mocks "$t5_bin" "$t5_state"
cp -- "${REPO_ROOT}/tests/fixtures/backup_app_db/stack/backup.spec" "${t5_home}/.config/stack/backup.spec"
printf 'POSTGRES_PASSWORD=SUPER_SECRET_PW_12345\n' > "${t5_home}/.config/stack/db.env"
for u in api.container appnet.network caddy.container caddydata.volume db.container dbdata.volume; do
  printf '# unit %s\n' "$u" > "${t5_home}/.config/containers/systemd/${u}"
done

HOME="$t5_home" PATH="${t5_bin}:${PATH}" MOCK_STATE_DIR="$t5_state" "$BACKUP_SCRIPT" >/dev/null

t5_upload="$(cat "${t5_state}/uploads.log")"
assert_contains "$t5_upload" "offsite:test-bucket/backups/stack-" "app_db uses configured remote"
t5_bundle="$(find "${t5_state}/remote/offsite/test-bucket/backups" -type f -name 'stack-*.tar.age')"
t5_extract="${TEST_ROOT}/t5-extract"
mkdir -p "$t5_extract"
tar -xf "$t5_bundle" -C "$t5_extract"

assert_file_exists "${t5_extract}/databases/main.sql.gz"
assert_file_exists "${t5_extract}/volumes/caddydata.tar.gz"
assert_file_missing "${t5_extract}/volumes/dbdata.tar.gz" "excluded dbdata volume must not be archived"
assert_not_contains_file "${t5_state}/exported_volumes.log" "dbdata" "excluded dbdata volume must not be exported"
assert_file_exists "${t5_extract}/files/env/000-db.env"
assert_contains "$(cat "${t5_extract}/meta/paths.tsv")" $'files/env/000-db.env\tfile\t%h/.config/stack/db.env' "env_file recorded in paths.tsv"
assert_valid_images_tsv "${t5_extract}/meta/images.tsv"
assert_valid_checksums "$t5_extract"

# Ensure printenv "$1" POSIX form is used inside sh -c
t5_exec_line="$(cat "${t5_state}/podman.log")"
assert_contains "$t5_exec_line" 'printenv "$1"' "postgres dump uses POSIX printenv"
assert_not_contains_file "${t5_state}/podman.log" "SUPER_SECRET_PW_12345" "secret leaked to podman argv"
assert_not_contains_file "${t5_state}/rclone.log" "SUPER_SECRET_PW_12345" "secret leaked to rclone argv"
assert_not_contains_file "${t5_state}/age.log" "SUPER_SECRET_PW_12345" "secret leaked to age argv"
assert_not_contains_file "${t5_home}/.cache/stack/stack-backup.log" "SUPER_SECRET_PW_12345" "secret leaked to log"
pass "app_db fixture postgres dump, volume exclusion, and secret safety"

# -----------------------------------------------------------------------------
# Test 6: multi_app fixture + OCI deduplication + upload ordering
# -----------------------------------------------------------------------------
t6_home="${TEST_ROOT}/t6-home"
t6_bin="${TEST_ROOT}/t6-bin"
t6_state="${TEST_ROOT}/t6-state"
setup_base_home "$t6_home"
create_mocks "$t6_bin" "$t6_state"
t6_ext_file="${TEST_ROOT}/t6-custom-cert.pem"
printf 'CERT-DATA\n' > "$t6_ext_file"
sed "s|/etc/letsencrypt/custom|${t6_ext_file}|g" \
  "${REPO_ROOT}/tests/fixtures/backup_multi_app/stack/backup.spec" \
  > "${t6_home}/.config/stack/backup.spec"

mkdir -p \
  "${t6_home}/.config/stack/images" \
  "${t6_home}/.config/stack/api-config" \
  "${t6_home}/.config/stack/site" \
  "${t6_home}/.local/share/notes"
printf 'API-TAR-BYTES\n' > "${t6_home}/.config/stack/images/api.tar"
printf 'API_KEY=SECRET_API_999\n' > "${t6_home}/.config/stack/api.env"
printf 'PG_PASS=SECRET_PG_999\n' > "${t6_home}/.config/stack/db.env"
printf 'SHARED=1\n' > "${t6_home}/.config/stack/shared.env"
printf 'cfg=1\n' > "${t6_home}/.config/stack/api-config/app.conf"
printf 'hi\n' > "${t6_home}/.config/stack/site/index.html"
printf 'note\n' > "${t6_home}/.local/share/notes/todo.txt"
for u in api.container api.network blog.container blog.network cache.volume caddy.container caddydata.volume db.container dbdata.volume media.volume worker.container; do
  printf '# unit %s\n' "$u" > "${t6_home}/.config/containers/systemd/${u}"
done

# Run 1: uploads api & blog OCI archives BEFORE data bundle
HOME="$t6_home" PATH="${t6_bin}:${PATH}" MOCK_STATE_DIR="$t6_state" "$BACKUP_SCRIPT" >/dev/null

t6_api_sha="$(sha256sum "${t6_home}/.config/stack/images/api.tar" | awk '{print $1}')"
t6_blog_sha="$(printf 'MOCK-OCI-ARCHIVE:localhost/blog:local\n' | sha256sum | awk '{print $1}')"
t6_key_id="$(printf 'age1mockpublickey\n' | sha256sum | cut -c1-16)"
t6_api_key="images/api-k${t6_key_id}-${t6_api_sha}.oci.tar.age"
t6_blog_key="images/blog-k${t6_key_id}-${t6_blog_sha}.oci.tar.age"

# Verify upload order: api OCI, blog OCI, then data bundle
mapfile -t t6_uploads < "${t6_state}/uploads.log"
assert_eq "3" "${#t6_uploads[@]}" "multi_app run 1 upload count"
assert_eq "b2-prod:test-bucket/${t6_api_key}" "${t6_uploads[0]}" "first upload is api OCI"
assert_eq "b2-prod:test-bucket/${t6_blog_key}" "${t6_uploads[1]}" "second upload is blog OCI"
assert_contains "${t6_uploads[2]}" "b2-prod:test-bucket/backups/stack-" "third upload is bundle"

t6_bundle="$(find "${t6_state}/remote/b2-prod/test-bucket/backups" -type f -name 'stack-*.tar.age')"
t6_extract="${TEST_ROOT}/t6-extract"
mkdir -p "$t6_extract"
tar -xf "$t6_bundle" -C "$t6_extract"

assert_file_missing "${t6_extract}/files/stack/rclone.conf" "include_rclone_conf=false must omit rclone.conf"
assert_file_exists "${t6_extract}/databases/pg.sql.gz"
assert_file_exists "${t6_extract}/databases/custom.dump.gz"
assert_file_exists "${t6_extract}/volumes/caddydata.tar.gz"
assert_file_exists "${t6_extract}/volumes/media.tar.gz"
assert_file_missing "${t6_extract}/volumes/cache.tar.gz" "excluded cache volume must not be archived"
assert_file_missing "${t6_extract}/volumes/dbdata.tar.gz" "excluded dbdata volume must not be archived"
assert_not_contains_file "${t6_state}/exported_volumes.log" "cache" "excluded cache volume exported"
assert_not_contains_file "${t6_state}/exported_volumes.log" "dbdata" "excluded dbdata volume exported"
assert_file_exists "${t6_extract}/files/env/000-api.env"
assert_file_exists "${t6_extract}/files/env/001-db.env"
assert_file_exists "${t6_extract}/files/env/002-shared.env"
assert_contains "$(cat "${t6_extract}/meta/paths.tsv")" $'files/paths/003.tar.gz\tfile\t'"${t6_ext_file}" "single-file path recorded as file"
assert_contains "$(cat "${t6_extract}/meta/paths.tsv")" $'files/paths/001.tar.gz\tdir\t%h/.config/stack/site' "dir path recorded as dir"

assert_valid_images_tsv "${t6_extract}/meta/images.tsv"
t6_images="$(cat "${t6_extract}/meta/images.tsv")"
assert_contains "$t6_images" $'api\tlocalhost/api:local\toci\t'"${t6_api_key}"$'\t'"${t6_api_sha}"$'\t%h/.config/stack/images/api.tar' "api file image row"
assert_contains "$t6_images" $'blog\tlocalhost/blog:local\toci\t'"${t6_blog_key}"$'\t'"${t6_blog_sha}"$'\t-' "blog save image row"
assert_contains "$t6_images" $'worker\tlocalhost/worker:dev\tnone\t-\t-\t-' "worker skip image row"
assert_not_contains_file "${t6_state}/podman.log" "localhost/worker:dev" "skipped worker must not be saved"
assert_valid_checksums "$t6_extract"

# Run 2: OCI deduplication via rclone lsf (neither api nor blog re-uploaded)
: > "${t6_state}/uploads.log"
sleep 1
HOME="$t6_home" PATH="${t6_bin}:${PATH}" MOCK_STATE_DIR="$t6_state" "$BACKUP_SCRIPT" >/dev/null
mapfile -t t6_uploads_2 < "${t6_state}/uploads.log"
assert_eq "1" "${#t6_uploads_2[@]}" "multi_app run 2 should deduplicate OCI uploads"
assert_contains "${t6_uploads_2[0]}" "b2-prod:test-bucket/backups/stack-" "run 2 uploads only bundle"
assert_not_contains_file "${t6_home}/.cache/stack/stack-backup.log" "SECRET_PG_999" "secret leaked to log"
pass "multi_app fixture, OCI file/save/skip, upload order, and deduplication"

# -----------------------------------------------------------------------------
# Test 7: command hook preserving spaces, $LITERAL, and "-" + registry :5000 digest
# -----------------------------------------------------------------------------
t7_home="${TEST_ROOT}/t7-home"
t7_bin="${TEST_ROOT}/t7-bin"
t7_state="${TEST_ROOT}/t7-state"
setup_base_home "$t7_home"
create_mocks "$t7_bin" "$t7_state"
cat > "${t7_home}/.config/stack/backup.spec" <<'EOF'
# managed-by: makeshack
schema	1
remote	backups
include_rclone_conf	true
service	reg	reg-c	localhost:5000/team/app:1.2
db_cmd_meta	hook	reg-c	30
db_cmd_dump	hook	/bin/sh
db_cmd_dump	hook	echo with spaces
db_cmd_dump	hook	$LITERAL
db_cmd_dump	hook	-
db_cmd_restore	hook	/bin/true
EOF

LITERAL="SHOULD_NOT_EXPAND" HOME="$t7_home" PATH="${t7_bin}:${PATH}" MOCK_STATE_DIR="$t7_state" "$BACKUP_SCRIPT" >/dev/null

# Verify exact NUL-delimited argv passed to mock podman exec
mapfile -d '' -t t7_argv < "${t7_state}/last_exec_argv.nul"
assert_eq "6" "${#t7_argv[@]}" "podman exec argv count"
assert_eq "exec" "${t7_argv[0]}" "argv[0]"
assert_eq "reg-c" "${t7_argv[1]}" "argv[1]"
assert_eq "/bin/sh" "${t7_argv[2]}" "argv[2]"
assert_eq "echo with spaces" "${t7_argv[3]}" "argv[3] preserves spaces"
assert_eq '$LITERAL' "${t7_argv[4]}" 'argv[4] preserves $LITERAL unexpanded'
assert_eq "-" "${t7_argv[5]}" 'argv[5] preserves literal -'

t7_bundle="$(find "${t7_state}/remote/backups/test-bucket/backups" -type f -name 'stack-*.tar.age')"
t7_extract="${TEST_ROOT}/t7-extract"
mkdir -p "$t7_extract"
tar -xf "$t7_bundle" -C "$t7_extract"
assert_file_exists "${t7_extract}/databases/hook.dump.gz"
assert_valid_images_tsv "${t7_extract}/meta/images.tsv"
assert_contains "$(cat "${t7_extract}/meta/images.tsv")" $'reg\tlocalhost:5000/team/app:1.2\tdigest\tlocalhost:5000/team/app@sha256:4444444444444444444444444444444444444444444444444444444444444444\t-\t-' "registry :5000 digest pin accepted"
assert_valid_checksums "$t7_extract"
pass "command hook argv fidelity and registry :5000 digest pin"

# -----------------------------------------------------------------------------
# Test 7b: db_cmd_dump and db_cmd_restore placed before db_cmd_meta
# -----------------------------------------------------------------------------
t7b_home="${TEST_ROOT}/t7b-home"
t7b_bin="${TEST_ROOT}/t7b-bin"
t7b_state="${TEST_ROOT}/t7b-state"
setup_base_home "$t7b_home"
create_mocks "$t7b_bin" "$t7b_state"
cat > "${t7b_home}/.config/stack/backup.spec" <<'EOF'
# managed-by: makeshack
schema	1
remote	backups
include_rclone_conf	true
service	reg	reg-c	localhost:5000/team/app:1.2
db_cmd_dump	hook	/bin/dump
db_cmd_restore	hook	/bin/restore
db_cmd_meta	hook	reg-c	10
EOF

HOME="$t7b_home" PATH="${t7b_bin}:${PATH}" MOCK_STATE_DIR="$t7b_state" "$BACKUP_SCRIPT" >/dev/null
t7b_bundle="$(find "${t7b_state}/remote/backups/test-bucket/backups" -type f -name 'stack-*.tar.age')"
pass "db_cmd_dump/db_cmd_restore before db_cmd_meta accepted by stack-backup.sh"

# -----------------------------------------------------------------------------
# Test 8: Failure dumps last 25 lines of stack-backup.log
# -----------------------------------------------------------------------------
t8_home="${TEST_ROOT}/t8-home"
t8_bin="${TEST_ROOT}/t8-bin"
t8_state="${TEST_ROOT}/t8-state"
setup_base_home "$t8_home"
create_mocks "$t8_bin" "$t8_state"
cp -- "${REPO_ROOT}/tests/fixtures/backup_static_site/stack/backup.spec" "${t8_home}/.config/stack/backup.spec"
mkdir -p "${t8_home}/.config/stack/site"
printf '<h1>Hello</h1>\n' > "${t8_home}/.config/stack/site/index.html"
for u in caddy.container caddydata.volume web.network; do
  printf '# unit %s\n' "$u" > "${t8_home}/.config/containers/systemd/${u}"
done

if t8_out="$(HOME="$t8_home" PATH="${t8_bin}:${PATH}" MOCK_STATE_DIR="$t8_state" MOCK_FAIL_VOLUME_EXPORT=1 "$BACKUP_SCRIPT" 2>&1)"; then
  fail "expected failure when volume export fails"
fi
assert_contains "$t8_out" "simulated volume export failure" "failure tail dumped to stderr"
pass "failure dumps stack-backup.log tail"

# -----------------------------------------------------------------------------
# Test 9: Non-0/non-3 rclone lsf failure aborts stack-backup.sh
# -----------------------------------------------------------------------------
t9_home="${TEST_ROOT}/t9-home"
t9_bin="${TEST_ROOT}/t9-bin"
t9_state="${TEST_ROOT}/t9-state"
setup_base_home "$t9_home"
create_mocks "$t9_bin" "$t9_state"
cat > "${t9_home}/.config/stack/backup.spec" <<'EOF'
# managed-by: makeshack
schema	1
remote	backups
include_rclone_conf	true
service	blog	blog	localhost/blog:local
image_local	blog	blog	localhost/blog:local	save	-
EOF

if t9_out="$(HOME="$t9_home" PATH="${t9_bin}:${PATH}" MOCK_STATE_DIR="$t9_state" MOCK_RCLONE_LSF_EXIT=5 "$BACKUP_SCRIPT" 2>&1)"; then
  fail "expected failure when rclone lsf exits 5"
fi
assert_contains "$t9_out" "rclone lsf failed (exit 5)" "non-0/non-3 lsf exit reported"
pass "non-0/non-3 rclone lsf failure aborts backup"

# -----------------------------------------------------------------------------
# Test 10: -v / --verbose mode on stack-backup.sh streams steps without log file
# -----------------------------------------------------------------------------
for vflag in -v --verbose; do
  t10_name="${vflag#-}"
  t10_name="${t10_name#-}"
  t10_home="${TEST_ROOT}/t10-home-${t10_name}"
  t10_bin="${TEST_ROOT}/t10-bin-${t10_name}"
  t10_state="${TEST_ROOT}/t10-state-${t10_name}"
  setup_base_home "$t10_home"
  create_mocks "$t10_bin" "$t10_state"
  cp -- "${REPO_ROOT}/tests/fixtures/backup_static_site/stack/backup.spec" "${t10_home}/.config/stack/backup.spec"
  mkdir -p "${t10_home}/.config/stack/site"
  printf '<h1>Hello</h1>\n' > "${t10_home}/.config/stack/site/index.html"
  for u in caddy.container caddydata.volume web.network; do
    printf '# unit %s\n' "$u" > "${t10_home}/.config/containers/systemd/${u}"
  done

  t10_out="$(HOME="$t10_home" PATH="${t10_bin}:${PATH}" MOCK_STATE_DIR="$t10_state" "$BACKUP_SCRIPT" "$vflag" 2>&1)"
  assert_contains "$t10_out" "==> [1/4]" "backup ${vflag} prints step 1 header"
  assert_contains "$t10_out" "==> [4/4]" "backup ${vflag} prints step 4 header"
  assert_file_missing "${t10_home}/.cache/stack/stack-backup.log" "backup ${vflag} skips log file"
done
pass "-v and --verbose mode stream steps without creating stack-backup.log"

# -----------------------------------------------------------------------------
# Test 11: A Quadlet declared in backup.spec but missing on disk aborts early
# -----------------------------------------------------------------------------
t11_home="${TEST_ROOT}/t11-home"
t11_bin="${TEST_ROOT}/t11-bin"
t11_state="${TEST_ROOT}/t11-state"
setup_base_home "$t11_home"
create_mocks "$t11_bin" "$t11_state"
printf 'schema\t1\nremote\tbackups\nservice\tapp\tapp\talpine:3\nunit\tapp.container\n' \
  > "${t11_home}/.config/stack/backup.spec"

if t11_out="$(HOME="$t11_home" PATH="${t11_bin}:${PATH}" MOCK_STATE_DIR="$t11_state" "$BACKUP_SCRIPT" 2>&1)"; then
  fail "expected backup to fail when a declared Quadlet is missing"
fi
assert_contains "$t11_out" "Missing Quadlet declared in backup.spec: ${t11_home}/.config/containers/systemd/app.container" "missing Quadlet reported"
assert_file_missing "${t11_state}/uploads.log" "missing Quadlet must not upload a backup"
pass "missing declared Quadlet aborts backup before any upload"

# -----------------------------------------------------------------------------
# Test 12: Quadlet drop-ins for declared units are backed up, others are not
# -----------------------------------------------------------------------------
t12_home="${TEST_ROOT}/t12-home"
t12_bin="${TEST_ROOT}/t12-bin"
t12_state="${TEST_ROOT}/t12-state"
t12_q="${t12_home}/.config/containers/systemd"
setup_base_home "$t12_home"
create_mocks "$t12_bin" "$t12_state"
printf 'schema\t1\nremote\tbackups\nservice\tweb-app\tweb-app\talpine:3\nunit\tweb-app.container\nunit\tweb.network\n' \
  > "${t12_home}/.config/stack/backup.spec"
mkdir -p "$t12_q"/{web-app.container.d,web-.container.d,container.d,network.d,other.container.d}
printf '[Container]\n' > "${t12_q}/web-app.container"
printf '[Network]\n' > "${t12_q}/web.network"
for d in web-app.container.d web-.container.d container.d network.d other.container.d; do
  printf '# %s\n' "$d" > "${t12_q}/${d}/10 same.conf"
done
chmod 640 "${t12_q}/web-app.container.d/10 same.conf"
printf 'x\n' > "${t12_q}/web-app.container.d/notes.txt"
printf '# linked\n' > "${TEST_ROOT}/t12-linked"
ln -s "${TEST_ROOT}/t12-linked" "${t12_q}/web-app.container.d/20-link.conf"
ln -s /dev/null "${t12_q}/web-app.container.d/30-mask.conf"
ln -s /nonexistent "${t12_q}/web-app.container.d/40-broken.conf"
ln -s /dev/zero "${t12_q}/web-app.container.d/50-device.conf"

t12_out="$(HOME="$t12_home" PATH="${t12_bin}:${PATH}" MOCK_STATE_DIR="$t12_state" "$BACKUP_SCRIPT" 2>&1)" \
  || fail "backup with drop-ins failed: ${t12_out}"
assert_contains "$t12_out" "broken symlink and is not in this backup: ${t12_q}/web-app.container.d/40-broken.conf" "broken drop-in reported"
t12_bundle="$(find "${t12_state}/remote/backups/test-bucket/backups" -type f -name 'stack-*.tar.age')"
t12_extract="${TEST_ROOT}/t12-extract"
mkdir -p "$t12_extract"
tar -xf "$t12_bundle" -C "$t12_extract"
t12_want="container.d/10 same.conf
network.d/10 same.conf
web-.container.d/10 same.conf
web-app.container
web-app.container.d/10 same.conf
web-app.container.d/20-link.conf
web-app.container.d/30-mask.conf
web.network"
assert_eq "$t12_want" "$(cd "${t12_extract}/files/quadlets" && find . -type f -printf '%P\n' | LC_ALL=C sort)" "archived Quadlets and drop-ins"
assert_eq "# linked" "$(cat "${t12_extract}/files/quadlets/web-app.container.d/20-link.conf")" "linked drop-in content saved"
assert_eq "0" "$(stat -c '%s' "${t12_extract}/files/quadlets/web-app.container.d/30-mask.conf")" "masked drop-in saved as empty"
assert_valid_checksums "$t12_extract"
pass "Quadlet drop-ins for declared units are backed up"

# -----------------------------------------------------------------------------
# Test 13: a database missing from backup.spec stops the backup by name
# -----------------------------------------------------------------------------
# t13_run <expected exit code>: back up the app_db home again with fresh state
t13_run() {
  local expect="$1" rc=0
  rm -rf -- "${TEST_ROOT}/t13-state"
  create_mocks "${TEST_ROOT}/t13-bin" "${TEST_ROOT}/t13-state"
  t13_out="$(HOME="$t5_home" PATH="${TEST_ROOT}/t13-bin:${PATH}" MOCK_STATE_DIR="${TEST_ROOT}/t13-state" \
    "${T13_SCRIPT:-$BACKUP_SCRIPT}" 2>&1)" || rc=$?
  assert_eq "$expect" "$rc" "backup exit code: ${t13_out}"
}
# t13_unpack <dir>: extract the archive of the last t13_run
t13_unpack() {
  mkdir -p "$1"
  tar -xf "$(find "${TEST_ROOT}/t13-state/remote" -type f -name 'stack-*.tar.age')" -C "$1"
}

MOCK_PG_DATABASES="api_prod app_cache app_queue postgres" t13_run 1
assert_contains "$t13_out" "'app_cache' 'app_queue'" "undeclared databases named"
assert_not_contains_file "${TEST_ROOT}/t13-state/podman.log" "pg_dump " "refused before any dump"
assert_file_missing "${TEST_ROOT}/t13-state/uploads.log" "nothing uploaded without the undeclared databases"
MOCK_PG_DATABASES="api_prod postgres" t13_run 0
MOCK_PG_DATABASES="api_prod postgres" MOCK_PG_POSTGRES_TABLES=2 t13_run 1
assert_contains "$t13_out" "'postgres'" "default database refused once it has tables"
pass "undeclared Postgres databases stop the backup"

# -----------------------------------------------------------------------------
# Test 14: roles, volume owner and stack-restore.sh are in the archive
# -----------------------------------------------------------------------------
MOCK_VOLUME_OWNER="1000:1001 2750" t13_run 0
t14_extract="${TEST_ROOT}/t14-extract"
t13_unpack "$t14_extract"
assert_file_exists "${t14_extract}/databases/main.roles.gz"
t14_roles="$(gunzip -c "${t14_extract}/databases/main.roles.gz")"
assert_contains "$t14_roles" "CREATE ROLE web;" "roles saved"
assert_contains "$t14_roles" "ALTER DATABASE api_prod OWNER TO web;" "database owner saved"
assert_not_contains_file "${t5_home}/.cache/stack/stack-backup.log" "SCRAM-MOCK-HASH" "password hash leaked to log"
assert_eq "1000:1001 2750" "$(cat "${t14_extract}/volumes/caddydata.owner")" "volume owner and mode saved"
cmp -- "${REPO_ROOT}/scripts/stack-restore.sh" "${t14_extract}/bin/stack-restore.sh" || fail "archive must hold stack-restore.sh"
assert_valid_checksums "$t14_extract"

MOCK_PG_SUPERUSER=f t13_run 0
assert_contains "$t13_out" "is not a superuser" "missing role passwords reported"
assert_contains "$(cat "${TEST_ROOT}/t13-state/podman.log")" "[--no-role-passwords]" "roles dumped without passwords"
mkdir -p "${TEST_ROOT}/t14-alone"
cp -- "$BACKUP_SCRIPT" "${TEST_ROOT}/t14-alone/"
T13_SCRIPT="${TEST_ROOT}/t14-alone/stack-backup.sh" t13_run 0
assert_contains "$t13_out" "no copy of stack-restore.sh" "missing restore script reported"
pass "roles, volume owner and stack-restore.sh are saved"

# -----------------------------------------------------------------------------
# Test 15: files that change while they are saved give a warning, and other tar
# errors still stop the backup. The owners of files in backup paths are saved.
# -----------------------------------------------------------------------------
t15_home="${TEST_ROOT}/t15-home"
setup_base_home "$t15_home"
mkdir -p "${t15_home}/data" "${TEST_ROOT}/t15-tar"
printf 'data\n' | tee "${t15_home}/data/f" > "${t15_home}/one"
{
  printf '# managed-by: makeshack\nschema\t1\nremote\tbackups\ninclude_rclone_conf\ttrue\n'
  printf 'path\t%%h/data\npath\t%%h/one\n'
} > "${t15_home}/.config/stack/backup.spec"
# Real tar, with another exit code for the archives of backup paths
cat > "${TEST_ROOT}/t15-tar/tar" <<EOF2
#!/usr/bin/env bash
"$(command -v tar)" "\$@" || exit \$?
if [[ "\$*" == */files/paths/* ]]; then exit "\${MOCK_TAR_EXIT:-0}"; fi
EOF2
chmod +x "${TEST_ROOT}/t15-tar/tar"
# t15_run <expected exit code>: back up with fresh mocks, and extract the archive
t15_run() {
  local rc=0 archive
  rm -rf -- "${TEST_ROOT}/t15-state" "${TEST_ROOT}/t15-extract"
  create_mocks "${TEST_ROOT}/t15-bin" "${TEST_ROOT}/t15-state"
  t15_out="$(HOME="$t15_home" PATH="${TEST_ROOT}/t15-tar:${TEST_ROOT}/t15-bin:${PATH}" MOCK_STATE_DIR="${TEST_ROOT}/t15-state" \
    "$BACKUP_SCRIPT" 2>&1)" || rc=$?
  assert_eq "$1" "$rc" "backup exit code: ${t15_out}"
  archive="$(find "${TEST_ROOT}/t15-state/remote" -name 'stack-*.tar.age')"
  if [[ -n "$archive" ]]; then
    mkdir "${TEST_ROOT}/t15-extract"
    tar -xf "$archive" -C "${TEST_ROOT}/t15-extract"
  fi
}
MOCK_TAR_EXIT=1 t15_run 0
for t15_path in data one; do
  assert_contains "$t15_out" "Files changed while they were being saved, so their copies in this backup may be damaged: ${t15_home}/${t15_path}." "changed files reported"
done
assert_eq "data" "$(tar -xzOf "${TEST_ROOT}/t15-extract/files/paths/000.tar.gz" ./f)" "changed files are still saved"
MOCK_TAR_EXIT=2 t15_run 2
assert_file_missing "${TEST_ROOT}/t15-extract" "nothing may be uploaded after a tar error"
pass "changed files give a warning, and tar errors stop the backup"

t15_run 0
assert_not_contains_file "${t15_home}/.cache/stack/stack-backup.log" "WARN" "no warning without changes"
if (( EUID != 0 )); then
  for t15_path in 000 001; do
    assert_file_exists "${TEST_ROOT}/t15-extract/files/paths/${t15_path}.owners"
  done
  assert_contains "$(cat "${TEST_ROOT}/t15-state/podman.log")" "[unshare] [tar] [--numeric-owner]" "owners saved as containers see them"
fi
assert_valid_checksums "${TEST_ROOT}/t15-extract"
MOCK_FOREIGN_OWNER=1 t15_run 0
assert_file_missing "${TEST_ROOT}/t15-extract/files/paths/000.owners" "files of other host users are saved without owners"
assert_not_contains_file "${TEST_ROOT}/t15-state/podman.log" "[tar]" "files of other host users are saved by this user"
pass "owners in backup paths saved, unless other host users own files there"

printf '\nAll %d backup test(s) passed.\n' "$PASS_COUNT"

# =============================================================================
# stack-restore.sh mock-binary roundtrip & security tests
# =============================================================================

RESTORE_PASS_COUNT=0
rpass() {
  printf 'PASS: %s\n' "$*"
  RESTORE_PASS_COUNT=$((RESTORE_PASS_COUNT + 1))
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    fail "${msg}: did not expect output to contain '${needle}'"
  fi
}

# Build mock bin dir for stack-restore.sh in $1 with state dir $2
create_restore_mocks() {
  local bin_dir="$1"
  local state_dir="$2"
  mkdir -p "$bin_dir" "$state_dir/remote"

  cat > "${bin_dir}/podman" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
{
  printf 'CALL:'
  for arg in "$@"; do
    printf ' [%s]' "$arg"
  done
  printf '\n'
} >> "${state}/podman.log"

{
  printf 'podman'
  for arg in "$@"; do
    printf ' %s' "$arg"
  done
  printf '\n'
} >> "${state}/events.log"

case "${1:-}" in
  --version)
    printf 'podman version 5.4.0\n'
    ;;
  pull)
    printf 'Pulled %s\n' "${2:-}"
    ;;
  tag)
    printf 'Tagged %s -> %s\n' "${2:-}" "${3:-}"
    ;;
  load)
    # podman load -i <tar>
    if [[ "${2:-}" != "-i" || ! -f "${3:-}" ]]; then
      printf 'unexpected podman load args: %s\n' "$*" >&2
      exit 2
    fi
    printf 'Loaded image: %s\n' "$3"
    ;;
  volume)
    if [[ "${2:-}" == "import" ]]; then
      vol="${3:-}"
      cat > "${state}/imported-${vol}.tar"
      printf '%s\n' "$vol" >> "${state}/imported_volumes.log"
    elif [[ "${2:-}" == "exists" ]]; then
      [[ "${3:-}" != broken ]] || exit 125
      [[ "${MOCK_EXISTING_VOLUME:-}" == "${3:-}" ]] || exit 1
    elif [[ "${2:-}" == "rm" && $# == 3 ]]; then
      printf 'Removed %s\n' "$3"
    elif [[ "${2:-}" == "inspect" && "${4:-}" == *CreatedAt* ]]; then
      printf 'created %s\n' "${MOCK_VOLUME_CREATED:-1}"
    elif [[ "${2:-}" == "inspect" ]]; then
      printf '%s\n' "${MOCK_VOLUME_DIR:-/mock/volumes/${5:-}/_data}"
    else
      exit 2
    fi
    ;;
  inspect)
    # Support backup format ({{.Image}}) and restore format ({{.State.Status}} ...)
    fmt="${3:-}"
    ctr="${4:-}"
    if [[ "$fmt" == *".State.Status"* ]]; then
      if [[ "${MOCK_UNHEALTHY_CONTAINER:-}" == "$ctr" ]]; then
        printf 'running unhealthy\n'
      else
        printf 'running healthy\n'
      fi
    elif [[ "$fmt" == *".Mounts"* ]]; then
      printf '%b' "${MOCK_MOUNTS-volume:appdata\\n}"
    else
      printf 'sha256-img-%s\n' "$ctr"
    fi
    ;;
  image)
    img_id="${5:-}"
    case "$img_id" in
      sha256-img-caddy)
        printf 'docker.io/library/caddy@sha256:1111111111111111111111111111111111111111111111111111111111111111\n'
        ;;
      sha256-img-api)
        printf 'ghcr.io/example/api@sha256:2222222222222222222222222222222222222222222222222222222222222222\n'
        ;;
      sha256-img-db|sha256-img-pg-primary)
        printf 'docker.io/library/postgres@sha256:3333333333333333333333333333333333333333333333333333333333333333\n'
        ;;
      *)
        ;;
    esac
    ;;
  ps)
    # podman ps -a --filter volume=<name> --format '{{.Names}}'
    printf '%b' "${MOCK_VOLUME_USERS:-}"
    ;;
  unshare)
    shift
    # Mock mount points do not exist, and only root can change an owner
    if [[ "$1" != chown && "$1" != chmod ]]; then
      "$@"
    fi
    ;;
  exec)
    if [[ "${2:-}" == "-i" ]]; then
      # podman exec -i <container> <cmd...>
      ctr="${3:-}"
      for arg in "$@"; do
        printf '%s\0' "$arg"
      done > "${state}/last_exec_i_argv.nul"
      cat > "${state}/last_exec_i_stdin.bin"
      printf -- '--- %s\n' "$*" >> "${state}/exec_i_all.log"
      cat -- "${state}/last_exec_i_stdin.bin" >> "${state}/exec_i_all.log"
      printf 'exec-i:%s:%s\n' "$ctr" "${4:-}" >> "${state}/exec_calls.log"
    else
      ctr="${2:-}"
      for arg in "$@"; do
        printf '%s\0' "$arg"
      done > "${state}/last_exec_argv.nul"
      printf 'exec:%s:%s\n' "$ctr" "${3:-}" >> "${state}/exec_calls.log"
      if [[ "${MOCK_FAIL_PG_READY:-0}" == "1" && "${3:-}" == "pg_isready" ]]; then
        printf 'pg_isready: simulated timeout\n' >&2
        exit 1
      fi
      # A database the image did not create: connecting works after createdb
      if [[ -n "${MOCK_PG_MISSING_DB:-}" && "${!#}" == "$MOCK_PG_MISSING_DB" && "${3:-}" == sh ]]; then
        if [[ "$*" == *createdb* ]]; then
          touch "${state}/created-db"
        elif [[ ! -f "${state}/created-db" ]]; then
          exit 2
        fi
      elif [[ "$*" == *createdb* ]]; then
        exit 1
      fi
      if [[ "${MOCK_FAIL_CMD_READY:-0}" == "1" && "${3:-}" == "/bin/check" ]]; then
        printf 'ready_cmd: simulated timeout\n' >&2
        exit 1
      fi
    fi
    ;;
  *)
    printf 'unexpected podman subcommand: %s\n' "$*" >&2
    exit 2
    ;;
esac
EOF
  chmod +x "${bin_dir}/podman"

  cat > "${bin_dir}/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
{
  printf 'systemctl'
  for arg in "$@"; do
    printf ' %s' "$arg"
  done
  printf '\n'
} >> "${state}/events.log"
{
  printf 'CALL:'
  for arg in "$@"; do
    printf ' [%s]' "$arg"
  done
  printf '\n'
} >> "${state}/systemctl.log"
if [[ "$*" == "--user show --property=ActiveState --value "* ]]; then
  # A unit that does not exist is inactive too
  if [[ " ${MOCK_ACTIVE_UNITS:-} " == *" $5 "* ]]; then printf 'active\n'; else printf 'inactive\n'; fi
fi
if [[ "${2:-}" == restart && -n "${MOCK_FAIL_UNIT:-}" && " $* " == *" ${MOCK_FAIL_UNIT} "* ]]; then
  printf 'Job for %s failed\n' "$MOCK_FAIL_UNIT" >&2
  exit 1
fi
EOF
  chmod +x "${bin_dir}/systemctl"

  cat > "${bin_dir}/age" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
{
  printf 'CALL:'
  for arg in "$@"; do
    printf ' [%s]' "$arg"
  done
  printf '\n'
} >> "${state}/age.log"

if [[ "${1:-}" == "-R" ]]; then
  shift 2
  if [[ $# -eq 1 ]]; then
    cat -- "$1"
  else
    cat
  fi
elif [[ "${1:-}" == "-d" && "${2:-}" == "-i" ]]; then
  cat -- "$4"
else
  printf 'unexpected age args: %s\n' "$*" >&2
  exit 2
fi
EOF
  chmod +x "${bin_dir}/age"

  cat > "${bin_dir}/rclone" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
{
  printf 'CALL:'
  for arg in "$@"; do
    printf ' [%s]' "$arg"
  done
  printf '\n'
} >> "${state}/rclone.log"

if [[ "${1:-}" != "--config" ]]; then
  printf 'missing --config in rclone call: %s\n' "$*" >&2
  exit 2
fi
shift 2
cmd="${1:-}"
shift

case "$cmd" in
  copyto)
    src="$1"
    dest="$2"
    if [[ "$src" == *:* ]]; then
      remote="${src%%:*}"
      rel="${src#*:}"
      cp -- "${state}/remote/${remote}/${rel}" "$dest"
    else
      printf 'unexpected copyto in restore mock: %s -> %s\n' "$src" "$dest" >&2
      exit 2
    fi
    ;;
  *)
    printf 'unexpected rclone command in restore mock (only copyto allowed): %s\n' "$cmd" >&2
    exit 2
    ;;
esac
EOF
  chmod +x "${bin_dir}/rclone"

  cat > "${bin_dir}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
{
  printf 'curl'
  for arg in "$@"; do
    printf ' %s' "$arg"
  done
  printf '\n'
} >> "${state}/events.log"
{
  printf 'CALL:'
  for arg in "$@"; do
    printf ' [%s]' "$arg"
  done
  printf '\n'
} >> "${state}/curl.log"
printf '%s' "${MOCK_CURL_STATUS:-200}"
EOF
  chmod +x "${bin_dir}/curl"
}

# Recompute meta/checksums.sha256 for an extracted archive dir
rebuild_checksums() {
  local dir="$1"
  local -a sum_files=()
  local d f
  for d in databases volumes files bin; do
    if [[ -d "${dir}/${d}" ]]; then
      while IFS= read -r -d '' f; do
        sum_files+=("${f#./}")
      done < <(cd "$dir" && find "$d" -type f -print0)
    fi
  done
  sum_files+=("meta/images.tsv" "meta/paths.tsv")
  (
    cd "$dir"
    LC_ALL=C sha256sum "${sum_files[@]}" | LC_ALL=C sort
  ) > "${dir}/meta/checksums.sha256"
}

# Create a minimal valid ustar tar.gz containing a single synthetic entry (no root needed)
create_tar_with_ustar_entry() {
  local out_gz="$1"
  local entry_name="$2"
  local typeflag="$3"
  local link_target="${4:-}"
  local out_tar="${out_gz%.gz}"
  awk -v name="$entry_name" -v tf="$typeflag" -v link="$link_target" 'BEGIN {
    for (i = 0; i < 512; i++) b[i] = 0
    for (i = 0; i < length(name); i++) b[i] = ord_byte(substr(name, i + 1, 1))
    put_str(100, "0000600")
    put_str(108, "0000000")
    put_str(116, "0000000")
    put_str(124, "00000000000")
    put_str(136, "00000000000")
    for (i = 148; i < 156; i++) b[i] = 32
    b[156] = ord_byte(tf)
    for (i = 0; i < length(link); i++) b[157 + i] = ord_byte(substr(link, i + 1, 1))
    put_str(257, "ustar")
    put_str(263, "00")
    if (tf == "3" || tf == "4") {
      put_str(329, "0000001")
      put_str(337, "0000003")
    }
    sum = 0
    for (i = 0; i < 512; i++) sum += b[i]
    csum = sprintf("%06o", sum)
    put_str(148, csum)
    b[154] = 0
    b[155] = 32
    for (i = 0; i < 512; i++) printf "%c", b[i]
    for (i = 0; i < 1024; i++) printf "%c", 0
  }
  function put_str(off, s,    j) {
    for (j = 1; j <= length(s); j++) b[off + j - 1] = ord_byte(substr(s, j, 1))
  }
  function ord_byte(ch,    tbl, idx) {
    tbl = " !\"#$%&'\''()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"
    idx = index(tbl, ch)
    if (idx > 0) return idx + 31
    return 0
  }' > "$out_tar"
  gzip -f "$out_tar"
}

# Create a minimal valid tar containing a single char device entry (no root needed)
create_tar_with_char_device() {
  create_tar_with_ustar_entry "$1" "$2" "3"
}

# Helper to find line number of first occurrence of pattern in file
line_of() {
  local file="$1"
  local pat="$2"
  grep -nF "$pat" "$file" | head -n1 | cut -d: -f1
}

# -----------------------------------------------------------------------------
# Restore Test 1: static-site full roundtrip (zero rclone calls, perms kept)
# -----------------------------------------------------------------------------
chmod 644 "${t4_home}/.config/stack/site/index.html"
r1_backup_bin="${TEST_ROOT}/r1-backup-bin"
r1_backup_state="${TEST_ROOT}/r1-backup-state"
create_mocks "$r1_backup_bin" "$r1_backup_state"
HOME="$t4_home" PATH="${r1_backup_bin}:${PATH}" MOCK_STATE_DIR="$r1_backup_state" "$BACKUP_SCRIPT" >/dev/null
r1_archive="$(find "${r1_backup_state}/remote/backups/test-bucket/backups" -type f -name 'stack-*.tar.age')"

r1_home="${TEST_ROOT}/r1-home"
r1_bin="${TEST_ROOT}/r1-bin"
r1_state="${TEST_ROOT}/r1-state"
r1_key="${TEST_ROOT}/r1.key"
mkdir -p "$r1_home"
printf 'AGE-SECRET-KEY-MOCK\n' > "$r1_key"
create_restore_mocks "$r1_bin" "$r1_state"

HOME="$r1_home" PATH="${r1_bin}:${PATH}" MOCK_STATE_DIR="$r1_state" \
  "$RESTORE_SCRIPT" "$r1_archive" "$r1_key" >/dev/null

# Zero rclone calls for static-site (no OCI entries)
assert_file_missing "${r1_state}/rclone.log" "static-site restore must not call rclone"
assert_file_exists "${r1_home}/.config/containers/systemd/caddy.container"
assert_file_exists "${r1_home}/.config/stack/backup.spec"
assert_file_exists "${r1_home}/.config/stack/site/index.html"
assert_eq "644" "$(stat -c '%a' "${r1_home}/.config/stack/site/index.html")" "static asset permissions preserved"
assert_eq "600" "$(stat -c '%a' "${r1_home}/.config/stack/backup.spec")" "backup.spec mode 0600"
assert_eq "600" "$(stat -c '%a' "${r1_home}/.config/stack/backup.env")" "backup.env mode 0600"
assert_eq "600" "$(stat -c '%a' "${r1_home}/.config/stack/backup.pub")" "backup.pub mode 0600"
assert_eq "600" "$(stat -c '%a' "${r1_home}/.config/stack/rclone.conf")" "rclone.conf mode 0600"
assert_eq "700" "$(stat -c '%a' "${r1_home}/.local/bin/stack-backup.sh")" "stack-backup.sh mode 0700"
assert_eq "600" "$(stat -c '%a' "${r1_home}/.cache/stack/stack-restore.log")" "stack-restore.log mode 0600"
assert_contains "$(cat "${r1_state}/curl.log")" "[-k]" "static-site insecure=true passes -k to curl"
assert_contains "$(cat "${r1_state}/curl.log")" "[-g]" "static-site passes -g to curl to disable URL globbing"
assert_contains "$(cat "${r1_state}/systemctl.log")" "[enable] [--now] [stack-backup.timer]" "backup timer enabled"
assert_contains "$(cat "${r1_state}/imported_volumes.log")" "caddydata" "caddydata volume imported"
rpass "static-site roundtrip (zero rclone calls, permissions preserved, -k and -g passed)"

# -----------------------------------------------------------------------------
# Restore Test 2: app-db strict ordering, excluded volume, insecure=false
# -----------------------------------------------------------------------------
r2_home="${TEST_ROOT}/r2-home"
r2_bin="${TEST_ROOT}/r2-bin"
r2_state="${TEST_ROOT}/r2-state"
mkdir -p "$r2_home"
create_restore_mocks "$r2_bin" "$r2_state"

HOME="$r2_home" PATH="${r2_bin}:${PATH}" MOCK_STATE_DIR="$r2_state" \
  "$RESTORE_SCRIPT" "$t5_bundle" "$r1_key" >/dev/null

r2_ev="${r2_state}/events.log"
l_vol="$(line_of "$r2_ev" "podman volume import caddydata -")"
l_db_start="$(line_of "$r2_ev" "systemctl --user restart db.service")"
l_pg_ready="$(line_of "$r2_ev" "podman exec db pg_isready")"
l_sql_restore="$(line_of "$r2_ev" "podman exec -i db sh -c")"
l_app_start="$(line_of "$r2_ev" "systemctl --user restart api.service caddy.service")"
l_timer="$(line_of "$r2_ev" "systemctl --user enable --now stack-backup.timer")"
l_curl="$(line_of "$r2_ev" "curl ")"

[[ -n "$l_vol" && -n "$l_db_start" && -n "$l_pg_ready" && -n "$l_sql_restore" && -n "$l_app_start" && -n "$l_timer" && -n "$l_curl" ]] \
  || fail "app-db events missing expected step (check ${r2_ev})"
(( l_vol < l_db_start )) || fail "expected volume import before db start"
(( l_db_start < l_pg_ready )) || fail "expected db start before pg_isready"
(( l_pg_ready < l_sql_restore )) || fail "expected pg_isready before SQL restore"
(( l_sql_restore < l_app_start )) || fail "expected SQL restore before api/caddy start"
(( l_app_start < l_timer )) || fail "expected api/caddy start before timer enable"
(( l_timer < l_curl )) || fail "expected timer enable before healthcheck"

assert_not_contains_file "${r2_state}/imported_volumes.log" "dbdata" "excluded dbdata must not be imported"
assert_not_contains_file "${r2_state}/curl.log" "[-k]" "insecure=false must NOT pass -k to curl"
assert_contains "$(cat "${r2_state}/last_exec_i_stdin.bin")" "MOCK-DUMP:db" "SQL dump streamed to psql stdin"
assert_eq "600" "$(stat -c '%a' "${r2_home}/.config/stack/db.env")" "db.env mode 0600"
assert_not_contains_file "${r2_state}/podman.log" "SUPER_SECRET_PW_12345" "secret leaked to podman.log"
assert_not_contains_file "${r2_home}/.cache/stack/stack-restore.log" "SUPER_SECRET_PW_12345" "secret leaked to restore log"
assert_contains "$(cat "${r2_state}/podman.log")" 'printenv "$1"' "postgres restore uses POSIX printenv"
rpass "app-db roundtrip strict ordering, excluded volume, and insecure=false"

# -----------------------------------------------------------------------------
# Restore Test 3: command hook preserving spaces, $LITERAL, and "-" + OCI load
# -----------------------------------------------------------------------------
r3_src_home="${TEST_ROOT}/r3-src-home"
r3_b_bin="${TEST_ROOT}/r3-b-bin"
r3_b_state="${TEST_ROOT}/r3-b-state"
setup_base_home "$r3_src_home"
create_mocks "$r3_b_bin" "$r3_b_state"
mkdir -p "${r3_src_home}/.config/stack/images"
printf 'CUSTOM-OCI-BYTES\n' > "${r3_src_home}/.config/stack/images/web.tar"
printf '# unit\n' > "${r3_src_home}/.config/containers/systemd/web.container"
cat > "${r3_src_home}/.config/stack/backup.spec" <<'EOF'
# managed-by: makeshack
schema	1
remote	backups
include_rclone_conf	false
service	web	web-ctr	localhost/web:1.0
image_local	web	web	localhost/web:1.0	file	%h/.config/stack/images/web.tar
unit	web.container
db_cmd_meta	hook	web-ctr	10
db_cmd_dump	hook	/bin/dump
db_cmd_dump	hook	-
db_cmd_ready	hook	/bin/check
db_cmd_ready	hook	ready with spaces
db_cmd_ready	hook	$LITERAL
db_cmd_ready	hook	-
db_cmd_restore	hook	/bin/restore
db_cmd_restore	hook	restore with spaces
db_cmd_restore	hook	$LITERAL
db_cmd_restore	hook	-
EOF

LITERAL="NO_EXPAND" HOME="$r3_src_home" PATH="${r3_b_bin}:${PATH}" MOCK_STATE_DIR="$r3_b_state" "$BACKUP_SCRIPT" >/dev/null
r3_archive="$(find "${r3_b_state}/remote/backups/test-bucket/backups" -type f -name 'stack-*.tar.age')"

r3_home="${TEST_ROOT}/r3-home"
r3_bin="${TEST_ROOT}/r3-bin"
r3_state="${TEST_ROOT}/r3-state"
r3_ext_rclone="${TEST_ROOT}/r3-rclone.conf"
mkdir -p "$r3_home"
printf '[backups]\ntype = s3\n' > "$r3_ext_rclone"
create_restore_mocks "$r3_bin" "$r3_state"
cp -r "${r3_b_state}/remote/backups" "${r3_state}/remote/"

LITERAL="NO_EXPAND" HOME="$r3_home" PATH="${r3_bin}:${PATH}" MOCK_STATE_DIR="$r3_state" \
  "$RESTORE_SCRIPT" "$r3_archive" "$r1_key" "$r3_ext_rclone" >/dev/null

# Verify OCI fetched via rclone copyto and loaded
assert_contains "$(cat "${r3_state}/rclone.log")" "[copyto]" "OCI fetched via rclone copyto"
assert_contains "$(cat "${r3_state}/podman.log")" "[load] [-i]" "OCI loaded via podman load -i"
assert_file_exists "${r3_home}/.config/stack/images/web.tar" "OCI placed at configured oci_dest"

# Verify command hook ready & restore exact NUL-delimited argv
mapfile -d '' -t r3_ready_argv < "${r3_state}/last_exec_argv.nul"
assert_eq "6" "${#r3_ready_argv[@]}" "ready argv count"
assert_eq "web-ctr" "${r3_ready_argv[1]}" "ready targets container_name web-ctr"
assert_eq "ready with spaces" "${r3_ready_argv[3]}" "ready preserves spaces"
assert_eq '$LITERAL' "${r3_ready_argv[4]}" 'ready preserves $LITERAL'
assert_eq "-" "${r3_ready_argv[5]}" "ready preserves -"

mapfile -d '' -t r3_restore_argv < "${r3_state}/last_exec_i_argv.nul"
assert_eq "7" "${#r3_restore_argv[@]}" "restore argv count"
assert_eq "web-ctr" "${r3_restore_argv[2]}" "restore targets container_name web-ctr"
assert_eq "restore with spaces" "${r3_restore_argv[4]}" "restore preserves spaces"
assert_eq '$LITERAL' "${r3_restore_argv[5]}" 'restore preserves $LITERAL'
assert_eq "-" "${r3_restore_argv[6]}" "restore preserves -"
assert_contains "$(cat "${r3_state}/last_exec_i_stdin.bin")" "MOCK-DUMP:web-ctr" "command dump streamed to restore stdin"
assert_contains "$(cat "${r3_state}/systemctl.log")" "[restart] [web.service]" "systemd starts web.service not web-ctr.service"
assert_not_contains_file "${r3_state}/systemctl.log" "web-ctr.service" "must never start container_name.service"
rpass "command hook argv fidelity + OCI fetch/verify/load + explicit 3rd-arg rclone.conf"

# -----------------------------------------------------------------------------
# Restore Test 4: custom DB container_name (service_key=db, container=pg-primary)
# -----------------------------------------------------------------------------
r4_src_home="${TEST_ROOT}/r4-src-home"
r4_b_bin="${TEST_ROOT}/r4-b-bin"
r4_b_state="${TEST_ROOT}/r4-b-state"
setup_base_home "$r4_src_home"
create_mocks "$r4_b_bin" "$r4_b_state"
printf 'DB_PW=secret\n' > "${r4_src_home}/.config/stack/db.env"
printf '# unit\n' > "${r4_src_home}/.config/containers/systemd/db.container"
cat > "${r4_src_home}/.config/stack/backup.spec" <<'EOF'
# managed-by: makeshack
schema	1
remote	backups
include_rclone_conf	true
service	db	pg-primary	docker.io/library/postgres:17-alpine
env_file	%h/.config/stack/db.env
unit	db.container
db_postgres	main	pg-primary	appu	appdb	DB_PW	10
EOF

HOME="$r4_src_home" PATH="${r4_b_bin}:${PATH}" MOCK_STATE_DIR="$r4_b_state" "$BACKUP_SCRIPT" >/dev/null
r4_archive="$(find "${r4_b_state}/remote/backups/test-bucket/backups" -type f -name 'stack-*.tar.age')"

r4_home="${TEST_ROOT}/r4-home"
r4_bin="${TEST_ROOT}/r4-bin"
r4_state="${TEST_ROOT}/r4-state"
mkdir -p "$r4_home"
create_restore_mocks "$r4_bin" "$r4_state"

HOME="$r4_home" PATH="${r4_bin}:${PATH}" MOCK_STATE_DIR="$r4_state" \
  "$RESTORE_SCRIPT" "$r4_archive" "$r1_key" >/dev/null

assert_contains "$(cat "${r4_state}/systemctl.log")" "[restart] [db.service]" "starts db.service"
assert_not_contains_file "${r4_state}/systemctl.log" "pg-primary.service" "never starts pg-primary.service"
assert_contains "$(cat "${r4_state}/exec_calls.log")" "exec:pg-primary:pg_isready" "pg_isready targets pg-primary"
assert_contains "$(cat "${r4_state}/exec_calls.log")" "exec-i:pg-primary:sh" "psql restore targets pg-primary"
assert_not_contains_file "${r4_state}/exec_calls.log" "exec:db:" "must never podman exec db"
rpass "custom DB container_name maps pg-primary -> db.service"

# -----------------------------------------------------------------------------
# Restore Test 5: existing Quadlet refuses overwrite without --force, works with
# -----------------------------------------------------------------------------
r5_home="${TEST_ROOT}/r5-home"
r5_bin="${TEST_ROOT}/r5-bin"
r5_state="${TEST_ROOT}/r5-state"
mkdir -p "${r5_home}/.config/containers/systemd"
create_restore_mocks "$r5_bin" "$r5_state"
printf 'EXISTING=1\n' > "${r5_home}/.config/containers/systemd/caddy.container"

if r5_out="$(HOME="$r5_home" PATH="${r5_bin}:${PATH}" MOCK_STATE_DIR="$r5_state" "$RESTORE_SCRIPT" "$r1_archive" "$r1_key" 2>&1)"; then
  fail "expected restore to refuse overwriting existing Quadlet without --force"
fi
assert_contains "$r5_out" "--force" "overwrite error mentions --force"
assert_eq "EXISTING=1" "$(cat "${r5_home}/.config/containers/systemd/caddy.container")" "existing Quadlet left untouched"

HOME="$r5_home" PATH="${r5_bin}:${PATH}" MOCK_STATE_DIR="$r5_state" \
  "$RESTORE_SCRIPT" --force "$r1_archive" "$r1_key" >/dev/null
assert_contains "$(cat "${r5_home}/.config/containers/systemd/caddy.container")" "# unit caddy.container" "--force overwrites Quadlet"
rpass "existing Quadlet overwrite refused without --force and allowed with --force"

# -----------------------------------------------------------------------------
# Restore Test 6: failing healthcheck prints journalctl hint for failing service
# -----------------------------------------------------------------------------
r6_home="${TEST_ROOT}/r6-home"
r6_bin="${TEST_ROOT}/r6-bin"
r6_state="${TEST_ROOT}/r6-state"
mkdir -p "$r6_home"
create_restore_mocks "$r6_bin" "$r6_state"
r6_dir="${TEST_ROOT}/r6-extract"
mkdir -p "$r6_dir"
tar -xf "$r1_archive" -C "$r6_dir"
sed -i 's/\t30\tcaddy$/\t1\tcaddy/' "${r6_dir}/files/stack/backup.spec"
rebuild_checksums "$r6_dir"
r6_archive="${TEST_ROOT}/r6-hc.tar.age"
tar -cf "$r6_archive" -C "$r6_dir" .

r6_rc=0
r6_out="$(HOME="$r6_home" PATH="${r6_bin}:${PATH}" MOCK_STATE_DIR="$r6_state" MOCK_CURL_STATUS=503 MOCK_UNHEALTHY_CONTAINER=caddy "$RESTORE_SCRIPT" "$r6_archive" "$r1_key" 2>&1)" || r6_rc=$?
assert_eq "1" "$r6_rc" "failed checks after a restore exit 1"
assert_contains "$r6_out" "journalctl --user -u caddy.service -n 50 --no-pager" "journalctl hint for failing caddy.service"
assert_contains "$(cat "${r6_state}/systemctl.log")" "[enable] [--now] [stack-backup.timer]" "failed checks leave the backup timer on"
r6_log="$(cat "${r6_home}/.cache/stack/stack-restore.log")"
assert_contains "$r6_log" "WARN: Healthcheck failed: " "healthcheck failure logged"
assert_contains "$r6_log" "got 503" "healthcheck status logged"
assert_contains "$r6_log" "WARN: Container 'caddy'" "unhealthy container logged"
assert_contains "$r6_log" "with failing verification checks" "failed outcome logged"
rpass "failed healthchecks are logged, exit 1, and hint at the actual service key"

# -----------------------------------------------------------------------------
# Restore Negative Test 7: tampered checksum rejected before any $HOME write
# -----------------------------------------------------------------------------
n1_dir="${TEST_ROOT}/n1-extract"
mkdir -p "$n1_dir"
tar -xf "$r1_archive" -C "$n1_dir"
printf 'TAMPERED\n' >> "${n1_dir}/files/stack/Caddyfile"
n1_archive="${TEST_ROOT}/n1-tampered.tar.age"
tar -cf "$n1_archive" -C "$n1_dir" .

n1_home="${TEST_ROOT}/n1-home"
n1_bin="${TEST_ROOT}/n1-bin"
n1_state="${TEST_ROOT}/n1-state"
mkdir -p "$n1_home"
create_restore_mocks "$n1_bin" "$n1_state"

if n1_out="$(HOME="$n1_home" PATH="${n1_bin}:${PATH}" MOCK_STATE_DIR="$n1_state" "$RESTORE_SCRIPT" "$n1_archive" "$r1_key" 2>&1)"; then
  fail "expected tampered checksum archive to fail"
fi
assert_contains "$n1_out" "FAILED" "checksum failure reported"
assert_file_missing "${n1_home}/.config" "tampered archive must not write to ~/.config"
rpass "tampered checksum rejected before any \$HOME write"

# -----------------------------------------------------------------------------
# Restore Negative Test 8: malicious ../escape in outer .tar.age rejected
# -----------------------------------------------------------------------------
n2_stage="${TEST_ROOT}/n2-stage"
mkdir -p "${n2_stage}/sub"
printf 'evil\n' > "${n2_stage}/evil.txt"
n2_archive="${TEST_ROOT}/n2-outer-escape.tar.age"
tar -cf "$n2_archive" -P -C "${n2_stage}/sub" ../evil.txt

n2_home="${TEST_ROOT}/n2-home"
n2_bin="${TEST_ROOT}/n2-bin"
n2_state="${TEST_ROOT}/n2-state"
mkdir -p "$n2_home"
create_restore_mocks "$n2_bin" "$n2_state"

if n2_out="$(HOME="$n2_home" PATH="${n2_bin}:${PATH}" MOCK_STATE_DIR="$n2_state" "$RESTORE_SCRIPT" "$n2_archive" "$r1_key" 2>&1)"; then
  fail "expected outer ../escape archive to fail"
fi
assert_contains "$n2_out" ".." "outer ../escape error mentions .."
assert_file_missing "${n2_home}/.config" "outer ../escape must not write to ~/.config"
rpass "malicious ../escape in outer archive rejected"

# -----------------------------------------------------------------------------
# Restore Negative Test 9: malicious ../escape in inner files/paths/000.tar.gz
# -----------------------------------------------------------------------------
n3_dir="${TEST_ROOT}/n3-extract"
n3_stage="${TEST_ROOT}/n3-stage"
mkdir -p "$n3_dir" "${n3_stage}/sub"
tar -xf "$r1_archive" -C "$n3_dir"
printf 'evil\n' > "${n3_stage}/evil.txt"
tar -czf "${n3_dir}/files/paths/000.tar.gz" -P -C "${n3_stage}/sub" ../evil.txt
rebuild_checksums "$n3_dir"
n3_archive="${TEST_ROOT}/n3-inner-escape.tar.age"
tar -cf "$n3_archive" -C "$n3_dir" .

n3_home="${TEST_ROOT}/n3-home"
n3_bin="${TEST_ROOT}/n3-bin"
n3_state="${TEST_ROOT}/n3-state"
mkdir -p "$n3_home"
create_restore_mocks "$n3_bin" "$n3_state"

if n3_out="$(HOME="$n3_home" PATH="${n3_bin}:${PATH}" MOCK_STATE_DIR="$n3_state" "$RESTORE_SCRIPT" "$n3_archive" "$r1_key" 2>&1)"; then
  fail "expected inner ../escape tarball to fail"
fi
assert_contains "$n3_out" ".." "inner ../escape error mentions .."
assert_file_missing "${n3_home}/.config" "inner ../escape must not write to ~/.config"
rpass "malicious ../escape in inner files/paths/000.tar.gz rejected"

# -----------------------------------------------------------------------------
# Restore Negative Test 10: char device node in inner files/paths/000.tar.gz
# -----------------------------------------------------------------------------
n4_dir="${TEST_ROOT}/n4-extract"
mkdir -p "$n4_dir"
tar -xf "$r1_archive" -C "$n4_dir"
create_tar_with_char_device "${n4_dir}/files/paths/000.tar.gz" "baddev"
rebuild_checksums "$n4_dir"
n4_archive="${TEST_ROOT}/n4-inner-dev.tar.age"
tar -cf "$n4_archive" -C "$n4_dir" .

n4_home="${TEST_ROOT}/n4-home"
n4_bin="${TEST_ROOT}/n4-bin"
n4_state="${TEST_ROOT}/n4-state"
mkdir -p "$n4_home"
create_restore_mocks "$n4_bin" "$n4_state"

if n4_out="$(HOME="$n4_home" PATH="${n4_bin}:${PATH}" MOCK_STATE_DIR="$n4_state" "$RESTORE_SCRIPT" "$n4_archive" "$r1_key" 2>&1)"; then
  fail "expected char device node in inner tarball to fail"
fi
assert_contains "$n4_out" "special file" "device node error reported"
assert_file_missing "${n4_home}/.config" "device node archive must not write to ~/.config"
rpass "char device node in inner files/paths/000.tar.gz rejected"

# -----------------------------------------------------------------------------
# Restore Negative Test 11: unwritable absolute path outside $HOME fails clearly
# -----------------------------------------------------------------------------
if (( EUID != 0 )); then
  n5_ro="${TEST_ROOT}/n5-readonly"
  mkdir -p "$n5_ro"
  chmod 555 "$n5_ro"
  n5_dir="${TEST_ROOT}/n5-extract"
  mkdir -p "$n5_dir"
  tar -xf "$r1_archive" -C "$n5_dir"
  sed -i "s|%h/.config/stack/site|${n5_ro}/site|g" "${n5_dir}/files/stack/backup.spec" "${n5_dir}/meta/paths.tsv"
  rebuild_checksums "$n5_dir"
  n5_archive="${TEST_ROOT}/n5-ro-path.tar.age"
  tar -cf "$n5_archive" -C "$n5_dir" .

  n5_home="${TEST_ROOT}/n5-home"
  n5_bin="${TEST_ROOT}/n5-bin"
  n5_state="${TEST_ROOT}/n5-state"
  mkdir -p "$n5_home"
  create_restore_mocks "$n5_bin" "$n5_state"

  if n5_out="$(HOME="$n5_home" PATH="${n5_bin}:${PATH}" MOCK_STATE_DIR="$n5_state" "$RESTORE_SCRIPT" "$n5_archive" "$r1_key" 2>&1)"; then
    chmod 755 "$n5_ro"
    fail "expected unwritable absolute path outside \$HOME to fail"
  fi
  chmod 755 "$n5_ro"
  assert_contains "$n5_out" "${n5_ro}/site" "unwritable path error mentions exact target path"
  assert_contains "$n5_out" "not writable" "unwritable path error gives clear hint"
  assert_file_missing "${n5_home}/.config" "unwritable path must fail before writing ~/.config"
  rpass "unwritable absolute path outside \$HOME fails clearly"
else
  printf 'SKIP: unwritable path test (running as root)\n'
fi

# -----------------------------------------------------------------------------
# Restore Negative Test 12: db_postgres referencing unmapped container_name
# -----------------------------------------------------------------------------
n6_dir="${TEST_ROOT}/n6-extract"
mkdir -p "$n6_dir"
tar -xf "$r4_archive" -C "$n6_dir"
sed -i 's/db_postgres\tmain\tpg-primary/db_postgres\tmain\tghost-pg/' "${n6_dir}/files/stack/backup.spec"
rebuild_checksums "$n6_dir"
n6_archive="${TEST_ROOT}/n6-unmapped-pg.tar.age"
tar -cf "$n6_archive" -C "$n6_dir" .

n6_home="${TEST_ROOT}/n6-home"
n6_bin="${TEST_ROOT}/n6-bin"
n6_state="${TEST_ROOT}/n6-state"
mkdir -p "$n6_home"
create_restore_mocks "$n6_bin" "$n6_state"

if n6_out="$(HOME="$n6_home" PATH="${n6_bin}:${PATH}" MOCK_STATE_DIR="$n6_state" "$RESTORE_SCRIPT" "$n6_archive" "$r1_key" 2>&1)"; then
  fail "expected unmapped db_postgres container_name to fail"
fi
assert_contains "$n6_out" "ghost-pg" "error names unmapped container"
assert_contains "$n6_out" "unmapped container_name" "error explains unmapped container_name"
rpass "db_postgres unmapped container_name rejected"

# -----------------------------------------------------------------------------
# Restore Negative Test 13: db_cmd_meta referencing unmapped container_name
# -----------------------------------------------------------------------------
n7_dir="${TEST_ROOT}/n7-extract"
mkdir -p "$n7_dir"
tar -xf "$r3_archive" -C "$n7_dir"
sed -i 's/db_cmd_meta\thook\tweb-ctr/db_cmd_meta\thook\tghost-cmd/' "${n7_dir}/files/stack/backup.spec"
rebuild_checksums "$n7_dir"
n7_archive="${TEST_ROOT}/n7-unmapped-cmd.tar.age"
tar -cf "$n7_archive" -C "$n7_dir" .

n7_home="${TEST_ROOT}/n7-home"
n7_bin="${TEST_ROOT}/n7-bin"
n7_state="${TEST_ROOT}/n7-state"
mkdir -p "$n7_home"
create_restore_mocks "$n7_bin" "$n7_state"

if n7_out="$(HOME="$n7_home" PATH="${n7_bin}:${PATH}" MOCK_STATE_DIR="$n7_state" "$RESTORE_SCRIPT" "$n7_archive" "$r1_key" "$r3_ext_rclone" 2>&1)"; then
  fail "expected unmapped db_cmd_meta container_name to fail"
fi
assert_contains "$n7_out" "ghost-cmd" "error names unmapped container"
assert_contains "$n7_out" "unmapped container_name" "error explains unmapped container_name"
rpass "db_cmd_meta unmapped container_name rejected"

# -----------------------------------------------------------------------------
# Restore Negative Test 14: legacy v0.1.x manifest.txt-only archive
# -----------------------------------------------------------------------------
n8_dir="${TEST_ROOT}/n8-extract"
mkdir -p "$n8_dir"
printf 'image_key=images/old.oci.tar.age\n' > "${n8_dir}/manifest.txt"
n8_archive="${TEST_ROOT}/n8-legacy.tar.age"
tar -cf "$n8_archive" -C "$n8_dir" .

n8_home="${TEST_ROOT}/n8-home"
n8_bin="${TEST_ROOT}/n8-bin"
n8_state="${TEST_ROOT}/n8-state"
mkdir -p "$n8_home"
create_restore_mocks "$n8_bin" "$n8_state"

if n8_out="$(HOME="$n8_home" PATH="${n8_bin}:${PATH}" MOCK_STATE_DIR="$n8_state" "$RESTORE_SCRIPT" "$n8_archive" "$r1_key" 2>&1)"; then
  fail "expected legacy v0.1.x archive to fail"
fi
assert_contains "$n8_out" "v0.1.10" "legacy error mentions pinned v0.1.10 stack-restore.sh"
rpass "legacy v0.1.x archive fails with v0.1.10 guidance"

# -----------------------------------------------------------------------------
# Restore Test 15: db_cmd_dump/db_cmd_restore before db_cmd_meta + env_file chars
# -----------------------------------------------------------------------------
r15_src_home="${TEST_ROOT}/r15-src-home"
r15_b_bin="${TEST_ROOT}/r15-b-bin"
r15_b_state="${TEST_ROOT}/r15-b-state"
setup_base_home "$r15_src_home"
create_mocks "$r15_b_bin" "$r15_b_state"
printf 'SECRET=ok\n' > "${r15_src_home}/.config/stack/app@prod+1 test.env"
cat > "${r15_src_home}/.config/stack/backup.spec" <<'EOF'
# managed-by: makeshack
schema	1
remote	backups
include_rclone_conf	true
service	reg	reg-c	localhost:5000/team/app:1.2
env_file	%h/.config/stack/app@prod+1 test.env
db_cmd_dump	hook	/bin/dump
db_cmd_restore	hook	/bin/restore
db_cmd_meta	hook	reg-c	10
healthcheck	http://127.0.0.1:8080/health	false	200	3	reg
EOF
HOME="$r15_src_home" PATH="${r15_b_bin}:${PATH}" MOCK_STATE_DIR="$r15_b_state" "$BACKUP_SCRIPT" >/dev/null
r15_archive="$(find "${r15_b_state}/remote/backups/test-bucket/backups" -type f -name 'stack-*.tar.age')"

r15_home="${TEST_ROOT}/r15-home"
r15_bin="${TEST_ROOT}/r15-bin"
r15_state="${TEST_ROOT}/r15-state"
mkdir -p "$r15_home"
create_restore_mocks "$r15_bin" "$r15_state"

HOME="$r15_home" PATH="${r15_bin}:${PATH}" MOCK_STATE_DIR="$r15_state" \
  "$RESTORE_SCRIPT" "$r15_archive" "$r1_key" >/dev/null
assert_file_exists "${r15_home}/.config/stack/app@prod+1 test.env" "env_file with spaces/@/+ restored"
assert_eq "600" "$(stat -c '%a' "${r15_home}/.config/stack/app@prod+1 test.env")" "special-char env_file mode 0600"
assert_contains "$(cat "${r15_state}/curl.log")" "[--connect-timeout] [3] [--max-time] [3]" "curl timeouts clamped to timeout_secs"
rpass "db_cmd ordering, env_file spaces/@/+, and clamped curl timeouts"

# Also confirm t7b_bundle restores cleanly
r15b_home="${TEST_ROOT}/r15b-home"
r15b_bin="${TEST_ROOT}/r15b-bin"
r15b_state="${TEST_ROOT}/r15b-state"
mkdir -p "$r15b_home"
create_restore_mocks "$r15b_bin" "$r15b_state"
HOME="$r15b_home" PATH="${r15b_bin}:${PATH}" MOCK_STATE_DIR="$r15b_state" \
  "$RESTORE_SCRIPT" "$t7b_bundle" "$r1_key" >/dev/null
rpass "backup bundle with db_cmd_dump/restore before db_cmd_meta restores cleanly"

# -----------------------------------------------------------------------------
# Restore Negative Test 16: load_paths_tsv rejects backslash, leading '-', '.' and '..'
# -----------------------------------------------------------------------------
for bad_case in 'backslash:files/env/000-bad\\name.env' 'leading_dash:files/env/-bad.env' 'dot:files/env/.' 'dotdot:files/env/..'; do
  case_name="${bad_case%%:*}"
  bad_rel="${bad_case#*:}"
  n16_dir="${TEST_ROOT}/n16-${case_name}"
  mkdir -p "${n16_dir}/files/env"
  tar -xf "$r1_archive" -C "$n16_dir"
  printf 'X=1\n' > "${n16_dir}/files/env/placeholder.env"
  printf '%s\tfile\t%%h/.config/stack/x.env\n' "$bad_rel" >> "${n16_dir}/meta/paths.tsv"
  rebuild_checksums "$n16_dir"
  n16_archive="${TEST_ROOT}/n16-${case_name}.tar.age"
  tar -cf "$n16_archive" -C "$n16_dir" .

  n16_home="${TEST_ROOT}/n16-home-${case_name}"
  n16_bin="${TEST_ROOT}/n16-bin-${case_name}"
  n16_state="${TEST_ROOT}/n16-state-${case_name}"
  mkdir -p "$n16_home"
  create_restore_mocks "$n16_bin" "$n16_state"
  if HOME="$n16_home" PATH="${n16_bin}:${PATH}" MOCK_STATE_DIR="$n16_state" "$RESTORE_SCRIPT" "$n16_archive" "$r1_key" >/dev/null 2>&1; then
    fail "expected load_paths_tsv to reject ${case_name}"
  fi
done
rpass "load_paths_tsv rejects backslash, leading '-', '.' and '..' in files/env/*"

# -----------------------------------------------------------------------------
# Restore Test 17: dir symlink refused without --force, unlinked with --force
# -----------------------------------------------------------------------------
r17_home="${TEST_ROOT}/r17-home"
r17_bin="${TEST_ROOT}/r17-bin"
r17_state="${TEST_ROOT}/r17-state"
r17_decoy="${TEST_ROOT}/r17-decoy"
mkdir -p "${r17_home}/.config/stack" "$r17_decoy"
printf 'KEEP-ME\n' > "${r17_decoy}/index.html"
ln -s "$r17_decoy" "${r17_home}/.config/stack/site"
create_restore_mocks "$r17_bin" "$r17_state"

if r17_out="$(HOME="$r17_home" PATH="${r17_bin}:${PATH}" MOCK_STATE_DIR="$r17_state" "$RESTORE_SCRIPT" "$r1_archive" "$r1_key" 2>&1)"; then
  fail "expected dir symlink restore to fail without --force"
fi
assert_contains "$r17_out" "symlink" "dir symlink refusal mentions symlink"
assert_eq "KEEP-ME" "$(cat "${r17_decoy}/index.html")" "decoy dir untouched without --force"

HOME="$r17_home" PATH="${r17_bin}:${PATH}" MOCK_STATE_DIR="$r17_state" \
  "$RESTORE_SCRIPT" --force "$r1_archive" "$r1_key" >/dev/null
[[ ! -L "${r17_home}/.config/stack/site" && -d "${r17_home}/.config/stack/site" ]] \
  || fail "expected --force to replace dir symlink with a real directory"
assert_eq "KEEP-ME" "$(cat "${r17_decoy}/index.html")" "decoy dir untouched after --force"
assert_contains "$(cat "${r17_home}/.config/stack/site/index.html")" "Hello" "restored index.html written to real dir"
rpass "dir symlink refused without --force and replaced cleanly with --force"

# -----------------------------------------------------------------------------
# Restore Test 18: --force replaces file symlinks without writing through
# -----------------------------------------------------------------------------
r18_home="${TEST_ROOT}/r18-home"
r18_bin="${TEST_ROOT}/r18-bin"
r18_state="${TEST_ROOT}/r18-state"
r18_decoy="${TEST_ROOT}/r18-file-decoy"
mkdir -p \
  "${r18_home}/.config/containers/systemd" \
  "${r18_home}/.config/stack" \
  "${r18_home}/.config/systemd/user" \
  "${r18_home}/.local/bin"
printf 'UNTOUCHED\n' > "$r18_decoy"
ln -s "$r18_decoy" "${r18_home}/.config/containers/systemd/caddy.container"
ln -s "$r18_decoy" "${r18_home}/.config/stack/Caddyfile"
ln -s "$r18_decoy" "${r18_home}/.config/systemd/user/stack-backup.service"
ln -s "$r18_decoy" "${r18_home}/.local/bin/stack-backup.sh"
create_restore_mocks "$r18_bin" "$r18_state"

HOME="$r18_home" PATH="${r18_bin}:${PATH}" MOCK_STATE_DIR="$r18_state" \
  "$RESTORE_SCRIPT" --force "$r1_archive" "$r1_key" >/dev/null
for p in \
  "${r18_home}/.config/containers/systemd/caddy.container" \
  "${r18_home}/.config/stack/Caddyfile" \
  "${r18_home}/.config/systemd/user/stack-backup.service" \
  "${r18_home}/.local/bin/stack-backup.sh"; do
  [[ ! -L "$p" && -f "$p" ]] || fail "expected --force to replace symlink with regular file: ${p}"
done
assert_eq "UNTOUCHED" "$(cat "$r18_decoy")" "decoy file untouched across all cp --remove-destination sites"

# Also check files/env/* symlink replacement
r18e_home="${TEST_ROOT}/r18e-home"
r18e_bin="${TEST_ROOT}/r18e-bin"
r18e_state="${TEST_ROOT}/r18e-state"
r18e_decoy="${TEST_ROOT}/r18e-env-decoy"
mkdir -p "${r18e_home}/.config/stack"
printf 'UNTOUCHED-ENV\n' > "$r18e_decoy"
ln -s "$r18e_decoy" "${r18e_home}/.config/stack/db.env"
create_restore_mocks "$r18e_bin" "$r18e_state"
HOME="$r18e_home" PATH="${r18e_bin}:${PATH}" MOCK_STATE_DIR="$r18e_state" \
  "$RESTORE_SCRIPT" --force "$t5_bundle" "$r1_key" >/dev/null
[[ ! -L "${r18e_home}/.config/stack/db.env" && -f "${r18e_home}/.config/stack/db.env" ]] \
  || fail "expected --force to replace env_file symlink"
assert_eq "UNTOUCHED-ENV" "$(cat "$r18e_decoy")" "env decoy file untouched"
rpass "--force replaces symlinks at all 5 copy sites without writing through"

# -----------------------------------------------------------------------------
# Restore Negative Test 19: custom oci_dest overwrite refused without --force
# -----------------------------------------------------------------------------
r19_home="${TEST_ROOT}/r19-home"
r19_bin="${TEST_ROOT}/r19-bin"
r19_state="${TEST_ROOT}/r19-state"
mkdir -p "${r19_home}/.config/stack/images"
printf 'EXISTING-OCI\n' > "${r19_home}/.config/stack/images/web.tar"
create_restore_mocks "$r19_bin" "$r19_state"
cp -r "${r3_b_state}/remote/backups" "${r19_state}/remote/"

if r19_out="$(HOME="$r19_home" PATH="${r19_bin}:${PATH}" MOCK_STATE_DIR="$r19_state" "$RESTORE_SCRIPT" "$r3_archive" "$r1_key" "$r3_ext_rclone" 2>&1)"; then
  fail "expected existing custom oci_dest to be refused without --force"
fi
assert_contains "$r19_out" "web.tar" "oci_dest refusal names target file"
assert_eq "EXISTING-OCI" "$(cat "${r19_home}/.config/stack/images/web.tar")" "existing oci_dest left untouched"
rpass "existing custom oci_dest refused without --force"

# -----------------------------------------------------------------------------
# Restore Negative Test 20: non-http(s) healthcheck URL rejected
# -----------------------------------------------------------------------------
n20_dir="${TEST_ROOT}/n20-extract"
mkdir -p "$n20_dir"
tar -xf "$r1_archive" -C "$n20_dir"
sed -i 's|https://localhost:8443/|file:///etc/passwd|' "${n20_dir}/files/stack/backup.spec"
rebuild_checksums "$n20_dir"
n20_archive="${TEST_ROOT}/n20-bad-hc.tar.age"
tar -cf "$n20_archive" -C "$n20_dir" .

n20_home="${TEST_ROOT}/n20-home"
n20_bin="${TEST_ROOT}/n20-bin"
n20_state="${TEST_ROOT}/n20-state"
mkdir -p "$n20_home"
create_restore_mocks "$n20_bin" "$n20_state"
if n20_out="$(HOME="$n20_home" PATH="${n20_bin}:${PATH}" MOCK_STATE_DIR="$n20_state" "$RESTORE_SCRIPT" "$n20_archive" "$r1_key" 2>&1)"; then
  fail "expected non-http(s) healthcheck url to fail"
fi
assert_contains "$n20_out" "healthcheck url" "error mentions healthcheck url"
rpass "non-http(s) healthcheck URL rejected"

# -----------------------------------------------------------------------------
# Restore Negative Test 21: checksums.sha256 missing required entry rejected
# -----------------------------------------------------------------------------
n21_dir="${TEST_ROOT}/n21-extract"
mkdir -p "$n21_dir"
tar -xf "$r1_archive" -C "$n21_dir"
grep -vF '  files/stack/backup.spec' "${n21_dir}/meta/checksums.sha256" > "${n21_dir}/meta/checksums.sha256.new"
mv "${n21_dir}/meta/checksums.sha256.new" "${n21_dir}/meta/checksums.sha256"
n21_archive="${TEST_ROOT}/n21-missing-csum.tar.age"
tar -cf "$n21_archive" -C "$n21_dir" .

n21_home="${TEST_ROOT}/n21-home"
n21_bin="${TEST_ROOT}/n21-bin"
n21_state="${TEST_ROOT}/n21-state"
mkdir -p "$n21_home"
create_restore_mocks "$n21_bin" "$n21_state"
if n21_out="$(HOME="$n21_home" PATH="${n21_bin}:${PATH}" MOCK_STATE_DIR="$n21_state" "$RESTORE_SCRIPT" "$n21_archive" "$r1_key" 2>&1)"; then
  fail "expected checksums.sha256 missing required entry to fail"
fi
assert_contains "$n21_out" "missing required entry" "error reports missing checksum entry"
rpass "checksums.sha256 missing required entry rejected"

# -----------------------------------------------------------------------------
# Restore Negative Test 22: single-file files/paths/* symlink rejected
# -----------------------------------------------------------------------------
n22_dir="${TEST_ROOT}/n22-extract"
n22_stage="${TEST_ROOT}/n22-stage"
mkdir -p "$n22_dir" "$n22_stage"
tar -xf "$r1_archive" -C "$n22_dir"
ln -s "relative-target" "${n22_stage}/item.txt"
tar -czf "${n22_dir}/files/paths/000.tar.gz" -C "$n22_stage" "item.txt"
sed -i 's|\tdir\t|\tfile\t|' "${n22_dir}/meta/paths.tsv"
sed -i 's|%h/.config/stack/site|%h/.config/stack/item.txt|' "${n22_dir}/meta/paths.tsv"
rebuild_checksums "$n22_dir"
n22_archive="${TEST_ROOT}/n22-single-symlink.tar.age"
tar -cf "$n22_archive" -C "$n22_dir" .

n22_home="${TEST_ROOT}/n22-home"
n22_bin="${TEST_ROOT}/n22-bin"
n22_state="${TEST_ROOT}/n22-state"
mkdir -p "$n22_home"
create_restore_mocks "$n22_bin" "$n22_state"
if n22_out="$(HOME="$n22_home" PATH="${n22_bin}:${PATH}" MOCK_STATE_DIR="$n22_state" "$RESTORE_SCRIPT" "$n22_archive" "$r1_key" 2>&1)"; then
  fail "expected single-file symlink archive to fail"
fi
assert_contains "$n22_out" "regular file" "error insists on regular file"
rpass "single-file files/paths/* symlink rejected"

# -----------------------------------------------------------------------------
# Restore Negative Test 23: dropping any covered file from checksums.sha256
# with altered content is rejected before any $HOME write
# -----------------------------------------------------------------------------
for n23_spec in \
  "env:${t5_bundle}:files/env/000-db.env" \
  "paths:${r1_archive}:files/paths/000.tar.gz" \
  "quadlet:${r1_archive}:files/quadlets/caddy.container" \
  "systemd_user:${r1_archive}:files/systemd-user/stack-backup.service" \
  "rclone_conf:${r1_archive}:files/stack/rclone.conf"; do
  n23_name="${n23_spec%%:*}"
  n23_rest="${n23_spec#*:}"
  n23_src="${n23_rest%%:*}"
  n23_rel="${n23_rest#*:}"

  n23_dir="${TEST_ROOT}/n23-${n23_name}"
  mkdir -p "$n23_dir"
  tar -xf "$n23_src" -C "$n23_dir"
  if [[ "$n23_rel" == "files/paths/000.tar.gz" ]]; then
    n23_tar_stage="${TEST_ROOT}/n23-${n23_name}-stage"
    mkdir -p "$n23_tar_stage"
    printf '<h1>Tampered</h1>\n' > "${n23_tar_stage}/index.html"
    tar -czf "${n23_dir}/${n23_rel}" -C "$n23_tar_stage" .
  else
    printf 'TAMPERED\n' >> "${n23_dir}/${n23_rel}"
  fi
  grep -vF "  ${n23_rel}" "${n23_dir}/meta/checksums.sha256" > "${n23_dir}/meta/checksums.sha256.new"
  mv "${n23_dir}/meta/checksums.sha256.new" "${n23_dir}/meta/checksums.sha256"
  n23_archive="${TEST_ROOT}/n23-${n23_name}.tar.age"
  tar -cf "$n23_archive" -C "$n23_dir" .

  n23_home="${TEST_ROOT}/n23-home-${n23_name}"
  n23_bin="${TEST_ROOT}/n23-bin-${n23_name}"
  n23_state="${TEST_ROOT}/n23-state-${n23_name}"
  mkdir -p "$n23_home"
  create_restore_mocks "$n23_bin" "$n23_state"
  if n23_out="$(HOME="$n23_home" PATH="${n23_bin}:${PATH}" MOCK_STATE_DIR="$n23_state" "$RESTORE_SCRIPT" "$n23_archive" "$r1_key" 2>&1)"; then
    fail "expected unchecksummed altered ${n23_rel} to fail"
  fi
  assert_contains "$n23_out" "checksums.sha256" "error cites checksums.sha256 for ${n23_rel}"
  assert_contains "$n23_out" "$n23_rel" "error names unchecksummed file ${n23_rel}"
  assert_file_missing "${n23_home}/.config" "unchecksummed ${n23_rel} must not write to ~/.config"
done
rpass "altered unchecksummed files rejected before any \$HOME write"

# -----------------------------------------------------------------------------
# Restore Negative Test 24: deleting files/stack/rclone.conf when
# include_rclone_conf=true is rejected
# -----------------------------------------------------------------------------
n24_dir="${TEST_ROOT}/n24-extract"
mkdir -p "$n24_dir"
tar -xf "$r1_archive" -C "$n24_dir"
rm -f -- "${n24_dir}/files/stack/rclone.conf"
rebuild_checksums "$n24_dir"
n24_archive="${TEST_ROOT}/n24-missing-rclone.tar.age"
tar -cf "$n24_archive" -C "$n24_dir" .

n24_home="${TEST_ROOT}/n24-home"
n24_bin="${TEST_ROOT}/n24-bin"
n24_state="${TEST_ROOT}/n24-state"
mkdir -p "$n24_home"
create_restore_mocks "$n24_bin" "$n24_state"
if n24_out="$(HOME="$n24_home" PATH="${n24_bin}:${PATH}" MOCK_STATE_DIR="$n24_state" "$RESTORE_SCRIPT" "$n24_archive" "$r1_key" 2>&1)"; then
  fail "expected missing files/stack/rclone.conf with include_rclone_conf=true to fail"
fi
assert_contains "$n24_out" "files/stack/rclone.conf" "error names missing files/stack/rclone.conf"
assert_file_missing "${n24_home}/.config" "missing rclone.conf must not write to ~/.config"
rpass "deleted files/stack/rclone.conf rejected when include_rclone_conf=true"

# -----------------------------------------------------------------------------
# Restore Negative Test 25: stack-restore.sh rejects backslash paths, 0 timeouts,
# out-of-range expect_status, and empty db_cmd_* argv in backup.spec
# -----------------------------------------------------------------------------
assert_restore_spec_rejected() {
  local name="$1"
  local extra_lines="$2"
  local expected_msg="$3"
  local n25_dir="${TEST_ROOT}/n25-${name}"
  mkdir -p "$n25_dir"
  tar -xf "$r1_archive" -C "$n25_dir"
  printf '%b' "$extra_lines" >> "${n25_dir}/files/stack/backup.spec"
  rebuild_checksums "$n25_dir"
  local n25_archive="${TEST_ROOT}/n25-${name}.tar.age"
  tar -cf "$n25_archive" -C "$n25_dir" .

  local n25_home="${TEST_ROOT}/n25-home-${name}"
  local n25_bin="${TEST_ROOT}/n25-bin-${name}"
  local n25_state="${TEST_ROOT}/n25-state-${name}"
  mkdir -p "$n25_home"
  create_restore_mocks "$n25_bin" "$n25_state"

  local n25_out=""
  if n25_out="$(HOME="$n25_home" PATH="${n25_bin}:${PATH}" MOCK_STATE_DIR="$n25_state" "$RESTORE_SCRIPT" "$n25_archive" "$r1_key" 2>&1)"; then
    fail "expected restore to reject spec case '${name}'"
  fi
  assert_contains "$n25_out" "$expected_msg" "restore spec error for '${name}'"
  assert_file_missing "${n25_home}/.config" "rejected restore spec '${name}' must not write to ~/.config"
}

assert_restore_spec_rejected "backslash_path" "path\t%h/.config/stack/a\\\\b\n" "must not contain '\\'"
assert_restore_spec_rejected "backslash_env" "env_file\t%h/.config/stack/a\\\\b.env\n" "must not contain '\\'"
assert_restore_spec_rejected "backslash_image_archive" "service\tapp\tapp\tlocalhost/app:1\nimage_local\tapp\tapp\tlocalhost/app:1\tfile\t%h/.config/stack/a\\\\b.tar\n" "must not contain '\\'"
assert_restore_spec_rejected "pg_zero_timeout" "service\tdb\tdb\tpostgres\ndb_postgres\tmain\tdb\tuser\tdbname\tPOSTGRES_PASSWORD\t0\n" "expected >= 1"
assert_restore_spec_rejected "cmd_zero_timeout" "service\tapp\tapp\talpine\ndb_cmd_meta\thook\tapp\t0\ndb_cmd_dump\thook\ttrue\ndb_cmd_restore\thook\ttrue\n" "expected >= 1"
assert_restore_spec_rejected "hc_zero_timeout" "healthcheck\thttps://example.com\tfalse\t200\t0\t-\n" "expected >= 1"
assert_restore_spec_rejected "hc_status_99" "healthcheck\thttps://example.com\tfalse\t99\t5\t-\n" "expected 100..599"
assert_restore_spec_rejected "hc_status_600" "healthcheck\thttps://example.com\tfalse\t600\t5\t-\n" "expected 100..599"
assert_restore_spec_rejected "cmd_empty_dump_arg" "service\tapp\tapp\talpine\ndb_cmd_meta\thook\tapp\t30\ndb_cmd_dump\thook\t\ndb_cmd_restore\thook\ttrue\n" "must not be empty"
assert_restore_spec_rejected "cmd_empty_restore_arg" "service\tapp\tapp\talpine\ndb_cmd_meta\thook\tapp\t30\ndb_cmd_dump\thook\ttrue\ndb_cmd_restore\thook\t\n" "must not be empty"
assert_restore_spec_rejected "cmd_empty_ready_arg" "service\tapp\tapp\talpine\ndb_cmd_meta\thook\tapp\t30\ndb_cmd_dump\thook\ttrue\ndb_cmd_restore\thook\ttrue\ndb_cmd_ready\thook\t\n" "must not be empty"
rpass "restore rejects backslash paths, 0 timeouts, out-of-range expect_status, and empty db_cmd_* argv"

# -----------------------------------------------------------------------------
# Restore Test 26: mode preservation under umask 077 across backup & restore
# -----------------------------------------------------------------------------
r26_src_home="${TEST_ROOT}/r26-src-home"
r26_b_bin="${TEST_ROOT}/r26-b-bin"
r26_b_state="${TEST_ROOT}/r26-b-state"
setup_base_home "$r26_src_home"
create_mocks "$r26_b_bin" "$r26_b_state"
printf 'APP_SECRET=value\n' > "${r26_src_home}/.config/stack/app.env"
printf '# unit app.container\n' > "${r26_src_home}/.config/containers/systemd/app.container"
cat > "${r26_src_home}/.config/stack/backup.spec" <<'EOF'
# managed-by: makeshack
schema	1
remote	backups
include_rclone_conf	true
service	app	app	ghcr.io/example/api:1
stack_file	Caddyfile
env_file	%h/.config/stack/app.env
unit	app.container
EOF
chmod 644 \
  "${r26_src_home}/.config/stack/Caddyfile" \
  "${r26_src_home}/.config/containers/systemd/app.container" \
  "${r26_src_home}/.config/systemd/user/stack-backup.service" \
  "${r26_src_home}/.config/systemd/user/stack-backup.timer" \
  "${r26_src_home}/.config/stack/backup.spec" \
  "${r26_src_home}/.config/stack/backup.pub" \
  "${r26_src_home}/.config/stack/backup.env" \
  "${r26_src_home}/.config/stack/rclone.conf" \
  "${r26_src_home}/.config/stack/app.env"

HOME="$r26_src_home" PATH="${r26_b_bin}:${PATH}" MOCK_STATE_DIR="$r26_b_state" "$BACKUP_SCRIPT" >/dev/null
r26_archive="$(find "${r26_b_state}/remote/backups/test-bucket/backups" -type f -name 'stack-*.tar.age')"

r26_home="${TEST_ROOT}/r26-home"
r26_bin="${TEST_ROOT}/r26-bin"
r26_state="${TEST_ROOT}/r26-state"
mkdir -p "$r26_home"
create_restore_mocks "$r26_bin" "$r26_state"

HOME="$r26_home" PATH="${r26_bin}:${PATH}" MOCK_STATE_DIR="$r26_state" \
  "$RESTORE_SCRIPT" "$r26_archive" "$r1_key" >/dev/null

assert_eq "644" "$(stat -c '%a' "${r26_home}/.config/stack/Caddyfile")" "Caddyfile retains 0644"
assert_eq "644" "$(stat -c '%a' "${r26_home}/.config/containers/systemd/app.container")" "Quadlet unit retains 0644"
assert_eq "644" "$(stat -c '%a' "${r26_home}/.config/systemd/user/stack-backup.service")" "stack-backup.service retains 0644"
assert_eq "644" "$(stat -c '%a' "${r26_home}/.config/systemd/user/stack-backup.timer")" "stack-backup.timer retains 0644"
assert_eq "600" "$(stat -c '%a' "${r26_home}/.config/stack/backup.spec")" "backup.spec enforced 0600"
assert_eq "600" "$(stat -c '%a' "${r26_home}/.config/stack/backup.pub")" "backup.pub enforced 0600"
assert_eq "600" "$(stat -c '%a' "${r26_home}/.config/stack/backup.env")" "backup.env enforced 0600"
assert_eq "600" "$(stat -c '%a' "${r26_home}/.config/stack/rclone.conf")" "rclone.conf enforced 0600"
assert_eq "600" "$(stat -c '%a' "${r26_home}/.config/stack/app.env")" "env_file enforced 0600"
assert_eq "700" "$(stat -c '%a' "${r26_home}/.local/bin/stack-backup.sh")" "stack-backup.sh enforced 0700"
rpass "mode preservation roundtrip under umask 077 (0644 configs/units, 0600 secrets/spec/env, 0700 runner)"

# -----------------------------------------------------------------------------
# Restore Negative Test 27: validate_tar_archive rejects root symlink,
# unsafe hardlink, FIFO, block device, and socket entries (via ustar headers)
# -----------------------------------------------------------------------------
assert_inner_tar_rejected() {
  local name="$1"
  local entry_name="$2"
  local typeflag="$3"
  local link_target="$4"
  local expected_msg="$5"

  local t_dir="${TEST_ROOT}/n27-${name}"
  mkdir -p "$t_dir"
  tar -xf "$r1_archive" -C "$t_dir"
  create_tar_with_ustar_entry "${t_dir}/files/paths/000.tar.gz" "$entry_name" "$typeflag" "$link_target"
  rebuild_checksums "$t_dir"
  local t_archive="${TEST_ROOT}/n27-${name}.tar.age"
  tar -cf "$t_archive" -C "$t_dir" .

  local t_home="${TEST_ROOT}/n27-home-${name}"
  local t_bin="${TEST_ROOT}/n27-bin-${name}"
  local t_state="${TEST_ROOT}/n27-state-${name}"
  mkdir -p "$t_home"
  create_restore_mocks "$t_bin" "$t_state"

  local t_out=""
  if t_out="$(HOME="$t_home" PATH="${t_bin}:${PATH}" MOCK_STATE_DIR="$t_state" "$RESTORE_SCRIPT" "$t_archive" "$r1_key" 2>&1)"; then
    fail "expected inner tar entry '${name}' to be rejected"
  fi
  assert_contains "$t_out" "$expected_msg" "validate_tar_archive error for '${name}'"
  assert_file_missing "${t_home}/.config" "rejected inner tar '${name}' must not write to ~/.config"
}

assert_inner_tar_rejected "symlink_root" "./" "2" "/etc" "Unsafe symlink at archive root"
# Note: GNU tar -tvf (without -P) strips leading '/', '../', and 'a/../' from
# hardlink targets; embedding ' link to /etc/passwd' exercises the 'h)' guard.
assert_inner_tar_rejected "hardlink_abs" "badhl" "1" "foo link to /etc/passwd" "Unsafe hardlink target"
assert_inner_tar_rejected "hardlink_dotdot" "badhl" "1" "foo link to ../secret" "Unsafe hardlink target"
assert_inner_tar_rejected "fifo" "badfifo" "6" "" "Forbidden special file type 'p'"
assert_inner_tar_rejected "block_dev" "badblk" "4" "" "Forbidden special file type 'b'"
assert_inner_tar_rejected "socket" "badsock" "s" "" "Unsupported tar entry type '?'"
rpass "validate_tar_archive rejects root symlink, unsafe hardlink, FIFO, block device, and socket entries"

# -----------------------------------------------------------------------------
# Restore Negative Test 28: missing rclone.conf when include_rclone_conf=false,
# archive has an oci image, and no 3rd CLI arg is passed
# -----------------------------------------------------------------------------
n28_home="${TEST_ROOT}/n28-home"
n28_bin="${TEST_ROOT}/n28-bin"
n28_state="${TEST_ROOT}/n28-state"
mkdir -p "$n28_home"
create_restore_mocks "$n28_bin" "$n28_state"
if n28_out="$(HOME="$n28_home" PATH="${n28_bin}:${PATH}" MOCK_STATE_DIR="$n28_state" "$RESTORE_SCRIPT" "$r3_archive" "$r1_key" 2>&1)"; then
  fail "expected missing rclone.conf with include_rclone_conf=false and OCI image to fail"
fi
assert_contains "$n28_out" "Missing rclone config required for OCI image download" "missing rclone.conf error"
assert_file_missing "${n28_home}/.config" "missing rclone.conf must be noticed before files are written"
rpass "missing rclone.conf rejected when include_rclone_conf=false and archive has OCI image"

# -----------------------------------------------------------------------------
# Restore Negative Test 29: Step 4 OCI SHA-256 mismatch failure
# -----------------------------------------------------------------------------
n29_home="${TEST_ROOT}/n29-home"
n29_bin="${TEST_ROOT}/n29-bin"
n29_state="${TEST_ROOT}/n29-state"
mkdir -p "$n29_home"
create_restore_mocks "$n29_bin" "$n29_state"
cp -r "${r3_b_state}/remote/backups" "${n29_state}/remote/"
while IFS= read -r -d '' oci_obj; do
  printf 'CORRUPTED-OCI-BYTES\n' > "$oci_obj"
done < <(find "${n29_state}/remote/backups/test-bucket/images" -type f -name '*.oci.tar.age' -print0)

if n29_out="$(HOME="$n29_home" PATH="${n29_bin}:${PATH}" MOCK_STATE_DIR="$n29_state" "$RESTORE_SCRIPT" "$r3_archive" "$r1_key" "$r3_ext_rclone" 2>&1)"; then
  fail "expected Step 4 OCI SHA-256 mismatch to fail"
fi
assert_contains "$n29_out" "FAILED" "OCI sha256sum mismatch reported"
if [[ -f "${n29_state}/podman.log" ]]; then
  assert_not_contains_file "${n29_state}/podman.log" "[load] [-i]" "corrupted OCI image must not be loaded"
fi
rpass "Step 4 OCI SHA-256 mismatch rejected before podman load"

# -----------------------------------------------------------------------------
# Restore Negative Test 30: format_version and spec_version mismatches
# -----------------------------------------------------------------------------
for n30_case in "format_version:99" "spec_version:99"; do
  n30_field="${n30_case%%:*}"
  n30_bad="${n30_case#*:}"
  n30_dir="${TEST_ROOT}/n30-${n30_field}"
  mkdir -p "$n30_dir"
  tar -xf "$r1_archive" -C "$n30_dir"
  sed -i "s/^${n30_field}=.*/${n30_field}=${n30_bad}/" "${n30_dir}/meta/format.txt"
  n30_archive="${TEST_ROOT}/n30-${n30_field}.tar.age"
  tar -cf "$n30_archive" -C "$n30_dir" .

  n30_home="${TEST_ROOT}/n30-home-${n30_field}"
  n30_bin="${TEST_ROOT}/n30-bin-${n30_field}"
  n30_state="${TEST_ROOT}/n30-state-${n30_field}"
  mkdir -p "$n30_home"
  create_restore_mocks "$n30_bin" "$n30_state"
  if n30_out="$(HOME="$n30_home" PATH="${n30_bin}:${PATH}" MOCK_STATE_DIR="$n30_state" "$RESTORE_SCRIPT" "$n30_archive" "$r1_key" 2>&1)"; then
    fail "expected meta/format.txt ${n30_field}=${n30_bad} to fail"
  fi
  assert_contains "$n30_out" "Unsupported backup ${n30_field}='${n30_bad}'" "format.txt mismatch error for ${n30_field}"
  assert_file_missing "${n30_home}/.config" "mismatched ${n30_field} must not write to ~/.config"
done
rpass "format_version and spec_version mismatches in meta/format.txt rejected"

# -----------------------------------------------------------------------------
# Restore Negative Test 31: Postgres and ready_cmd timeout failure paths
# -----------------------------------------------------------------------------
n31p_dir="${TEST_ROOT}/n31-pg"
mkdir -p "$n31p_dir"
tar -xf "$t5_bundle" -C "$n31p_dir"
sed -i 's/\(db_postgres\t.*\t\)[0-9][0-9]*$/\11/' "${n31p_dir}/files/stack/backup.spec"
rebuild_checksums "$n31p_dir"
n31p_archive="${TEST_ROOT}/n31-pg.tar.age"
tar -cf "$n31p_archive" -C "$n31p_dir" .

n31p_home="${TEST_ROOT}/n31p-home"
n31p_bin="${TEST_ROOT}/n31p-bin"
n31p_state="${TEST_ROOT}/n31p-state"
mkdir -p "$n31p_home"
create_restore_mocks "$n31p_bin" "$n31p_state"
if n31p_out="$(HOME="$n31p_home" PATH="${n31p_bin}:${PATH}" MOCK_STATE_DIR="$n31p_state" MOCK_FAIL_PG_READY=1 "$RESTORE_SCRIPT" "$n31p_archive" "$r1_key" 2>&1)"; then
  fail "expected Postgres readiness timeout to fail"
fi
assert_contains "$n31p_out" "pg_isready: simulated timeout" "postgres timeout output surfaced"

n31c_dir="${TEST_ROOT}/n31-cmd"
mkdir -p "$n31c_dir"
tar -xf "$r3_archive" -C "$n31c_dir"
sed -i 's/\(db_cmd_meta\t.*\t\)[0-9][0-9]*$/\11/' "${n31c_dir}/files/stack/backup.spec"
rebuild_checksums "$n31c_dir"
n31c_archive="${TEST_ROOT}/n31-cmd.tar.age"
tar -cf "$n31c_archive" -C "$n31c_dir" .

n31c_home="${TEST_ROOT}/n31c-home"
n31c_bin="${TEST_ROOT}/n31c-bin"
n31c_state="${TEST_ROOT}/n31c-state"
mkdir -p "$n31c_home"
create_restore_mocks "$n31c_bin" "$n31c_state"
cp -r "${r3_b_state}/remote/backups" "${n31c_state}/remote/"
if n31c_out="$(HOME="$n31c_home" PATH="${n31c_bin}:${PATH}" MOCK_STATE_DIR="$n31c_state" MOCK_FAIL_CMD_READY=1 "$RESTORE_SCRIPT" "$n31c_archive" "$r1_key" "$r3_ext_rclone" 2>&1)"; then
  fail "expected ready_cmd timeout to fail"
fi
assert_contains "$n31c_out" "ready_cmd: simulated timeout" "ready_cmd timeout output surfaced"
rpass "Postgres and ready_cmd timeout failure paths abort cleanly"

# -----------------------------------------------------------------------------
# Restore Test 32: -v / --verbose mode on stack-restore.sh
# -----------------------------------------------------------------------------
for vflag in -v --verbose; do
  r32_name="${vflag#-}"
  r32_name="${r32_name#-}"
  r32_home="${TEST_ROOT}/r32-home-${r32_name}"
  r32_bin="${TEST_ROOT}/r32-bin-${r32_name}"
  r32_state="${TEST_ROOT}/r32-state-${r32_name}"
  mkdir -p "$r32_home"
  create_restore_mocks "$r32_bin" "$r32_state"

  r32_out="$(HOME="$r32_home" PATH="${r32_bin}:${PATH}" MOCK_STATE_DIR="$r32_state" "$RESTORE_SCRIPT" "$vflag" "$r1_archive" "$r1_key" 2>&1)"
  assert_contains "$r32_out" "==> [1/7]" "restore ${vflag} prints step 1 header"
  assert_contains "$r32_out" "==> [7/7]" "restore ${vflag} prints step 7 header"
  assert_file_missing "${r32_home}/.cache/stack/stack-restore.log" "restore ${vflag} skips log file"
done
rpass "-v and --verbose mode stream steps without creating stack-restore.log"

# -----------------------------------------------------------------------------
# Restore Negative Test 33: remaining checksums.sha256 omission cases
# -----------------------------------------------------------------------------
for n33_spec in \
  "images_tsv:${r1_archive}:meta/images.tsv" \
  "paths_tsv:${r1_archive}:meta/paths.tsv" \
  "backup_pub:${r1_archive}:files/stack/backup.pub" \
  "backup_env:${r1_archive}:files/stack/backup.env" \
  "runner:${r1_archive}:bin/stack-backup.sh" \
  "caddyfile:${r1_archive}:files/stack/Caddyfile" \
  "volume:${r1_archive}:volumes/caddydata.tar.gz" \
  "pg_dump:${t5_bundle}:databases/main.sql.gz" \
  "cmd_dump:${t7b_bundle}:databases/hook.dump.gz"; do
  n33_name="${n33_spec%%:*}"
  n33_rest="${n33_spec#*:}"
  n33_src="${n33_rest%%:*}"
  n33_rel="${n33_rest#*:}"

  n33_dir="${TEST_ROOT}/n33-${n33_name}"
  mkdir -p "$n33_dir"
  tar -xf "$n33_src" -C "$n33_dir"
  grep -vF "  ${n33_rel}" "${n33_dir}/meta/checksums.sha256" > "${n33_dir}/meta/checksums.sha256.new"
  mv "${n33_dir}/meta/checksums.sha256.new" "${n33_dir}/meta/checksums.sha256"
  n33_archive="${TEST_ROOT}/n33-${n33_name}.tar.age"
  tar -cf "$n33_archive" -C "$n33_dir" .

  n33_home="${TEST_ROOT}/n33-home-${n33_name}"
  n33_bin="${TEST_ROOT}/n33-bin-${n33_name}"
  n33_state="${TEST_ROOT}/n33-state-${n33_name}"
  mkdir -p "$n33_home"
  create_restore_mocks "$n33_bin" "$n33_state"
  if n33_out="$(HOME="$n33_home" PATH="${n33_bin}:${PATH}" MOCK_STATE_DIR="$n33_state" "$RESTORE_SCRIPT" "$n33_archive" "$r1_key" 2>&1)"; then
    fail "expected checksums.sha256 omitting ${n33_rel} to fail"
  fi
  assert_contains "$n33_out" "checksums.sha256" "omission error cites checksums.sha256 for ${n33_rel}"
  assert_contains "$n33_out" "$n33_rel" "omission error names ${n33_rel}"
  assert_file_missing "${n33_home}/.config" "omitted ${n33_rel} must not write to ~/.config"
done
rpass "remaining checksums.sha256 omission cases rejected before any \$HOME write"

# -----------------------------------------------------------------------------
# Restore Negative Test 34: default OCI destination writability pre-check
# -----------------------------------------------------------------------------
n34_dir="${TEST_ROOT}/n34-extract"
mkdir -p "$n34_dir"
tar -xf "$r3_archive" -C "$n34_dir"
awk -F'\t' 'BEGIN{OFS="\t"} $3=="oci"{$6="-"} {print}' "${n34_dir}/meta/images.tsv" > "${n34_dir}/meta/images.tsv.new"
mv "${n34_dir}/meta/images.tsv.new" "${n34_dir}/meta/images.tsv"
rebuild_checksums "$n34_dir"
n34_archive="${TEST_ROOT}/n34-default-oci.tar.age"
tar -cf "$n34_archive" -C "$n34_dir" .

n34_home="${TEST_ROOT}/n34-home"
n34_bin="${TEST_ROOT}/n34-bin"
n34_state="${TEST_ROOT}/n34-state"
mkdir -p "${n34_home}/.local/share/stack/images/web.oci.tar"
create_restore_mocks "$n34_bin" "$n34_state"
if n34_out="$(HOME="$n34_home" PATH="${n34_bin}:${PATH}" MOCK_STATE_DIR="$n34_state" "$RESTORE_SCRIPT" --force "$n34_archive" "$r1_key" "$r3_ext_rclone" 2>&1)"; then
  fail "expected unwritable/conflicting default OCI destination to fail in Step 3"
fi
assert_contains "$n34_out" "OCI image destination (web)" "error names OCI image destination"
assert_file_missing "${n34_home}/.config" "default OCI writability failure must not write to ~/.config"
rpass "default OCI destination writability pre-checked before any \$HOME write"

# -----------------------------------------------------------------------------
# Backup Regression Test: strategy="save" deduplicates non-deterministic tarballs
# by image ID via local cache + remote lsf check
# -----------------------------------------------------------------------------
t_dedup_home="${TEST_ROOT}/t-dedup-home"
t_dedup_bin="${TEST_ROOT}/t-dedup-bin"
t_dedup_state="${TEST_ROOT}/t-dedup-state"
setup_base_home "$t_dedup_home"
create_mocks "$t_dedup_bin" "$t_dedup_state"
cat > "${t_dedup_home}/.config/stack/backup.spec" <<'EOF'
# managed-by: makeshack
schema	1
remote	backups
include_rclone_conf	true
service	api	api	localhost/api:local
image_local	api	api	localhost/api:local	save	-
EOF
printf '0\n' > "${t_dedup_state}/save_counter"
printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n' > "${t_dedup_state}/img_id"
cat > "${t_dedup_bin}/podman" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${MOCK_STATE_DIR:?}"
printf '%s\n' "$*" >> "${state}/podman.log"
case "${1:-}" in
  --version) printf 'podman version 5.7.0\n' ;;
  image)
    if [[ "${2:-}" == "inspect" && "${3:-}" == "--format" && "${4:-}" == "{{.Id}}" ]]; then
      printf 'sha256:%s\n' "$(cat "${state}/img_id")"
    fi
    ;;
  save)
    out="$5"
    ref="$6"
    n="$(cat "${state}/save_counter")"
    n=$((n + 1))
    printf '%s\n' "$n" > "${state}/save_counter"
    printf 'NON-DETERMINISTIC-SAVE:%s:%s\n' "$ref" "$n" > "$out"
    ;;
  *) exit 2 ;;
esac
EOF
chmod +x "${t_dedup_bin}/podman"

# Run 1: saves once and uploads OCI archive
HOME="$t_dedup_home" PATH="${t_dedup_bin}:${PATH}" MOCK_STATE_DIR="$t_dedup_state" "$BACKUP_SCRIPT" >/dev/null
assert_eq "1" "$(cat "${t_dedup_state}/save_counter")" "dedup run 1 runs podman save once"
assert_eq "2" "$(wc -l < "${t_dedup_state}/uploads.log" | tr -d ' ')" "dedup run 1 uploads OCI + bundle"
dedup_key_1="$(awk 'NR==1 { sub("^backups:test-bucket/", ""); print }' "${t_dedup_state}/uploads.log")"

# Run 2: same image ID and remote exists -> skips podman save & upload
: > "${t_dedup_state}/uploads.log"
sleep 1
HOME="$t_dedup_home" PATH="${t_dedup_bin}:${PATH}" MOCK_STATE_DIR="$t_dedup_state" "$BACKUP_SCRIPT" >/dev/null
assert_eq "1" "$(cat "${t_dedup_state}/save_counter")" "dedup run 2 skips podman save on cache hit"
assert_eq "1" "$(wc -l < "${t_dedup_state}/uploads.log" | tr -d ' ')" "dedup run 2 uploads only bundle"
dedup_bundle_2="$(find "${t_dedup_state}/remote/backups/test-bucket/backups" -type f -name 'stack-*.tar.age' | sort | tail -n 1)"
dedup_ext_2="${TEST_ROOT}/t-dedup-ext-2"
mkdir -p "$dedup_ext_2"
tar -xf "$dedup_bundle_2" -C "$dedup_ext_2"
assert_contains "$(cat "${dedup_ext_2}/meta/images.tsv")" "$dedup_key_1" "run 2 reuses cached OCI key"

# Run 3: remote OCI object deleted -> re-saves and re-uploads despite warm cache
rm -f "${t_dedup_state}/remote/backups/test-bucket/${dedup_key_1}"
: > "${t_dedup_state}/uploads.log"
sleep 1
HOME="$t_dedup_home" PATH="${t_dedup_bin}:${PATH}" MOCK_STATE_DIR="$t_dedup_state" "$BACKUP_SCRIPT" >/dev/null
assert_eq "2" "$(cat "${t_dedup_state}/save_counter")" "dedup run 3 re-saves when remote object is missing"
assert_eq "2" "$(wc -l < "${t_dedup_state}/uploads.log" | tr -d ' ')" "dedup run 3 re-uploads OCI + bundle"

# Run 4: image ID changed (rebuilt image) -> misses cache, saves & uploads new OCI
printf 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n' > "${t_dedup_state}/img_id"
: > "${t_dedup_state}/uploads.log"
sleep 1
HOME="$t_dedup_home" PATH="${t_dedup_bin}:${PATH}" MOCK_STATE_DIR="$t_dedup_state" "$BACKUP_SCRIPT" >/dev/null
assert_eq "3" "$(cat "${t_dedup_state}/save_counter")" "dedup run 4 re-saves when image ID changes"
assert_eq "2" "$(wc -l < "${t_dedup_state}/uploads.log" | tr -d ' ')" "dedup run 4 uploads new OCI + bundle"
assert_eq "600" "$(stat -c '%a' "${t_dedup_home}/.cache/stack/oci-save-cache.tsv")" "OCI save cache mode is 0600"
pass "strategy=\"save\" deduplicates non-deterministic podman save archives by image ID"

# -----------------------------------------------------------------------------
# Backup Regression Test: images encrypted with another key are never reused
# -----------------------------------------------------------------------------
# rekey_run <home> <mock bin> <mock state> <expected image uploads> <message>
rekey_run() {
  local home="$1" bin="$2" state="$3" expect="$4" msg="$5"
  : > "${state}/uploads.log"
  sleep 1 # bundle names have one-second resolution
  HOME="$home" PATH="${bin}:${PATH}" MOCK_STATE_DIR="$state" "$BACKUP_SCRIPT" >/dev/null
  assert_eq "$expect" "$(grep -c '/images/' "${state}/uploads.log" || true)" "$msg"
}
dedup_run() { rekey_run "$t_dedup_home" "$t_dedup_bin" "$t_dedup_state" "$@"; }
dedup_pub="${t_dedup_home}/.config/stack/backup.pub"
dedup_images="${t_dedup_state}/remote/backups/test-bucket/images"

printf '# a comment\n\nage1mockpublickey\r\n' > "$dedup_pub"
dedup_run 0 "comments and line endings do not change the key"
dedup_before="$(ls "$dedup_images")"
printf 'age1othermockkey\n' > "$dedup_pub"
dedup_run 1 "a new key uploads the saved image again"
assert_eq "$dedup_before" "$(comm -12 <(printf '%s\n' "$dedup_before") <(ls "$dedup_images"))" "images of older backups are kept"
dedup_new="$(sed -n 's|^backups:test-bucket/images/||p' "${t_dedup_state}/uploads.log")"
[[ "$dedup_new" =~ ^api-k[0-9a-f]{16}-[0-9a-f]{64}\.oci\.tar\.age$ ]] || fail "unexpected image name: ${dedup_new}"
dedup_run 0 "the same new key reuses its image"
printf 'age1mockpublickey\n' >> "$dedup_pub"
dedup_run 1 "an additional key uploads the image again"

# An image and cache entry from an older runner, whose key is unknown
dedup_sha="$(printf 'c%.0s' {1..64})"
printf 'x\n' > "${dedup_images}/api-${dedup_sha}.oci.tar.age"
printf 'api\t%s\t%s\timages/api-%s.oci.tar.age\n' "$(cat "${t_dedup_state}/img_id")" "$dedup_sha" "$dedup_sha" \
  > "${t_dedup_home}/.cache/stack/oci-save-cache.tsv"
dedup_run 1 "an image without a key in its name is not reused"

# strategy = "file" (api) and "save" (blog)
rekey_run "$t6_home" "$t6_bin" "$t6_state" 0 "unchanged key and images upload nothing"
printf 'age1othermockkey\n' > "${t6_home}/.config/stack/backup.pub"
rekey_run "$t6_home" "$t6_bin" "$t6_state" 2 "a new key uploads file and saved images again"
pass "a changed backup key uploads images again"

# -----------------------------------------------------------------------------
# Restore Test 35: directories holding absolute and '../' symlinks roundtrip
# -----------------------------------------------------------------------------
r35_src="${TEST_ROOT}/r35-src"
cp -a -- "$t4_home" "$r35_src"
r35_site="${r35_src}/.config/stack/site"
mkdir -p "${r35_site}/live"
ln -s /etc/hostname "${r35_site}/abs"
ln -s ../../shared/logo.png "${r35_site}/live/outside"
ln -s index.html "${r35_site}/odd ] \$(name) -> x"
r35_bbin="${TEST_ROOT}/r35-bbin"
r35_bstate="${TEST_ROOT}/r35-bstate"
create_mocks "$r35_bbin" "$r35_bstate"
HOME="$r35_src" PATH="${r35_bbin}:${PATH}" MOCK_STATE_DIR="$r35_bstate" "$BACKUP_SCRIPT" >/dev/null
r35_archive="$(find "${r35_bstate}/remote/backups/test-bucket/backups" -type f -name 'stack-*.tar.age')"

r35_home="${TEST_ROOT}/r35-home"
r35_bin="${TEST_ROOT}/r35-bin"
r35_state="${TEST_ROOT}/r35-state"
mkdir -p "$r35_home"
create_restore_mocks "$r35_bin" "$r35_state"
HOME="$r35_home" PATH="${r35_bin}:${PATH}" MOCK_STATE_DIR="$r35_state" "$RESTORE_SCRIPT" "$r35_archive" "$r1_key" >/dev/null
r35_out="${r35_home}/.config/stack/site"
assert_eq "/etc/hostname" "$(readlink "${r35_out}/abs")" "absolute symlink restored"
assert_eq "../../shared/logo.png" "$(readlink "${r35_out}/live/outside")" "'../' symlink restored"
assert_eq "index.html" "$(readlink "${r35_out}/odd ] \$(name) -> x")" "oddly named symlink restored"
rpass "directories holding absolute and '../' symlinks roundtrip"

# -----------------------------------------------------------------------------
# Restore Negative Tests 36-37: symlinks cannot redirect writes, and the outer
# archive still rejects unsafe symlink targets
# -----------------------------------------------------------------------------
r36_victim="${TEST_ROOT}/r36-victim"
r36_tar="${TEST_ROOT}/r36.tar"
mkdir -p "$r36_victim" "${TEST_ROOT}/r36-a" "${TEST_ROOT}/r36-b/evil"
ln -s "$r36_victim" "${TEST_ROOT}/r36-a/evil"
printf 'pwned\n' > "${TEST_ROOT}/r36-b/evil/pwned"
tar -cf "$r36_tar" -C "${TEST_ROOT}/r36-a" ./evil
tar -rf "$r36_tar" -C "${TEST_ROOT}/r36-b" ./evil/pwned
gzip "$r36_tar"

for case_name in inner outer; do
  r36_dir="${TEST_ROOT}/r36-${case_name}"
  mkdir -p "$r36_dir"
  tar -xf "$r1_archive" -C "$r36_dir"
  if [[ "$case_name" == inner ]]; then
    cp -- "${r36_tar}.gz" "${r36_dir}/files/paths/000.tar.gz"
    r36_expect="Unsafe entry below symlink 'evil'"
  else
    ln -s "$r36_victim" "${r36_dir}/files/evil"
    r36_expect="Unsafe symlink target"
  fi
  rebuild_checksums "$r36_dir"
  tar -cf "${r36_dir}.tar.age" -C "$r36_dir" .
  r36_home="${TEST_ROOT}/r36-home-${case_name}"
  mkdir -p "$r36_home"
  create_restore_mocks "${r36_dir}-bin" "${r36_dir}-state"
  if r36_out="$(HOME="$r36_home" PATH="${r36_dir}-bin:${PATH}" MOCK_STATE_DIR="${r36_dir}-state" "$RESTORE_SCRIPT" "${r36_dir}.tar.age" "$r1_key" 2>&1)"; then
    fail "expected ${case_name} symlink attack to be rejected"
  fi
  assert_contains "$r36_out" "$r36_expect" "${case_name} symlink attack error"
  assert_file_missing "${r36_home}/.config" "${case_name} symlink attack must not write to ~/.config"
  assert_file_missing "${r36_victim}/pwned" "${case_name} symlink attack must not write through link"
done
rpass "writes through archived symlinks and unsafe outer symlinks rejected"

# -----------------------------------------------------------------------------
# Restore Test 38: digest-pinned images are pulled by digest and never tagged;
# archives missing a declared Quadlet still restore, with a warning
# -----------------------------------------------------------------------------
r38_dir="${TEST_ROOT}/r38-extract"
r38_home="${TEST_ROOT}/r38-home"
r38_digest="sha256:$(printf '5%.0s' {1..64})"
mkdir -p "$r38_dir" "$r38_home"
tar -xf "$r1_archive" -C "$r38_dir"
{
  printf 'app\tregistry.example:5000/team/app@%s\tnone\t-\t-\t-\n' "$r38_digest"
  printf 'caddy\tdocker.io/library/caddy:2-alpine@%s\tdigest\tdocker.io/library/caddy@sha256:%s\t-\t-\n' \
    "$r38_digest" "$(printf '1%.0s' {1..64})"
} > "${r38_dir}/meta/images.tsv"
rm -- "${r38_dir}/files/quadlets/web.network"
rebuild_checksums "$r38_dir"
tar -cf "${r38_dir}.tar.age" -C "$r38_dir" .
create_restore_mocks "${r38_dir}-bin" "${r38_dir}-state"
r38_out="$(HOME="$r38_home" PATH="${r38_dir}-bin:${PATH}" MOCK_STATE_DIR="${r38_dir}-state" "$RESTORE_SCRIPT" "${r38_dir}.tar.age" "$r1_key" 2>&1)" \
  || fail "digest-pinned restore failed: ${r38_out}"
r38_log="$(cat "${r38_dir}-state/podman.log")"
assert_contains "$r38_log" "[pull] [docker.io/library/caddy@${r38_digest}]" "tag+digest image pulled by its pinned digest"
assert_contains "$r38_log" "[pull] [registry.example:5000/team/app@${r38_digest}]" "registry port kept in pinned pull"
assert_not_contains "$r38_log" "[tag]" "digest-pinned images must not be tagged"
assert_contains "$(cat "${r38_home}/.cache/stack/stack-restore.log")" "using the digest pinned in its Quadlet" "digest mismatch noted in log"
assert_not_contains "$r38_out" "mutable tag" "digest-pinned image is not reported as mutable"
assert_contains "$r38_out" "Quadlet 'web.network' is declared in backup.spec but missing" "missing Quadlet warning"
rpass "digest-pinned images restore without tagging; missing Quadlet warns"

# -----------------------------------------------------------------------------
# Restore Test 39: existing Postgres data is refused before any write, even with
# --force, however the data directory is mounted
# -----------------------------------------------------------------------------
r39_dir="${TEST_ROOT}/r39-extract"
mkdir -p "$r39_dir"
tar -xf "$t5_bundle" -C "$r39_dir"
r39_n=0

# pg_case <expected: ok | error text> <existing volume> <data file> <[Container] lines> [VolumeName | none | default]
# Files go to $R39_VOL, the mock volume; R39_HOME is prepared by the caller when set.
pg_case() {
  local expect="$1" volume="$2" data="$3" container="$4" vol_name="${5:-default}"
  local rc=0 out="" before="" id
  r39_n=$((r39_n + 1))
  id="${TEST_ROOT}/r39-${r39_n}"
  local home="${R39_HOME:-${id}-home}"
  mkdir -p "$home" "${id}-vol"
  if [[ -n "$data" ]]; then
    mkdir -p "$(dirname -- "${id}-vol/${data}")"
    printf '17\n' > "${id}-vol/${data}"
  fi
  printf '[Service]\nEnvironment=PGDATA=/ignored\n[Container]\n%b\n' "$container" > "${r39_dir}/files/quadlets/db.container"
  case "$vol_name" in
    none) rm -f -- "${r39_dir}/files/quadlets/dbdata.volume" ;;
    default) printf '[Volume]\n' > "${r39_dir}/files/quadlets/dbdata.volume" ;;
    *) printf '[Volume]\nVolumeName=%s\n' "$vol_name" > "${r39_dir}/files/quadlets/dbdata.volume" ;;
  esac
  rebuild_checksums "$r39_dir"
  tar -cf "${id}.tar.age" -C "$r39_dir" .
  create_restore_mocks "${id}-bin" "${id}-state"
  before="$(find "${home}/.config" 2>/dev/null | sort || true)"
  out="$(HOME="$home" PATH="${id}-bin:${PATH}" MOCK_STATE_DIR="${id}-state" \
    MOCK_EXISTING_VOLUME="$volume" MOCK_VOLUME_DIR="${id}-vol" \
    "$RESTORE_SCRIPT" --force "${id}.tar.age" "$r1_key" 2>&1)" || rc=$?
  if [[ "$expect" == ok ]]; then
    assert_eq "0" "$rc" "case ${r39_n} (${container}) should restore: ${out}"
  else
    assert_eq "1" "$rc" "case ${r39_n} (${container}) should be refused: ${out}"
    assert_contains "$out" "$expect" "case ${r39_n} (${container}) error"
    assert_eq "$before" "$(find "${home}/.config" 2>/dev/null | sort || true)" "case ${r39_n} must not write to ~/.config"
    assert_file_missing "${id}-state/imported_volumes.log" "case ${r39_n} must not import volumes"
    assert_file_missing "${id}-state/systemctl.log" "case ${r39_n} must not touch services"
  fi
  PG_CASE_OUT="$out"
  unset R39_HOME
}

pgd=/var/lib/postgresql/data
# Named volumes: custom, default systemd-* and bare names, mount options, empty volume
pg_case "podman volume rm custom-pg" custom-pg PG_VERSION "Volume=dbdata.volume:${pgd}" custom-pg
pg_case ok custom-pg "" "Volume=dbdata.volume:${pgd}" custom-pg
pg_case "volume 'systemd-dbdata'" systemd-dbdata PG_VERSION "Volume=dbdata.volume:${pgd}"
pg_case "volume 'plain'" plain PG_VERSION "Volume=plain:${pgd}:Z"
pg_case ok other PG_VERSION "Volume=plain:${pgd}:Z"
# /var/lib/postgresql: data directory depends on the major version
pg_case "volume 'plain'" plain 18/docker/PG_VERSION "Volume=plain:/var/lib/postgresql"
pg_case "volume 'plain'" plain data/PG_VERSION "Volume=plain:/var/lib/postgresql/"
pg_case ok plain lost+found/x "Volume=plain:/var/lib/postgresql"
# Mount=, PodmanArgs=, line continuation, unrelated mounts
pg_case "volume 'plain'" plain PG_VERSION "Mount=type=volume,source=plain,destination=${pgd}"
pg_case "volume 'systemd-dbdata'" systemd-dbdata PG_VERSION "Mount=type=volume,src=dbdata.volume,dst=${pgd},ro=false"
pg_case "volume 'plain'" plain PG_VERSION "PodmanArgs=--shm-size=1g -v plain:${pgd}"
pg_case "volume 'plain'" plain PG_VERSION "PodmanArgs=--mount=type=volume,source=plain,target=${pgd}"
pg_case "volume 'plain'" plain PG_VERSION "Volume=\\\\\n  plain:${pgd}"
pg_case ok plain PG_VERSION "Volume=plain:/backups"
# Custom PGDATA from Environment= or PodmanArgs=; lost+found only matters inside it
pg_case "already has data in volume 'plain'" plain pg/PG_VERSION "Volume=plain:/db\nEnvironment=A=1 \"PGDATA=/db/pg\""
pg_case "volume 'plain'" plain PG_VERSION "Volume=plain:/db\nPodmanArgs=-e PGDATA=/db"
pg_case ok plain lost+found/x "Volume=plain:${pgd}\nEnvironment=PGDATA=${pgd}/pg"
pg_case "data directory is not empty" plain lost+found/x "Volume=plain:${pgd}"
pg_case "podman exit 125" plain "" "Volume=broken:${pgd}"

# Bind mounts, including PGDATA from an env file on disk
R39_HOME="${TEST_ROOT}/r39-bind"
mkdir -p "${R39_HOME}/pg/sub"
touch "${R39_HOME}/pg/sub/PG_VERSION"
printf 'PGDATA=/db/sub\n' > "${R39_HOME}/pg.env"
pg_case "already has data in directory '${TEST_ROOT}/r39-bind/pg'" "" "" "Volume=%h/pg:/db:Z\nEnvironmentFile=%h/pg.env"
pg_case ok "" "" "Volume=%h/absent:${pgd}"
pg_case "resolved path contains '..' segment" "" "" "Volume=%h/../pg:${pgd}"

# '%%' is a literal '%' in Volume=, Mount= and PodmanArgs=
for r39_line in "Volume=%h/a%%b:${pgd}" "Mount=type=bind,source=%h/a%%b,destination=${pgd}" "PodmanArgs=-v %h/a%%b:${pgd}"; do
  R39_HOME="${TEST_ROOT}/r39-percent"
  mkdir -p "${R39_HOME}/a%b"
  touch "${R39_HOME}/a%b/PG_VERSION"
  pg_case "already has data in directory '${TEST_ROOT}/r39-percent/a%b'" "" "" "$r39_line"
done

# Drop-ins on disk apply to the restored unit, and can reset its mounts
R39_HOME="${TEST_ROOT}/r39-dropin"
mkdir -p "${R39_HOME}/.config/containers/systemd/db.container.d"
printf '[Container]\nVolume=\nVolume=moved:%s\n' "$pgd" > "${R39_HOME}/.config/containers/systemd/db.container.d/10-data.conf"
pg_case "volume 'moved'" moved PG_VERSION "Volume=plain:${pgd}"

# Archived drop-ins replace those on disk; of equal names only the most specific counts
R39_HOME="${TEST_ROOT}/r39-dropin2"
mkdir -p "${R39_HOME}/.config/containers/systemd/db.container.d" "${r39_dir}/files/quadlets/"{db.container.d,container.d}
printf '[Container]\nVolume=\nVolume=ondisk:%s\n' "$pgd" > "${R39_HOME}/.config/containers/systemd/db.container.d/10-data.conf"
printf '[Container]\nVolume=\nVolume=archived:%s\n' "$pgd" > "${r39_dir}/files/quadlets/db.container.d/10-data.conf"
printf '[Container]\nVolume=shadowed:%s\n' "$pgd" > "${r39_dir}/files/quadlets/container.d/10-data.conf"
r39_dropin_home="$R39_HOME"
pg_case "volume 'archived'" archived PG_VERSION "Volume=plain:${pgd}"
pg_case ok shadowed PG_VERSION "Volume=plain:${pgd}"
R39_HOME="$r39_dropin_home"
pg_case ok ondisk PG_VERSION "Volume=plain:${pgd}"
rm -r -- "${r39_dir}/files/quadlets/"{db.container.d,container.d}

# Env files on disk, however they are referenced and quoted. The data is only
# found in /db/pg if PGDATA was read.
# env_case <expected> <env file line> <[Container] line> [data file] [mount path]
env_case() {
  R39_HOME="${TEST_ROOT}/r39-env-$((r39_n + 1))"
  mkdir -p "$R39_HOME"
  printf '%b\n' "$2" > "${R39_HOME}/p%g.env"
  pg_case "$1" plain "${4:-pg/PG_VERSION}" "Volume=plain:${5:-/db}\n$3"
}
r39_found="already has data in volume 'plain'"
env_case "$r39_found" 'PGDATA=/db/pg' 'EnvironmentFile=-%h/p%%g.env'
env_case "$r39_found" 'PGDATA="/db/pg"' 'EnvironmentFile="%h/p%%g.env"'
env_case "$r39_found" "  PGDATA='/db/pg'  # comment\r" 'EnvironmentFile=%h/none.env %h/p%%g.env'
env_case "$r39_found" 'export PGDATA=/db/pg' 'PodmanArgs=--env-file=%h/p%%g.env'
env_case "$r39_found" 'PGDATA=/db/pg' 'PodmanArgs=--env-file %h/p%%g.env'
env_case ok '#PGDATA=/db/pg' 'EnvironmentFile=%h/p%%g.env'
env_case ok 'PGDATA=/db/pg' 'EnvironmentFile=%h/p%%g.env\nEnvironment=PGDATA=/db/new'
# Podman ignores this line, so the default data directory is still in use
env_case "$r39_found" 'export PGDATA=/db/pg' 'EnvironmentFile=%h/p%%g.env' PG_VERSION "$pgd"

# Env files inside files/paths/* archives win over those on disk
cp -- "${r39_dir}/meta/paths.tsv" "${TEST_ROOT}/r39-paths.tsv"
mkdir -p "${TEST_ROOT}/r39-src/sub"
printf 'PGDATA="/db/pg"\n' | tee "${TEST_ROOT}/r39-src/pg.env" > "${TEST_ROOT}/r39-src/sub/pg.env"
tar -czf "${r39_dir}/files/paths/900.tar.gz" -C "${TEST_ROOT}/r39-src" pg.env
tar -czf "${r39_dir}/files/paths/901.tar.gz" -C "${TEST_ROOT}/r39-src" .
printf 'files/paths/900.tar.gz\tfile\t%%h/one/pg.env\nfiles/paths/901.tar.gz\tdir\t%%h/conf/\n' >> "${r39_dir}/meta/paths.tsv"
for r39_env in one/pg.env conf/sub/pg.env; do
  R39_HOME="${TEST_ROOT}/r39-tar-${r39_env%%/*}"
  mkdir -p "$(dirname -- "${R39_HOME}/${r39_env}")"
  printf 'PGDATA=/db/stale\n' > "${R39_HOME}/${r39_env}"
  pg_case "$r39_found" plain pg/PG_VERSION "Volume=plain:/db\nEnvironmentFile=-%h/${r39_env}"
done
# Not in the archived directory, so the copy on disk stays in use
R39_HOME="${TEST_ROOT}/r39-tar-conf"
printf 'PGDATA=/db/pg\n' > "${R39_HOME}/conf/other.env"
pg_case "$r39_found" plain pg/PG_VERSION "Volume=plain:/db\nEnvironmentFile=%h/conf/other.env"
rm -- "${r39_dir}/files/paths/"90[01].tar.gz
mv -- "${TEST_ROOT}/r39-paths.tsv" "${r39_dir}/meta/paths.tsv"

# A referenced .volume missing from the archive is never guessed: it must be on disk
pg_case "needs the Quadlet 'dbdata.volume'" systemd-dbdata PG_VERSION "Volume=dbdata.volume:${pgd}" none
R39_HOME="${TEST_ROOT}/r39-ondisk"
mkdir -p "${R39_HOME}/.config/containers/systemd"
printf '[Volume]\nVolumeName=on-disk\n' > "${R39_HOME}/.config/containers/systemd/dbdata.volume"
pg_case "volume 'on-disk'" on-disk PG_VERSION "Volume=dbdata.volume:${pgd}" none
rpass "existing Postgres data refused before any write across ${r39_n} mount layouts"

# -----------------------------------------------------------------------------
# Restore Test 39b: a raw copy of a Postgres volume at a custom path is skipped
# in favour of the dump, while other volumes are still imported
# -----------------------------------------------------------------------------
mkdir -p "${TEST_ROOT}/r39b-raw/pg"
printf '17\n' > "${TEST_ROOT}/r39b-raw/pg/PG_VERSION"
tar -czf "${r39_dir}/volumes/dbdata.tar.gz" -C "${TEST_ROOT}/r39b-raw" .
awk -F'\t' '$1 != "exclude_volume"' "${r39_dir}/files/stack/backup.spec" > "${TEST_ROOT}/r39b.spec"
printf 'volume\tdbdata\tdbdata\n' >> "${TEST_ROOT}/r39b.spec"
cp -- "${TEST_ROOT}/r39b.spec" "${r39_dir}/files/stack/backup.spec"
# A second database in the same container must not repeat the warning
awk -F'\t' -v OFS='\t' '$1 == "db_postgres" { $2 = "second"; $5 = "second"; print }' "${TEST_ROOT}/r39b.spec" >> "${r39_dir}/files/stack/backup.spec"
cp -- "$(find "${r39_dir}/databases" -name '*.sql.gz')" "${r39_dir}/databases/second.sql.gz"
pg_case ok "" "" "Volume=dbdata.volume:/db\nEnvironment=PGDATA=/db/pg" dbdata
assert_eq "1" "$(grep -c "holds the raw files" <<< "$PG_CASE_OUT")" "raw volume warning shown once"
r39b_log="$(cat "${TEST_ROOT}/r39-${r39_n}-state/imported_volumes.log")"
assert_contains "$r39b_log" "caddydata" "other volumes still imported"
assert_not_contains "$r39b_log" "dbdata" "raw Postgres volume not imported"
rpass "raw Postgres volume at a custom path skipped in favour of its dump"

# -----------------------------------------------------------------------------
# Restore Test 40: queued warnings are shown even when a later step fails
# -----------------------------------------------------------------------------
r40_home="${TEST_ROOT}/r40-home"
mkdir -p "$r40_home"
create_restore_mocks "${r40_home}-bin" "${r40_home}-state"
sed -i '2i [[ "$*" != "--user restart "* || "$*" == *-volume.service ]] || exit 5' "${r40_home}-bin/systemctl"
for r40_flag in "" --verbose; do
  rm -rf -- "${r40_home:?}/.config" "${r40_home:?}/.local"
  if r40_out="$(HOME="$r40_home" PATH="${r40_home}-bin:${PATH}" MOCK_STATE_DIR="${r40_home}-state" \
    "$RESTORE_SCRIPT" ${r40_flag:+"$r40_flag"} "${r38_dir}.tar.age" "$r1_key" 2>&1)"; then
    fail "expected restore to fail when services cannot start"
  fi
  assert_contains "$r40_out" "Quadlet 'web.network' is declared in backup.spec but missing" "warning shown despite step 7 failure"
  assert_not_contains "${r40_out%%"Quadlet 'web.network'"*}" "[3/7]" "warning shown before files are written"
done
rpass "queued warnings are shown before a later step fails"

# -----------------------------------------------------------------------------
# Restore Test 41: directory symlinks already on disk are refused, or replaced
# with --force, and never written through
# -----------------------------------------------------------------------------
r41_dir="${TEST_ROOT}/r41-extract"
r41_home="${TEST_ROOT}/r41-home"
r41_out_dir="${TEST_ROOT}/r41-outside"
mkdir -p "$r41_dir" "${TEST_ROOT}/r41-src/sub/deep" "${r41_home}/.config/stack/site" "${r41_out_dir}/deep"
tar -xf "$r1_archive" -C "$r41_dir"
printf 'restored\n' > "${TEST_ROOT}/r41-src/sub/deep/f"
# No directory entries, so tar alone would follow the link
tar -czf "${r41_dir}/files/paths/000.tar.gz" -C "${TEST_ROOT}/r41-src" ./sub/deep/f
rebuild_checksums "$r41_dir"
tar -cf "${r41_dir}.tar.age" -C "$r41_dir" .
ln -s ../../../../r41-outside "${r41_home}/.config/stack/site/sub"
create_restore_mocks "${r41_dir}-bin" "${r41_dir}-state"

if r41_out="$(HOME="$r41_home" PATH="${r41_dir}-bin:${PATH}" MOCK_STATE_DIR="${r41_dir}-state" "$RESTORE_SCRIPT" "${r41_dir}.tar.age" "$r1_key" 2>&1)"; then
  fail "expected on-disk directory symlink to be refused without --force"
fi
assert_contains "$r41_out" "Refusing to extract directory through symlink without --force: ${r41_home}/.config/stack/site/sub" "on-disk directory symlink refused"
assert_file_missing "${r41_home}/.config/stack/backup.spec" "refusal must not write files"
HOME="$r41_home" PATH="${r41_dir}-bin:${PATH}" MOCK_STATE_DIR="${r41_dir}-state" "$RESTORE_SCRIPT" --force "${r41_dir}.tar.age" "$r1_key" >/dev/null
[[ ! -L "${r41_home}/.config/stack/site/sub" ]] || fail "--force must replace the directory symlink"
assert_eq "restored" "$(cat "${r41_home}/.config/stack/site/sub/deep/f")" "file restored into a real directory"
[[ -d "${r41_out_dir}/deep" ]] || fail "--force must leave the symlink target alone"
assert_file_missing "${r41_out_dir}/deep/f" "--force must not write through the symlink"
rpass "on-disk directory symlinks refused, or replaced with --force"

# -----------------------------------------------------------------------------
# Restore Test 42: Quadlet drop-ins roundtrip, and existing ones are protected
# -----------------------------------------------------------------------------
r42_home="${TEST_ROOT}/r42-home"
r42_q="${r42_home}/.config/containers/systemd"
mkdir -p "$r42_home"
create_restore_mocks "${r42_home}-bin" "${r42_home}-state"
r42_restore() {
  HOME="$r42_home" PATH="${r42_home}-bin:${PATH}" MOCK_STATE_DIR="${r42_home}-state" "$RESTORE_SCRIPT" "$@" "$t12_bundle" "$r1_key" 2>&1
}
r42_out="$(r42_restore)" || fail "drop-in restore failed: ${r42_out}"
diff -r "${t12_extract}/files/quadlets" "$r42_q" || fail "restored Quadlets differ from the archive"
assert_eq "640" "$(stat -c '%a' "${r42_q}/web-app.container.d/10 same.conf")" "drop-in mode preserved"
assert_eq "644" "$(stat -c '%a' "${r42_q}/web-app.container.d/30-mask.conf")" "masked drop-in mode"

# Only a drop-in exists on disk
rm -rf -- "${r42_home:?}/.config" "${r42_home:?}/.local"
mkdir -p "${r42_q}/web-app.container.d"
printf 'mine\n' > "${r42_q}/web-app.container.d/10 same.conf"
printf 'extra\n' > "${r42_q}/web-app.container.d/99-extra.conf"
if r42_out="$(r42_restore)"; then fail "expected existing drop-in to be refused without --force"; fi
assert_contains "$r42_out" "Refusing to overwrite existing Quadlet without --force: ${r42_q}/web-app.container.d/10 same.conf" "existing drop-in refused"
assert_file_missing "${r42_q}/web-app.container" "refusal must not write Quadlets"
r42_out="$(r42_restore --force)" || fail "forced drop-in restore failed: ${r42_out}"
assert_eq "# web-app.container.d" "$(cat "${r42_q}/web-app.container.d/10 same.conf")" "--force replaces the drop-in"
assert_eq "extra" "$(cat "${r42_q}/web-app.container.d/99-extra.conf")" "drop-ins not in the archive are kept"

# A symlinked drop-in directory is never written through
rm -rf -- "${r42_home:?}/.config" "${r42_home:?}/.local"
mkdir -p "$r42_q" "${TEST_ROOT}/r42-outside"
ln -s "${TEST_ROOT}/r42-outside" "${r42_q}/web-app.container.d"
if r42_out="$(r42_restore)"; then fail "expected symlinked drop-in directory to be refused"; fi
assert_contains "$r42_out" "through symlink without --force: ${r42_q}/web-app.container.d" "symlinked drop-in directory refused"
r42_out="$(r42_restore --force)" || fail "forced restore over symlinked drop-ins failed: ${r42_out}"
[[ ! -L "${r42_q}/web-app.container.d" ]] || fail "--force must replace the drop-in directory symlink"
assert_file_exists "${r42_q}/web-app.container.d/10 same.conf"
assert_eq "" "$(ls -A "${TEST_ROOT}/r42-outside")" "--force must not write through the symlink"
rpass "Quadlet drop-ins roundtrip; existing ones refused, or replaced with --force"

# -----------------------------------------------------------------------------
# Restore Test 43: a rerun after step 7 failed only repeats step 7
# -----------------------------------------------------------------------------
r43_dir="${TEST_ROOT}/r43-extract"
r43_vol="${TEST_ROOT}/r43-vol"
mkdir -p "$r43_dir"
tar -xf "$t5_bundle" -C "$r43_dir"
printf '[Container]\nVolume=dbdata.volume:/var/lib/postgresql/data\n' > "${r43_dir}/files/quadlets/db.container"
printf '[Volume]\nVolumeName=pg\n' > "${r43_dir}/files/quadlets/dbdata.volume"
rebuild_checksums "$r43_dir"
tar -cf "${r43_dir}.tar.age" -C "$r43_dir" .
r43_marker="${TEST_ROOT}/r43-home/.cache/stack/stack-restore.resume"

# r43_run <expected exit code> [restore args]: one run with fresh mock logs
r43_run() {
  local expect="$1" rc=0
  shift
  rm -rf -- "${r43_dir}-state"
  create_restore_mocks "${r43_dir}-bin" "${r43_dir}-state"
  mkdir -p "${TEST_ROOT}/r43-home"
  r43_out="$(HOME="${TEST_ROOT}/r43-home" PATH="${r43_dir}-bin:${PATH}" MOCK_STATE_DIR="${r43_dir}-state" \
    MOCK_EXISTING_VOLUME=pg MOCK_VOLUME_DIR="$r43_vol" "$RESTORE_SCRIPT" "$@" "${R43_ARCHIVE:-${r43_dir}.tar.age}" "$r1_key" 2>&1)" || rc=$?
  assert_eq "$expect" "$rc" "restore exit code: ${r43_out}"
}
# r43_fail_late: a new home whose restore stopped at step 7, with its data loaded
r43_fail_late() {
  rm -rf -- "${TEST_ROOT}/r43-home" "$r43_vol"
  mkdir -p "$r43_vol"
  MOCK_FAIL_UNIT=caddy.service r43_run 1
  assert_contains "$r43_out" "run the same command again without --force" "late failure says how to finish"
  assert_not_contains_file "${r43_dir}-state/systemctl.log" "stack-backup.timer" "timer stays off after a late failure"
  assert_eq "600" "$(stat -c '%a' "$r43_marker")" "resume file mode"
  touch "${r43_vol}/PG_VERSION"
}

r43_fail_late
r43_quadlet="${TEST_ROOT}/r43-home/.config/containers/systemd/caddy.container"
printf '# fixed by hand\n' > "$r43_quadlet"
MOCK_FAIL_UNIT=caddy.service r43_run 1 # still broken: can be repeated
r43_run 0
assert_contains "$r43_out" "steps 3 to 6 are skipped" "rerun says what it skips"
assert_eq "# fixed by hand" "$(cat "$r43_quadlet")" "rerun keeps files fixed by hand"
assert_file_missing "${r43_dir}-state/imported_volumes.log" "rerun must not import volumes"
assert_file_missing "${r43_dir}-state/exec_calls.log" "rerun must not load dumps"
r43_log="$(cat "${r43_dir}-state/systemctl.log")"
assert_contains "$r43_log" "[start] [db.service]" "rerun starts the database if stopped"
assert_not_contains "$r43_log" "[restart] [db.service]" "rerun must not restart the database"
assert_contains "$r43_log" "caddy.service]" "rerun starts the remaining services"
assert_contains "$r43_log" "[enable] [--now] [stack-backup.timer]" "rerun enables the backup timer"
assert_file_missing "$r43_marker" "finished restore forgets the late failure"
r43_run 1
assert_contains "$r43_out" "Refusing to overwrite" "a finished restore is not repeated"

# Failed checks can be repeated the same way
rm -rf -- "${TEST_ROOT}/r43-home" "$r43_vol"
mkdir -p "$r43_vol"
MOCK_UNHEALTHY_CONTAINER=caddy r43_run 1
touch "${r43_vol}/PG_VERSION"
r43_run 0
assert_contains "$r43_out" "steps 3 to 6 are skipped" "rerun after failed checks"

# --force never resumes, and says how to
r43_fail_late
r43_run 1 --force
assert_contains "$r43_out" "already has data in volume 'pg'" "--force still protects the data"
assert_contains "$r43_out" "run this again without --force" "--force refusal mentions the rerun"
assert_file_exists "$r43_marker" "a refusal changes nothing"

# Anything else than the same backup with its restored data starts over
r43_not_resumed() {
  r43_run 1
  assert_contains "$r43_out" "Refusing to overwrite" "$1"
  assert_file_missing "${r43_dir}-state/systemctl.log" "$1: no services touched"
}
rm -- "${r43_vol}/PG_VERSION"
r43_not_resumed "database removed"
touch "${r43_vol}/PG_VERSION"
MOCK_VOLUME_CREATED=2 r43_not_resumed "volume recreated"
printf 'other\n' > "${r43_dir}/files/quadlets/other.container"
rebuild_checksums "$r43_dir"
tar -cf "${r43_dir}-other.tar.age" -C "$r43_dir" .
R43_ARCHIVE="${r43_dir}-other.tar.age" r43_not_resumed "different backup"
rm -- "${r43_vol}/PG_VERSION"
MOCK_FAIL_UNIT=db.service r43_run 1 --force
assert_file_missing "$r43_marker" "a new restore that fails earlier cannot be resumed"
rpass "a rerun after a late failure only repeats step 7, for the same backup and data"

# -----------------------------------------------------------------------------
# Restore Test 44: roles, volume owner and stack-restore.sh are put back, and
# archives from older runners without them still restore
# -----------------------------------------------------------------------------
# r44_run <expected exit code> <extracted archive> [restore args]: restore it,
# with fresh mock logs, into $R44_HOME or a new home
r44_run() {
  local expect="$1" dir="$2" rc=0
  shift 2
  r44_state="${TEST_ROOT}/r44-state"
  r44_home="${R44_HOME:-${TEST_ROOT}/r44-home}"
  rm -rf -- "$r44_state" "${TEST_ROOT}/r44-home"
  mkdir -p "$r44_home"
  create_restore_mocks "${TEST_ROOT}/r44-bin" "$r44_state"
  rebuild_checksums "$dir"
  tar -cf "${dir}.tar.age" -C "$dir" .
  r44_out="$(HOME="$r44_home" PATH="${TEST_ROOT}/r44-bin:${PATH}" MOCK_STATE_DIR="$r44_state" \
    "$RESTORE_SCRIPT" "$@" "${dir}.tar.age" "$r1_key" 2>&1)" || rc=$?
  assert_eq "$expect" "$rc" "restore exit code: ${r44_out}"
}

r44_dir="${TEST_ROOT}/r44-extract"
cp -r -- "$t14_extract" "$r44_dir"
r44_run 0 "$r44_dir"
r44_sql="${r44_state}/exec_i_all.log"
assert_contains "$(cat "$r44_sql")" "CREATE ROLE web;" "roles loaded"
(( $(line_of "$r44_sql" "CREATE ROLE web;") < $(line_of "$r44_sql" "MOCK-DUMP:db") )) || fail "roles must be loaded before the dump"
assert_not_contains "$(sed '/MOCK-DUMP:db/,$d' "$r44_sql" | grep -m1 '^---')" "ON_ERROR_STOP" "existing roles must not stop the restore"
assert_not_contains_file "${r44_home}/.cache/stack/stack-restore.log" "SCRAM-MOCK-HASH" "password hash leaked to log"
r44_log="${r44_state}/podman.log"
assert_contains "$(cat "$r44_log")" "[unshare] [chown] [--] [1000:1001] [/mock/volumes/caddydata/_data]" "volume owner set"
assert_contains "$(cat "$r44_log")" "[unshare] [chmod] [--] [2750] [/mock/volumes/caddydata/_data]" "volume mode set"
(( $(line_of "$r44_log" "[volume] [import]") < $(line_of "$r44_log" "[chown]") )) || fail "owner must be set after the import"
(( $(line_of "$r44_log" "[chown]") < $(line_of "$r44_log" "[chmod]") )) || fail "mode must be set after the owner"
cmp -- "${REPO_ROOT}/scripts/stack-restore.sh" "${r44_home}/.local/bin/stack-restore.sh" || fail "stack-restore.sh must be installed"
assert_eq "700" "$(stat -c '%a' "${r44_home}/.local/bin/stack-restore.sh")" "stack-restore.sh mode"

# A copy already on the server is kept
R44_HOME="${TEST_ROOT}/r44-kept"
mkdir -p "${R44_HOME}/.local/bin"
printf 'mine\n' > "${R44_HOME}/.local/bin/stack-restore.sh"
r44_run 0 "$r44_dir"
assert_eq "mine" "$(cat "${R44_HOME}/.local/bin/stack-restore.sh")" "existing stack-restore.sh kept"
R44_HOME=""

# The image creates only one database, so the others are created first
MOCK_PG_MISSING_DB=api_prod r44_run 0 "$r44_dir"
assert_file_exists "${r44_state}/created-db"

printf '0:0 755; x\n' > "${r44_dir}/volumes/caddydata.owner"
r44_run 1 "$r44_dir"
assert_contains "$r44_out" "Invalid owner and mode" "bad owner refused"

rm -- "${r44_dir}/volumes/caddydata.owner" "${r44_dir}/databases/main.roles.gz" "${r44_dir}/bin/stack-restore.sh"
r44_run 0 "$r44_dir"
assert_not_contains "$(cat "${r44_state}/podman.log")" "[chown]" "no owner in an older archive"
rpass "roles, volume owner and stack-restore.sh restored; older archives still work"

# -----------------------------------------------------------------------------
# Restore Test 45: command database services restart once their data is loaded
# -----------------------------------------------------------------------------
r45_dir="${TEST_ROOT}/r45-extract"
cp -r -- "$t7_extract" "$r45_dir"
printf 'db_cmd_ready\thook\t/bin/check\n' >> "${r45_dir}/files/stack/backup.spec"
r44_run 0 "$r45_dir"
r45_events="$(grep -n 'exec -i reg-c\|restart reg.service\|/bin/check' "${r44_state}/events.log" | sed 's/^[0-9]*://')"
assert_eq "systemctl --user restart reg.service
podman exec reg-c /bin/check
podman exec -i reg-c /bin/true
systemctl --user restart reg.service
podman exec reg-c /bin/check" "$r45_events" "service restarted after its data was loaded, then waited for"

# Without a volume or folder that outlives the container, a restart loses the data
for r45_mounts in "" "volume:$(printf 'a%.0s' {1..64})\\n"; do
  MOCK_MOUNTS="$r45_mounts" r44_run 0 "$r45_dir"
  assert_eq "1" "$(grep -c 'restart reg.service' "${r44_state}/events.log")" "container-only database not restarted"
  assert_contains "$r44_out" "is only inside the container" "container-only database reported"
done
rpass "command database services restart after their data is loaded"

# -----------------------------------------------------------------------------
# Restore Test 45b: data in a volume is only replaced with --force, as a whole,
# while the services that run are stopped
# -----------------------------------------------------------------------------
r45b_vol="${TEST_ROOT}/r45b-vol"
mkdir -p "$r45b_vol"
export MOCK_EXISTING_VOLUME=caddydata MOCK_VOLUME_DIR="$r45b_vol"
r44_run 0 "$r44_dir"
assert_not_contains "$(cat "${r44_state}/events.log")" "volume rm" "an empty volume is used as it is"

printf 'newer\n' > "${r45b_vol}/.hidden"
r44_run 1 "$r44_dir"
assert_contains "$r44_out" "Refusing to replace the data in volume 'caddydata' without --force" "data in a volume refused"
assert_file_missing "${r44_home}/.config" "refusal must not write files"
assert_file_missing "${r44_state}/systemctl.log" "refusal must not touch services"

MOCK_VOLUME_USERS='caddy\nother\n' r44_run 1 "$r44_dir" --force
assert_contains "$r44_out" "container 'other', which is not in this backup, uses it" "volume of another container refused"
assert_file_missing "${r44_home}/.config" "refusal must not write files"

MOCK_VOLUME_USERS='caddy\n' MOCK_ACTIVE_UNITS="caddy.service db.service" r44_run 0 "$r44_dir" --force
r45b_events="$(grep -E ' stop |volume (rm|import)|restart caddydata-volume' "${r44_state}/events.log")"
assert_eq "systemctl --user stop db.service caddy.service
podman volume rm caddydata
systemctl --user restart caddydata-volume.service
podman volume import caddydata -" "$r45b_events" "running services stopped, then the volume replaced"

# On a new server there is nothing to stop or remove, with --force too
unset MOCK_EXISTING_VOLUME MOCK_VOLUME_DIR
r44_run 0 "$r44_dir" --force
assert_not_contains "$(cat "${r44_state}/events.log")" " stop " "services that don't run are not stopped"
assert_not_contains "$(cat "${r44_state}/events.log")" "volume rm" "no volume to remove"
rpass "data in a volume refused without --force, and replaced as a whole with it"

# -----------------------------------------------------------------------------
# Restore Test 45c: owners in backup paths are put back as containers see them;
# older archives without them are still extracted as this user
# -----------------------------------------------------------------------------
r45c_dir="${TEST_ROOT}/r45c-extract"
mkdir -p "$r45c_dir"
tar -xf "$r1_archive" -C "$r45c_dir"
rm -f -- "${r45c_dir}/files/paths/"*.owners
r44_run 0 "$r45c_dir"
assert_not_contains "$(cat "${r44_state}/podman.log")" "[unshare] [tar]" "older archive extracted as this user"
: > "${r45c_dir}/files/paths/000.owners"
r44_run 0 "$r45c_dir"
assert_contains "$(cat "${r44_state}/podman.log")" "[unshare] [tar] [--numeric-owner] [--same-owner] [-xzpf]" "owners put back"
assert_file_exists "${r44_home}/.config/stack/site/index.html"

# A link in a folder that only its container user can read is still found
R44_HOME="${TEST_ROOT}/r45c-home"
mkdir -p "${TEST_ROOT}/r45c-src/sub" "${R44_HOME}/.config/stack/site" "${TEST_ROOT}/r45c-outside"
printf 'restored\n' > "${TEST_ROOT}/r45c-src/sub/f"
tar -czf "${r45c_dir}/files/paths/000.tar.gz" -C "${TEST_ROOT}/r45c-src" ./sub/f
ln -s ../../../../r45c-outside "${R44_HOME}/.config/stack/site/sub"
r44_run 1 "$r45c_dir"
assert_contains "$r44_out" "Refusing to extract directory through symlink without --force: ${R44_HOME}/.config/stack/site/sub" "link on disk refused"
assert_contains "$(cat "${r44_state}/podman.log")" "[unshare] [find] [${R44_HOME}/.config/stack/site]" "links looked up as containers see them"
r44_run 0 "$r45c_dir" --force
assert_file_missing "${TEST_ROOT}/r45c-outside/f" "--force must not write through the link"
assert_eq "restored" "$(cat "${R44_HOME}/.config/stack/site/sub/f")" "file restored into a real folder"
R44_HOME=""
rpass "owners in backup paths restored; older archives extracted as before"

# -----------------------------------------------------------------------------
# Restore Test 46: volumes with symlinks that lead above their top folder, which
# 'podman volume import' refuses, are extracted with tar; others still imported
# -----------------------------------------------------------------------------
r46_dir="${TEST_ROOT}/r46-extract"
r46_src="${TEST_ROOT}/r46-src"
r46_vol="${TEST_ROOT}/r46-vol"
# r46_run <expected exit code> <import | tar | none> <link name> <target>
r46_run() {
  local expect="$1" how="$2"
  rm -rf -- "$r46_src" "$r46_vol" "$r46_dir"
  mkdir -p "${r46_src}/a/b" "$r46_vol"
  cp -r -- "$t14_extract" "$r46_dir"
  printf 'data\n' > "${r46_src}/a/f"
  ln -s -- "$4" "${r46_src}/$3"
  tar -czf "${r46_dir}/volumes/caddydata.tar.gz" -C "$r46_src" --transform 's|^\./||' ${R46_TAR_ARGS[@]+"${R46_TAR_ARGS[@]}"} .
  MOCK_VOLUME_DIR="$r46_vol" r44_run "$expect" "$r46_dir"
  if [[ "$how" == import ]]; then
    assert_file_exists "${r44_state}/imported_volumes.log" "link '$3' -> '$4' should be imported by Podman"
  else
    assert_file_missing "${r44_state}/imported_volumes.log" "link '$3' -> '$4' must not go to podman volume import"
  fi
  if [[ "$how" == tar ]]; then
    assert_eq "$4" "$(readlink -- "${r46_vol}/$3")" "link restored unchanged"
    assert_eq "data" "$(cat "${r46_vol}/a/f")" "volume files restored"
  fi
}
r46_run 0 import top a/f
r46_run 0 import top /etc/hostname
r46_run 0 import a/b/l ../../a/f
r46_run 0 import 'a/with space' ../a/f
r46_run 0 tar top ../x
r46_run 0 tar a/b/l ../../../x
r46_run 0 tar a/l ../a/../../x
r46_run 0 tar 'a/with space' ../../x
r46_run 0 tar 'a/x -> y' ../../x
r46_run 0 tar top /../../x
(( $(line_of "${r44_state}/podman.log" "[unshare] [tar]") < $(line_of "${r44_state}/podman.log" "[chown]") )) \
  || fail "the owner of the top folder must be set after the files"

# An entry below a symlink of the same archive is refused before any write
printf 'x\n' > "${TEST_ROOT}/r46-evil"
R46_TAR_ARGS=(--transform 's|.*r46-evil$|top/evil|' -P "${TEST_ROOT}/r46-evil")
r46_run 1 none top ../x
assert_contains "$r44_out" "Unsafe entry below symlink 'top'" "write through a symlink refused"
assert_eq "" "$(ls -A "$r46_vol")" "refusal must not write to the volume"
assert_file_missing "${r44_home}/.config/stack/backup.spec" "refusal must not write files"
rpass "volumes with symlinks leading above their top folder restored with tar"

# -----------------------------------------------------------------------------
# Restore Test 47: backup paths that are links, and unusual file names, roundtrip
# -----------------------------------------------------------------------------
r47_src="${TEST_ROOT}/r47-src"
r47_q="${r47_src}/.config/containers/systemd"
setup_base_home "$r47_src"
create_mocks "${r47_src}-bin" "${r47_src}-state"
mkdir -p "${r47_src}/real/folder" "${r47_q}/app.container.d"
printf 'settings\n' > "${r47_src}/real/settings-v2.conf"
chmod 640 "${r47_src}/real/settings-v2.conf"
printf 'page\n' > "${r47_src}/real/folder/page"
ln -s page "${r47_src}/real/folder/inner"
ln -s real/settings-v2.conf "${r47_src}/settings.conf"
ln -s real/folder "${r47_src}/folder"
ln -s /etc/passwd "${r47_src}/not-mine"
printf 'A=1\n' > "${r47_src}/.config/stack/app..env"
printf '[Container]\nImage=localhost:5000/team/app:1.2\n' > "${r47_q}/app.container"
printf '# odd\n' > "${r47_q}/app.container.d/"'10-a\nb.conf'
cat > "${r47_src}/.config/stack/backup.spec" <<'EOF'
schema	1
remote	backups
include_rclone_conf	true
service	app	reg-c	localhost:5000/team/app:1.2
env_file	%h/.config/stack/app..env
path	%h/folder
path	%h/not-mine
path	%h/settings.conf
unit	app.container
EOF
HOME="$r47_src" PATH="${r47_src}-bin:${PATH}" MOCK_STATE_DIR="${r47_src}-state" "$BACKUP_SCRIPT" >/dev/null
r47_archive="$(find "${r47_src}-state/remote/backups/test-bucket/backups" -type f -name 'stack-*.tar.age')"
if (( EUID != 0 )); then
  r47_list="$(tar -tf "$r47_archive")"
  assert_contains "$r47_list" "files/paths/000.owners" "owners of a linked folder saved"
  assert_not_contains "$r47_list" "files/paths/001.owners" "the owner of a link's target decides, not that of the link"
fi

r47_home="${TEST_ROOT}/r47-home"
mkdir -p "$r47_home"
create_restore_mocks "${r47_home}-bin" "${r47_home}-state"
r47_out="$(HOME="$r47_home" PATH="${r47_home}-bin:${PATH}" MOCK_STATE_DIR="${r47_home}-state" \
  "$RESTORE_SCRIPT" "$r47_archive" "$r1_key" 2>&1)" || fail "restore of links and unusual names failed: ${r47_out}"
[[ -f "${r47_home}/settings.conf" && ! -L "${r47_home}/settings.conf" ]] || fail "expected a linked file to be restored as a file"
assert_eq "settings" "$(cat "${r47_home}/settings.conf")" "content of a linked file restored"
assert_eq "640" "$(stat -c '%a' "${r47_home}/settings.conf")" "mode of a linked file restored"
assert_eq "page" "$(cat "${r47_home}/folder/page")" "content of a linked folder restored"
assert_eq "page" "$(readlink "${r47_home}/folder/inner")" "a link inside a folder stays a link"
assert_eq "A=1" "$(cat "${r47_home}/.config/stack/app..env")" "env file with two dots in its name restored"
assert_eq "# odd" "$(cat "${r47_home}/.config/containers/systemd/app.container.d/"'10-a\nb.conf')" "drop-in with a backslash in its name restored"
rpass "backup paths that are links, and unusual file names, roundtrip"

# A damaged file with an escaped name is still noticed, and so is an unsafe name
r47_dir="${TEST_ROOT}/r47-extract"
mkdir -p "$r47_dir"
tar -xf "$r47_archive" -C "$r47_dir"
cp -- "${r47_dir}/meta/checksums.sha256" "${TEST_ROOT}/r47-sums"
r47_refused() {
  local out
  tar -cf "${TEST_ROOT}/r47-bad.tar.age" -C "$r47_dir" .
  rm -rf -- "${r47_home:?}" && mkdir "$r47_home"
  if out="$(HOME="$r47_home" PATH="${r47_home}-bin:${PATH}" MOCK_STATE_DIR="${r47_home}-state" \
    "$RESTORE_SCRIPT" "${TEST_ROOT}/r47-bad.tar.age" "$r1_key" 2>&1)"; then
    fail "expected to be refused: $2"
  fi
  assert_contains "$out" "$1" "$2"
  assert_file_missing "${r47_home}/.config/stack" "nothing written: $2"
}
printf 'changed\n' > "${r47_dir}/files/quadlets/app.container.d/"'10-a\nb.conf'
r47_refused "FAILED" "changed file with an escaped name"
printf '# odd\n' > "${r47_dir}/files/quadlets/app.container.d/"'10-a\nb.conf'
for r47_name in '../a\\b' 'files/a\tb'; do
  { cat "${TEST_ROOT}/r47-sums"; printf '\\%064d  %s\n' 0 "$r47_name"; } > "${r47_dir}/meta/checksums.sha256"
  r47_refused "meta/checksums.sha256:" "checksum name ${r47_name}"
done
rpass "escaped checksum names are verified, and unsafe or malformed ones refused"

printf '\nAll %d restore test(s) passed.\n' "$RESTORE_PASS_COUNT"
