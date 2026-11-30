<#
.SYNOPSIS
    Datto RMM Application - Eclipse Temurin JDK [Win]

.DESCRIPTION
    Brings an MSI-installed Eclipse Temurin JDK up to a minimum version, within
    its own major version only.

    The major version is the first field of usrMinimumVersion. Only Temurin JDK
    installs of that major are looked at. Other majors, Temurin JREs and other
    vendors' Java are never touched.

      * At or above the minimum: no change, no download.
      * Below it: installs the latest Temurin GA release of the same major from
        the Adoptium API, after checking the MSI's SHA-256 and its Authenticode
        signature.
      * Not installed: no change, unless usrInstallIfMissing is true.

    Never reboots and never stops a running Java process.

    Exit codes: 0 = nothing to do, updated or installed. 1 = bad input or any
    failure. Every run ends with one STATUS= line (see the README).
#>
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # the progress bar makes Invoke-WebRequest many times slower

function Exit-With {
    param([string]$Status, [int]$Code, [string]$Message)
    if ($Message) { Write-Output $Message }
    Write-Output "STATUS=$Status"
    exit $Code
}

# '21.0.13.1+2', 'jdk-21.0.13.1+2' or '21.0.13.1+2-LTS' -> @{ Nums = 21,0,13,1; BuildNum = 2 }, or $null.
function ConvertTo-JavaVersion {
    param([string]$Text)
    if ("$Text".Trim() -notmatch '^(?:jdk-)?(\d+(?:\.\d+){0,5})(?:\+(\d+))?(?:-[A-Za-z]+)?$') { return $null }
    $build = 0
    if ($Matches[2]) { $build = [int]$Matches[2] }
    return @{ Nums = @($Matches[1].Split('.') | ForEach-Object { [int]$_ }); BuildNum = $build; Text = $Matches[0] -replace '^jdk-' }
}

# -1, 0 or 1. Missing fields count as 0, so 21.0.13+9 is below 21.0.13.1+2.
function Compare-JavaVersion {
    param($A, $B)
    for ($i = 0; $i -lt [Math]::Max($A.Nums.Count, $B.Nums.Count); $i++) {
        $x = 0; if ($i -lt $A.Nums.Count) { $x = $A.Nums[$i] }
        $y = 0; if ($i -lt $B.Nums.Count) { $y = $B.Nums[$i] }
        if ($x -ne $y) { return [Math]::Sign($x - $y) }
    }
    return [Math]::Sign($A.BuildNum - $B.BuildNum)
}

# Every MSI-registered Temurin JDK of the given major, from both registry views.
function Get-TemurinJdk {
    param([int]$Major)
    $found = @()
    foreach ($viewName in 'Registry64', 'Registry32') {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', [Microsoft.Win32.RegistryView]::$viewName)
        $uninstall = $base.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
        if (-not $uninstall) { continue }
        foreach ($name in $uninstall.GetSubKeyNames()) {
            $key = $uninstall.OpenSubKey($name)
            $display = [string]$key.GetValue('DisplayName')
            if ($display -notmatch "^Eclipse Temurin JDK with Hotspot $Major\b") { continue }
            # The JDK's own release file is the version of record; the display name is the fallback.
            $version = $null
            $location = [string]$key.GetValue('InstallLocation')
            $releaseFile = if ($location) { Join-Path $location 'release' }
            if ($releaseFile -and (Test-Path -LiteralPath $releaseFile)) {
                $line = Get-Content -LiteralPath $releaseFile | Where-Object { $_ -match '^JAVA_RUNTIME_VERSION="([^"]+)"' } | Select-Object -First 1
                if ($line -match '"([^"]+)"') { $version = ConvertTo-JavaVersion $Matches[1] }
            }
            if (-not $version -and $display -match 'Hotspot (\S+)') { $version = ConvertTo-JavaVersion $Matches[1] }
            $found += [pscustomobject]@{ DisplayName = $display; Version = $version; Is32Bit = ($viewName -eq 'Registry32') }
        }
    }
    return $found
}

try {
    # ---- Input -----------------------------------------------------------
    $minimum = ConvertTo-JavaVersion $env:usrMinimumVersion
    if (-not $minimum) {
        Exit-With 'FAILED' 1 "usrMinimumVersion '$env:usrMinimumVersion' is not a Java version such as 21.0.13.1+2."
    }
    $major = $minimum.Nums[0]
    $installIfMissing = "$env:usrInstallIfMissing".Trim().ToLower()
    if (-not $installIfMissing) { $installIfMissing = 'false' }
    if ($installIfMissing -notin 'true', 'false') {
        Exit-With 'FAILED' 1 "usrInstallIfMissing '$env:usrInstallIfMissing' must be true or false."
    }

    # A 32-bit agent on 64-bit Windows reports x86 here; ARCHITEW6432 has the real one.
    $osArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    $apiArch = @{ AMD64 = 'x64'; ARM64 = 'aarch64' }[$osArch]
    if (-not $apiArch) { Exit-With 'FAILED' 1 "Unsupported Windows architecture '$osArch'." }

    Write-Output "Minimum: Temurin JDK $major at $($minimum.Text) or newer"

    # ---- Detect ----------------------------------------------------------
    $installed = @(Get-TemurinJdk -Major $major)
    foreach ($jdk in $installed) {
        Write-Output "Detected: $($jdk.DisplayName)"
        if (-not $jdk.Version) { Exit-With 'FAILED' 1 "Could not read the version of '$($jdk.DisplayName)'." }
    }
    $behind = @($installed | Where-Object { (Compare-JavaVersion $_.Version $minimum) -lt 0 })

    if ($installed.Count -eq 0 -and $installIfMissing -eq 'false') {
        Exit-With 'NOT_INSTALLED' 0 "No Temurin JDK $major is installed. Nothing changed (usrInstallIfMissing is false)."
    }
    if ($installed.Count -gt 0 -and $behind.Count -eq 0) {
        Exit-With 'UP_TO_DATE' 0 'Already at or above the minimum. No download needed.'
    }
    # The Adoptium installer for this machine is 64-bit and does not replace a 32-bit JDK.
    $behind32 = @($behind | Where-Object { $_.Is32Bit })
    if ($behind32.Count -gt 0) {
        Exit-With 'FAILED' 1 "A 32-bit Temurin JDK $major is below the minimum and this component does not update 32-bit installs: $($behind32[0].DisplayName)"
    }

    # ---- Find the latest release of this major ---------------------------
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $api = "https://api.adoptium.net/v3/assets/latest/$major/hotspot?image_type=jdk&vendor=eclipse&os=windows&architecture=$apiArch"
    $asset = @(Invoke-RestMethod -Uri $api -UseBasicParsing -TimeoutSec 60) | Where-Object { $_.binary.installer.link } | Select-Object -First 1
    if (-not $asset) { Exit-With 'FAILED' 1 "Adoptium lists no Temurin JDK $major MSI for Windows $apiArch." }
    $latest = ConvertTo-JavaVersion $asset.version.openjdk_version
    if (-not $latest -or $latest.Nums[0] -ne $major) {
        Exit-With 'FAILED' 1 "Adoptium returned an unexpected version '$($asset.version.openjdk_version)'."
    }
    Write-Output "Latest Temurin JDK $major for Windows ${apiArch}: $($latest.Text)"
    if ((Compare-JavaVersion $latest $minimum) -lt 0) {
        Exit-With 'FAILED' 1 "The latest available release $($latest.Text) is below the minimum $($minimum.Text). Nothing changed."
    }

    # ---- Download and verify ---------------------------------------------
    $work = Join-Path $env:TEMP "temurin-jdk-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $work | Out-Null
    try {
        $msi = Join-Path $work 'temurin-jdk.msi'
        Write-Output "Downloading $($asset.binary.installer.name)"
        Invoke-WebRequest -Uri $asset.binary.installer.link -OutFile $msi -UseBasicParsing -TimeoutSec 1200

        $hash = (Get-FileHash -LiteralPath $msi -Algorithm SHA256).Hash
        if ($hash -ne $asset.binary.installer.checksum) {
            Exit-With 'FAILED' 1 'The downloaded MSI does not match the SHA-256 Adoptium publishes. Nothing installed.'
        }
        $signature = Get-AuthenticodeSignature -LiteralPath $msi
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '\bO="?Eclipse(\.org)? Foundation\b') {
            Exit-With 'FAILED' 1 "The downloaded MSI is not validly signed by the Eclipse Foundation (status $($signature.Status), signer $($signature.SignerCertificate.Subject)). Nothing installed."
        }
        Write-Output "Checksum matches. Signature valid: $($signature.SignerCertificate.Subject)"

        # ---- Install -----------------------------------------------------
        # No ADDLOCAL: an upgrade keeps the features the existing install chose.
        $logDir = Join-Path $env:ProgramData '_automation\EclipseTemurinJDK'
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        $log = Join-Path $logDir "msiexec-jdk$major.log"
        $process = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -Wait -PassThru `
            -ArgumentList "/i `"$msi`" /qn /norestart /l*v `"$log`""
        Write-Output "Install exit code: $($process.ExitCode)"
        if ($process.ExitCode -notin 0, 3010) {
            Exit-With 'FAILED' 1 "msiexec failed. Log: $log"
        }
    }
    finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }

    # ---- Verify ----------------------------------------------------------
    $after = @(Get-TemurinJdk -Major $major)
    foreach ($jdk in $after) { Write-Output "Verified: $($jdk.DisplayName)" }
    $stillBehind = @($after | Where-Object { -not $_.Version -or (Compare-JavaVersion $_.Version $minimum) -lt 0 })
    if ($after.Count -eq 0 -or $stillBehind.Count -gt 0) {
        Exit-With 'FAILED' 1 "After the install, Temurin JDK $major is still missing or below the minimum. Log: $log"
    }

    $status = if ($installed.Count -eq 0) { 'INSTALLED' } else { 'UPDATED' }
    if ($process.ExitCode -eq 3010) {
        Write-Output 'WARNING: Windows needs a reboot to finish the install. Not rebooting.'
        $status += '_REBOOT_REQUIRED'
    }
    Exit-With $status 0
}
catch {
    Exit-With 'FAILED' 1 "Unexpected error: $($_.Exception.Message)"
}
