# Ubuntu Unattended Upgrades [Lin]

Installs the `unattended-upgrades` package on a Debian-family host and makes it
run every 12 hours. `ACTION=uninstall` removes the package and puts the stock
apt timers back.

> **Status: Not Validated.** Exported from the Datto Component Library on
> 2026-12-17, where it is saved as `Ubuntu Unattended Upgrades [LIN]` and only
> installed or removed the package. The 12-hourly schedule was added the same
> day. The schedule itself was put on one internal server by hand on
> 2026-12-15 and seen working two days later; this script has run only on the
> Ubuntu CI runner, not through a Datto agent.

## Contents

| Path | What it is |
|---|---|
| `ubuntu-unattended-upgrades-lin.sh` | The component body. Paste it into Datto; don't edit it there. |
| `component.json` | Datto metadata and the input variable; CI builds the `.cpt` from it. It carries the uid of the component in Datto. |
| `test.json`, `tests/` | The Tier 1 test. |

## What it does

Runs as root. It **changes the endpoint**.

**Why.** Stock Ubuntu fires `apt-daily-upgrade.timer` at 06:00 plus up to 60
minutes of random delay, and `APT::Periodic::Unattended-Upgrade "1"` runs
unattended-upgrades only when 24 hours have passed since the last run. A timer
that fires a few minutes earlier than the day before is skipped, and the next
run comes about 48 hours after the last. With `"always"`, apt runs on every
trigger and the systemd timers alone set the schedule.

**`ACTION=install`**

1. Stops with exit 1, changing nothing, if there is no `apt-get`, no
   `systemctl`, or no `apt-daily.timer` / `apt-daily-upgrade.timer`.
2. Installs `unattended-upgrades` with `apt-get` if it is not installed.
   Contacts the host's configured repositories only then.
3. Writes three files, each only if its contents differ:

   `/etc/apt/apt.conf.d/52techcollective-periodic`

       // TechCollective: the systemd timers set the schedule; apt runs on every trigger
       APT::Periodic::Update-Package-Lists "always";
       APT::Periodic::Unattended-Upgrade "always";

   `/etc/systemd/system/apt-daily.timer.d/techcollective.conf`

       [Timer]
       OnCalendar=
       OnCalendar=*-*-* 11,23:30 UTC
       RandomizedDelaySec=15m

   `/etc/systemd/system/apt-daily-upgrade.timer.d/techcollective.conf`

       [Timer]
       OnCalendar=
       OnCalendar=*-*-* 00,12:00 UTC
       RandomizedDelaySec=30m

   The calendars are pinned to UTC because not every host's clock is.
4. Runs `systemctl daemon-reload`, every time.
5. Prints `systemctl list-timers 'apt-daily*'` and
   `apt-config dump | grep APT::Periodic`.
6. Checks the settings are in effect: both `APT::Periodic` settings read
   `"always"` and both timers run on our calendar alone. If not, exit 1,
   naming what differs.

**`ACTION=uninstall`** makes the same first check, removes the package if it
is installed (`apt-get remove`, so its own configuration files stay), removes
our three files and their drop-in folders when empty, runs `daemon-reload`,
and prints the same two listings.

The monitor `Unattended Upgrades - Not Running [Lin]` alerts on any host where
these settings are not in place.

## Installing it in Datto

Automation → Components → `Ubuntu Unattended Upgrades [LIN]`.

| Field | Value |
|---|---|
| Name | `Ubuntu Unattended Upgrades [Lin]` |
| Description | Installs unattended-upgrades and runs it every 12 hours (apt timers pinned to UTC, APT::Periodic "always"). ACTION=uninstall removes both. |
| Category | **Applications** |
| Script type | Shell (Unix, macOS). The export read `batch`; the body is bash with a shebang |
| Target OS | Linux, Debian family |
| Level | 5, as exported |
| Timeout | 3600 seconds, as exported |
| Attachments | None |

Paste the whole of `ubuntu-unattended-upgrades-lin.sh` as the script body. The
input variable is unchanged.

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `ACTION` | String | `install` | `install` or `uninstall`. Anything else is refused with exit 1 and nothing is changed. |

No customer-specific value is hardcoded.

## Exit behaviour

| Exit | Meaning |
|---|---|
| `0` | Done, or nothing needed doing. The last line says which. |
| `1` | `ACTION` invalid; no `apt-get`, systemd or apt timers (nothing changed); the package could not be installed or removed; a file could not be written; or the files are written but the schedule is not in effect. The `ERROR:` line says which, on stdout and stderr. |

## How to tell it worked

A first install ends:

```
written:   /etc/apt/apt.conf.d/52techcollective-periodic
written:   /etc/systemd/system/apt-daily.timer.d/techcollective.conf
written:   /etc/systemd/system/apt-daily-upgrade.timer.d/techcollective.conf
…the two listings…
Done: unattended-upgrades is installed and the 12-hourly schedule is in place.
```

On a host that is already right, every line reads `unchanged:` and the last is
`Nothing to change: unattended-upgrades is installed and the 12-hourly schedule
was already in place.` In the timer listing, `apt-daily.timer` is next due at
11:30 or 23:30 UTC and `apt-daily-upgrade.timer` at 00:00 or 12:00 UTC, each
plus its random delay.

## Test order

Never a customer first.

1. One internal device.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

Run it on a device before the new monitor is aimed at that device.

## Known limits

- **A file that differs at all is rewritten**, including one that differs only
  in a comment or by lacking ` UTC`.
- **It does not enable or start the apt timers.** A disabled timer shows in
  the listing with no next run.
- **`APT::Periodic::Enable "0"` is not checked.** It turns APT's periodic jobs
  off whatever the other settings say.
- **An installed package is left at its version.** apt runs only when the
  package is missing.
- **The schedule is a constant in the script**, and the monitor holds the
  same one. Change both together.
- **Run only on the Ubuntu 24.04 runner** (systemd 255, dpkg 1.22).
- The exported script had an `upgrade` action that called a function it never
  defined. It is refused now, like any other unknown action.

## Open questions

- **Does a new `OnCalendar` take effect on `daemon-reload` alone** for a timer
  that is already waiting? It did on the one server set up by hand. If a host
  shows the old next-run time in the listing, `systemctl restart` of the two
  timers is the fix, and belongs in this script.
- **Does importing a `.cpt` that carries a known uid update the component in
  place?** Not established; see [`tools/README.md`](../../tools/README.md).
- **Provenance.** The original body carries no author or licence note.
