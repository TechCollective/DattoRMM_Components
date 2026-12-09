# BitLocker - Not Using AES-256 [Win]

A Datto RMM monitor for Windows. It alerts when a BitLocker-encrypted drive
uses an encryption method that is not 256-bit. The Windows default is
XTS-AES-128, so a device set up with defaults is a finding. A drive that is not
encrypted is not a finding here.

It is a separate monitor so it can be assigned only to the sites that need
AES-256. It is one of the security baseline monitors: the alert format and the
`usrAcceptedFindings` variable are set once, in
[the NTLM monitor's README](../ntlm-ntlmv1-allowed-win/README.md#alert-format-and-accepted-findings-shared-by-the-security-baseline-monitors).

> **Status: Not Validated.** Written 2026-12-09 and run only in CI, on a
> GitHub-hosted Windows Server runner. It has not run on a real device or
> through a Datto agent. *Validated* is a second person's call, after it has
> run somewhere real.

## What it does

**Read-only.** It asks WMI for each BitLocker volume's encryption method and
changes nothing: no setting, no UDF, no network call. Migrating a drive to
AES-256 is a person's job.

For each volume in `root\CIMV2\Security\MicrosoftVolumeEncryption`
(`Win32_EncryptableVolume`) it calls `GetEncryptionMethod`:

| Value | Method | Result |
|---|---|---|
| `0` | None (not encrypted) | Skipped |
| `2` | AES-256 with Diffuser | Healthy |
| `4` | AES-256 | Healthy |
| `7` | XTS-AES-256 | Healthy |
| `1`, `3`, `6` | AES-128 with Diffuser, AES-128, XTS-AES-128 | Finding |
| `5` | Hardware encryption | Finding |
| anything else | `unknown method <n>` | Finding |

Value `7` is XTS-AES-256 on the
[method page](https://learn.microsoft.com/en-us/windows/win32/secprov/getencryptionmethod-win32-encryptablevolume);
the class page labels it differently, and the method page is followed.

A drive is named by its letter, or by its device ID when it has none. A drive
partway through encryption counts as encrypted, with the method it is using.

### Finding

| ID | Reported when | Value |
|---|---|---|
| `BITLOCKER_NOT_AES_256` | One or more encrypted drives do not use a 256-bit method | Each such drive and its method, e.g. `X: XTS-AES-128` |

It is one finding for the device, listing every drive, so it is accepted for
the device as a whole, not per drive. A device with no BitLocker WMI namespace
(Windows without BitLocker) has no encrypted drive and is healthy.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `BitLocker - Not Using AES-256 [Win]` |
| Description | Alerts when a BitLocker-encrypted drive uses a method weaker than AES-256, such as the XTS-AES-128 default. Read-only; a failed check also alerts. |
| Category | **Monitors**. Permanent: it cannot be changed after the first save |
| Script type | PowerShell |
| Target OS | Windows |
| Level | *not standardised yet; decide at save time* |
| Timeout | 60 seconds |
| Attachments | None |
| Monitor interval | 60 minutes is plenty: the method changes only when a drive is re-encrypted |

Paste the whole of `bitlocker-not-using-aes-256-win.ps1` as the script body,
then add the input variable below.

## Input variables

No customer-specific value is hardcoded.

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrAcceptedFindings` | String | empty | Finding IDs the site has agreed to keep, separated by commas or spaces, any case. The only ID is `BITLOCKER_NOT_AES_256`. An unknown ID is refused: the monitor alerts with `Check could not run` instead of running with a list nobody chose. |

Accept only what the site has a reason to keep. To not monitor a site at all,
do not assign the monitor to it.

## Exit behaviour

| Host state | Result |
|---|---|
| No BitLocker WMI namespace, or no drive is encrypted | Exit `0`, `STATUS=0 findings: no encrypted drive` |
| Every encrypted drive uses a 256-bit method | Exit `0`, `STATUS=0 findings: every encrypted drive uses a 256-bit method` |
| An encrypted drive is not 256-bit, not accepted | Exit `1`, `STATUS=1 finding: BITLOCKER_NOT_AES_256 (<drive> <method>, ..., baseline AES-256 or XTS-AES-256)`, then a diagnostic block |
| The finding is present and accepted | Exit `0`, `STATUS=0 findings (accepted: BITLOCKER_NOT_AES_256)` |
| `usrAcceptedFindings` names an unknown ID | Exit `1`, `STATUS=Check could not run: usrAcceptedFindings names an unknown finding '<id>'; the findings are: ...` |
| WMI fails, `GetEncryptionMethod` fails for a drive, or the script fails | Exit `1`, `STATUS=Check could not run: <error>` |

Not knowing is treated as a fault: a baseline nobody could check is not a
healthy one.

## How to tell it worked

Run it as a **Scripts** component first and read the raw job output. On a
device with a default-encrypted `C:`:

```
<-Start Result->
STATUS=1 finding: BITLOCKER_NOT_AES_256 (C: XTS-AES-128, baseline AES-256 or XTS-AES-256)
<-End Result->
<-Start Diagnostic->
BITLOCKER_NOT_AES_256: Encrypted drives not using a 256-bit method: C: XTS-AES-128. The baseline is AES-256 or XTS-AES-256.
<-End Diagnostic->
```

Compare with this on the same device:

    manage-bde -status

## Test order

Never a customer first.

1. One internal device, run as a **Scripts** component, raw output read.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

The Tier 1 test installs the BitLocker feature if the runner lacks it, creates
two small VHD drives, encrypts one XTS-AES-128 and one XTS-AES-256 with
`Enable-BitLocker`, and runs the monitor against them. It covers every row of
the exit table except the WMI and `GetEncryptionMethod` failures.

## Known limits

- **Detect only.** Moving a drive from XTS-AES-128 to AES-256 means decrypting
  and re-encrypting it; that is a separate job (issue #181).
- **"Not installed" is inferred.** A missing BitLocker namespace or class is
  read as no encrypted drive. A device where WMI is damaged in that way looks
  healthy.
- **Hardware encryption (`5`) is reported.** Its strength is not visible to
  BitLocker, so it cannot be shown to be 256-bit. Accept the finding if a site
  relies on it.
- **A locked drive** whose method cannot be read alerts with `Check could not
  run`. Not confirmed on a real device.
- It does not check that a drive is encrypted, protected or has a recovery
  key; that is a different monitor.
- Stopped mid-run, it prints no result block, as with every PowerShell monitor
  (see *Killed monitors* in the harness README).
- Not run on anything but the CI runner's Windows Server.

## Open questions

- Whether the Tier 1 runner can install BitLocker and encrypt a VHD; if it
  cannot, the findings rows are untested.
- Whether Datto's parser accepts `STATUS=` is open on every monitor here; see
  [`../README.md`](../README.md).
- Component `Level` (access tier) is not standardised. Ask before saving.
