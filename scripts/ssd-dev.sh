#!/bin/bash
# Resolve the USB SSD's CURRENT /dev name.  Usage: ssd-dev.sh [part|disk]
#
# NOTE: PARTUUID and BYID below are redacted for publication -- substitute your own.
# The kernel does not promise sda.  When the bridge drops while the filesystem is
# still mounted, the dying device keeps its sd index and the drive re-enumerates one
# letter along.  That is exactly what happened 2026-09-15: the SSD came back healthy
# as sdb within seconds, every sda-hardcoded script concluded it was dead, and
# ssd-recover.sh spent five hours power-cycling a working disk.  Nothing here may
# ever hardcode a letter again -- ask this script.
set -uo pipefail
PARTUUID=<your SSD partition PARTUUID — blkid -s PARTUUID -o value /dev/sdX1>
BYID=/dev/disk/by-id/usb-<Vendor_Model_Serial>-0:0

part=""
if [ -b "/dev/disk/by-partuuid/$PARTUUID" ]; then
  part=$(readlink -f "/dev/disk/by-partuuid/$PARTUUID")
elif [ -b "${BYID}-part1" ]; then
  part=$(readlink -f "${BYID}-part1")
else
  # blkid rescans instead of trusting udev's symlinks, which lag a re-enumeration
  part=$(blkid -c /dev/null -t "PARTUUID=$PARTUUID" -o device 2>/dev/null | head -1)
fi

disk=""
if [ -b "$BYID" ]; then
  disk=$(readlink -f "$BYID")
elif [ -n "$part" ]; then
  pk=$(lsblk -no PKNAME "$part" 2>/dev/null | head -1)
  [ -n "$pk" ] && disk="/dev/$pk"
fi

case "${1:-part}" in
  part) [ -b "$part" ] && { echo "$part"; exit 0; } ;;
  disk) [ -b "$disk" ] && { echo "$disk"; exit 0; } ;;
  *)    echo "usage: $0 [part|disk]" >&2; exit 2 ;;
esac
exit 1
