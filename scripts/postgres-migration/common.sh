#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
MIGRATION_DIR="$ROOT_DIR/postgres-migration"
MANIFEST_PATH="$MIGRATION_DIR/manifest.json"
VALIDATOR_PATH="$MIGRATION_DIR/validate_manifest.py"
BASE_COMPOSE_FILE="$ROOT_DIR/docker-compose.yaml"
MIGRATION_COMPOSE_FILE="$ROOT_DIR/compose.postgres-migration.yaml"
LOCK_DIR="/tmp/web-folders-postgres-migration.lock"

# shellcheck source=../sites-lib.sh
. "$ROOT_DIR/scripts/sites-lib.sh"

cd "$ROOT_DIR"

if docker compose version >/dev/null 2>&1; then
  COMPOSE=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE=(docker-compose)
else
  echo "docker compose or docker-compose is required" >&2
  exit 1
fi

compose() {
  "${COMPOSE[@]}" \
    -f "$BASE_COMPOSE_FILE" \
    -f "$MIGRATION_COMPOSE_FILE" \
    --profile migration \
    "$@"
}

validate_timestamp() {
  local timestamp="$1"
  if [[ ! "$timestamp" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    echo "invalid timestamp token: $timestamp" >&2
    exit 1
  fi
}

require_value() {
  local name="$1"
  if [ -z "${!name:-}" ]; then
    echo "$name is required" >&2
    exit 1
  fi
}

acquire_lock() {
  if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    echo "migration operation already running ($LOCK_DIR)" >&2
    exit 1
  fi
  trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT
}

validate_manifest() {
  python3 "$VALIDATOR_PATH" "$MANIFEST_PATH" >/dev/null
}

manifest_sources() {
  python3 - "$MANIFEST_PATH" <<'PY'
import json
import sys

with open(sys.argv[1]) as handle:
    manifest = json.load(handle)
for source in manifest["sources"]:
    print(
        "\t".join(
            [
                source["id"],
                source["container"],
                source["admin_role"],
                source["admin_database"],
            ]
        )
    )
PY
}

manifest_databases() {
  python3 - "$MANIFEST_PATH" <<'PY'
import json
import sys

with open(sys.argv[1]) as handle:
    manifest = json.load(handle)
for source in manifest["sources"]:
    for database in source["databases"]:
        print(
            "\t".join(
                [
                    source["id"],
                    source["container"],
                    source["admin_role"],
                    source["admin_database"],
                    database["source_database"],
                    database["target_database"],
                    database["owner"],
                    database["action"],
                    ",".join(database["extensions"]),
                ]
            )
        )
PY
}

prepare_pgpass() {
  local connection_host="$1"
  local container="$1"
  local admin_role="$2"
  local password
  local escaped_host escaped_role escaped_password

  password="$(docker exec "$container" printenv POSTGRES_PASSWORD)"
  if [ -z "$password" ]; then
    echo "POSTGRES_PASSWORD is unavailable in $container" >&2
    exit 1
  fi
  escaped_host="$(printf '%s' "$connection_host" | sed 's/\\/\\\\/g; s/:/\\:/g')"
  escaped_role="$(printf '%s' "$admin_role" | sed 's/\\/\\\\/g; s/:/\\:/g')"
  escaped_password="$(printf '%s' "$password" | sed 's/\\/\\\\/g; s/:/\\:/g')"
  printf '%s:5432:*:%s:%s\n' \
    "$escaped_host" "$escaped_role" "$escaped_password" \
    | compose exec -T migration-utility \
      sh -ec 'umask 077; cat > /migration/.pgpass'
  unset password
}

prepare_target_pgpass() {
  local connection_host="${3:-${TARGET_HOST:-${TARGET_SERVICE:-postgres-next}}}"
  local target_container="$1"
  local admin_role="$2"
  local password
  local escaped_host escaped_role escaped_password

  password="$(docker exec "$target_container" printenv POSTGRES_PASSWORD)"
  if [ -z "$password" ]; then
    echo "POSTGRES_PASSWORD is unavailable in postgres-next" >&2
    exit 1
  fi
  escaped_host="$(printf '%s' "$connection_host" | sed 's/\\/\\\\/g; s/:/\\:/g')"
  escaped_role="$(printf '%s' "$admin_role" | sed 's/\\/\\\\/g; s/:/\\:/g')"
  escaped_password="$(printf '%s' "$password" | sed 's/\\/\\\\/g; s/:/\\:/g')"
  printf '%s:5432:*:%s:%s\n' \
    "$escaped_host" "$escaped_role" "$escaped_password" \
    | compose exec -T migration-utility \
      sh -ec 'umask 077; cat > /migration/.pgpass'
  unset password
}

ensure_utility() {
  if ! compose ps --services --filter status=running \
    | grep -qx migration-utility; then
    echo "migration-utility is not running; start the migration profile first" >&2
    exit 1
  fi
}

ensure_target() {
  local target_container
  local target_service="${TARGET_SERVICE:-postgres-next}"
  target_container="$(compose ps -q "$target_service")"
  if [ -z "$target_container" ]; then
    echo "$target_service is not running" >&2
    exit 1
  fi
  if [ "$(docker inspect -f '{{.State.Health.Status}}' "$target_container")" != healthy ]; then
    echo "$target_service is not healthy" >&2
    exit 1
  fi
  printf '%s\n' "$target_container"
}

s3_object_key() {
  local timestamp="$1"
  local artifact="$2"
  printf '%spostgres-migration/%s/%s' \
    "${BACKUP_S3_PREFIX:-admin-routine/backups/}" \
    "$timestamp" \
    "$artifact"
}

upload_artifact() {
  local local_path="$1"
  local timestamp="$2"
  local artifact="$3"
  local object_key container_dir container_path container_script_path
  local upload_container="${MIGRATION_S3_CONTAINER:-web-folders-admin-routine-backend-1}"

  object_key="$(s3_object_key "$timestamp" "$artifact")"
  container_dir="/tmp/web-folders-postgres-migration/$timestamp"
  container_path="$container_dir/$artifact"
  container_script_path="$container_dir/upload-s3.py"
  cat "$MIGRATION_DIR/upload-s3.py" \
    | docker exec -i "$upload_container" \
      sh -ec 'umask 077; mkdir -p "$1"; cat > "$2"' \
      sh "$container_dir" "$container_script_path"
  cat "$local_path" \
    | docker exec -i "$upload_container" \
      sh -ec 'umask 077; cat > "$1"' \
      sh "$container_path"
  if ! docker exec "$upload_container" \
    python "$container_script_path" "$container_path" "$object_key"
  then
    docker exec "$upload_container" \
      rm -f "$container_path" "$container_script_path" >/dev/null 2>&1 || true
    return 1
  fi
  docker exec "$upload_container" \
    rm -f "$container_path" "$container_script_path"
}
