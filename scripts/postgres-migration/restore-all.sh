#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"

timestamp="${1:-}"
if [ -z "$timestamp" ]; then
  echo "usage: $0 <timestamp>" >&2
  exit 1
fi
validate_timestamp "$timestamp"
validate_manifest

if [ "${PLAN_ONLY:-0}" = 1 ]; then
  for checksum in $(seq 1 29); do
    printf 'PLAN verify checksum artifact=%s\n' "$checksum"
  done
  echo "PLAN merge role state"
  while IFS=$'\t' read -r -u 3 \
    source_id container admin_role admin_database source_database \
    target_database owner action extensions
  do
    [ "$action" = restore ] || continue
    printf 'PLAN create database=%s owner=%s\n' "$target_database" "$owner"
    printf 'PLAN restore database=%s artifact=%s.dump owner=%s extensions=%s\n' \
      "$target_database" "$target_database" "$owner" "$extensions"
    if [ "$target_database" = recipes ]; then
      echo "PLAN split restore database=recipes sections=pre-data,data,post-data"
      echo "PLAN transform database=recipes name=merge-duplicate-categories"
    fi
  done 3< <(manifest_databases)
  echo "PLAN apply role settings"
  while IFS=$'\t' read -r -u 3 \
    source_id container admin_role admin_database source_database \
    target_database owner action extensions
  do
    [ "$action" = restore ] || continue
    printf 'PLAN analyze database=%s\n' "$target_database"
  done 3< <(manifest_databases)
  exit 0
fi

acquire_lock
ensure_utility
target_container="$(ensure_target)"

dump_dir="$MIGRATION_DIR/dumps/$timestamp"
work_dir="$MIGRATION_DIR/reports/$timestamp/restore"
if [ ! -d "$dump_dir" ]; then
  echo "dump directory does not exist: $dump_dir" >&2
  exit 1
fi
mkdir -p "$work_dir"
chmod 700 "$work_dir"
umask 077

checksum_count=0
for checksum in "$dump_dir"/*.dump.sha256 "$dump_dir"/role-state-*.jsonl.sha256; do
  [ -f "$checksum" ] || continue
  sha256sum -c "$checksum"
  checksum_count=$((checksum_count + 1))
done
if [ "$checksum_count" -ne 29 ]; then
  echo "expected 29 checksum files, found $checksum_count" >&2
  exit 1
fi

target_admin_role="$(
  python3 - "$MANIFEST_PATH" <<'PY'
import json
import sys

with open(sys.argv[1]) as handle:
    manifest = json.load(handle)
print(
    next(
        source["admin_role"]
        for source in manifest["sources"]
        if source["id"] == "recipes"
    )
)
PY
)"
prepare_target_pgpass "$target_container" "$target_admin_role"

application_database_count="$(
  compose exec -T \
    -e PGPASSFILE=/migration/.pgpass \
    migration-utility \
    psql -X -v ON_ERROR_STOP=1 -At \
      -h postgres-next \
      -U "$target_admin_role" \
      -d postgres \
      -c "
SELECT count(*)
FROM pg_database
WHERE datallowconn
  AND NOT datistemplate
  AND datname <> 'postgres';
"
)"
if [ "$application_database_count" != 0 ]; then
  echo "postgres-next is not empty; refusing to restore" >&2
  exit 1
fi

mapfile -t role_state_files < <(
  find "$dump_dir" -maxdepth 1 -type f -name 'role-state-*.jsonl' | sort
)
if [ "${#role_state_files[@]}" -ne 4 ]; then
  echo "expected four role-state files, found ${#role_state_files[@]}" >&2
  exit 1
fi

role_args=()
for role_state in "${role_state_files[@]}"; do
  role_args+=(--role-state "$role_state")
done
python3 "$MIGRATION_DIR/merge-role-state.py" \
  --manifest "$MANIFEST_PATH" \
  "${role_args[@]}" \
  --output-globals "$work_dir/globals.sql" \
  --output-settings "$work_dir/settings.sql" \
  --collision-report "$work_dir/collisions.json"

compose exec -T \
  -e PGPASSFILE=/migration/.pgpass \
  migration-utility \
  psql -X -v ON_ERROR_STOP=1 \
    -h postgres-next \
    -U "$target_admin_role" \
    -d postgres \
  < "$work_dir/globals.sql"

while IFS=$'\t' read -r -u 3 \
  source_id container admin_role admin_database source_database \
  target_database owner action extensions
do
  [ "$action" = restore ] || continue
  artifact="$target_database.dump"
  dump_path="$dump_dir/$artifact"
  if [ ! -f "$dump_path" ]; then
    echo "missing dump: $dump_path" >&2
    exit 1
  fi
  echo "creating target database $target_database for $source_database"

  compose exec -T \
    -e PGPASSFILE=/migration/.pgpass \
    migration-utility \
    createdb \
      -h postgres-next \
      -U "$target_admin_role" \
      -O "$owner" \
      "$target_database"

  compose exec -T migration-utility \
    mkdir -p "/migration/$timestamp"
  if ! compose exec -T migration-utility \
    test -f "/migration/$timestamp/$artifact"; then
    compose cp \
      "$dump_path" \
      "migration-utility:/migration/$timestamp/$artifact"
  fi
  if [ "$target_database" = recipes ]; then
    for section in pre-data data; do
      compose exec -T \
        -e PGPASSFILE=/migration/.pgpass \
        migration-utility \
        pg_restore \
          --exit-on-error \
          --section="$section" \
          -h postgres-next \
          -U "$target_admin_role" \
          -d "$target_database" \
          "/migration/$timestamp/$artifact"
    done
    compose exec -T \
      -e PGPASSFILE=/migration/.pgpass \
      migration-utility \
      psql -X -v ON_ERROR_STOP=1 \
        -h postgres-next \
        -U "$target_admin_role" \
        -d "$target_database" \
        -f /migration-tools/transforms/recipes-merge-duplicate-categories.sql
    compose exec -T \
      -e PGPASSFILE=/migration/.pgpass \
      migration-utility \
      pg_restore \
        --exit-on-error \
        --section=post-data \
        -h postgres-next \
        -U "$target_admin_role" \
        -d "$target_database" \
        "/migration/$timestamp/$artifact"
  else
    compose exec -T \
      -e PGPASSFILE=/migration/.pgpass \
      migration-utility \
      pg_restore \
        --exit-on-error \
        -h postgres-next \
        -U "$target_admin_role" \
        -d "$target_database" \
        "/migration/$timestamp/$artifact"
  fi
  echo "restored target database $target_database"
done 3< <(manifest_databases)

compose exec -T \
  -e PGPASSFILE=/migration/.pgpass \
  migration-utility \
  psql -X -v ON_ERROR_STOP=1 \
    -h postgres-next \
    -U "$target_admin_role" \
    -d postgres \
  < "$work_dir/settings.sql"

while IFS=$'\t' read -r -u 3 \
  source_id container admin_role admin_database source_database \
  target_database owner action extensions
do
  [ "$action" = restore ] || continue
  echo "analyzing target database $target_database"
  compose exec -T \
    -e PGPASSFILE=/migration/.pgpass \
    migration-utility \
    psql -X -v ON_ERROR_STOP=1 \
      -h postgres-next \
      -U "$target_admin_role" \
      -d "$target_database" \
      -c "ANALYZE"
done 3< <(manifest_databases)

echo "restored 24 application databases into postgres-next"
