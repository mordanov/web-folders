#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"

timestamp="${1:-}"
if [ -z "$timestamp" ]; then
  echo "usage: $0 <timestamp> --confirm rollback" >&2
  exit 1
fi
validate_timestamp "$timestamp"
shift

rollback_confirmed=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --confirm)
      if [ "${2:-}" = rollback ]; then
        rollback_confirmed=1
        shift 2
      else
        echo "--confirm requires rollback" >&2
        exit 1
      fi
      ;;
    *)
      echo "unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

if [ "${PLAN_ONLY:-0}" = 1 ]; then
  cat <<'PLAN'
PLAN rollback step=stop-web-folders-clients
PLAN rollback step=stop-solfeo-clients
PLAN rollback step=stop-shared-target
PLAN rollback step=remove-shared-target-container
PLAN rollback step=restore-old-container-names
PLAN rollback source=web-folders-recipes-db-rollback target=web-folders-recipes-db-1
PLAN rollback step=start-source-databases
PLAN rollback step=provision-manifest-databases
PLAN rollback step=start-web-folders-clients
PLAN rollback step=start-solfeo-clients
PLAN rollback step=validate-source-health
PLAN volume deletion forbidden
PLAN
  exit 0
fi

if [ "$rollback_confirmed" -ne 1 ]; then
  echo "confirmation required for rollback" >&2
  exit 1
fi
require_value SOLFEO_DEPLOY_DIR
require_value SOLFEO_COMPOSE_FILE

state_file="${MIGRATION_STATE_DIR:-$MIGRATION_DIR/state}/$timestamp.json"
if [ ! -f "$state_file" ]; then
  echo "cutover state is missing for $timestamp" >&2
  exit 1
fi
accepted="$(
  python3 - "$state_file" <<'PY'
import json
import sys
with open(sys.argv[1]) as handle:
    state = json.load(handle)
print("1" if state.get("accepted") else "0")
PY
)"
if [ "$accepted" = 1 ]; then
  echo "rollback is disabled after cutover acceptance" >&2
  exit 1
fi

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
    | grep -Ev '^(recipes-db|assistant-db|reminders2-db|certbot|docker-cleanup)$'
}

solfeo_client_services() {
  solfeo_compose config --services \
    | grep -Ev "^${SOLFEO_POSTGRES_SERVICE:-postgres}$"
}

stop_clients() {
  local services=()
  mapfile -t services < <(web_client_services)
  [ "${#services[@]}" -eq 0 ] || web_compose stop "${services[@]}"
  services=()
  mapfile -t services < <(solfeo_client_services)
  [ "${#services[@]}" -eq 0 ] || solfeo_compose stop "${services[@]}"
  mapfile -t services < <(
    docker ps --filter label=com.docker.compose.project=solfeo-production \
      --format '{{.Names}}' \
      | grep -v "^solfeo-production-postgres-1$"
  )
  [ "${#services[@]}" -eq 0 ] || docker stop "${services[@]}"
}

start_clients() {
  local services=()
  mapfile -t services < <(web_client_services)
  [ "${#services[@]}" -eq 0 ] || web_compose start "${services[@]}"
  services=()
  mapfile -t services < <(solfeo_client_services)
  [ "${#services[@]}" -eq 0 ] || solfeo_compose start "${services[@]}"
  mapfile -t services < <(
    docker ps -a --filter label=com.docker.compose.project=solfeo-production \
      --format '{{.Names}}' \
      | grep -v "^solfeo-production-postgres-1$"
  )
  [ "${#services[@]}" -eq 0 ] || docker start "${services[@]}"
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

stop_clients

web_compose stop recipes-db >/dev/null 2>&1 || true
compose stop postgres-next >/dev/null 2>&1 || true
docker rm -f web-folders-recipes-db-1 >/dev/null 2>&1 || true

if ! docker ps -a --format '{{.Names}}' \
  | grep -qx web-folders-recipes-db-rollback; then
  echo "original recipes database container is unavailable" >&2
  exit 1
fi
docker rename \
  web-folders-recipes-db-rollback \
  web-folders-recipes-db-1

docker start \
  web-folders-recipes-db-1 \
  web-folders-assistant-db-1 \
  web-folders-reminders2-db-1 \
  solfeo-production-postgres-1
wait_for_health web-folders-recipes-db-1
wait_for_health web-folders-assistant-db-1
wait_for_health web-folders-reminders2-db-1
wait_for_health solfeo-production-postgres-1

web_compose run --rm --no-deps db-password-sync

start_clients

python3 - "$state_file" <<'PY'
import json
import os
import sys
from pathlib import Path

path = Path(sys.argv[1])
state = json.loads(path.read_text())
state["current_step"] = "rolled-back"
state["accepted"] = False
path.write_text(json.dumps(state, indent=2) + "\n")
os.chmod(path, 0o600)
PY

echo "rollback complete; original PostgreSQL containers are healthy"
