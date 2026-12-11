#!/bin/sh
# Runs the migrations + behavior tests against a scratch local Postgres.
P="psql -h ${PGHOST:-/tmp} -p ${PGPORT:-5433} -U postgres -v ON_ERROR_STOP=1 -q -t -A"
cd "$(dirname "$0")/.."
$P -c "drop database if exists ns_test" -c "create database ns_test" &&
$P -d ns_test -f tests/00_supabase_stub.sql &&
for f in supabase/migrations/*.sql; do $P -d ns_test -f "$f" || exit 1; done &&
$P -d ns_test -f tests/01_behavior.sql
