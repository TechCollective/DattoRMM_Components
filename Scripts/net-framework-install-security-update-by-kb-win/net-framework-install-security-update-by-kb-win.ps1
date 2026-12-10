<#
.SYNOPSIS
    Datto RMM Script - .NET Framework - Install Security Update by KB [Win]

.DESCRIPTION
    Picks the .NET Framework update that fits this device from usrRules (Windows
    build + installed .NET Framework 4.x branch -> KB), and installs it straight
    from the Microsoft Update Catalog with wusa.exe. Going round Windows Update
    means a Windows Update deferral policy does not hold it back.

    usrMode = Check only reports (and writes the UDF); it changes nothing.
    usrMode = Install downloads, checks the file is signed by Microsoft, installs.

    Exit codes:
      0  Installed, already installed, check run done, or this Windows build is
         not in usrRules (nothing to do).
      1  An input variable was refused. Nothing was changed.
      2  The lookup, download, signature check or install failed.
      3  This Windows build is in usrRules but its .NET Framework branch is not:
         a gap in the rules, not a healthy device.
      4  wusa.exe says the update does not apply to this device: the rule pairs
         the wrong KB with this build or branch, or a newer update replaced it.

    Prints exactly one STATUS=<word> line, last.
#>
$ErrorActionPreference = 'Stop'

$script:UdfText = $null

function Write-Udf {
    param([string]$Text)
    if (-not $script:UdfNumber) { return }
    $value = $Text
    if ($value.Length -gt 255) { $value = $value.Substring(0, 255) }
    $key = 'HKLM:\SOFTWARE\CentraStage'
    if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
    New-ItemProperty -Path $key -Name ("Custom" + $script:UdfNumber) -Value $value -PropertyType String -Force | Out-Null
    Write-Output ("UDF " + $script:UdfNumber + " set to: " + $value)
}

function Exit-Component {
    param([string]$Status, [int]$Code, [string]$Message, [string]$UdfWord)
    if ($Message) { Write-Output $Message }
    if ($UdfWord -and $script:Kb) {
        Write-Udf ($script:Kb + ' ' + $UdfWord + ' ' + (Get-Date -Format 'yyyy-MM-dd'))
    } elseif ($UdfWord) {
        Write-Udf ($UdfWord + ' ' + (Get-Date -Format 'yyyy-MM-dd'))
    }
    Write-Output ('STATUS=' + $Status)
    exit $Code
}

function Exit-Refused {
    param([string]$Message)
    Write-Output ('Refused: ' + $Message + ' Nothing was changed.')
    Write-Output 'STATUS=REFUSED'
    exit 1
}

function Test-MicrosoftDownloadUrl {
    param([string]$Url)
    $uri = $null
    if (-not [uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri)) { return $false }
    if ($uri.Scheme -ne 'http' -and $uri.Scheme -ne 'https') { return $false }
    $h = $uri.Host.ToLowerInvariant()
    $hostOk = ($h -eq 'windowsupdate.com' -or $h.EndsWith('.windowsupdate.com') -or
               $h.EndsWith('.delivery.mp.microsoft.com') -or $h -eq 'download.microsoft.com')
    if (-not $hostOk) { return $false }
    return $uri.AbsolutePath.ToLowerInvariant().EndsWith('.msu')
}

# ---------------------------------------------------------------- inputs
$knownBranches = @('4.6.2', '4.7', '4.7.1', '4.7.2', '4.8', '4.8.1')

$mode = ("" + $env:usrMode).Trim().ToLowerInvariant()
if ($mode -ne 'check' -and $mode -ne 'install') {
    Exit-Refused ("usrMode must be Check or Install, not '" + $env:usrMode + "'.")
}

$reboot = ("" + $env:usrReboot).Trim().ToLowerInvariant()
if ($reboot -ne 'no' -and $reboot -ne 'ifrequired') {
    Exit-Refused ("usrReboot must be No or If required, not '" + $env:usrReboot + "'.")
}

$script:UdfNumber = $null
$udfRaw = ("" + $env:usrUdfNumber).Trim()
if ($udfRaw) {
    $n = 0
    if (-not [int]::TryParse($udfRaw, [ref]$n) -or $n -lt 1 -or $n -gt 300) {
        Exit-Refused ("usrUdfNumber must be blank or a whole number from 1 to 300, not '" + $udfRaw + "'.")
    }
    $script:UdfNumber = $n
}

$rules = @()
$rulesRaw = ("" + $env:usrRules)
foreach ($entry in ($rulesRaw -split '[;\r\n]+')) {
    $e = $entry.Trim()
    if (-not $e) { continue }
    $parts = @($e -split '\|' | ForEach-Object { $_.Trim() })
    if ($parts.Count -lt 3 -or $parts.Count -gt 4) {
        Exit-Refused ("usrRules entry '" + $e + "' is not build|branches|KB or build|branches|KB|url.")
    }
    if ($parts[0] -notmatch '^\d{4,6}$') {
        Exit-Refused ("usrRules entry '" + $e + "': '" + $parts[0] + "' is not a Windows build number.")
    }
    $branches = @($parts[1] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($branches.Count -eq 0) { Exit-Refused ("usrRules entry '" + $e + "' names no .NET Framework branch.") }
    foreach ($b in $branches) {
        if ($knownBranches -notcontains $b) {
            Exit-Refused ("usrRules entry '" + $e + "': '" + $b + "' is not one of " + ($knownBranches -join ', ') + ".")
        }
    }
    $kbText = $parts[2].ToUpperInvariant()
    if ($kbText -match '^\d{6,8}$') { $kbText = 'KB' + $kbText }
    if ($kbText -notmatch '^KB\d{6,8}$') {
        Exit-Refused ("usrRules entry '" + $e + "': '" + $parts[2] + "' is not a KB number.")
    }
    $url = $null
    if ($parts.Count -eq 4 -and $parts[3]) {
        if (-not (Test-MicrosoftDownloadUrl $parts[3])) {
            Exit-Refused ("usrRules entry for " + $kbText + ": the URL must be an .msu on a Microsoft download host (windowsupdate.com, delivery.mp.microsoft.com or download.microsoft.com).")
        }
        $url = $parts[3]
    }
    foreach ($b in $branches) {
        foreach ($r in $rules) {
            if ($r.Build -eq $parts[0] -and $r.Branches -contains $b) {
                Exit-Refused ("usrRules names build " + $parts[0] + " with .NET " + $b + " twice.")
            }
        }
    }
    $rules += New-Object PSObject -Property @{ Build = $parts[0]; Branches = $branches; Kb = $kbText; Url = $url }
}
if ($rules.Count -eq 0) { Exit-Refused 'usrRules is empty.' }

# ---------------------------------------------------------------- this device
$build = $null
$release = $null
if ($env:TC_TEST_PLATFORM) {
    # Test hook: "build|release" stands in for the registry, so CI can play other servers.
    $t = $env:TC_TEST_PLATFORM -split '\|'
    $build = $t[0]
    if ($t.Count -gt 1 -and $t[1]) { $release = [int]$t[1] }
    Write-Output ('Simulated device: build ' + $build + ', .NET release ' + $release)
} else {
    $build = "" + (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuildNumber
    $ndp = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -ErrorAction SilentlyContinue
    if ($ndp -and $ndp.PSObject.Properties['Release']) { $release = [int]$ndp.Release }
}

$branch = $null
if ($release) {
    if ($release -ge 533320) { $branch = '4.8.1' }
    elseif ($release -ge 528040) { $branch = '4.8' }
    elseif ($release -ge 461808) { $branch = '4.7.2' }
    elseif ($release -ge 461308) { $branch = '4.7.1' }
    elseif ($release -ge 460798) { $branch = '4.7' }
    elseif ($release -ge 394802) { $branch = '4.6.2' }
}

$arch = $env:PROCESSOR_ARCHITEW6432
if (-not $arch) { $arch = $env:PROCESSOR_ARCHITECTURE }
switch (("" + $arch).ToUpperInvariant()) {
    'AMD64' { $archToken = 'x64' }
    'ARM64' { $archToken = 'ARM64' }
    default { $archToken = 'x86' }
}

Write-Output ('Windows build ' + $build + ', ' + $archToken + ', .NET Framework ' + $(if ($branch) { $branch } else { 'not 4.6.2 or later' }) + ' (release ' + $release + ').')

$forBuild = @($rules | Where-Object { $_.Build -eq $build })
if ($forBuild.Count -eq 0) {
    Exit-Component 'NOT_IN_SCOPE' 0 ('Windows build ' + $build + ' is not in usrRules, so there is nothing to install here.') 'NOT_IN_SCOPE'
}
$rule = $forBuild | Where-Object { $branch -and ($_.Branches -contains $branch) } | Select-Object -First 1
if (-not $rule) {
    Exit-Component 'NO_RULE' 3 ('Windows build ' + $build + ' is in usrRules, but not with .NET Framework ' + $branch + '. Add the KB for this pairing from the vendor advisory and run again.') 'NO_RULE'
}
$script:Kb = $rule.Kb
Write-Output ('Rule: build ' + $build + ' with .NET ' + $branch + ' needs ' + $script:Kb + '.')

# ---------------------------------------------------------------- installed?
function Test-KbInstalled {
    param([string]$Kb)
    if ($env:TC_TEST_PLATFORM) {
        # Under the test hook the runner's own hotfixes say nothing about the simulated device.
        return (("," + $env:TC_TEST_INSTALLED + ",").ToUpperInvariant().Contains("," + $Kb + ","))
    }
    return [bool](Get-HotFix -Id $Kb -ErrorAction SilentlyContinue)
}

function Test-RestartPending {
    if ($env:TC_TEST_PLATFORM) { return ("" + $env:TC_TEST_RESTART_PENDING) -eq '1' }
    return (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')
}

if (Test-KbInstalled $script:Kb) {
    if (Test-RestartPending) {
        # Installed but not active yet: keep saying so, or the UDF would hide an unprotected device.
        if ($mode -eq 'install' -and $reboot -eq 'ifrequired') {
            & shutdown.exe /r /t 300 /d p:2:17 /c ('Restarting in 5 minutes to finish installing ' + $script:Kb + ' (security update).')
            Exit-Component 'INSTALLED_RESTARTING' 0 ($script:Kb + ' is installed and a restart is pending. Restart scheduled in 5 minutes.') 'INSTALLED_RESTARTING'
        }
        Exit-Component 'ALREADY_INSTALLED_REBOOT_PENDING' 0 ($script:Kb + ' is installed, but this device has a restart pending: the fix may not be active until it restarts.') 'REBOOT_REQUIRED'
    }
    Exit-Component 'ALREADY_INSTALLED' 0 ($script:Kb + ' is already installed. Nothing to do.') 'INSTALLED'
}

# ---------------------------------------------------------------- find the file
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072

function Find-CatalogUrl {
    param([string]$Kb, [string]$ArchToken)
    $search = Invoke-WebRequest -UseBasicParsing -TimeoutSec 60 -Uri ('https://www.catalog.update.microsoft.com/Search.aspx?q=' + $Kb)
    $found = [regex]::Matches($search.Content, '<a[^>]*id=[''"]([0-9a-fA-F-]{36})_link[''"][^>]*>\s*([^<]+?)\s*</a>')
    $candidates = @()
    foreach ($m in $found) {
        $title = [System.Net.WebUtility]::HtmlDecode($m.Groups[2].Value.Trim())
        $archOk = $false
        if ($ArchToken -eq 'x64') { $archOk = ($title -match '(?<![A-Za-z0-9])x64') }
        elseif ($ArchToken -eq 'ARM64') { $archOk = ($title -match 'ARM64') }
        else { $archOk = ($title -match '(?<![A-Za-z0-9])x86') -and ($title -notmatch 'x64|ARM64') }
        if ($archOk -and $title -match '\.NET Framework' -and $title -match $Kb) {
            $candidates += New-Object PSObject -Property @{ Id = $m.Groups[1].Value; Title = $title }
        }
    }
    if ($candidates.Count -eq 0) { return $null }
    foreach ($c in $candidates) {
        $json = '[{"size":0,"languages":"","uidInfo":"' + $c.Id + '","updateID":"' + $c.Id + '"}]'
        $body = 'updateIDs=' + [uri]::EscapeDataString($json)
        $dialog = Invoke-WebRequest -UseBasicParsing -TimeoutSec 60 -Method Post -ContentType 'application/x-www-form-urlencoded' -Body $body -Uri 'https://www.catalog.update.microsoft.com/DownloadDialog.aspx'
        foreach ($u in [regex]::Matches($dialog.Content, 'https?://[^''"\s<>]+\.msu')) {
            if (Test-MicrosoftDownloadUrl $u.Value) {
                return New-Object PSObject -Property @{ Url = $u.Value; Title = $c.Title }
            }
        }
    }
    return $null
}

$url = $rule.Url
if ($url) {
    Write-Output ('Using the URL given in usrRules for ' + $script:Kb + '.')
} else {
    try {
        $hit = Find-CatalogUrl -Kb $script:Kb -ArchToken $archToken
    } catch {
        Exit-Component 'FAILED' 2 ('Could not reach the Microsoft Update Catalog: ' + $_.Exception.Message + ' Give the .msu URL as the fourth field of the rule to skip the lookup.') 'FAILED'
    }
    if (-not $hit) {
        Exit-Component 'FAILED' 2 ('The Microsoft Update Catalog has no ' + $archToken + ' .NET Framework entry for ' + $script:Kb + '. Check the KB against the vendor advisory, or give the .msu URL as the fourth field of the rule.') 'FAILED'
    }
    $url = $hit.Url
    Write-Output ('Catalog: ' + $hit.Title)
}
Write-Output ('Download: ' + $url)

if ($mode -eq 'check') {
    Exit-Component 'MISSING' 0 ($script:Kb + ' is not installed. Check mode: nothing was downloaded or changed.') 'MISSING'
}

# ---------------------------------------------------------------- download and verify
$work = Join-Path $env:windir ('Temp\tc-netfx-' + $script:Kb)
$msu = Join-Path $work ($script:Kb + '.msu')
$wuRestore = $null
try {
    if (Test-Path $work) { Remove-Item $work -Recurse -Force }
    New-Item -ItemType Directory -Path $work -Force | Out-Null

    try {
        (New-Object System.Net.WebClient).DownloadFile($url, $msu)
    } catch {
        Exit-Component 'FAILED' 2 ('Download failed: ' + $_.Exception.Message) 'FAILED'
    }
    $size = (Get-Item $msu).Length
    Write-Output ('Downloaded ' + [math]::Round($size / 1MB, 1) + ' MB.')

    $sig = Get-AuthenticodeSignature -FilePath $msu
    if ($sig.Status -ne 'Valid' -or -not $sig.SignerCertificate -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        Exit-Component 'FAILED' 2 ('The downloaded file is not validly signed by Microsoft (' + $sig.Status + '). It was not installed.') 'FAILED'
    }
    Write-Output 'Signature: valid, Microsoft Corporation.'

    # wusa.exe needs the Windows Update service startable. Re-enable it for the install only.
    $svc = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
    if ($svc -and "$($svc.StartType)" -eq 'Disabled') {
        Set-Service -Name wuauserv -StartupType Manual
        $wuRestore = 'Disabled'
        Write-Output 'Windows Update service was Disabled; set to Manual for the install, and put back afterwards.'
    }

    Write-Output ('Installing ' + $script:Kb + ' with wusa.exe. This can take 10 minutes or more.')
    $p = Start-Process -FilePath (Join-Path $env:windir 'System32\wusa.exe') -ArgumentList @(('"' + $msu + '"'), '/quiet', '/norestart') -Wait -PassThru
    $code = $p.ExitCode
    $hex = '0x' + ('{0:X8}' -f $code)
    Write-Output ('wusa.exe exit code ' + $code + ' (' + $hex + ').')
} finally {
    if ($wuRestore) {
        try { Set-Service -Name wuauserv -StartupType $wuRestore } catch { Write-Output ('Could not put the Windows Update service back to ' + $wuRestore + ': ' + $_.Exception.Message) }
    }
    if (Test-Path $work) { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- result
switch ($code) {
    0 {
        Exit-Component 'INSTALLED' 0 ($script:Kb + ' installed. No restart was requested.') 'INSTALLED'
    }
    3010 {
        if ($reboot -eq 'ifrequired') {
            & shutdown.exe /r /t 300 /d p:2:17 /c ('Restarting in 5 minutes to finish installing ' + $script:Kb + ' (security update).')
            Exit-Component 'INSTALLED_RESTARTING' 0 ($script:Kb + ' installed. Restart scheduled in 5 minutes.') 'INSTALLED_RESTARTING'
        }
        Exit-Component 'INSTALLED_REBOOT_REQUIRED' 0 ($script:Kb + ' installed, but the fix is NOT active until this device restarts. Schedule a restart.') 'REBOOT_REQUIRED'
    }
    2359302 {
        Exit-Component 'ALREADY_INSTALLED' 0 ('wusa.exe reports ' + $script:Kb + ' is already installed.') 'INSTALLED'
    }
    -2145124329 {
        Exit-Component 'NOT_APPLICABLE' 4 ('wusa.exe says ' + $script:Kb + ' does not apply to this device. Check the rule for build ' + $build + ' with .NET ' + $branch + ' against the vendor advisory; a newer update may also have replaced it.') 'NOT_APPLICABLE'
    }
    default {
        Exit-Component 'FAILED' 2 ('wusa.exe failed with ' + $hex + '. See Event Viewer > Setup and C:\Windows\Logs\CBS\CBS.log.') 'FAILED'
    }
}
