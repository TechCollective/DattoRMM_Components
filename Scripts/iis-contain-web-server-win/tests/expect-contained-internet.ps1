# Internet only: the inbound rule names six IPv4 ranges plus IPv6 global
# unicast, none of them a private range, and covers the extra port 8443.
$ErrorActionPreference = 'Stop'
$in = @(Get-NetFirewallRule -PolicyStore PersistentStore | Where-Object { $_.DisplayName -eq 'TC Web Containment - Block inbound web' })
if ($in.Count -ne 1) { Write-Output "FAIL: $($in.Count) inbound rules, expected 1"; exit 1 }
$ports = @(($in[0] | Get-NetFirewallPortFilter).LocalPort)
if ($ports -notcontains '8443') { Write-Output "FAIL: 8443 not blocked (rule has $($ports -join ','))"; exit 1 }
$remote = @(($in[0] | Get-NetFirewallAddressFilter).RemoteAddress)
if ($remote -contains 'Any') { Write-Output 'FAIL: rule still applies to Any'; exit 1 }
if ($remote -notcontains '2000::/3') { Write-Output "FAIL: no IPv6 global range ($($remote -join ','))"; exit 1 }
if ($remote.Count -ne 7) { Write-Output "FAIL: $($remote.Count) remote ranges, expected 7 ($($remote -join ','))"; exit 1 }
$private = @($remote | Where-Object { $_ -like '10.*' -or $_ -like '192.168.*' -or $_ -like '172.16.*' })
if ($private.Count) { Write-Output "FAIL: a private range is blocked: $($private -join ',')"; exit 1 }
Write-Output "OK: $($remote.Count) remote ranges, ports $($ports -join ',')"
