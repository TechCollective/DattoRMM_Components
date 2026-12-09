<#
.SYNOPSIS
    Datto RMM Monitor - SChannel - Legacy Protocols Or Ciphers Enabled [Win]

.DESCRIPTION
    Alerts when SChannel still allows SSL 3.0, TLS 1.0, TLS 1.1, RC4 or 3DES.
    Five findings, each accepted on its own:

      SSL3_ENABLED, TLS10_ENABLED, TLS11_ENABLED
          the protocol is on for the client or the server: Enabled under
          SCHANNEL\Protocols\<protocol>\Client|Server is not 0, or is not set
          and the Windows default for this build is on
      RC4_ENABLED, 3DES_ENABLED
          Get-TlsCipherSuite lists a suite using the cipher, and the cipher's
          SCHANNEL\Ciphers subkeys do not all have Enabled 0

      usrAcceptedFindings   comma-separated finding IDs this site has agreed
                            to keep; they are not reported (default empty)

    Not knowing is treated as a fault: bad input or a setting that cannot be
    read exits 1 with "Check could not run".

    Exit 0 = healthy, Exit 1 = alert. Read-only; changes nothing.

.NOTES
    Category: Monitors (permanent) | Script type: PowerShell | Runs as: SYSTEM
    A security baseline monitor: the alert format and usrAcceptedFindings are
    described in Monitors/ntlm-ntlmv1-allowed-win/README.md.
#>
$ErrorActionPreference = 'Stop'

function Write-Result {
    param([string]$Status, [int]$Code, [string[]]$Diagnostic)
    Write-Output '<-Start Result->'
    Write-Output "STATUS=$Status"
    Write-Output '<-End Result->'
    if ($Diagnostic) {
        Write-Output '<-Start Diagnostic->'
        $Diagnostic | Write-Output
        Write-Output '<-End Diagnostic->'
    }
    exit $Code
}

# The Enabled value of an HKLM key, or $null when the key or the value is not there.
# .NET, not the registry provider: it reads '/' in 'RC4 128/128' as a path separator.
function Get-EnabledValue {
    param([string]$SubKey)
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($SubKey)
    if (-not $key) { return $null }
    try { return $key.GetValue('Enabled') } finally { $key.Close() }
}

try {
    $knownIds = @('SSL3_ENABLED', 'TLS10_ENABLED', 'TLS11_ENABLED', 'RC4_ENABLED', '3DES_ENABLED')
    $accepted = @("$env:usrAcceptedFindings".ToUpper() -split '[,\s]+' | Where-Object { $_ })
    foreach ($id in $accepted) {
        if ($knownIds -notcontains $id) {
            throw "usrAcceptedFindings names an unknown finding '$id'; the findings are: $($knownIds -join ', ')"
        }
    }

    # Each finding: Id, Value (what was found, for the STATUS line), Detail (for the diagnostic block).
    $findings = @()
    $schannel = 'SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL'

    $buildText = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuildNumber
    $build = 0
    if (-not [int]::TryParse("$buildText", [ref]$build)) { throw "the Windows build number '$buildText' is not a number" }

    # DefaultOn: what Windows does when Enabled is not set, from Microsoft's "Protocols in TLS/SSL (Schannel SSP)".
    # SSL 3.0 is off from Windows 10 1607 / Server 2016 (14393); TLS 1.1 is off before Windows 8 / Server 2012 (9200).
    $protocols = @(
        @{ Id = 'SSL3_ENABLED';  Name = 'SSL 3.0'; DefaultOn = ($build -lt 14393) },
        @{ Id = 'TLS10_ENABLED'; Name = 'TLS 1.0'; DefaultOn = $true },
        @{ Id = 'TLS11_ENABLED'; Name = 'TLS 1.1'; DefaultOn = ($build -ge 9200) }
    )
    foreach ($p in $protocols) {
        $anyOn = $false
        $sides = @()
        foreach ($side in 'Client', 'Server') {
            $enabled = Get-EnabledValue "$schannel\Protocols\$($p.Name)\$side"
            if ($null -eq $enabled) {
                $on = $p.DefaultOn
                $sides += "$($side.ToLower()) $(if ($on) { 'on' } else { 'off' }) by Windows default"
            } else {
                $on = "$enabled" -ne '0'
                $sides += "$($side.ToLower()) Enabled is $enabled"
            }
            if ($on) { $anyOn = $true }
        }
        if ($anyOn) {
            $found = "$($p.Name) $($sides -join ', ')"
            $findings += @{
                Id     = $p.Id
                Value  = "$found, baseline off"
                Detail = "$found (Windows build $build). Only Enabled 0 for client and server, or a Windows default of off, stops SChannel negotiating $($p.Name)."
            }
        }
    }

    # No Get-TlsCipherSuite before Windows 10 / Server 2016: there both ciphers are in the default suites.
    $suites = $null
    if (Get-Command Get-TlsCipherSuite -ErrorAction SilentlyContinue) {
        $suites = @(Get-TlsCipherSuite | ForEach-Object { $_.Name })
    }
    $ciphers = @(
        @{ Id = 'RC4_ENABLED';  Name = 'RC4';  Match = '_RC4_';  SubKeys = @('RC4 128/128', 'RC4 64/128', 'RC4 56/128', 'RC4 40/128') },
        @{ Id = '3DES_ENABLED'; Name = '3DES'; Match = '_3DES_'; SubKeys = @('Triple DES 168') }
    )
    foreach ($c in $ciphers) {
        if ($null -eq $suites) {
            $found = "$($c.Name) on by Windows default"
        } else {
            $matching = @($suites | Where-Object { $_ -match $c.Match })
            if ($matching.Count -eq 0) { continue }
            $found = "$($matching -join ' and ') enabled"
        }
        $notDisabled = @($c.SubKeys | Where-Object { "$(Get-EnabledValue "$schannel\Ciphers\$_")" -ne '0' })
        if ($notDisabled.Count -gt 0) {
            $findings += @{
                Id     = $c.Id
                Value  = "$found, baseline none"
                Detail = "$found, and Enabled is not 0 under SCHANNEL\Ciphers for: $($notDisabled -join ', '). Removing the cipher suites, or Enabled 0 on every $($c.Name) cipher key, stops SChannel using $($c.Name)."
            }
        }
    }

    $reported = @($findings | Where-Object { $accepted -notcontains $_.Id })
    $kept = @($findings | Where-Object { $accepted -contains $_.Id } | ForEach-Object { $_.Id })
    $suffix = if ($kept.Count -gt 0) { " (accepted: $($kept -join ', '))" } else { '' }

    if ($reported.Count -eq 0) {
        $healthyValue = if ($findings.Count -eq 0) { ': SSL 3.0, TLS 1.0, TLS 1.1, RC4 and 3DES are off' } else { '' }
        Write-Result "0 findings$healthyValue$suffix" 0
    }
    $noun = if ($reported.Count -eq 1) { 'finding' } else { 'findings' }
    $list = @($reported | ForEach-Object { "$($_.Id) ($($_.Value))" }) -join ', '
    $diag = @($reported | ForEach-Object { "$($_.Id): $($_.Detail)" })
    Write-Result "$($reported.Count) ${noun}: $list$suffix" 1 $diag
} catch {
    Write-Result "Check could not run: $(($_.Exception.Message -replace '[\r\n]+', ' ').Trim())" 1
}
