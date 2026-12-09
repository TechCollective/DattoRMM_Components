# Sets the runner to the baseline: SMBv1 off and SMB signing required, server and client.
# A real mrxsmb10 driver is disabled; a key planted by an earlier step (no ImagePath) is removed.
$ErrorActionPreference = 'Stop'
Set-SmbServerConfiguration -EnableSMB1Protocol $false -RequireSecuritySignature $true -Force
Set-SmbClientConfiguration -RequireSecuritySignature $true -Force
$mrxsmb10 = 'HKLM:\SYSTEM\CurrentControlSet\Services\mrxsmb10'
if (Test-Path $mrxsmb10) {
    if ((Get-ItemProperty $mrxsmb10).PSObject.Properties['ImagePath']) {
        Set-ItemProperty $mrxsmb10 -Name Start -Value 4 -Type DWord
    } else {
        Remove-Item $mrxsmb10 -Recurse
    }
}
'baseline set'
