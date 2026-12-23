# Avira RTP Driver - Report Version to UDF [Win]

Writes the version, date and state of the Avira real-time protection drivers (`rtp1.sys`, `rtp2.sys`; Datto AV uses the Avira engine) and the Dropbox version to a Datto UDF, so a driver build can be found across the fleet.

> **Status: Not Validated.** Written 2026-12-23. Covered by its Tier 1 test. Not yet run through Datto on a real device.

## What it does

**Read-only apart from one UDF value.** Datto's software audit lists installed programs, not drivers, so it cannot answer "which devices run this driver build". This component reads it and writes one line to `HKLM\SOFTWARE\CentraStage\Custom<n>`, which the Datto agent picks up as UDF *n*. No network calls; nothing about the antivirus, Dropbox or any service is changed.

- `MATCH | rtp1=1.1.2611.10207 2026-01-31 Running; rtp2=1.1.2611.10207 2026-01-31 Running | dbx=283.4.6250 | 2026-02-01`
- `rtp1=1.1.2611.10207 2026-01-31 Running; rtp2=1.1.2611.10207 2026-01-31 Running | dbx:none | 2026-02-01`
- `rtp:none | dbx=283.4.6250 | 2026-02-01`

| Part | Meaning |
|---|---|
| `MATCH` | At least one driver has exactly the target version **and** Dropbox is installed. Filter on this. |
| `rtp1=version date state` | One per kernel driver whose name starts with `rtp`: file version, the file's last-write date, and whether it is running. Datto AV also registers `rtp_elam`, its early-launch driver, which is normally `Stopped`. |
| `rtp1=nofile state` | The driver is registered but its file is gone. |
| `rtp:none` | No such driver, for example a device on Defender only. |
| `rtp:error` | The drivers could not be read. The device is unknown, not unaffected; the job output says why. |
| `dbx=version` / `dbx:none` | The first Dropbox found: Program Files (x86), Program Files, then each user's profile. |
| Last date | The day the component ran. |

The value stays within Datto's 255 characters. If it would not, the driver list is shortened with `...`; `MATCH`, Dropbox and the date are always kept.

It never overwrites a UDF value it did not write, and never prints one, since a UDF can hold anything, including a recovery key.

## Installing it in Datto

Automation → Components → New Component, or import the `.cpt` that CI attaches to the pull request.

| Field | Value |
|---|---|
| Name | `Avira RTP Driver - Report Version to UDF [Win]` |
| Description | Writes the Avira (Datto AV) rtp driver versions and Dropbox version to a UDF, flagged MATCH at a target version. Read-only otherwise. |
| Category | **Scripts** |
| Script type | PowerShell |
| Target OS | Windows |
| Level | 1 (Basic) in the manifest; not standardised yet, so confirm at save time |
| Timeout | 120 seconds |
| Attachments | None |

Paste the whole of `avira-rtp-driver-report-version-to-udf-win.ps1` as the script body, then add the input variables below.

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrUdfNumber` | String | none, required | A whole number from 1 to 300. Pick one that is free on every device. Blank or anything else is refused with exit 1 and nothing is written. |
| `usrTargetVersion` | String | `1.1.2611.10207` | The driver version to flag, two to four numbers separated by dots. Compared exactly. Anything else is refused with exit 1. |

No customer-specific value is hardcoded. The default target is a vendor driver version.

## Exit behaviour

| Exit | Status | Meaning |
|---|---|---|
| 0 | `WRITTEN` | The line was written, including the `none` and `error` cases. |
| 1 | `REFUSED` | An input variable is invalid. Nothing was written. |
| 2 | `WRITE_FAILED` | The registry write failed or did not stick. |
| 3 | `FOREIGN_VALUE` | The UDF holds a value this component did not write. Nothing was changed. |

Every path ends with a `DETAIL=` line and a `STATUS=` line. Failures also go to stderr.

## How to tell it worked

A healthy run prints one `Driver:` line per driver, a `Dropbox:` line if it is installed, a `Result:` line with exactly what was written, and `STATUS=WRITTEN`. The UDF shows it in Datto after the agent's next check-in or audit, not instantly.

An exit 3 still prints its `Result:` line, so that device's answer is in the job output even though the UDF was left alone.

## Test order

Never a customer first.

1. One internal device with Datto AV.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

## Known limits

- A device that is offline when the job runs reports nothing. Check the run date in the UDF, and treat an empty UDF as unknown rather than unaffected.
- `MATCH` means the driver build and Dropbox are both present, not that Dropbox is failing.
- Only the first Dropbox found is reported.
- Any driver whose name starts with `rtp` is listed, whoever made it.
- The Tier 1 test runs 64-bit PowerShell only. 32-bit PowerShell was checked by hand against real drivers (2026-12-23).

## Open questions

- Which UDF to use. It has to be free on every device the job targets.
