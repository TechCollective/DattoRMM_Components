# needrestart - Configure Service Restart Exclusions [Lin]

A Datto RMM script component for Debian and Ubuntu hosts. It writes one
`needrestart` configuration file so that needrestart does not restart a list
of services on its own after a library upgrade.

> **Status: Not Validated.** Written 2026-12-14. Tested on a CI runner and in
> an Ubuntu 24.04 container with the real `needrestart` 3.6 package: the file
> loads, and its patterns match the intended unit names. It has not been run
> through a Datto agent, and no real unattended upgrade has been watched with
> it in place.

## Why it exists

On Ubuntu, `needrestart` runs after every apt upgrade, including unattended
ones, and restarts services that still use an upgraded library. For most
services that is right. For a few, a restart at an arbitrary moment does harm:

- it kills work that cannot resume. On one of our hosts it restarted UniFi OS
  Server's updater in the middle of a major update and left the server down
  for more than a day (see the
  [UniFi OS Server monitor](../../Monitors/unifi-os-server-service-down-or-update-unfinished-lin/README.md));
- it takes down everything the service hosts, such as every container under a
  container runtime;
- it cuts off the way in to a remote host.

## What it does

It writes `/etc/needrestart/conf.d/50-tc-no-auto-restart.conf`, root-owned,
mode 644, with a marker line and one line per name in `usrServices`:

```perl
$nrconf{override_rc}{qr(^uosserver)} = 0;
```

`override_rc` is needrestart's own per-service override; `0` means "do not
restart this one". Each name is a prefix, so `uosserver` covers
`uosserver.service` and `uosserver-updater.service`. needrestart reads its
configuration on every run, so nothing needs reloading.

- The new file is checked with `perl -c` before it is moved into place. A
  file that does not parse is never left in `conf.d`, where it would break
  needrestart and the apt hook that calls it.
- A second run with the same list changes nothing. A different list replaces
  the file.
- A file at that path without the marker line is someone else's. It is not
  replaced and not removed: the run exits 1.
- A host without needrestart (no `needrestart` command and no
  `/etc/needrestart`) is left untouched, so it is safe to target every Linux
  host. A host that gets needrestart later needs another run.

That file is the only thing it changes. It restarts nothing, changes no other
needrestart setting and makes no network call.

### The default list

| Prefix | Why |
|---|---|
| `uosserver` | UniFi OS Server and its updater: a restart in the middle of an update leaves the server down. |
| `docker`, `containerd`, `podman` | Restarting a container runtime restarts every container on the host. needrestart's stock configuration already excludes `docker`; it is listed so the exclusion does not depend on that file. |
| `cagent` | The Datto RMM agent. Restarting it kills the running job, which may be the upgrade that triggered needrestart. |
| `wg-quick@` | WireGuard tunnels: a restart can cut off the only way in. |

needrestart's stock configuration already excludes more, among them display
managers, network managers, `openvpn`, `libvirt`, `systemd-logind` and
`unattended-upgrades`. This component adds to that list and never shortens it.

### The trade-off

**An excluded service keeps running on the old library after a security
upgrade, until something restarts it.** needrestart still lists it as needing
a restart; it just does not do it. Plan those restarts for a quiet time, or
let the next reboot do it. Keep the list short for that reason: add a service
only when an unplanned restart of it is worse than a delayed one.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | `needrestart - Configure Service Restart Exclusions [Lin]` |
| Description | Writes one needrestart config file so it does not restart the listed services on its own after a library upgrade. Changes nothing else. |
| Category | **Scripts** |
| Script type | Shell (Unix) |
| Target OS | Linux |
| Level | *not standardised yet — decide at save time* |
| Timeout | 120 seconds |
| Attachments | none |

Paste the whole of `needrestart-configure-service-restart-exclusions-lin.sh`
as the script body, then add the input variables below.

To cover every Linux host, and hosts that get needrestart later, run it as a
recurring job against a filter of all Linux devices. A repeat run on a host
that already has the file changes nothing.

## Input variables

No customer-specific value is hardcoded.

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrMode` | Selection | Apply | **Apply** writes the file. **Report** says what Apply would do and changes nothing. **Remove** deletes the file this component wrote. |
| `usrServices` | String | `uosserver docker containerd podman cagent wg-quick@` | Service name prefixes, separated by spaces or commas; at most 50. Letters, digits and `@ _ . : -` only. The list replaces the previous one; it does not add to it. |

An invalid value makes it refuse to run: exit 1, `STATUS=REFUSED`, naming the
variable. Nothing is changed. An empty `usrServices` is invalid; use Remove to
take the file away.

## Exit behaviour

The first line of output is the summary. The last is `STATUS=<keyword>`.

| Exit | STATUS | Meaning |
|---|---|---|
| 0 | `APPLIED` | The file was written or replaced. |
| 0 | `UNCHANGED` | The file already says this. |
| 0 | `REPORT` | Report mode: what Apply would do. Nothing changed. |
| 0 | `REMOVED` | Remove mode: the file was deleted, or was not there. |
| 0 | `NOT_INSTALLED` | needrestart is not on this host. Nothing done. |
| 1 | `REFUSED` | An invalid input, not run as root, or the file is not this component's. Nothing changed. |
| 1 | `FAILED` | The file could not be written or did not pass `perl -c`, or the script stopped early. The previous file, if any, is as it was. |

## How to tell it worked

    needrestart will leave 6 service prefix(es) alone: wrote /etc/needrestart/conf.d/50-tc-no-auto-restart.conf.

On the host, `sudo needrestart -r l` lists what needs a restart without
restarting anything; the excluded services are no longer among those it would
restart. On a UniFi OS Server host, the monitor's status stops saying
`needrestart is installed and nothing under /etc/needrestart stops it
restarting uosserver services`.

## Test order

Never a customer first.

0. The pull request's "Component tests" check, green.
1. One internal host, in Report mode, then Apply. Read the file.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

## Known limits

- **Debian and Ubuntu's needrestart only.** RHEL-family hosts have no
  needrestart and are reported as not installed.
- **It stops needrestart, nothing else.** A reboot, a person, or a package's
  own post-install script can still restart these services.
- **The Datto agent's service name is assumed** to start with `cagent`. A
  prefix that matches nothing is harmless, but then the agent is not covered.
- **A hand-made exclusion file is left alone**, including the
  `50-uosserver.conf` the monitor's README suggests. Both files can be in
  place together.
- Needs bash 4 or later and `perl`, which needrestart itself requires.
  Tested on Ubuntu 24.04 only.

## Open questions

- **Component Level** (access tier) is not standardised. `component.json`
  carries the scaffold's `1`; decide at save time and record it here.
- **Is the default list right?** Each entry trades an unplanned restart for a
  delayed security fix. Databases and web servers are left out on purpose.
- **The Datto agent's unit name** on our hosts: confirm it with
  `systemctl list-units | grep -i cag`.
- **Datto's UID** goes into `component.json` in a follow-up pull request after
  the import.
