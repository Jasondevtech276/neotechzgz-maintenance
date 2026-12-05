# NeoTechZGZ Maintenance

Independent maintenance repository for controlled backup and restoration drills.

## Design boundaries

- Separate from the public NeoTechZGZ application repository.
- GitHub standard hosted runners are the execution layer only, not a persistent restore service.
- Production restores target a disposable local Supabase stack inside a temporary runner.
- Prisma Postgres remains a PostgreSQL-only laboratory.
- The Supabase Preview project is never used.
- No workflow deploys, migrates, writes to, or changes production Supabase, Stripe, Vercel, DNS, Cloudflare buckets, or Prisma.
- No backup data is stored as a GitHub Actions artifact. These initial workflows do not upload data to object storage.
- The cost ceiling is 0 EUR: standard hosted runners only; no larger runners, paid services, paid storage, or artifact retention.
- If a platform-managed dataset cannot be exported and restored safely, the workflow must stop rather than report a partial restore as complete.

## Workflows

### Local Supabase restore drill

The local-supabase-restore-drill workflow runs weekly and on demand. It starts a fresh local Supabase stack, creates synthetic records, creates a PostgreSQL custom-format data dump, destroys the disposable stack, starts a new one, restores the data, and verifies rows, checksum, RLS metadata, Auth and Storage health endpoints. It never uses production credentials.

### Production backup and local restore drill

The production-backup-restore workflow is manual only. It requires repository secrets and a deliberate confirmation string. It is not scheduled and does not upload a backup to GitHub or R2. It creates an encrypted backup in runner-local storage, restores it into a disposable local Supabase stack, verifies it, and removes local plaintext and encrypted files when the job ends.

The workflow is fail-closed. It rejects unexpected project identities, PostgreSQL versions, schema drift, non-empty Storage, deployed Edge Functions, Vault secrets, and Realtime publication members until the corresponding exporters/restorers have been validated. Auth users and identities are exported separately from the Supabase-managed schema. Sessions and refresh tokens are intentionally not restored; users will authenticate again.

API keys and Edge Function secret values are never exported. The workflow records API-key names/types/prefixes and secret names only. Their values must be reissued separately when a destination project is provisioned. The workflow must never print or store those values.

## Required production repository configuration

- Secret SUPABASE_DB_URL: URL for the canonical production PostgreSQL session pooler, with sslmode=require.
- Secret SUPABASE_ACCESS_TOKEN: scoped Supabase PAT with read-only project, API-key metadata, Edge Function list and secret-name inventory permissions.
- Secret BACKUP_AGE_IDENTITY: private age identity used only by the manually approved restore drill.
- Variable BACKUP_AGE_RECIPIENT: public age recipient matching that identity.

Do not paste any of these values into issues, pull requests, chat, logs, or repository files.

## Current limitations

A database backup is not a whole Supabase project backup. Storage object payloads, project configuration, API key values, JWT signing material, SMTP/provider secrets, Vault secret values, and Edge Function source/deployment metadata require separate, explicitly validated handling. The current production workflow refuses to claim a complete restore when the known platform-managed scope is not covered.

The last read-only production baseline was PostgreSQL 17.11, with three Auth users and identities and zero Storage buckets/objects, Edge Functions, and Vault secrets. Each workflow run must re-check this; the document is not a current-state authority.

## Maintenance cadence

- Weekly: synthetic local Supabase restore drill.
- Before any production backup/restore change: code review and a successful synthetic drill.
- Production backup/restore: manual only until storage, key custody, and retention are explicitly selected.
- Review pinned CLI/action versions monthly and update through a reviewed change plus a successful drill.
