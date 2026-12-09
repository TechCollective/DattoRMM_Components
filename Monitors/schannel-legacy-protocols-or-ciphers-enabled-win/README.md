# SChannel - Legacy Protocols Or Ciphers Enabled [Win]

A Datto RMM monitor for Windows. It alerts when SChannel, the Windows TLS
library, still allows SSL 3.0, TLS 1.0, TLS 1.1, RC4 or 3DES.

It is one of the security baseline monitors. The alert format and the
`usrAcceptedFindings` variable are set once, in
[the NTLM monitor's README](../ntlm-ntlmv1-allowed-win/README.md#alert-format-and-accepted-findings-shared-by-the-security-baseline-monitors).

> **Status: Not Validated.** Written 2026-12-09 and run only in CI, on a
> GitHub-hosted Windows Server runner. It has not run on a real device or
> through a Datto agent. *Validated* is a second person's call, after it has
> run somewhere real.

## What it does

**Read-only.** It reads registry values and the list of enabled cipher suites
and changes nothing: no setting, no UDF, no network call. Fixing a finding is
a person's job.

### Findings

Checked and listed in this order. Each can be accepted on its own.

| ID | Reported when |
|---|---|
| `SSL3_ENABLED` | SSL 3.0 is on for the client or the server |
| `TLS10_ENABLED` | TLS 1.0 is on for the client or the server |
| `TLS11_ENABLED` | TLS 1.1 is on for the client or the server |
| `RC4_ENABLED` | A cipher suite using RC4 is enabled, and RC4 is not disabled by its cipher keys |
| `3DES_ENABLED` | A cipher suite using 3DES is enabled, and 3DES is not disabled by its cipher key |

### Protocols

For each protocol it reads `Enabled` under
`HKLM\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols\<protocol>\Client`
and `\Server`, the value Microsoft's
[TLS registry settings](https://learn.microsoft.com/en-us/windows-server/security/tls/tls-registry-settings)
page documents.

| `Enabled` | Judged as |
|---|---|
| `0` | Off |
| Anything else | On |
| Not set | The Windows default for the device's build, below |

One side on is enough for a finding. The alert names both sides, as
`Enabled is <n>` or `on by Windows default` / `off by Windows default`.

The defaults are from Microsoft's
[Protocols in TLS/SSL (Schannel SSP)](https://learn.microsoft.com/en-us/windows/win32/secauthn/protocols-in-tls-ssl--schannel-ssp-),
read 2026-12-09:

| Protocol | Default when not set |
|---|---|
| SSL 3.0 | On before Windows 10 1607 / Server 2016 (build 14393), off from it |
| TLS 1.0 | On, every version |
| TLS 1.1 | Off before Windows 8 / Server 2012 (build 9200), on from it |

**A stock Windows install alerts** with `TLS10_ENABLED` and `TLS11_ENABLED`,
until policy sets them off or the site accepts them. Microsoft's pages
disagree about the newest versions: see the open questions.

### Ciphers

It lists the enabled cipher suites with `Get-TlsCipherSuite` and looks for
names containing `_RC4_` or `_3DES_`. No such suite: no finding, whatever the
registry says. So the Windows default needs no table here: the suites enabled
on the device are the default for its version, unless someone changed them.

A suite that is listed is still not a finding when the older cipher keys
disable it: `Enabled` `0` under `SCHANNEL\Ciphers\Triple DES 168` for 3DES,
and under all four of `RC4 128/128`, `RC4 64/128`, `RC4 56/128` and
`RC4 40/128` for RC4. Hardening tools and CIS baselines set these keys.
Microsoft's current page no longer documents them and says to configure the
cipher suite order instead.

Before Windows 10 / Server 2016 there is no `Get-TlsCipherSuite`. There the
monitor judges by the cipher keys alone and treats the cipher as on unless
they disable it.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `SChannel - Legacy Protocols Or Ciphers Enabled [Win]` |
| Description | Alerts when SChannel still allows SSL 3.0, TLS 1.0, TLS 1.1, RC4 or 3DES. Read-only; a failed check also alerts. |
| Category | **Monitors**. Permanent: it cannot be changed after the first save |
| Script type | PowerShell |
| Target OS | Windows |
| Level | *not standardised yet; decide at save time* |
| Timeout | 60 seconds |
| Attachments | None |
| Monitor interval | 60 minutes is plenty: the settings change rarely |

Paste the whole of `schannel-legacy-protocols-or-ciphers-enabled-win.ps1` as
the script body, then add the input variable below.

## Input variables

No customer-specific value is hardcoded.

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrAcceptedFindings` | String | empty | Finding IDs the site has agreed to keep, separated by commas or spaces, any case. The IDs are the five in the table above. An unknown ID is refused: the monitor alerts with `Check could not run` instead of running with a list nobody chose. |

Accept only what the site has a reason to keep: a server with an old
application that needs TLS 1.0 keeps `TLS10_ENABLED`, and nothing else.

## Exit behaviour

| Host state | Result |
|---|---|
| All three protocols off, no RC4 or 3DES in use | Exit `0`, `STATUS=0 findings: SSL 3.0, TLS 1.0, TLS 1.1, RC4 and 3DES are off` |
| One or more findings not accepted | Exit `1`, `STATUS=<n> finding[s]: <ID> (<value found>, baseline <value>), ...`, then `(accepted: ...)` if any present finding is accepted |
| Every finding present is accepted | Exit `0`, `STATUS=0 findings (accepted: <ID>, ...)` |
| `usrAcceptedFindings` names an unknown ID | Exit `1`, `STATUS=Check could not run: usrAcceptedFindings names an unknown finding '<id>'; the findings are: ...` |
| The registry or the cipher suites cannot be read, or the script fails | Exit `1`, `STATUS=Check could not run: <error>` |

Not knowing is treated as a fault: a baseline nobody could check is not a
healthy one.

## How to tell it worked

Run it as a **Scripts** component first and read the raw job output. On a
device where nothing sets the protocols and no RC4 or 3DES suite is enabled:

```
<-Start Result->
STATUS=2 findings: TLS10_ENABLED (TLS 1.0 client on by Windows default, server on by Windows default, baseline off), TLS11_ENABLED (TLS 1.1 client on by Windows default, server on by Windows default, baseline off)
<-End Result->
<-Start Diagnostic->
TLS10_ENABLED: TLS 1.0 client on by Windows default, server on by Windows default (Windows build 20348). Only Enabled 0 for client and server, or a Windows default of off, stops SChannel negotiating TLS 1.0.
TLS11_ENABLED: TLS 1.1 client on by Windows default, server on by Windows default (Windows build 20348). Only Enabled 0 for client and server, or a Windows default of off, stops SChannel negotiating TLS 1.1.
<-End Diagnostic->
```

A cipher finding names the suites:

    3DES_ENABLED (TLS_RSA_WITH_3DES_EDE_CBC_SHA enabled, baseline none)

On a device that meets the baseline:

```
<-Start Result->
STATUS=0 findings: SSL 3.0, TLS 1.0, TLS 1.1, RC4 and 3DES are off
<-End Result->
```

Compare with these on the same device:

    reg query "HKLM\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols" /s
    reg query "HKLM\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Ciphers" /s
    Get-TlsCipherSuite | Where-Object Name -match '_RC4_|_3DES_'

## Test order

Never a customer first.

1. One internal device, run as a **Scripts** component, raw output read.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

The Tier 1 test sets and removes the registry values on the runner and enables
cipher suites by adding them to the policy cipher suite list. It covers every row of the exit
table except the last, and the defaults only for the runner's own build.

## Known limits

- **It judges the settings, not the traffic.** It cannot say whether anything
  still negotiates an old protocol or cipher. Check that before fixing a
  finding: turning TLS 1.0 off breaks old applications and old SQL Server
  clients.
- **SChannel only.** Software with its own TLS library (browsers other than
  the Windows ones, OpenSSL, Java) is not covered. .NET's
  `SchUseStrongCrypto` and WinHTTP's `DefaultSecureProtocols` are not read.
- **`DisabledByDefault` is not read.** A protocol with `DisabledByDefault` `1`
  and no `Enabled` `0` is still reported: an application can still ask for it.
- **The defaults for a protocol that is not set come from a table in the
  script**, with two build numbers. A Windows release that changes a default
  needs a change here.
- **Before Windows 10 / Server 2016 the cipher check assumes RC4 and 3DES are
  on** unless the cipher keys disable them. Not run there.
- **Where Group Policy sets the cipher suite order, that list is the one
  judged.** Seen on the CI runner (Windows Server 2025): `Get-TlsCipherSuite`
  returns the policy list, and `Enable-TlsCipherSuite` changes only the local
  list under it, with no error and no effect.
- It does not check SSL 2.0, DTLS, key exchange sizes, hashes or the cipher
  suite order.
- Stopped mid-run, it prints no result block, as with every PowerShell monitor
  (see *Killed monitors* in the harness README).
- Not run on anything but the CI runner's Windows Server.

## Open questions

- **Are TLS 1.0 and 1.1 on by default on Windows Server 2022, Windows Server
  2025 and Windows 11 24H2?** The Schannel protocols page says on for all
  three, and this monitor follows it. Microsoft's
  [Solving the TLS 1.0 Problem](https://learn.microsoft.com/en-us/security/engineering/solving-tls1-problem)
  says off on Server 2022, and the
  [deprecation page](https://learn.microsoft.com/en-us/windows/win32/secauthn/tls-10-11-deprecation-in-windows)
  says off from the 2024 Insider builds without naming a release. Settle it on
  a real device of each; if they are off, the monitor reports a finding there
  that is not one.
- Whether Datto's parser accepts `STATUS=` is open on every monitor here; see
  [`../README.md`](../README.md).
- Component `Level` (access tier) is not standardised. Ask before saving.
