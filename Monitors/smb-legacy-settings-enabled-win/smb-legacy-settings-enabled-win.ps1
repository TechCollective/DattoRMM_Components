<#
.SYNOPSIS
    Datto RMM Monitor - SMB - Legacy Settings Enabled [Win]

.DESCRIPTION
    Alerts when SMBv1 is enabled or SMB signing is not required, on the server
    or the client side. Four findings, each accepted on its own:

      SMB1_SERVER_ENABLED               Get-SmbServerConfiguration EnableSMB1Protocol is True
      SMB1_CLIENT_ENABLED               the mrxsmb10 driver exists and its Start is not 4
      SMB_SERVER_SIGNING_NOT_REQUIRED   Get-SmbServerConfiguration RequireSecuritySignature is not True
      SMB_CLIENT_SIGNING_NOT_REQUIRED   Get-SmbClientConfiguration RequireSecuritySignature is not True

      usrAcceptedFindings   comma-separated finding IDs this site has agreed
                            to keep; they are not reported (default empty)

    Not knowing is treated as a fault: bad input or a setting that cannot be
    read exits 1 with "Check could not run".

    Exit 0 = healthy, Exit 1 = alert. Read-only; changes nothing.

.NOTES
    Category: Monitors (permanent) | Script type: PowerShell | Runs as: SYSTEM
    Needs the SMB cmdlets: Windows 8 / Server 2012 or later. A security
    baseline monitor: the alert format and usrAcceptedFindings are described in
    Monitors/ntlm-ntlmv1-allowed-win/README.md.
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

try {
    $knownIds = @('SMB1_SERVER_ENABLED', 'SMB1_CLIENT_ENABLED', 'SMB_SERVER_SIGNING_NOT_REQUIRED', 'SMB_CLIENT_SIGNING_NOT_REQUIRED')
    $accepted = @("$env:usrAcceptedFindings".ToUpper() -split '[,\s]+' | Where-Object { $_ })
    foreach ($id in $accepted) {
        if ($knownIds -notcontains $id) {
            throw "usrAcceptedFindings names an unknown finding '$id'; the findings are: $($knownIds -join ', ')"
        }
    }

    # Each finding: Id, Value (what was found, for the STATUS line), Detail (for the diagnostic block).
    $findings = @()

    $server = Get-SmbServerConfiguration
    $client = Get-SmbClientConfiguration

    if ($server.EnableSMB1Protocol -eq $true) {
        $findings += @{
            Id     = 'SMB1_SERVER_ENABLED'
            Value  = 'EnableSMB1Protocol is True, baseline False'
            Detail = 'Get-SmbServerConfiguration EnableSMB1Protocol is True. The device accepts SMBv1 connections.'
        }
    }

    # The SMBv1 client is the mrxsmb10 driver. No key: SMBv1 is not installed. Start 4: disabled.
    $mrxsmb10 = 'HKLM:\SYSTEM\CurrentControlSet\Services\mrxsmb10'
    if (Test-Path $mrxsmb10) {
        $prop = (Get-ItemProperty -Path $mrxsmb10).PSObject.Properties['Start']
        $start = if ($prop) { "$($prop.Value)" } else { 'not set' }
        if ($start -ne '4') {
            $findings += @{
                Id     = 'SMB1_CLIENT_ENABLED'
                Value  = "mrxsmb10 Start is $start, baseline 4"
                Detail = "The SMBv1 client driver mrxsmb10 is installed and its Start is $start. Only 4 (disabled) or no driver stops the device making SMBv1 connections."
            }
        }
    }

    if ($server.RequireSecuritySignature -ne $true) {
        $findings += @{
            Id     = 'SMB_SERVER_SIGNING_NOT_REQUIRED'
            Value  = "server RequireSecuritySignature is $($server.RequireSecuritySignature), baseline True"
            Detail = "Get-SmbServerConfiguration RequireSecuritySignature is $($server.RequireSecuritySignature). The device accepts SMB connections that are not signed."
        }
    }

    if ($client.RequireSecuritySignature -ne $true) {
        $findings += @{
            Id     = 'SMB_CLIENT_SIGNING_NOT_REQUIRED'
            Value  = "client RequireSecuritySignature is $($client.RequireSecuritySignature), baseline True"
            Detail = "Get-SmbClientConfiguration RequireSecuritySignature is $($client.RequireSecuritySignature). The device connects to SMB servers that do not sign."
        }
    }

    $reported = @($findings | Where-Object { $accepted -notcontains $_.Id })
    $kept = @($findings | Where-Object { $accepted -contains $_.Id } | ForEach-Object { $_.Id })
    $suffix = if ($kept.Count -gt 0) { " (accepted: $($kept -join ', '))" } else { '' }

    if ($reported.Count -eq 0) {
        $healthyValue = if ($findings.Count -eq 0) { ': SMBv1 is off and SMB signing is required, server and client' } else { '' }
        Write-Result "0 findings$healthyValue$suffix" 0
    }
    $noun = if ($reported.Count -eq 1) { 'finding' } else { 'findings' }
    $list = @($reported | ForEach-Object { "$($_.Id) ($($_.Value))" }) -join ', '
    $diag = @($reported | ForEach-Object { "$($_.Id): $($_.Detail)" })
    Write-Result "$($reported.Count) ${noun}: $list$suffix" 1 $diag
} catch {
    Write-Result "Check could not run: $(($_.Exception.Message -replace '[\r\n]+', ' ').Trim())" 1
}
