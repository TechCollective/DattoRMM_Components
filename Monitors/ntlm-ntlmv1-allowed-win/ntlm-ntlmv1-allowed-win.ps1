<#
.SYNOPSIS
    Datto RMM Monitor - NTLM - NTLMv1 Allowed [Win]

.DESCRIPTION
    Alerts when the LAN Manager authentication level (LmCompatibilityLevel) is
    anything but 5, the only level that sends NTLMv2 only and refuses LM and
    NTLMv1. A value that is not set is judged as 3, the Windows default.

      usrAcceptedFindings   comma-separated finding IDs this site has agreed
                            to keep; they are not reported (default empty)

    Not knowing is treated as a fault: bad input or an unreadable registry
    exits 1 with "Check could not run".

    Exit 0 = healthy, Exit 1 = alert. Read-only; changes nothing.

.NOTES
    Category: Monitors (permanent) | Script type: PowerShell | Runs as: SYSTEM
    PowerShell 2.0-compatible. The first security baseline monitor: the alert
    format and usrAcceptedFindings are described in the README for the others.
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
    $knownIds = @('NTLMV1_ALLOWED')
    $accepted = @("$env:usrAcceptedFindings".ToUpper() -split '[,\s]+' | Where-Object { $_ })
    foreach ($id in $accepted) {
        if ($knownIds -notcontains $id) {
            throw "usrAcceptedFindings names an unknown finding '$id'; the findings are: $($knownIds -join ', ')"
        }
    }

    # Each finding: Id, Value (what was found, for the STATUS line), Detail (for the diagnostic block).
    $findings = @()

    $lsa = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa'
    $prop = $lsa.PSObject.Properties['LmCompatibilityLevel']
    if ($prop) {
        $level = "$($prop.Value)"
        $found = "LmCompatibilityLevel is $level"
    } else {
        # Not set: Windows Vista / Server 2008 and later behave as level 3.
        $level = '3'
        $found = 'LmCompatibilityLevel is not set, Windows default 3'
    }
    if ($level -ne '5') {
        $findings += @{
            Id     = 'NTLMV1_ALLOWED'
            Value  = "$found, baseline 5"
            Detail = "$found. Only level 5 sends NTLMv2 only and refuses LM and NTLMv1."
        }
    }

    $reported = @($findings | Where-Object { $accepted -notcontains $_.Id })
    $kept = @($findings | Where-Object { $accepted -contains $_.Id } | ForEach-Object { $_.Id })
    $suffix = if ($kept.Count -gt 0) { " (accepted: $($kept -join ', '))" } else { '' }

    if ($reported.Count -eq 0) {
        $healthyValue = if ($findings.Count -eq 0) { ": $found" } else { '' }
        Write-Result "0 findings$healthyValue$suffix" 0
    }
    $noun = if ($reported.Count -eq 1) { 'finding' } else { 'findings' }
    $list = @($reported | ForEach-Object { "$($_.Id) ($($_.Value))" }) -join ', '
    $diag = @($reported | ForEach-Object { "$($_.Id): $($_.Detail)" })
    Write-Result "$($reported.Count) ${noun}: $list$suffix" 1 $diag
} catch {
    Write-Result "Check could not run: $(($_.Exception.Message -replace '[\r\n]+', ' ').Trim())" 1
}
