<#
.SYNOPSIS
    Datto RMM Monitor - BitLocker - Not Using AES-256 [Win]

.DESCRIPTION
    Alerts when a BitLocker-encrypted drive uses an encryption method that is
    not 256-bit. The Windows default is XTS-AES-128. A drive that is not
    encrypted is not a finding here. One finding:

      BITLOCKER_NOT_AES_256   an encrypted drive does not use AES-256 or XTS-AES-256

      usrAcceptedFindings   comma-separated finding IDs this site has agreed
                            to keep; they are not reported (default empty)

    The method is read with GetEncryptionMethod on each Win32_EncryptableVolume.
    A device without the BitLocker WMI namespace has no encrypted drive.

    Not knowing is treated as a fault: bad input or a drive whose method cannot
    be read exits 1 with "Check could not run".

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

# Win32_EncryptableVolume.GetEncryptionMethod: 0 is not encrypted. 2, 4 and 7 are 256-bit.
# The class page labels 7 differently; the method page is followed.
$methodNames = @{
    1 = 'AES-128 with Diffuser'; 2 = 'AES-256 with Diffuser'; 3 = 'AES-128'; 4 = 'AES-256'
    5 = 'hardware encryption'; 6 = 'XTS-AES-128'; 7 = 'XTS-AES-256'
}
$aes256 = @(2, 4, 7)

try {
    $knownIds = @('BITLOCKER_NOT_AES_256')
    $accepted = @("$env:usrAcceptedFindings".ToUpper() -split '[,\s]+' | Where-Object { $_ })
    foreach ($id in $accepted) {
        if ($knownIds -notcontains $id) {
            throw "usrAcceptedFindings names an unknown finding '$id'; the findings are: $($knownIds -join ', ')"
        }
    }

    try {
        $volumes = @(Get-CimInstance -Namespace 'root\CIMV2\Security\MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume)
    } catch [Microsoft.Management.Infrastructure.CimException] {
        # shortcut: any InvalidNamespace/InvalidClass is read as "BitLocker not installed"; upgrade if a device hides a real fault behind it.
        if ($_.Exception.NativeErrorCode -notin 'InvalidNamespace', 'InvalidClass') { throw }
        $volumes = @()
    }

    $weak = @()
    $encrypted = 0
    foreach ($volume in $volumes) {
        $name = if ($volume.DriveLetter) { $volume.DriveLetter } else { $volume.DeviceID }
        $result = Invoke-CimMethod -InputObject $volume -MethodName GetEncryptionMethod
        if ($result.ReturnValue -ne 0) {
            throw ("GetEncryptionMethod failed for $name with 0x{0:X}" -f [uint32]$result.ReturnValue)
        }
        $method = [int]$result.EncryptionMethod
        if ($method -eq 0) { continue }
        $encrypted++
        if ($aes256 -notcontains $method) {
            $label = if ($methodNames.ContainsKey($method)) { $methodNames[$method] } else { "unknown method $method" }
            $weak += "$name $label"
        }
    }

    # Each finding: Id, Value (what was found, for the STATUS line), Detail (for the diagnostic block).
    $findings = @()
    if ($weak.Count -gt 0) {
        $findings += @{
            Id     = 'BITLOCKER_NOT_AES_256'
            Value  = "$($weak -join ', '), baseline AES-256 or XTS-AES-256"
            Detail = "Encrypted drives not using a 256-bit method: $($weak -join ', '). The baseline is AES-256 or XTS-AES-256."
        }
    }

    $reported = @($findings | Where-Object { $accepted -notcontains $_.Id })
    $kept = @($findings | Where-Object { $accepted -contains $_.Id } | ForEach-Object { $_.Id })
    $suffix = if ($kept.Count -gt 0) { " (accepted: $($kept -join ', '))" } else { '' }

    if ($reported.Count -eq 0) {
        $healthyValue = if ($findings.Count -gt 0) {
            ''
        } elseif ($encrypted -gt 0) {
            ': every encrypted drive uses a 256-bit method'
        } else {
            ': no encrypted drive'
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
