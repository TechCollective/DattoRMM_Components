# NTLM - NTLMv1 Allowed [Win]

A Datto RMM monitor for Windows. It alerts when the device can still send or
accept LM or NTLMv1 authentication: a LAN Manager authentication level below 5.

It is the first of the security baseline monitors, so this README also sets
what the others copy: [the alert format and the accepted-findings
variable](#alert-format-and-accepted-findings-shared-by-the-security-baseline-monitors).

> **Status: Not Validated.** Written 2026-12-09 and run only in CI, on a
> GitHub-hosted Windows Server runner. It has not run on a real device or
> through a Datto agent. *Validated* is a second person's call, after it has
> run somewhere real.

## What it does

**Read-only.** It reads one registry value and changes nothing: no setting, no
UDF, no network call. Fixing the setting is a person's job (Group Policy:
*Network security: LAN Manager authentication level*).

It reads `LmCompatibilityLevel` under
`HKLM\SYSTEM\CurrentControlSet\Control\Lsa`, the value that policy writes.

| Level | Meaning | Result |
|---|---|---|
| 0-2 | The device sends LM or NTLMv1 | Finding |
| 3-4 | The device sends NTLMv2 only, but a server or domain controller still accepts NTLMv1 | Finding |
| 5 | Sends NTLMv2 only, refuses LM and NTLMv1 | Healthy |
| Not set | Windows behaves as level 3, its default on every version the Datto agent runs on (Vista / Server 2008 and later) | Finding, reported as the default |
| Anything else | Not a level Windows defines | Finding, reported as found |

### Findings

| ID | Reported when |
|---|---|
| `NTLMV1_ALLOWED` | `LmCompatibilityLevel` is anything but 5, or is not set. |

**A stock Windows install alerts.** Nothing sets the value out of the box, so
expect `NTLMV1_ALLOWED` on every device until policy sets level 5 or the site
accepts the finding.

## Alert format and accepted findings, shared by the security baseline monitors

Terms are from [`GLOSSARY.md`](../../GLOSSARY.md): a **finding** is a setting
weaker than our baseline, an **accepted finding** is one a site has agreed to
keep.

**Each finding has an ID**: upper case, digits and underscores, naming what is
wrong (`NTLMV1_ALLOWED`). The README lists every ID the monitor can report.

**One alert per device, listing every finding.** The `STATUS=` line is:

    STATUS=<n> finding[s]: <ID> (<value found>), <ID> (<value found>)[ (accepted: <ID>, <ID>)]

| Device state | `STATUS=` line | Exit |
|---|---|---|
| No finding | `0 findings: <the healthy value>` | `0` |
| Every finding present is accepted | `0 findings (accepted: NTLMV1_ALLOWED)` | `0` |
| One or more findings not accepted | `1 finding: NTLMV1_ALLOWED (LmCompatibilityLevel is 3, baseline 5)` | `1` |
| The monitor could not decide | `Check could not run: <reason>` | `1` |

- The value found goes in brackets after the ID, with the baseline, so the
  alert can be read without opening the device.
- Findings are listed in the order the monitor checks them.
- `(accepted: ...)` lists only accepted findings that are present on the
  device now. When it disappears, the site no longer needs the acceptance.
- An alert also prints a diagnostic block: one line per reported finding,
  `<ID>: <what was found and what the baseline is>`. Accepted findings are not
  in it.

**Accepted findings are named in one input variable, `usrAcceptedFindings`**,
set on the monitoring policy for the site: finding IDs separated by commas or
spaces, in any case. An accepted finding is not reported. An ID the monitor
does not know is refused with `Check could not run`, listing the real IDs, so a
typing mistake cannot pass as an acceptance.

**No check has an on/off switch**, and no other variable hides a finding.
Which sites get the monitor is decided in Datto, never by the script.

**Detect only.** A security baseline monitor never changes the device and
writes no UDF.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `NTLM - NTLMv1 Allowed [Win]` |
| Description | Alerts when the device can still send or accept LM or NTLMv1 (LAN Manager level below 5). Read-only; a failed check also alerts. |
| Category | **Monitors**. Permanent: it cannot be changed after the first save |
| Script type | PowerShell |
| Target OS | Windows |
| Level | *not standardised yet; decide at save time* |
| Timeout | 60 seconds |
| Attachments | None |
| Monitor interval | 60 minutes is plenty: the setting changes rarely |

Paste the whole of `ntlm-ntlmv1-allowed-win.ps1` as the script body, then add
the input variable below.

## Input variables

No customer-specific value is hardcoded.

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrAcceptedFindings` | String | empty | Finding IDs the site has agreed to keep, separated by commas or spaces, any case. The only ID is `NTLMV1_ALLOWED`. An unknown ID is refused: the monitor alerts with `Check could not run` instead of running with a list nobody chose. |

Accepting `NTLMV1_ALLOWED` makes this monitor always healthy on that policy.
That is the point of an acceptance; if the site has no reason to keep NTLMv1,
leave it empty.

## Exit behaviour

| Host state | Result |
|---|---|
| Level 5 | Exit `0`, `STATUS=0 findings: LmCompatibilityLevel is 5` |
| Any other level | Exit `1`, `STATUS=1 finding: NTLMV1_ALLOWED (LmCompatibilityLevel is <n>, baseline 5)` |
| Value not set | Exit `1`, `STATUS=1 finding: NTLMV1_ALLOWED (LmCompatibilityLevel is not set, Windows default 3, baseline 5)` |
| A finding, accepted in `usrAcceptedFindings` | Exit `0`, `STATUS=0 findings (accepted: NTLMV1_ALLOWED)` |
| `usrAcceptedFindings` names an unknown ID | Exit `1`, `STATUS=Check could not run: usrAcceptedFindings names an unknown finding '<id>'; the findings are: NTLMV1_ALLOWED` |
| The registry key cannot be read, or the script fails | Exit `1`, `STATUS=Check could not run: <error>` |

Not knowing is treated as a fault: a baseline nobody could check is not a
healthy one.

## How to tell it worked

Run it as a **Scripts** component first and read the raw job output. On a
device with no policy setting the level:

```
<-Start Result->
STATUS=1 finding: NTLMV1_ALLOWED (LmCompatibilityLevel is not set, Windows default 3, baseline 5)
<-End Result->
<-Start Diagnostic->
NTLMV1_ALLOWED: LmCompatibilityLevel is not set, Windows default 3. Only level 5 sends NTLMv2 only and refuses LM and NTLMv1.
<-End Diagnostic->
```

On a device at level 5:

```
<-Start Result->
STATUS=0 findings: LmCompatibilityLevel is 5
<-End Result->
```

Compare with `reg query HKLM\SYSTEM\CurrentControlSet\Control\Lsa /v LmCompatibilityLevel`
on the same device.

## Test order

Never a customer first.

1. One internal device, run as a **Scripts** component, raw output read.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

The Tier 1 test sets the registry value on the runner and covers every row of
the exit table except an unreadable registry key, which SYSTEM cannot be made
to hit honestly.

## Known limits

- **It judges the setting, not the traffic.** It does not read NTLM audit
  events, so it cannot say whether anything still uses NTLMv1. Check that
  (event 4624, *Package Name (NTLM only)*) before raising a device to level 5.
- **Windows 11 24H2 and Windows Server 2025 removed NTLMv1**, and the monitor
  still reports the setting there. Microsoft has not documented a new default
  for the value, and says a Server 2025 domain controller still accepts
  NTLMv1 when it validates credentials for another server, as level 4 does.
  So a finding there is still worth raising, but on a 24H2 workstation it may
  describe something the device can no longer do. See the open question below.
- **On a domain controller the level decides what the whole domain accepts.**
  The finding is the same; the fix has a far larger blast radius.
- It does not check the related settings (`NoLMHash`, `NtlmMinClientSec`,
  `NtlmMinServerSec`, the *Restrict NTLM* policies).
- Stopped mid-run, it prints no result block, as with every PowerShell monitor
  (see *Killed monitors* in the harness README). It reads one registry value,
  so it finishes in well under a second.
- Not run on anything but the CI runner's Windows Server, nor on PowerShell 2.0.

## Open questions

- **Should a Windows 11 24H2 or later workstation be healthy at any level?**
  Microsoft removed NTLMv1 there. Confirm on an internal device what one at
  level 3 still sends and accepts before changing the monitor.
- Whether Datto's parser accepts `STATUS=` is open on every monitor here; see
  [`../README.md`](../README.md).
- Component `Level` (access tier) is not standardised. Ask before saving.
