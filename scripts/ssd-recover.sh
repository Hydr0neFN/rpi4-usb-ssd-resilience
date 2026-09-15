#!/bin/bash
# Bring the USB SSD back after an intermittent disconnect, with no human hands.
# Triggered by udev when 0bda:9210 reappears (ssd-recover.service, arg "udev") and by
# ssd-recover.timer every 60s (ssd-recover-check.service, arg "timer").
#
# Measured on this hardware 2026-08-27 by unbinding the USB device live:
#   - a plain SCSI host rescan does NOT recover this bridge
#   - toggling /sys/bus/usb/devices/<bridge>/authorized 0 -> 1 DOES
# so the escalation ladder below is ordered by what actually worked, not by theory.
#
# 2026-09-15 rewrite, after this script failed a real incident for five hours:
#   - the device is resolved through ssd-dev.sh, never hardcoded as sda1.  The drive
#     came back as sdb and this script declared it dead while it sat there healthy.
#   - all four binds are restored, not just qbt.  ha-db, the rootless-podman store and
#     price-tracker were added to fstab after this script was written and it had never
#     learned about them.
#   - dependent services are restarted, because a process that held the vanished mount
#     keeps its own dead view of it forever (HA's recorder, UniFi's rootless podman).
#   - repeated failure now backs off instead of power-cycling the port every 60s.
set -uo pipefail

LOG=/var/lib/ssd-recover.log
LOCK=/run/ssd-recover.lock
FAILS=/run/ssd-recover.fails
ALERTED=/run/ssd-recover.alerted
DEPS=/run/ssd-recover.deps
# No fallback path here on purpose. The old default of 2-1 was a guess, and 2-1 now holds
# a different peripheral -- deauthorising it would drop an unrelated device while doing
# nothing at all for the SSD. If the bridge cannot be located, escalation is skipped.
USBDEV=$(/usr/local/sbin/usbdev-rtl9210.sh 2>/dev/null || echo "")
USBIF=""
[ -n "$USBDEV" ] && USBIF="$(basename "$USBDEV"):1.0"

# Never cache this: between one loop iteration and the next the kernel may hand the
# drive a different letter, and the whole point of the rewrite is to survive that.
dev_part(){ /usr/local/sbin/ssd-dev.sh part 2>/dev/null; }

# Everything fstab binds out of /mnt/ssd. Keep in sync with /etc/fstab.
BINDS=(
  /var/lib/qbt
  /var/lib/homeassistant/homeassistant/ha-db
  /home/uosserver/.local/share/containers
  /opt/price-tracker/data
)

# A loose connector can flap many times per second. Without this, udev would start a
# fresh recovery for every flap and they would fight each other over the same device.
# Non-blocking: if a recovery is already in flight, this invocation simply steps aside.
# Taken BEFORE the log rotation below: two concurrent runs would otherwise race on the
# same $LOG.trim, and the mv would swap the inode out from under an already-redirected
# stdout, sending every later line of that run into unlinked space.
exec 9>"$LOCK"
if ! flock -n 9; then
  logger -t ssd-recover "another recovery already running (trigger=${1:-manual}), skipping"
  exit 0
fi

if [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 262144 ]; then
  tail -c 131072 "$LOG" > "$LOG.trim" && mv "$LOG.trim" "$LOG"
fi
exec >> "$LOG" 2>&1

log(){ echo "$(date -Is) $*"; logger -t ssd-recover -- "$*"; }

# Rate-limited: a drive that is genuinely gone must not push a notification every 60s all
# night. The first one still goes out immediately.
alert(){
  local now last=0
  now=$(date +%s)
  [ -f "$ALERTED" ] && last=$(cat "$ALERTED" 2>/dev/null || echo 0)
  case "$last" in *[!0-9]*|"") last=0 ;; esac
  [ $(( now - last )) -ge 1800 ] || return 0
  echo "$now" > "$ALERTED"
  [ -x /usr/local/sbin/ha-alert.sh ] && /usr/local/sbin/ha-alert.sh "$*" >/dev/null 2>&1
}

# Do not announce the run yet. The timer fires this every 60s, and on a healthy box every
# one of those runs used to write a line to the log and to the journal -- which is what
# wrapped the (tmpfs, 16 MB) journal in ~2h and destroyed the record of the last reboot.
# The header is written below, once the fast path has decided this run will actually do
# something.
TRIGGER="${1:-manual}"

# An empty or garbled state file used to make every later arithmetic test abort with
# "integer expression expected", which would take the whole backoff out with it.
fail_count(){
  local v
  v=$(cat "$FAILS" 2>/dev/null || echo 0)
  case "$v" in ""|*[!0-9]*) v=0 ;; esac
  echo "$v"
}

# restore_binds: a bind whose backing mount vanished is simply gone from the mount table.
# Re-mounting /mnt/ssd does NOT bring the binds back; fstab entries have to be replayed.
# A bind that survived the disconnect still satisfies mountpoint(1) while pointing at the
# dead device -- the exact shape of the 2026-09-15 failure, where the drive came back one
# letter along. Compare the source against the SSD current node, not just "is something
# mounted here".
bind_is_stale(){
  local src cur
  src=$(findmnt -n -o SOURCE "$1" 2>/dev/null) || return 1
  cur=$(dev_part) || return 1
  [ -n "$cur" ] || return 1
  case "$src" in "$cur"|"$cur"[*) return 1 ;; *) return 0 ;; esac
}

restore_binds(){
  local t rc=0
  for t in "${BINDS[@]}"; do
    [ -d "$t" ] || continue
    if mountpoint -q "$t" && bind_is_stale "$t"; then
      log "stale bind at $t (source $(findmnt -n -o SOURCE "$t" 2>/dev/null)) -> detaching"
      umount -l "$t" 2>/dev/null
      sleep 1
    fi
    mountpoint -q "$t" && continue
    if mount "$t" 2>/dev/null; then
      log "re-bound $t"
    else
      log "WARNING: bind of $t failed"
      rc=1
    fi
  done
  return $rc
}

# restart_dependents: re-binding on the host is not enough. A process that had the mount
# open when it vanished keeps a private, dead view of it -- docker resolves its binds at
# container start, and rootless podman pins its own mount namespace via the pause process.
# Both must be restarted or they will run against a filesystem that no longer exists.
# Rate-limited to one pass per 10 minutes. Everything below restarts services and the
# timer calls this every 60s: without the gate, a dependent that fails to come up for its
# own reasons turns into a restart storm.
restart_dependents(){
  local now last=0
  now=$(date +%s)
  [ -f "$DEPS" ] && last=$(cat "$DEPS" 2>/dev/null || echo 0)
  case "$last" in *[!0-9]*|"") last=0 ;; esac
  if [ $(( now - last )) -lt 600 ]; then
    log "dependents restarted $(( now - last ))s ago, holding off"
    return 0
  fi
  echo "$now" > "$DEPS"

  # Home Assistant: recorder DB lives on the SSD. If the container cannot see the DB file
  # the bind inside it is stale, whatever the host mount table says.
  if command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx homeassistant; then
    # -e, not -s: a freshly checkpointed SQLite DB can legitimately be 0 bytes, and
    # restarting HA every time that happened would be an outage of its own making.
    if ! docker exec homeassistant test -e /config/ha-db/home-assistant_v2.db 2>/dev/null; then
      log "HA container has a stale view of ha-db -> restarting it"
      docker restart homeassistant >/dev/null 2>&1 && log "homeassistant restarted"
    fi
  fi

  # UniFi OS Server: rootless podman. Restarting the unit alone is not enough -- the new
  # podman client joins the surviving user namespace, which still points at the dead
  # device, and fails with EIO on the storage path. The user session has to go first.
  if systemctl is-enabled uosserver.service >/dev/null 2>&1 \
     && ! systemctl is-active uosserver.service >/dev/null 2>&1; then
    log "uosserver down -> clearing the rootless podman namespace and restarting"
    systemctl stop uosserver.service 2>/dev/null
    loginctl terminate-user uosserver 2>/dev/null
    sleep 5
    pkill -9 -u uosserver 2>/dev/null
    sleep 2
    # terminate-user tears down the lingering manager; podman needs it back before start
    loginctl enable-linger uosserver 2>/dev/null
    sleep 5
    systemctl reset-failed uosserver.service 2>/dev/null
    systemctl start uosserver.service 2>/dev/null && log "uosserver restarted"
  fi

  if systemctl is-enabled qbittorrent >/dev/null 2>&1 \
     && ! systemctl is-active qbittorrent >/dev/null 2>&1; then
    systemctl restart qbittorrent && log "qbittorrent restarted"
  fi
}

# mount_ssd: mount, then make sure we did not land read-only. A dirty ext4 replays its
# journal automatically, but a filesystem with real errors mounts ro (or not at all) and
# every write then fails silently. Only in that case do we run a conservative preen fsck.
mount_ssd() {
  local DEV
  mount /mnt/ssd 2>/dev/null
  if mountpoint -q /mnt/ssd && ! findmnt -n -o OPTIONS /mnt/ssd | grep -Eq '(^|,)ro(,|$)'; then
    # writable smoke test: options can lie if the fs flipped ro after an error
    if touch /mnt/ssd/.rwtest 2>/dev/null; then
      rm -f /mnt/ssd/.rwtest
      return 0
    fi
    log "mounted but NOT writable -> treating as dirty"
  fi
  # not mounted, or mounted read-only / unwritable
  if mountpoint -q /mnt/ssd; then
    umount /mnt/ssd 2>/dev/null || umount -l /mnt/ssd 2>/dev/null
    sleep 1
  fi
  DEV=$(dev_part)
  [ -b "$DEV" ] || { log "no SSD partition to fsck"; return 1; }
  # Running e2fsck against a still-mounted filesystem corrupts it. If we cannot get
  # it detached, stop here and let a human look instead.
  if findmnt -S "$DEV" >/dev/null 2>&1; then
    log "REFUSING e2fsck: $DEV is still mounted somewhere"
    alert "RPi4: SSD is stuck mounted and unwritable; refusing to fsck it. Needs a human."
    return 1
  fi
  log "running e2fsck -p (safe repairs only) on $DEV"
  timeout 900 e2fsck -p "$DEV"
  rc=$?
  # 0 = clean, 1 = errors corrected. >=2 needs a human.
  if [ "$rc" -ge 2 ]; then
    log "e2fsck returned $rc -- manual intervention required, NOT mounting"
    alert "RPi4: SSD filesystem needs a manual fsck (e2fsck rc=$rc). OS is fine, root is on SD. qbittorrent stays down."
    return 1
  fi
  log "e2fsck rc=$rc, retrying mount"
  mount /mnt/ssd 2>/dev/null && mountpoint -q /mnt/ssd
}

# 0. Fast path: everything already healthy.
if mountpoint -q /mnt/ssd && timeout 5 stat /mnt/ssd >/dev/null 2>&1 \
   && timeout 5 touch /mnt/ssd/.rwtest 2>/dev/null; then
  rm -f /mnt/ssd/.rwtest
  rm -f "$FAILS" "$ALERTED"
  missing=0
  for t in "${BINDS[@]}"; do
    [ -d "$t" ] || continue
    if ! mountpoint -q "$t" || bind_is_stale "$t"; then missing=1; fi
  done
  # The disk can also come back without this script (a reboot, a manual mount) and leave a
  # dependent dead behind it. Checking uosserver here is what stops that going unnoticed
  # until someone opens the UniFi console.
  if [ "$missing" = 0 ] && systemctl is-enabled uosserver.service >/dev/null 2>&1 \
     && ! systemctl is-active uosserver.service >/dev/null 2>&1; then
    missing=1
  fi
  if [ "$missing" = 1 ]; then
    log "--- trigger=$TRIGGER ---"
    restore_binds
    restart_dependents
  fi
  exit 0
fi

# Past the fast path: something is actually wrong, so every run from here is worth a line.
log "--- trigger=$TRIGGER ---"

# Back off after repeated failure. Before this, a drive that stayed away made the timer
# deauthorise and reauthorise the port every 60s indefinitely -- on 2026-09-15 that ran
# for five hours against a disk that was actually fine, and the churn is what kept it
# from settling. After 5 consecutive failures only 1 run in 10 does the physical
# escalation; the cheap re-mount check still runs every time.
CONSEC=$(fail_count)
ESCALATE=1
if [ "$CONSEC" -ge 5 ] && [ $(( CONSEC % 10 )) -ne 0 ]; then
  ESCALATE=0
  log "backing off: $CONSEC consecutive failures, skipping USB escalation this run"
fi

# 1. A mount whose device vanished will hang every process that touches it.
#    Stop the one service that actually holds file handles there before detaching,
#    rather than fuser -k, which would also take docker and Home Assistant down.
if mountpoint -q /mnt/ssd; then
  log "stale mount at /mnt/ssd -> stopping qbittorrent, then lazy unmount"
  systemctl stop qbittorrent 2>/dev/null
  for t in "${BINDS[@]}"; do mountpoint -q "$t" && umount -l "$t"; done
  umount -l /mnt/ssd
  sleep 2
  mountpoint -q /mnt/ssd && log "WARNING: /mnt/ssd still shows as a mountpoint after lazy unmount"
fi

# 2. Get the block device back.
attempt=0
while [ ! -b "$(dev_part)" ] && [ "$attempt" -lt 4 ]; do
  attempt=$((attempt+1))
  log "SSD partition absent, recovery attempt $attempt"

  # 2a. cheapest: ask the SCSI layer to look again
  for h in /sys/class/scsi_host/host*; do echo "- - -" > "$h/scan" 2>/dev/null; done
  sleep 5
  [ -b "$(dev_part)" ] && break

  # In backoff the cheap SCSI rescan is the entire run -- repeating it three more times
  # would find nothing new, so end the loop rather than skip a single step.
  [ "$ESCALATE" = 1 ] || break

  # 2b. the one that actually works on the RTL9210: deauthorise and reauthorise, forcing
  #     a full re-enumeration instead of the half-initialised xhci reset loop it otherwise
  #     gets stuck in
  if [ -n "$USBDEV" ] && [ -w "$USBDEV/authorized" ]; then
    log "authorized toggle on $USBDEV"
    echo 0 > "$USBDEV/authorized" 2>/dev/null
    sleep 4
    echo 1 > "$USBDEV/authorized" 2>/dev/null
    # 12s was not enough: bridge boot + NVMe inquiry + partition scan can outlast it, and
    # a premature verdict here is what starts the next toggle mid-enumeration.
    sleep 20
  else
    log "WARNING: $USBDEV/authorized not writable (bridge not enumerated at all)"
    sleep 10
  fi
  [ -b "$(dev_part)" ] && break

  # 2c. last resort: re-bind the usb-storage interface
  # Go through the interface own driver link rather than naming usb-storage: this bridge
  # has run on uas since 2026-08-29, so the hardcoded usb-storage path wrote into nowhere
  # and the whole step silently did nothing.
  if [ -n "$USBIF" ] && [ -e "/sys/bus/usb/devices/$USBIF/driver" ]; then
    drv=$(basename "$(readlink -f "/sys/bus/usb/devices/$USBIF/driver")")
    log "unbind/bind $USBIF from $drv"
    echo "$USBIF" > "/sys/bus/usb/drivers/$drv/unbind" 2>/dev/null
    sleep 3
    echo "$USBIF" > "/sys/bus/usb/drivers/$drv/bind" 2>/dev/null
    sleep 10
  fi
done

DEV=$(dev_part)
if [ ! -b "$DEV" ]; then
  echo $(( CONSEC + 1 )) > "$FAILS"
  log "FAILED: SSD partition still absent after $attempt attempts (consecutive failures: $(( CONSEC + 1 )))"
  # Alert on the first failure and then only every 30th run, so a genuinely dead drive
  # does not spam an hourly notification channel all night.
  if [ "$CONSEC" = 0 ] || [ $(( CONSEC % 30 )) -eq 0 ]; then
    alert "RPi4: USB SSD did not come back after $attempt recovery attempts. OS is fine (root is on SD); qbittorrent stays down."
  fi
  exit 1
fi
log "SSD partition present at $DEV after $attempt attempt(s)"
udevadm settle --timeout=20 || true

# 3. Mount (with the read-only / dirty handling above).
if mount_ssd; then
  log "mounted /mnt/ssd rw"
else
  echo $(( CONSEC + 1 )) > "$FAILS"
  log "FAILED: could not get /mnt/ssd mounted read-write"
  exit 1
fi

rm -f "$FAILS" "$ALERTED"
restore_binds
restart_dependents
log "recovery complete"
