#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"

timestamp="${1:-}"
target_service="${TARGET_SERVICE:-postgres-next}"
target_host="${TARGET_HOST:-$target_service}"
if [ -z "$timestamp" ]; then
  echo "usage: $0 <timestamp>" >&2
  exit 1
fi
validate_timestamp "$timestamp"
validate_manifest
expected_database_count="$(expected_application_database_count)"

if [ "${PLAN_ONLY:-0}" = 1 ]; then
  echo "PLAN target database count=$expected_database_count"
  while IFS=$'\t' read -r -u 3 \
    source_id container admin_role admin_database source_database \
    target_database owner action extensions
  do
    [ "$action" = restore ] || continue
    printf 'PLAN validate database=%s owner=%s extensions=%s\n' \
      "$target_database" "$owner" "$extensions"
  done 3< <(manifest_databases)
  echo "PLAN postgis smoke database=ideal_city"
  echo "PLAN vector smoke database=assistant"
  exit 0
fi

acquire_lock
ensure_utility
target_container="$(ensure_target)"
report_dir="$MIGRATION_DIR/reports/$timestamp"
source_inventory="$report_dir/database-inventory.jsonl"
if [ ! -f "$source_inventory" ]; then
  echo "source inventory is missing: $source_inventory" >&2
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

server_version="$(
  compose exec -T \
    -e PGPASSFILE=/migration/.pgpass \
    migration-utility \
    psql -X -v ON_ERROR_STOP=1 -At \
      -h "$target_host" \
      -U "$target_admin_role" \
      -d postgres \
      -c "SHOW server_version"
)"
case "$server_version" in
  18.7*) ;;
  *)
    echo "expected PostgreSQL 18.7, found $server_version" >&2
    exit 1
    ;;
esac

database_count="$(
  compose exec -T \
    -e PGPASSFILE=/migration/.pgpass \
    migration-utility \
    psql -X -v ON_ERROR_STOP=1 -At \
      -h "$target_host" \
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
if [ "$database_count" != "$expected_database_count" ]; then
  echo "expected $expected_database_count application databases, found $database_count" >&2
  exit 1
fi

superusers="$(
  compose exec -T \
    -e PGPASSFILE=/migration/.pgpass \
    migration-utility \
    psql -X -v ON_ERROR_STOP=1 -At \
      -h "$target_host" \
      -U "$target_admin_role" \
      -d postgres \
      -c "SELECT rolname FROM pg_roles WHERE rolsuper ORDER BY rolname"
)"
if [ "$superusers" != "$target_admin_role" ]; then
  echo "unexpected target superuser set" >&2
  exit 1
fi

target_inventory="$report_dir/target-inventory.jsonl"
: > "$target_inventory"
chmod 600 "$target_inventory"
while IFS=$'\t' read -r -u 3 \
  source_id container admin_role admin_database source_database \
  target_database owner action extensions
do
  [ "$action" = restore ] || continue
  compose exec -T \
    -e PGPASSFILE=/migration/.pgpass \
    migration-utility \
    psql -X -v ON_ERROR_STOP=1 -At \
      -h "$target_host" \
      -U "$target_admin_role" \
      -d "$target_database" \
      -c "
SELECT json_build_object(
  'database', current_database(),
  'owner', (
    SELECT pg_get_userbyid(datdba)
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
    >> "$target_inventory"
done 3< <(manifest_databases)

compose exec -T \
  -e PGPASSFILE=/migration/.pgpass \
  migration-utility \
  psql -X -v ON_ERROR_STOP=1 \
    -h "$target_host" \
    -U "$target_admin_role" \
    -d ideal_city \
    -c "SELECT ST_AsText(ST_SetSRID(ST_MakePoint(1, 2), 4326));" \
  >/dev/null
compose exec -T \
  -e PGPASSFILE=/migration/.pgpass \
  migration-utility \
  psql -X -v ON_ERROR_STOP=1 \
    -h "$target_host" \
    -U "$target_admin_role" \
    -d assistant \
    -c "SELECT '[1,2,3]'::vector <-> '[1,2,4]'::vector;" \
  >/dev/null

python3 - "$MANIFEST_PATH" "$source_inventory" "$target_inventory" <<'PY'
import json
import sys

manifest_path, source_path, target_path = sys.argv[1:]
with open(manifest_path) as handle:
    manifest = json.load(handle)
with open(source_path) as handle:
    sources = [json.loads(line) for line in handle if line.strip()]
with open(target_path) as handle:
    targets = [json.loads(line) for line in handle if line.strip()]

source_by_key = {
    (record["source"], record["container"], record["database"]): record
    for record in sources
}
target_by_database = {record["database"]: record for record in targets}

for source in manifest["sources"]:
    for database in source["databases"]:
        if database["action"] != "restore":
            continue
        source_key = (
            source["id"],
            source["container"],
            database["source_database"],
        )
        if source_key not in source_by_key:
            raise SystemExit(f"missing source inventory record: {source_key}")
        target = target_by_database.get(database["target_database"])
        if target is None:
            raise SystemExit(
                f"missing target inventory record: {database['target_database']}"
            )
        source_record = source_by_key[source_key]
        if target["owner"] != database["owner"]:
            raise SystemExit(
                f"owner mismatch for {database['target_database']}: "
                f"{target['owner']} != {database['owner']}"
            )
        if target["user_relations"] != source_record["user_relations"]:
            raise SystemExit(
                f"user relation count mismatch for {database['target_database']}"
            )
        source_sequences = {
            (sequence["schema"], sequence["name"]): sequence["last_value"]
            for sequence in source_record["sequences"]
        }
        target_sequences = {
            (sequence["schema"], sequence["name"]): sequence["last_value"]
            for sequence in target["sequences"]
        }
        for sequence_key, source_sequence_value in source_sequences.items():
            if sequence_key not in target_sequences:
                raise SystemExit(
                    f"missing sequence {sequence_key} for "
                    f"{database['target_database']}"
                )
            target_sequence_value = target_sequences[sequence_key]
            if source_sequence_value is not None and (
                target_sequence_value is None
                or target_sequence_value < source_sequence_value
            ):
                raise SystemExit(
                    f"sequence state mismatch for "
                    f"{database['target_database']}: "
                    f"{sequence_key}"
                )
        expected_extensions = set(database["extensions"])
        target_extensions = {
            extension["name"] for extension in target["extensions"]
        }
        if not expected_extensions.issubset(target_extensions):
            raise SystemExit(
                f"extension mismatch for {database['target_database']}: "
                f"{sorted(expected_extensions - target_extensions)}"
            )
print("source and target inventory records match")
PY

echo "target validation passed"
