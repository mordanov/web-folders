#!/usr/bin/env bash
# Tests scripts/clone-poetry-staging.sh with stub docker/docker-compose (no real docker).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"; : > "$T/.env"; : > "$T/docker-compose.yaml"

cat > "$T/bin/stub" <<'STUB'
#!/usr/bin/env bash
echo "$(basename "$0") $*" >> "$STUB_LOG"
a="$*"
case "$a" in
  *" config"*) printf 'name: web-folders\nvolumes:\n  poetry_uploads_data:\n    name: web-folders_poetry_uploads_data\n  poetry_staging_uploads_data:\n    name: web-folders_poetry_staging_uploads_data\n' ;;
  *pg_dump*) echo "-- dump"; [ "${STUB_DUMP_FAIL:-0}" = 1 ] && { echo "pg_dump: boom" >&2; exit 1; } ;;
  *pg_database*) [ "${STUB_DB_EXISTS:-1}" = 1 ] && echo 1 ;;
  *information_schema*) echo "${STUB_TABLES:-0}" ;;
  *psql*) cat >/dev/null ;;
esac
exit 0
STUB
chmod +x "$T/bin/stub"; ln -s stub "$T/bin/docker"; ln -s stub "$T/bin/docker-compose"

fail=0
run() { # env assignments as args; sets OUT, RC, LOG
  : > "$T/log"
  OUT=$(env PATH="$T/bin:$PATH" STUB_LOG="$T/log" WEB_FOLDERS_DIR="$T" COMPOSE_FILE="$T/docker-compose.yaml" ENV_FILE="$T/.env" "$@" bash "$ROOT/scripts/clone-poetry-staging.sh" 2>&1); RC=$?
  LOG=$(cat "$T/log")
}
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "$OUT"; echo "$LOG"; fail=1; fi; }

run STUB_TABLES=3
check "a: already populated" '[ $RC = 0 ] && [[ "$OUT" == *"already populated"* ]]'
check "a: no dump/copy" '[[ "$LOG" != *pg_dump* && "$LOG" != *alpine* ]]'

run STUB_TABLES=0
check "b: exit 0" '[ $RC = 0 ]'
check "b: dump of prod db" '[[ "$LOG" == *"pg_dump"*"poetry"* ]]'
check "b: restore into staging db" '[[ "$LOG" == *psql*poetry_staging* ]]'
check "b: one alpine copy" '[ "$(grep -c alpine <<<"$LOG")" = 1 ]'
check "b: prod volume ro" '[[ "$LOG" == *"web-folders_poetry_uploads_data:/from:ro"* ]]'
check "b: stop before, start after" 'ln_stop=$(grep -n "stop poetry-staging-backend" <<<"$LOG" | cut -d: -f1); ln_alp=$(grep -n alpine <<<"$LOG" | cut -d: -f1); ln_start=$(grep -nE "(up -d|start).*poetry-staging-backend" <<<"$LOG" | tail -1 | cut -d: -f1); [ -n "$ln_stop" ] && [ "$ln_stop" -lt "$ln_alp" ] && [ "$ln_alp" -lt "$ln_start" ]'

run STUB_TABLES=0 STUB_DUMP_FAIL=1
check "c: dump failure -> non-zero" '[ $RC != 0 ]'
check "c: backend not started, no copy" '[[ "$LOG" != *alpine* ]] && ! grep -qE "(up -d|start).*poetry-staging-backend" <<<"$LOG"'

run STUB_DB_EXISTS=0
check "d: missing staging db -> non-zero" '[ $RC != 0 ] && [[ "$OUT" == *"deploy-one-db.sh"* ]]'

exit $fail
