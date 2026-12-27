#!/usr/bin/env bash
# =============================================================================
# tests/backup_restore_test.sh — Mock-binary tests for stack-backup.sh
#
# Runs scripts/stack-backup.sh against temporary $HOME directories and mock
# podman, age, and rclone binaries in PATH. Requires only stock shell tools.
# =============================================================================

set -euo pipefail
umask 077

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BACKUP_SCRIPT="${REPO_ROOT}/scripts/stack-backup.sh"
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
    printf 'MOCK-DUMP:%s\n' "$container"
    ;;
  volume)
    if [[ "${2:-}" == "export" ]]; then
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
t6_api_key="images/api-${t6_api_sha}.oci.tar.age"
t6_blog_key="images/blog-${t6_blog_sha}.oci.tar.age"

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

if t8_out="$(HOME="$t8_home" PATH="${t8_bin}:${PATH}" MOCK_STATE_DIR="$t8_state" MOCK_FAIL_VOLUME_EXPORT=1 "$BACKUP_SCRIPT" 2>&1)"; then
  fail "expected failure when volume export fails"
fi
assert_contains "$t8_out" "simulated volume export failure" "failure tail dumped to stderr"
pass "failure dumps stack-backup.log tail"

printf '\nAll %d backup test(s) passed.\n' "$PASS_COUNT"
