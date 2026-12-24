**English** · [繁體中文](README.zh-TW.md)

# Surviving a flaky USB SSD on a Raspberry Pi 4

My network probe host crashed whenever the desk got bumped. The root filesystem sat on a USB SSD, so a momentary contact glitch took down the whole machine and the log of the glitch with it. Now root lives on the SD card and the Pi brings the SSD back by itself (22 s, hands-off, in a disconnect test). This repo is the scripts, and the story of the two times I was wrong about them.

Hardware: RPi 4, DietPi on Debian 13, USB SSD behind a **Realtek RTL9210B-CG** (`0bda:9210`).

![Recovery runs: 17 of 17 succeeded by 2026-08-28; on 2026-09-15 the same script failed 129 times before 1 success](docs/img/recovery-runs.png)

## Root on the disk that falls off

The obvious mistake was the layout. A wobbly connector should cost you a mount. With root on the SSD, every flicker was fatal. Three more things looked wrong at the time:

- The bridge was on UAS with no quirks set, a combination with a reputation for stalls on the Pi 4.
- Every boot logged `usb 2-1: enable of device-initiated U1 failed`, a USB3 link power management negotiation failing.
- `/var/log` is a 50 MB tmpfs under DietPi, and the persistent journal lived on the SSD, so when the disk dropped, the record of the drop went down with it.

None of these was ever proven to be the cause. **Check where your logs live first** when you debug intermittent storage.

So I swapped the roles (2026-08-27): root on the SD card, the SSD a `nofail` data mount, `RequiresMountsFor=` on services that use it, and USB quirks applied only after root was off the disk. The fstab lines, quirks and udev rules are in [Recovery design and the bugs behind it](docs/recovery.md).

## Then I pulled the disk on purpose

Unbinding the device at the bus found three bugs that normal running never shows:

1. **The bridge does not come back on its own.** It re-enumerates, loops on `reset SuperSpeed USB device` and no block device appears. A SCSI rescan does nothing. Toggling `authorized` 0 then 1 brought it back every time I tried.
2. **The udev rule could never fire.** I triggered on `sda1`, which is exactly what recovery has to create. The rule now matches the bridge, on `add`, `bind` and `change`.
3. **systemd would have refused to help.** A flapping plug exceeds the default 5 starts in 10 s, so the unit needs `StartLimitIntervalSec=0` and the script takes `flock -n`.

## Power or data? SMART already knows

The same night (2026-08-27 to 28) the disk started dropping again, root safely on the SD card, the drive idle, one drop every 40 to 90 s at the worst. `dmesg` showed a disconnect followed 0.3 s later by a fresh enumeration, so something physical broke the link. Which part to buy depends on whether the drive lost power, and SMART counts that:

```mermaid
flowchart TD
  A["dmesg: USB disconnect, then a new device number"] --> B{"SMART 12 / 192 counters moved?"}
  B -- yes --> P["Drive lost 5 V: contact, cable, power budget"]
  B -- no --> L["Data link broke: reseat, other port, USB 2.0, new enclosure"]
```

```
smartctl -A -d sat /dev/sda | awk '$1==12||$1==192||$1==194'
```

Across ten drops `Power_Cycle_Count` and `Power-Off_Retract_Count` stayed flat. Two deliberate unplugs the same evening moved `Power_Cycle_Count` **2867 → 2869**, so the counter works. It was the data link.

I moved the enclosure to the other USB3 port and fixed the Pi and the enclosure in place:

| | before | after (first 9 h 43 min) |
|---|---|---|
| link drops | one every 40–90 s | 0 |
| USB device number | walked 3 → 10 in five hours | stayed at 30 |
| filesystem | journal replay on every drop | `clean`, `FS Error count 0` |

A soak (4 GiB written at 104 MB/s, read at 291 MB/s, then both at once) passed, SSD peaking at 43 °C. The verdict was socket contact and plug seating. One more drop came on 2026-09-15, and that one hurt because of my own script. The full elimination is in [Diagnosis](docs/diagnosis.md).

Two days after the cutover (2026-08-29) I also removed the UAS quirk: the drops had been the socket, not UAS, and the bridge has run on UAS since.

## The day the recovery script was the fault

On 2026-09-15 the link dropped once. The disk was back in three seconds and healthy, but the old mount still held `sda`, so the SSD came back as **`sdb`**. `ssd-recover.sh` had `/dev/sda1` hardcoded, declared the disk dead and kept resetting the USB device (`authorized` toggle) from a 60 s timer for five hours. 129 failed recoveries, one success. The churn is what kept the drive from settling.

Two other things surfaced: the script only restored one of the four bind mounts, and containers kept a dead view of the old mount until restarted. The fix resolves the device by PARTUUID ([`ssd-dev.sh`](scripts/ssd-dev.sh)), restores every bind, restarts what was holding the mount, and backs off.

## What it does now

```mermaid
flowchart TD
  U["udev: bridge 0bda:9210 appears"] --> S["ssd-recover.sh (flock -n)"]
  T["timer, every 60 s"] --> S
  S --> H{"mounted and writable?"}
  H -- yes --> B["restore any missing bind, done"]
  H -- no --> M["stop qbittorrent, lazy-unmount stale mounts"]
  M --> R["up to 4 tries: rescan, authorized toggle, driver rebind"]
  R --> F["mount and write test; e2fsck -p only if that fails"]
  F --> D["re-bind data mounts, restart dependents"]
```

After 5 failures in a row, only 1 run in 10 touches the USB port. It logs to the SD card. Beside it:

- [`ssd-linkwatch.sh`](scripts/ssd-linkwatch.sh) checks the USB device number every 30 s, records SMART power counters at each drop and alerts at 3 drops an hour.
- [`ssd-report.sh`](scripts/ssd-report.sh) is the on-demand report and a daily digest that stays silent on a clean day.
- [`heartbeat.sh`](scripts/heartbeat.sh) pings something off the box, so silence itself is an alert.

Why alerts are shaped like that (including a health check that disarmed my backup) is in [Monitoring that does not cry wolf](docs/monitoring.md).

## Using it

These are the files from my host, so read them before running them.

1. Move root off the SSD first. `usb-harden.sh` refuses to run otherwise.
2. Fill in `PARTUUID` and `BYID` in `scripts/ssd-dev.sh`. As published they are placeholders and the script does not parse.
3. Another bridge: change `0bda:9210` in the udev rules, `usbdev-rtl9210.sh` and `usb-harden.sh`. Change the bind list in `ssd-recover.sh` and `heartbeat.sh`.
4. `usb-harden.sh` still adds `usb-storage.quirks=0bda:9210:u` (bulk-only). Delete that line unless you want it.
5. Copy the files as listed in [`systemd/README.en.md`](systemd/README.en.md), then:

```sh
udevadm control --reload
systemctl daemon-reload
systemctl enable --now ssd-recover.timer ssd-linkwatch.timer ssd-report.timer
findmnt /mnt/ssd
tail -5 /var/lib/ssd-recover.log
```

## What is still open

- The fix was a reseated plug in a fixed position. No software here repairs hardware.
- No data was lost on 2026-08-28 only because the volume was idle. Under write load, `data=ordered` drops in-flight data pages and journal replay does not bring them back. Call it survivable, not safe.
- Automatic recovery turns a hardware failure into silence unless something reports the rate.
- The BCM2835 watchdog tops out around 15 s. Plan around that.

`scripts/` holds recovery, watching, reporting, backup and hardening; `systemd/` the units and udev rules; `docs/` the long versions. MIT, see [LICENSE](LICENSE).
