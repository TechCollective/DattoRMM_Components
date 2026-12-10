# OS - End Of Support Reached Or Near [Win]

A Datto RMM monitor for Windows workstations and servers. It alerts when the
installed Windows version is past its end of support, or from 90 days before
it. A device with an activated Extended Security Updates (ESU) licence is
supported until the end of that ESU year, and the same warning applies to that
date.

It is one of the security baseline monitors. The alert format and the
`usrAcceptedFindings` variable are set once, in
[the NTLM monitor's README](../ntlm-ntlmv1-allowed-win/README.md#alert-format-and-accepted-findings-shared-by-the-security-baseline-monitors).
Its Mac and Linux sibling is `OS - End Of Support Reached Or Near [Mac] [Lin]`,
which uses the same finding IDs.

> **Status: Not Validated.** Written 2026-12-09 and run only in CI, on a
> GitHub-hosted Windows Server runner. It has not run on a real device or
> through a Datto agent. *Validated* is a second person's call, after it has
> run somewhere real. **The ESU licence reading is unconfirmed**: see *Open
> questions*. The table's dates were checked against Microsoft on 2026-12-09:
> see *Where the dates come from*.

## What it does

**Read-only.** It reads the Windows build number and edition, and, only when
the date could matter, the device's own software licences. It changes nothing:
no setting, no UDF, no network call. The end-of-support dates are in a table
in the script, so a lookup never fails for lack of internet.

1. It finds the device's row in the table by class (Standard, LTSC or Server)
   and build number. The Home/Pro date or the Enterprise/Education date is
   used, by edition.
2. When that date is inside the warning window or already past, it reads the
   activated ESU licences. The highest ESU year licensed on the device itself
   (a licence with status Licensed, whose name or description says
   `ESU` and `Year <n>`) gives the date used instead, if it is later. Coverage
   is proven by the device, never assumed for a site.
3. Past the date is `OS_END_OF_SUPPORT_REACHED`; within the warning window is
   `OS_END_OF_SUPPORT_NEAR`.

### Findings

At most one at a time.

| ID | Reported when | Value |
|---|---|---|
| `OS_END_OF_SUPPORT_REACHED` | The end date has passed | `Windows 10 22H2 (build 19045) ended 2025-10-14, baseline supported`; with ESU, `... with ESU year 1 ended 2026-10-13 ...` |
| `OS_END_OF_SUPPORT_NEAR` | The end date is today or up to `usrWarningDays` away | `Windows 11 24H2 (build 26100) ends 2027-10-12 in 307 days, baseline more than 90 days` |
| `OS_SUPPORT_DATE_UNKNOWN` | The build is not in the table, or an ESU year is licensed that the table has no date for | `Standard build 12345, edition Professional is not in the support table, baseline listed` |

A device that is supported and not near the date is healthy:
`STATUS=0 findings: Windows Server 2022 (build 20348) is supported until 2031-10-14`.

## Updating the table

The table is `$supportTable` near the top of
`os-end-of-support-reached-or-near-win.ps1`, one `Get-Row` line per Windows
version. Edit it by pull request when Microsoft publishes a new release, or
when a device alerts as `OS_SUPPORT_DATE_UNKNOWN`:

    Get-Row <Class> <Build> '<Name>' '<Home/Pro end>' '<Enterprise/Education end>' -Esu <ESU year ends>

- **Class** is `Standard` (Home, Pro, Enterprise, Education), `LTSC`
  (Enterprise LTSB or LTSC, `EditionID` `EnterpriseS`) or `Server`. IoT
  Enterprise LTSC has no rows, so it alerts as unknown until someone adds them.
- **Build** is the device's build number, from `winver` or
  `(Get-CimInstance Win32_OperatingSystem).BuildNumber`. Windows 11 24H2 and
  Windows Server 2025 share build 26100; the class tells them apart.
- Dates are `yyyy-MM-dd`, copied from the version's page on
  [Microsoft Lifecycle](https://learn.microsoft.com/en-us/lifecycle/products/):
  the **end of servicing** for a client release, the **end of extended
  support** for a Server. Read the live page; do not copy another source.
- The Enterprise/Education date is optional when it is the same as Home/Pro.
- `-Esu` takes the end of ESU year 1, year 2, and so on, in order. Leave it out
  for a version with no ESU. A licensed ESU year the table has no date for
  alerts as unknown rather than being ignored.

Add the new row, and a case to `tests/scenarios.ps1` if it has a new shape.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `OS - End Of Support Reached Or Near [Win]` |
| Description | Alerts when Windows is past its end of support or within the warning window of it; an activated ESU year extends the date. Read-only; a failed check also alerts. |
| Category | **Monitors**. Permanent: it cannot be changed after the first save |
| Script type | PowerShell |
| Target OS | Windows |
| Level | *not standardised yet; decide at save time* |
| Timeout | 120 seconds |
| Attachments | None |
| Monitor interval | 24 hours is plenty: the dates change by release |

Paste the whole of `os-end-of-support-reached-or-near-win.ps1` as the script
body, then add the input variables below.

## Input variables

No customer-specific value is hardcoded.

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrWarningDays` | String | `90` | Days before the end date that the alert starts. A whole number, 0 to 3650. Anything else is refused: the monitor alerts with `Check could not run`. |
| `usrAcceptedFindings` | String | empty | Finding IDs the site has agreed to keep, separated by commas or spaces, any case. The IDs are the three in the table above. An unknown ID is refused. |

Accept only what the site has a reason to keep. An accepted
`OS_END_OF_SUPPORT_REACHED` stops reporting a device that has no security
updates.

## Exit behaviour

| Host state | Result |
|---|---|
| Supported, outside the warning window | Exit `0`, `STATUS=0 findings: <OS> is supported until <date>` |
| Past the end date, or inside the window | Exit `1`, `STATUS=1 finding: <ID> (<OS> ... <date> ...)`, then a diagnostic line |
| The build, or a licensed ESU year, is not in the table | Exit `1`, `STATUS=1 finding: OS_SUPPORT_DATE_UNKNOWN (...)` |
| The finding is accepted | Exit `0`, `STATUS=0 findings (accepted: <ID>)` |
| `usrWarningDays` or `usrAcceptedFindings` is bad | Exit `1`, `STATUS=Check could not run: <reason>` |
| An activated ESU licence's year cannot be read, a licence or the OS cannot be queried, or the script fails | Exit `1`, `STATUS=Check could not run: <error>` |

Not knowing is treated as a fault: a device nobody could check is not a
supported one.

## How to tell it worked

Run it as a **Scripts** component first and read the raw job output. On a
Windows 10 22H2 device with no ESU licence:

```
<-Start Result->
STATUS=1 finding: OS_END_OF_SUPPORT_REACHED (Windows 10 22H2 (build 19045) ended 2025-10-14, baseline supported)
<-End Result->
<-Start Diagnostic->
OS_END_OF_SUPPORT_REACHED: Windows 10 22H2 (build 19045) left vendor support on 2025-10-14, 421 days ago. It no longer gets security updates.
<-End Diagnostic->
```

Compare with these on the same device:

    winver
    slmgr.vbs /dlv

`slmgr.vbs /dlv` shows an ESU add-on's licence status, and the ESU year in its
name, if it is activated.

## Test order

Never a customer first.

1. One internal device, run as a **Scripts** component, raw output read.
2. One internal Windows 10 device with an ESU licence, if there is one: the
   result must name the ESU year.
3. One site, one device in it, with the job scoped to that device.
4. Wider, only after the first three.

The Tier 1 test runs the body on the runner's real Windows Server for the
defaults, the warning window and the bad inputs. A second step runs it against
made-up devices, with `Get-Date`, `Get-CimInstance` and `Get-ItemProperty`
replaced and the date fixed at 2026-12-09, for every row of the exit table
except an OS that cannot be queried. The runner cannot hold an ESU licence, so
the licence reading itself is untested.

## Known limits

- **A table, not a lookup.** A new release or a changed date needs a pull
  request. Until then a new build alerts as unknown, and a changed date is
  wrong.
- **Only ESU licences read from the device count.** A licence activated
  through a path that does not appear as a software licence is not seen, and
  the device alerts as past end of support.
- **ESU year names are matched as text** (`ESU`, then `Year <n>`), not by
  activation ID.
- **Windows 10 ESU has dates for year 1 to 3 only,** and Windows Server
  2012 and 2012 R2 the same. Windows 7, 8.1 and Server 2008 R2 are in the
  table only so they alert as past end of support.
- A Windows 10 build other than 21H2 and 22H2 is not in the table and alerts
  as unknown.
- Stopped mid-run, it prints no result block, as with every PowerShell monitor
  (see *Killed monitors* in the harness README).
- Not run on anything but the CI runner's Windows Server.

## Open questions

- **How an activated ESU licence appears in `SoftwareLicensingProduct`.** The
  issue's source,
  [Enable Windows 10 ESU](https://learn.microsoft.com/en-us/windows/whats-new/enable-extended-security-updates),
  says one activation ID per ESU year and that `slmgr.vbs /dlv` shows the ESU
  program as Licensed. It does not give the product name or description the
  monitor matches on (`ESU` and `Year <n>`). The monitor fails safe: a
  licensed ESU entry it cannot read a year from alerts as `Check could not
  run`; one it does not match at all leaves the device alerting as past end
  of support. **Confirm on an internal Windows 10 device with an ESU licence
  before this goes wide.** That is the issue's first acceptance criterion.
- **Windows Server ESU.** No source was found that says how a Server ESU
  licence shows on the device, so the same reading is assumed.
- **Table coverage.** Windows 11 26H1 and 26H2 are not in the table, so they
  alert as unknown until added. Microsoft's lifecycle page and release health
  page disagree by a day on the Home/Pro end of 26H2, so check which is right
  when adding it. ESU years for Windows Server 2016, Windows 10 LTSB 2016 and
  Windows 10 LTSC 2021 are not in the table either: a licensed ESU year on
  those alerts as unknown.

## Where the dates come from

Every date in the table was checked on 2026-12-09 against Microsoft's own
pages. The lifecycle pages give each end as a Pacific Time instant such as
`10/15/2025 6:59:59 AM`, which is the end of the previous day in Redmond
(`2025-10-14`); the table holds that day.

- Windows 11 Home/Pro and Enterprise/Education, Windows 10 Home/Pro and
  Enterprise/Education:
  [Windows 11 Home and Pro](https://learn.microsoft.com/en-us/lifecycle/products/windows-11-home-and-pro),
  [Windows 11 Enterprise and Education](https://learn.microsoft.com/en-us/lifecycle/products/windows-11-enterprise-and-education),
  [Windows 10 Home and Pro](https://learn.microsoft.com/en-us/lifecycle/products/windows-10-home-and-pro),
  [Windows 10 Enterprise and Education](https://learn.microsoft.com/en-us/lifecycle/products/windows-10-enterprise-and-education),
  and [Windows 11 release information](https://learn.microsoft.com/en-us/windows/release-health/windows11-release-information)
  for 24H2, 25H2 and LTSC 2024.
- LTSB and LTSC:
  [2015 LTSB](https://learn.microsoft.com/en-us/lifecycle/products/windows-10-2015-ltsb),
  [2016 LTSB](https://learn.microsoft.com/en-us/lifecycle/products/windows-10-2016-ltsb),
  [LTSC 2019](https://learn.microsoft.com/en-us/lifecycle/products/windows-10-enterprise-ltsc-2019),
  [LTSC 2021](https://learn.microsoft.com/en-us/lifecycle/products/windows-10-enterprise-ltsc-2021),
  [Windows 11 LTSC 2024](https://learn.microsoft.com/en-us/lifecycle/products/windows-11-enterprise-ltsc-2024).
- Windows 7 and 8.1:
  [Windows 7](https://learn.microsoft.com/en-us/lifecycle/products/windows-7),
  [Windows 8.1](https://learn.microsoft.com/en-us/lifecycle/products/windows-81).
- Windows Server:
  [2008 R2](https://learn.microsoft.com/en-us/lifecycle/products/windows-server-2008-r2),
  [2012](https://learn.microsoft.com/en-us/lifecycle/products/windows-server-2012),
  [2012 R2](https://learn.microsoft.com/en-us/lifecycle/products/windows-server-2012-r2),
  [2016](https://learn.microsoft.com/en-us/lifecycle/products/windows-server-2016),
  [2019](https://learn.microsoft.com/en-us/lifecycle/products/windows-server-2019),
  [2022](https://learn.microsoft.com/en-us/lifecycle/products/windows-server-2022),
  [2025](https://learn.microsoft.com/en-us/lifecycle/products/windows-server-2025),
  using the extended end date.
- ESU year ends for Windows 10 and Windows Server 2012 and 2012 R2:
  [Lifecycle FAQ: Extended Security Updates](https://learn.microsoft.com/en-us/lifecycle/faq/extended-security-updates).
- Whether Datto's parser accepts `STATUS=` is open on every monitor here; see
  [`../README.md`](../README.md).
- Component `Level` (access tier) is not standardised. Ask before saving.
