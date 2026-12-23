#!/usr/bin/env bash
# One-time clone of poetry production (DB + uploads) into poetry staging.
# Idempotent: does nothing if the staging DB already has poems. Tables without
# poems (created by the backend's init_db on first start) are replaced.
# Prerequisite: ./deploy-one-db.sh has created the staging role and database.
set -euo pipefail

WEB_FOLDERS_DIR="${WEB_FOLDERS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
COMPOSE_FILE="${COMPOSE_FILE:-$WEB_FOLDERS_DIR/docker-compose.yaml}"
ENV_FILE="${ENV_FILE:-$WEB_FOLDERS_DIR/.env}"

if [ -f "$ENV_FILE" ]; then
  set -a; set +u
  # shellcheck disable=SC1090
  . "$ENV_FILE"
  set -u; set +a
fi

ADMIN_DB="${RECIPES_POSTGRES_DB:-recipes}"
ADMIN_USER="${RECIPES_POSTGRES_USER:-recipes_user}"
PROD_DB="${POETRY_POSTGRES_DB:-poetry}"
STAGING_DB="${POETRY_STAGING_POSTGRES_DB:-poetry_staging}"
STAGING_USER="${POETRY_STAGING_POSTGRES_USER:-poetry_staging_user}"
SERVICE=poetry-staging-backend

compose() {
  if command -v docker-compose >/dev/null 2>&1; then
    docker-compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" "$@"
  else
    docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" "$@"
  fi
}

# Admin-role psql on the shared cluster; extra args go to psql.
apsql() { compose exec -T recipes-db psql -v ON_ERROR_STOP=1 -At -U "$ADMIN_USER" "$@"; }

# Real (project-prefixed) volume name from the rendered compose config.
volume_name() {
  compose config | awk -v v="$1" '
    /^volumes:/ {t=1; next}
    /^[^ ]/ {t=0}
    t && $0 ~ "^  " v ":" {f=1; next}
    t && f && /^    name:/ {print $2; exit}
    t && f && /^  [^ ]/ {exit}'
}

exists=$(apsql -d "$ADMIN_DB" -c "SELECT 1 FROM pg_database WHERE datname = '${STAGING_DB}'")
if [ "$exists" != 1 ]; then
  echo "Staging database '$STAGING_DB' does not exist; run ./deploy-one-db.sh first" >&2
  exit 1
fi

# The backend creates empty tables + a seed admin on first start (init_db), so
# "populated" means real content, not just tables.
poems=$(apsql -d "$STAGING_DB" -c "SELECT CASE WHEN to_regclass('public.poems') IS NULL THEN 0 ELSE (SELECT count(*) FROM public.poems) END")
if [ "$poems" != 0 ]; then
  echo "Staging database '$STAGING_DB' already populated, skipping"
  exit 0
fi

PROD_VOL=$(volume_name poetry_uploads_data)
STAGING_VOL=$(volume_name poetry_staging_uploads_data)
if [ -z "$PROD_VOL" ] || [ -z "$STAGING_VOL" ]; then
  echo "Could not resolve uploads volume names from compose config" >&2
  exit 1
fi

# Dump to a temp file first so a failed dump never leaves a half-restored
# staging DB (which the emptiness check would later mistake for populated).
DUMP=$(mktemp)
trap 'rm -f "$DUMP"' EXIT

echo "Stopping $SERVICE..."
compose stop "$SERVICE"

echo "Dumping production database '$PROD_DB' (read-only)..."
compose exec -T recipes-db pg_dump -U "$ADMIN_USER" -d "$PROD_DB" --no-owner --no-acl > "$DUMP"

# Ownership: the admin role is a superuser, so the restore runs as admin but
# with SET ROLE to the staging app role; with --no-owner every restored object
# is then created owned by the app role. Single transaction (-1): all or nothing.
echo "Restoring into '$STAGING_DB'..."
# The schema is recreated first: init_db may already have created tables.
{ echo "DROP SCHEMA public CASCADE; CREATE SCHEMA public AUTHORIZATION \"${STAGING_USER}\";"
  echo "SET ROLE \"${STAGING_USER}\";"; cat "$DUMP"; } |
  compose exec -T recipes-db psql -v ON_ERROR_STOP=1 -1 -q -U "$ADMIN_USER" -d "$STAGING_DB" >/dev/null

echo "Copying uploads $PROD_VOL -> $STAGING_VOL..."
docker run --rm -v "$PROD_VOL:/from:ro" -v "$STAGING_VOL:/to" alpine cp -a /from/. /to/

echo "Starting $SERVICE..."
compose up -d --no-deps "$SERVICE"
echo "Staging clone complete"
