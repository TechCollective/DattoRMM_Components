# SMB - Legacy Settings Enabled [Win]

A Datto RMM monitor for Windows. It alerts when SMBv1 is enabled or SMB signing
is not required, on the server side or the client side of the device.

It is one of the security baseline monitors. The alert format and the
`usrAcceptedFindings` variable are set once, in
[the NTLM monitor's README](../ntlm-ntlmv1-allowed-win/README.md#alert-format-and-accepted-findings-shared-by-the-security-baseline-monitors).

> **Status: Not Validated.** Written 2026-12-09 and run only in CI, on a
> GitHub-hosted Windows Server runner. It has not run on a real device or
> through a Datto agent. *Validated* is a second person's call, after it has
> run somewhere real.

## What it does

**Read-only.** It reads the SMB configuration and one registry value and
changes nothing: no setting, no UDF, no network call. Fixing a finding is a
person's job.

### Findings

Checked and listed in this order. Each can be accepted on its own.

| ID | Reported when | Read from |
|---|---|---|
| `SMB1_SERVER_ENABLED` | The device accepts SMBv1 connections | `Get-SmbServerConfiguration`, `EnableSMB1Protocol` is `True` |
| `SMB1_CLIENT_ENABLED` | The device can make SMBv1 connections | `HKLM\SYSTEM\CurrentControlSet\Services\mrxsmb10` exists and its `Start` is anything but `4` |
| `SMB_SERVER_SIGNING_NOT_REQUIRED` | The device accepts SMB connections that are not signed | `Get-SmbServerConfiguration`, `RequireSecuritySignature` is not `True` |
| `SMB_CLIENT_SIGNING_NOT_REQUIRED` | The device connects to SMB servers that do not sign | `Get-SmbClientConfiguration`, `RequireSecuritySignature` is not `True` |

`mrxsmb10` is the SMBv1 client driver. No key means SMBv1 is not installed,
which is healthy; `Start` `4` is the disabled state Microsoft's
[SMBv1 page](https://learn.microsoft.com/en-us/windows-server/storage/file-server/troubleshoot/detect-enable-and-disable-smbv1-v2-v3)
sets. That page gives no single command that answers "is the SMBv1 client
enabled", so this check is ours: see the open question below.

**Most devices older than Windows 11 24H2 alert.** Microsoft's
[SMB signing page](https://learn.microsoft.com/en-us/windows-server/storage/file-server/smb-signing)
says only Windows 11 24H2 Enterprise, Pro and Education require signing both
ways out of the box; Windows Server 2025 requires it outbound only. Expect the
two signing findings elsewhere until policy requires signing or the site
accepts them.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `SMB - Legacy Settings Enabled [Win]` |
| Description | Alerts when SMBv1 is enabled or SMB signing is not required, server or client. Read-only; a failed check also alerts. |
| Category | **Monitors**. Permanent: it cannot be changed after the first save |
| Script type | PowerShell |
| Target OS | Windows |
| Level | *not standardised yet; decide at save time* |
| Timeout | 60 seconds |
| Attachments | None |
| Monitor interval | 60 minutes is plenty: the settings change rarely |

Paste the whole of `smb-legacy-settings-enabled-win.ps1` as the script body,
then add the input variable below.

## Input variables

No customer-specific value is hardcoded.

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrAcceptedFindings` | String | empty | Finding IDs the site has agreed to keep, separated by commas or spaces, any case. The IDs are the four in the table above. An unknown ID is refused: the monitor alerts with `Check could not run` instead of running with a list nobody chose. |

Accept only what the site has a reason to keep: a device that must reach an
SMBv1-only scanner or NAS keeps `SMB1_CLIENT_ENABLED`, and nothing else.

## Exit behaviour

| Host state | Result |
|---|---|
| SMBv1 off and signing required, server and client | Exit `0`, `STATUS=0 findings: SMBv1 is off and SMB signing is required, server and client` |
| One or more findings not accepted | Exit `1`, `STATUS=<n> finding[s]: <ID> (<value found>, baseline <value>), ...`, then `(accepted: ...)` if any present finding is accepted |
| Every finding present is accepted | Exit `0`, `STATUS=0 findings (accepted: <ID>, ...)` |
| `usrAcceptedFindings` names an unknown ID | Exit `1`, `STATUS=Check could not run: usrAcceptedFindings names an unknown finding '<id>'; the findings are: ...` |
| The SMB cmdlets are missing (Windows 7 / Server 2008 R2), the configuration cannot be read, or the script fails | Exit `1`, `STATUS=Check could not run: <error>` |

Not knowing is treated as a fault: a baseline nobody could check is not a
healthy one.

## How to tell it worked

Run it as a **Scripts** component first and read the raw job output. On a
device with no SMBv1 that does not require signing:

```
<-Start Result->
STATUS=2 findings: SMB_SERVER_SIGNING_NOT_REQUIRED (server RequireSecuritySignature is False, baseline True), SMB_CLIENT_SIGNING_NOT_REQUIRED (client RequireSecuritySignature is False, baseline True)
<-End Result->
<-Start Diagnostic->
SMB_SERVER_SIGNING_NOT_REQUIRED: Get-SmbServerConfiguration RequireSecuritySignature is False. The device accepts SMB connections that are not signed.
SMB_CLIENT_SIGNING_NOT_REQUIRED: Get-SmbClientConfiguration RequireSecuritySignature is False. The device connects to SMB servers that do not sign.
<-End Diagnostic->
```

On a device that meets the baseline:

```
<-Start Result->
STATUS=0 findings: SMBv1 is off and SMB signing is required, server and client
<-End Result->
```

Compare with these on the same device:

    Get-SmbServerConfiguration | Format-List EnableSMB1Protocol, RequireSecuritySignature
    Get-SmbClientConfiguration | Format-List RequireSecuritySignature
    sc.exe qc mrxsmb10

## Test order

Never a customer first.

1. One internal device, run as a **Scripts** component, raw output read.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

The Tier 1 test changes the runner's SMB configuration with
`Set-SmbServerConfiguration` and `Set-SmbClientConfiguration`, and plants an
`mrxsmb10` key for the SMBv1 client. It covers every row of the exit table
except the last. `SMB1_SERVER_ENABLED` is never reported there: the runner
does not have the SMBv1 feature, so SMBv1 cannot be switched on for the server
(`Set-SmbServerConfiguration -EnableSMB1Protocol $true` fails with *The
specified service does not exist*). Those steps are marked Tier 2.

## Known limits

- **It judges the settings, not the traffic.** It cannot say whether anything
  still uses SMBv1 or unsigned SMB. Check that before fixing a finding
  (`Set-SmbServerConfiguration -AuditSmb1Access $true`, then the
  *SMBServer/Audit* event log).
- **Windows 8 / Server 2012 or later.** Older Windows has no SMB cmdlets and
  alerts with `Check could not run`.
- **A device with the Server service disabled may alert with `Check could not
  run`**, if `Get-SmbServerConfiguration` fails there. Not tried.
- **The SMBv1 client check trusts the driver's registry key.** It does not
  read the Windows optional feature state or the `LanmanWorkstation`
  dependency list, and a `Start` changed since the last boot is reported as it
  is in the registry, not as the running driver.
- **Group Policy and the cmdlets can disagree until the next policy refresh
  or restart.** The monitor reports what the cmdlets return.
- It does not check SMB encryption, guest fallback, dialect limits or NTLM
  blocking.
- Stopped mid-run, it prints no result block, as with every PowerShell monitor
  (see *Killed monitors* in the harness README).
- Not run on anything but the CI runner's Windows Server.

## Open questions

- **Is `mrxsmb10` `Start` the right SMBv1 client check on every Windows
  version?** Confirm on an internal device with the SMBv1 client feature on,
  off, and removed.
- **`SMB1_SERVER_ENABLED` has never been seen reported.** On the CI runner,
  which does not have the SMBv1 feature, `EnableSMB1Protocol` is `False` and
  cannot be set to `True`. Confirm the finding on an internal device with
  SMBv1 enabled on the server.
- Whether Datto's parser accepts `STATUS=` is open on every monitor here; see
  [`../README.md`](../README.md).
- Component `Level` (access tier) is not standardised. Ask before saving.
