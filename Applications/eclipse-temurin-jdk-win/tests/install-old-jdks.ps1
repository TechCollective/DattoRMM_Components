<#
    Test fixture: installs an older Temurin JDK 21 for the component to update,
    and a Temurin JDK 17 it must leave alone.
#>
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$base = 'https://github.com/adoptium'
$msis = @(
    "$base/temurin21-binaries/releases/download/jdk-21.0.11%2B10/OpenJDK21U-jdk_x64_windows_hotspot_21.0.11_10.msi",
    "$base/temurin17-binaries/releases/download/jdk-17.0.16%2B8/OpenJDK17U-jdk_x64_windows_hotspot_17.0.16_8.msi"
)
foreach ($url in $msis) {
    $msi = Join-Path $env:TEMP ($url -split '/')[-1]
    Invoke-WebRequest -Uri $url -OutFile $msi -UseBasicParsing
    $process = Start-Process msiexec.exe -Wait -PassThru -ArgumentList "/i `"$msi`" /qn /norestart"
    if ($process.ExitCode -ne 0) { Write-Output "msiexec $($process.ExitCode) for $url"; exit 1 }
    Write-Output "Installed $(($url -split '/')[-1])"
}
