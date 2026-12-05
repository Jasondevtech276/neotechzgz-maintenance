#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${RUNNER_TEMP:-/tmp}/neotechzgz-local-restore-drill"
mkdir -p "$WORK"
chmod 700 "$WORK"

cleanup() {
  set +e
  (cd "$ROOT" && supabase stop --no-backup >/dev/null 2>&1)
  rm -rf "$WORK"
}
trap cleanup EXIT HUP INT TERM

redact() {
  sed -E \
    -e 's/(sb_(publishable|secret)_[A-Za-z0-9_-]+)/[REDACTED]/g' \
    -e 's/(eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)/[REDACTED]/g'
}

start_stack() {
  local log_file="$1"
  if ! (cd "$ROOT" && supabase start) >"$log_file" 2>&1; then
    echo "::error::Local Supabase failed to start. Sanitized diagnostics:"
    tail -n 50 "$log_file" | redact >&2
    return 1
  fi
}

get_local_keys() {
  local output="$WORK/status.env"
  (cd "$ROOT" && supabase status -o env) >"$output"
  chmod 600 "$output"
  API_URL="$(sed -n 's/^API_URL=//p' "$output" | tail -n 1 | sed 's/^"//; s/"$//')"
  ANON_KEY="$(sed -n 's/^ANON_KEY=//p' "$output" | tail -n 1 | sed 's/^"//; s/"$//')"
  DB_URL="postgresql://postgres:postgres@127.0.0.1:54322/postgres"
  test -n "$API_URL"
  test -n "$ANON_KEY"
}

pg_container() {
  docker run --rm --network host \
    --volume "$WORK:/work" \
    --env DB_URL="$DB_URL" \
    postgres:17-bookworm "$@"
}

echo "Supabase CLI: $(supabase --version)"
docker version --format 'Docker server: {{.Server.Version}}'
start_stack "$WORK/start-1.log"
get_local_keys

(cd "$ROOT" && supabase db reset --local) >"$WORK/db-reset-1.log" 2>&1 || {
  echo "::error::Migrations failed on the first disposable Supabase stack."
  tail -n 50 "$WORK/db-reset-1.log" | redact >&2
  exit 1
}

pg_container psql "$DB_URL" -X -v ON_ERROR_STOP=1 <<'SQL'
INSERT INTO maintenance_drill.records (record_id, record_key, owner_id, payload) VALUES
('11111111-1111-4111-8111-111111111111', 'fixture-001', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', '{"kind":"synthetic","value":17}'),
('22222222-2222-4222-8222-222222222222', 'fixture-002', 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', '{"kind":"synthetic","value":29}'),
('33333333-3333-4333-8333-333333333333', 'fixture-003', 'cccccccc-cccc-4ccc-8ccc-cccccccccccc', '{"kind":"synthetic","value":43}');
SQL

source_major="$(pg_container psql "$DB_URL" -XAtqc 'SHOW server_version_num')"
test "$((source_major / 10000))" -eq 17
source_checksum="$(pg_container psql "$DB_URL" -XAtqc "SELECT md5(string_agg(record_id::text || record_key || payload::text, '' ORDER BY record_id)) FROM maintenance_drill.records")"
source_count="$(pg_container psql "$DB_URL" -XAtqc 'SELECT count(*) FROM maintenance_drill.records')"
test "$source_count" = "3"

# Data-only archive: the schema/RLS policy is recreated from the version-controlled migration.
pg_container pg_dump --format=custom --data-only --no-owner --no-acl \
  --schema=maintenance_drill --file=/work/restore-drill.dump "$DB_URL"
test -s "$WORK/restore-drill.dump"
pg_container pg_restore --list /work/restore-drill.dump >/dev/null

# Destroy the first disposable stack, start a clean one, and replay migrations.
(cd "$ROOT" && supabase stop --no-backup) >"$WORK/stop-1.log" 2>&1
start_stack "$WORK/start-2.log"
get_local_keys
(cd "$ROOT" && supabase db reset --local) >"$WORK/db-reset-2.log" 2>&1 || {
  echo "::error::Migrations failed on the clean restore target."
  tail -n 50 "$WORK/db-reset-2.log" | redact >&2
  exit 1
}

pg_container pg_restore --exit-on-error --no-owner --no-acl \
  --dbname="$DB_URL" /work/restore-drill.dump

target_count="$(pg_container psql "$DB_URL" -XAtqc 'SELECT count(*) FROM maintenance_drill.records')"
target_checksum="$(pg_container psql "$DB_URL" -XAtqc "SELECT md5(string_agg(record_id::text || record_key || payload::text, '' ORDER BY record_id)) FROM maintenance_drill.records")"
rls_enabled="$(pg_container psql "$DB_URL" -XAtqc "SELECT relrowsecurity FROM pg_class WHERE oid='maintenance_drill.records'::regclass")"
policy_count="$(pg_container psql "$DB_URL" -XAtqc "SELECT count(*) FROM pg_policies WHERE schemaname='maintenance_drill' AND tablename='records'")"

test "$target_count" = "$source_count"
test "$target_checksum" = "$source_checksum"
test "$rls_enabled" = "t"
test "$policy_count" = "1"

curl --fail --silent --show-error \
  -H "apikey: $ANON_KEY" "$API_URL/auth/v1/health" >/dev/null
curl --fail --silent --show-error \
  -H "apikey: $ANON_KEY" "$API_URL/storage/v1/status" >/dev/null

echo "PASS: clean Supabase local restore"
echo "PostgreSQL major: 17"
echo "Restored synthetic rows: $target_count"
echo "Synthetic checksum: $target_checksum"
echo "RLS enabled: $rls_enabled; policies: $policy_count"
echo "Auth and Storage local health endpoints: OK"
echo "No production secrets, database URLs, or backup artifacts were persisted."
