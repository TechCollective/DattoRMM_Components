# Docker - Image Updates Not Applied [Lin]

Linux Datto RMM monitor for hosts that run the image updater installed by
[Docker - Configure Image Updates [Lin]](../../Scripts/docker-configure-image-updates-lin/).
It reads the updater's status file and alerts when the updater is not doing its
job, so a host with no update window, a failed update or a stopped timer is
visible and not silently out of date.

> **Status: Not Validated.** Written against the issue that asked for it and
> run only by its own test (status files written by hand, in CI). Not yet run on
> a real host; never *Validated* in the same change that writes it.

## What it does

It reads `/var/lib/tc-docker/update-status` (format: [the updater's
README](../../Scripts/docker-configure-image-updates-lin/README.md#the-status-file))
and the updater's own script, and it alerts (exit 1) when:

| Finding | Status says |
|---|---|
| The updater's last run found no valid window | `no update window is configured` |
| A project's last attempt was rolled back, or its rollback failed | `project <name>: rolled back (<reason>)` |
| A project's `windows waiting` is above `usrMaxWaitingWindows` | `project <name>: update waiting through N windows (more than M)` |
| `tc-docker-update.timer` is not active | `tc-docker-update.timer is not active` |
| The installed `/usr/local/sbin/tc-docker-update` has a `TC_UPDATE_VERSION` below `usrMinUpdaterVersion`, or none | `installed updater is version N, older than M` |
| The status file is missing, a symlink, not a regular file, not root-owned (or its directory is not), unreadable | `status file not usable: <why>` |
| The status file has no valid `updater` line, or lines not in the documented format | `status file has ... not in the documented format` |

Every finding is named in the status, worst first; the diagnostic repeats each
with what to do. A status file that is missing while the updater is installed
is an alert, never silent health. That includes the first hour after the
installer ran, before the timer's first run has written it.

It is healthy (exit 0) where the updater is not installed (no
`/usr/local/sbin/tc-docker-update` and no `tc-docker-update.timer` unit), where
Docker is not installed, and where Docker is stopped (the updater runs only
while Docker does, so there is nothing to read). It never starts a stopped
Docker.

It is **read-only**. It runs no docker command except the question "is Docker
running" (`docker info`, only once systemd says docker.service is active),
writes no file, never runs the updater and never pulls an image. The status
file is read under the rules the other Docker monitors use for their state
files: a root-owned directory and a root-owned regular file, neither a symlink,
and only lines of the documented shape are used.

Not reported here: images that are behind their tag (the
[Images monitor](../docker-images-monitor-lin/)) and newer version tags
([Newer Image Versions](../docker-newer-image-versions-available-lin/)).

### What the status file can and cannot say

- `windows waiting` counts update windows only. A project that is skipped
  because a pre-update hook failed, a database dump failed or the registry
  could not be read is `skipped` in the status file, not `failed`: it alerts
  here only once it has waited through more than `usrMaxWaitingWindows`
  windows. Only `rolled back` and `rollback failed` alert at once.
- The `updater` line says whether the last run found a window. A window added
  after that run is seen at the next hourly run, at most an hour later.
- A `rolled back` line stays in the file until a run inside a window looks at
  that project again, so the alert stays until the next window has been used.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `Docker - Image Updates Not Applied [Lin]` |
| Description | Reads the status file of the Docker image updater and alerts when it is not doing its job. Healthy where the updater is not installed. Read-only. |
| Category | **Monitors**, permanent once saved |
| Script type | Bash (Linux) |
| Target OS | Linux |
| Level | not standardised yet; the manifest says 4 |
| Timeout | 120 seconds |
| Attachments | none |
| Monitor interval | hourly is plenty: the updater runs hourly |

Paste the whole of `docker-image-updates-not-applied-lin.sh` as the script
body, then add the input variables below. Safe to target at every Linux device.

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrMaxWaitingWindows` | String | `3` | Whole number 0 to 999. A project waiting through more windows than this alerts; this many or fewer does not. With a weekly window, 3 is about a month. 0 alerts at the first window an update was waiting through. |
| `usrMinUpdaterVersion` | String | `1` | Whole number 1 to 9999. The installed updater's `TC_UPDATE_VERSION` must be at least this. Raise it when a newer updater fixes something this host needs. |

No customer-specific value is hardcoded. An invalid value is refused: the
monitor exits 1 with `Check could not run:` naming the variable, and does not
fall back to a default.

## Exit behaviour

| Host state | Result |
|---|---|
| The updater is not installed | Exit 0, says so |
| Docker not installed, stopped, or no daemon on the host | Exit 0, says so |
| Everything in order | Exit 0, `Image updater healthy: version N, timer active, window configured, P project(s) in the last status` |
| Any finding in the table above | Exit 1, each finding in the status, a diagnostic with what to do |
| Docker present but not answering | Exit 1, `Check could not run` |
| An input variable is invalid, or a tool is missing | Exit 1, `Check could not run` |
| The script dies unexpectedly or gets TERM | Exit 1, one fallback result block, `stopped unexpectedly` |

Every run prints exactly one result block. The status is cut at 900 characters
with what matters most first.

## How to tell it worked

Healthy:

    STATUS=Image updater healthy: version 1, timer active, window configured, 3 project(s) in the last status

Alerting:

    STATUS=Image updates not applied: project shop: rolled back (the post-update hook exited with 1); project wiki: update waiting through 5 windows (more than 3)

## Test order

Never a customer first.

1. One internal Docker host with the updater installed and a window set. Run
   it as a **Scripts** component first and read the raw output.
2. One site, one device in it.
3. Wider.

## Known limits

- It reads what the updater wrote at its last run. It does not look at the
  window file itself or at Docker's containers.
- Alert routing for the Docker monitors has not been verified end to end.
- Runs under bash 4 and later.
