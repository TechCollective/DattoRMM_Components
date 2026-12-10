# BitLocker - Drive Not Encrypted Or No Recovery Key [Win]

A Datto RMM monitor for Windows. It alerts when a fixed drive is not fully
encrypted by BitLocker, or when an encrypted fixed drive has no recovery key
protector.

It is one of the security baseline monitors. The alert format and the
`usrAcceptedFindings` variable are set once, in
[the NTLM monitor's README](../ntlm-ntlmv1-allowed-win/README.md#alert-format-and-accepted-findings-shared-by-the-security-baseline-monitors).

> **Status: Not Validated.** Written 2026-12-09 and run only in CI, on a
> GitHub-hosted Windows Server runner, which cannot show a drive that is
> really encrypted. The logic is tested on made-up drives. It has not run on a
> real device or through a Datto agent. *Validated* is a second person's call,
> after it has run somewhere real.

## What it does

**Read-only.** It reads each fixed drive's BitLocker state and changes
nothing: no setting, no UDF, no network call. Fixing a finding is a person's
job.

Drives checked are the fixed drives with a letter (`Win32_LogicalDisk`,
`DriveType` 3). Removable drives, network drives and volumes with no letter
are not checked. For each, it asks `Win32_EncryptableVolume`
(`root/CIMv2/Security/MicrosoftVolumeEncryption`) for its conversion status,
its protection status and its numerical password protectors.

**It never reads a recovery key.** It asks `GetKeyProtectors` for the
protectors of type 3 (numerical password) and counts the IDs that come back.
It never calls `GetKeyProtectorNumericalPassword`, so a key cannot reach the
alert, the job log or a ticket note. It also says nothing about where a key is
escrowed, and nothing about the encryption method.

On a device where BitLocker is not installed the class does not exist, and
every fixed drive counts as not encrypted.

### Findings

Checked and listed in this order. Each can be accepted on its own, and each
lists every drive it applies to.

| ID | Reported when | Value |
|---|---|---|
| `BITLOCKER_NOT_ENCRYPTED` | A fixed drive is not protected at rest | Conversion status is not fully encrypted, or protection status is not on (suspended, or unknown) |
| `BITLOCKER_NO_RECOVERY_KEY` | An encrypted drive cannot be unlocked if its key protector fails | A drive that is not fully decrypted has no numerical password protector |

A drive that is fully decrypted gets only the first finding. A suspended drive
that has a recovery key gets only the first.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `BitLocker - Drive Not Encrypted Or No Recovery Key [Win]` |
| Description | Alerts when a fixed drive is not fully encrypted by BitLocker, or is encrypted with no recovery key. Read-only; a failed check also alerts. |
| Category | **Monitors**. Permanent: it cannot be changed after the first save |
| Script type | PowerShell |
| Target OS | Windows |
| Level | *not standardised yet; decide at save time* |
| Timeout | 60 seconds |
| Attachments | None |
| Monitor interval | 60 minutes is plenty: encryption state changes rarely |

Paste the whole of `bitlocker-drive-not-encrypted-or-no-recovery-key-win.ps1`
as the script body, then add the input variable below.

## Input variables

No customer-specific value is hardcoded.

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrAcceptedFindings` | String | empty | Finding IDs the site has agreed to keep, separated by commas or spaces, any case. The IDs are the two in the table above. An unknown ID is refused: the monitor alerts with `Check could not run` instead of running with a list nobody chose. |

Accept only what the site has a reason to keep.

## Exit behaviour

| Host state | Result |
|---|---|
| Every fixed drive fully encrypted, protection on, with a recovery key | Exit `0`, `STATUS=0 findings: C:, D: fully encrypted, with a recovery key` |
| No fixed drive | Exit `0`, `STATUS=0 findings: no fixed drives` |
| One or more findings not accepted | Exit `1`, `STATUS=<n> finding[s]: <ID> (<drives and state>, baseline ...), ...`, then `(accepted: ...)` if any present finding is accepted |
| Every finding present is accepted | Exit `0`, `STATUS=0 findings (accepted: <ID>, ...)` |
| BitLocker is not installed | Each fixed drive is `fully decrypted`: `BITLOCKER_NOT_ENCRYPTED` |
| `usrAcceptedFindings` names an unknown ID | Exit `1`, `STATUS=Check could not run: usrAcceptedFindings names an unknown finding '<id>'; the findings are: ...` |
| A drive's state cannot be read (for example a locked volume), WMI fails, or the script fails | Exit `1`, `STATUS=Check could not run: <error>` |

Not knowing is treated as a fault: a baseline nobody could check is not a
healthy one.

## How to tell it worked

Run it as a **Scripts** component first and read the raw job output. On a
device with an unencrypted `C:` and an encrypted `D:` that has no recovery
key:

```
<-Start Result->
STATUS=2 findings: BITLOCKER_NOT_ENCRYPTED (C: fully decrypted, baseline fully encrypted with protection on), BITLOCKER_NO_RECOVERY_KEY (no recovery key protector on D:, baseline 1 or more)
<-End Result->
<-Start Diagnostic->
BITLOCKER_NOT_ENCRYPTED: Fixed drive not fully encrypted, or with protection suspended: C: fully decrypted.
BITLOCKER_NO_RECOVERY_KEY: Encrypted drive with no numerical password (recovery key) protector: D:.
<-End Diagnostic->
```

Compare with these on the same device, in an elevated prompt (they show the
protector types, and `manage-bde -protectors -get` shows the key itself, so
keep that output out of tickets):

    manage-bde -status
    manage-bde -protectors -get C:

## Test order

Never a customer first.

1. One internal device, run as a **Scripts** component, raw output read. Try
   one with BitLocker on and a recovery key, one with it suspended
   (`manage-bde -protectors -disable C:`, then `-enable` afterwards) and one
   with it off.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

The Tier 1 test runs the finding logic on made-up drives, covering every state
and both findings. It then runs the monitor on the runner's real drives, with
both findings accepted so the exit is `0` whatever the runner's state, and
checks that an unknown ID is refused. It does not read an encrypted drive.

## Known limits

- **Fixed drives with a letter only.** A volume mounted on a folder, a
  removable drive and a network drive are not checked.
- **Not fully encrypted covers a drive part-way through encrypting or
  decrypting,** and a paused one. A new device alerts until its encryption
  finishes.
- **A recovery key is counted, not checked.** A numerical password protector
  that exists but was never saved anywhere is still a protector.
- A locked volume cannot be read and alerts with `Check could not run`.
- Hardware-encrypted drives (eDrive) are reported as BitLocker reports them.
  Not tested.
- Stopped mid-run, it prints no result block, as with every PowerShell monitor
  (see *Killed monitors* in the harness README).
- Not run on anything but the CI runner's Windows Server.

## Open questions

- **The meaning of the `GetKeyProtectors` type and of the status values comes
  from the [Win32_EncryptableVolume class page](https://learn.microsoft.com/en-us/windows/win32/secprov/win32-encryptablevolume)
  and its method pages**, read when the monitor was written. Microsoft's page
  for `GetKeyProtectors` was not found by the issue's search. Confirm on an
  internal device that type 3 returns the recovery password protector.
- Whether `CimException.NativeErrorCode` is `InvalidNamespace` on a Windows
  edition without BitLocker is not confirmed; it is how the monitor tells "not
  installed" from "cannot read".
- Whether Datto's parser accepts `STATUS=` is open on every monitor here; see
  [`../README.md`](../README.md).
- Component `Level` (access tier) is not standardised. Ask before saving.
