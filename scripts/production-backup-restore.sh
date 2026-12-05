#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

readonly PROJECT_REF="qkzmpxyefuqdhyxwfjcw"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
readonly ROOT
readonly WORK="${RUNNER_TEMP:-/tmp}/neotechzgz-production-restore"
readonly PACKAGE="$WORK/package"
readonly RESTORED="$WORK/decrypted"
readonly LOCAL_PROJECT="$WORK/local-supabase"
readonly PG_IMAGE="postgres:17-bookworm"

mkdir -p "$PACKAGE" "$RESTORED" "$LOCAL_PROJECT"
chmod 700 "$WORK" "$PACKAGE" "$RESTORED" "$LOCAL_PROJECT"

cleanup() {
  set +e
  if [ -d "$LOCAL_PROJECT" ]; then
    (cd "$LOCAL_PROJECT" && supabase stop --no-backup >/dev/null 2>&1)
  fi
  rm -f "$WORK/age-identity.txt"
  rm -rf "$WORK"
}
trap cleanup EXIT HUP INT TERM

redact() {
  sed -E \
    -e 's/(sb_(publishable|secret)_[A-Za-z0-9_-]+)/[REDACTED]/g' \
    -e 's/(eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)/[REDACTED]/g' \
    -e 's/(postgres(ql)?:\/\/)[^[:space:]"'"'"']+:[^@[:space:]"'"'"']+@/\1[REDACTED]@/g'
}

require_env() {
  local name="$1"
  if [ -z "${!name:-}" ]; then
    echo "::error::Required configuration missing: $name"
    exit 1
  fi
}

source_psql() {
  docker run --rm --network host --user "$(id -u):$(id -g)" \
    --env DB_URL="$SUPABASE_DB_URL" --env HOME=/tmp \
    --volume "$ROOT:/repo:ro" "$PG_IMAGE" \
    bash -lc 'exec psql "$DB_URL" -X -v ON_ERROR_STOP=1 "$@"' bash "$@"
}

local_psql() {
  docker run --rm --network host --user "$(id -u):$(id -g)" \
    --env DB_URL="$LOCAL_DB_URL" --env HOME=/tmp \
    --volume "$ROOT:/repo:ro" --volume "$RESTORED:/restored:ro" \
    --volume "$WORK:/work:ro" "$PG_IMAGE" \
    bash -lc 'exec psql "$DB_URL" -X -v ON_ERROR_STOP=1 "$@"' bash "$@"
}

source_pg_dump() {
  docker run --rm --network host --user "$(id -u):$(id -g)" --env DB_URL="$SUPABASE_DB_URL" \
    --volume "$PACKAGE:/backup:rw" "$PG_IMAGE" \
    bash -lc 'exec pg_dump "$@" "$DB_URL"' bash "$@"
}

local_pg_restore() {
  docker run --rm --network host --user "$(id -u):$(id -g)" \
    --env DB_URL="$LOCAL_DB_URL" --env HOME=/tmp \
    --volume "$RESTORED:/backup:ro" "$PG_IMAGE" \
    bash -lc 'exec pg_restore --dbname="$DB_URL" "$@"' bash "$@"
}

check_source_url() {
  python3 - <<'PY'
import os
from urllib.parse import parse_qs, unquote, urlparse
raw = os.environ["SUPABASE_DB_URL"]
parsed = urlparse(raw)
username = unquote(parsed.username or "")
query = parse_qs(parsed.query)
if parsed.scheme not in ("postgres", "postgresql"):
    raise SystemExit("SUPABASE_DB_URL must use postgres:// or postgresql://")
if not parsed.hostname or not parsed.hostname.endswith(".pooler.supabase.com"):
    raise SystemExit("SUPABASE_DB_URL must use the Supabase session pooler")
if "qkzmpxyefuqdhyxwfjcw" not in username:
    raise SystemExit("SUPABASE_DB_URL does not identify the canonical production project")
if query.get("sslmode", [""])[0] != "require":
    raise SystemExit("SUPABASE_DB_URL must include sslmode=require")
if not parsed.password:
    raise SystemExit("SUPABASE_DB_URL must contain an encoded database password")
print("Canonical production database URL structure validated; credentials withheld.")
PY
}

echo "Production source: $PROJECT_REF"
for name in SUPABASE_DB_URL SUPABASE_ACCESS_TOKEN BACKUP_AGE_RECIPIENT BACKUP_AGE_IDENTITY; do
  require_env "$name"
done
check_source_url

SOURCE_VERSION="$(source_psql -Atqc 'SHOW server_version_num')"
if [ "$((SOURCE_VERSION / 10000))" -ne 17 ]; then
  echo "::error::Expected PostgreSQL 17 source; refusing incompatible backup."
  exit 1
fi

source_psql -XAt -f "/repo/scripts/restore-catalog-fingerprint.sql" | sort > "$WORK/source-catalog-start.txt"
source_psql -XAt -f "/repo/scripts/restore-data-checksums.psql" | sort > "$WORK/source-data-start.txt"
source_psql -XAt -f "/repo/scripts/auth-restore-fingerprint.sql" | sort > "$WORK/source-auth-start.txt"
source_psql -XAt -f "/repo/scripts/auth-restore-post-fingerprint.sql" | sort > "$WORK/source-auth-post-start.txt"
source_psql -XAt -f "/repo/scripts/role-fingerprint.sql" | sort > "$WORK/source-role-start.txt"
source_psql -XAt -f "/repo/scripts/extension-fingerprint.sql" | sort > "$WORK/source-extension-start.txt"

source_psql -Atqc "
SELECT jsonb_pretty(jsonb_build_object(
  'project_ref', '$PROJECT_REF',
  'server_version', current_setting('server_version'),
  'database_bytes', pg_database_size(current_database()),
  'auth_users', (SELECT count(*) FROM auth.users),
  'auth_identities', (SELECT count(*) FROM auth.identities),
  'auth_sessions', (SELECT count(*) FROM auth.sessions),
  'auth_refresh_tokens', (SELECT count(*) FROM auth.refresh_tokens),
  'storage_buckets', (SELECT count(*) FROM storage.buckets),
  'storage_bucket_names', (SELECT coalesce(jsonb_agg(name ORDER BY name),'[]'::jsonb) FROM storage.buckets),
  'storage_objects', (SELECT count(*) FROM storage.objects),
  'vault_secrets', (SELECT count(*) FROM vault.secrets),
  'vault_secret_names', (SELECT coalesce(jsonb_agg(name ORDER BY name),'[]'::jsonb) FROM vault.secrets),
  'realtime_publication_tables', (SELECT count(*) FROM pg_publication_tables WHERE pubname='supabase_realtime'),
  'migration_count', (SELECT count(*) FROM supabase_migrations.schema_migrations),
  'extensions', (SELECT coalesce(jsonb_agg(jsonb_build_object('name',extname,'version',extversion) ORDER BY extname),'[]'::jsonb) FROM pg_extension),
  'public_policies', (SELECT count(*) FROM pg_policies WHERE schemaname='public'),
  'auth_user_trigger_count', (SELECT count(*) FROM pg_trigger WHERE tgrelid IN ('auth.users'::regclass,'auth.identities'::regclass) AND NOT tgisinternal)
))" > "$PACKAGE/database-inventory.json"
chmod 600 "$PACKAGE/database-inventory.json"

source_psql -XAt -f "/repo/scripts/auth-table-counts.psql" | sort > "$PACKAGE/auth-table-counts.txt"
while IFS='|' read -r table_name row_count; do
  case "$table_name" in
    auth.users|auth.identities|auth.sessions|auth.refresh_tokens|auth.instances|auth.schema_migrations)
      ;;
    *)
      if [[ "$row_count" =~ ^[0-9]+$ ]] && [ "$row_count" -gt 0 ]; then
        echo "::error::Unsupported non-empty Auth table detected: $table_name ($row_count rows). Restore is blocked rather than silently omitting Auth data."
        exit 1
      fi
      ;;
  esac
done < "$PACKAGE/auth-table-counts.txt"

# Fail closed when any platform-managed payload lacks a validated exporter.
STORAGE_BUCKETS="$(source_psql -Atqc 'SELECT count(*) FROM storage.buckets')"
STORAGE_OBJECTS="$(source_psql -Atqc 'SELECT count(*) FROM storage.objects')"
VAULT_SECRETS="$(source_psql -Atqc 'SELECT count(*) FROM vault.secrets')"
REALTIME_MEMBERS="$(source_psql -Atqc "SELECT count(*) FROM pg_publication_tables WHERE pubname='supabase_realtime'")"
if [ "$STORAGE_BUCKETS" -ne 0 ] || [ "$STORAGE_OBJECTS" -ne 0 ]; then
  echo "::error::Storage is not empty. Object payload export and restore are not implemented; refusing a partial restore."
  exit 1
fi
if [ "$VAULT_SECRETS" -ne 0 ]; then
  echo "::error::Vault contains secrets. Vault key custody and re-encryption are not implemented; refusing a partial restore."
  exit 1
fi
if [ "$REALTIME_MEMBERS" -ne 0 ]; then
  echo "::error::Realtime publication has table members. Realtime-specific restore is not implemented; refusing a partial restore."
  exit 1
fi

# Read-only Management API inventory. Key and secret values are removed before files are written.
curl --fail --silent --show-error \
  --header "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" \
  "https://api.supabase.com/v1/projects/$PROJECT_REF/functions" \
  | jq 'map({slug, name, status, version, verify_jwt})' > "$PACKAGE/edge-functions.json"

curl --fail --silent --show-error \
  --header "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" \
  "https://api.supabase.com/v1/projects/$PROJECT_REF/api-keys" \
  | jq 'map({id, name, type, prefix, description})' > "$PACKAGE/api-key-inventory.json"

curl --fail --silent --show-error \
  --header "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" \
  "https://api.supabase.com/v1/projects/$PROJECT_REF/secrets" \
  | jq 'if type=="array" then map({name}) else error("unexpected secrets API response") end' \
  > "$PACKAGE/edge-secret-names.json"

curl --fail --silent --show-error \
  --header "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" \
  "https://api.supabase.com/v1/projects/$PROJECT_REF/config/auth" \
  | jq '
      def redact:
        if type == "object" then
          with_entries(
            if (.key | test("(secret|password|token|private.?key|service.?role|anon.?key|api.?key)"; "i"))
            then .value = (if .value == null or .value == "" or .value == false then "unset" else "present" end)
            else .value |= redact
            end
          )
        elif type == "array" then map(redact)
        else .
        end;
      redact
    ' > "$PACKAGE/auth-config-redacted.json"

EDGE_COUNT="$(jq 'length' "$PACKAGE/edge-functions.json")"
EDGE_SECRET_COUNT="$(jq 'length' "$PACKAGE/edge-secret-names.json")"
API_KEY_COUNT="$(jq 'length' "$PACKAGE/api-key-inventory.json")"
if [ "$EDGE_COUNT" -ne 0 ]; then
  echo "::error::Edge Functions are deployed. Function source export and deployment configuration need a separate validated restore path."
  exit 1
fi
if [ "$EDGE_SECRET_COUNT" -ne 0 ]; then
  echo "::error::Edge Function secrets exist. Values are intentionally never exported; restore is blocked pending a secret re-provisioning process."
  exit 1
fi

# Supabase-aware application schema/data/roles and exact migration history.
supabase db dump --remote="$SUPABASE_DB_URL" --role-only -f "$PACKAGE/roles.sql" >"$WORK/dump-roles.log" 2>&1
supabase db dump --remote="$SUPABASE_DB_URL" -f "$PACKAGE/schema.sql" >"$WORK/dump-schema.log" 2>&1
supabase db dump --remote="$SUPABASE_DB_URL" --data-only --use-copy -f "$PACKAGE/data.sql" >"$WORK/dump-data.log" 2>&1
supabase db dump --remote="$SUPABASE_DB_URL" --schema supabase_migrations -f "$PACKAGE/history-schema.sql" >"$WORK/dump-history-schema.log" 2>&1
supabase db dump --remote="$SUPABASE_DB_URL" --schema supabase_migrations --data-only --use-copy -f "$PACKAGE/history-data.sql" >"$WORK/dump-history-data.log" 2>&1

# Export Auth users and identities separately; do not restore active sessions or refresh tokens.
source_pg_dump --format=custom --data-only --no-owner --no-acl \
  --table=auth.users --table=auth.identities \
  --file=/backup/auth-users-identities.dump
test -s "$PACKAGE/auth-users-identities.dump"

# Export user-defined triggers on auth.users/auth.identities. The post-restore fingerprint rejects missing or mismatched trigger functions.
source_psql -Atqc "
SELECT pg_get_triggerdef(t.oid) || ';'
FROM pg_trigger t
WHERE t.tgrelid IN ('auth.users'::regclass,'auth.identities'::regclass)
  AND NOT t.tgisinternal
ORDER BY t.tgname" > "$PACKAGE/auth-users-triggers.sql"
chmod 600 "$PACKAGE"/*

source_psql -XAt -f "/repo/scripts/restore-catalog-fingerprint.sql" | sort > "$PACKAGE/catalog-fingerprint.txt"
source_psql -XAt -f "/repo/scripts/restore-data-checksums.psql" | sort > "$PACKAGE/data-checksums.txt"
source_psql -XAt -f "/repo/scripts/auth-restore-fingerprint.sql" | sort > "$PACKAGE/auth-schema-fingerprint.txt"
source_psql -XAt -f "/repo/scripts/auth-restore-post-fingerprint.sql" | sort > "$PACKAGE/auth-post-fingerprint.txt"
source_psql -XAt -f "/repo/scripts/role-fingerprint.sql" | sort > "$PACKAGE/role-fingerprint.txt"
source_psql -XAt -f "/repo/scripts/extension-fingerprint.sql" | sort > "$PACKAGE/extension-fingerprint.txt"
source_psql -XAt -f "/repo/scripts/public-table-row-counts.psql" | sort > "$PACKAGE/public-row-counts.txt"

# Separate pg_dump/CLI operations must observe a stable source. Abort if schema,
# app data, Auth users/identities, custom role metadata, or extensions changed.
diff -u "$WORK/source-catalog-start.txt" "$PACKAGE/catalog-fingerprint.txt"
diff -u "$WORK/source-data-start.txt" "$PACKAGE/data-checksums.txt"
diff -u "$WORK/source-auth-start.txt" "$PACKAGE/auth-schema-fingerprint.txt"
diff -u "$WORK/source-auth-post-start.txt" "$PACKAGE/auth-post-fingerprint.txt"
diff -u "$WORK/source-role-start.txt" "$PACKAGE/role-fingerprint.txt"
diff -u "$WORK/source-extension-start.txt" "$PACKAGE/extension-fingerprint.txt"

SOURCE_AUTH_FP="$(cat "$PACKAGE/auth-schema-fingerprint.txt")"
SOURCE_AUTH_POST_FP="$(cat "$PACKAGE/auth-post-fingerprint.txt")"
if [ -z "$SOURCE_AUTH_FP" ] || [ -z "$SOURCE_AUTH_POST_FP" ]; then
  echo "::error::Could not calculate source Auth compatibility fingerprints."
  exit 1
fi

python3 - "$PACKAGE" "$SOURCE_VERSION" "$API_KEY_COUNT" <<'PY'
import hashlib, json, sys
from pathlib import Path
from datetime import datetime, timezone
root = Path(sys.argv[1])
files = {}
for path in sorted(root.iterdir()):
    if path.is_file() and path.name != "manifest.json":
        payload = path.read_bytes()
        files[path.name] = {"bytes": len(payload), "sha256": hashlib.sha256(payload).hexdigest()}
manifest = {
    "project_ref": "qkzmpxyefuqdhyxwfjcw",
    "postgresql_server_version_num": int(sys.argv[2]),
    "api_key_metadata_count": int(sys.argv[3]),
    "generated_at_utc": datetime.now(timezone.utc).isoformat(),
    "backup_scope": [
        "Supabase CLI application roles/schema/data",
        "supabase_migrations schema and history",
        "Auth users and identities only, with source/target data checksums",
        "auth.users and auth.identities user-defined triggers and trigger-function fingerprints",
        "full application catalog fingerprint, per-table data checksums and sequence states",
        "Auth table-count inventory with unsupported non-empty Auth datasets blocked",
        "custom vercel_app role metadata and extension-version fingerprints",
        "redacted Auth config and metadata-only API key/Edge inventory (audit only)"
    ],
    "excluded_or_not_replayed": [
        "auth.sessions and auth.refresh_tokens (users must sign in again)",
        "Auth MFA/SSO/audit and other non-empty unsupported Auth tables (preflight fails closed)",
        "Auth project configuration is recorded redacted for audit only; it is not applied to local Supabase",
        "Storage payloads (preflight requires zero buckets and zero objects)",
        "Vault secret values (preflight requires zero secrets)",
        "Edge Function code/config (preflight requires zero deployed functions)",
        "Edge secret values (preflight requires zero Edge secrets)",
        "API key values and external provider credentials (metadata only)",
        "Realtime table memberships (preflight requires zero members)"
    ],
    "files": files
}
path = root / "manifest.json"
path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
path.chmod(0o600)
PY

tar -C "$PACKAGE" -cf - . | zstd -T0 -15 -q | age --encrypt --recipient "$BACKUP_AGE_RECIPIENT" -o "$WORK/neotechzgz-production.tar.zst.age"
test -s "$WORK/neotechzgz-production.tar.zst.age"
sha256sum "$WORK/neotechzgz-production.tar.zst.age" | cut -d ' ' -f 1 > "$WORK/encrypted.sha256"
printf '%s\n' "$BACKUP_AGE_IDENTITY" > "$WORK/age-identity.txt"
chmod 600 "$WORK/age-identity.txt"
age --decrypt --identity "$WORK/age-identity.txt" "$WORK/neotechzgz-production.tar.zst.age" \
  | zstd -d -q | tar -xf - -C "$RESTORED"

# Start a completely disposable Supabase local stack.
(cd "$LOCAL_PROJECT" && supabase init) >"$WORK/local-init.log" 2>&1
python3 - "$LOCAL_PROJECT/supabase/config.toml" <<'PY'
from pathlib import Path
import re, sys
p=Path(sys.argv[1])
s=p.read_text()
if re.search(r"(?m)^major_version\s*=", s):
    s=re.sub(r"(?m)^major_version\s*=.*$", "major_version = 17", s, count=1)
elif "[db]" in s:
    s=s.replace("[db]", "[db]\nmajor_version = 17", 1)
else:
    s += "\n[db]\nmajor_version = 17\n"
p.write_text(s)
PY
(cd "$LOCAL_PROJECT" && supabase start) >"$WORK/local-start.log" 2>&1 || {
  echo "::error::Disposable Supabase local stack failed to start."
  tail -n 50 "$WORK/local-start.log" | redact >&2
  exit 1
}
LOCAL_DB_URL="postgresql://postgres:postgres@127.0.0.1:54322/postgres"

local_psql -XAt -f "/repo/scripts/extension-fingerprint.sql" | sort > "$WORK/target-extension-start.txt"
diff -u "$RESTORED/extension-fingerprint.txt" "$WORK/target-extension-start.txt"

local_psql -XAt -f "/repo/scripts/auth-table-counts.psql" | sort > "$WORK/target-auth-table-counts-start.txt"
for table_name in auth.instances auth.schema_migrations; do
  source_count="$(awk -F'|' -v t="$table_name" '$1==t {print $2}' "$RESTORED/auth-table-counts.txt")"
  target_count="$(awk -F'|' -v t="$table_name" '$1==t {print $2}' "$WORK/target-auth-table-counts-start.txt")"
  if [ -z "$source_count" ] || [ "$source_count" != "$target_count" ]; then
    echo "::error::Auth platform baseline table count mismatch: $table_name"
    exit 1
  fi
done

LOCAL_AUTH_USERS="$(local_psql -Atqc 'SELECT count(*) FROM auth.users')"
LOCAL_AUTH_IDENTITIES="$(local_psql -Atqc 'SELECT count(*) FROM auth.identities')"
if [ "$LOCAL_AUTH_USERS" -ne 0 ] || [ "$LOCAL_AUTH_IDENTITIES" -ne 0 ]; then
  echo "::error::Local Auth target is not empty; refusing to merge user identities."
  exit 1
fi

TARGET_AUTH_FP="$(local_psql -At -f "/repo/scripts/auth-restore-fingerprint.sql")"
if [ "$SOURCE_AUTH_FP" != "$TARGET_AUTH_FP" ]; then
  echo "::error::Auth users/identities schema differs between source and local Supabase. Restore stopped before importing user data."
  exit 1
fi

# Reset only migration metadata in the disposable local target, then restore its recorded history.
local_psql -c 'DROP SCHEMA IF EXISTS supabase_migrations CASCADE'
local_psql -f "/restored/history-schema.sql"
local_psql -f "/restored/roles.sql"
local_psql -f "/restored/schema.sql"

local_psql -XAt -f "/repo/scripts/role-fingerprint.sql" | sort > "$WORK/target-role-fingerprint.txt"
diff -u "$RESTORED/role-fingerprint.txt" "$WORK/target-role-fingerprint.txt"

local_pg_restore --data-only --disable-triggers --no-owner --no-acl --exit-on-error \
  /backup/auth-users-identities.dump
local_psql -f "/restored/data.sql"
local_psql -f "/restored/history-data.sql"

local_psql -XAtqc "
SELECT format('DROP TRIGGER IF EXISTS %I ON %I.%I;',t.tgname,n.nspname,c.relname)
FROM pg_trigger t
JOIN pg_class c ON c.oid=t.tgrelid
JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname='auth' AND c.relname IN ('users','identities') AND NOT t.tgisinternal
ORDER BY c.relname,t.tgname" > "$WORK/drop-auth-triggers.sql"
if [ -s "$WORK/drop-auth-triggers.sql" ]; then
  local_psql -f "/work/drop-auth-triggers.sql"
fi
if [ -s "$RESTORED/auth-users-triggers.sql" ]; then
  local_psql -f "/restored/auth-users-triggers.sql"
fi

TARGET_AUTH_POST_FP="$(local_psql -At -f "/repo/scripts/auth-restore-post-fingerprint.sql")"
if [ "$SOURCE_AUTH_POST_FP" != "$TARGET_AUTH_POST_FP" ]; then
  echo "::error::Auth trigger/function definitions differ after restore."
  exit 1
fi

local_psql -XAt -f "/repo/scripts/restore-catalog-fingerprint.sql" | sort > "$WORK/target-catalog-fingerprint.txt"
local_psql -XAt -f "/repo/scripts/restore-data-checksums.psql" | sort > "$WORK/target-data-checksums.txt"
local_psql -XAt -f "/repo/scripts/auth-restore-fingerprint.sql" | sort > "$WORK/target-auth-fingerprint.txt"
local_psql -XAt -f "/repo/scripts/role-fingerprint.sql" | sort > "$WORK/target-role-fingerprint-final.txt"
local_psql -XAt -f "/repo/scripts/extension-fingerprint.sql" | sort > "$WORK/target-extension-fingerprint-final.txt"
local_psql -XAt -f "/repo/scripts/auth-table-counts.psql" | sort > "$WORK/target-auth-table-counts-final.txt"

diff -u "$RESTORED/catalog-fingerprint.txt" "$WORK/target-catalog-fingerprint.txt"
diff -u "$RESTORED/data-checksums.txt" "$WORK/target-data-checksums.txt"
diff -u "$RESTORED/auth-schema-fingerprint.txt" "$WORK/target-auth-fingerprint.txt"
diff -u "$RESTORED/role-fingerprint.txt" "$WORK/target-role-fingerprint-final.txt"
diff -u "$RESTORED/extension-fingerprint.txt" "$WORK/target-extension-fingerprint-final.txt"

for table_name in auth.instances auth.schema_migrations; do
  source_count="$(awk -F'|' -v t="$table_name" '$1==t {print $2}' "$RESTORED/auth-table-counts.txt")"
  target_count="$(awk -F'|' -v t="$table_name" '$1==t {print $2}' "$WORK/target-auth-table-counts-final.txt")"
  if [ -z "$source_count" ] || [ "$source_count" != "$target_count" ]; then
    echo "::error::Auth platform baseline table count mismatch after restore: $table_name"
    exit 1
  fi
done
while IFS='|' read -r table_name row_count; do
  case "$table_name" in
    auth.users|auth.identities|auth.sessions|auth.refresh_tokens|auth.instances|auth.schema_migrations)
      ;;
    *)
      if [[ "$row_count" =~ ^[0-9]+$ ]] && [ "$row_count" -ne 0 ]; then
        echo "::error::Unexpected data in unsupported local Auth table: $table_name ($row_count rows)."
        exit 1
      fi
      ;;
  esac
done < "$WORK/target-auth-table-counts-final.txt"
test "$(awk -F'|' '$1=="auth.sessions" {print $2}' "$WORK/target-auth-table-counts-final.txt")" = "0"
test "$(awk -F'|' '$1=="auth.refresh_tokens" {print $2}' "$WORK/target-auth-table-counts-final.txt")" = "0"

local_psql -XAt -f "/repo/scripts/public-table-row-counts.psql" | sort > "$WORK/restored-public-row-counts.txt"
if ! diff -u "$RESTORED/public-row-counts.txt" "$WORK/restored-public-row-counts.txt"; then
  echo "::error::Restored public table row counts differ from source."
  exit 1
fi

SOURCE_AUTH_USERS="$(source_psql -Atqc 'SELECT count(*) FROM auth.users')"
SOURCE_AUTH_IDENTITIES="$(source_psql -Atqc 'SELECT count(*) FROM auth.identities')"
TARGET_AUTH_USERS="$(local_psql -Atqc 'SELECT count(*) FROM auth.users')"
TARGET_AUTH_IDENTITIES="$(local_psql -Atqc 'SELECT count(*) FROM auth.identities')"
SOURCE_MIGRATIONS="$(source_psql -Atqc 'SELECT count(*) FROM supabase_migrations.schema_migrations')"
TARGET_MIGRATIONS="$(local_psql -Atqc 'SELECT count(*) FROM supabase_migrations.schema_migrations')"
SOURCE_POLICIES="$(source_psql -Atqc "SELECT count(*) FROM pg_policies WHERE schemaname='public'")"
TARGET_POLICIES="$(local_psql -Atqc "SELECT count(*) FROM pg_policies WHERE schemaname='public'")"
TARGET_BUCKETS="$(local_psql -Atqc 'SELECT count(*) FROM storage.buckets')"
TARGET_OBJECTS="$(local_psql -Atqc 'SELECT count(*) FROM storage.objects')"
TARGET_VAULT="$(local_psql -Atqc 'SELECT count(*) FROM vault.secrets')"
TARGET_REALTIME_MEMBERS="$(local_psql -Atqc "SELECT count(*) FROM pg_publication_tables WHERE pubname='supabase_realtime'")"

test "$SOURCE_AUTH_USERS" = "$TARGET_AUTH_USERS"
test "$SOURCE_AUTH_IDENTITIES" = "$TARGET_AUTH_IDENTITIES"
test "$SOURCE_MIGRATIONS" = "$TARGET_MIGRATIONS"
test "$SOURCE_POLICIES" = "$TARGET_POLICIES"
test "$TARGET_BUCKETS" = "0"
test "$TARGET_OBJECTS" = "0"
test "$TARGET_VAULT" = "0"
test "$TARGET_REALTIME_MEMBERS" = "0"

echo "PASS: canonical PostgreSQL backup decrypted and restored into disposable local Supabase."
echo "PostgreSQL major: $((SOURCE_VERSION / 10000))"
echo "Auth users: $TARGET_AUTH_USERS; identities: $TARGET_AUTH_IDENTITIES"
echo "Migration history rows: $TARGET_MIGRATIONS"
echo "Public RLS policies: $TARGET_POLICIES"
echo "Catalog objects verified: $(wc -l < "$WORK/target-catalog-fingerprint.txt" | tr -d ' ')"
echo "Data table/sequence checksums verified: $(wc -l < "$WORK/target-data-checksums.txt" | tr -d ' ')"
echo "Auth schema/triggers, custom role and extension fingerprints: matched"
echo "Storage buckets/objects: $TARGET_BUCKETS/$TARGET_OBJECTS"
echo "Vault secrets: $TARGET_VAULT; Realtime table members: $TARGET_REALTIME_MEMBERS"
echo "API key metadata records inventoried: $API_KEY_COUNT"
echo "No artifacts or persistent storage upload were created; encrypted and plaintext runner files are removed by cleanup."
