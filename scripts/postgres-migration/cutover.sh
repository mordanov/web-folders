#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"

timestamp="${1:-}"
if [ -z "$timestamp" ]; then
  echo "usage: $0 <timestamp> [--confirm <step> ...] [--accept]" >&2
  exit 1
fi
validate_timestamp "$timestamp"
shift

declare -A confirmed_steps=()
accept_cutover=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --confirm)
      if [ "$#" -lt 2 ]; then
        echo "--confirm requires a step name" >&2
        exit 1
      fi
      confirmed_steps["$2"]=1
      shift 2
      ;;
    --accept)
      accept_cutover=1
      shift
      ;;
    *)
      echo "unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

if [ "${PLAN_ONLY:-0}" = 1 ]; then
  cat <<'PLAN'
PLAN cutover step=stop-web-folders-clients
PLAN cutover step=stop-solfeo-clients
PLAN cutover step=verify-zero-source-writes
PLAN cutover step=capture-final-backups
PLAN cutover step=reset-rehearsal-target
PLAN cutover step=restore-and-validate-target
PLAN cutover step=provision-current-manifest-databases
PLAN cutover step=stop-source-databases
PLAN cutover step=preserve-recipes-container
PLAN cutover step=expose-shared-service
PLAN cutover step=start-web-folders-clients
PLAN cutover step=start-solfeo-clients
PLAN cutover step=validate-production-target
PLAN cutover step=await-acceptance
PLAN volume deletion forbidden
PLAN acceptance transition requires --accept
PLAN
  exit 0
fi

if [ "$accept_cutover" -eq 0 ] \
  && [ "${confirmed_steps[stop-web-folders-clients]:-0}" != 1 ]; then
  echo "confirmation required for stop-web-folders-clients" >&2
  exit 1
fi

require_value SOLFEO_DEPLOY_DIR
require_value SOLFEO_COMPOSE_FILE
require_value BACKUP_S3_BUCKET
require_value BACKUP_S3_ACCESS_KEY
require_value BACKUP_S3_SECRET_KEY

state_dir="${MIGRATION_STATE_DIR:-$MIGRATION_DIR/state}"
state_file="$state_dir/$timestamp.json"

web_compose() {
  "${COMPOSE[@]}" -f "$BASE_COMPOSE_FILE" "$@"
}

solfeo_compose() {
  local compose_args=()
  if [ -n "${SOLFEO_ENV_FILE:-}" ]; then
    compose_args+=(--env-file "$SOLFEO_ENV_FILE")
  fi
  if [ -n "${SOLFEO_IMAGES_ENV_FILE:-}" ]; then
    compose_args+=(--env-file "$SOLFEO_IMAGES_ENV_FILE")
  fi
  compose_args+=(-f "$SOLFEO_COMPOSE_FILE")
  if [ -n "${SOLFEO_PROXY_COMPOSE_FILE:-}" ]; then
    compose_args+=(-f "$SOLFEO_PROXY_COMPOSE_FILE")
  fi
  (
    cd "$SOLFEO_DEPLOY_DIR"
    "${COMPOSE[@]}" "${compose_args[@]}" "$@"
  )
}

web_client_services() {
  web_compose config --services \
    | grep -Ev '^(recipes-db|assistant-db|reminders2-db|admin-routine-backend|certbot|docker-cleanup)$'
}

solfeo_client_services() {
  solfeo_compose config --services \
    | grep -Ev "^${SOLFEO_POSTGRES_SERVICE:-postgres}$"
}

stop_web_clients() {
  local services=()
  mapfile -t services < <(web_client_services)
  [ "${#services[@]}" -eq 0 ] || web_compose stop "${services[@]}"
}

start_web_clients() {
  local include_external="${1:-0}"
  local services=() service
  while IFS= read -r service; do
    if [ "$include_external" -eq 0 ] && [ "$service" = nginx ]; then
      continue
    fi
    services+=("$service")
  done < <(web_client_services)
  [ "${#services[@]}" -eq 0 ] || web_compose up -d --no-build "${services[@]}"
}

stop_solfeo_clients() {
  local services=()
  mapfile -t services < <(solfeo_client_services)
  [ "${#services[@]}" -eq 0 ] || solfeo_compose stop "${services[@]}"
  mapfile -t services < <(
    docker ps --filter label=com.docker.compose.project=solfeo-production \
      --format '{{.Names}}' \
      | grep -v "^solfeo-production-postgres-1$"
  )
  [ "${#services[@]}" -eq 0 ] || docker stop "${services[@]}"
}

start_solfeo_clients() {
  local services=()
  mapfile -t services < <(solfeo_client_services)
  [ "${#services[@]}" -eq 0 ] || solfeo_compose start "${services[@]}"
  mapfile -t services < <(
    docker ps -a --filter label=com.docker.compose.project=solfeo-production \
      --format '{{.Names}}' \
      | grep -v "^solfeo-production-postgres-1$"
  )
  [ "${#services[@]}" -eq 0 ] || docker start "${services[@]}"
}

require_confirmation() {
  local step="$1"
  if [ "${confirmed_steps[$step]:-0}" != 1 ]; then
    echo "confirmation required for $step" >&2
    exit 1
  fi
}

write_state() {
  local step="$1"
  local accepted="$2"
  mkdir -p "$state_dir"
  chmod 700 "$state_dir"
  python3 - "$state_file" "$timestamp" "$step" "$accepted" <<'PY'
import json
import os
import sys
from pathlib import Path

path, timestamp, step, accepted = sys.argv[1:]
Path(path).parent.mkdir(parents=True, exist_ok=True)
Path(path).write_text(
    json.dumps(
        {
            "timestamp": timestamp,
            "current_step": step,
            "accepted": accepted == "1",
        },
        indent=2,
    )
    + "\n"
)
os.chmod(path, 0o600)
PY
}

verify_zero_source_writes() {
  local source_id container admin_role admin_database connections
  while IFS=$'\t' read -r -u 3 \
    source_id container admin_role admin_database
  do
    connections="$(
      docker exec "$container" \
        psql -X -v ON_ERROR_STOP=1 -At \
          -U "$admin_role" \
          -d "$admin_database" \
          -c "
SELECT count(*)
FROM pg_stat_activity
WHERE datname IS NOT NULL
  AND pid <> pg_backend_pid()
  AND backend_type = 'client backend';
"
    )"
    if [ "$connections" != 0 ]; then
      echo "$container still has $connections client connections" >&2
      exit 1
    fi
  done 3< <(manifest_sources)
}

wait_for_health() {
  local container="$1"
  local attempt
  for attempt in $(seq 1 60); do
    if [ "$(docker inspect -f '{{.State.Health.Status}}' "$container")" = healthy ]; then
      return 0
    fi
    sleep 2
  done
  echo "$container did not become healthy" >&2
  return 1
}

if [ "$accept_cutover" -eq 1 ]; then
  if [ ! -f "$state_file" ]; then
    echo "cutover state is missing for $timestamp" >&2
    exit 1
  fi
  state="$(
    python3 - "$state_file" <<'PY'
import json
import sys
with open(sys.argv[1]) as handle:
    print(json.load(handle)["current_step"])
PY
  )"
  if [ "$state" != await-acceptance ]; then
    echo "cutover is not ready for acceptance (current step: $state)" >&2
    exit 1
  fi
  web_compose start nginx
  write_state accepted 1
  echo "cutover accepted; rollback is now disabled"
  exit 0
fi

require_confirmation stop-web-folders-clients
write_state stopping-clients 0
stop_web_clients

require_confirmation stop-solfeo-clients
stop_solfeo_clients

require_confirmation verify-zero-source-writes
verify_zero_source_writes

require_confirmation capture-final-backups
write_state capturing-final-backups 0
compose up -d migration-utility
ensure_utility
web_compose start admin-routine-backend
"$SCRIPT_DIR/inventory.sh" "$timestamp"
"$SCRIPT_DIR/dump-all.sh" "$timestamp"

require_confirmation reset-rehearsal-target
write_state resetting-rehearsal-target 0
compose rm -sf postgres-next migration-utility
docker volume rm web-folders_shared_postgres_data
compose up -d postgres-next migration-utility
wait_for_health "$(compose ps -q postgres-next)"
compose exec -T migration-utility true

require_confirmation restore-and-validate-target
write_state restoring-target 0
web_compose stop admin-routine-backend
"$SCRIPT_DIR/restore-all.sh" "$timestamp"
require_confirmation provision-current-manifest-databases
compose run --rm --no-deps -e DB_HOST=postgres-next db-password-sync
"$SCRIPT_DIR/validate-target.sh" "$timestamp"

require_confirmation stop-source-databases
write_state stopping-sources 0
docker stop \
  web-folders-recipes-db-1 \
  web-folders-assistant-db-1 \
  web-folders-reminders2-db-1 \
  solfeo-production-postgres-1

require_confirmation preserve-recipes-container
if docker ps -a --format '{{.Names}}' | grep -qx web-folders-recipes-db-rollback; then
  echo "rollback container already exists" >&2
  exit 1
fi
docker rename \
  web-folders-recipes-db-1 \
  web-folders-recipes-db-rollback

require_confirmation expose-shared-service
compose stop postgres-next
web_compose up -d --no-deps recipes-db
wait_for_health web-folders-recipes-db-1

require_confirmation start-web-folders-clients
start_web_clients 0

require_confirmation start-solfeo-clients
start_solfeo_clients

require_confirmation validate-production-target
TARGET_SERVICE=recipes-db \
TARGET_HOST=recipes-db \
  "$SCRIPT_DIR/validate-target.sh" "$timestamp"

require_confirmation await-acceptance
write_state await-acceptance 0
echo "production target is validated; run this command with --accept after smoke tests"
