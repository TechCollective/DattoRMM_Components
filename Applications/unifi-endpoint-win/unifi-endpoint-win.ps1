<#
.SYNOPSIS
    Datto RMM Component - UniFi Endpoint [Win]
    Installs, updates, uninstalls or reinstalls Ubiquiti's UniFi Endpoint desktop agent.

.DESCRIPTION
    Install mode (default) is install-OR-update:
      * If the product is already installed, first asks Ubiquiti's link for the
        latest version with HEAD requests only. When the installed version is
        current, exits UP_TO_DATE without downloading the installer. Any doubt
        (lookup fails, installer-bundle clean-up pending) runs the full path.
      * Gets the MSI from Ubiquiti's own download endpoint (latest release), or from
        the MSI attached to the component, depending on usrSource.
      * Refuses any MSI that is not Authenticode-signed by Ubiquiti.
      * Before installing or updating, unpacks the MSI and reads which .NET
        runtime its *.runtimeconfig.json files ask for. If that major version is
        missing, or older than asked for (patch number included), installs the
        latest patch from Microsoft (hash and signature checked). If it cannot,
        stops there and leaves the installed version alone. Also run on
        a device that is already current.
      * Afterwards, checks that UniFi Endpoint's Windows service is running.
      * Reads the MSI's ProductVersion and compares it with what is installed:
          - not installed          -> install
          - installed, older       -> upgrade in place
          - installed, same/newer  -> no action (never downgrades)
      * Applies Ubiquiti's documented MSI properties (ORG_DOMAIN, startup, VPN,
        Wi-Fi) and optional ENFORCE_CONFIG_* locks.
      * On an UPDATE (usrKeepExistingSettings=1, the default), re-applies the
        device's existing ORG_DOMAIN / startup / VPN / Wi-Fi settings from HKLM
        instead of the component defaults, so an unattended update (e.g. the
        version monitor's auto-response) cannot reset them. CHECK_UPDATE is
        always taken from usrCheckUpdate (default 0: users are not admins).
      * Verifies the result in the registry after msiexec returns.
      * Removes a stale registration left by Ubiquiti's .exe installer (a WiX
        Burn bundle in the Package Cache) once a newer MSI is in place, using
        the bundle's own signed uninstaller, then re-checks the MSI.

    Never reboots. A reboot-required result (3010) is reported as a WARNING line
    and still exits 0.

    Exit codes:
      0 = success (installed, updated, repaired, already current, uninstalled)
      1 = failure (see the DETAIL line and the msiexec log)

.NOTES
    Category: Applications | Script type: PowerShell | Runs as: SYSTEM
    Requires 64-bit Windows 10/11 and PowerShell 5.1.
    Logs: C:\ProgramData\_automation\UniFiEndpoint\
    Source: https://github.com/TechCollective/DattoRMM_Components
#>

#region ----------------------------- Setup -----------------------------------

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$ProgressPreference    = 'SilentlyContinue'   # Invoke-WebRequest is ~10x slower with the progress bar

$ScriptName    = 'UniFi Endpoint [Win]'
$LogDir        = Join-Path $env:ProgramData '_automation\UniFiEndpoint'
$DownloadDir   = Join-Path $LogDir 'download'
$TranscriptLog = Join-Path $LogDir 'component.log'
$MsiLog        = Join-Path $LogDir ("msi-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))

# Ubiquiti's "latest Windows MSI" endpoint. Deliberately NOT an input variable:
# a free-text URL executed as SYSTEM is a remote-execution grant. Change it here,
# in the repo, under review.
$VendorMsiUrl       = 'https://download.uid.ui.com/?app=DESKTOP-IDENTITY-STANDARD-WINDOWS-MSI'
$ExpectedSignerOrg  = 'Ubiquiti'          # matched against the O= field of the signing certificate
$ServiceName        = 'Identity Standard Service'
# Microsoft's own .NET release feed: installer URLs and SHA512 hashes per version.
$DotNetFeedUrl      = 'https://builds.dotnet.microsoft.com/dotnet/release-metadata'

if (-not (Test-Path $LogDir)) { New-Item -Path $LogDir -ItemType Directory -Force | Out-Null }

# Keep the transcript from growing forever.
if ((Test-Path $TranscriptLog) -and ((Get-Item $TranscriptLog).Length -gt 5MB)) {
    Move-Item -Path $TranscriptLog -Destination "$TranscriptLog.old" -Force
}
# Keep the ten newest logs of each kind.
foreach ($pattern in @('msi-*.log', 'bundle-*.log', 'dotnet-*.log', 'unpack-*.log')) {
    Get-ChildItem -Path $LogDir -Filter $pattern -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -Skip 10 |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

# Datto RMM component variables arrive as environment variables (always strings).
function Get-Var {
    param([string]$Name, [string]$Default = '')
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default }
    return $v.Trim()
}

# Normalise a boolean-ish input to '1' or '0'; anything else is a hard failure,
# because it is about to become an msiexec property.
function Get-BoolVar {
    param([string]$Name, [string]$Default)
    $v = Get-Var $Name $Default
    if ($v -match '^(1|true|yes|y)$')  { return '1' }
    if ($v -match '^(0|false|no|n)$') { return '0' }
    throw "Input variable '$Name' has invalid value '$v' (expected 1/0 or true/false)."
}

$script:Diag = New-Object System.Collections.Generic.List[string]
function Write-Diag {
    param([string]$Message)
    $line = "[{0:HH:mm:ss}] {1}" -f (Get-Date), $Message
    $script:Diag.Add($line)
    Write-Host $line
}
function Write-DattoResult {
    param([string]$Status, [string]$Message, [string]$Version = 'N/A')
    Write-Host '<-Start Diagnostic->'
    $script:Diag | ForEach-Object { Write-Host $_ }
    Write-Host '<-End Diagnostic->'
    Write-Host '<-Start Result->'
    Write-Host ("STATUS={0}"  -f $Status)
    Write-Host ("VERSION={0}" -f $Version)
    Write-Host ("DETAIL={0}"  -f $Message)
    Write-Host '<-End Result->'
}

#endregion

#region ------------------------- Input validation -----------------------------

$exitCode = 0
$script:RuntimeReboot = $false
try { Start-Transcript -Path $TranscriptLog -Append -Force | Out-Null } catch { }

try {
    $Mode   = Get-Var 'usrMode'   'Install'     # Install | Uninstall | Reinstall
    $Source = Get-Var 'usrSource' 'Auto'        # Auto | Download | Attached

    if ($Mode   -notmatch '^(?i)(install|uninstall|reinstall)$') { throw "usrMode '$Mode' is not one of Install, Uninstall, Reinstall." }
    if ($Source -notmatch '^(?i)(auto|download|attached)$')      { throw "usrSource '$Source' is not one of Auto, Download, Attached." }

    $OrgDomain       = Get-Var     'uiEndpointDomain'     ''
    $LaunchAtStartup = Get-BoolVar 'usrLaunchAtStartup'   '1'
    # Default 0: the app's own updater needs admin rights the users do not have.
    # Updates are delivered by this component (and the version monitor) instead.
    $CheckUpdate     = Get-BoolVar 'usrCheckUpdate'       '0'
    $ConnectWiFi     = Get-BoolVar 'usrConnectWiFi'       '0'
    $ConnectVpn      = Get-BoolVar 'usrConnectVpn'        '0'
    $AutoReconnect   = Get-BoolVar 'usrAutoReconnectWiFi' '0'
    $DesktopShortcut = Get-BoolVar 'usrDesktopShortcut'   '0'
    $EnforceConfig   = Get-BoolVar 'usrEnforceConfig'     '0'
    $InstallerName   = Get-Var     'usrInstallerName'     'UniFi Endpoint.msi'
    $ExtraArgs       = Get-Var     'usrExtraMsiArgs'      ''
    $KeepExisting    = Get-BoolVar 'usrKeepExistingSettings' '1'

    # These values reach a SYSTEM msiexec command line - constrain them.
    if ($OrgDomain -and $OrgDomain -notmatch '^[A-Za-z0-9][A-Za-z0-9.\-]{0,252}$') {
        throw "uiEndpointDomain '$OrgDomain' contains characters that are not valid in a domain."
    }
    if ($InstallerName -notmatch '^[\w .\-]+\.msi$') {
        throw "usrInstallerName '$InstallerName' must be a bare .msi file name with no path."
    }
    # Only PROPERTY=value pairs, space separated; values may be double-quoted.
    # -cnotmatch: PowerShell's -match is case-insensitive, and [A-Z] must mean uppercase.
    if ($ExtraArgs -and $ExtraArgs -cnotmatch '^([A-Z][A-Z0-9_]*=("[^"]*"|[^\s"]+))(\s+[A-Z][A-Z0-9_]*=("[^"]*"|[^\s"]+))*$') {
        throw "usrExtraMsiArgs must be space-separated UPPERCASE_PROPERTY=value pairs only."
    }

#endregion

#region --------------------------- Detection ---------------------------------

    # Read both registry views explicitly via .NET so a 32-bit PowerShell host
    # still sees 64-bit installs (HKLM:\SOFTWARE is redirected under WOW64).
    # Match on name AND publisher, and never on UniFi Identity *Enterprise*,
    # which is a different product that must not be touched.
    $NamePatterns = @('UniFi Endpoint*', 'UniFi Identity Endpoint*', 'UniFi Identity Standard*')

    function Get-UniFiEndpoint {
        $found = @{}
        foreach ($viewName in @('Registry64', 'Registry32')) {
            $view = [Microsoft.Win32.RegistryView]::$viewName
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
            $uk   = $base.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
            if (-not $uk) { continue }
            foreach ($sub in $uk.GetSubKeyNames()) {
                $k = $uk.OpenSubKey($sub)
                if (-not $k) { continue }
                $name      = [string]$k.GetValue('DisplayName')
                $publisher = [string]$k.GetValue('Publisher')
                if ([string]::IsNullOrWhiteSpace($name)) { continue }
                if ($name -like '*Enterprise*')          { continue }
                if ($publisher -notlike '*Ubiquiti*')    { continue }
                $hit = $false
                foreach ($p in $NamePatterns) { if ($name -like $p) { $hit = $true; break } }
                if (-not $hit -or $found.ContainsKey($sub)) { continue }
                # Ubiquiti's .exe installer is a WiX Burn bundle: it registers
                # itself (always in the 32-bit view) with an uninstaller in the
                # Package Cache, and chains a hidden MSI. When our MSI upgrades
                # that MSI, the bundle's entry is left behind.
                $uninst = [string]$k.GetValue('UninstallString')
                $isMsi  = ($k.GetValue('WindowsInstaller') -eq 1)
                $found[$sub] = [pscustomobject]@{
                    DisplayName     = $name
                    DisplayVersion  = [string]$k.GetValue('DisplayVersion')
                    ProductCode     = $sub
                    InstallLocation = [string]$k.GetValue('InstallLocation')
                    UninstallString = $uninst
                    IsMsi           = $isMsi
                    IsBundle        = (-not $isMsi) -and ($uninst -match '\\Package Cache\\\{[0-9A-Fa-f\-]{36}\}\\[^\\"]+\.exe"?\s+/uninstall')
                    View            = $viewName
                }
            }
        }
        return @($found.Values | Sort-Object DisplayName)
    }

    # [version]'3.7.4' is LESS than [version]'3.7.4.0' - pad to four parts first.
    function ConvertTo-Version {
        param([string]$Text)
        if ($Text -notmatch '^\s*(\d+(\.\d+){0,3})') { return $null }
        $parts = @($Matches[1].Split('.'))
        while ($parts.Count -lt 4) { $parts += '0' }
        return [version]($parts -join '.')
    }

#endregion

#region -------------------------- Getting the MSI -----------------------------

    function Get-AttachedMsi {
        foreach ($dir in @($PSScriptRoot, (Get-Location).Path)) {
            if ([string]::IsNullOrWhiteSpace($dir)) { continue }
            $p = Join-Path $dir $InstallerName
            if (Test-Path -LiteralPath $p) { return $p }
        }
        return $null
    }

    function Get-VendorMsi {
        if (-not (Test-Path $DownloadDir)) { New-Item -Path $DownloadDir -ItemType Directory -Force | Out-Null }
        $dest = Join-Path $DownloadDir 'UniFiEndpoint-latest.msi'
        if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force }

        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Write-Diag "Downloading latest MSI from Ubiquiti ($(([uri]$VendorMsiUrl).Host))"
        Invoke-WebRequest -Uri $VendorMsiUrl -OutFile $dest -UseBasicParsing -TimeoutSec 900

        # Sanity: an MSI is an OLE compound file (D0 CF 11 E0) and is not tiny.
        # Catches an HTML error page saved as .msi before anything tries to run it.
        $fs = [IO.File]::OpenRead($dest)
        try { $hdr = New-Object byte[] 4; [void]$fs.Read($hdr, 0, 4); $len = $fs.Length } finally { $fs.Dispose() }
        if (($hdr[0] -ne 0xD0) -or ($hdr[1] -ne 0xCF) -or ($hdr[2] -ne 0x11) -or ($hdr[3] -ne 0xE0) -or ($len -lt 1MB)) {
            throw "Downloaded file is not an MSI ($len bytes). The vendor URL may have changed."
        }
        Write-Diag ("Downloaded {0:N1} MB" -f ($len / 1MB))
        return $dest
    }

    function Assert-UbiquitiSignature {
        param([string]$Path)
        $sig = Get-AuthenticodeSignature -LiteralPath $Path
        if ($sig.Status -ne 'Valid') {
            throw "MSI signature status is '$($sig.Status)', not Valid. Refusing to install."
        }
        $subject = $sig.SignerCertificate.Subject
        if ($subject -notmatch ('O="?' + [regex]::Escape($ExpectedSignerOrg))) {
            throw "MSI is validly signed, but not by $ExpectedSignerOrg (signer: $subject). Refusing to install."
        }
        Write-Diag "Signature valid: $subject"
    }

    function Get-MsiProductVersion {
        param([string]$Path)
        $wi = $db = $view = $rec = $null
        try {
            $wi   = New-Object -ComObject WindowsInstaller.Installer
            $db   = $wi.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $wi, @($Path, 0))
            $view = $db.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $db, @("SELECT ``Value`` FROM ``Property`` WHERE ``Property`` = 'ProductVersion'"))
            [void]$view.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $view, $null)
            $rec  = $view.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $view, $null)
            if (-not $rec) { return $null }
            return [string]$rec.GetType().InvokeMember('StringData', 'GetProperty', $null, $rec, 1)
        }
        finally {
            if ($view) { try { [void]$view.GetType().InvokeMember('Close', 'InvokeMethod', $null, $view, $null) } catch { } }
            foreach ($o in @($rec, $view, $db, $wi)) { if ($o) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($o) } }
            # Release the database handle so msiexec can open the file.
            [GC]::Collect(); [GC]::WaitForPendingFinalizers()
        }
    }

    # Returns @{ Path; Version; Origin } for a signed, readable MSI, or throws.
    function Resolve-Msi {
        $candidates = @()
        switch -Regex ($Source) {
            '^(?i)download$' { $candidates = @('Download') }
            '^(?i)attached$' { $candidates = @('Attached') }
            default          { $candidates = @('Download', 'Attached') }   # Auto
        }
        $errors = @()
        foreach ($c in $candidates) {
            try {
                if ($c -eq 'Download') { $path = Get-VendorMsi }
                else {
                    $path = Get-AttachedMsi
                    if (-not $path) { throw "No attached '$InstallerName' in the component package." }
                    Write-Diag "Using attached installer: $InstallerName"
                }
                Assert-UbiquitiSignature -Path $path
                $ver = Get-MsiProductVersion -Path $path
                if (-not (ConvertTo-Version $ver)) { throw "Could not read ProductVersion from the MSI." }
                Write-Diag "MSI version: $ver ($c)"
                return @{ Path = $path; Version = $ver; Origin = $c }
            }
            catch {
                $errors += "$c : $($_.Exception.Message)"
                Write-Diag "WARNING: MSI source '$c' unusable - $($_.Exception.Message)"
            }
        }
        throw ("No usable MSI. " + ($errors -join ' | '))
    }

    # ---- Pre-check: is a download needed at all? ------------------------------
    # The same lookup the version monitor uses (keep the two in step): HEAD
    # requests to the vendor link, following redirects by hand and reading the
    # version from the .msi file name, without downloading the installer.
    function Get-VersionFromFileName {
        param([string]$Text)
        if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
        $t = [uri]::UnescapeDataString($Text)
        # Content-Disposition: filename="X.msi" / filename*=UTF-8''X.msi
        if ($t -match "filename\*?=(?:UTF-8'')?`"?([^`";]+)") { $t = $Matches[1] }
        else {
            try { $t = ([uri]$t).AbsolutePath } catch { }
            $t = ($t -split '/')[-1]
        }
        if ($t -match '(\d+\.\d+\.\d+(?:\.\d+)?)[^\\/]*\.msi$') { return $Matches[1] }
        return $null
    }

    function Resolve-LatestVersion {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $url = $VendorMsiUrl
        for ($hop = 0; $hop -lt 6; $hop++) {
            $resp = $null
            foreach ($method in @('HEAD', 'GET')) {
                $req = [Net.HttpWebRequest]::Create($url)
                $req.Method            = $method
                $req.AllowAutoRedirect = $false
                $req.Timeout           = 15000
                $req.ReadWriteTimeout  = 15000
                $req.UserAgent         = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) DattoRMM-UniFiEndpoint'
                try { $resp = $req.GetResponse() }
                catch [Net.WebException] {
                    $resp = $_.Exception.Response
                    if (-not $resp) { throw }
                }
                $code = [int]$resp.StatusCode
                # Some servers refuse HEAD - Ubiquiti's API gateway answers HEAD
                # with 404 but GET with a 302 and an empty body. Retry the same
                # hop with GET on any 4xx/5xx, still reading no body.
                if ($method -eq 'HEAD' -and $code -ge 400) { $resp.Close(); $resp = $null; continue }
                break
            }
            try {
                $code = [int]$resp.StatusCode
                $loc  = $resp.Headers['Location']
                $cd   = $resp.Headers['Content-Disposition']
            } finally { $resp.Close() }   # never read the body: no installer download

            Write-Diag "Pre-check hop ${hop}: $code $(([uri]$url).Host)$(if ($loc) { ' -> ' + ([uri]::new([uri]$url, $loc)).Host })"

            foreach ($candidate in @($cd, $loc, $url)) {
                $v = Get-VersionFromFileName $candidate
                if ($v) { return $v }
            }
            if ($code -ge 300 -and $code -lt 400 -and $loc) {
                $next = [uri]::new([uri]$url, $loc)
                if ($next.Scheme -ne 'https') { throw "Vendor link redirected to non-HTTPS ($($next.Host))." }
                $url = $next.AbsoluteUri
                continue
            }
            throw "No version in the vendor link's file name (last HTTP status $code)."
        }
        throw 'Vendor link redirected more than 6 times.'
    }

    # Compare only as many fields as both versions have, as the monitor does:
    # a file name may carry '3.7.5' where the registry has '3.7.5.318'.
    function Compare-VersionLoose {
        param([string]$Left, [string]$Right)
        # Distinct names on purpose: PowerShell variables are case-insensitive,
        # so $l = ... over a [string]$L parameter would turn the array back into a string.
        $lp = @($Left.Split('.')  | ForEach-Object { [int]$_ })
        $rp = @($Right.Split('.') | ForEach-Object { [int]$_ })
        for ($i = 0; $i -lt [Math]::Min($lp.Count, $rp.Count); $i++) {
            if ($lp[$i] -lt $rp[$i]) { return -1 }
            if ($lp[$i] -gt $rp[$i]) { return 1 }
        }
        return 0
    }

    # Returns the installed version when it is already current, so Install mode
    # can exit without downloading; $null whenever the full path should run:
    # not Install mode, attachment only, nothing installed via MSI, an installer
    # bundle still to clean up, or the latest version could not be determined.
    function Get-CurrentWithoutDownload {
        param($Installed)
        if ($Mode -notmatch '^(?i)install$' -or $Source -match '^(?i)attached$') { return $null }
        if (@($Installed | Where-Object { $_.IsBundle }).Count -gt 0) { return $null }
        $top = $null
        foreach ($a in @($Installed | Where-Object { $_.IsMsi })) {
            $v = ConvertTo-Version $a.DisplayVersion
            if ($v -and ((-not $top) -or ($v -gt (ConvertTo-Version $top)))) { $top = $a.DisplayVersion }
        }
        if (-not $top) { return $null }
        try { $latest = Resolve-LatestVersion }
        catch {
            Write-Diag "Pre-check could not determine the latest version, downloading to compare. Reason: $($_.Exception.Message)"
            return $null
        }
        $installedText = (ConvertTo-Version $top).ToString()
        if ((Compare-VersionLoose $installedText $latest) -ge 0) {
            Write-Diag "Pre-check: installed $top is current (latest $latest from the vendor link). No download needed."
            return $top
        }
        Write-Diag "Pre-check: installed $top is older than the latest $latest. Downloading."
        return $null
    }

#endregion

#region ------------------- .NET runtime UniFi Endpoint needs ------------------

    # UniFi Endpoint 4.x is built on .NET and ships without it. Ubiquiti's MSI
    # neither installs the runtime nor checks for it: on a device without it the
    # service cannot start (msiexec logs error 1920 after a long wait), the new
    # version is registered anyway, and users get a ".NET is required" prompt
    # that needs admin rights. So the runtime goes in BEFORE UniFi is touched.

    # The machine's real architecture, even from an emulated or 32-bit host.
    function Get-NativeArch {
        $k = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
        if ((Get-ItemProperty -Path $k).PROCESSOR_ARCHITECTURE -eq 'ARM64') { return 'arm64' }
        return 'x64'
    }

    # What the apps in a folder ask for, from their own *.runtimeconfig.json:
    # one entry per framework and major version, with the highest version asked.
    # A self-contained app lists includedFrameworks instead and needs nothing.
    function Get-RequiredRuntime {
        param([string]$Folder)
        $need = @{}
        foreach ($f in @(Get-ChildItem -LiteralPath $Folder -Recurse -Filter '*.runtimeconfig.json' -File -ErrorAction SilentlyContinue)) {
            $json = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
            $opts = $json.PSObject.Properties['runtimeOptions']
            if (-not $opts) { continue }
            foreach ($prop in @('framework', 'frameworks')) {
                $p = $opts.Value.PSObject.Properties[$prop]
                if (-not $p) { continue }
                foreach ($fw in @($p.Value)) {
                    if ($fw.version -notmatch '^(\d+\.\d+\.\d+)') { throw "Cannot read the .NET version '$($fw.version)' in $($f.Name)." }
                    $v   = [version]$Matches[1]
                    $key = "$($fw.name)|$($v.Major)"
                    if ((-not $need.ContainsKey($key)) -or ($v -gt $need[$key].Version)) {
                        $need[$key] = [pscustomobject]@{ Name = [string]$fw.name; Version = $v }
                    }
                }
            }
        }
        return @($need.Values | Sort-Object Name, Version)
    }

    # .NET never moves an app to a newer MAJOR version by default, so .NET 11
    # does not satisfy an app that asks for 10: match the major, then at least
    # the version asked for. The .deps.json check skips half-removed folders.
    function Test-RuntimeInstalled {
        param($Need)
        $programFiles = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
        $dir = Join-Path $programFiles "dotnet\shared\$($Need.Name)"
        foreach ($d in @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue)) {
            if ($d.Name -notmatch '^\d+\.\d+\.\d+$') { continue }   # previews
            $v = [version]$d.Name
            if (($v.Major -eq $Need.Version.Major) -and ($v -ge $Need.Version) -and
                (Test-Path -LiteralPath (Join-Path $d.FullName "$($Need.Name).deps.json"))) { return $true }
        }
        return $false
    }

    # Installs Microsoft's latest patch of one major version. The Desktop Runtime
    # installer carries the base runtime too, so it covers both frameworks.
    function Install-DesktopRuntime {
        param($Need)
        $Version = $Need.Version
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $channel = "$($Version.Major).$($Version.Minor)"
        $rid     = "win-$(Get-NativeArch)"
        $meta    = Invoke-RestMethod -Uri "$DotNetFeedUrl/$channel/releases.json" -UseBasicParsing -TimeoutSec 60

        $best = $null
        foreach ($r in @($meta.releases)) {
            $wd = $r.PSObject.Properties['windowsdesktop']
            if (-not $wd -or -not $wd.Value -or ($wd.Value.version -notmatch '^\d+\.\d+\.\d+$')) { continue }
            if ((-not $best) -or ([version]$wd.Value.version -gt [version]$best.version)) { $best = $wd.Value }
        }
        if (-not $best) { throw "Microsoft's release feed lists no .NET $channel Desktop Runtime." }
        $file = @($best.files | Where-Object { $_.rid -eq $rid -and $_.name -like '*.exe' })[0]
        if (-not $file) { throw "Microsoft's release feed has no $rid installer for .NET Desktop Runtime $($best.version)." }
        $uri = [uri]$file.url
        if ($uri.Scheme -ne 'https' -or $uri.Host -notlike '*.microsoft.com') { throw "Unexpected .NET download host '$($uri.Host)'." }

        if (-not (Test-Path $DownloadDir)) { New-Item -Path $DownloadDir -ItemType Directory -Force | Out-Null }
        $exe = Join-Path $DownloadDir "windowsdesktop-runtime-$rid.exe"
        try {
            Write-Diag "Downloading .NET Desktop Runtime $($best.version) ($rid) from Microsoft ($($uri.Host))"
            Invoke-WebRequest -Uri $uri -OutFile $exe -UseBasicParsing -TimeoutSec 600
            if ((Get-FileHash -LiteralPath $exe -Algorithm SHA512).Hash -ne $file.hash) { throw '.NET installer does not match the hash Microsoft published.' }
            $sig = Get-AuthenticodeSignature -LiteralPath $exe
            if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
                throw ".NET installer is not validly signed by Microsoft (status $($sig.Status))."
            }
            # /install does nothing, and exits 0, when this version is registered
            # but its files are gone. /repair puts the files back.
            foreach ($action in @('install', 'repair')) {
                $log = Join-Path $LogDir ("dotnet-{0:yyyyMMdd-HHmmss}-{1}.log" -f (Get-Date), $action)
                $p = Start-Process -FilePath $exe -ArgumentList @("/$action", '/quiet', '/norestart', '/log', "`"$log`"") -PassThru
                [void]$p.Handle   # without this, ExitCode can be empty once the process ends
                if (-not $p.WaitForExit(600000)) { throw ".NET Desktop Runtime $action did not finish within 10 minutes. See $log" }
                Write-Diag ".NET Desktop Runtime $($best.version) $action exit code: $($p.ExitCode)"
                if (@(0, 1638, 1641, 3010) -notcontains $p.ExitCode) { throw ".NET Desktop Runtime $action failed (exit $($p.ExitCode)). See $log" }
                if (@(1641, 3010) -contains $p.ExitCode) { $script:RuntimeReboot = $true }
                if (Test-RuntimeInstalled $Need) { break }
                if ($action -eq 'install') { Write-Diag 'The runtime is registered but its files are missing. Repairing it.' }
            }
        }
        finally { Remove-Item -LiteralPath $exe -Force -ErrorAction SilentlyContinue }
    }

    # Returns $true if anything had to be installed; throws if a need is not met.
    function Install-RequiredRuntime {
        param([string]$Folder, [string]$For)
        $needs = @(Get-RequiredRuntime -Folder $Folder)
        if ($needs.Count -eq 0) { Write-Diag "$For needs no separate .NET runtime."; return $false }
        Write-Diag "$For needs: $(($needs | ForEach-Object { "$($_.Name) $($_.Version)" }) -join ', ')"
        $missing = @($needs | Where-Object { -not (Test-RuntimeInstalled $_) })
        if ($missing.Count -eq 0) { Write-Diag 'Required .NET runtime is already installed.'; return $false }

        Write-Diag "Missing .NET runtime: $(($missing | ForEach-Object { "$($_.Name) $($_.Version)" }) -join ', ')"
        foreach ($m in $missing) {
            if (@('Microsoft.NETCore.App', 'Microsoft.WindowsDesktop.App') -notcontains $m.Name) {
                throw "$For needs $($m.Name) $($m.Version), which this component cannot install."
            }
            if (Test-RuntimeInstalled $m) { continue }   # an earlier pass covered it
            Install-DesktopRuntime -Need $m
            if (-not (Test-RuntimeInstalled $m)) { throw "The .NET installer finished, but $($m.Name) $($m.Version) is still missing." }
        }
        Write-Diag 'Required .NET runtime installed and verified.'
        return $true
    }

    # Unpack the MSI (an administrative install: files only, nothing registered)
    # to read what the NEW version needs while the old one is still in place.
    function Install-RuntimeForMsi {
        param([string]$MsiPath, [string]$Version)
        $dir = Join-Path $DownloadDir 'unpacked'
        $log = Join-Path $LogDir ("unpack-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))
        if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
        try {
            $p = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" -PassThru -ArgumentList @(
                '/a', "`"$MsiPath`"", '/qn', '/norestart', "TARGETDIR=`"$dir`"", '/l*v', "`"$log`"")
            [void]$p.Handle
            if (-not $p.WaitForExit(600000)) { throw "Unpacking the MSI did not finish within 10 minutes. See $log" }
            if ($p.ExitCode -ne 0) { throw "Could not unpack the MSI to read its .NET requirement (exit $($p.ExitCode)). See $log" }
            return (Install-RequiredRuntime -Folder $dir -For "UniFi Endpoint $Version")
        }
        finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    function Get-InstallFolder {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $k = $base.OpenSubKey('SOFTWARE\UniFi Identity Standard')
        $programFiles = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
        foreach ($dir in @($(if ($k) { [string]$k.GetValue('InstallLocation') }), (Join-Path $programFiles 'UniFi Identity Standard'))) {
            if ($dir -and (Test-Path -LiteralPath $dir)) { return $dir.TrimEnd('\') }
        }
        return $null
    }

    # A registered version is not proof the app works: the MSI finishes even
    # when its service cannot start. Start it if needed; throw if it will not run.
    function Assert-ServiceRunning {
        $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if (-not $svc) { Write-Diag "WARNING: Service '$ServiceName' is not registered; cannot confirm UniFi Endpoint runs."; return }
        if ($svc.StartType -eq 'Disabled') { Write-Diag "WARNING: Service '$ServiceName' is disabled on this device."; return }
        try {
            if ($svc.Status -ne 'Running') {
                Write-Diag "Service '$ServiceName' is $($svc.Status). Starting it."
                if ($svc.Status -eq 'Stopped') { $svc.Start() }
                $svc.WaitForStatus('Running', [TimeSpan]::FromSeconds(60))
            }
            Start-Sleep -Seconds 5   # catch a service that starts and then dies
            $svc.Refresh()
        }
        catch { throw "UniFi Endpoint is installed but its service '$ServiceName' does not start: $($_.Exception.Message)" }
        if ($svc.Status -ne 'Running') { throw "UniFi Endpoint is installed but its service '$ServiceName' stopped again after starting." }
        Write-Diag "Service '$ServiceName' is running."
    }

    # For a device whose UniFi Endpoint is already current: put back a missing
    # runtime and check the service. Returns $true if the runtime was missing.
    function Repair-CurrentInstall {
        param([string]$Version)
        $dir = Get-InstallFolder
        $fixed = $false
        if ($dir) { $fixed = Install-RequiredRuntime -Folder $dir -For "UniFi Endpoint $Version" }
        else      { Write-Diag 'WARNING: Install folder not found; could not check the .NET requirement.' }
        Assert-ServiceRunning
        return $fixed
    }

#endregion

#region ------------------------- Install / Remove -----------------------------

    function Invoke-Msi {
        param([string[]]$Arguments, [string]$Action, [switch]$NotInstalledIsOk)

        Write-Diag "msiexec $($Arguments -join ' ')"
        $p = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" `
                           -ArgumentList $Arguments -Wait -PassThru -NoNewWindow
        $code = $p.ExitCode
        Write-Diag "$Action exit code: $code"

        switch ($code) {
            0       { return @{ Success = $true;  Reboot = $false; Code = 0 } }
            3010    { return @{ Success = $true;  Reboot = $true;  Code = 3010 } }
            1641    { return @{ Success = $true;  Reboot = $true;  Code = 1641 } }
            1605    { return @{ Success = [bool]$NotInstalledIsOk; Reboot = $false; Code = 1605 } }
            default { return @{ Success = $false; Reboot = $false; Code = $code } }
        }
    }

    # ---- Preserving a device's existing settings on update --------------------
    # An update started by the version monitor's auto-response runs with the
    # component's DEFAULT variables, not the values a site was installed with.
    # Passing defaults on upgrade would reset ORG_DOMAIN, VPN and startup options.
    # So on an update, read what Ubiquiti persisted in HKLM and pass it back.
    # Ubiquiti documents the value names but not the key path, so search the
    # vendor keys (bounded depth) for a key holding them.
    $PersistedMap = [ordered]@{
        OrgDomain            = 'ORG_DOMAIN'
        LaunchAtStartup      = 'LAUNCH_AT_STARTUP'
        ConnectWiFiOnStartup = 'CONNECT_WIFI_ON_STARTUP'
        ConnectVpnOnStartup  = 'CONNECT_VPN_ON_STARTUP'
        AutoReconnectWiFi    = 'AUTO_RECONNECT_WIFI'
        # CheckUpdate is deliberately NOT preserved: it is always set from
        # usrCheckUpdate so existing installs are switched off the self-updater.
    }

    function Find-SettingsKey {
        param($Key, [string]$Path, [int]$Depth)
        if (-not $Key) { return $null }
        $names = @($Key.GetValueNames())
        if (($names -contains 'OrgDomain') -or ($names -contains 'LaunchAtStartup')) {
            return @{ Key = $Key; Path = $Path }
        }
        if ($Depth -le 0) { return $null }
        foreach ($sub in $Key.GetSubKeyNames()) {
            $hit = Find-SettingsKey -Key $Key.OpenSubKey($sub) -Path "$Path\$sub" -Depth ($Depth - 1)
            if ($hit) { return $hit }
        }
        return $null
    }

    function Get-ExistingSettings {
        foreach ($viewName in @('Registry64', 'Registry32')) {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine,
                                                               [Microsoft.Win32.RegistryView]::$viewName)
            foreach ($rootPath in @('SOFTWARE', 'SOFTWARE\Policies')) {
                $root = $base.OpenSubKey($rootPath)
                if (-not $root) { continue }
                foreach ($vendor in @($root.GetSubKeyNames() | Where-Object { $_ -like 'Ubiquiti*' -or $_ -like 'UniFi*' })) {
                    $hit = Find-SettingsKey -Key $root.OpenSubKey($vendor) -Path "$rootPath\$vendor" -Depth 3
                    if (-not $hit) { continue }
                    $vals = @{}
                    foreach ($name in $PersistedMap.Keys) {
                        $v = $hit.Key.GetValue($name)
                        if ($null -eq $v) { continue }
                        $s = ([string]$v).Trim()
                        if ($name -eq 'OrgDomain') {
                            if ($s -match '^[A-Za-z0-9][A-Za-z0-9.\-]{0,252}$') { $vals[$PersistedMap[$name]] = $s }
                        } elseif ($s -match '^[01]$') {
                            $vals[$PersistedMap[$name]] = $s
                        }
                    }
                    $enforce = $false
                    foreach ($n in @($hit.Key.GetValueNames() | Where-Object { $_ -like 'Enforce*' })) {
                        if (([string]$hit.Key.GetValue($n)).Trim() -eq '1') { $enforce = $true }
                    }
                    return @{ Path = "HKLM\$($hit.Path) ($viewName)"; Values = $vals; Enforce = $enforce }
                }
            }
        }
        return $null
    }

    $script:Existing = $null

    function Get-InstallProperties {
        $cfg = [ordered]@{
            ORG_DOMAIN              = $OrgDomain
            LAUNCH_AT_STARTUP       = $LaunchAtStartup
            CONNECT_WIFI_ON_STARTUP = $ConnectWiFi
            CONNECT_VPN_ON_STARTUP  = $ConnectVpn
            AUTO_RECONNECT_WIFI     = $AutoReconnect
        }
        $enforce = $EnforceConfig
        if ($script:Existing) {
            foreach ($k in @($script:Existing.Values.Keys)) { $cfg[$k] = $script:Existing.Values[$k] }
            if ($script:Existing.Enforce) { $enforce = '1' }
            Write-Diag ("Keeping existing settings from {0}: {1}" -f $script:Existing.Path,
                        (($script:Existing.Values.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ' '))
        }

        $props = @()
        if ($cfg['ORG_DOMAIN']) { $props += "ORG_DOMAIN=`"$($cfg['ORG_DOMAIN'])`"" }
        foreach ($k in @('LAUNCH_AT_STARTUP', 'CONNECT_WIFI_ON_STARTUP', 'CONNECT_VPN_ON_STARTUP', 'AUTO_RECONNECT_WIFI')) {
            $props += "$k=$($cfg[$k])"
        }
        $props += @(
            "CHECK_UPDATE=$CheckUpdate"
            "ADD_DESKTOP_SHORTCUT=$DesktopShortcut"
            'LAUNCH_AFTER_INSTALL=0'
        )
        if ($enforce -eq '1') {
            Write-Diag 'Enforcement locks enabled - users cannot change these settings locally.'
            $props += @(
                'ENFORCE_CONFIG_ORG_DOMAIN=1'
                'ENFORCE_CONFIG_CHECK_UPDATE=1'
                'ENFORCE_CONFIG_LAUNCH_AT_STARTUP=1'
                'ENFORCE_CONFIG_CONNECT_WIFI_ON_STARTUP=1'
                'ENFORCE_CONFIG_CONNECT_VPN_ON_STARTUP=1'
            )
        }
        if ($ExtraArgs) { $props += $ExtraArgs }
        return $props
    }

    function Install-FromMsi {
        param([string]$MsiPath)
        $msiArgs = @('/i', "`"$MsiPath`"", '/qn', '/norestart', '/l*v', "`"$MsiLog`"") + (Get-InstallProperties)
        return (Invoke-Msi -Arguments $msiArgs -Action 'Install')
    }

    # Runs a Burn bundle's own cached uninstaller quietly. Success is judged by
    # the registration disappearing, not the exit code: Burn relaunches itself
    # from a temp copy, so the process we start can exit before the work is done.
    function Remove-BurnBundle {
        param($App)
        $fail = { param($m) Write-Diag "WARNING: $m"; @{ Success = $false; Reboot = $false; Code = -1 } }
        if ($App.UninstallString -notmatch '^\s*"?(?<exe>[A-Za-z]:\\[^"]+?\.exe)"?\s+/uninstall') {
            return (& $fail "Unrecognised uninstall string for $($App.ProductCode).")
        }
        $exe   = $Matches['exe']
        $cache = (Join-Path $env:ProgramData 'Package Cache') + '\'
        if (-not $exe.StartsWith($cache, [StringComparison]::OrdinalIgnoreCase)) {
            return (& $fail "Bundle uninstaller is outside the Package Cache ($exe); not running it.")
        }
        if (-not (Test-Path -LiteralPath $exe)) {
            return (& $fail "Bundle uninstaller is missing from the Package Cache ($exe).")
        }
        try { Assert-UbiquitiSignature -Path $exe } catch { return (& $fail $_.Exception.Message) }

        $log = Join-Path $LogDir ("bundle-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))
        Write-Diag "Running bundle uninstaller: $exe /uninstall /quiet /norestart"
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName        = $exe
        $psi.Arguments       = "/uninstall /quiet /norestart /log `"$log`""
        $psi.UseShellExecute = $false
        $p = [System.Diagnostics.Process]::Start($psi)
        if (-not $p.WaitForExit(900000)) { return (& $fail 'Bundle uninstaller did not finish within 15 minutes.') }
        $code = $p.ExitCode
        Write-Diag "Bundle uninstall exit code: $code"

        for ($i = 0; $i -lt 12; $i++) {
            if (-not (@(Get-UniFiEndpoint) | Where-Object { $_.ProductCode -eq $App.ProductCode })) {
                return @{ Success = $true; Reboot = ($code -eq 3010 -or $code -eq 1641); Code = $code }
            }
            Start-Sleep -Seconds 5
        }
        return (& $fail "Bundle registration $($App.ProductCode) is still present after its uninstaller ran. See $log")
    }

    function Uninstall-UniFiEndpoint {
        # MSIs first; a bundle is then removed by its own uninstaller.
        $installed = @(Get-UniFiEndpoint | Sort-Object IsBundle)
        if ($installed.Count -eq 0) {
            Write-Diag 'Nothing to uninstall - product not present.'
            return @{ Success = $true; Reboot = $false; Code = 0 }
        }
        $overall = @{ Success = $true; Reboot = $false; Code = 0 }
        foreach ($app in $installed) {
            Write-Diag "Removing '$($app.DisplayName)' v$($app.DisplayVersion) ($($app.ProductCode))"
            if ($app.IsMsi -and $app.ProductCode -match '^\{[0-9A-Fa-f\-]{36}\}$') {
                $r = Invoke-Msi -Arguments @('/x', $app.ProductCode, '/qn', '/norestart', '/l*v', "`"$MsiLog`"") `
                                -Action 'Uninstall' -NotInstalledIsOk
            } elseif ($app.IsBundle) {
                $r = Remove-BurnBundle -App $app
            } else {
                Write-Diag "'$($app.DisplayName)' is neither an MSI nor a Ubiquiti installer bundle; not removing it automatically."
                $r = @{ Success = $false; Reboot = $false; Code = -1 }
            }
            if (-not $r.Success) { $overall.Success = $false; $overall.Code = $r.Code }
            if ($r.Reboot)       { $overall.Reboot  = $true }
        }
        return $overall
    }

    # After Install mode has a current MSI in place: remove any installer-bundle
    # registration older than it (left behind when the device was first set up
    # from Ubiquiti's .exe). If removing the bundle takes the MSI with it,
    # install the MSI again. Returns whether that reinstall was needed.
    function Remove-StaleBundles {
        param([string]$MsiPath)
        $all       = @(Get-UniFiEndpoint)
        $msiNewest = $null
        foreach ($a in @($all | Where-Object { $_.IsMsi })) {
            $v = ConvertTo-Version $a.DisplayVersion
            if ($v -and ((-not $msiNewest) -or ($v -gt $msiNewest))) { $msiNewest = $v }
        }
        if (-not $msiNewest) { return @{ Reinstalled = $false; Reboot = $false } }
        $stale = @($all | Where-Object { $_.IsBundle -and ((ConvertTo-Version $_.DisplayVersion) -lt $msiNewest) })
        if ($stale.Count -eq 0) { return @{ Reinstalled = $false; Reboot = $false } }

        # Capture settings first, in case the reinstall below is needed.
        if (($KeepExisting -eq '1') -and -not $script:Existing) { $script:Existing = Get-ExistingSettings }
        foreach ($b in $stale) {
            Write-Diag "Removing stale '$($b.DisplayName)' v$($b.DisplayVersion) registration left by Ubiquiti's .exe installer ($($b.ProductCode), $($b.View))"
            [void](Remove-BurnBundle -App $b)
        }
        Start-Sleep -Seconds 5
        if (@(Get-UniFiEndpoint | Where-Object { $_.IsMsi -and ((ConvertTo-Version $_.DisplayVersion) -ge $msiNewest) }).Count -gt 0) {
            return @{ Reinstalled = $false; Reboot = $false }
        }
        Write-Diag 'WARNING: Removing the old installer registration also removed UniFi Endpoint. Installing it again.'
        $r = Install-FromMsi -MsiPath $MsiPath
        if (-not $r.Success) { throw "Install after removing the old installer registration failed (exit $($r.Code)). See $MsiLog" }
        Start-Sleep -Seconds 5
        $mv = ConvertTo-Version (Get-MsiProductVersion -Path $MsiPath)
        if (-not @(Get-UniFiEndpoint | Where-Object { $_.IsMsi -and ((ConvertTo-Version $_.DisplayVersion) -ge $mv) }).Count) {
            throw "msiexec returned $($r.Code) after the old installer registration was removed, but UniFi Endpoint is not registered. See $MsiLog"
        }
        return @{ Reinstalled = $true; Reboot = $r.Reboot }
    }

#endregion

#region ---------------------------- Main -------------------------------------

    Write-Diag "$ScriptName starting. Mode = $Mode | Source = $Source"
    Write-Diag "Host: $env:COMPUTERNAME | OS: $((Get-CimInstance Win32_OperatingSystem).Caption)"

    if (-not [Environment]::Is64BitOperatingSystem) {
        throw 'UniFi Endpoint requires a 64-bit version of Windows.'
    }

    $before = @(Get-UniFiEndpoint)
    if ($before.Count -gt 0) {
        Write-Diag ("Detected: {0}" -f (($before | ForEach-Object { "$($_.DisplayName) v$($_.DisplayVersion)" }) -join '; '))
    } else {
        Write-Diag 'UniFi Endpoint not currently installed.'
    }

    # ---------------- Uninstall ----------------
    if ($Mode -match '^(?i)uninstall$') {
        $r = Uninstall-UniFiEndpoint
        if (-not $r.Success) { throw "Uninstall failed (exit $($r.Code)). See $MsiLog" }
        Start-Sleep -Seconds 5
        if (@(Get-UniFiEndpoint).Count -gt 0) { throw 'Uninstall reported success but the product is still registered.' }
        if ($r.Reboot) { Write-Diag 'WARNING: Windows reports a reboot is required to finish removal. No reboot was forced.' }
        Write-DattoResult -Status 'REMOVED' -Message 'UniFi Endpoint uninstalled and verified absent.'
    }
    # ------------- Install, already current: exit without downloading -------------
    elseif ($alreadyCurrent = Get-CurrentWithoutDownload -Installed $before) {
        $fixed  = Repair-CurrentInstall -Version $alreadyCurrent
        $status = if ($fixed) { 'REPAIRED' } else { 'UP_TO_DATE' }
        $detail = if ($fixed) { 'already current; its missing .NET runtime was installed.' } else { 'already current; no download needed.' }
        if ($script:RuntimeReboot) {
            Write-Diag 'WARNING: Windows reports a reboot is required to finish. No reboot was forced.'
            $status = "${status}_REBOOT_REQUIRED"
        }
        Write-DattoResult -Status $status -Message "UniFi Endpoint $alreadyCurrent $detail" -Version "$alreadyCurrent"
    }
    else {
        # ------------- Install / Reinstall -------------
        $msi       = Resolve-Msi
        $targetVer = ConvertTo-Version $msi.Version
        $newest    = $null
        foreach ($app in $before) {
            $v = ConvertTo-Version $app.DisplayVersion
            if ($v -and ((-not $newest) -or ($v -gt $newest))) { $newest = $v }
        }

        if (($Mode -match '^(?i)install$') -and $newest -and ($newest -ge $targetVer)) {
            Write-Diag "Installed version $newest is current (available: $targetVer)."
            $c = Remove-StaleBundles -MsiPath $msi.Path
            $fixed = Repair-CurrentInstall -Version "$newest"
            $status = if ($c.Reinstalled) { 'REINSTALLED' } elseif ($fixed) { 'REPAIRED' } else { 'UP_TO_DATE' }
            if ($c.Reboot -or $script:RuntimeReboot) {
                Write-Diag 'WARNING: Windows reports a reboot is required to finish. No reboot was forced.'
                $status = "${status}_REBOOT_REQUIRED"
            }
            Write-DattoResult -Status $status -Message "UniFi Endpoint $newest already current." -Version "$newest"
        }
        else {
            # Before anything is removed or replaced: if the runtime cannot be
            # installed this throws, and the version in place stays as it is.
            try { [void](Install-RuntimeForMsi -MsiPath $msi.Path -Version $msi.Version) }
            catch { throw "UniFi Endpoint was not changed, because the .NET runtime it needs could not be confirmed. $($_.Exception.Message)" }

            $action = 'INSTALLED'
            if ($Mode -match '^(?i)reinstall$') {
                $action = 'REINSTALLED'
                if ($before.Count -gt 0) {
                    $u = Uninstall-UniFiEndpoint
                    if (-not $u.Success) { throw "Reinstall: removal failed (exit $($u.Code)); not installing over it. See $MsiLog" }
                    Start-Sleep -Seconds 5
                }
            }
            elseif ($newest) {
                $action = 'UPDATED'
                Write-Diag "Updating $newest -> $targetVer"
                if ($KeepExisting -eq '1') {
                    $script:Existing = Get-ExistingSettings
                    if (-not $script:Existing) {
                        Write-Diag 'WARNING: Could not find the existing UniFi Endpoint settings in HKLM; applying component variables instead.'
                    }
                }
            }

            $result = Install-FromMsi -MsiPath $msi.Path

            # 1638 = "another version of this product is already installed": the
            # MSI would not upgrade in place. Remove the old one, then install.
            if ((-not $result.Success) -and ($result.Code -eq 1638)) {
                Write-Diag 'WARNING: MSI would not upgrade in place (1638). Removing old version, then installing.'
                $u = Uninstall-UniFiEndpoint
                if (-not $u.Success) { throw "Could not remove old version (exit $($u.Code)). See $MsiLog" }
                Start-Sleep -Seconds 5
                $result = Install-FromMsi -MsiPath $msi.Path
            }
            if ((-not $result.Success) -and ($result.Code -eq 1618)) {
                throw 'Another installation is in progress on this device (1618). Re-run the job later.'
            }
            if (-not $result.Success) {
                throw "msiexec failed with exit code $($result.Code). See $MsiLog"
            }

            Start-Sleep -Seconds 5
            $after = @(Get-UniFiEndpoint)
            if ($after.Count -eq 0) {
                throw "msiexec returned $($result.Code) but no UniFi Endpoint registration was found. See $MsiLog"
            }
            $current = $after | Where-Object { (ConvertTo-Version $_.DisplayVersion) -ge $targetVer } | Select-Object -First 1
            if (-not $current) {
                throw ("msiexec returned $($result.Code) but installed version is still " +
                       (($after | ForEach-Object { $_.DisplayVersion }) -join ', ') + " (expected $targetVer).")
            }
            Write-Diag "Verified: $($current.DisplayName) v$($current.DisplayVersion)"

            if ($Mode -match '^(?i)install$') {
                $c = Remove-StaleBundles -MsiPath $msi.Path
                if ($c.Reboot) { $result.Reboot = $true }
                $after = @(Get-UniFiEndpoint)
            }

            if ($after.Count -gt 1) {
                Write-Diag ("WARNING: more than one UniFi Endpoint registration remains: " +
                            (($after | ForEach-Object { "$($_.DisplayName) v$($_.DisplayVersion) [$(if ($_.IsMsi) { 'MSI' } elseif ($_.IsBundle) { 'installer bundle' } else { 'other' }), $($_.View), $($_.ProductCode)]" }) -join '; ') +
                            ". Check them before using usrMode=Reinstall: it removes all of them and reinstalls with this component's variables, not the device's existing settings.")
            }
            Assert-ServiceRunning
            if ($result.Reboot -or $script:RuntimeReboot) {
                Write-Diag 'WARNING: Windows reports a reboot is required to finish. No reboot was forced.'
                $action = "${action}_REBOOT_REQUIRED"
            }
            if ($OrgDomain -and -not $script:Existing) { Write-Diag "Organization domain applied: $OrgDomain" }

            Write-DattoResult -Status $action `
                              -Message "UniFi Endpoint $($current.DisplayVersion) $($action.ToLower().Replace('_',' ')) and verified." `
                              -Version $current.DisplayVersion
        }

        if ($msi.Origin -eq 'Download') { Remove-Item -LiteralPath $msi.Path -Force -ErrorAction SilentlyContinue }
    }

    $exitCode = 0
}
catch {
    Write-Diag "ERROR: $($_.Exception.Message)"
    Write-DattoResult -Status 'FAILED' -Message $_.Exception.Message
    $exitCode = 1
}
finally {
    try { Stop-Transcript | Out-Null } catch { }
}

exit $exitCode

#endregion
