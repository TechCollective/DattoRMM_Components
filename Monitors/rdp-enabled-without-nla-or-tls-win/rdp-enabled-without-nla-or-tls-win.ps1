<#
.SYNOPSIS
    Datto RMM Monitor - RDP - Enabled Without NLA Or TLS [Win]

.DESCRIPTION
    Alerts when Remote Desktop is on without Network Level Authentication, or
    with its security layer set to RDP. Remote Desktop off is healthy. Two
    findings, each accepted on its own:

      RDP_NLA_NOT_REQUIRED     Remote Desktop is on and UserAuthentication is not 1
      RDP_SECURITY_LAYER_RDP   Remote Desktop is on and SecurityLayer is 0 (RDP)

      usrAcceptedFindings   comma-separated finding IDs this site has agreed
                            to keep; they are not reported (default empty)

    Each setting is read from Group Policy first
    (HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services), then from
    the local value under HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server.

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

# A setting's value and where it came from. The Group Policy value wins when it is set.
function Get-RdpSetting {
    param([string]$Name, [string]$LocalKey)
    $sources = @(
        @{ From = 'Group Policy'; Key = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' }
        @{ From = 'local'; Key = $LocalKey }
    )
    foreach ($source in $sources) {
        if (Test-Path $source.Key) {
            $prop = (Get-ItemProperty -Path $source.Key).PSObject.Properties[$Name]
            if ($prop) {
                return @{ Value = "$($prop.Value)"; Text = "$($source.From) $Name is $($prop.Value)" }
            }
        }
    }
    @{ Value = 'not set'; Text = "$Name is not set" }
}

try {
    $knownIds = @('RDP_NLA_NOT_REQUIRED', 'RDP_SECURITY_LAYER_RDP')
    $accepted = @("$env:usrAcceptedFindings".ToUpper() -split '[,\s]+' | Where-Object { $_ })
    foreach ($id in $accepted) {
        if ($knownIds -notcontains $id) {
            throw "usrAcceptedFindings names an unknown finding '$id'; the findings are: $($knownIds -join ', ')"
        }
    }

    # Each finding: Id, Value (what was found, for the STATUS line), Detail (for the diagnostic block).
    $findings = @()

    $terminalServer = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    $deny = Get-RdpSetting 'fDenyTSConnections' $terminalServer
    if ($deny.Value -eq 'not set') {
        throw 'fDenyTSConnections is not set, so whether Remote Desktop is on is unknown'
    }
    # 0 allows connections; any other value denies them.
    $rdpOn = $deny.Value -eq '0'

    if ($rdpOn) {
        $rdpTcp = "$terminalServer\WinStations\RDP-Tcp"

        $nla = Get-RdpSetting 'UserAuthentication' $rdpTcp
        if ($nla.Value -ne '1') {
            $findings += @{
                Id     = 'RDP_NLA_NOT_REQUIRED'
                Value  = "$($nla.Text), baseline 1"
                Detail = "Remote Desktop is on and $($nla.Text). Only 1 requires Network Level Authentication before a session starts."
            }
        }

        # 0 is RDP security, 1 negotiates TLS, 2 requires TLS. Not set is left to the NLA check.
        $layer = Get-RdpSetting 'SecurityLayer' $rdpTcp
        if ($layer.Value -eq '0') {
            $findings += @{
                Id     = 'RDP_SECURITY_LAYER_RDP'
                Value  = "$($layer.Text), baseline 1 or 2"
                Detail = "Remote Desktop is on and $($layer.Text) (RDP security). Only 1 (Negotiate) or 2 (TLS) lets a client check the server over TLS."
            }
        }
    }

    $reported = @($findings | Where-Object { $accepted -notcontains $_.Id })
    $kept = @($findings | Where-Object { $accepted -contains $_.Id } | ForEach-Object { $_.Id })
    $suffix = if ($kept.Count -gt 0) { " (accepted: $($kept -join ', '))" } else { '' }

    if ($reported.Count -eq 0) {
        $healthyValue = if ($findings.Count -gt 0) {
            ''
        } elseif ($rdpOn) {
            ': Remote Desktop is on, NLA is required and the security layer is not RDP'
        } else {
            ': Remote Desktop is off'
        }
        Write-Result "0 findings$healthyValue$suffix" 0
    }
    $noun = if ($reported.Count -eq 1) { 'finding' } else { 'findings' }
    $list = @($reported | ForEach-Object { "$($_.Id) ($($_.Value))" }) -join ', '
    $diag = @($reported | ForEach-Object { "$($_.Id): $($_.Detail)" })
    Write-Result "$($reported.Count) ${noun}: $list$suffix" 1 $diag
} catch {
    Write-Result "Check could not run: $(($_.Exception.Message -replace '[\r\n]+', ' ').Trim())" 1
}
