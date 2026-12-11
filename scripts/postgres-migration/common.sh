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
  local object_key container_path
  local upload_container="${MIGRATION_S3_CONTAINER:-web-folders-admin-routine-backend-1}"

  object_key="$(s3_object_key "$timestamp" "$artifact")"
  container_path="/tmp/web-folders-postgres-migration/$timestamp/$artifact"
  docker exec "$upload_container" mkdir -p \
    "/tmp/web-folders-postgres-migration/$timestamp"
  docker cp "$local_path" "$upload_container:$container_path"
  if ! docker exec -i "$upload_container" python - \
    "$container_path" "$object_key" <<'PY'
import os
import sys

import boto3
from botocore.config import Config

path, key = sys.argv[1:]
bucket = os.environ["BACKUP_S3_BUCKET"]
endpoint = os.environ.get("BACKUP_S3_ENDPOINT_URL") or None
force_path_style = os.environ.get("BACKUP_S3_FORCE_PATH_STYLE", "1") == "1"
client = boto3.client(
    "s3",
    endpoint_url=endpoint,
    region_name=os.environ.get("BACKUP_S3_REGION", "us-east-1"),
    aws_access_key_id=os.environ["BACKUP_S3_ACCESS_KEY"],
    aws_secret_access_key=os.environ["BACKUP_S3_SECRET_KEY"],
    config=Config(
        s3={"addressing_style": "path" if force_path_style else "virtual"}
    ),
)
client.upload_file(
    path,
    bucket,
    key,
    ExtraArgs={"ServerSideEncryption": "AES256"},
)
expected_size = os.path.getsize(path)
actual_size = client.head_object(Bucket=bucket, Key=key)["ContentLength"]
if actual_size != expected_size:
    raise RuntimeError(
        f"uploaded object size mismatch: expected {expected_size}, got {actual_size}"
    )
PY
  then
    docker exec "$upload_container" rm -f "$container_path" >/dev/null 2>&1 || true
    return 1
  fi
  docker exec "$upload_container" rm -f "$container_path"
}
