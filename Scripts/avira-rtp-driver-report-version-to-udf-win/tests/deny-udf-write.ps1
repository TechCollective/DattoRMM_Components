# Denies SYSTEM the right to set values under the CentraStage key, so the
# component's UDF write fails. Run last: nothing puts the right back.
$ErrorActionPreference = 'Stop'
$path = 'HKLM:\SOFTWARE\CentraStage'
$acl = Get-Acl -Path $path
$system = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-18'
$acl.AddAccessRule((New-Object System.Security.AccessControl.RegistryAccessRule($system, 'SetValue', 'Deny')))
Set-Acl -Path $path -AclObject $acl
'DENIED'
