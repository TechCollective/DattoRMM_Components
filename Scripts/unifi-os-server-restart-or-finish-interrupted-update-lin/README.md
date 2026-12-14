# UniFi OS Server - Restart or Finish Interrupted Update [Lin]

The heal for the monitor
[UniFi OS Server - Service Down or Update Unfinished [Lin]](../../Monitors/unifi-os-server-service-down-or-update-unfinished-lin/README.md).
On a Linux host whose UniFi OS Server is not serving, it tries one of two
native fixes and otherwise hands the problem to a person.

> **Status: Not Validated.** Written 2026-12-14 and tested only against
> stand-ins (a fake `systemctl`, `podman`, `curl`, `journalctl` and a fake
> updater socket). It has never run on a real UniFi OS Server host. The
> message it writes to UniFi's updater socket is taken from one host's journal
> and the updater's strings, not from vendor documentation: see
> [Known limits](#known-limits).

## Contents

- [What it does](#what-it-does)
- [How UniFi OS Server updates itself](#how-unifi-os-server-updates-itself)
- [What it never does](#what-it-never-does)
- [Security](#security)
- [Installing it in Datto](#installing-it-in-datto)
- [Input variables](#input-variables)
- [Exit behaviour](#exit-behaviour)
- [How to tell it worked](#how-to-tell-it-worked)
- [Test order](#test-order)
- [Known limits](#known-limits)
- [Open questions](#open-questions)

## What it does

It asks the monitor's questions, with the monitor's code: is
`uosserver.service` active; is the container `uosserver` running and healthy
(asked as the `uosserver` user); does `https://127.0.0.1:<usrPingPort>/api/ping`
answer below HTTP 500. Then it looks for the monitor's three marks of an
interrupted update: host binaries or unit files newer than the container,
`/tmp/next-uos-installer` present, and the updater active since after the
service stopped.

| What it finds | What it does |
|---|---|
| Serving | Nothing. |
| No `uosserver.service`, or the service disabled or masked and not running | Nothing. A service turned off on purpose is not started. |
| Not serving, no mark of an update | **Fix 1.** |
| Not serving, an update looks unfinished | **Fix 2**, if everything it requires holds. It never falls back to Fix 1: starting the service on a half-done update is the wrong fix (the monitor's README says why). |
| Anything else, or a fix that did not verify | **Hand-off.** |

### Fix 1: start the service

`systemctl start uosserver.service` (start, never restart), which is the
vendor's documented way. It then waits up to `usrWaitMinutes` for the service
to be active, the container running and healthy, and the ping answering.

### Fix 2: ask UniFi's updater to run the update again

All of these must hold, or it changes nothing and hands off:

- `usrAllowFinishUpdate` is Yes;
- it has not sent this request within the last `usrCooldownHours`, so a broken
  installer cannot be run again every time the monitor fires;
- `/tmp/next-uos-installer` is a regular file and not a symbolic link, owned
  by `uosserver` or root, not writable by its group or by others, starts with
  the ELF magic bytes, and is at least 1 MiB;
- no process is running that file, and the updater service has no child
  process (the installer runs as one);
- no `apt`, `apt-get`, `dpkg` or `unattended-upgrade` is running and no
  process holds a dpkg lock file open. If one is, it exits 1 with
  `try again later`: an upgrade colliding with the update is what broke it;
- the updater's socket exists. If `uosserver-updater.service` is not active it
  is started once, and the socket is waited for up to 30 seconds.

Then it records the time, writes exactly `update:/tmp/next-uos-installer` to
`/run/uosserver-updater.sock`, and waits up to 30 seconds for the updater's
journal to show `Socket incoming: "update:/tmp/next-uos-installer`. If it does
not, and no install has started, it writes the message once more with a
trailing newline; if that is not acknowledged either, it hands off.

Once acknowledged, it waits up to `usrWaitMinutes` for the end state: service
active, container running and healthy, ping answering, **and the container
created after the request**, which is what shows the new image is in use. It
does not look for a "finished" line in the journal, because what the updater
logs then is not known.

The installer runs as a child of UniFi's updater, not of this component. If
Datto stops the job at its timeout, the update carries on.

### Hand-off

Exit 1. The first line is `Not healed: a technician needs to log in.` with the
reason. Below it: which fix was tried, or that neither was; what was seen
(service, container, ping, marks of an update); and the last 40 lines of the
updater's and the service's journals since the run began (from 30 minutes
before, when nothing was tried). It never reports a fix it did not see work.

### Safety rails

- **One at a time.** A lock on `/var/lib/tc-unifi-os-server/heal.lock`. A
  second run exits 1, `Another heal is running`.
- **Cooldown.** The time of the last Fix 2 request is kept in
  `/var/lib/tc-unifi-os-server/heal-update-sent`, root-only, written the way
  the monitor writes its state. If it cannot be written, Fix 2 is not sent.
- **needrestart.** When it is installed and nothing under `/etc/needrestart/`
  stops it restarting `uosserver` services (the monitor's test), the output
  carries two `WARNING:` lines. The run still proceeds, and this component
  does not change the setting; the monitor's README has the one-file fix.

Those two files are the only things it writes. Its only network call goes to
this host's own loopback address.

## How UniFi OS Server updates itself

Found on one host, not in vendor documentation:

- `uosserver-updater.service` runs an updater that listens on the Unix socket
  `/run/uosserver-updater.sock`.
- To update, the UniFi container puts the new installer at
  `/tmp/next-uos-installer` and writes `update:/tmp/next-uos-installer` to the
  socket. The updater logs `Socket incoming: "update:/tmp/next-uos-installer"`,
  makes the file executable and runs it.
- The installer runs as a child of the updater service. It stops
  `uosserver.service`, migrates the data, rewrites the host binaries and unit
  files, loads the new container image and starts the service again. If the
  updater service is restarted partway through, the installer dies with it,
  and nothing resumes the update.
- The socket takes other commands. This component sends none of them.
- The vendor documents `systemctl start|stop uosserver` and the CLI
  `/usr/local/bin/uosserver`, whose `version` prints the installed version.

## What it never does

It never runs the installer itself or passes it arguments. It never removes a
container, an image or a volume, never runs `uosserver-purge`, never reboots,
never restarts a service, and never restarts the updater. It sends the socket
nothing but `update:/tmp/next-uos-installer`.

## Security

**Fix 2 makes UniFi's updater run, as root, whatever file is at
`/tmp/next-uos-installer`.** This component runs as root through Datto, and so
does the installer.

That is the trust UniFi's own updater already places in the container that
writes that file: the same request, on the same socket, is how every update of
this product starts. This component adds no new way in, but it does repeat the
request without a person looking first. What limits it:

- the file checks above (not a link, owned by `uosserver` or root, not
  writable by anyone else, an ELF program, not tiny). They do not verify a
  signature: there is none to check;
- the cooldown, so it is asked at most once per `usrCooldownHours`;
- `usrAllowFinishUpdate` = No, which turns Fix 2 off entirely.

`/tmp` is world-writable. The ownership check is what stops another local
user's file being run; a process already running as `uosserver` or root could
replace the file, and could equally ask the updater itself.

Nothing secret is read or printed. The hand-off prints journal lines from the
two UniFi units into the job's output.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `UniFi OS Server - Restart or Finish Interrupted Update [Lin]` |
| Description | Heals UniFi OS Server when it is not serving: starts the service, or asks UniFi's own updater to finish an interrupted update. Otherwise hands off to a technician. |
| Category | **Scripts** |
| Script type | Shell (Unix) |
| Target OS | Linux |
| Level | *not standardised yet — decide at save time* |
| Timeout | 3600 seconds. **Keep it at least 5 minutes longer than `usrWaitMinutes`**: a run can spend 2 minutes before a fix and then waits `usrWaitMinutes`. With `usrWaitMinutes` 60 that is more than an hour, so raise the timeout to match or keep the wait at 50 or less. |
| Attachments | none |

Paste the whole of
`unifi-os-server-restart-or-finish-interrupted-update-lin.sh` as the script
body, then add the input variables below.

**By hand, as a quick job.** Run it on the one device, read the whole output.
This is how it is first used; see [Test order](#test-order).

**As the monitor's response.** In the monitoring policy that carries the
monitor, edit the monitor and, under its response, choose *Run the following
component* and pick this one. Do this only after it has healed a real host by
hand. The monitor alerts after `usrConsecutive` failing runs, so the heal
first runs that long into an outage; the cooldown and the lock keep repeated
alerts from repeating Fix 2.

## Input variables

No customer-specific value is hardcoded.

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrAllowFinishUpdate` | Selection | Yes | Yes / No. No means Fix 1 only: an unfinished update is handed off. |
| `usrWaitMinutes` | String | 20 | 2–60. How long to wait for a fix to verify. Keep the component timeout in step. |
| `usrCooldownHours` | String | 6 | 0–48. Fix 2 is not sent again within this many hours of the last time. 0 turns the cooldown off. |
| `usrPingPort` | String | 11443 | 1–65535. The host port mapped to the container's 443. Match the monitor. |

An invalid value makes it refuse to run: exit 1, `STATUS=REFUSED`, naming the
variable. Nothing is changed.

## Exit behaviour

The first line of output is the summary. The last is `STATUS=<keyword>`.

| Exit | STATUS | Meaning |
|---|---|---|
| 0 | `SERVING` | Serving; nothing done. Also when it came back by itself during the wait. |
| 0 | `NOT_INSTALLED` | No `uosserver.service` on this host; nothing done. |
| 0 | `DISABLED` | The service is disabled or masked and not running; not started. |
| 0 | `RESTARTED` | Fix 1: the service was started and the server serves. |
| 0 | `UPDATE_FINISHED` | Fix 2: the updater ran the update, the container is new and the server serves. |
| 1 | `NOT_HEALED` | Hand-off: neither fix worked or was allowed. Also when the script is stopped before it finishes. |
| 1 | `TRY_LATER` | An update looks unfinished but apt or dpkg is at work. Nothing done. |
| 1 | `LOCKED` | Another heal is running. Nothing done. |
| 1 | `REFUSED` | An invalid input variable, a missing tool, or not run as root. Nothing done. |

## How to tell it worked

Fix 1:

    UniFi OS Server was not serving; uosserver.service was started and it is serving again after 45 s.

Fix 2:

    The interrupted update was finished through the UniFi updater: UniFi OS Server is serving again on a new container, version 6.0.24, after 9 min.

followed by the updater's journal since the request. Check the version is the
one the update was moving to, then open the UniFi console.

A hand-off starts `Not healed: a technician needs to log in.` and says why. If
it says the updater took the request but the server was not serving in time,
the installer may still be running: read the updater's journal before touching
anything.

## Test order

Never a customer first.

0. The pull request's "Component tests" check, green.
1. **One internal host, the one with the interrupted update, with a VM
   snapshot taken first.** Run it by hand as a quick job and read the whole
   output. This is the only place the real socket, the real installer and the
   real end state can be checked; the three `"tier": 2` steps in `test.json`
   list them.
2. Only then set it as the monitor's response, on that host.
3. Wider, only after the first two.

## Known limits

- **Never run on a real host.** Everything about the updater socket comes from
  one host's journal and the strings in its updater: the message, that no
  newline is needed, that the socket is a stream socket. The component tries a
  stream socket and then a datagram one, and the message without and then with
  a newline, but the real behaviour is unverified.
- **It cannot tell that an installer has failed**, only that the server is not
  serving after `usrWaitMinutes`. It waits the whole time even when the
  installer exits at once.
- **"The updater has a child process" is treated as an install in progress.**
  If the real updater always keeps a helper child, Fix 2 will always hand off.
  Not known either way.
- **Success needs the container re-created.** If an update could finish
  without re-creating the container, the run reports a hand-off although the
  server serves.
- **Any `/tmp/next-uos-installer` counts as a mark of an update, whatever its
  age** (the monitor's rule). If the vendor leaves the file behind after a
  good update, a later plain outage goes to Fix 2, which runs that installer
  again, and never to Fix 1. Whether the file is left behind is not known.
- **The request can be sent twice.** If the updater takes the first message
  but logs it more than 30 seconds later, and has not yet started the
  installer, the second message (with a newline) is still sent.
- **If podman cannot be asked, neither fix is tried.** That includes a
  `uosserver` user with no `/run/user/<uid>`. It hands off, saying so.
- **A unit that is active while the container or ping fails** gets
  `systemctl start`, which does nothing to an active unit. If the server then
  comes back, the run says it changed nothing (`STATUS=SERVING`); if not, it
  hands off.
- **The installer's contents are not verified**; see [Security](#security).
- **apt detection is by process name and open lock files**, read from `/proc`.
  An apt run that starts a second after the check is not seen.
- Needs bash 4.4 or later, GNU coreutils, util-linux (`flock`, `runuser`),
  `curl`, `podman`, `journalctl`, and `python3` or `socat` for Fix 2. Nothing
  is installed. Tested on Ubuntu 24.04 only.
- Linux with systemd only. UniFi OS Server on other platforms is not handled.

## Open questions

- **Component Level** (access tier) is not standardised. `component.json`
  carries the scaffold's `1`; decide at save time and record it here.
- **What the real socket expects and what the updater logs when it finishes.**
  The first real run answers both; record them here and tighten the code.
- **Does Datto's timeout stop only this script, or its process group?** The
  installer is not in either, so it should carry on; unconfirmed.
- **Datto's UID** goes into `component.json` in a follow-up pull request after
  the import.
