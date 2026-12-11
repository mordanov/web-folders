#!/bin/sh
set -eu

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<'SQL'
DO
$$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_available_extensions
    WHERE name = 'postgis'
  ) THEN
    RAISE EXCEPTION 'PostGIS extension is unavailable';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_available_extensions
    WHERE name = 'vector'
  ) THEN
    RAISE EXCEPTION 'pgvector extension is unavailable';
  END IF;
END
$$;
SQL
