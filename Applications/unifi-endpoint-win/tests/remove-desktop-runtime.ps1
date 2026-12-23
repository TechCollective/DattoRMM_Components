# Test only, on a throwaway runner: leave the machine without any .NET Desktop
# Runtime, the state in which UniFi Endpoint 4.x cannot start.
$ErrorActionPreference = 'Stop'
Stop-Service -Name 'Identity Standard Service' -Force -ErrorAction SilentlyContinue

# Runtimes registered by Microsoft's installer go through that installer, or a
# later /install would see them as already present and do nothing.
$keys = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
foreach ($e in @(Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -like 'Microsoft Windows Desktop Runtime*' -and $_.BundleCachePath })) {
    Write-Output "Uninstalling $($e.DisplayName)"
    $p = Start-Process -FilePath $e.BundleCachePath -ArgumentList '/uninstall', '/quiet', '/norestart' -Wait -PassThru
    Write-Output "Exit code $($p.ExitCode)"
}
# A Visual Studio or SDK install shares the same MSIs and keeps them registered.
foreach ($e in @(Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -like 'Microsoft Windows Desktop Runtime*' -and $_.PSChildName -like '{*}' -and $_.WindowsInstaller -eq 1 })) {
    Write-Output "Removing MSI $($e.DisplayName)"
    $p = Start-Process -FilePath msiexec.exe -ArgumentList '/x', $e.PSChildName, '/qn', '/norestart', 'IGNOREDEPENDENCIES=ALL' -Wait -PassThru
    Write-Output "Exit code $($p.ExitCode)"
}
$dir = Join-Path $env:ProgramFiles 'dotnet\shared\Microsoft.WindowsDesktop.App'
if (Test-Path $dir) { Remove-Item -Path $dir -Recurse -Force }
if (Test-Path $dir) { Write-Output 'Desktop Runtime still present'; exit 1 }
Write-Output 'Desktop Runtime absent'
