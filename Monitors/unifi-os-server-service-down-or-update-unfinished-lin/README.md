# UniFi OS Server - Service Down or Update Unfinished [Lin]

A Datto RMM custom monitor for Linux hosts that run UniFi OS Server. It alerts
when the server is not serving, and its alert says when the cause looks like an
update that was interrupted, because a plain restart is then the wrong fix.

> **Status: Not Validated.** Written 2026-12-14 from issue #203. It has run
> only against stand-ins in the Tier 1 test, never on a host with UniFi OS
> Server. Never *Validated* in the same change that writes it.

## Contents

| Path | What it is |
|---|---|
| `unifi-os-server-service-down-or-update-unfinished-lin.sh` | The component body. Paste it into Datto; do not edit it there. |
| `README.md` | This file. |
| `component.json` | Datto metadata and input variables; CI builds the `.cpt` from it. |
| `test.json`, `tests/` | The Tier 1 test and its stand-ins (fake `systemctl`, `podman`, `curl`, `needrestart`). |

Imported into Datto 2026-12-14 and saved as a Monitor. `component.json`
carries the UID Datto assigned. Whether a re-import with that UID updates the
existing component or makes a second one is not established (see
[`tools/README.md`](../../tools/README.md)): after the next import, check the
Component Library for a duplicate.

## Why it exists

UniFi OS Server for Linux runs UniFi OS in a rootless podman container,
`uosserver`, owned by a `uosserver` user and started by `uosserver.service`. A
second unit, `uosserver-updater.service`, runs the vendor's updater: it stops
the service, migrates data, installs new host binaries, loads a new container
image and starts the service again.

On one host a major-version update was under way when the operating system's
unattended upgrade replaced two system libraries. `needrestart` then restarted
every service using the old libraries, the updater among them, while it was
loading the new image. The restarted updater had no record of the half-done
update. The service stayed stopped, having exited cleanly; the container
stayed exited on the old image; the new host binaries stayed on disk. The host
and its Datto agent were online throughout, so nothing alerted, and the server
was down for more than 30 hours before anyone noticed.

No other monitor here sees this. The Docker monitors handle Docker only, and
run `docker` as root, which cannot see a rootless podman store.

## What it does

**It changes nothing on the host except its own state file,**
`/var/lib/tc-unifi-os-server/failures`, and writes that only on a host that has
UniFi OS Server. It never starts, stops or restarts a service or a container,
and never runs the updater or an installer. Its one network call goes to the
host's own loopback address.

In order:

1. **Is this a UniFi OS Server host?** If `uosserver.service` is not a unit on
   this host, or the host does not run systemd, it exits 0 with `UniFi OS
   Server is not installed on this host; nothing to check`. It is safe to
   target broadly.
2. **Is the service active?** If not, that is a failure, and the status says
   how long it has been down. A service that is disabled or masked *and* not
   running was turned off on purpose: exit 0, named in the status.
3. **Is the container there, running and healthy?** Asked as the `uosserver`
   user, never as root, from `/`: `runuser -u uosserver -- env
   XDG_RUNTIME_DIR=/run/user/<uid> podman ...`. The container must exist, be
   `running`, and report health `healthy` from its own healthcheck.
4. **Does it answer?** `curl -k https://127.0.0.1:<usrPingPort>/api/ping`. No
   answer, or an HTTP 5xx, is a failure. Any answer below 500 passes.
5. **Does an update look unfinished?** Looked at only when 2–4 found a
   failure. See [below](#when-an-update-looks-unfinished).
6. **Can `needrestart` do it again?** See [Prevention](#prevention-needrestart).

### A failure must persist

A normal update stops the service for a few minutes. So a failure in 2–4
alerts only after `usrConsecutive` runs in a row (default 2). Before that, the
run exits 0 and the status names the failure and the count: `failing run 1 of
2, not yet alerting`. The rules are the ones
[`Docker - Services Not Responding [Lin]`](../docker-services-not-responding-lin)
uses:

- One healthy run ends the count.
- A count is not carried over a gap longer than 6 hours between runs; the
  status then says `failure counts start again (the previous run was not
  within the last 6 h)`.
- If the state file cannot be saved, every failure alerts on its first run and
  the status says `state not saved (<why>)`.

The state file is one line, the count and the time, mode 0600 in a root-only
directory. It is never read or written through a symlink.

This monitor does not use the Docker monitors' shared code blocks: those are
marked as identical across the `tc-docker` components and keep their state in
`/var/lib/tc-docker`. It carries its own copy of the same result and state
code instead.

## When an update looks unfinished

When the server is not serving, the monitor looks for three marks an
interrupted update leaves:

- a host binary (`/usr/local/bin/uosserver`, `/var/lib/uosserver/bin/*`) or a
  unit file (`/etc/systemd/system/uosserver*.service`) newer than the
  container;
- `/tmp/next-uos-installer` present;
- `uosserver-updater.service` active since a time *after* `uosserver.service`
  stopped, which means the updater was restarted during the outage.

These never alert on their own. When any is present alongside a failure, the
status carries `an update looks unfinished: do not just restart the service`
with what was found, and the diagnostic says:

    An update looks unfinished: do not just restart the service; see the README.

**Why a restart is the wrong fix.** By the time the updater is interrupted it
has already migrated the data and installed the new version's host binaries
and unit files, but the container is still the old version's. Starting the
service puts old container code on top of migrated data and new host tooling.
At best it does not start; at worst it starts and writes to data it does not
understand.

**What to do instead.** Leave the service stopped and finish the update on
purpose. This worked once, on 2026-12-14, on the host whose 5.x → 6.0 update
had been interrupted; it is one run, not a validated procedure:

1. Take a VM snapshot.
2. Put the needrestart exclusion below in place, and check no apt or dpkg run
   is active.
3. Work inside `tmux` or `screen`, so a dropped connection cannot stop the
   installer partway.
4. As root, run the installer the update left behind, forced:
   `/tmp/next-uos-installer --force-install`. It removed the old container and
   image, created a new container on the new image with the same
   `uosserver_*` volumes, and started the service.
5. Check: as the `uosserver` user, `podman ps -a` shows a new container on a
   new image, and this monitor goes healthy.

**Why asking the updater again does not work.** Writing
`update:/tmp/next-uos-installer` to the updater's socket
(`/run/uosserver-updater.sock`) does make it run the installer, with no
trailing newline needed. But the interrupted update had already installed the
new host binaries, so the installer stops with `Version matches the installed
version. Use --force-install to override.`, and the socket cannot pass that
flag. A heal component built on the socket was tried on that host and removed
for this reason (issue #206). This monitor still changes nothing.

## Prevention: needrestart

The incident's trigger was `needrestart` restarting the updater. When
`needrestart` is installed and nothing under `/etc/needrestart/` tells it to
leave `uosserver` services alone, the monitor says so. `usrNeedrestartAction`
decides what that does: **Warn** (default) names it in the status and exits 0,
**Alert** exits 1, **Ignore** does not look.

To fix it, create `/etc/needrestart/conf.d/50-uosserver.conf`:

```perl
# Never restart UniFi OS Server or its updater after a library upgrade:
# a restart in the middle of an update leaves the server down.
$nrconf{override_rc}{qr(^uosserver)} = 0;
```

The pattern covers both `uosserver.service` and `uosserver-updater.service`.
The services keep running on the old libraries until their next restart, so
plan one at a quiet time after a library upgrade.

The check reads the text of `/etc/needrestart/needrestart.conf` and
`/etc/needrestart/conf.d/*.conf`. It is satisfied by a line that is not a
comment and names `uosserver` without setting it to `1`, or by needrestart's
restart mode being list-only (`$nrconf{restart} = 'l';`). It does not run Perl.

## Installing it in Datto

Automation → Components → New Component, or import the `.cpt` CI builds.

| Field | Value |
|---|---|
| Name | `UniFi OS Server - Service Down or Update Unfinished [Lin]` |
| Description | Alerts when UniFi OS Server stops serving, and says when an update looks unfinished. Changes nothing but its own state file. |
| Category | **Monitors** — permanent, cannot be changed after the first save |
| Script type | Shell (Unix) |
| Target OS | Linux |
| Level | 5, as saved in Datto and in `component.json`. Level is not standardised |
| Timeout | 120 seconds. The slowest run ends inside 105 |
| Attachments | None |
| Monitor interval | 15 minutes suggested. With `usrConsecutive` 2, an outage then alerts 15 to 30 minutes after it starts. An interval longer than 6 hours can never reach a second run in a row |

Paste the whole of `unifi-os-server-service-down-or-update-unfinished-lin.sh`
as the script body, then add the input variables below.

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrConsecutive` | String | `2` | 1–10. Runs in a row it must be not serving before it alerts. `1` alerts on the first failure, including every normal update. |
| `usrPingPort` | String | `11443` | 1–65535. The host port mapped to the container's port 443. |
| `usrProbeTimeout` | String | `5` | 1–10 seconds the ping may take. |
| `usrNeedrestartAction` | Selection | `Warn` | `Warn` / `Alert` / `Ignore` (values `warn`, `alert`, `ignore`). |

No customer-specific value is hardcoded. The unit, user and container names
are the vendor's own.

An invalid value makes the monitor refuse to run: exit 1 with `STATUS=Check
could not run: <variable> must be ..., got '<value>'`. It never falls back to a
default.

## Exit behaviour

Exit `0` healthy, exit `1` alert. Exactly one result block on every path. A
diagnostic block only with exit 1.

| Host state | Result |
|---|---|
| No `uosserver.service`, or no systemd | Exit 0, `not installed on this host; nothing to check` |
| Service disabled or masked, and not running | Exit 0, `installed but uosserver.service is disabled and not running; nothing to check` |
| Service active, container running and healthy, ping answers | Exit 0, `UniFi OS Server is serving: ...` |
| Service not active, first failing run | Exit 0, `not serving (failing run 1 of 2, not yet alerting): ...` |
| Service not active `usrConsecutive` runs in a row | **Exit 1**, with the diagnostic |
| …and an update clue is present | **Exit 1**, and the status and diagnostic carry the "do not just restart" line |
| Service active but the container is missing, not running or not healthy | A failure, with the same persistence |
| Ping gets no answer, or an HTTP 5xx | A failure, with the same persistence |
| needrestart not excluding `uosserver`, Warn | Exit 0, named in the status |
| needrestart not excluding `uosserver`, Alert | **Exit 1**, at once |
| The state file cannot be saved | The check still runs; a failure alerts on its first run and the status says why |
| `systemctl` or `podman` does not answer in time (10 and 15 seconds) | **Exit 1**, `Check could not run: podman did not answer within 15 seconds` |
| A required tool is missing, the `uosserver` user is missing, or it is not running as root | **Exit 1**, `Check could not run: ...` |
| An input variable is invalid | **Exit 1**, `Check could not run: ...` naming the variable |
| The script dies unexpectedly, or is sent TERM | **Exit non-zero** via the EXIT trap, `Check could not run: the monitor stopped unexpectedly` |

"Could not tell" is an alert on a host that has UniFi OS Server, and exit 0
only where the host plainly has none.

## How to tell it worked

Run it as a **Scripts** component first, on one internal UniFi OS Server host,
and read the raw output. A healthy run prints exactly:

    <-Start Result->
    STATUS=UniFi OS Server is serving: uosserver.service is active, container uosserver is running and healthy, https://127.0.0.1:11443/api/ping answered HTTP 200
    <-End Result->

with exit 0 and no diagnostic. On that first run, check these by hand; the
Tier 1 test cannot:

- the status says `healthy`, not `its health is not reported`: this confirms
  the `podman inspect` fields on the installed podman;
- the HTTP code is the real `/api/ping` answer for `usrPingPort`;
- `/var/lib/tc-unifi-os-server/failures` exists, mode 0600, owned by root;
- on a host that is *not* a UniFi OS Server, the status is `not installed` and
  that directory does not exist.

An alert looks like `STATUS=UniFi OS Server is not serving, 2 runs in a row:
uosserver.service is inactive, for 3 h 12 min; ...`, followed by a diagnostic
listing each failure, each update clue, and the "do not just restart" line
when there is a clue.

## Test order

Never a customer first.

1. The pull request's "Component tests" check, green.
2. One internal UniFi OS Server host, as a **Scripts** component, raw output
   read. Then as a Monitor on that host.
3. One site, one device in it.
4. Wider, only after those.

## Known limits

- **Not run on a real host.** The `podman inspect` fields
  (`.State.Status`, `.State.Health.Status`, `.Created`) were checked against
  the source of podman 4.9.3, the version Ubuntu 24.04 ships, not against a
  running server. The update clues come from one incident.
- **`/run/user/<uid>` missing is untested.** If the `uosserver` user has no
  runtime directory while the service is stopped, podman may refuse to answer,
  and the alert would read `Check could not run` where it should read `not
  serving`. Either way it alerts.
- **A disabled, stopped service is treated as turned off on purpose.** If an
  interrupted update ever left the unit disabled, this monitor would stay
  quiet. In the incident it stayed enabled.
- **A container still `starting` counts as a failing run.** After a restart or
  update the health is not `healthy` at once. `usrConsecutive` 2 absorbs one
  such run; `1` does not.
- **The ping is tried once a run**, unlike the Docker services monitor's two
  tries. Persistence across runs covers a single missed answer.
- **The first update clue can be wrong.** A unit file edited by hand after the
  container was created is also "newer than the container". The clues show
  only alongside a real failure, and never alert alone.
- **The needrestart check reads text.** A later file that undoes an earlier
  setting, or Perl that builds the pattern another way, is not understood.
- **systemd older than 247** (before Ubuntu 22.04) cannot give times in a
  form the monitor reads, so "for how long" and the updater clue are left out.
  Everything else works.
- **GNU tools:** `timeout -k`, `stat -c`, `mktemp`, `mv -T`, and bash 4 or
  later. Needs `runuser`, `podman` and `curl` on a UniFi OS Server host.
- The names `uosserver.service`, `uosserver-updater.service`, the user and
  the container `uosserver` are fixed. If the vendor renames one, the monitor
  reports the host as not installed, or the container as missing.

## Open questions

- **Component Level** (access tier) is not standardised. This one was saved at 5.
- **The result keyword.** This uses `STATUS=`, as our monitor contract says.
  See [`Monitors/README.md`](../README.md) for the open question about what
  Datto's parser accepts.
- **The recovery procedure** for an unfinished update is not written or
  validated. Until it is, the alert can only say what not to do.
- **Does the vendor's updater leave other marks** of a half-done update? The
  three clues here are what one incident left.
