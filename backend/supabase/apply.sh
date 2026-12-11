#!/bin/sh
# Applies each migration once. Uses $DB (a Postgres connection string). Safe to re-run.
set -e
cd "$(dirname "$0")"
psql "$DB" -v ON_ERROR_STOP=1 -q -c "create table if not exists public.ns_migrations (file text primary key, applied_at timestamptz not null default now()); alter table public.ns_migrations enable row level security;"
for f in migrations/*.sql; do
  name=$(basename "$f")
  if [ "$(psql "$DB" -t -A -c "select 1 from public.ns_migrations where file='$name'")" = "1" ]; then
    echo "Already applied: $name"
  else
    echo "Applying: $name"
    psql "$DB" -v ON_ERROR_STOP=1 -q -1 -f "$f"
    psql "$DB" -q -c "insert into public.ns_migrations(file) values ('$name')"
  fi
done
