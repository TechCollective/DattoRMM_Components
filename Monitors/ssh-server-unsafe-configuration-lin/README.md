# SSH Server - Unsafe Configuration [Lin]

A Datto RMM monitor for Linux hosts. It alerts when the OpenSSH server accepts
unsafe authentication or weak or legacy cryptography, or when a user's
`authorized_keys` holds a weak key.

> **Status: Not Validated.** Written 2026-12-08 and run only in CI and in a
> throwaway Ubuntu 24.04 container (OpenSSH 9.6). It has not run on a real
> host or through a Datto agent. *Validated* is a second person's call, after
> it has run somewhere real.

## What it does

**Read-only.** It never edits `sshd_config`, restarts sshd or touches a key,
and it makes no network call. Remediation is a separate Scripts component,
not written yet.

It reads the effective configuration from `sshd -T`, so `Include` lines and
`sshd_config.d` drop-ins (cloud-init's `50-cloud-init.conf`, for one) are
resolved the way sshd resolves them.

`sshd -T` does not list `Match` blocks, so the monitor reads
`/etc/ssh/sshd_config` and every file it includes to find the blocks that set
PasswordAuthentication, PermitRootLogin or AuthenticationMethods. It then runs
`sshd -T -C user=root,host=x,addr=203.0.113.1`, and the same for the first
user with a uid of 1000 or more, and compares each result with the global
configuration.

### Checks

Each check has an ID. `usrIgnoreChecks` skips a check by its ID.

| ID | Alerts when |
|---|---|
| `PERMIT_ROOT_PASSWORD` | `PermitRootLogin yes`. `prohibit-password`, `without-password`, `forced-commands-only` and `no` are fine. |
| `PASSWORD_AUTH` | `PasswordAuthentication yes`, or keyboard-interactive (challenge-response) authentication on with `UsePAM yes`. Off with `usrAllowPasswordAuth=true`. |
| `EMPTY_PASSWORDS` | `PermitEmptyPasswords yes`. |
| `MATCH_OVERRIDE` | A `Match` block makes one of the settings above unsafe for some connections, or changes `AuthenticationMethods` away from a global value other than `any`. |
| `WEAK_KEX` | `KexAlgorithms` offers any `*-sha1` key exchange (`diffie-hellman-group1-sha1`, `-group14-sha1`, `-group-exchange-sha1`). |
| `WEAK_CIPHER` | `Ciphers` offers `*-cbc`, `3des-*`, `arcfour*`, `blowfish-*` or `cast128-*`. |
| `WEAK_MAC` | `MACs` offers `hmac-md5*`, `hmac-sha1*`, `umac-64*` or any `*-96`. |
| `SHA1_SIGNATURES` | `HostKeyAlgorithms` or `PubkeyAcceptedAlgorithms` (`PubkeyAcceptedKeyTypes` on older OpenSSH) offers `ssh-rsa` or `ssh-dss`, or their certificate forms. |
| `WEAK_HOSTKEY` | A host key is DSA, or RSA shorter than `usrMinRsaBits`. |
| `NO_PQ_KEX` | The server offers none of `mlkem768x25519-sha256`, `sntrup761x25519-sha512` and `sntrup761x25519-sha512@openssh.com`. It says whether this OpenSSH is too old to support one, or supports one that `KexAlgorithms` leaves out. **An info line unless `usrRequirePqKex=true`.** |
| `WEAK_AUTHORIZED_KEY` | A user's `authorized_keys`, `authorized_keys2` or other `AuthorizedKeysFile` path holds a DSA key, or an RSA key shorter than `usrMinRsaBits`. Reports user, key type, bits and comment. Never key material or a fingerprint. |

Info lines never alert: the OpenSSH version, X11Forwarding, MaxAuthTries, the
number of authorized keys per user and the configured port.

**The OpenSSH version is never alerted on.** Distributions backport security
fixes without changing the version number, so a version check would be wrong
in both directions.

**A stock Ubuntu 24.04 server alerts.** Out of the box it has
`PasswordAuthentication yes` and offers `hmac-sha1` and `umac-64` MACs, so
expect `PASSWORD_AUTH` and `WEAK_MAC` until the host is hardened or those
checks are ignored.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `SSH Server - Unsafe Configuration [Lin]` |
| Description | Alerts when the SSH server accepts passwords, root passwords, weak or legacy crypto, or weak host or authorized keys. Read-only; no sshd is healthy. |
| Category | **Monitors**. Permanent: it cannot be changed after the first save |
| Script type | Shell (Unix) |
| Target OS | Linux |
| Level | *not standardised yet; decide at save time* |
| Timeout | 90 seconds |
| Attachments | None |
| Monitor interval | 60 minutes is plenty: the configuration changes rarely |

Paste the whole of `ssh-server-unsafe-configuration-lin.sh` as the script
body, then add the input variables below.

## Input variables

No customer-specific value is hardcoded.

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrAllowPasswordAuth` | Boolean | `false` | `true` for a host that legitimately needs password logins. It turns off `PASSWORD_AUTH` and the password part of `MATCH_OVERRIDE`. `PERMIT_ROOT_PASSWORD` and `EMPTY_PASSWORDS` still alert. |
| `usrMinRsaBits` | String | `2048` | Whole number, 1024 to 16384. Applies to RSA host keys and RSA authorized keys. Raising it to 3072 makes every 2048-bit key a finding. |
| `usrRequirePqKex` | Boolean | `false` | `true` alerts on any host whose OpenSSH is older than 8.5, which cannot offer a post-quantum key exchange at all. |
| `usrIgnoreChecks` | String | empty | Comma-separated check IDs from the table above, any case, spaces allowed. The result line names what was ignored. |

An invalid value is refused: the monitor alerts with `Check could not run:`
and the reason, and checks nothing. That includes an ID in `usrIgnoreChecks`
that is not a real check, so a typo cannot silently ignore nothing.

## Exit behaviour

| Host state | Result |
|---|---|
| sshd is not installed | Exit 0, `No SSH server: sshd is not installed` |
| sshd is installed, but no sshd process runs and no `ssh`/`sshd` service or socket unit is active or enabled | Exit 0, `No SSH server: sshd is installed but not enabled or running` |
| SSH server on, nothing unsafe | Exit 0, `0 findings: no unsafe SSH server setting found` |
| SSH server on, one or more findings | Exit 1, `N findings:` and the IDs |
| `sshd -T` fails: invalid configuration, no host keys, not root | Exit 1, `Check could not run: sshd -T failed, ...` with sshd's own error |
| `ssh-keygen` or `awk` is missing | Exit 1, `Check could not run: ... not found in PATH` |
| An input variable is invalid | Exit 1, `Check could not run:` and the reason |
| The script dies unexpectedly, or is stopped by a signal | Exit 1 (or the signal's code), `Check failed before it could decide (...)`, printed by an EXIT trap |

Not knowing is an alert here, never a pass: a monitor that cannot read the
configuration cannot say it is safe.

## How to tell it worked

Healthy. The info lines follow the result block, where a Scripts-mode run
shows them:

    <-Start Result->
    STATUS=0 findings: no unsafe SSH server setting found
    <-End Result->
    INFO OpenSSH version: OpenSSH_9.6p1
    INFO X11Forwarding: yes
    INFO MaxAuthTries: 6
    INFO authorized keys per user: none
    INFO configured port(s): 22

Alert. The first line is the summary, then one line per finding with its
evidence, then the info lines:

    <-Start Result->
    STATUS=3 findings: PASSWORD_AUTH, WEAK_MAC, WEAK_AUTHORIZED_KEY
    <-End Result->
    <-Start Diagnostic->
    PASSWORD_AUTH: PasswordAuthentication yes
    WEAK_MAC: macs offers hmac-sha1 umac-64@openssh.com
    WEAK_AUTHORIZED_KEY: user example: RSA 1024 bits, comment 'old laptop key'
    INFO OpenSSH version: OpenSSH_9.6p1
    ...
    <-End Diagnostic->

A Match finding names the block, or who it applies to when only
`sshd -T -C` saw it:

    MATCH_OVERRIDE: Match Address 198.51.100.0/24 sets passwordauthentication yes
    MATCH_OVERRIDE: for root from 203.0.113.1, a Match block sets PermitEmptyPasswords yes

## Test order

Never a customer first.

1. One internal device.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

Run it as a **Scripts** component first and read the raw output before it
becomes a monitor.

## Known limits

- **Linux only. macOS is a follow-up.** Remote Login is switched by launchd
  and users come from Directory Services, so "is the server on" and "whose
  keys" both need their own code, and bash 3.2 lacks what this script uses.
- **Tested on Ubuntu 24.04 with OpenSSH 9.6 only**, under bash 5.2 and GNU
  bash 4.2. The older keyword names (`challengeresponseauthentication`,
  `pubkeyacceptedkeytypes`) are handled but have not run against an OpenSSH
  that prints them. No RHEL-family host has run it.
- **`sshd -T` needs `/run/sshd` on Debian and Ubuntu.** On a socket-activated
  host where the directory does not exist yet, `sshd -T` fails with `Missing
  privilege separation directory` and the monitor alerts with that text. It
  does not create the directory, because it is read-only. Whether this happens
  on a freshly booted Ubuntu 24.04 host is unverified: see Open questions.
- **Match blocks are found by reading files**, starting at
  `/etc/ssh/sshd_config`. A server started with `-f` and another file is read
  wrongly. An `Include` written inside a Match block is treated as a file of
  its own.
- **A Match override in a keyword outside the three** (keyboard-interactive,
  PermitEmptyPasswords) is found only when it applies to root or to the first
  ordinary user connecting from `203.0.113.1`. One limited to another user,
  group or address is missed.
- **`AuthenticationMethods` is judged only inside Match blocks**, and only as
  "differs from the global value". A Match block that tightens a non-`any`
  global value is reported too. The global value itself is not judged.
- **A key comment is read by `ssh-keygen -l`.** For a key line that starts
  with options (`from=...`, `command=...`), it prints the options in place of
  the comment. Comments are cut to 40 characters.
- **Authorized keys from `AuthorizedKeysCommand`, a directory service or
  certificates (`TrustedUserCAKeys`) are not seen.** Only files are read.
  `%h`, `%u` and `%%` are expanded in `AuthorizedKeysFile`; other tokens are not.
- **The key scan stops after 45 seconds**, with an info line, so home
  directories on a slow network mount cannot use up the timeout. A mount that
  hangs outright still hangs the scan until Datto stops the job; the fallback
  result block then says so.
- **GSSAPI key exchange algorithms** (`GSSAPIKexAlgorithms`, a distribution
  patch) and `HostbasedAcceptedAlgorithms` are not checked.
- **The port is the configured one** from `sshd -T`, not a socket seen
  listening.
- **A DSA host key on an OpenSSH built without DSA** is not reported:
  `ssh-keygen` cannot read it, and neither can the server.
- **"Not enabled or running" trusts systemd and `pgrep`.** An sshd started by
  another init system that is not running at that moment reads as no SSH
  server.

## Open questions

- **Level.** Not standardised; decide at save time.
- **The result keyword.** Whether Datto accepts `STATUS=` is the open question
  recorded in [`../README.md`](../README.md).
- **`/run/sshd` after a reboot.** On one internal socket-activated Ubuntu
  host, reboot, do not log in over SSH, and run this as a Scripts component.
  If it reports `Missing privilege separation directory`, the monitor needs a
  way round it before it goes wide.
- **`usrMinRsaBits` default.** 2048 now; raising it to 3072 is planned.
