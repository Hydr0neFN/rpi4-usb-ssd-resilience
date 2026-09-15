#!/bin/sh
# Degraded boot: we are running from the SD clone, so push the USB SSD off the bus before
# anything can write to it. Resolved through ssd-dev.sh -- the drive is not always sda.
d=$(/usr/local/sbin/ssd-dev.sh disk 2>/dev/null) || d=""
[ -n "$d" ] && echo 1 > "/sys/block/$(basename "$d")/device/delete" 2>/dev/null
logger -t degraded-boot RUNNING-FROM-SD-CLONE-SSD-OFFLINED
date > /etc/DEGRADED-BOOT-ACTIVE
echo DEGRADED-BOOT-from-SD-clone >> /etc/motd
exit 0
