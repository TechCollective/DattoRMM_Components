# Eclipse Temurin JDK [Win]

Brings an installed Eclipse Temurin JDK up to a minimum version on 64-bit Windows, without ever changing its major version.

> **Status: Not Validated.** 2026-11-30. Written to patch Temurin JDK 21 for a CVE. Tested only by this repo's CI on a GitHub runner; not yet run on a device through Datto.

## What it does

The first number of `usrMinimumVersion` is the major version this run cares about. With the default, `21.0.13.1+2`, that is JDK 21.

1. Finds every **MSI-installed Temurin JDK of that major** in Programs and Features, and reads each one's version from the `release` file in its install folder.
2. If all of them are at or above the minimum, it stops. Nothing is downloaded or changed.
3. If one is below, it asks the Adoptium API for the **latest GA release of the same major**, downloads that MSI, and installs it silently. The MSI replaces the older JDK of that major.
4. If none is installed, it stops without changing anything, unless `usrInstallIfMissing` is `true`.

Before installing, it refuses any MSI whose SHA-256 differs from the one Adoptium publishes, or that is not validly Authenticode-signed by the Eclipse Foundation. After installing, it checks the registry again and fails if the JDK is still below the minimum.

It **never** touches a different major version (a JDK 17 stays a JDK 17), a Temurin **JRE**, or Java from another vendor. It never reboots and never stops a running Java process.

Network calls go to `api.adoptium.net` (release lookup) and `github.com` (the MSI, where Adoptium hosts its releases), and only when an install is needed. The msiexec log is `C:\ProgramData\_automation\EclipseTemurinJDK\msiexec-jdk<major>.log`, overwritten each run.

## Installing it in Datto

**Easiest:** import `Eclipse Temurin JDK [Win].cpt` from this pull request's **component-exports** artifact or, once merged, the [latest release](../../releases/latest). It carries both input variables.

By hand, Automation → Components → New Component:

| Field | Value |
|---|---|
| Name | `Eclipse Temurin JDK [Win]` |
| Description | Updates an installed Eclipse Temurin JDK to a minimum version within its own major version; never changes major. |
| Category | Applications |
| Script type | PowerShell |
| Target OS | Windows (64-bit) |
| Level | *not standardised yet — decide at save time* |
| Timeout | 1800 seconds |
| Attachments | None |
| Post-condition | Warning if output contains `WARNING:`. Not carried in the export; set it by hand. |

Paste the whole of `eclipse-temurin-jdk-win.ps1` as the script body, then add the input variables below.

## Input variables

No customer-specific value is hardcoded.

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrMinimumVersion` | String | `21.0.13.1+2` | A Java version as Adoptium writes it: `21.0.13.1+2`, `17.0.16+8`. A `jdk-` prefix and `-LTS` suffix are accepted. Its first number picks the one major version checked. Anything else fails the job before any change. |
| `usrInstallIfMissing` | Boolean | `false` | `true` also installs the latest release of that major on a device that has no Temurin JDK of it. Any value other than `true` or `false` fails the job. |

The default minimum is the release that fixes the CVE this was written for. Raise it when a later fix matters; a device below the minimum always gets the latest release, not the minimum itself.

## Exit behaviour

| Outcome | STATUS line | Exit |
|---|---|---|
| No Temurin JDK of that major, `usrInstallIfMissing` false | `NOT_INSTALLED` | 0 |
| Installed, at or above the minimum | `UP_TO_DATE` | 0 |
| Was below the minimum, now updated | `UPDATED` | 0 |
| Was absent, installed (`usrInstallIfMissing` true) | `INSTALLED` | 0 |
| Updated or installed, and Windows wants a reboot (msiexec 3010) | `…_REBOOT_REQUIRED` plus a `WARNING:` line | 0 (Warning via post-condition) |
| Bad input; lookup or download failed; checksum or signature wrong; msiexec error; still below the minimum afterwards; the latest release is itself below the minimum; a 32-bit JDK is below the minimum | `FAILED` | 1 |

## How to tell it worked

An update run:

```
Minimum: Temurin JDK 21 at 21.0.13.1+2 or newer
Detected: Eclipse Temurin JDK with Hotspot 21.0.11+10 (x64)
Latest Temurin JDK 21 for Windows x64: 21.0.13.1+2-LTS
Downloading OpenJDK21U-jdk_x64_windows_hotspot_21.0.13.1_2.msi
Checksum matches. Signature valid: CN=Eclipse Foundation, O=Eclipse Foundation, ...
Install exit code: 0
Verified: Eclipse Temurin JDK with Hotspot 21.0.13.1+2 (x64)
STATUS=UPDATED
```

A second run on the same device prints `Already at or above the minimum. No download needed.` and `STATUS=UP_TO_DATE`. On the device itself, `java -version` in a new command prompt shows the new version.

## Test order

1. One internal device with an older Temurin JDK 21 installed from the MSI. Expect `UPDATED`, then `UP_TO_DATE` on a second run.
2. One internal device with no Temurin JDK. Expect `NOT_INSTALLED` and no change.
3. One client site, the job scoped to one device.
4. Wider.

## Known limits

- **The install folder changes with the version** (`C:\Program Files\Eclipse Adoptium\jdk-21.0.13.10002-hotspot\`). The MSI moves `PATH` and `JAVA_HOME` if the original install set them, but an application configured with the old folder's full path will stop finding Java until it is re-pointed. Check what uses the JDK before going wide.
- **A Java program running during the update** may leave files in use. The script reports the reboot msiexec asks for and does not force it; until then the old version may still be the one running.
- **Only MSI installs are seen.** A JDK unpacked from a `.zip`, or one bundled inside an application's own folder, is not detected and not updated.
- **32-bit JDKs are not updated.** One below the minimum fails the job so it is not missed.
- **Windows on Arm:** on 2026-11-30 Adoptium's latest JDK 21 MSI for Arm was `21.0.12.1+1`, below the default minimum. Those devices fail with `The latest available release … is below the minimum` until Adoptium publishes a newer one.
- The download runs as SYSTEM with SYSTEM's proxy settings; an authenticating proxy will block it.
- Needs Windows PowerShell 5.1.

## Open questions

- Component `Level`: not standardised yet.
- Whether Datto's own Software Management could carry Temurin instead has not been looked at.
