#!/bin/bash
# External dead-man switch.
#
# Every alert this box can raise goes through Home Assistant, which means a total
# failure -- kernel wedge, dead SD card, power cut, network gone -- raises nothing at
# all. This flips the direction: the Pi calls OUT on a schedule, and an external
# service emails the owner when the calls stop.
#
# /etc/heartbeat.url holds ONE URL PER LINE. They are equivalent endpoints for the same
# Worker; the extra lines exist only so that a DNS problem, an expired domain or a
# network that blanket-blocks one hostname cannot silence the alarm. The first one that
# accepts the ping wins. Without the file this script exits 0 and does nothing, so it is
# safe to enable before any of it is set up.
set -uo pipefail

URLFILE=/etc/heartbeat.url
[ -r "$URLFILE" ] || exit 0
URLS=$(tr -d '\r' < "$URLFILE" | grep -E '^https?://')
[ -n "$URLS" ] || exit 0

# Compact health summary, sent as the ping body so the dashboard shows why, not just when.
ROOTSRC=$(findmnt -n -o SOURCE / 2>/dev/null)
# Not just "is something mounted there": on 2026-09-15 the SSD came back under a different
# /dev name and the binds stayed severed while /mnt/ssd itself looked fine. Report the
# device node and the bind count so the dashboard body shows which of those it is.
SSD=$(mountpoint -q /mnt/ssd && echo up || echo DOWN)
SSDDEV=$(findmnt -n -o SOURCE /mnt/ssd 2>/dev/null || echo -)
BINDS_OK=0; BINDS_N=0
for b in /var/lib/qbt /var/lib/homeassistant/homeassistant/ha-db          /home/uosserver/.local/share/containers /opt/price-tracker/data; do
  [ -d "$b" ] || continue
  BINDS_N=$((BINDS_N+1))
  mountpoint -q "$b" && BINDS_OK=$((BINDS_OK+1))
done
QBT=$(systemctl is-active qbittorrent 2>/dev/null)
HA=$(curl -s -o /dev/null -m 8 -w '%{http_code}' http://127.0.0.1:8123/ 2>/dev/null)
FAILED=$(systemctl --failed --no-legend --no-pager 2>/dev/null | wc -l)
ROOTPCT=$(df --output=pcent / 2>/dev/null | tail -1 | tr -d ' %')
# grep -c prints 0 AND exits 1 when there are no matches, so a || fallback would print a
# second zero on top of it and make this two lines instead of one.
RECOV=$(grep -c 'recovery complete' /var/lib/ssd-recover.log 2>/dev/null)
RECOV=${RECOV:-0}
UP=$(uptime -p 2>/dev/null)

BODY="root=$ROOTSRC ssd=$SSD dev=$SSDDEV binds=$BINDS_OK/$BINDS_N qbt=$QBT ha_http=$HA failed_units=$FAILED root_used=${ROOTPCT}% ssd_recoveries=$RECOV $UP"

# Report a failure state to the monitor when something is actually wrong, so the
# owner hears about degradation, not only about total silence.
SUFFIX=""
[ "$FAILED" -gt 0 ] 2>/dev/null && SUFFIX="/fail"
# Home Assistant (hassio-supervisor + the core container) needs several minutes after a
# reboot before :8123 answers, but this timer first fires at OnBootSec=90s. Without a
# grace window every reboot mails one "degraded" alert that is already false by the time
# it is read -- the exact "silence on successful recovery" rule this box follows
# everywhere else. Inside the window HA being down is still reported in the body, it just
# does not set the fail suffix; after it, it does.
UPSEC=$(cut -d. -f1 /proc/uptime 2>/dev/null); UPSEC=${UPSEC:-99999}
HA_GRACE=900
case "$HA" in
  200|30[123]|401) : ;;
  *) if [ "$UPSEC" -ge "$HA_GRACE" ] 2>/dev/null; then SUFFIX="/fail"; fi ;;
esac
[ "${ROOTPCT:-0}" -ge 90 ] 2>/dev/null && SUFFIX="/fail"

# The SSD going away is a fail condition in its own right. It was not one before
# 2026-09-15, when the drive was unmounted for five hours and the only reason this pinged
# /fail at all was the recovery unit happening to land in a failed state -- had it merely
# kept retrying quietly, the body would have read ssd=DOWN and nobody would have been
# told. Same for a bind that did not come back: the mount can be up while the data is not
# where the services look for it. Short boot grace so a reboot cannot mail a false alarm.
if [ "$UPSEC" -ge 180 ] 2>/dev/null; then
  [ "$SSD" = DOWN ] && SUFFIX="/fail"
  [ "$BINDS_OK" -lt "$BINDS_N" ] 2>/dev/null && SUFFIX="/fail"
fi

# The URL carries ?token=..., so appending /fail to the whole string would put the suffix
# inside the query value: the token stops matching and every degraded ping 403s. The
# suffix has to go into the PATH, before the query string.
sent=0
for URL in $URLS; do
  case "$URL" in
    *\?*) TARGET="${URL%%\?*}${SUFFIX}?${URL#*\?}" ;;
    *)    TARGET="${URL}${SUFFIX}" ;;
  esac
  if curl -fsS -m 20 --retry 2 --retry-delay 3 --data-raw "$BODY" "$TARGET" >/dev/null 2>&1; then
    sent=1
    break
  fi
done

if [ "$sent" -eq 0 ]; then
  logger -t heartbeat "no heartbeat endpoint accepted the ping"
fi
exit 0
