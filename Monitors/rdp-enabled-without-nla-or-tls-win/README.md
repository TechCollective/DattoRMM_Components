# RDP - Enabled Without NLA Or TLS [Win]

A Datto RMM monitor for Windows. It alerts when Remote Desktop is on without
Network Level Authentication (NLA), or with its security layer set to RDP
instead of TLS. Remote Desktop off is not a finding.

It is one of the security baseline monitors. The alert format and the
`usrAcceptedFindings` variable are set once, in
[the NTLM monitor's README](../ntlm-ntlmv1-allowed-win/README.md#alert-format-and-accepted-findings-shared-by-the-security-baseline-monitors).

> **Status: Not Validated.** Written 2026-12-09 and run only in CI, on a
> GitHub-hosted Windows Server runner. It has not run on a real device or
> through a Datto agent. *Validated* is a second person's call, after it has
> run somewhere real.

## What it does

**Read-only.** It reads three registry values and changes nothing: no setting,
no UDF, no network call. Fixing a finding is a person's job.

### Settings read

Each setting is read from Group Policy first. Only when the policy does not
set it is the local value used. The result says which one was read.

| Setting | Group Policy | Local |
|---|---|---|
| `fDenyTSConnections` | `HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services` | `HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server` |
| `UserAuthentication` | same policy key | `...\Terminal Server\WinStations\RDP-Tcp` |
| `SecurityLayer` | same policy key | `...\Terminal Server\WinStations\RDP-Tcp` |

Remote Desktop is on when `fDenyTSConnections` is `0`. Any other value is off,
and then nothing else is checked.

### Findings

Checked and listed in this order, only when Remote Desktop is on. Each can be
accepted on its own.

| ID | Reported when | Value |
|---|---|---|
| `RDP_NLA_NOT_REQUIRED` | A session can start before the user is authenticated | `UserAuthentication` is anything but `1`, or not set |
| `RDP_SECURITY_LAYER_RDP` | The connection uses RDP's own security, so the client cannot check the server | `SecurityLayer` is `0` |

`SecurityLayer` `1` (Negotiate) and `2` (TLS) are healthy, and so is a
`SecurityLayer` that is not set. Negotiate falls back to RDP security only for
a client that cannot use TLS, and requiring NLA rules that client out.

The RDP certificate is out of scope.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `RDP - Enabled Without NLA Or TLS [Win]` |
| Description | Alerts when Remote Desktop is on without Network Level Authentication, or with its security layer set to RDP. Read-only; a failed check also alerts. |
| Category | **Monitors**. Permanent: it cannot be changed after the first save |
| Script type | PowerShell |
| Target OS | Windows |
| Level | *not standardised yet; decide at save time* |
| Timeout | 60 seconds |
| Attachments | None |
| Monitor interval | 60 minutes is plenty: the settings change rarely |

Paste the whole of `rdp-enabled-without-nla-or-tls-win.ps1` as the script
body, then add the input variable below.

## Input variables

No customer-specific value is hardcoded.

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrAcceptedFindings` | String | empty | Finding IDs the site has agreed to keep, separated by commas or spaces, any case. The IDs are the two in the table above. An unknown ID is refused: the monitor alerts with `Check could not run` instead of running with a list nobody chose. |

Accept only what the site has a reason to keep.

## Exit behaviour

| Host state | Result |
|---|---|
| Remote Desktop is off | Exit `0`, `STATUS=0 findings: Remote Desktop is off` |
| Remote Desktop is on, NLA required, security layer not RDP | Exit `0`, `STATUS=0 findings: Remote Desktop is on, NLA is required and the security layer is not RDP` |
| One or more findings not accepted | Exit `1`, `STATUS=<n> finding[s]: <ID> (<source> <setting> is <value>, baseline <value>), ...`, then `(accepted: ...)` if any present finding is accepted |
| Every finding present is accepted | Exit `0`, `STATUS=0 findings (accepted: <ID>, ...)` |
| `usrAcceptedFindings` names an unknown ID | Exit `1`, `STATUS=Check could not run: usrAcceptedFindings names an unknown finding '<id>'; the findings are: ...` |
| `fDenyTSConnections` is set nowhere, the registry cannot be read, or the script fails | Exit `1`, `STATUS=Check could not run: <error>` |

Not knowing is treated as a fault: a baseline nobody could check is not a
healthy one.

## How to tell it worked

Run it as a **Scripts** component first and read the raw job output. On a
device with Remote Desktop on, NLA off and the security layer RDP, both set
locally:

```
<-Start Result->
STATUS=2 findings: RDP_NLA_NOT_REQUIRED (local UserAuthentication is 0, baseline 1), RDP_SECURITY_LAYER_RDP (local SecurityLayer is 0, baseline 1 or 2)
<-End Result->
<-Start Diagnostic->
RDP_NLA_NOT_REQUIRED: Remote Desktop is on and local UserAuthentication is 0. Only 1 requires Network Level Authentication before a session starts.
RDP_SECURITY_LAYER_RDP: Remote Desktop is on and local SecurityLayer is 0 (RDP security). Only 1 (Negotiate) or 2 (TLS) lets a client check the server over TLS.
<-End Diagnostic->
```

A value set by Group Policy reads `Group Policy UserAuthentication is 0`. On a
device with Remote Desktop off:

```
<-Start Result->
STATUS=0 findings: Remote Desktop is off
<-End Result->
```

Compare with these on the same device:

    reg query "HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services"
    reg query "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server" /v fDenyTSConnections
    reg query "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp" /v UserAuthentication
    reg query "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp" /v SecurityLayer

## Test order

Never a customer first.

1. One internal device, run as a **Scripts** component, raw output read.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

The Tier 1 test writes the runner's real Remote Desktop registry values, local
and Group Policy, and covers every row of the exit table. Of the last row it
covers only `fDenyTSConnections` set nowhere.

## Known limits

- **It judges the registry, not the listener.** It does not check that the
  Remote Desktop service is running, that the firewall lets RDP in, or which
  port it listens on. A value changed since the service last read it is
  reported as it is in the registry.
- **Only the built-in `RDP-Tcp` listener is read.** A second listener added
  by hand or by another product is not checked.
- **Negotiate is treated as healthy.** With NLA accepted as a finding and
  `SecurityLayer` `1`, a client without TLS can still fall back to RDP
  security, and the monitor does not report it.
- **A device with no `fDenyTSConnections` value alerts with `Check could not
  run`.** Every Windows install we know of has it.
- It does not check the RDP certificate, the encryption level, who may log on,
  or Remote Desktop Gateway.
- Stopped mid-run, it prints no result block, as with every PowerShell monitor
  (see *Killed monitors* in the harness README).
- Not run on anything but the CI runner's Windows Server.

## Open questions

- **The local value names and the meaning of each `SecurityLayer` value come
  from forum answers, not a Microsoft page.** Microsoft's
  [ADMX_TerminalServer policy page](https://learn.microsoft.com/en-us/windows/client-management/mdm/policy-csp-admx-terminalserver)
  documents only the policy key. Confirm on an internal device: change each
  setting in the Remote Desktop settings and in `gpedit.msc`, and read the
  values back.
- **What Windows does when `UserAuthentication` or `SecurityLayer` is not set
  anywhere.** The monitor reports a missing `UserAuthentication` as a finding
  and a missing `SecurityLayer` as healthy. Not confirmed.
- Whether Datto's parser accepts `STATUS=` is open on every monitor here; see
  [`../README.md`](../README.md).
- Component `Level` (access tier) is not standardised. Ask before saving.
