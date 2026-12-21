# Test fixture: give the runner a real IIS with ASP.NET, a site bound to an
# extra port, and Windows Firewall switched on for every profile.
$ErrorActionPreference = 'Stop'
$r = Install-WindowsFeature Web-Server, Web-Asp-Net45
if (-not $r.Success) { Write-Output "Install-WindowsFeature failed: $($r.ExitCode)"; exit 1 }
$appcmd = Join-Path $env:SystemRoot 'System32\inetsrv\appcmd.exe'
& $appcmd set site /site.name:"Default Web Site" "/+bindings.[protocol='http',bindingInformation='*:8081:']"
if ($LASTEXITCODE -ne 0) { Write-Output "appcmd failed: $LASTEXITCODE"; exit 1 }
Set-NetFirewallProfile -All -Enabled True
Write-Output "IIS ready: W3SVC $((Get-Service W3SVC).Status)"
