**English** · [繁體中文](README.zh-TW.md)

# Surviving a flaky USB SSD on a Raspberry Pi 4

The probe host was crashing whenever the desk was bumped. This is what was actually
wrong, and the three bugs found while proving the fix works — including two that would
have left the machine dead and unreachable.

Hardware: RPi 4, DietPi on Debian 13, USB SSD behind a **Realtek RTL9210B-CG**
(`0bda:9210`), root filesystem on that SSD.

## At a glance

| | |
|---|---|
| Problem | A momentary contact glitch on the USB connector took down the whole host, not one mount. |
| What I built | USB hardening, a udev-triggered recovery ladder, a link watcher and a daily digest. |
| Result | 17 automatic recoveries, 0 failures. 22 s from a real disconnect back to service. 0 link drops in 9 h 43 min after the enclosure was reseated. |
| Stack | RPi 4, DietPi on Debian 13, systemd, udev, bash, ext4, smartmontools, RTL9210B-CG (`0bda:9210`). |
| Status | Active. Last incident documented 2026-09-15. |

## How it works

```
  udev: add|bind|change             ssd-recover.timer every 60 s
  on 0bda:9210                                |
        \                                     |
         +--------------+---------------------+
                        v
                 ssd-recover.sh  (flock -n)
                        |
        +---------------+----------------+
        |                                |
   1 already mounted, writable       2 stale mount -> umount -l
        |                                |
        +---------------+----------------+
                        v
   3 up to 4x: rescan -> authorized toggle -> driver rebind
   4 mount, write test; e2fsck -p only if that fails
   5 re-bind data mounts, restart dependents
                        |
                        v
              /var/lib/ssd-recover.log  (SD card)

  ssd-linkwatch.sh -> drop rate -> alert
  ssd-report.sh    -> on-demand + daily digest
  heartbeat.sh     -> off-box ping; silence is the alert
```

Root lives on the SD card; the SSD is a `nofail` data mount, so losing it costs a mount
and not the kernel. The udev rule fires when the bridge enumerates, with a 60 s timer as
the backstop. A run checks first and escalates one step at a time. Logs live on the SD
card, so they outlive the disk being diagnosed.

## What was wrong

Only the first is obvious.

**1. Root lived on the removable disk.** A momentary contact glitch on a USB connector
should cost you a mount. It should not cost you the kernel. With root on the SSD, every
flicker was fatal.

**2. UAS was bound to the bridge.** `/sys/bus/usb/drivers/uas/2-1:1.0`, no quirks set
anywhere. RPi 4 + RTL9210 + UAS is a well-known stall combination.

**3. USB3 link power management was failing every boot:**

```
usb 2-1: enable of device-initiated U1 failed
```

LPM negotiation failing is a classic source of spurious disconnects and is easy to miss
because the device works anyway.

**4. There was no evidence, and that was structural.** The persistent journal was
bind-mounted from a directory **on the SSD**, and `/var/log` is a 50 MB tmpfs (DietPi
ramlog). So when the disk dropped, the log of the disk dropping died with it.
`journalctl --list-boots` showed one boot. Months of crashes, zero forensics.

> If you are debugging intermittent storage, check where your logs live **first**.
> Everything else is guessing until that is fixed.

## The fix

**Invert the roles.** Root on the SD card; the SSD demoted to a `nofail` data mount.

```
# /etc/fstab
PARTUUID=<ssd>  /mnt/ssd  ext4  nofail,noatime,x-systemd.device-timeout=10,x-systemd.mount-timeout=20  0 0
/mnt/ssd/var/lib/<app>  /var/lib/<app>  none  bind,nofail,x-systemd.requires=/mnt/ssd  0 0
```

Plus `RequiresMountsFor=` on the service that uses the data, so it cannot start against
an empty mountpoint and quietly corrupt its own state.

The kernel quirks (`IGNORE_UAS`, `NO_LPM`, `autosuspend=-1`), the udev SCSI timeout rule,
the confirmation lines and the cost (~153 MB/s sequential read) are in
[Recovery design and the bugs behind it](docs/recovery.md).

> **Order matters.** Apply the USB quirks only *after* root is off the SSD. If bulk-only
> transport turns out to break your bridge while root still lives on it, the machine will
> not boot — and you may not be there to fix it.

## Testing it found three bugs

None of these show up until you pull the disk. Simulate it at the bus level by
unbinding and rebinding the device; the commands and the full udev rules are in
[Recovery design and the bugs behind it](docs/recovery.md).

**Bug 1 — the bridge does not come back on its own.** After a rebind it re-enumerates,
then **no block device ever appears**; it loops on
`usb 2-1: reset SuperSpeed USB device number 2 using xhci_hcd`. A SCSI host rescan does
**not** fix it. What does, reliably, first attempt, every time:

```
echo 0 > /sys/bus/usb/devices/2-1/authorized
sleep 4
echo 1 > /sys/bus/usb/devices/2-1/authorized
```

Deauthorising forces a genuine re-enumeration instead of the half-initialised reset loop.
This is the single most useful thing in this document.

**Bug 2 — the udev rule can never fire.** The obvious trigger is `sda1`, but `sda1` is
exactly what recovery has to *create*: the rule waits forever for the thing it is
supposed to produce. Trigger on the USB bridge instead, and match `bind` as well as
`add`, because a driver-level rebind emits `bind`.

**Bug 3 — systemd start-rate-limiting fights you exactly when it matters.** Default is 5
starts per 10 s. A flapping connector blows straight through that, and systemd then
*refuses* to start the recovery unit. Set `StartLimitIntervalSec=0`, and take a
`flock -n` in the script so overlapping triggers step aside.

### The recovery ladder

[`scripts/ssd-recover.sh`](scripts/ssd-recover.sh), triggered by udev and by a 60 s
backstop timer:

1. Fast path — already mounted and writable, do nothing.
2. Stale mount whose device vanished → stop the one service holding handles, then
   `umount -l`. **Not** `fuser -k -m`, which would take Docker and everything else with it.
3. Up to 4 attempts of: SCSI rescan → `authorized` toggle → `usb-storage` unbind/rebind.
4. Mount, then **verify it did not land read-only** and pass a write smoke test. Only if
   that fails, run `e2fsck -p`; refuse to mount and alert if it returns ≥ 2.
5. Re-bind the data mount, restart the dependent service.

Measured, hands-off, from a real disconnect: 22 seconds. During the outage the OS never
blinked: root writable, Docker, Home Assistant, Tailscale, SSH and the probe all stayed
up.

## The fault was physical

Two weeks later the same host started dropping the disk again — root on the SD card,
every quirk verified active, and the drive completely idle. The alerts said "I/O error
delta 12". The signature that settles it is in `dmesg`:

```
usb 2-1: USB disconnect, device number 6
usb 2-1: new SuperSpeed USB device number 7 using xhci_hcd   <- 0.3 s later
```

A **disconnect followed by a fresh enumeration** is not a command timeout, not UAS, and
not a link-power-management failure. Something in the physical path — connector, cable,
or the bridge itself — broke the link. No kernel parameter fixes that.

**SMART tells you which fault, for free.** Attributes `12 Power_Cycle_Count` and
`192 Power-Off_Retract_Count` advance only when the drive genuinely loses power:

```
smartctl -A -d sat /dev/sda | awk '$1==12||$1==192||$1==194'
```

Across ten link drops both counters stayed **flat**; across two deliberate physical
unplugs the same evening `Power_Cycle_Count` moved **2867 → 2869**. The drops never
removed power. Verdict: SuperSpeed signal integrity, not the power rail. A USB 2.0 port
is the real escalation (480 Mb/s instead of 5 Gb/s, ~150 MB/s traded for ~40 MB/s; here
a weekly 20 GB backup went from 3 minutes to 10).

Moving the enclosure to the other USB3 port on the same host, and fixing the Pi and the
enclosure physically in place, ended it: before, one drop every 40–90 s; after, **0 in
9 h 43 min**, the USB device number **stayed at 30**, `dmesg` silent since the mount, and
the filesystem `clean` with `FS Error count 0`.

Then a deliberate soak: 4 GiB written at 104 MB/s, read back at 291 MB/s, then a
simultaneous read and write pass. The device number never moved, no new I/O errors, SSD
peaked at 43 °C. The fault was the **socket contact and plug seating** — not the cable,
not the bridge, not the drive: SMART said the drive was healthy, the power counters said
it never lost 5 V, `get_throttled` said the host never browned out, and the drops happened
at idle, at 34 °C, with every quirk verified active. The USB2 fallback was never needed.

The `-d sat` caveat and the lost-write detail are in
[Diagnosis: prove which layer failed](docs/diagnosis.md).

### What the resilience work bought

It did not fix the hardware. It made the hardware failure *survivable while the hardware
failure was being found*, which is a different and more useful property:

- **17 automatic recoveries, 0 failures.** Every drop was repaired without a human.
- **The OS never blinked.** Root on the SD card, so a disk that vanished 27 times in one
  session took down nothing: Docker, Home Assistant, Tailscale, SSH and the network probe
  all stayed up.
- **No data was lost**, and the reason is worth being honest about: the volume happened to
  be idle. `data=ordered` loses in-flight data pages silently on an aborted journal. This
  was survivable, not safe.

<!-- The uncomfortable half. -->
And it has a cost that is easy to miss: **automatic recovery converts a hardware failure
into silence.** A disk re-enumerating every 90 seconds looked, from the outside, like a
working machine. Recovery machinery must therefore report the *rate* of what it repaired,
not just the failures it could not — otherwise it hides exactly the trend you needed.

## What stays open

- The physical fix is a reseated plug and a fixed position. The resilience work did not
  fix the hardware.
- No data was lost only because the volume was idle. Under write load, `data=ordered`
  drops in-flight data pages and journal replay does not bring them back.
- Automatic recovery hides a dying disk unless the rate is reported; the watcher does.
- The BCM2835 hardware watchdog caps at 15 s. Plan around the real ceiling.
- Every alert dies with the box; the off-box heartbeat covers that. See
  [Monitoring that does not cry wolf](docs/monitoring.md).

## Build / run

Copy each file to the path in the table in
[`systemd/README.en.md`](systemd/README.en.md), then run:

```
systemctl daemon-reload
systemctl status ssd-recover.timer
udevadm test /sys/bus/usb/devices/2-1 2>&1 | grep -i ssd-recover
findmnt /mnt/ssd
tail -5 /var/lib/ssd-recover.log
```

Root must already be on the SD card before you apply the USB quirks: `usb-harden.sh`
refuses to run otherwise.

## Repo layout

| Path | Contents |
|---|---|
| `scripts/` | Recovery, link watching, reporting, backup and USB hardening. |
| `systemd/` | Unit files and udev rules; install paths are in `systemd/README.en.md`. |
| `docs/` | Deep dives: diagnosis, recovery design, monitoring. |

## License

MIT. See [LICENSE](LICENSE).
