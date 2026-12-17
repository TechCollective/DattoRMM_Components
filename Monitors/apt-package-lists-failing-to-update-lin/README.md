# APT - Package Lists Failing to Update [Lin]

A Datto RMM custom monitor for Debian and Ubuntu machines. Alerts when the
machine cannot refresh its APT package lists, which means it is quietly getting
no updates. A one-off network failure does not alert; an error that will not
clear by itself alerts on the first run.

> **Status: Not Validated.** Rewritten 2026-12-02 from the `apt update Monitor
> [Lin]` component already in our Component Library; failure classes, the
> retry, the thresholds and the state file were added 2026-12-17. Its Tier 1
> test passed in an Ubuntu 24.04 container (apt 2.8.4) against a local stand-in
> repository, and the script was run by hand there against the real Ubuntu
> mirrors with a third-party repository that refuses connections. Not yet run
> through a Datto agent or on a client device.

---

## Contents

| Path | What it is |
|---|---|
| `apt-package-lists-failing-to-update-lin.sh` | The component body. Paste it into Datto; don't edit it there. |
| `component.json` | Datto metadata and the input variables; CI builds the `.cpt` from it. |
| `test.json`, `tests/` | The Tier 1 test, its fixtures (a seeded state file among them), and shims for `timeout` and `dpkg-query`. |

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

### Which failures alert, and when

A failed `apt-get update` is sorted by apt's own `E:` and `W:` lines, against
the pattern lists at the top of the script (add a pattern there to extend
them):

| Class | Examples | What happens |
|---|---|---|
| **Persistent** | `NO_PUBKEY`, `EXPKEYSIG`, invalid signatures, "is not signed", "does not have a Release file", 404, "is not valid yet" (clock skew), a malformed entry, conflicting `Signed-By` | Alert on this run. No retry, no thresholds. |
| **Transient** | Connection failed or refused, a name that will not resolve, a timeout, HTTP 5xx, "Hash Sum mismatch", the package list lock still held | One retry inside the run after `RetryDelaySeconds`. If that fails too, the run counts toward the thresholds. |
| **Unclassified** | Any `E:` or `W:` line no pattern matches | Handled as transient, and quoted as apt wrote it. |

A transient or unclassified failure alerts when **both** hold: the streak of
failed runs has reached `FailureRunThreshold`, **and** it began at least
`FailureHoursThreshold` hours ago. The clock starts at the first failure of
the streak, not at the last success, so a machine that was off for days does
not alert on its first failed run after boot. A threshold of 0 is not tested;
both at 0 alerts on the first failed run. Below the thresholds the monitor is
healthy (exit 0), its status starts `OK for now`, and the failure, the count
and the duration are in a diagnostic block in the job output.

The alert names the failing repositories, the class, the streak count and how
long it has lasted. `apt-get update` fails when any one source fails, so the
status also says when only third-party repositories are failing and the
distribution's own archive (a host under ubuntu.com or debian.org) updated.

Turn on **auto-resolve** in the monitor policy: a healthy run then clears the
alert without anyone closing it.

### State

The streak is kept in `/var/lib/tc-apt-update-monitor/state` (root only,
survives a reboot): the count of failed runs in a row, when the first of them
was, and when the last success was. A successful run resets it. A missing file
is a new host; a file that cannot be read starts a new streak and the
diagnostic says so. It is written to a temporary file and moved into place.
Deleting the directory is safe.

**Not read-only.** Check 2 refreshes `/var/lib/apt/lists`, exactly as
`apt-get update` does, and **contacts every configured repository on every
run** (twice, when the first attempt fails). It installs and upgrades nothing.
It writes the state file above.

**Another APT process may hold the package list lock** (unattended-upgrades, a
management agent). apt has no lock timeout for `update` (measured on apt
2.8.4: `DPkg::Lock::Timeout` is ignored), so the monitor retries every 15
seconds for up to `usrLockWaitSeconds`. A lock still held then is a transient
failure like any other, so a long upgrade does not alert but a lock held for
hours does.

**What "could not tell" means here:** a host with no `apt-get` is healthy
(exit 0) with a status that says so. Bad input, a state file that cannot be
written while the update is failing, and anything else that stops the check
alert.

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
| Timeout | 1800 seconds. Worst case is 1760: up to 600 waiting for the lock, two updates of 480 (plus 10 to stop one that hangs) and a 180 pause between them |
| Attachments | None |
| Monitor interval | Hourly. Every run contacts each repository, so not more often |
| Monitor policy | Auto-resolve on, so the alert clears on the next healthy run |

An import **creates a new component**; it does not update `apt update Monitor
[Lin]`. After this one is live:

1. Untarget `apt update Monitor [Lin]` everywhere it is aimed.
2. Delete `apt update Monitor [Lin]` from the Component Library.

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `FailureHoursThreshold` | String | `4` | Whole hours, 0 or more. How long a streak of transient or unclassified failures must have lasted, from its first failure, before it alerts. `0` turns the test off. |
| `FailureRunThreshold` | String | `2` | Whole number, 0 or more. Failed runs in a row before such a streak alerts. `0` turns the test off. With an hourly monitor and the defaults, an alert comes on the first failed run four hours or more after the streak began. |
| `RetryDelaySeconds` | String | `90` | Whole seconds, 0-180. The pause before the one retry inside a run. The cap keeps the worst case inside the timeout. |
| `usrLockWaitSeconds` | String | `300` | Whole seconds, 0-600. How long to wait for another APT process to release the package list lock before the run counts as failed. `0` does not wait. |

Nothing customer-specific is hard-coded. An invalid value (not a whole number,
negative, or over its cap) is refused with exit 1 and a status saying which
variable, never replaced with the default.

## Exit behaviour

| Host state | Result |
|---|---|
| No `apt-get` on this host | Exit 0, `STATUS=Not an APT-based system; nothing to check` |
| Sources parse and the lists update | Exit 0, `STATUS=APT sources parse and package lists updated from 3 repository host(s)`, plus `the first attempt failed and the retry succeeded` and a count of non-fatal `W:` lines with the first one, where they apply |
| Sources do not parse | Exit 1, `STATUS=APT sources cannot be read, so this host gets no updates: E: Malformed entry 1 in list file … (persistent error; failed run 1, failing for 0h0m)` |
| Update fails with a persistent error | Exit 1, `STATUS=APT package lists failing to update, persistent error that will not clear by itself (failed run 1, failing for 0h0m): <repositories>: E: The repository '…' does not have a Release file.` |
| Update fails twice with transient or unclassified errors, below the thresholds | Exit 0, `STATUS=OK for now: apt-get update failed, below the alert thresholds (failed run 1, failing for 0h0m; thresholds 2 run(s) and 4h): <repositories>: E: Failed to fetch …; only third-party repositories are failing; the distribution's own archive updated`, and a diagnostic block |
| The same, thresholds reached | Exit 1, `STATUS=APT package lists failing to update, threshold reached (failed run 5, failing for 4h2m; thresholds 2 run(s) and 4h): …` |
| `apt-get update` still running after 480 seconds | Transient: `E: apt-get update did not finish within 480s; a repository is hanging`, through the retry and the thresholds |
| Lock still held after `usrLockWaitSeconds` | Transient: `E: Could not get lock /var/lib/apt/lists/lock. It is held by process 1234 (unattended-upgr)`, through the retry and the thresholds |
| Update failing and the state file cannot be written | Exit 1, `STATUS=APT package list update failed and the failure streak cannot be counted, … is not writable: …` |
| An input variable is invalid | Exit 1, `STATUS=Check could not run: FailureRunThreshold must be a whole number of runs, 0 or more (0 = no run test), got '…'` (likewise for the other three) |
| The script dies or is killed | Exit 1 (143 on TERM), `STATUS=Check failed before it could decide (…)`, from the EXIT trap |

The diagnostic, on an alert and on a suppressed failure, holds the malformed
line or stanza and its file's date, where there is one; the streak, the
thresholds and the last success; then apt's `E:` and `W:` lines tagged
`[persistent]`, `[transient]` or `[unclassified]` and its `Err:` lines with
the reason joined on, repeats removed, 40 at most. Never the whole transcript.

## How to tell it worked

Run it as a **Scripts** component on one device first. A healthy machine prints
one `STATUS=APT sources parse and package lists updated from N repository
host(s)` line and exits 0; N should match the hosts in that machine's sources.

To see a suppressed failure on a test machine, add a file
`/etc/apt/sources.list.d/test.list` holding `deb http://repo.invalid/ubuntu
stable main` and run it: `OK for now`, exit 0, with a diagnostic. Run it again
with `FailureHoursThreshold` and `FailureRunThreshold` at `0` to see the alert.
Remove the file and run it once more to clear the streak.

## Test order

1. One internal Debian or Ubuntu device, as a Scripts component, raw output
   read.
2. One site, one device in it, as a monitor.
3. Wider, only after the first two.

## Known limits

- **The classes are pattern lists, not knowledge.** A persistent fault apt
  words in a way no pattern matches waits for the thresholds, and shows as
  `[unclassified]`. Add the pattern when one turns up.
- **A transient fault that never clears takes the thresholds to alert**: four
  hours with the defaults.
- **Third-party is judged by host name.** A private mirror of the Ubuntu or
  Debian archive under another name counts as third-party.
- **The retry succeeding is not tested in CI**, only the retry failing; nor is
  the third-party wording, which was checked by hand against the real Ubuntu
  archive.
- **Only `E:` and `W:` lines are classified.** apt prints an `Err:` line for a
  fetch it then retries successfully.
- **Old apt (before 2.1.16) is judged from its output.** The Tier 1 test
  covers that path with a `dpkg-query` shim reporting apt 2.0.6 on a machine
  with newer apt; the real apt 2.0.10 was run by hand only. On that path a
  bare `Err:` line without the `W: Failed to fetch` summary does not alert:
  apt prints one for a fetch it then retries successfully.
- **The 480-second limit** is tested with a shim for `timeout`, not a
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
- Whether a host with no repositories should alert.
