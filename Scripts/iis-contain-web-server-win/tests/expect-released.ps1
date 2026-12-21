# Release leaves no rule whose name starts "TC Web Containment - ".
$ErrorActionPreference = 'Stop'
$left = @(Get-NetFirewallRule -PolicyStore PersistentStore | Where-Object { $_.DisplayName -like 'TC Web Containment - *' })
if ($left.Count) { Write-Output "FAIL: still present: $(($left | ForEach-Object DisplayName) -join ', ')"; exit 1 }
Write-Output 'OK: no containment rules'
