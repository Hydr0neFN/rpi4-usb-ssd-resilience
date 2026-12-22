[Back to README](../README.md)

# Recovery design and the bugs behind it

## The fix

**Invert the roles.** Root on the SD card; the SSD demoted to a `nofail` data mount.

```
# /etc/fstab
PARTUUID=<ssd>  /mnt/ssd  ext4  nofail,noatime,x-systemd.device-timeout=10,x-systemd.mount-timeout=20  0 0
/mnt/ssd/var/lib/<app>  /var/lib/<app>  none  bind,nofail,x-systemd.requires=/mnt/ssd  0 0
```

Plus `RequiresMountsFor=` on the service that uses the data, so it cannot start against
an empty mountpoint and quietly corrupt its own state.

**Harden the bridge** on the kernel command line:

```
usb-storage.quirks=0bda:9210:u    # IGNORE_UAS -> bulk-only transport
usbcore.quirks=0bda:9210:k        # NO_LPM -> stop the U1/U2 negotiation that was failing
usbcore.autosuspend=-1
```

and give the SCSI layer room to retry instead of giving up, via udev:

```
ACTION=="add|change", KERNEL=="sd[a-z]", SUBSYSTEMS=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="9210", \
  RUN+="/bin/sh -c 'echo 180 > /sys/block/%k/device/timeout; echo 60 > /sys/block/%k/device/eh_timeout'"
```

Confirmation it took effect:

```
usb 2-1: UAS is ignored for this device, using usb-storage instead
usb-storage 2-1:1.0: Quirks match for vid 0bda pid 9210: 800000
```

and the `U1 failed` line stops appearing. On the day I applied this, sequential read measured
~153 MB/s. The next day's soak, still on bulk-only, read back at 291 MB/s, so treat 153 as one
reading and not as the price of bulk-only.

**Later:** on 2026-08-29 I removed the `:u` (IGNORE_UAS) quirk again. The drops had turned out to
be the socket, and the bridge has run on UAS since. `usb-harden.sh` still adds all three
parameters, so delete that line unless you want bulk-only.

> **Order matters.** Apply the USB quirks only *after* root is off the SSD. If bulk-only
> transport turns out to break your bridge while root still lives on it, the machine will
> not boot — and you may not be there to fix it.

## Three bugs found by actually testing it

None of these show up until you pull the disk. Simulate it at the bus level:

```
echo 2-1 > /sys/bus/usb/drivers/usb/unbind    # yank
echo 2-1 > /sys/bus/usb/drivers/usb/bind      # plug back in
```

**Bug 1 — the bridge does not come back on its own.** After a rebind it re-enumerates
(`lsusb` sees it, `usb-storage` attaches, a SCSI host is created) and then **no block
device ever appears**. It loops on:

```
usb 2-1: reset SuperSpeed USB device number 2 using xhci_hcd
```

A SCSI host rescan (`echo "- - -" > /sys/class/scsi_host/host0/scan`) does **not** fix
it. What does, reliably, first attempt, every time:

```
echo 0 > /sys/bus/usb/devices/2-1/authorized
sleep 4
echo 1 > /sys/bus/usb/devices/2-1/authorized
```

Deauthorising forces a genuine re-enumeration instead of the half-initialised reset loop.
This is the single most useful thing in this document.

**Bug 2 — the udev rule can never fire.** The obvious trigger is the block device:

```udev
ACTION=="add", KERNEL=="sda1", ...        # WRONG
```

But `sda1` is exactly what recovery has to *create*. Chicken and egg: the rule waits
forever for the thing it is supposed to produce. Trigger on the USB bridge instead — and
match `bind` as well as `add`, because a driver-level rebind emits `bind`:

```udev
ACTION=="add|bind|change", SUBSYSTEM=="usb", ATTR{idVendor}=="0bda", ATTR{idProduct}=="9210", \
  TAG+="systemd", ENV{SYSTEMD_WANTS}+="ssd-recover.service"
```

**Bug 3 — systemd start-rate-limiting fights you exactly when it matters.** Default is 5
starts per 10 s. A flapping connector blows straight through that and systemd then
*refuses* to start the recovery unit. Set `StartLimitIntervalSec=0`, and take a
`flock -n` in the script so overlapping triggers step aside instead of fighting over the
device.

## The recovery ladder

[`scripts/ssd-recover.sh`](../scripts/ssd-recover.sh), triggered by udev and by a 60 s
backstop timer:

1. Fast path — already mounted and writable: restore any missing bind, otherwise do nothing.
2. Stale mount whose device vanished → stop the one service holding handles, then
   `umount -l`. **Not** `fuser -k -m`, which would take Docker and everything else with it.
3. Up to 4 attempts of: SCSI rescan → `authorized` toggle → driver unbind/rebind (through the
   interface's own `driver` link, so it works on UAS too).
4. Mount, then **verify it did not land read-only** and pass a write smoke test. Only if
   that fails, run `e2fsck -p`; refuse to mount and alert if it returns ≥ 2. Never
   auto-fsck a healthy disk, and never fsck a half-connected one on a hunch.
5. Re-bind the data mount, restart the dependent service.

Measured, hands-off, in a disconnect test:

```
20:07:20  --- trigger=udev ---
20:07:26  authorized toggle on /sys/bus/usb/devices/2-1
20:07:42  sda1 present after 1 attempt(s)
20:07:42  mounted /mnt/ssd rw -> service restarted -> recovery complete
```

22 seconds. During the outage the OS never blinked: root writable, Docker, Home
Assistant, Tailscale, SSH and the probe all stayed up, systemd unmounted the dead disk
cleanly with no zombie mount, and the data service stopped itself rather than running
against an empty directory.

## The hardcoded port path that would have broken all of it, silently

Everything above referred to `/sys/bus/usb/devices/2-1` — including the `authorized`
toggle, which is the only step that actually revives this bridge, and the `2-1:1.0`
usb-storage rebind. That path is the **physical port**. Move the plug one socket over and
it becomes `2-2`, or `1-1.3` on a USB2 port, and the recovery ladder quietly stops being
able to recover anything. Nothing errors; it just never works again.

Resolve the device by its vendor and product ID instead:

```bash
# usbdev-rtl9210.sh — print the bridge's sysfs path, wherever it is plugged in
for d in /sys/bus/usb/devices/*; do
  [ -f "$d/idVendor" ] || continue
  [ "$(cat "$d/idVendor")" = "0bda" ] || continue
  [ "$(cat "$d/idProduct")" = "9210" ] || continue
  echo "$d"; exit 0
done
exit 1
```

```bash
USBDEV=$(/usr/local/sbin/usbdev-rtl9210.sh) || USBDEV=/sys/bus/usb/devices/2-1
USBIF="$(basename "$USBDEV"):1.0"      # for the usb-storage unbind/bind
```

(This is how it looked in August. The `|| ...2-1` fallback was removed from `ssd-recover.sh` on
2026-09-15, see the end of this page. `ssd-linkwatch.sh` still has it.)

Worth auditing the rest of the setup for the same class of bug while you are there. Here
the udev rules already keyed on `idVendor`/`idProduct`, `fstab` used `PARTUUID`, and the
kernel quirks in `cmdline.txt` keyed on `0bda:9210` — all port-independent. Only the two
scripts were pinned to a socket, which is exactly the kind of thing that is invisible
until the day you move the cable to fix something else.

## The sequel: it was not the port that was hardcoded, it was the device name (2026-09-15)

The section above congratulates itself for replacing `2-1` with dynamic resolution before anyone
moved the plug. The same bug has a second face, and that one was not caught early. It cost five
hours of degraded service.

One ordinary link drop. The disk was back in three seconds and perfectly healthy: SMART
reallocated 0, pending 0, uncorrectable 0; ext4 replayed its journal and `e2fsck -p` called it
clean. But it **came back under a different name**.

```
the filesystem was still mounted when the link dropped
  → the dying device kept its sd index
    → on re-enumeration the kernel had to hand out the next letter
   /dev/sda1  ──────────────────────────────────>  /dev/sdb1
```

Line 16 of `ssd-recover.sh` read `DEV=/dev/sda1`. So it could not find the disk, concluded the
disk was dead, and started doing exactly what it was written to do: deauthorise and reauthorise
the USB port, every 60 seconds. Against a healthy drive. For five hours. 129 failed recoveries,
one success. And **the churn itself is what kept the drive from settling** — the recovery
mechanism became the fault, which is the third time this document records that same shape.

`fstab` uses PARTUUID, so the mounting side was never the problem. The problem was every script
that asked "is the disk there?". The fix is the same shape as `usbdev-rtl9210.sh`, one dimension
over:

```bash
# ssd-dev.sh — resolve this drive's CURRENT /dev name. Never assume sda.
#   ssd-dev.sh part  -> partition (mount, dumpe2fs, e2fsck)
#   ssd-dev.sh disk  -> whole disk (smartctl)
PARTUUID=<your PARTUUID>
BYID=/dev/disk/by-id/usb-Realtek_RTL9210B-CG_<serial>-0:0

part=$(readlink -f "/dev/disk/by-partuuid/$PARTUUID" 2>/dev/null)
[ -b "$part" ] || part=$(readlink -f "${BYID}-part1" 2>/dev/null)
[ -b "$part" ] || part=$(blkid -c /dev/null -t "PARTUUID=$PARTUUID" -o device | head -1)
```

The three-layer fallback earns its keep: udev's symlinks lag a re-enumeration by a moment, and
`blkid` without `-c /dev/null` consults the `/etc/blkid.tab` cache and will happily hand back a
device node from the previous enumeration.

The full sweep found six: `ssd-recover.sh`, `ssd-report.sh`, `ssd-linkwatch.sh`, `ssd-soak.sh`,
`root-backup.sh`, and the `degraded-notify.service` that pushes the SSD off the bus on a degraded
boot. Exactly like the port path before it, invisible until the day it matters.

### The real damage was not the disk, it was whoever held the mount

A second, independent problem surfaced here, and it has nothing to do with device names: **the
recovery script's idea of its own blast radius was out of date.**

`ssd-recover.sh` predates the move of hot data onto the SSD, so it only ever knew how to re-bind
`/var/lib/qbt`. Three more binds were added to fstab afterwards and it never learned about them.
The disk could come back and the data still would not be where the services look for it.

Worse: **remounting on the host does not repair a process that was holding the mount when it
vanished.**

```
docker (Home Assistant)
  └─ binds are resolved at container start
     └─ after the host remounts, the container still holds a dead view
        └─ recorder loops on sqlite3.OperationalError: unable to open database file
        └─ fix: docker restart homeassistant

rootless podman (UniFi OS Server) — worse
  └─ the pause process pins its own mount namespace
     └─ a new podman client JOINS that surviving namespace
        └─ /proc/<pid>/mountinfo:  8:1 … /dev/sda1 rw,shutdown   ← dead
           while the host is already on  8:17 … /dev/sdb1 rw      ← live
        └─ so restarting the unit only ever produces
           faccessat …/libpod/bolt_state.db: input/output error
```

The rootless-podman case has to be torn down in order: `systemctl stop` →
`loginctl terminate-user` → `pkill -9 -u` → **`loginctl enable-linger`** (`terminate-user` takes
the lingering user manager with it, and without this step podman switches to complaining *no
systemd user session available*) → `reset-failed` → `start`. An orphaned `pasta` also keeps the
published ports, and the new instance cannot bind until it is killed.

### Never give a recovery mechanism unlimited room to act

The real lesson here is not that names change. It is that **a recovery ladder with no backoff
turns a transient fault into a sustained one**. Current behaviour:

- After 5 consecutive failures, only 1 run in 10 performs the physical escalation (`authorized`
  toggle / driver rebind). The cheap re-mount check still runs every time.
- `alert()` is rate-limited to one per 30 minutes — a genuinely dead drive must not push a
  notification every 60 seconds all night.
- Restarting dependents is gated to one pass per 10 minutes, or a service that fails to come up
  for its own reasons becomes a restart storm.

Three more real defects, found only by an adversarial review, are worth listing separately
because they all belong to the class that compiles, runs, and reports nothing:

- **`flock` has to be taken before the log rotation.** The original order was `exec >> "$LOG"`
  and then rotate — and the rotation is a `mv`, which swaps the inode out from under an stdout
  that is already pointing at the old one. Every later line of that run goes into unlinked
  space. Nothing to find afterwards, and no error at the time.
- **`unbind`/`bind` must go through the device's own `driver` symlink, not a hardcoded
  `usb-storage`.** This bridge has been on UAS for weeks, so that step was writing into a path
  that does not exist and silently doing nothing.
- **When the bridge cannot be located, do not fall back to a guessed port.** The original said
  `|| echo /sys/bus/usb/devices/2-1`; that socket now holds a different peripheral, so the only
  thing that fallback could achieve is dropping an unrelated device while still not recovering
  the SSD. Skip the escalation instead.
