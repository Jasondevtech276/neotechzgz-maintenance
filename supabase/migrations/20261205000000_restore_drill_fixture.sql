-- Synthetic-only fixture. Never place production records in this repository.
create schema if not exists maintenance_drill;

create table if not exists maintenance_drill.records (
    record_id uuid primary key,
    record_key text not null unique,
    owner_id uuid not null,
    payload jsonb not null,
    created_at timestamptz not null default '2026-12-05 00:00:00+00'
);

alter table maintenance_drill.records enable row level security;

drop policy if exists maintenance_drill_owner_read on maintenance_drill.records;
create policy maintenance_drill_owner_read
on maintenance_drill.records
for select
to authenticated
using (auth.uid() = owner_id);

grant usage on schema maintenance_drill to authenticated;
grant select on maintenance_drill.records to authenticated;
