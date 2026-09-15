#!/bin/bash
# Raise an alert to the owner.
#
# Two independent paths, because the first one is not independent of what it reports on.
# Until 2026-09-15 this script was Home Assistant only: HA runs ON this box, off a database
# that lives on the USB SSD, so a storage failure is exactly the event most able to silence
# the alarm that reports it. That day it survived -- HA core stayed up and only its recorder
# DB was cut off, so the push still went out -- but the shape of the hole was real.
#
#   Path 1  Home Assistant: phone push + persistent notification. Instant and rich.
#   Path 2  the heartbeat Worker's /fail endpoint, which emails. Tried ONLY when path 1 did
#           not demonstrably succeed, so a healthy box never double-notifies.
#
# Every alert is also appended to $LOG, whether or not either path worked -- a post-mortem
# should never depend on the notification having been delivered.
set -uo pipefail

MSG="${1:-}"
[ -n "$MSG" ] || exit 0
LOG=/var/lib/ha-alert.log
URLFILE=/etc/heartbeat.url

if [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 131072 ]; then
  tail -c 65536 "$LOG" > "$LOG.trim" && mv "$LOG.trim" "$LOG"
fi

note(){ echo "$(date -Is) $*" >> "$LOG"; }

ha_ok=0
TOKEN=$(cat /root/.ha-token 2>/dev/null || echo "")
if [ -n "$TOKEN" ]; then
  for svc in persistent_notification/create notify/mobile_app_ephone; do
    # -f so a 401/404/500 is a failure rather than a silent success. The old version used
    # plain -s and could not tell the difference, which is why nothing ever fell back.
    if curl -fsS -m 5 -o /dev/null \
        -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
        -d "{\"title\":\"🚨 Pi Router\",\"message\":\"$MSG\"}" \
        "http://127.0.0.1:8123/api/services/$svc" 2>/dev/null; then
      ha_ok=1
    fi
  done
fi

if [ "$ha_ok" = 1 ]; then
  note "HA-OK $MSG"
  exit 0
fi

# Path 2. Same endpoint list and same query-string-safe suffix rewrite as heartbeat.sh:
# the URL carries ?token=..., so the /fail suffix has to go into the PATH, before the
# query string, or the token stops matching and the ping 403s.
sent=0
if [ -r "$URLFILE" ]; then
  URLS=$(tr -d '\r' < "$URLFILE" | grep -E '^https?://')
  for URL in $URLS; do
    case "$URL" in
      *\?*) TARGET="${URL%%\?*}/fail?${URL#*\?}" ;;
      *)    TARGET="${URL}/fail" ;;
    esac
    if curl -fsS -m 20 --retry 2 --retry-delay 3 -o /dev/null \
        --data-raw "ALERT $(hostname): $MSG" "$TARGET" 2>/dev/null; then
      sent=1
      break
    fi
  done
fi

if [ "$sent" = 1 ]; then
  note "HA-DOWN fell back to heartbeat worker: $MSG"
  logger -t ha-alert "HA unreachable, alert sent via heartbeat worker: $MSG"
else
  note "UNDELIVERED (both paths failed): $MSG"
  logger -t ha-alert "ALERT UNDELIVERED on both paths: $MSG"
fi
exit 0
