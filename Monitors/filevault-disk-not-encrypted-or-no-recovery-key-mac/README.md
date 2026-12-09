# FileVault - Disk Not Encrypted Or No Recovery Key [Mac]

A Datto RMM monitor for macOS. It alerts when FileVault is off, or when it is
on with no personal recovery key. It says nothing about where a key is
escrowed.

It is one of the security baseline monitors. The alert format and the
`usrAcceptedFindings` variable are set once, in
[the NTLM monitor's README](../ntlm-ntlmv1-allowed-win/README.md#alert-format-and-accepted-findings-shared-by-the-security-baseline-monitors).

> **Status: Not Validated.** Written 2026-12-09 and run only in CI, on a
> GitHub-hosted macOS runner against a shimmed `fdesetup`. It has not run on a
> real Mac or through a Datto agent. *Validated* is a second person's call,
> after it has run somewhere real.

## What it does

**Read-only.** It runs two `fdesetup` subcommands, `status` and
`haspersonalrecoverykey`, which answer `FileVault is On.`/`FileVault is Off.`
and `true`/`false`. It changes nothing: no setting, no UDF, no network call.
Fixing a finding is a person's job.

**It never prints a recovery key.** It runs no command that shows or creates a
key, and prints only the first line of `fdesetup status`, never the output of
`haspersonalrecoverykey` beyond whether it said `true` or `false`.

### Findings

Checked and listed in this order. Each can be accepted on its own.

| ID | Reported when | Value |
|---|---|---|
| `FILEVAULT_OFF` | The disk is not encrypted | `fdesetup status` says `FileVault is Off` |
| `NO_PERSONAL_RECOVERY_KEY` | FileVault is on and nobody can unlock the disk with a recovery key if the password is lost | `fdesetup haspersonalrecoverykey` says `false` |

The key finding is only checked when FileVault is on: with it off there is no
key to have. An institutional recovery key does not count as a personal one.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `FileVault - Disk Not Encrypted Or No Recovery Key [Mac]` |
| Description | Alerts when FileVault is off, or on with no personal recovery key. Read-only; never prints a key; a failed check also alerts. |
| Category | **Monitors**. Permanent: it cannot be changed after the first save |
| Script type | Bash (macOS) |
| Target OS | macOS |
| Level | *not standardised yet; decide at save time* |
| Timeout | 120 seconds |
| Attachments | None |
| Monitor interval | 60 minutes is plenty: the setting changes rarely |

Paste the whole of `filevault-disk-not-encrypted-or-no-recovery-key-mac.sh` as
the script body, then add the input variables below.

## Input variables

No customer-specific value is hardcoded.

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrAcceptedFindings` | String | empty | Finding IDs the site has agreed to keep, separated by commas or spaces, any case. The IDs are the two in the table above. An unknown ID is refused: the monitor alerts with `Check could not run` instead of running with a list nobody chose. |
| `fdesetupTimeout` | String | `20` | Seconds allowed per `fdesetup` call, a whole number. A call still running then makes the check fail with `Check could not run`. Anything else is refused. |

Accept only what the site has a reason to keep.

## Exit behaviour

| Host state | Result |
|---|---|
| FileVault on, personal recovery key set | Exit `0`, `STATUS=0 findings: FileVault is on and a personal recovery key is set` |
| One or more findings not accepted | Exit `1`, `STATUS=<n> finding[s]: <ID> (<value>, baseline <value>), ...`, then `(accepted: ...)` if any present finding is accepted, and a diagnostic block |
| Every finding present is accepted | Exit `0`, `STATUS=0 findings (accepted: <ID>, ...)` |
| `usrAcceptedFindings` names an unknown ID | Exit `1`, `STATUS=Check could not run: usrAcceptedFindings names an unknown finding '<id>'; the findings are: ...` |
| `fdesetup` or `perl` is missing, a call hangs, or `fdesetup` answers something else | Exit `1`, `STATUS=Check could not run: <reason>` |
| The script dies or is stopped | Exit `1`, one fallback result block `STATUS=Check could not run: stopped before it could read FileVault (...)` |

Not knowing is treated as a fault: a baseline nobody could check is not a
healthy one.

## How to tell it worked

Run it as a **Scripts** component first and read the raw job output. On a Mac
with FileVault off:

```
<-Start Result->
STATUS=1 finding: FILEVAULT_OFF (fdesetup status says 'FileVault is Off.', baseline FileVault is On)
<-End Result->
<-Start Diagnostic->
FILEVAULT_OFF: fdesetup status says 'FileVault is Off.'. The disk is not encrypted.
<-End Diagnostic->
```

Compare with these on the same Mac, as root. Neither prints a key:

    fdesetup status
    fdesetup haspersonalrecoverykey

## Test order

Never a customer first.

1. One internal Mac, run as a **Scripts** component, raw output read.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

The Tier 1 test puts a fake `fdesetup` first on the runner's PATH and covers
every row of the exit table, including a hung `fdesetup` and a TERM mid-run.

## Known limits

- **It trusts `fdesetup`.** It does not check that the key works, or that it
  is escrowed anywhere, or which users can unlock the disk.
- **FileVault turned on but not yet in effect** (`FileVault is Off, but will be
  On after the next restart or password entry`) is reported as off.
- **An institutional recovery key is not a personal one.** A Mac with only an
  institutional key is reported as `NO_PERSONAL_RECOVERY_KEY`.
- **Needs root**, as Datto runs it, and `perl` (macOS ships it) for the time
  limit.
- Run only against a shimmed `fdesetup` on the CI runner, never a real Mac.

## Open questions

- **The exact wording of `fdesetup status` and `haspersonalrecoverykey` on
  current macOS versions** is from Apple's man page and forum answers, not
  checked on a Mac. Confirm on an internal device with FileVault on, off, and
  on with no personal key.
- Whether Datto's parser accepts `STATUS=` is open on every monitor here; see
  [`../README.md`](../README.md).
- Component `Level` (access tier) is not standardised. Ask before saving.
