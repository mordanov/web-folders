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
    role_artifact="role-state-$source_id.jsonl"
    printf 'PLAN role export source=%s container=%s artifact=%s\n' \
      "$source_id" "$container" "$role_artifact"
    printf 'PLAN role checksum artifact=%s\n' "$role_artifact"
    printf 'PLAN role upload artifact=%s command=boto3 upload_file\n' "$role_artifact"
    printf 'PLAN role upload artifact=%s.sha256 command=boto3 upload_file\n' "$role_artifact"
  done 3< <(manifest_sources)

  while IFS=$'\t' read -r -u 3 \
    source_id container admin_role admin_database source_database \
    target_database owner action extensions
  do
    if [ "$action" = system ]; then
      printf 'PLAN skip system database=%s container=%s\n' \
        "$source_database" "$container"
      continue
    fi
    artifact="$target_database.dump"
    printf 'PLAN dump database=%s container=%s action=%s artifact=%s\n' \
      "$source_database" "$container" "$action" "$artifact"
    printf 'PLAN checksum artifact=%s\n' "$artifact"
    printf 'PLAN database upload artifact=%s command=boto3 upload_file\n' "$artifact"
    printf 'PLAN checksum upload artifact=%s.sha256 command=boto3 upload_file\n' "$artifact"
  done 3< <(manifest_databases)
  exit 0
fi

require_value BACKUP_S3_BUCKET
require_value BACKUP_S3_ACCESS_KEY
require_value BACKUP_S3_SECRET_KEY
for command_name in docker sha256sum; do
  if ! command -v "$command_name" >/dev/null 2>&1; then
    echo "$command_name is required" >&2
    exit 1
  fi
done

if ! docker exec \
  "${MIGRATION_S3_CONTAINER:-web-folders-admin-routine-backend-1}" \
  python -c 'import boto3' >/dev/null 2>&1; then
  echo "boto3 is unavailable in the admin-routine backup container" >&2
  exit 1
fi

acquire_lock
ensure_utility

dump_dir="$MIGRATION_DIR/dumps/$timestamp"
mkdir -p "$dump_dir"
chmod 700 "$dump_dir"
umask 077

last_container=""
while IFS=$'\t' read -r -u 3 \
  source_id container admin_role admin_database source_database \
  target_database owner action extensions
do
  if [ "$action" = system ]; then
    continue
  fi

  if [ "$container" != "$last_container" ]; then
    prepare_pgpass "$container" "$admin_role"
    role_state_name="role-state-$source_id.jsonl"
    compose exec -T \
      -e PGPASSFILE=/migration/.pgpass \
      migration-utility \
      psql -X -v ON_ERROR_STOP=1 \
        -h "$container" \
        -U "$admin_role" \
        -d "$admin_database" \
        -v source_container="$container" \
        -f /migration-tools/export-role-state.sql \
      > "$dump_dir/$role_state_name"
    chmod 600 "$dump_dir/$role_state_name"
    sha256sum "$dump_dir/$role_state_name" \
      > "$dump_dir/$role_state_name.sha256"
    chmod 600 "$dump_dir/$role_state_name.sha256"
    upload_artifact \
      "$dump_dir/$role_state_name" \
      "$timestamp" \
      "$role_state_name"
    upload_artifact \
      "$dump_dir/$role_state_name.sha256" \
      "$timestamp" \
      "$role_state_name.sha256"
    last_container="$container"
  fi

  artifact="$target_database.dump"
  compose exec -T migration-utility \
    mkdir -p "/migration/$timestamp"
  compose exec -T \
    -e PGPASSFILE=/migration/.pgpass \
    migration-utility \
    pg_dump \
      -h "$container" \
      -U "$admin_role" \
      -d "$source_database" \
      --format=custom \
      --compress=9 \
      --file="/migration/$timestamp/$artifact"
  compose cp \
    "migration-utility:/migration/$timestamp/$artifact" \
    "$dump_dir/$artifact"
  chmod 600 "$dump_dir/$artifact"
  sha256sum "$dump_dir/$artifact" > "$dump_dir/$artifact.sha256"
  chmod 600 "$dump_dir/$artifact.sha256"
  upload_artifact "$dump_dir/$artifact" "$timestamp" "$artifact"
  upload_artifact \
    "$dump_dir/$artifact.sha256" \
    "$timestamp" \
    "$artifact.sha256"
done 3< <(manifest_databases)

echo "database and role dumps written to $dump_dir and verified in S3"
