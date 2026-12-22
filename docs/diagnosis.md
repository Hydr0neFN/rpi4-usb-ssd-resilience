[Back to README](../README.md)

# Diagnosis: prove which layer failed

## When the software fixes stop working

The night after the cutover (2026-08-27 to 28) the same host started dropping the disk again,
this time with root safely on the SD card, every USB quirk verified active, and the drive
completely idle. The alerts said "I/O error delta 12". That number tells you something
is wrong and nothing about what.

The signature that settles it is in `dmesg`:

```
usb 2-1: USB disconnect, device number 6
usb 2-1: new SuperSpeed USB device number 7 using xhci_hcd   <- 0.3 s later
```

A **disconnect followed by a fresh enumeration** is not a command timeout, not UAS, and
not a link-power-management failure. None of those detach the device. Something in the
physical path — connector, cable, or the bridge itself — actually broke the link. No
kernel parameter fixes that, so stop looking for one.

That still leaves two very different physical faults, and they need different parts:

|  | drive lost 5 V | data link broke, drive stayed powered |
|---|---|---|
| blame | power contact, cable resistance, host current budget | SuperSpeed pairs: connector wear, cable quality, the bridge |
| fix | powered hub, shorter/thicker cable | reseat, different port, USB 2.0, new enclosure |

**SMART tells you which, for free.** Attributes `12 Power_Cycle_Count` and
`192 Power-Off_Retract_Count` advance only when the drive genuinely loses power. Sample
them at the moment of each drop:

```
smartctl -A -d sat /dev/sda | awk '$1==12||$1==192||$1==194'
```

Across ten link drops on this machine both counters stayed **flat** — and across two
deliberate physical unplugs the same evening `Power_Cycle_Count` moved **2867 → 2869**.
The counter works; the drops simply never removed power. Verdict: SuperSpeed signal
integrity, not the power rail.

Which also ranks the fixes. The other USB3 port is worth one try because it changes the
connector contact, but it reuses the same controller and the same cable. **A USB 2.0 port
is the real escalation**: USB2 does not use the SuperSpeed pairs at all and runs at
480 Mb/s instead of 5 Gb/s, so it has far more signal margin. You trade ~150 MB/s for
~40 MB/s. For a media or backup volume that is a bargain: my estimate here was that the weekly
20 GB backup would go from about 3 minutes to 10. I never had to try it. If USB2 also drops,
suspect the enclosure and replace it.

One caveat on `-d sat`: an RTL9210B fronts both NVMe and SATA drives, and smartmontools
guesses NVMe. If `-d sntrealtek`, `-d sntasmedia` and `-d auto` all fail with
`unsupported scsi opcode`, there is a **SATA** M.2 behind the bridge and `-d sat` is the
one that works.

### Yes, those really are lost writes

`Buffer I/O error on dev sda1 ... lost async page write` means the write was **dropped,
not retried**, and each disconnect also produced `Aborting journal` and
`JBD2: I/O error when updating journal superblock`. It survived here only because the
volume was idle: every lost block was ext4 metadata, so
`EXT4-fs (sda1): recovery complete` on the next mount replayed it, and `dumpe2fs -h`
still reports `state: clean` with `FS Error count 0`.

Do not read that as harmless. Under real write load, `data=ordered` loses the in-flight
*data* pages silently — journal replay does not bring those back. A disk that
re-enumerates every 90 seconds is not "self-healing", it is a disk that has not yet been
asked to write anything important.

## The answer was the socket

Moving the enclosure to the other USB3 port on the same host, and fixing the Pi and the
enclosure physically in place, ended it:

| | before | after |
|---|---|---|
| link drops | one every 40–90 s | **0 in 9 h 43 min** |
| USB device number | walked 3 → 10 in five hours | **stayed at 30** |
| `dmesg` | a disconnect every minute | nothing since the mount |
| filesystem | journal replay on every drop | `clean`, `FS Error count 0` |

Then a deliberate soak, because "no drops while idle" proves very little about a bus:
4 GiB written at 104 MB/s, read back at 291 MB/s, then a simultaneous read and write pass.
The device number never moved, no new I/O errors, SSD peaked at 43 °C. The link holds
under sustained load.

It was not the last drop: there was one more on 2026-09-15, which is covered in
[Recovery design and the bugs behind it](recovery.md).

So the fault was the **socket contact and plug seating** — not the cable, not the bridge,
not the drive. That is the least interesting of the possible answers and it was still worth
the whole diagnostic ladder to reach, because every cheaper explanation had already been
eliminated by evidence rather than by guessing: SMART said the drive was healthy, the power
counters said the drive never lost 5 V, `get_throttled` said the host never browned out,
and the drops happened at idle, at 34 °C, with every kernel quirk verified active. The USB2
fallback was never needed.
