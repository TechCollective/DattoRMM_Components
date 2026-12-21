# IIS - Contain Web Server [Win]

Contains an IIS web server that cannot be patched by blocking its web traffic
with Windows Firewall rules, without isolating the device. The device stays
online in Datto RMM, and Web Remote, ScreenConnect and backup agents keep
working. Built for NemesIIS (CVE-2026-142748) on Windows Server 2012 / 2012 R2,
which Microsoft does not patch, but it applies to any IIS server.

> **Status: Not Validated.** Written 2026-12-21 and tested in CI on a GitHub
> Windows Server runner only. It has not yet run on a real Server 2012 R2 host
> or against real remote traffic (the Tier 2 steps in `test.json`).

## Why not Datto's isolation

Datto RMM's **Isolate Device from Network [WIN]** is meant to keep the agent
reachable, but on at least one Server 2012 R2 host it cut the agent off too, so
the device dropped offline and the **Revert Device Isolation [WIN]** job could
never reach it. This component changes much less: it adds three firewall
rules at most, and touches nothing the agent needs.

Containment is not a fix. Unpatchable IIS servers still need to be removed,
replaced or upgraded. This buys time.

## What it does

It only adds or removes Windows Firewall rules, all named
`TC Web Containment - ...` and grouped as `TC Web Containment`. No service,
profile, other rule or setting is changed, and it makes no network call.

- **Inbound** (Contain): one rule blocking TCP **80**, **443**, every port an
  IIS site is bound to (read from `applicationHost.config`), and
  `usrExtraPorts`. Windows Firewall block rules beat allow rules, so this holds
  even where another rule allows the same port. `usrScope` decides who is
  blocked: everyone, or only addresses outside the private (RFC 1918) and
  link-local ranges.
- **Outbound** (Contain, `usrOutbound` = Yes): a rule per `w3wp.exe` (64- and
  32-bit) blocking the IIS worker process from addresses outside the private
  ranges, so a compromised site cannot fetch a payload. LAN databases and
  services stay reachable.
- **Check** reports whether IIS and ASP.NET are installed, which ports the
  sites listen on, and whether the rules are present and enforced. **Check is
  read-only** (apart from the optional UDF).
- **Release** removes every rule named `TC Web Containment - ...`, including the
  `TC Web Containment - Block inbound web` rule the isolation-restore tool adds
  when it brings an IIS server back from isolation.

Contain on a device without IIS does nothing. Contain on a device already
contained replaces the rules, so a re-run picks up new site bindings.

After adding the rules it checks they are **enforced**: if Windows Firewall is
off for a profile in use, or Group Policy tells the firewall to ignore local
rules, the rules exist but do nothing, and the component says so and exits 2.
It does not turn the firewall on itself: on a server that has run with the
firewall off, that would block every inbound service, not only the web.

## Installing it in Datto

Automation → Components → New Component.

| Field | Value |
|---|---|
| Name | IIS - Contain Web Server [Win] |
| Description | Firewall-blocks inbound web traffic to IIS and w3wp.exe internet access, so an unpatchable server stays monitored. Check only reports. |
| Category | **Scripts** |
| Script type | PowerShell |
| Target OS | Windows |
| Level | *not standardised yet — decide at save time* |
| Timeout | 600 seconds |
| Attachments | None |

Paste the whole of `iis-contain-web-server-win.ps1` as the script body, then add
the input variables below. Or import the `.cpt` that CI builds from
`component.json`.

## Input variables

| Name | Type | Default | Safe range / notes |
|---|---|---|---|
| `usrMode` | Selection | Check | Check (report only), Contain, Release. |
| `usrScope` | Selection | All sources | All sources, or Internet only. **Internet only** keeps LAN users working, but anything that reaches IIS through a proxy, load balancer or VPN concentrator on the LAN arrives from a private address and is **not** blocked. Use All sources unless LAN users need the site. |
| `usrOutbound` | Selection | Yes | Yes blocks `w3wp.exe` from the internet. Set No only if a site must call an external API; the inbound block still applies. |
| `usrExtraPorts` | String | blank | TCP ports separated by commas, 1-65535 (e.g. `8530,8531` for WSUS). Anything else is refused. 80, 443 and IIS site ports are always included. |
| `usrUdfNumber` | String | blank | 1-300, or blank for no UDF. Writes e.g. `IIS CONTAINED 80,443 2026-12-21`, `IIS NOT CONTAINED`, `IIS RELEASED`, `IIS NOT INSTALLED`, `IIS CONTAINMENT INEFFECTIVE`, with the date. |

No customer-specific value is hardcoded. An invalid value is refused with exit 1
before anything changes.

## Exit behaviour

| Exit | STATUS | Meaning |
|---|---|---|
| 0 | `CONTAINED` | Rules are in place and enforced. |
| 0 | `NOT_CONTAINED` | Check: IIS is installed and not contained. |
| 0 | `NOT_INSTALLED` | IIS is not installed. Nothing changed. |
| 0 | `RELEASED` / `NOTHING_TO_RELEASE` | Release: rules removed, or there were none. |
| 1 | `REFUSED` | An input variable was invalid. Nothing changed. |
| 2 | `INEFFECTIVE` | Rules exist but the firewall is off for a profile in use, or Group Policy ignores local rules. |
| 2 | `FAILED` | A firewall call failed, or the rules did not reach the active policy. |
| 2 | `UNSUPPORTED` | No NetSecurity module: older than Windows Server 2012 / Windows 8. |

The last line of output is always one `STATUS=` line.

## How to tell it worked

A successful Contain prints the IIS state, the ports found, then:

    Blocked inbound TCP 80, 443 from all sources.
    Blocked C:\Windows\system32\inetsrv\w3wp.exe from reaching addresses outside the private ranges.
    Contained. The Datto agent and remote support are not affected.
    STATUS=CONTAINED

Then check from **another** machine: browsing to the site fails (from the LAN
too, with All sources), and the device is still online in Datto RMM. The
firewall does not filter traffic from the server to itself, so browsing on
the server proves nothing.

## Test order

Never a customer first.

1. One internal device with IIS.
2. One site, one device in it, with the job scoped to that device.
3. Wider, only after the first two.

## Known limits

- **It does not fix NemesIIS.** A request that reaches IIS can still exploit
  it, so anything allowed in (LAN users with Internet only, a fronting proxy)
  can still attack the server.
- **It blocks everything on those ports, not only IIS.** On 443 that includes
  RD Gateway, SSTP VPN and anything else using HTTP.sys on that port.
- **The outbound rule covers `w3wp.exe` only.** A payload that has already
  started another process (`cmd.exe`, `powershell.exe`) is not covered by it.
  A server that may already be compromised needs investigating, not containing.
- **It does not look for compromise.** Hunt first on any server that was
  exposed before containment.
- **Not yet run on Windows Server 2012 R2** (PowerShell 4.0). The code avoids
  anything newer than PowerShell 3.0 and the NetSecurity module, which 2012 R2
  has, but that is unconfirmed until the Tier 2 step runs.

## Open questions

- Component **Level**: not standardised yet.
