#!/bin/sh
# Runs once, the first time the Postgres container starts with an empty volume.
set -e
psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -f /lcms/run_all.sql
psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
     -v assistant_password="$ASSISTANT_DB_PASSWORD" -f /lcms/sql/12_assistant_role.sql
