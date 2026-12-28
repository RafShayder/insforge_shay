#!/bin/sh
# multiproject: runs once when the shared cluster is first initialised, in the
# `postgres` database, after 01-init.sql (which created anon, authenticated and
# project_admin; roles are cluster-wide, so every project database shares them).
set -eu

psql -v ON_ERROR_STOP=1 -U postgres -d postgres \
  -v deno_pw="$DENO_DB_PASSWORD" <<'SQL'
-- pg_cron lives here (cron.database_name = postgres). Project databases reach
-- it through the `cron` bridge in project-init.sql.
CREATE EXTENSION IF NOT EXISTS pg_cron;

-- The shared Deno runtime only reads function code, secrets (still encrypted)
-- and per-database settings.
CREATE ROLE deno_reader LOGIN PASSWORD :'deno_pw';
GRANT pg_read_all_data TO deno_reader;
SQL
