# Exactly one inbound containment rule, blocking 80, 443 and 8081 from any
# address, and at least one outbound rule on w3wp.exe. No duplicates.
$ErrorActionPreference = 'Stop'
$all = @(Get-NetFirewallRule -PolicyStore PersistentStore | Where-Object { $_.DisplayName -like 'TC Web Containment - *' })
$in  = @($all | Where-Object { $_.DisplayName -eq 'TC Web Containment - Block inbound web' })
$out = @($all | Where-Object { $_.DisplayName -like 'TC Web Containment - Block IIS worker outbound*' })
if ($in.Count -ne 1) { Write-Output "FAIL: $($in.Count) inbound rules, expected 1"; exit 1 }
if ("$($in[0].Action)" -ne 'Block' -or "$($in[0].Direction)" -ne 'Inbound' -or $in[0].Group -ne 'TC Web Containment') {
    Write-Output "FAIL: inbound rule is $($in[0].Action) $($in[0].Direction) in group '$($in[0].Group)'"; exit 1
}
$ports = @(($in[0] | Get-NetFirewallPortFilter).LocalPort)
foreach ($p in '80', '443', '8081') {
    if ($ports -notcontains $p) { Write-Output "FAIL: port $p not blocked (rule has $($ports -join ','))"; exit 1 }
}
$remote = @(($in[0] | Get-NetFirewallAddressFilter).RemoteAddress)
if (($remote -join ',') -ne 'Any') { Write-Output "FAIL: inbound remote address is $($remote -join ',')"; exit 1 }
if (-not $out.Count) { Write-Output 'FAIL: no outbound rule'; exit 1 }
$apps = @($out | Get-NetFirewallApplicationFilter | ForEach-Object { $_.Program })
if (-not ($apps | Where-Object { $_ -match 'inetsrv\\w3wp\.exe$' })) { Write-Output "FAIL: outbound rule programs: $($apps -join ',')"; exit 1 }
if ($all.Count -ne 1 + $out.Count) { Write-Output "FAIL: $($all.Count) containment rules in total, expected $(1 + $out.Count)"; exit 1 }
Write-Output "OK: inbound $($ports -join ',') from Any; $($out.Count) outbound rule(s)"
