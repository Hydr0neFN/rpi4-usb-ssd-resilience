#!/bin/bash
# Sustained read/write soak against the USB SSD. The link fault only ever showed up as a
# re-enumeration, so the pass/fail signal is the USB device number, not throughput.
LOG=/var/lib/ssd-soak.log
F=/mnt/ssd/.soaktest
SZ=${1:-4}   # GiB
ts(){ date -Is; }
say(){ echo "$(ts) $*" >> "$LOG"; }
devnum(){ D=$(/usr/local/sbin/usbdev-rtl9210.sh 2>/dev/null) && cat "$D/devnum" 2>/dev/null || echo ABSENT; }
smart(){ timeout 20 smartctl -A -d sat "$(/usr/local/sbin/ssd-dev.sh disk)" 2>/dev/null | awk '$1==12{p=$10} $1==192{r=$10} $1==194{t=$10} END{print "power_cycles="p" retract="r" temp="t"C"}'; }

exec 8>/run/ssd-recover.lock
if ! flock -w 60 8; then say "ABORT: could not take ssd-recover lock"; exit 1; fi

say "=== SOAK START ${SZ}GiB devnum=$(devnum) $(smart) free=$(df -h --output=avail /mnt/ssd | tail -1 | tr -d ' ') ==="
mountpoint -q /mnt/ssd || { say "ABORT: /mnt/ssd not mounted"; exit 1; }

D0=$(devnum)
W=$(dd if=/dev/urandom of="$F" bs=1M count=$((SZ*1024)) oflag=direct 2>&1 | tail -1)
say "WRITE $W"
sync
D1=$(devnum)
say "after write: devnum=$D1 $(smart)"

echo 3 > /proc/sys/vm/drop_caches
R=$(dd if="$F" of=/dev/null bs=1M iflag=direct 2>&1 | tail -1)
say "READ  $R"
D2=$(devnum)
say "after read: devnum=$D2 $(smart)"

# second pass, mixed: rewrite while reading, to stress the bridge harder than a linear copy
dd if=/dev/zero of="$F.b" bs=1M count=$((SZ*512)) oflag=direct 2>/dev/null &
WPID=$!
dd if="$F" of=/dev/null bs=1M iflag=direct 2>/dev/null &
RPID=$!
wait $WPID $RPID
sync
D3=$(devnum)
say "after mixed r/w: devnum=$D3 $(smart)"

rm -f "$F" "$F.b"; sync
FS=$(dumpe2fs -h "$(/usr/local/sbin/ssd-dev.sh part)" 2>/dev/null | awk -F: '/Filesystem state/{gsub(/^ +/,"",$2);print $2}')
ERRS=$(dmesg | grep -cE "I/O error|EXT4-fs error|blk_update_request")
if [ "$D0" = "$D3" ] && [ "$D0" != "ABSENT" ]; then
  say "=== SOAK PASS: devnum stable at $D0 through write+read+mixed, fs=$FS, io_err_lines=$ERRS ==="
else
  say "=== SOAK FAIL: devnum $D0 -> $D3 (link dropped under load), fs=$FS, io_err_lines=$ERRS ==="
  /usr/local/sbin/ha-alert.sh "SSD soak test FAILED: link dropped under sustained load ($D0 -> $D3)"
fi
