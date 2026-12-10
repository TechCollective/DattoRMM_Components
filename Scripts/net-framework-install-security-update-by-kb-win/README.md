# .NET Framework - Install Security Update by KB [Win]

Installs the .NET Framework security update that fits each Windows device,
straight from the Microsoft Update Catalog, so a Windows Update deferral policy
cannot hold it back. Written for CVE-2026-142748 (NemesIIS, ASP.NET on .NET
Framework, December 2026), and reusable for any later .NET Framework update by
changing `usrRules`.

> **Status: Not Validated.** Written 2026-12-09. Tier 1 tests on a GitHub
> Windows runner only; not yet run on an internal device. The default KB list
> was taken from public advisories, not checked line by line against
> Microsoft's own entry.

## What it does

Reads the Windows build (`CurrentBuildNumber`) and the .NET Framework 4.x
`Release` value from the registry, works out the branch (4.6.2 to 4.8.1), and
finds the rule in `usrRules` for that build and branch. Then:

- **Already installed** (`Get-HotFix`) → reports it and stops. If Windows has a
  restart pending, it says `ALREADY_INSTALLED_REBOOT_PENDING` and keeps the UDF at
  `REBOOT_REQUIRED`, because the fix may not be active yet. In Install mode with
  `usrReboot = If required`, it schedules that restart.
- **Check mode** → looks the KB up on the Microsoft Update Catalog, prints the
  download it would use and writes `MISSING` to the UDF. **Changes nothing on
  the device** apart from the UDF.
- **Install mode** → downloads the `.msu` to `C:\Windows\Temp`, refuses it
  unless it carries a valid Authenticode signature from Microsoft Corporation,
  installs it with `wusa.exe /quiet /norestart`, deletes the download, and
  restarts only if `usrReboot` says so.

Network calls: `www.catalog.update.microsoft.com` (search and download dialog)
and the Microsoft download host the Catalog returns. A rule can carry its own
`.msu` URL instead, which skips the Catalog; only `windowsupdate.com`,
`delivery.mp.microsoft.com` and `download.microsoft.com` hosts are accepted.

If the Windows Update service is **Disabled**, `wusa.exe` cannot install, so the
component sets it to Manual for the install and puts it back to Disabled
afterwards.

This does not go through Datto Patch Management or Windows Update. That is the
point: a deferral hides the update from Windows Update scans, and so from Datto
patch audits too.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `.NET Framework - Install Security Update by KB [Win]` |
| Description | Installs the .NET Framework KB matching this device's build and .NET branch straight from the Microsoft Update Catalog, ignoring update deferrals. Check mode only reports. |
| Category | **Scripts** |
| Script type | PowerShell |
| Target OS | Windows |
| Level | not standardised yet — decide at save time |
| Timeout | 3600 seconds |
| Attachments | None |

Or import the `.cpt` that CI builds on the pull request. Paste the whole of
`net-framework-install-security-update-by-kb-win.ps1` as the script body, then
add the input variables below.

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrMode` | Selection | Check | `Check` reports only. `Install` downloads and installs. |
| `usrReboot` | Selection | No | `If required` schedules a restart 5 minutes after an install that asks for one. With `No`, **the fix is not active until the device restarts.** |
| `usrUdfNumber` | String | blank | 1 to 300, or blank for no UDF. Anything else is refused. |
| `usrRules` | String | CVE-2026-142748 list | `build\|branches\|KB` or `build\|branches\|KB\|msu-url`, separated by `;`. Branches are a comma list of `4.6.2`, `4.7`, `4.7.1`, `4.7.2`, `4.8`, `4.8.1`. A build+branch pair named twice, an unknown branch, a bad KB or a non-Microsoft URL is refused. |

No customer-specific value is hardcoded. An invalid value stops the component
with exit 1 before anything is changed.

### The default rules (CVE-2026-142748, December 2026)

| Build | Windows | .NET | KB |
|---|---|---|---|
| 14393 | Server 2016, Win 10 1607 | 4.6.2 – 4.7.2 | KB5134786 |
| 14393 | Server 2016, Win 10 1607 | 4.8 | KB5137295 |
| 17763 | Server 2019, Win 10 1809 | 4.7.2 | KB5137290 |
| 17763 | Server 2019, Win 10 1809 | 4.8 | KB5137289 |
| 19044, 19045 | Win 10 21H2, 22H2 | 4.8 | KB5137288 |
| 19044, 19045 | Win 10 21H2, 22H2 | 4.8.1 | KB5137285 |
| 20348 | Server 2022 | 4.8 | KB5137287 |
| 20348 | Server 2022 | 4.8.1 | KB5137284 |
| 22631 | Win 11 23H2 | 4.8.1 | KB5137286 |
| 26100 | Server 2025, Win 11 24H2 | 4.8.1 | KB5137282 |
| 26200 | Win 11 25H2 | 4.8.1 | KB5137282 |

**Confirm these against Microsoft's Security Update Guide entry for
CVE-2026-142748 before going wide.** The source table was flagged as hard to
read. A wrong pairing fails safe: `wusa.exe` refuses an update that does not
apply, and the component exits 4.

Not covered: Server 2012 / 2012 R2 (no fix listed — isolate them instead),
Windows 11 26H1 and 26H2 (build numbers not confirmed), and Server 2019 with
.NET 4.8.1 (no KB in the source). Those exit 0 (`NOT_IN_SCOPE`) or 3
(`NO_RULE`) so they show up.

## Exit behaviour

| Exit | STATUS | Meaning |
|---|---|---|
| 0 | `ALREADY_INSTALLED` | The KB is installed. Nothing done. |
| 0 | `ALREADY_INSTALLED_REBOOT_PENDING` | The KB is installed, but a restart is pending, so it may not be active yet. |
| 0 | `MISSING` | Check mode: the KB is not installed. Nothing done. |
| 0 | `INSTALLED` | Installed, no restart requested. |
| 0 | `INSTALLED_REBOOT_REQUIRED` | Installed, **not active until a restart**. |
| 0 | `INSTALLED_RESTARTING` | Installed, restart in 5 minutes. |
| 0 | `NOT_IN_SCOPE` | This Windows build has no rule. Nothing to do. |
| 1 | `REFUSED` | An input variable was invalid. Nothing changed. |
| 2 | `FAILED` | Catalog lookup, download, signature check or `wusa.exe` failed. The output says which, with the `wusa` error code. |
| 3 | `NO_RULE` | The build has rules but not for this .NET branch: a gap to fill. |
| 4 | `NOT_APPLICABLE` | `wusa.exe` says the update does not apply: wrong pairing, or replaced by a newer update. |

Every run ends with exactly one `STATUS=` line.

### UDF values

`<KB> MISSING|INSTALLED|REBOOT_REQUIRED|INSTALLED_RESTARTING|FAILED|NOT_APPLICABLE|NO_RULE <date>`,
or `NOT_IN_SCOPE <date>`. A device filter on the UDF containing `MISSING` or
`REBOOT_REQUIRED` is the list still exposed.

## How to tell it worked

A good install looks like:

    Windows build 20348, x64, .NET Framework 4.8.1 (release 533320).
    Rule: build 20348 with .NET 4.8.1 needs KB5137284.
    Catalog: <Microsoft's title for the update>
    Download: http://catalog.s.download.windowsupdate.com/...msu
    Downloaded 70.3 MB.
    Signature: valid, Microsoft Corporation.
    Installing KB5137284 with wusa.exe. This can take 10 minutes or more.
    wusa.exe exit code 3010 (0x00000BC2).
    KB5137284 installed, but the fix is NOT active until this device restarts. Schedule a restart.
    STATUS=INSTALLED_REBOOT_REQUIRED

Run it again after the restart: it should say `STATUS=ALREADY_INSTALLED`.

## Suggested rollout

1. Check mode against all servers, with a UDF. Filter on `MISSING`.
2. Install on one internal server, then one client server, then the rest of
   the `MISSING` filter. Internet-facing IIS servers go first in step 3.
3. Restart, either with `usrReboot = If required` or in your own window.
4. Check mode again. Everything should read `INSTALLED`.

## Test order

Never a customer first.

1. One internal device.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

## Known limits

- Tested in CI on a GitHub Windows Server runner only. Not yet run on Server
  2016 or 2019, which have the older `wusa.exe`.
- The Catalog lookup reads Microsoft's web page, not an API. If Microsoft
  changes the page, the lookup fails with exit 2. Put the `.msu` URL in the rule
  as a workaround.
- Downloads come straight from Microsoft on every device. Expect about 70–100 MB
  per device, with no peer caching.
- `Get-HotFix` is the installed check. A newer cumulative update that replaces
  the KB shows up as exit 4 from `wusa.exe`, not as installed.
- A pending restart is read from the CBS `RebootPending` key. It may have been
  left by a different update, but either way the device needs a restart.
- `TC_TEST_PLATFORM`, `TC_TEST_INSTALLED` and `TC_TEST_RESTART_PENDING` are test hooks for CI. Datto never
  sets them; do not add them as input variables.

## Open questions

- Component `Level`: not standardised; decide at save time.
- Exact build numbers for Windows 11 26H1 and 26H2, to add their rules.
