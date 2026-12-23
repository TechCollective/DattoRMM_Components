<#
.SYNOPSIS
    Datto RMM Script - Avira RTP Driver - Report Version to UDF [Win]
    Writes the Avira (Datto AV) rtp driver versions and the Dropbox version to a UDF.

.DESCRIPTION
    Datto's software audit lists installed programs, not drivers, so it cannot say
    which build of the Avira real-time protection drivers a device runs. This reads
    every kernel driver whose name starts with "rtp", plus the first Dropbox install
    found, and writes one line to a UDF:

        MATCH | rtp1=1.1.2611.10207 2026-01-31 Running; rtp2=1.1.2611.10207 2026-01-31 Running | dbx=283.4.6250 | 2026-02-01

    MATCH appears only when a driver is at usrTargetVersion and Dropbox is present.
    The date after a version is the driver file's last write; the last date is the run.

    Read-only apart from the one UDF value under HKLM\SOFTWARE\CentraStage. No
    network calls. It never overwrites a UDF value it did not write, and never
    prints one, since a UDF can hold anything, including a recovery key.

    Exit codes:
      0 = STATUS=WRITTEN        (including rtp:none, rtp:error and dbx:none)
      1 = STATUS=REFUSED        (invalid input variable)
      2 = STATUS=WRITE_FAILED   (the registry write did not stick)
      3 = STATUS=FOREIGN_VALUE  (the UDF holds a value this component did not write)

.NOTES
    Category: Scripts | Script type: PowerShell | Runs as: SYSTEM
    PowerShell 5.1. Safe to re-run.
    Source: https://github.com/TechCollective/DattoRMM_Components
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$UdfKey = 'HKLM:\SOFTWARE\CentraStage'
$MaxLength = 255
# Every value this component writes starts like this.
$OwnPattern = '^(MATCH \| )?rtp[^ =:]*[=:]'

function Get-Var {
    param([string]$Name, [string]$Default = '')
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default }
    return $v.Trim()
}

function Finish {
    param([string]$Status, [string]$Detail, [int]$Code)
    if ($Code -ne 0) { [Console]::Error.WriteLine("ERROR: $Detail") }
    Write-Output "DETAIL=$Detail"
    Write-Output "STATUS=$Status"
    exit $Code
}

function Get-FileVersionText {
    param([string]$Path)
    $info = (Get-Item -LiteralPath $Path -Force).VersionInfo
    # Some vendors write "1, 2, 3, 4" or add a build label after the number.
    $text = ([string]$info.FileVersion) -replace '\s*,\s*', '.'
    if ($text -match '^\s*(\d+(\.\d+)+)') { return $Matches[1] }
    if ($info.FileMajorPart -or $info.FileMinorPart -or $info.FileBuildPart -or $info.FilePrivatePart) {
        return '{0}.{1}.{2}.{3}' -f $info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart, $info.FilePrivatePart
    }
    return 'unknown'
}

function Resolve-DriverPath {
    param([string]$PathName)
    $p = $PathName.Trim().Trim('"')
    $p = $p -replace '^\\\?\?\\', ''
    $p = $p -replace '^\\?SystemRoot(?=\\)', $env:SystemRoot.Replace('$', '$$')
    # A driver's ImagePath may also be relative to the Windows folder.
    if ($p -match '^\\?System32\\') { $p = Join-Path $env:SystemRoot $p.TrimStart('\') }
    # 32-bit PowerShell on 64-bit Windows is silently redirected from System32
    # to SysWOW64, where there are no drivers; Sysnative reaches the real one.
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        $sys32 = Join-Path $env:SystemRoot 'System32\'
        if ($p.StartsWith($sys32, [StringComparison]::OrdinalIgnoreCase)) {
            $p = Join-Path $env:SystemRoot ('Sysnative\' + $p.Substring($sys32.Length))
        }
    }
    return $p
}

# ---- Inputs ----------------------------------------------------------------

Write-Output 'Avira RTP Driver - Report Version to UDF [Win]'
Write-Output "Device: $env:COMPUTERNAME"

$udfRaw = Get-Var 'usrUdfNumber'
$target = Get-Var 'usrTargetVersion' '1.1.2611.10207'

if ($udfRaw -notmatch '^\d{1,3}$' -or [int]$udfRaw -lt 1 -or [int]$udfRaw -gt 300) {
    Finish 'REFUSED' "usrUdfNumber is required and must be a whole number from 1 to 300, got '$udfRaw'." 1
}
if ($target -notmatch '^\d+(\.\d+){1,3}$') {
    Finish 'REFUSED' "usrTargetVersion must be a version such as 1.1.2611.10207, got '$target'." 1
}
$udfName = 'Custom{0}' -f [int]$udfRaw
Write-Output "Target driver version: $target"

# ---- Drivers ---------------------------------------------------------------

$parts = @()
$atTarget = $false
$rtpText = ''
try {
    $drivers = @(Get-CimInstance -ClassName Win32_SystemDriver | Where-Object { $_.Name -like 'rtp*' } | Sort-Object Name)
    foreach ($d in $drivers) {
        $file = Resolve-DriverPath ([string]$d.PathName)
        if ($file -and (Test-Path -LiteralPath $file -PathType Leaf)) {
            $version = Get-FileVersionText $file
            $written = (Get-Item -LiteralPath $file -Force).LastWriteTime.ToString('yyyy-MM-dd')
            if ($version -eq $target) { $atTarget = $true }
            $parts += '{0}={1} {2} {3}' -f $d.Name, $version, $written, $d.State
        } else {
            $parts += '{0}=nofile {1}' -f $d.Name, $d.State
        }
        Write-Output ("Driver: {0} ({1})" -f $parts[-1], $file)
    }
    $rtpText = $(if ($parts.Count) { $parts -join '; ' } else { 'rtp:none' })
} catch {
    # Not rtp:none: that would report a device we could not read as unaffected.
    Write-Output "WARNING: could not read the drivers: $($_.Exception.Message)"
    $rtpText = 'rtp:error'
    $atTarget = $false
}

# ---- Dropbox ---------------------------------------------------------------

# ProgramW6432 is the 64-bit Program Files even from 32-bit PowerShell.
$programFiles = @(${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramFiles) | Where-Object { $_ } | Select-Object -Unique
$candidates = @($programFiles | ForEach-Object { Join-Path $_ 'Dropbox\Client\Dropbox.exe' })
$candidates += @(Get-ChildItem -Path "$env:SystemDrive\Users\*\AppData\Local\Dropbox\Client\Dropbox.exe" -Force -ErrorAction SilentlyContinue |
    Sort-Object FullName | ForEach-Object { $_.FullName })
$dropbox = $candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1

if ($dropbox) {
    try { $dbxText = 'dbx={0}' -f (Get-FileVersionText $dropbox) } catch { $dbxText = 'dbx=unknown' }
    # A per-user path would put a person's user name in the job output.
    Write-Output ("Dropbox: {0} ({1})" -f $dbxText, $(if ($dropbox -like "$env:SystemDrive\Users\*") { 'per-user install' } else { $dropbox }))
} else {
    $dbxText = 'dbx:none'
}

# ---- Result ----------------------------------------------------------------

$prefix = $(if ($atTarget -and $dropbox) { 'MATCH | ' } else { '' })
$suffix = ' | {0} | {1}' -f $dbxText, (Get-Date).ToString('yyyy-MM-dd')
# Too long: shorten the driver list, never the MATCH token, Dropbox or the date.
$room = $MaxLength - $prefix.Length - $suffix.Length
if ($rtpText.Length -gt $room) { $rtpText = $rtpText.Substring(0, $room - 3) + '...' }
$value = $prefix + $rtpText + $suffix
Write-Output "Result: $value"

$existing = ''
$key = Get-Item -LiteralPath $UdfKey -ErrorAction SilentlyContinue
if ($key) { $existing = [string]$key.GetValue($udfName, '') }
if ($existing -and $existing -notmatch $OwnPattern) {
    Finish 'FOREIGN_VALUE' "$udfName already holds a value this component did not write ($($existing.Length) characters). Nothing was changed. Choose another UDF, or clear it." 3
}

try {
    if (-not $key) { New-Item -Path $UdfKey -Force | Out-Null }
    New-ItemProperty -LiteralPath $UdfKey -Name $udfName -Value $value -PropertyType String -Force | Out-Null
    $check = [string](Get-ItemProperty -LiteralPath $UdfKey -Name $udfName).$udfName
} catch {
    Finish 'WRITE_FAILED' "Could not write ${udfName}: $($_.Exception.Message)" 2
}
if ($check -cne $value) { Finish 'WRITE_FAILED' "$udfName did not hold the value after writing." 2 }

Finish 'WRITTEN' "Wrote $udfName; Datto shows it after the agent's next check-in or audit." 0
