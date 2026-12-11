#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"

timestamp="${1:-$(date -u +%Y%m%dT%H%M%SZ)}"
validate_timestamp "$timestamp"
validate_manifest

if [ "${PLAN_ONLY:-0}" = 1 ]; then
  while IFS=$'\t' read -r -u 3 \
    source_id container admin_role admin_database
  do
    printf 'PLAN inventory source=%s container=%s admin_role=%s admin_database=%s\n' \
      "$source_id" "$container" "$admin_role" "$admin_database"
    printf 'PLAN role export source=%s container=%s\n' "$source_id" "$container"
  done 3< <(manifest_sources)

  while IFS=$'\t' read -r -u 3 \
    source_id container admin_role admin_database source_database \
    target_database owner action extensions
  do
    printf 'PLAN database inventory source=%s container=%s database=%s action=%s\n' \
      "$source_id" "$container" "$source_database" "$action"
  done 3< <(manifest_databases)
  exit 0
fi

acquire_lock
ensure_utility

report_dir="$MIGRATION_DIR/reports/$timestamp"
mkdir -p "$report_dir"
chmod 700 "$report_dir"
umask 077

last_container=""
while IFS=$'\t' read -r -u 3 \
  source_id container admin_role admin_database source_database \
  target_database owner action extensions
do
  if [ "$container" != "$last_container" ]; then
    prepare_pgpass "$container" "$admin_role"
    role_state_path="$report_dir/role-state-$source_id.jsonl"
    compose exec -T \
      -e PGPASSFILE=/migration/.pgpass \
      migration-utility \
      psql -X -v ON_ERROR_STOP=1 \
        -h "$container" \
        -U "$admin_role" \
        -d "$admin_database" \
        -v source_container="$container" \
        -f /migration-tools/export-role-state.sql \
      > "$role_state_path"
    last_container="$container"
  fi

  compose exec -T \
    -e PGPASSFILE=/migration/.pgpass \
    migration-utility \
    psql -X -v ON_ERROR_STOP=1 -At \
      -h "$container" \
      -U "$admin_role" \
      -d "$source_database" \
      -c "
SELECT json_build_object(
  'source', '$source_id',
  'container', '$container',
  'database', current_database(),
  'server_version', current_setting('server_version'),
  'owner', (
    SELECT pg_get_userbyid(datdba)
    FROM pg_database
    WHERE datname = current_database()
  ),
  'size_bytes', pg_database_size(current_database()),
  'collation', (
    SELECT datcollate
    FROM pg_database
    WHERE datname = current_database()
  ),
  'collation_version', (
    SELECT datcollversion
    FROM pg_database
    WHERE datname = current_database()
  ),
  'extensions', (
    SELECT COALESCE(json_agg(json_build_object(
      'name', extname,
      'version', extversion
    ) ORDER BY extname), '[]'::json)
    FROM pg_extension
  ),
  'user_relations', (
    SELECT count(*)
    FROM pg_class AS relation
    JOIN pg_namespace AS namespace
      ON namespace.oid = relation.relnamespace
    WHERE namespace.nspname NOT IN ('pg_catalog', 'information_schema')
      AND namespace.nspname !~ '^pg_toast'
      AND relation.relkind IN ('r', 'p')
  ),
  'active_connections', (
    SELECT count(*)
    FROM pg_stat_activity
    WHERE datname = current_database()
      AND pid <> pg_backend_pid()
  ),
  'sequences', (
    SELECT COALESCE(json_agg(json_build_object(
      'schema', schemaname,
      'name', sequencename,
      'last_value', last_value
    ) ORDER BY schemaname, sequencename), '[]'::json)
    FROM pg_sequences
  )
);
" \
    >> "$report_dir/database-inventory.jsonl"
done 3< <(manifest_databases)

chmod 600 "$report_dir"/*.jsonl
echo "inventory written to $report_dir"
