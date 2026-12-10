# OS - End Of Support Reached Or Near [Mac] [Lin]

A Datto RMM monitor for macOS, Ubuntu and Debian. It alerts when the installed
OS is past the end of vendor support, or reaches it within the warning window
(90 days by default). A Windows sibling covers Windows.

It is one of the security baseline monitors. The alert format and the
`usrAcceptedFindings` variable are set once, in
[the NTLM monitor's README](../ntlm-ntlmv1-allowed-win/README.md#alert-format-and-accepted-findings-shared-by-the-security-baseline-monitors).

> **Status: Not Validated.** Written 2026-12-09 and run only in CI, on
> GitHub-hosted macOS and Ubuntu runners with the machine's answers stood in by
> test variables. It has not run on a real device or through a Datto agent, and
> `pro status` has not been run on a real Pro-attached host. *Validated* is a
> second person's call, after it has run somewhere real.

## What it does

**Read-only.** It reads the OS version and, on Ubuntu, asks `pro status`
whether Ubuntu Pro is attached. It changes nothing, writes no UDF and **makes
no network call**: every date comes from the tables in the script.

| OS | Read from | Supported until |
|---|---|---|
| macOS | `sw_vers -productVersion` | The release three majors later ships: the current release and the two before it are supported. |
| Ubuntu | `ID` and `VERSION_ID` in `/etc/os-release` | The end of standard support. While Ubuntu Pro is attached **and** `esm-infra` is enabled and the release has an extended window, the end of extended maintenance instead. |
| Debian | `ID` and `VERSION_ID` in `/etc/os-release` | The end of long-term support (LTS). Paid extensions (ELTS) do not count. |

Anything else (another distribution, a Debian testing host with no
`VERSION_ID`, a version not in the table) is reported as unknown, never passed.

Ubuntu Pro is asked only when standard support has ended or is inside the
warning window. If it is asked and cannot be read, the monitor alerts
`Check could not run` rather than guess: an unreadable Pro status is not proof
of coverage.

### Findings

One OS per device, so at most one finding.

| ID | Reported when |
|---|---|
| `OS_SUPPORT_ENDED` | The end-of-support date has passed. |
| `OS_SUPPORT_ENDING` | The date is today or within `usrWarningDays` days. |
| `OS_SUPPORT_UNKNOWN` | The OS or version is not in the table. |

The alert names the OS version and the date, for example
`OS_SUPPORT_ENDING (Ubuntu 22.04 support ends 2027-05-31, in 60 days, warning window 90 days)`.
With extended maintenance counting, it says `extended maintenance ends` instead.

## Updating the table

The dates are tables at the top of the script (`MAC_TABLE`, `UBUNTU_TABLE`,
`DEBIAN_TABLE`), one release per line. To update:

1. Open a pull request that adds the new release, or corrects a date, in the
   table for that OS. Do not edit the component in Datto first.
2. Take dates from the vendor, and write the *last supported day*:
   - Ubuntu: the *Ubuntu release cycle* page. First date is standard support,
     second (LTS only) the Ubuntu Pro extended maintenance end.
   - Debian: the Debian LTS page. The date is the end of LTS, not of the
     security team's own window.
   - macOS: the day the release three majors later shipped (see *Where the
     dates come from*). A line ending in `est` is an estimate; correct it when
     the release ships. Apple does not publish an end-of-support date.
3. Add the test case for the new row if it changes behaviour, and run
   `tools/check.sh`.
4. Merge, then paste the script into the Component Library.

A release a device runs that is not in the table alerts as unknown, so a
forgotten update shows up as alerts on the newest machines, not as silence.

## Where the dates come from

Checked against the vendors' own pages on **2026-12-09**.

**Confirmed:**

- **Ubuntu**, every row: standard support and Ubuntu Pro (ESM) end, from
  [the release cycle](https://ubuntu.com/about/release-cycle), which gives
  only a month, so the table uses that month's last day. 24.04's standard end
  is also stated as 31 May 2029 in its
  [release notes](https://documentation.ubuntu.com/release-notes/24.04/).
  25.04 ended 15 January 2026
  ([announcement](https://lists.ubuntu.com/archives/ubuntu-announce/2026-January/)),
  and 25.10 on 9 July 2026
  ([announcement](https://discourse.ubuntu.com/t/ubuntu-25-10-questing-quokka-reached-end-of-life-on-9-july-2026/85017)).
  Canonical's [list of releases](https://ubuntu.com/project/docs/release-team/list-of-releases/)
  gives June for the end of standard support of 22.04 and 24.04 where the
  release cycle page and 24.04's release notes say May; the table follows the
  latter.
- **Debian**, every row: the end of LTS, from
  [the LTS wiki](https://wiki.debian.org/LTS) and
  [debian.org/releases](https://www.debian.org/releases/).
- **macOS 12, 13 and 14**: the rule below applied to release dates on
  [Apple's security releases page](https://support.apple.com/en-us/100100):
  macOS 15 on 2024-09-16, 26 on 2025-09-15, 27 on 2026-09-14.

**Estimates (marked `est`):** macOS 10 and 11, whose successors' release dates
that page does not list, and macOS 15 and 26, whose end falls when macOS 28 and
29 ship, which has not happened. The estimate is the mid-September date of each
year's release.

**The macOS rule:** Apple publishes no end date, so a major is treated as
supported until the release three majors later ships (the current release and
the two before it). Apple has patched older releases after that date, for
example Big Sur and Catalina in February 2026, so a macOS alert means "outside
the rule", not "Apple has stopped".

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `OS - End Of Support Reached Or Near [Mac] [Lin]` |
| Description | Alerts when macOS, Ubuntu or Debian is past vendor end of support or ends it within the warning window (90 days). Read-only; a failed check also alerts. |
| Category | **Monitors**. Permanent: it cannot be changed after the first save |
| Script type | Shell (Bash) |
| Target OS | macOS and Linux |
| Level | *not standardised yet; decide at save time* |
| Timeout | 60 seconds |
| Attachments | None |
| Monitor interval | Daily is plenty: a date moves once a day |

Paste the whole of `os-end-of-support-reached-or-near-mac-lin.sh` as the
script body, then add the input variables below.

## Input variables

No customer-specific value is hardcoded.

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrWarningDays` | String | `90` | Whole number 1-365. Anything else is refused with `Check could not run`, not run on a window nobody chose. |
| `usrAcceptedFindings` | String | empty | Finding IDs the site has agreed to keep, separated by commas or spaces, any case: `OS_SUPPORT_ENDED`, `OS_SUPPORT_ENDING`, `OS_SUPPORT_UNKNOWN`. An unknown ID is refused. |

## Exit behaviour

| Host state | Result |
|---|---|
| Supported beyond the window | Exit `0`, `STATUS=0 findings: Ubuntu 24.04 support until 2029-05-31 (904 days)` |
| Ubuntu LTS with Pro and `esm-infra` enabled, outside the window of the extended end | Exit `0`, `STATUS=0 findings: Ubuntu 22.04 extended maintenance until 2032-05-31 (<n> days)` |
| Inside the window | Exit `1`, `STATUS=1 finding: OS_SUPPORT_ENDING (<OS> support ends <date>, in <n> days, warning window <w> days)` |
| Past the date | Exit `1`, `STATUS=1 finding: OS_SUPPORT_ENDED (<OS> support ended <date>)` |
| OS or version not in the table | Exit `1`, `STATUS=1 finding: OS_SUPPORT_UNKNOWN (<OS> is not in the support table)` |
| The finding is accepted | Exit `0`, `STATUS=0 findings (accepted: OS_SUPPORT_ENDED)` |
| Ubuntu Pro status needed and unreadable | Exit `1`, `STATUS=Check could not run: Ubuntu 22.04 is near the end of standard support and Ubuntu Pro status could not be read` |
| Bad `usrWarningDays` or unknown accepted ID | Exit `1`, `STATUS=Check could not run: ...` |
| `/etc/os-release` or `sw_vers` unreadable | Exit `1`, `STATUS=Check could not run: ...` |
| The script dies or is stopped | Exit `1`, `STATUS=Check failed before it could decide (...)`, from an EXIT trap |

An alert also prints a diagnostic block with one line, `<ID>: <what was found>`.

## How to tell it worked

Run it as a **Scripts** component first and read the raw job output. On an
Ubuntu 20.04 host with no Ubuntu Pro:

```
<-Start Result->
STATUS=1 finding: OS_SUPPORT_ENDED (Ubuntu 20.04 support ended 2025-05-31)
<-End Result->
<-Start Diagnostic->
OS_SUPPORT_ENDED: Ubuntu 20.04 support ended 2025-05-31, 557 days ago. Upgrade to a supported release.
<-End Diagnostic->
```

Compare with `cat /etc/os-release`, `sw_vers -productVersion` and
`pro status` on the same device.

## Test order

Never a customer first.

1. One internal device of each OS, run as a **Scripts** component, raw output read.
   On Ubuntu, include one with Pro attached.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

The Tier 1 test stands in for the machine with `tcTest...` variables (an
`os-release` file, a macOS version, today's date) and a `pro` shim on Linux, so
it covers every row above except an unreadable `/etc/os-release` or `sw_vers`.

## Known limits

- **The table is the monitor.** It is only as current as its last pull
  request. The macOS rows marked `est` are estimates; see *Where the dates
  come from*.
- **Ubuntu Pro is read with `pro status --format json`** (or `ua` on older
  hosts), needing `python3`, both present wherever Pro is. It counts only
  `esm-infra` enabled. `esm-apps` (Universe packages) is not considered, and an
  expired contract is not checked beyond what `pro status` reports. If
  `pro status` has never been seen on a real device here, trust it only after
  step 1 of the test order.
- **Ubuntu interim releases** have no extended window, so Pro never extends them.
- **Derivatives** (Linux Mint, Pop!_OS, Raspberry Pi OS under its own ID) have
  their own `ID` and are reported as unknown, not judged by their base.
- **Debian**: only the whole major version is read; `testing` and `sid` have no
  `VERSION_ID` and are reported as unknown.
- **macOS** end of support is Apple's practice of patching the current release
  and the two before it, not a published date. Apple may patch an older release
  once more after the table's date.
- Stopped mid-run, it prints the fallback result block. On macOS nothing in it
  can hang, so it has no kill test; on Linux the test hangs `pro status`.
- Not run on any real device. The Linux tests run on Ubuntu 24.04 only.

## Open questions

- Whether `pro status --format json` reports `esm-infra` as `enabled` on every
  Pro-attached Ubuntu a client runs, including free personal subscriptions.
  Confirm on an internal Pro-attached device and record it here.
- Whether Datto's parser accepts `STATUS=` is open on every monitor here; see
  [`../README.md`](../README.md).
- Component `Level` (access tier) is not standardised. Ask before saving.
