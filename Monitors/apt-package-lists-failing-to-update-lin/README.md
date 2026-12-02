# APT - Package Lists Failing to Update [Lin]

A Datto RMM custom monitor for Debian and Ubuntu machines. Alerts when the
machine cannot refresh its APT package lists, which means it is quietly getting
no updates.

> **Status: Not Validated.** Rewritten 2026-12-02 from the `apt update Monitor
> [Lin]` component already in our Component Library. Its Tier 1 test passed in
> an Ubuntu 24.04 container (apt 2.8.4) against a local stand-in repository,
> and the script was run by hand in an Ubuntu 20.04 container (apt 2.0.10)
> against the real Ubuntu mirrors. Not yet run through a Datto agent or on a
> client device.

---

## Contents

| Path | What it is |
|---|---|
| `apt-package-lists-failing-to-update-lin.sh` | The component body. Paste it into Datto; don't edit it there. |
| `component.json` | Datto metadata and the input variable; CI builds the `.cpt` from it. |
| `test.json`, `tests/` | The Tier 1 test, its fixtures, and shims for `timeout` and `dpkg-query`. |

## What it does

Two checks, in order:

1. **The sources parse.** `apt-get indextargets` reads `sources.list`,
   `sources.list.d/*.list` and `*.sources`. It is offline and takes no lock.
   It fails on a malformed entry, such as a `deb <uri> <suite>` line with no
   component.
2. **`apt-get update` succeeds, with a failed fetch counted as a failure.**
   Plain `apt-get update` exits 0 when a repository cannot be reached or its
   signature cannot be checked, and prints only a warning. On apt 2.1.16 and
   later (Ubuntu 22.04, Debian 12) the monitor passes `--error-on=any`, which
   makes apt exit 100 instead. On older apt (Ubuntu 20.04) it reads apt's
   output for `W: Failed to fetch` and `W: Some index files failed`.

**Not read-only.** Check 2 refreshes `/var/lib/apt/lists`, exactly as
`apt-get update` does, and **contacts every configured repository on every
run**. It installs and upgrades nothing.

**Another APT process may hold the package list lock** (unattended-upgrades, a
management agent). The monitor retries every 15 seconds for up to
`usrLockWaitSeconds`. If the lock is still held it reports healthy with a
status that says the run was skipped, so a long upgrade does not raise an
alert.

**What "could not tell" means here:** a host with no `apt-get`, and a run that
could not get the lock in time, are healthy (exit 0) with a status that says
so. Anything else that stops the check alerts.

On a malformed entry the diagnostic quotes the offending line (a `.list` file)
or stanza (a deb822 `.sources` file, where apt counts stanzas, not lines) and
the file's last-modified time, so a rewrite by another process shows in the
alert. A login in a source URI (`https://user:password@host/`) is replaced
with `<redacted>` before anything is printed.

Untarget `apt update Monitor [Lin]` when this goes live. Do not run both.

## Source and provenance

Replaces our own `apt update Monitor [Lin]` (author not recorded). It is a
rewrite, not a patch. The original:

1. **Could never alert.** Its line `SCRIPT = apt-get update` is a command, not
   an assignment, so it ran nothing and printed `Alert=Healthy` with exit 0 on
   every run.
2. Would still have missed an unreachable repository with that fixed, because
   plain `apt-get update` exits 0 for one.
3. Did not wait for the package list lock.
4. Printed `Alert=` where Datto reads `STATUS=`, put the whole transcript in
   the diagnostic, and had no fallback result if it died.

The first commit in this folder's history is the original, unmodified.

## Installing it in Datto

Import the `.cpt` CI builds for the pull request, which carries the input
variable, or create it by hand:

| Field | Value |
|---|---|
| Name | `APT - Package Lists Failing to Update [Lin]` |
| Description | Alerts when APT sources won't parse or apt-get update fails, including unreachable repos; refreshes package lists each run. |
| Category | **Monitors** — permanent, cannot be changed after the first save |
| Script type | Bash |
| Target OS | Linux |
| Level | *not standardised yet — decide at save time* |
| Timeout | 1800 seconds (900 for the update, up to 600 waiting for the lock, and margin) |
| Attachments | None |
| Monitor interval | Hourly. Every run contacts each repository, so not more often |

An import **creates a new component**; it does not update `apt update Monitor
[Lin]`. After this one is live:

1. Untarget `apt update Monitor [Lin]` everywhere it is aimed.
2. Delete `apt update Monitor [Lin]` from the Component Library.

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrLockWaitSeconds` | String | `300` | Whole seconds, 0-600. How long to wait for another APT process to release the package list lock before skipping the run. `0` skips at once. The cap of 600 keeps the worst case (600 waiting, 900 updating) inside the 1800-second timeout. |

Nothing customer-specific is hard-coded. An invalid value (not a whole number,
or over 600) is refused with an alert saying so, never replaced with the
default.

## Exit behaviour

| Host state | Result |
|---|---|
| No `apt-get` on this host | Exit 0, `STATUS=Not an APT-based system; nothing to check` |
| Sources parse and the lists update | Exit 0, `STATUS=APT sources parse and package lists updated from 3 repository host(s)`, plus a count of non-fatal `W:` lines and the first one, if any |
| Sources do not parse | Exit 1, `STATUS=APT sources cannot be read, so this host gets no updates: E: Malformed entry 1 in list file …` |
| `apt-get update` fails, a failed fetch included | Exit 1, `STATUS=APT package list update failed, so this host may not be getting updates: E: Failed to fetch …` |
| `apt-get update` still running after 900 seconds | Exit 1, `STATUS=APT package list update did not finish within 900s; a repository is hanging` |
| Lock still held after `usrLockWaitSeconds` | Exit 0, `STATUS=Skipped: another APT process held the package list lock for 300s (held by process 1234 (unattended-upgr)); will check again next run` |
| `usrLockWaitSeconds` invalid | Exit 1, `STATUS=Check could not run: usrLockWaitSeconds must be a whole number of seconds from 0 to 600, got '…'` |
| The script dies or is killed | Exit 1 (143 on TERM), `STATUS=Check failed before it could decide (…)`, from the EXIT trap |

The diagnostic on an alert holds the malformed line or stanza and its file's
date, where there is one, then apt's own `E:`, `W:` and `Err:` lines with
repeats removed, 40 at most. Never the whole transcript.

## How to tell it worked

Run it as a **Scripts** component on one device first. A healthy machine prints
one `STATUS=APT sources parse and package lists updated from N repository
host(s)` line and exits 0; N should match the hosts in that machine's sources.

To see an alert on a test machine, add a file
`/etc/apt/sources.list.d/test.list` holding `deb http://repo.invalid/ubuntu
stable main`, run it, and remove the file.

## Test order

1. One internal Debian or Ubuntu device, as a Scripts component, raw output
   read.
2. One site, one device in it, as a monitor.
3. Wider, only after the first two.

## Known limits

- **A skipped run is healthy.** A machine whose lock is held at every run (a
  stuck `apt` process) reports `Skipped` each time and never alerts. The
  status text says so, but nothing counts skipped runs in a row.
- **Old apt (before 2.1.16) is judged from its output.** The Tier 1 test
  covers that path with a `dpkg-query` shim reporting apt 2.0.6 on a machine
  with newer apt; the real apt 2.0.10 was run by hand only. On that path a
  bare `Err:` line without the `W: Failed to fetch` summary does not alert:
  apt prints one for a fetch it then retries successfully.
- **The 900-second limit** is tested with a shim for `timeout`, not a
  repository that really hangs.
- **A host with no repositories at all is healthy.** Sources that parse but
  list nothing give `updated from 0 repository host(s)` and exit 0, though
  such a host gets no updates either.
- **Hiding a login is broad on purpose.** Everything from `://` to the last
  `@` of the word is replaced, so a URI with an `@` in its path loses its host
  name in the quoted line. apt's own `E:` line still names the file.
- Tested on Ubuntu only. Debian uses the same apt; not run there.
- Needs bash, GNU `timeout`, `stat`, `sed -E` and `awk`, all present on any
  APT-based system.
- A repository behind a login that apt cannot reach alerts like any other
  unreachable repository; the monitor does not tell the two apart.

## Open questions

- Level: the packer's default (1) is in `component.json`; the level of the
  component this replaces was not to hand. Decide at save time.
- Whether repeated skipped runs should alert after some count.
- Whether a host with no repositories should alert.
