# Monitors

Datto RMM **monitor** components — components that report a condition rather
than doing something and finishing.

Named `[Subject] - [Condition watched]`, the condition a noun phrase describing
what is wrong when it alerts: `Veeam - Last Successful Backup Age [Win]`. Every
name ends with the OS tags it genuinely supports.

A Datto monitor has exactly two states: exit `0` healthy, exit `1` alert. There
is no warning tier — that is a Nagios concept and it does not survive the
translation. A monitor emits exactly one result block on every path, including
unexpected death; a script that exits non-zero with nothing on stdout renders as
an alert with no text in it.

**Category is permanent.** Datto will not let you change a component's category
after it is saved as a Monitor. Decide before the first save.

One folder per component. See [`../CONTRIBUTING.md`](../CONTRIBUTING.md).

## What is here

| Component | Folder | Status |
|---|---|---|
| `APT - Package Lists Failing to Update [Lin]` | [`apt-package-lists-failing-to-update-lin`](apt-package-lists-failing-to-update-lin) | Not validated — written, not yet run for real |
| `APT - Update Available for Package [Lin]` | [`apt-update-available-for-package-lin`](apt-update-available-for-package-lin) | Not validated — imported, unreviewed |
| `Active Directory - Domain Trust Secure Channel [Win]` | [`active-directory-domain-trust-secure-channel-win`](active-directory-domain-trust-secure-channel-win) | Not validated — imported, unreviewed. **Cannot currently alert** |
| `BitLocker - Not Using AES-256 [Win]` | [`bitlocker-not-using-aes-256-win`](bitlocker-not-using-aes-256-win) | Not validated — written, not yet run for real |
| `Connection Health - Ping Targets Not Responding [Lin]` | [`connection-health-ping-targets-not-responding-lin`](connection-health-ping-targets-not-responding-lin) | Not validated — written and reviewed, not yet run for real |
| `Connection Health - Ping Targets Not Responding [Win]` | [`connection-health-ping-targets-not-responding-win`](connection-health-ping-targets-not-responding-win) | Not validated — written and reviewed, not yet run on Windows |
| `BitLocker - Drive Not Encrypted Or No Recovery Key [Win]` | [`bitlocker-drive-not-encrypted-or-no-recovery-key-win`](bitlocker-drive-not-encrypted-or-no-recovery-key-win) | Not validated — written, not yet run for real |
| `Disk Health - SMART Failure Detected [Mac] [Lin]` | [`disk-health-smart-failure-detected-mac-lin`](disk-health-smart-failure-detected-mac-lin) | Not validated — written, not yet run for real |
| `Disk Space - Free Space Below Threshold [Lin]` | [`disk-space-free-space-below-threshold-lin`](disk-space-free-space-below-threshold-lin) | Not validated — written and reviewed, not yet run for real |
| `Docker - Container Health and Resource Usage [Lin]` | [`docker-container-health-and-resource-usage-lin`](docker-container-health-and-resource-usage-lin) | Not validated — written and reviewed, not yet run for real |
| `Docker - Containers Differ From Expected [Lin]` | [`docker-containers-differ-from-expected-lin`](docker-containers-differ-from-expected-lin) | Not validated — see its README |
| `Docker - Image Updates Not Applied [Lin]` | [`docker-image-updates-not-applied-lin`](docker-image-updates-not-applied-lin) | Not validated — written, not yet run for real |
| `Docker Images monitor [Lin]` | [`docker-images-monitor-lin`](docker-images-monitor-lin) | Not validated — see its README |
| `Docker - Newer Image Versions Available [Lin]` | [`docker-newer-image-versions-available-lin`](docker-newer-image-versions-available-lin) | Not validated — written, not yet run for real |
| `Docker - Services Not Responding [Lin]` | [`docker-services-not-responding-lin`](docker-services-not-responding-lin) | Not validated — written, not yet run for real |
| `FileVault - Disk Not Encrypted Or No Recovery Key [Mac]` | [`filevault-disk-not-encrypted-or-no-recovery-key-mac`](filevault-disk-not-encrypted-or-no-recovery-key-mac) | Not validated — written, not yet run for real |
| `NTLM - NTLMv1 Allowed [Win]` | [`ntlm-ntlmv1-allowed-win`](ntlm-ntlmv1-allowed-win) | Not validated — written, not yet run for real |
| `OS - End Of Support Reached Or Near [Mac] [Lin]` | [`os-end-of-support-reached-or-near-mac-lin`](os-end-of-support-reached-or-near-mac-lin) | Not validated — written, not yet run for real |
| `OS - End Of Support Reached Or Near [Win]` | [`os-end-of-support-reached-or-near-win`](os-end-of-support-reached-or-near-win) | Not validated — written, not yet run for real |
| `RDP - Enabled Without NLA Or TLS [Win]` | [`rdp-enabled-without-nla-or-tls-win`](rdp-enabled-without-nla-or-tls-win) | Not validated — written, not yet run for real |
| `SChannel - Legacy Protocols Or Ciphers Enabled [Win]` | [`schannel-legacy-protocols-or-ciphers-enabled-win`](schannel-legacy-protocols-or-ciphers-enabled-win) | Not validated — written, not yet run for real |
| `SMB - Legacy Settings Enabled [Win]` | [`smb-legacy-settings-enabled-win`](smb-legacy-settings-enabled-win) | Not validated — written, not yet run for real |
| `SSH Server - Unsafe Configuration [Lin]` | [`ssh-server-unsafe-configuration-lin`](ssh-server-unsafe-configuration-lin) | Not validated — written, not yet run for real |
| `Time Sync - Clock Offset Exceeds Threshold [Lin]` | [`time-sync-clock-offset-exceeds-threshold-lin`](time-sync-clock-offset-exceeds-threshold-lin) | Not validated — rewritten, run on one machine, not yet on a client device |
| `Unattended Upgrades - Not Running [Lin]` | [`unattended-upgrades-not-running-lin`](unattended-upgrades-not-running-lin) | Not validated — imported, unreviewed. **Alert text is unusable** |
| `UniFi Endpoint - Version Behind Latest [Win]` | [`unifi-endpoint-version-behind-latest-win`](unifi-endpoint-version-behind-latest-win) | Not validated — not yet run on a device through Datto |
| `UniFi OS Server - Service Down or Update Unfinished [Lin]` | [`unifi-os-server-service-down-or-update-unfinished-lin`](unifi-os-server-service-down-or-update-unfinished-lin) | Not validated — written, not yet run for real |

Nothing here is validated. *Validated* is a second person's call, after the
component has run somewhere real — never set in the same change that writes it.

Read a component's README before targeting it at anything. Each one carries a
`Known limits` section listing its unfixed defects.

Empty categories elsewhere in this repository mean nothing has been created or
changed there since the rule took effect — not that we have no components of
that kind. Datto is authoritative for what exists.

## Where the three result keywords come from

These components disagree about the result payload key: the imported ones emit
`Alert=` or `Status=`, the newer ones emit `STATUS=`. Our monitor contract says
`STATUS=`. Which one Datto's parser actually accepts is an open question on
every README here, and it is the first thing to settle on the next script-mode
test run.
