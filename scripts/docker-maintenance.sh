#!/bin/sh
# Runs inside the docker-cleanup container (docker:cli, busybox sh).
#   every CHECK_INTERVAL: check disk usage, alert to Telegram at >= DISK_ALERT_PERCENT
#                         (repeat at most every DISK_ALERT_REPEAT seconds), emergency prune at >= DISK_EMERGENCY_PERCENT
#   every PRUNE_INTERVAL: remove dangling images (old :latest left behind by deploys)
#   every FULL_PRUNE_INTERVAL: docker system prune -af, keeping anything newer than 24h
set -u

CHECK_INTERVAL="${CHECK_INTERVAL:-900}"
PRUNE_INTERVAL="${PRUNE_INTERVAL:-3600}"
FULL_PRUNE_INTERVAL="${FULL_PRUNE_INTERVAL:-86400}"
DISK_PATH="${DISK_PATH:-/host-root}"
DISK_ALERT_PERCENT="${DISK_ALERT_PERCENT:-80}"
DISK_EMERGENCY_PERCENT="${DISK_EMERGENCY_PERCENT:-90}"
DISK_ALERT_REPEAT="${DISK_ALERT_REPEAT:-21600}"
TELEGRAM_TOKEN="${DISK_ALERT_TELEGRAM_TOKEN:-}"
TELEGRAM_CHAT_ID="${DISK_ALERT_CHAT_ID:-}"
HOST_LABEL="${DISK_ALERT_HOST_LABEL:-VPS}"

log() { echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"; }

usage_percent() { df -P "$DISK_PATH" | awk 'NR==2 { sub("%", "", $5); print $5 }'; }
free_human() { df -Ph "$DISK_PATH" | awk 'NR==2 { print $4 }'; }

urlencode() { printf '%s' "$1" | sed -e 's/%/%25/g' -e 's/&/%26/g' -e 's/+/%2B/g' -e 's/ /%20/g' -e 's/:/%3A/g'; }

notify() {
  if [ -z "$TELEGRAM_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
    log "alert (telegram not configured): $1"
    return 0
  fi
  if wget -q -O /dev/null --timeout=20 \
      --post-data="chat_id=${TELEGRAM_CHAT_ID}&text=$(urlencode "$1")" \
      "https://api.telegram.org/bot${TELEGRAM_TOKEN}/sendMessage"; then
    log "alert sent: $1"
  else
    log "alert FAILED to send: $1"
  fi
}

prune_dangling() { docker image prune -f | tail -1 | sed 's/^/prune dangling: /'; }
prune_full() {
  docker system prune -af --filter "until=24h" | tail -1 | sed 's/^/prune full: /'
  docker builder prune -af --filter "until=24h" | tail -1 | sed 's/^/prune builder: /'
}

trap 'exit 0' TERM INT

last_prune=0
last_full=$(date +%s)   # first full prune one interval after start, like before
last_alert=0

log "started: check=${CHECK_INTERVAL}s prune=${PRUNE_INTERVAL}s full=${FULL_PRUNE_INTERVAL}s alert>=${DISK_ALERT_PERCENT}% emergency>=${DISK_EMERGENCY_PERCENT}%"
while :; do
  now=$(date +%s)

  if [ $((now - last_prune)) -ge "$PRUNE_INTERVAL" ]; then
    prune_dangling
    last_prune=$now
  fi
  if [ $((now - last_full)) -ge "$FULL_PRUNE_INTERVAL" ]; then
    prune_full
    last_full=$now
  fi

  used=$(usage_percent)
  if [ -n "$used" ] && [ "$used" -ge "$DISK_EMERGENCY_PERCENT" ]; then
    log "disk ${used}% >= ${DISK_EMERGENCY_PERCENT}%: emergency prune"
    prune_dangling
    prune_full
    used=$(usage_percent)
  fi
  if [ -n "$used" ] && [ "$used" -ge "$DISK_ALERT_PERCENT" ]; then
    if [ $((now - last_alert)) -ge "$DISK_ALERT_REPEAT" ]; then
      notify "⚠️ ${HOST_LABEL}: disk ${used}% used, $(free_human) free. Check: docker system df"
      last_alert=$now
    fi
  elif [ "$last_alert" -ne 0 ]; then
    notify "✅ ${HOST_LABEL}: disk back to ${used}% used"
    last_alert=0
  fi

  sleep "$CHECK_INTERVAL" & wait $!
done
