<#
.SYNOPSIS
    Datto RMM Script - IIS - Contain Web Server [Win]

.DESCRIPTION
    Contains an IIS web server that cannot be patched (for example NemesIIS,
    CVE-2026-142748, on Windows Server 2012 R2) without isolating the device,
    so it stays online in Datto RMM and remote support keeps working.

    It only adds Windows Firewall rules, in the group "TC Web Containment":
      - Inbound: blocks TCP 80, 443, every port an IIS site is bound to, and
        usrExtraPorts. Block rules beat allow rules, so this holds even where
        another rule allows web traffic. usrScope picks all sources, or only
        addresses outside the private and link-local ranges (LAN users keep
        working).
      - Outbound (usrOutbound = Yes): blocks the IIS worker process
        (w3wp.exe) from reaching addresses outside the private ranges, so a
        compromised site cannot fetch a payload. LAN databases stay reachable.
    Nothing else is touched: no other rule, profile, service or setting. The
    Datto agent, ScreenConnect and backup agents are not affected.

    usrMode = Check   reports IIS, its ports and whether it is contained.
    usrMode = Contain adds (or replaces) the rules. Does nothing where IIS is
                      not installed.
    usrMode = Release removes every rule whose name starts
                      "TC Web Containment - ", including the one the
                      isolation-restore tool adds.

    Exit codes:
      0  Done: checked, contained, released, or IIS not installed.
      1  An input variable was refused. Nothing was changed.
      2  Failed, or the rules exist but Windows Firewall is not enforcing
         them (a profile in use is off, or Group Policy ignores local rules).
         Also: this Windows has no NetSecurity module (older than 2012).

    Prints exactly one STATUS=<word> line, last.

    Test hook: TC_TEST_NO_IIS=1 makes it behave as if IIS were not installed.
#>
$ErrorActionPreference = 'Stop'

$RulePrefix = 'TC Web Containment - '
$Group      = 'TC Web Containment'
$InRule     = $RulePrefix + 'Block inbound web'
$OutRule    = $RulePrefix + 'Block IIS worker outbound'
$IisConfig  = Join-Path $env:SystemRoot 'System32\inetsrv\config\applicationHost.config'
# Ranges a LAN uses (RFC 1918 private, RFC 3927 link-local) plus loopback.
# "Outside these" is how the script means "the internet".
$LocalV4    = @('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '169.254.0.0/16', '127.0.0.0/8')
$PublicV6   = '2000::/3'   # IPv6 global unicast; unique-local and link-local stay reachable

$script:UdfNumber = $null

# ------------------------------------------------------------------ helpers
function Write-Udf {
    param([string]$Text)
    if (-not $script:UdfNumber) { return }
    $value = $Text
    if ($value.Length -gt 255) { $value = $value.Substring(0, 255) }
    $key = 'HKLM:\SOFTWARE\CentraStage'
    if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
    New-ItemProperty -Path $key -Name ('Custom' + $script:UdfNumber) -Value $value -PropertyType String -Force | Out-Null
    Write-Output ('UDF ' + $script:UdfNumber + ' set to: ' + $value)
}

function Exit-Component {
    param([string]$Status, [int]$Code, [string]$Message, [string]$UdfText)
    if ($Message) { Write-Output $Message }
    if ($UdfText) { Write-Udf ($UdfText + ' ' + (Get-Date -Format 'yyyy-MM-dd')) }
    Write-Output ('STATUS=' + $Status)
    exit $Code
}

function Exit-Refused {
    param([string]$Message)
    Write-Output ('Refused: ' + $Message + ' Nothing was changed.')
    Write-Output 'STATUS=REFUSED'
    exit 1
}

function ConvertTo-Number ([string]$Ip) {
    $b = ([System.Net.IPAddress]::Parse($Ip)).GetAddressBytes()
    [Array]::Reverse($b)
    return [int64][BitConverter]::ToUInt32($b, 0)
}

function ConvertTo-Address ([int64]$Number) {
    $b = [BitConverter]::GetBytes([uint32]$Number)
    [Array]::Reverse($b)
    return (New-Object System.Net.IPAddress -ArgumentList (, [byte[]]$b)).ToString()
}

function Get-InternetRange {
    # The IPv4 ranges NOT in $LocalV4, as firewall "start-end" ranges, plus IPv6 global unicast.
    $blocks = foreach ($cidr in $LocalV4) {
        $parts = $cidr -split '/'
        $start = ConvertTo-Number $parts[0]
        New-Object psobject -Property @{ Start = $start; End = $start + [int64][math]::Pow(2, 32 - [int]$parts[1]) - 1 }
    }
    $ranges = @()
    $next = [int64]0
    foreach ($b in ($blocks | Sort-Object Start)) {
        if ($b.Start -gt $next) { $ranges += (ConvertTo-Address $next) + '-' + (ConvertTo-Address ($b.Start - 1)) }
        if ($b.End + 1 -gt $next) { $next = $b.End + 1 }
    }
    $last = [int64][uint32]::MaxValue
    if ($next -le $last) { $ranges += (ConvertTo-Address $next) + '-' + (ConvertTo-Address $last) }
    return @($ranges + $PublicV6)
}

function Get-ContainmentRule {
    return @(Get-NetFirewallRule -PolicyStore PersistentStore -ErrorAction SilentlyContinue |
             Where-Object { $_.DisplayName -like ($RulePrefix + '*') })
}

function Get-IisPort {
    # 80 and 443, plus every http/https binding in IIS's own config file (no IIS module needed).
    $ports = @(80, 443)
    if (Test-Path $IisConfig) {
        [xml]$cfg = Get-Content $IisConfig -Raw
        foreach ($site in $cfg.configuration.'system.applicationHost'.sites.site) {
            foreach ($binding in $site.bindings.binding) {
                if ($binding.protocol -notmatch '^https?$') { continue }
                $port = ($binding.bindingInformation -split ':')[-2]
                Write-Output ("  Site '" + $site.name + "' listens on " + $binding.protocol + ' port ' + $port)
                if ($port -match '^\d+$') { $ports += [int]$port }
            }
        }
    }
    $script:IisPorts = @($ports | Sort-Object -Unique)
}

function Test-Enforced {
    # True when Windows Firewall will actually apply local rules on the networks in use.
    # Reasons go to $script:EnforceNotes, not the pipeline, so the caller gets a clean boolean.
    $script:EnforceNotes = @()
    $inUse = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | ForEach-Object {
        if ("$($_.NetworkCategory)" -eq 'DomainAuthenticated') { 'Domain' } else { "$($_.NetworkCategory)" }
    } | Sort-Object -Unique)
    if (-not $inUse.Count) { $inUse = @('Domain', 'Private', 'Public') }
    $ok = $true
    foreach ($p in Get-NetFirewallProfile -PolicyStore ActiveStore) {
        if ($inUse -notcontains "$($p.Name)") { continue }
        if ("$($p.Enabled)" -eq 'False') {
            $script:EnforceNotes += 'Windows Firewall is OFF for the ' + $p.Name + ' profile, which is in use: the rules do nothing there.'
            $ok = $false
        }
        if ("$($p.AllowLocalFirewallRules)" -eq 'False') {
            $script:EnforceNotes += 'Group Policy ignores local firewall rules on the ' + $p.Name + ' profile: the rules do nothing there.'
            $ok = $false
        }
    }
    return $ok
}

# ------------------------------------------------------------------- inputs
$mode = ('' + $env:usrMode).Trim().ToLowerInvariant()
if (@('check', 'contain', 'release') -notcontains $mode) {
    Exit-Refused ("usrMode must be Check, Contain or Release, not '" + $env:usrMode + "'.")
}

$scope = ('' + $env:usrScope).Trim().ToLowerInvariant()
if (-not $scope) { $scope = 'all' }
if (@('all', 'internet') -notcontains $scope) {
    Exit-Refused ("usrScope must be All sources or Internet only, not '" + $env:usrScope + "'.")
}

$outbound = ('' + $env:usrOutbound).Trim().ToLowerInvariant()
if (-not $outbound) { $outbound = 'yes' }
if (@('yes', 'no') -notcontains $outbound) {
    Exit-Refused ("usrOutbound must be Yes or No, not '" + $env:usrOutbound + "'.")
}

$extraPorts = @()
$extraText = ('' + $env:usrExtraPorts).Trim()
if ($extraText) {
    foreach ($item in ($extraText -split ',')) {
        $item = $item.Trim()
        if ($item -notmatch '^\d{1,5}$' -or [int]$item -lt 1 -or [int]$item -gt 65535) {
            Exit-Refused ("usrExtraPorts must be TCP port numbers 1-65535 separated by commas; '" + $item + "' is not one.")
        }
        $extraPorts += [int]$item
    }
}

$udfText = ('' + $env:usrUdfNumber).Trim()
if ($udfText) {
    if ($udfText -notmatch '^\d{1,3}$' -or [int]$udfText -lt 1 -or [int]$udfText -gt 300) {
        Exit-Refused ("usrUdfNumber must be 1-300 or blank, not '" + $udfText + "'.")
    }
    $script:UdfNumber = [int]$udfText
}

if (-not (Get-Command New-NetFirewallRule -ErrorAction SilentlyContinue)) {
    Exit-Component 'UNSUPPORTED' 2 'This Windows has no NetSecurity module (needs Windows Server 2012 / Windows 8 or later).'
}

# -------------------------------------------------------------------- state
# TC_TEST_NO_IIS=1 is a test hook: act as if IIS were absent (CI runners ship with IIS).
$iis = if ($env:TC_TEST_NO_IIS -eq '1') { $null } else { Get-Service W3SVC -ErrorAction SilentlyContinue }
$existing = Get-ContainmentRule

try {
    # --------------------------------------------------------------- release
    if ($mode -eq 'release') {
        if (-not $existing.Count) {
            Exit-Component 'NOTHING_TO_RELEASE' 0 'No containment rules found.' 'IIS NOT CONTAINED'
        }
        foreach ($r in $existing) {
            Remove-NetFirewallRule -Name $r.Name -PolicyStore PersistentStore
            Write-Output ("Removed rule '" + $r.DisplayName + "'")
        }
        if ((Get-ContainmentRule).Count) { Exit-Component 'FAILED' 2 'Some containment rules are still present.' }
        Exit-Component 'RELEASED' 0 'Web traffic is no longer blocked by this component.' 'IIS RELEASED'
    }

    # ---------------------------------------------------------------- report
    if (-not $iis) {
        $msg = 'IIS is not installed: nothing to contain.'
        if ($existing.Count) { $msg += ' (' + $existing.Count + ' old containment rule(s) remain; run Release to remove them.)' }
        Exit-Component 'NOT_INSTALLED' 0 $msg 'IIS NOT INSTALLED'
    }
    Write-Output ('IIS is installed (W3SVC ' + $iis.Status + ').')
    if (Get-Command Get-WindowsFeature -ErrorAction SilentlyContinue) {
        $aspNet = @(Get-WindowsFeature Web-Asp-Net, Web-Asp-Net45 | Where-Object Installed | ForEach-Object Name)
        if ($aspNet.Count) { Write-Output ('ASP.NET features installed: ' + ($aspNet -join ', ')) }
        else { Write-Output 'No ASP.NET features installed.' }
    }
    Get-IisPort
    $ports = @(($script:IisPorts + $extraPorts) | Sort-Object -Unique)

    if ($mode -eq 'check') {
        if (-not $existing.Count) {
            Exit-Component 'NOT_CONTAINED' 0 ('Not contained. Contain would block TCP ' + ($ports -join ', ') + '.') 'IIS NOT CONTAINED'
        }
        $existing | ForEach-Object { Write-Output ("Rule present: '" + $_.DisplayName + "'") }
        if (-not (Test-Enforced)) { Exit-Component 'INEFFECTIVE' 2 ($script:EnforceNotes -join [Environment]::NewLine) 'IIS CONTAINMENT INEFFECTIVE' }
        Exit-Component 'CONTAINED' 0 'Contained.' 'IIS CONTAINED'
    }

    # --------------------------------------------------------------- contain
    foreach ($r in $existing) {
        Remove-NetFirewallRule -Name $r.Name -PolicyStore PersistentStore
        Write-Output ("Replacing rule '" + $r.DisplayName + "'")
    }

    $internet = Get-InternetRange
    $inRemote = if ($scope -eq 'internet') { $internet } else { 'Any' }
    New-NetFirewallRule -PolicyStore PersistentStore -DisplayName $InRule -Group $Group `
        -Direction Inbound -Action Block -Protocol TCP -LocalPort ($ports | ForEach-Object { "$_" }) `
        -RemoteAddress $inRemote -Profile Any `
        -Description 'Blocks inbound web traffic to an IIS server that cannot be patched. Remove with the component in Release mode.' |
        Out-Null
    $who = if ($scope -eq 'internet') { 'addresses outside the private ranges' } else { 'all sources' }
    Write-Output ('Blocked inbound TCP ' + ($ports -join ', ') + ' from ' + $who + '.')

    if ($outbound -eq 'yes') {
        $workers = @(
            (Join-Path $env:SystemRoot 'System32\inetsrv\w3wp.exe'),
            (Join-Path $env:SystemRoot 'SysWOW64\inetsrv\w3wp.exe')
        ) | Where-Object { Test-Path $_ }
        $n = 0
        foreach ($w in $workers) {
            $n++
            $name = if ($n -eq 1) { $OutRule } else { $OutRule + ' (' + $n + ')' }
            New-NetFirewallRule -PolicyStore PersistentStore -DisplayName $name -Group $Group `
                -Direction Outbound -Action Block -Program $w -RemoteAddress $internet -Profile Any `
                -Description 'Stops the IIS worker process reaching the internet. LAN addresses stay reachable.' |
                Out-Null
            Write-Output ('Blocked ' + $w + ' from reaching addresses outside the private ranges.')
        }
        if (-not $n) { Write-Output 'No w3wp.exe found; outbound rule not added.' }
    }

    $active = @(Get-NetFirewallRule -PolicyStore ActiveStore -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -eq $InRule })
    if (-not $active.Count) { Exit-Component 'FAILED' 2 'The inbound rule was created but is not in the active policy.' }
    if (-not (Test-Enforced)) { Exit-Component 'INEFFECTIVE' 2 ($script:EnforceNotes -join [Environment]::NewLine) 'IIS CONTAINMENT INEFFECTIVE' }

    Exit-Component 'CONTAINED' 0 'Contained. The Datto agent and remote support are not affected.' ('IIS CONTAINED ' + ($ports -join ','))
} catch {
    Exit-Component 'FAILED' 2 ('Failed: ' + $_.Exception.Message)
}
