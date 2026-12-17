# Unattended Upgrades - Not Running [Lin]

A Datto RMM custom monitor for Debian-family Linux (Debian, Ubuntu, Linux
Mint). Alerts when `unattended-upgrades` has not run recently, or when our
12-hourly schedule for it is not in place. On any other Linux, or a host with
no apt timers, it reports OK and checks nothing.

> **Status: Not Validated.** Imported from the Datto Component Library on
> 2026-09-10, where it is saved as `Upgrade Monitor [LIN]`. Rewritten
> 2026-12-17: the schedule check, one alert level, the age limit as an input
> variable, and alert text that says what to do. Its Tier 1 test runs on the
> Ubuntu runner. This version has not yet run through a Datto agent.

---

## Contents

| Path | What it is |
|---|---|
| `unattended-upgrades-not-running-lin.sh` | The component body. Paste it into Datto; don't edit it there. |
| `component.json` | Datto metadata and the input variable; CI builds the `.cpt` from it. It carries the uid of `Upgrade Monitor [LIN]`. |
| `test.json`, `tests/` | The Tier 1 test and its fixtures. |

## What it does

**Why there is a schedule to check.** Stock Ubuntu fires
`apt-daily-upgrade.timer` at 06:00 plus up to 60 minutes of random delay, and
`APT::Periodic::Unattended-Upgrade "1"` runs unattended-upgrades only when 24
hours have passed since the last run. A timer that fires a few minutes earlier
than the day before is skipped, and the next run comes about 48 hours after
the last. The component `Ubuntu Unattended Upgrades [LIN]` (install) fixes
that: it sets both intervals to `"always"`, so the timers alone set the
schedule, and runs each timer twice a day.

Two checks, both made on every run:

1. **The schedule is in place.** Each of these is tested, and each one that
   fails is named in the alert:

   | What | Expected |
   |---|---|
   | `/etc/apt/apt.conf.d/52techcollective-periodic` | `APT::Periodic::Update-Package-Lists "always";` and `APT::Periodic::Unattended-Upgrade "always";` |
   | `/etc/systemd/system/apt-daily.timer.d/techcollective.conf` | `[Timer]`, `OnCalendar=`, `OnCalendar=*-*-* 11,23:30 UTC`, `RandomizedDelaySec=15m` |
   | `/etc/systemd/system/apt-daily-upgrade.timer.d/techcollective.conf` | `[Timer]`, `OnCalendar=`, `OnCalendar=*-*-* 00,12:00 UTC`, `RandomizedDelaySec=30m` |
   | `apt-config dump` | both settings are `"always"` (catches a later file overriding ours) |
   | `systemctl show <timer> -p TimersCalendar`, both timers | `*-*-* 11,23:30:00 UTC` and `*-*-* 00,12:00:00 UTC` (catches a missing `daemon-reload` or another drop-in) |
   | The `unattended-upgrades` package | installed |

   Files are compared with comments, blank lines and indentation left out, so
   a reworded comment does not alert. A calendar without ` UTC` does.

2. **The last run is recent.** It takes the newest timestamped line of
   `/var/log/unattended-upgrades/unattended-upgrades.log`. Just after rotation
   the log is empty, so it reads the newest rotated file (`.1.gz`). Any line
   counts: with `"always"` the download-only pass in `apt-daily` also logs
   `Starting unattended upgrades script`, and that is a run. Alerts when the
   last run is `usrMaxAgeHours` old or older.

**It is read-only** and makes no network call.

## Installing it in Datto

Automation → Components → `Upgrade Monitor [LIN]`.

| Field | Value |
|---|---|
| Name | `Unattended Upgrades - Not Running [Lin]` |
| Description | Alerts when unattended-upgrades has not run within usrMaxAgeHours, or our 12-hourly apt schedule is not in place. Not Debian-based, or no apt timers: reports OK. |
| Category | **Monitors** — permanent, cannot be changed after the first save |
| Script type | Shell (Unix, macOS) |
| Target OS | Linux, Debian family |
| Level | *not standardised yet — decide at save time* |
| Timeout | 120 seconds |
| Attachments | None |
| Monitor interval | An hour or more. The schedule runs twice a day |

Paste the whole of `unattended-upgrades-not-running-lin.sh` as the script body,
then add the input variable below.

It needs root to read `/var/log/unattended-upgrades/`, which is mode 0750.
Datto runs components as root.

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrMaxAgeHours` | String | `26` | Whole hours, 1–9999. Alert when the last run is this old or older. With the 12-hourly schedule, 26 allows two missed runs. Below 13 it alerts between healthy runs. |

No customer-specific value is hardcoded. A value that is not a whole number
from 1 to 9999 is refused: the monitor alerts with `Check could not run` and
checks nothing.

## Exit behaviour

Exit `0` healthy, exit `1` alert. There is one alert level.

| Host state | Result |
|---|---|
| Not a Debian-family system | `0`, `OK: not a Debian-based system (…); nothing to check` |
| No systemd, or no `apt-daily.timer` / `apt-daily-upgrade.timer` | `0`, `OK: this host has no apt-daily.timer (…); nothing to check` |
| Schedule in place, last run under the limit | `0`, `OK: unattended-upgrades last ran 3 hours ago (…) (limit 26 hours) and the 12-hourly schedule is in place` |
| Schedule not in place | `1`, names each thing that is wrong, then `To fix: run Ubuntu Unattended Upgrades [LIN] (install).` |
| Schedule in place, last run at or over the limit | `1`, the age, the limit, and the two things to look at on the host |
| Schedule in place, no log at all | `1`, `unattended-upgrades has never logged a run on this host` |
| `usrMaxAgeHours` invalid | `1`, `Check could not run: usrMaxAgeHours must be…` |
| The script dies unexpectedly | `1` (`143` on TERM), `Check failed before it could decide (…)`, printed by an `EXIT` trap |

## How to tell it worked

Run it as a **Scripts** component first and read the raw job output. Healthy:

```
<-Start Result->
STATUS=OK: unattended-upgrades last ran 3 hours ago (2026-12-17 12:07 UTC) (limit 26 hours) and the 12-hourly schedule is in place
<-End Result->
```

On a host the install component has not run on, the alert lists each missing
file, each setting and each timer calendar, and ends `To fix: run Ubuntu
Unattended Upgrades [LIN] (install).` The diagnostic block repeats the list one
per line, then shows `systemctl list-timers 'apt-daily*'` and the
`APT::Periodic` settings. When the last run is too old it also shows
`systemctl status apt-daily-upgrade.service` and the last five log lines.

## Test order

Never a customer first.

1. One internal Debian or Ubuntu device, run as a **Scripts** component, raw
   output read.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

Run `Ubuntu Unattended Upgrades [LIN]` (install) on a device before this
version of the monitor is aimed at it, or it alerts at once.

## Known limits

- **It alerts on every host the install component has not run on.** That is
  the point of the schedule check, and it sets the rollout order.
- **A new host alerts until its first run.** The log does not exist until
  unattended-upgrades has run once, up to 12 hours after the install.
- **The expected schedule is a constant in the script**, and must match what
  `Ubuntu Unattended Upgrades [LIN]` writes. Change both together.
- **The mtime fallback overstates freshness.** If the log holds no timestamped
  line and there is no rotated file, the log file's mtime is used.
- **`APT::Periodic::Enable "0"` is not checked.** It turns APT's periodic jobs
  off whatever the other settings say; the age check then alerts.
- **A masked apt timer** is reported as a wrong calendar with the install
  component as the fix, which will not unmask it.
- **Run only on the Ubuntu 24.04 runner** (systemd 255). `systemctl show
  --value` needs systemd 230 or later.

## Open questions

- **Licence and provenance.** The implementation this replaced was adapted
  from
  [Josef-Friedrich/check_unattended_upgrades](https://github.com/Josef-Friedrich/check_unattended_upgrades)
  (GPL-3.0). This repository is GPL-3.0, so that is compatible. Whether the
  log-reading lines here descend from it is not recorded.
- **Does importing a `.cpt` that carries a known uid update the component in
  place?** Not established; see [`tools/README.md`](../../tools/README.md).
  After the import, check the Component Library for a duplicate.
- **Component `Level`** (access tier) is not standardised. Ask before saving.
