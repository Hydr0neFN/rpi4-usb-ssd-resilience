[Back to README](../README.md)

# Monitoring that does not cry wolf

## Do not page a human for a failure you already fixed

In its first day the recovery ladder worked 17 times out of 17 (it did not stay that way, see
[recovery.md](recovery.md)). Every one of those successes also
sent a phone notification, because the health check alerted on a *symptom counter* rather
than on an outcome. A night of "I/O error delta 12 (warning 1/3)" pushes teaches the owner
to swipe them away, which is precisely how the one that matters gets missed.

The rule that survives contact with a real incident:

- **Recovery succeeded → log it, do not notify.** It is a non-event.
- **Recovery failed → notify immediately**, and say what still works. "OS is fine, root is
  on SD, qbittorrent stays down" is actionable; "I/O error delta 12" is not.
- **Rate, not incidents → notify once.** Three drops in an hour means the hardware is
  dying even though every single one was repaired. Cap it at one message per hour.
- **A daily digest that is silent on a clean day.** Nothing to report is the common case,
  and a scheduled "all good" message is just training in ignoring you.

[`scripts/ssd-linkwatch.sh`](../scripts/ssd-linkwatch.sh) implements the drop accounting and
the rate alert; [`scripts/ssd-report.sh`](../scripts/ssd-report.sh) is the on-demand and daily
digest. Both write to the **SD card**, so the evidence outlives the disk being diagnosed.

## Two ways a health check became the fault

Both of these were found on this box, both were caused by monitoring rather than by
hardware, and both are the kind of thing that only shows up in production.

**A check that counts log lines is not counting incidents.** The I/O health check derived
its alert from a cumulative `grep -c` over the kernel ring buffer, with `reset SuperSpeed`
in the pattern. Each re-enumeration emits four of those lines, so every drop was
double-counted — and an ordinary maintenance replug, which produces ~20 re-enumerations,
scored a delta of 104. That crossed the *instant* threshold, wrote the alert file, and the
weekly root backup refuses to run while that file exists. A false positive had silently
disarmed the backup. Link events now belong to the watcher that counts distinct incidents;
the health check counts only real I/O failures.

**Installing a package for its CLI can enable a daemon that feeds your health signal.**
`smartmontools` was installed to get `smartctl` for the diagnosis above. That also enabled
`smartd`, which cannot monitor a drive behind this USB bridge and exits `status=17`, *"No
devices to monitor"*, one second after starting. Harmless on its own — except the outbound
heartbeat derives its degraded flag from `systemctl --failed` being non-empty. Every ping
for the next ten hours carried the failure suffix. The external watchdog is edge-triggered,
so it sent one email and then went quiet, which means **the degraded channel was saturated:
a real fault afterwards would have produced no change in the signal at all.**

A stuck alarm is worse than no alarm, because it looks like an alarm. Two rules came out of
it: after any `apt install` on a box whose health signal is derived from
`systemctl --failed`, check `systemctl --failed` before walking away; and never fix this
class of problem with an ignore-list, because an ignore-list that grows is how a dead-man
switch quietly stops meaning anything. Disable what does not work instead — `smartctl` on
the command line is unaffected, and it was the only SMART path any of these scripts used.

## Finishing the sentence about alerts dying with the machine

An alert raised by the machine dies with the machine. This incident was the mild version of
that: `ha-alert.sh` went only through Home Assistant — which runs on this box, off a
database on this SSD. A storage failure is precisely the event most able to silence the alarm
that reports it.

The alert did get through this time (HA core survived; only its recorder's DB bind was cut off).
But the script used plain `curl -s`, so a 401 and a delivery were indistinguishable, and there
was no second path. Now there are two:

```
Path 1  curl -f → Home Assistant (push + persistent notification)   only 2xx counts
Path 2  tried ONLY when path 1 did not demonstrably succeed
        └─ the heartbeat Worker's /fail endpoint → email (a path off this machine)
every alert is appended to /var/lib/ha-alert.log:
        HA-OK │ HA-DOWN fell back │ UNDELIVERED
```

A post-mortem must never rest on the notification having been delivered, so the local log is
written unconditionally. Note that the URL carries `?token=`, so the `/fail` suffix goes into the
**path**, not onto the end of the whole string — otherwise the token lands inside the query value
and every degraded ping 403s. This repository has already been bitten by that once.

Finally, `heartbeat.sh` gained two fail conditions it should always have had. It had always
reported `ssd=DOWN` in the body, but that never set `/fail`. The only reason it pinged `/fail`
during this outage was the recovery unit happening to land in a failed state — **had it merely
retried quietly, the body would have read `ssd=DOWN` and nobody would have been told.** Now
`ssd=DOWN` and any missing bind each set `/fail`, after a 180 s boot grace so a reboot cannot mail
a false alarm; and the body carries `dev=` (the current `/dev` node) and `binds=ok/total`, because
"mounted" and "the data is where the services look for it" are two different questions.

## Two more things worth copying

**A watchdog you did not check is a watchdog you do not have.** The BCM2835 hardware
watchdog counter tops out around 15 s — `cat /sys/class/watchdog/watchdog0/timeout`. On this box
I requested 10 s and systemd reported 15 s. Check what you got and plan around the hardware
ceiling.

**Every alert your box can raise dies with the box.** Notifications routed through a
service running *on* the machine tell you nothing about a power cut, a dead card, or a
kernel wedge. Add an outbound heartbeat to something external, so silence itself is the
alert. [`cf-heartbeat/`](https://github.com/Hydr0neFN/hinet-dual-path-probe/tree/main/cf-heartbeat) is a small Cloudflare Worker that does this —
KV for last-seen, a Cron Trigger to notice the silence, Email Routing to send the mail.
