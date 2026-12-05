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
  case "$API_URL" in
    http://127.0.0.1:*|http://localhost:*) ;;
    *) echo "::error::Refusing non-local Supabase API URL."; exit 1 ;;
  esac
}

pg_container() {
  docker run --rm --interactive --network host \
    --user "$(id -u):$(id -g)" \
    --volume "$WORK:/work:rw" \
    --volume "$ROOT/scripts:/scripts:ro" \
    --env DB_URL="$DB_URL" \
    --env HOME=/tmp \
    postgres:17-bookworm "$@"
}

echo "Supabase CLI: $(supabase --version)"
docker version --format 'Docker server: {{.Server.Version}}'
echo "Starting first disposable Supabase stack..."
start_stack "$WORK/start-1.log"
get_local_keys
echo "Local API endpoint validated (localhost only)."
echo "Checking local PostgreSQL readiness..."
ready=0
for _ in $(seq 1 30); do
  if pg_container pg_isready --dbname="$DB_URL" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done
if [ "$ready" -ne 1 ]; then
  echo "::error::Local PostgreSQL was not ready after 60 seconds."
  docker ps --format 'table {{.Names}}\t{{.Status}}' | head -n 40
  tail -n 40 "$WORK/start-1.log" | redact >&2
  exit 1
fi
echo "Local PostgreSQL is accepting connections."

echo "Applying synthetic fixture migrations to disposable source stack..."
(cd "$ROOT" && supabase db reset --local) >"$WORK/db-reset-1.log" 2>&1 || {
  echo "::error::Migrations failed on the first disposable Supabase stack."
  tail -n 50 "$WORK/db-reset-1.log" | redact >&2
  exit 1
}

pg_container psql "$DB_URL" -X -v ON_ERROR_STOP=1 -c "
INSERT INTO maintenance_drill.records (record_id, record_key, owner_id, payload) VALUES
('11111111-1111-4111-8111-111111111111', 'fixture-001', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', '{\"kind\":\"synthetic\",\"value\":17}'::jsonb),
('22222222-2222-4222-8222-222222222222', 'fixture-002', 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', '{\"kind\":\"synthetic\",\"value\":29}'::jsonb),
('33333333-3333-4333-8333-333333333333', 'fixture-003', 'cccccccc-cccc-4ccc-8ccc-cccccccccccc', '{\"kind\":\"synthetic\",\"value\":43}'::jsonb);"

echo "Inserting and validating synthetic rows..."
source_major="$(pg_container psql "$DB_URL" -XAtqc 'SHOW server_version_num')"
echo "Synthetic source PostgreSQL major: $((source_major / 10000))"
test "$((source_major / 10000))" -eq 17
source_count="$(pg_container psql "$DB_URL" -XAtqc 'SELECT count(*) FROM maintenance_drill.records')"
echo "Synthetic source row count: $source_count"
if [[ ! "$source_count" =~ ^3$ ]]; then
  echo "::error::Expected exactly 3 synthetic source records; got: $source_count"
  pg_container psql "$DB_URL" -X -c 'TABLE maintenance_drill.records' >&2 || true
  exit 1
fi

source_checksum="$(pg_container psql "$DB_URL" -XAtqc "SELECT md5(coalesce(string_agg(record_id::text || '|' || record_key || '|' || payload::text, E'\n' ORDER BY record_id), '')) FROM maintenance_drill.records")"
echo "Synthetic source checksum length: ${#source_checksum}"
if [[ ! "$source_checksum" =~ ^[0-9a-f]{32}$ ]]; then
  echo "::error::Synthetic source checksum did not produce an MD5 digest."
  pg_container psql "$DB_URL" -X -c 'TABLE maintenance_drill.records' >&2 || true
  exit 1
fi

echo "Fingerprinting source catalog, Auth, roles, extensions, and application data..."
pg_container psql "$DB_URL" -XAt -f /scripts/restore-catalog-fingerprint.sql | sort > "$WORK/source-catalog-fingerprint.txt"
pg_container psql "$DB_URL" -XAt -f /scripts/restore-data-checksums.psql | sort > "$WORK/source-data-checksums.txt"
pg_container psql "$DB_URL" -XAt -f /scripts/auth-restore-fingerprint.sql | sort > "$WORK/source-auth-fingerprint.txt"
pg_container psql "$DB_URL" -XAt -f /scripts/auth-restore-post-fingerprint.sql | sort > "$WORK/source-auth-post-fingerprint.txt"
pg_container psql "$DB_URL" -XAt -f /scripts/auth-table-counts.psql | sort > "$WORK/source-auth-table-counts.txt"
pg_container psql "$DB_URL" -XAt -f /scripts/role-fingerprint.sql | sort > "$WORK/source-role-fingerprint.txt"
pg_container psql "$DB_URL" -XAt -f /scripts/extension-fingerprint.sql | sort > "$WORK/source-extension-fingerprint.txt"
source_catalog_objects="$(wc -l < "$WORK/source-catalog-fingerprint.txt" | tr -d ' ')"
source_data_tables="$(wc -l < "$WORK/source-data-checksums.txt" | tr -d ' ')"
echo "Source catalog objects fingerprinted: $source_catalog_objects"
echo "Source application/Auth data tables checksummed: $source_data_tables"

# Data-only archive: the schema/RLS policy is recreated from the version-controlled migration.
echo "Creating temporary data-only custom-format dump..."
pg_container pg_dump --format=custom --data-only --no-owner --no-acl \
  --schema=maintenance_drill --file=/work/restore-drill.dump "$DB_URL"
test -s "$WORK/restore-drill.dump"
pg_container pg_restore --list /work/restore-drill.dump >/dev/null

# Destroy the first disposable stack, start a clean one, and replay migrations.
echo "Destroying first disposable stack..."
(cd "$ROOT" && supabase stop --no-backup) >"$WORK/stop-1.log" 2>&1
echo "Starting a fresh disposable restore target..."
start_stack "$WORK/start-2.log"
get_local_keys
ready=0
for _ in $(seq 1 30); do
  if pg_container pg_isready --dbname="$DB_URL" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done
if [ "$ready" -ne 1 ]; then
  echo "::error::Fresh local PostgreSQL restore target was not ready after 60 seconds."
  docker ps --format 'table {{.Names}}\t{{.Status}}' | head -n 40
  tail -n 40 "$WORK/start-2.log" | redact >&2
  exit 1
fi
(cd "$ROOT" && supabase db reset --local) >"$WORK/db-reset-2.log" 2>&1 || {
  echo "::error::Migrations failed on the clean restore target."
  tail -n 50 "$WORK/db-reset-2.log" | redact >&2
  exit 1
}

echo "Restoring data-only dump into the clean local stack..."
pg_container pg_restore --exit-on-error --no-owner --no-acl \
  --dbname="$DB_URL" /work/restore-drill.dump

echo "Comparing restored synthetic rows, checksum, and RLS metadata..."
target_count="$(pg_container psql "$DB_URL" -XAtqc 'SELECT count(*) FROM maintenance_drill.records')"
target_checksum="$(pg_container psql "$DB_URL" -XAtqc "SELECT md5(coalesce(string_agg(record_id::text || '|' || record_key || '|' || payload::text, E'\n' ORDER BY record_id), '')) FROM maintenance_drill.records")"
rls_enabled="$(pg_container psql "$DB_URL" -XAtqc "SELECT relrowsecurity FROM pg_class WHERE oid='maintenance_drill.records'::regclass")"
policy_count="$(pg_container psql "$DB_URL" -XAtqc "SELECT count(*) FROM pg_policies WHERE schemaname='maintenance_drill' AND tablename='records'")"

echo "source_rows=$source_count target_rows=$target_count"
echo "source_checksum_length=${#source_checksum} target_checksum_length=${#target_checksum}"
echo "source_checksum=$source_checksum target_checksum=$target_checksum"
echo "rls_enabled=$rls_enabled policy_count=$policy_count"

[[ "$target_count" == "$source_count" ]] || {
  echo "::error::Row count mismatch after restore."
  pg_container psql "$DB_URL" -X -c 'TABLE maintenance_drill.records' >&2 || true
  exit 1
}
[[ "$target_checksum" == "$source_checksum" ]] || {
  echo "::error::Synthetic checksum mismatch after restore."
  exit 1
}
[[ "$rls_enabled" == "t" ]] || {
  echo "::error::RLS is not enabled on the restored synthetic table."
  exit 1
}
[[ "$policy_count" == "1" ]] || {
  echo "::error::Expected one synthetic RLS policy; found $policy_count."
  pg_container psql "$DB_URL" -X -c "SELECT * FROM pg_policies WHERE schemaname='maintenance_drill'" >&2 || true
  exit 1
}

echo "Verifying full catalog fingerprint and per-table data checksums..."
pg_container psql "$DB_URL" -XAt -f /scripts/restore-catalog-fingerprint.sql | sort > "$WORK/target-catalog-fingerprint.txt"
pg_container psql "$DB_URL" -XAt -f /scripts/restore-data-checksums.psql | sort > "$WORK/target-data-checksums.txt"
pg_container psql "$DB_URL" -XAt -f /scripts/auth-restore-fingerprint.sql | sort > "$WORK/target-auth-fingerprint.txt"
pg_container psql "$DB_URL" -XAt -f /scripts/auth-restore-post-fingerprint.sql | sort > "$WORK/target-auth-post-fingerprint.txt"
pg_container psql "$DB_URL" -XAt -f /scripts/auth-table-counts.psql | sort > "$WORK/target-auth-table-counts.txt"
pg_container psql "$DB_URL" -XAt -f /scripts/role-fingerprint.sql | sort > "$WORK/target-role-fingerprint.txt"
pg_container psql "$DB_URL" -XAt -f /scripts/extension-fingerprint.sql | sort > "$WORK/target-extension-fingerprint.txt"
diff -u "$WORK/source-catalog-fingerprint.txt" "$WORK/target-catalog-fingerprint.txt"
diff -u "$WORK/source-data-checksums.txt" "$WORK/target-data-checksums.txt"
diff -u "$WORK/source-auth-fingerprint.txt" "$WORK/target-auth-fingerprint.txt"
diff -u "$WORK/source-auth-post-fingerprint.txt" "$WORK/target-auth-post-fingerprint.txt"
diff -u "$WORK/source-auth-table-counts.txt" "$WORK/target-auth-table-counts.txt"
diff -u "$WORK/source-role-fingerprint.txt" "$WORK/target-role-fingerprint.txt"
diff -u "$WORK/source-extension-fingerprint.txt" "$WORK/target-extension-fingerprint.txt"

echo "Checking local Auth health endpoint..."
curl --fail --silent --show-error -H "apikey: $ANON_KEY" "$API_URL/auth/v1/health" >/dev/null
echo "Checking local Storage health endpoint..."
curl --fail --silent --show-error -H "apikey: $ANON_KEY" "$API_URL/storage/v1/status" >/dev/null

echo "PASS: clean Supabase local restore"
echo "PostgreSQL major: 17"
echo "Restored synthetic rows: $target_count"
echo "Synthetic checksum: $target_checksum"
echo "RLS enabled: $rls_enabled; policies: $policy_count"
echo "Catalog objects verified: $source_catalog_objects"
echo "Application/Auth table checksums verified: $source_data_tables"
echo "Auth schema, triggers, table counts, role and extension fingerprints: matched"
echo "Auth and Storage local health endpoints: OK"
echo "No production secrets, database URLs, or backup artifacts were persisted."
