# Sets the runner to the baseline: Remote Desktop off, NLA required, security layer TLS, no Group Policy value.
$ErrorActionPreference = 'Stop'
$policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
if (Test-Path $policy) {
    Remove-ItemProperty $policy -Name fDenyTSConnections, UserAuthentication, SecurityLayer -ErrorAction SilentlyContinue
}
$terminalServer = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
Set-ItemProperty $terminalServer -Name fDenyTSConnections -Value 1 -Type DWord
Set-ItemProperty "$terminalServer\WinStations\RDP-Tcp" -Name UserAuthentication -Value 1 -Type DWord
Set-ItemProperty "$terminalServer\WinStations\RDP-Tcp" -Name SecurityLayer -Value 2 -Type DWord
'baseline set'
