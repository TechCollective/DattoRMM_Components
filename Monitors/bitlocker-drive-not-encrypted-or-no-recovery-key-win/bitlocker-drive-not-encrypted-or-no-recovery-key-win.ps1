<#
.SYNOPSIS
    Datto RMM Monitor - BitLocker - Drive Not Encrypted Or No Recovery Key [Win]

.DESCRIPTION
    Alerts when a fixed drive is not fully encrypted by BitLocker, or is
    encrypted with no recovery key. Two findings, each accepted on its own:

      BITLOCKER_NOT_ENCRYPTED    a fixed drive is not fully encrypted, or its
                                 protection is suspended or off
      BITLOCKER_NO_RECOVERY_KEY  an encrypted fixed drive has no numerical
                                 password (recovery key) protector

      usrAcceptedFindings   comma-separated finding IDs this site has agreed
                            to keep; they are not reported (default empty)

    Drives are the fixed drives with a letter (Win32_LogicalDisk, DriveType 3).
    State comes from Win32_EncryptableVolume. A device where BitLocker is not
    installed has no such class, and its drives count as not encrypted.

    The monitor reads which kinds of protector a drive has, never the protector
    itself: a recovery key is never read, so it cannot reach the output. It says
    nothing about where a key is escrowed or about the encryption method.

    Not knowing is treated as a fault: bad input or a drive that cannot be read
    exits 1 with "Check could not run".

    Exit 0 = healthy, Exit 1 = alert. Read-only; changes nothing.

.NOTES
    Category: Monitors (permanent) | Script type: PowerShell | Runs as: SYSTEM
    A security baseline monitor: the alert format and usrAcceptedFindings are
    described in Monitors/ntlm-ntlmv1-allowed-win/README.md.
    tests/findings.ps1 runs Get-VolumeFinding and Get-DriveState on made-up
    drives; keep them free of side effects and of reads from the device.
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

# Words for a drive's state, from Win32_EncryptableVolume ConversionStatus and ProtectionStatus.
function Get-DriveState {
    param($Volume)
    if ($Volume['Conversion'] -eq 1 -and $Volume['Protection'] -eq 0) { return 'fully encrypted, protection suspended' }
    if ($Volume['Conversion'] -eq 1 -and $Volume['Protection'] -ne 1) { return 'fully encrypted, protection status unknown' }
    @('fully decrypted', 'fully encrypted', 'encryption in progress', 'decryption in progress',
        'encryption paused', 'decryption paused')[$Volume['Conversion']]
}

# Each volume: Drive, Conversion (ConversionStatus), Protection (ProtectionStatus), RecoveryKeys (count of
# numerical password protectors). Returns findings: Id, Value (for the STATUS line), Detail (diagnostic line).
function Get-VolumeFinding {
    param($Volumes)
    $notEncrypted = @($Volumes | Where-Object { $_.Conversion -ne 1 -or $_.Protection -ne 1 })
    $noKey = @($Volumes | Where-Object { $_.Conversion -ne 0 -and $_.RecoveryKeys -eq 0 })
    if ($notEncrypted.Count -gt 0) {
        $list = @($notEncrypted | ForEach-Object { "$($_.Drive) $(Get-DriveState $_)" }) -join ', '
        @{
            Id     = 'BITLOCKER_NOT_ENCRYPTED'
            Value  = "$list, baseline fully encrypted with protection on"
            Detail = "Fixed drive not fully encrypted, or with protection suspended: $list."
        }
    }
    if ($noKey.Count -gt 0) {
        $list = @($noKey | ForEach-Object { $_.Drive }) -join ', '
        @{
            Id     = 'BITLOCKER_NO_RECOVERY_KEY'
            Value  = "no recovery key protector on $list, baseline 1 or more"
            Detail = "Encrypted drive with no numerical password (recovery key) protector: $list."
        }
    }
}

function Get-FixedVolume {
    $letters = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object { $_.DeviceID })
    $bitlocker = @{}
    try {
        Get-CimInstance -Namespace 'root/CIMv2/Security/MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -ErrorAction Stop |
            ForEach-Object { $bitlocker[$_.DriveLetter] = $_ }
    } catch {
        # No such namespace means BitLocker is not installed; any other error is not knowing.
        if ("$($_.Exception.NativeErrorCode)" -ne 'InvalidNamespace') { throw }
    }
    foreach ($letter in $letters) {
        $volume = $bitlocker[$letter]
        if (-not $volume) {
            @{ Drive = $letter; Conversion = 0; Protection = 0; RecoveryKeys = 0 }
            continue
        }
        $conversion = Invoke-CimMethod -InputObject $volume -MethodName GetConversionStatus
        $protection = Invoke-CimMethod -InputObject $volume -MethodName GetProtectionStatus
        # Type 3 is a numerical password. Only the protector IDs come back, never the passwords.
        $keys = Invoke-CimMethod -InputObject $volume -MethodName GetKeyProtectors -Arguments @{ KeyProtectorType = [uint32]3 }
        foreach ($call in $conversion, $protection, $keys) {
            if ($call.ReturnValue -ne 0) { throw "BitLocker state of $letter could not be read (error 0x$('{0:X}' -f $call.ReturnValue))" }
        }
        @{
            Drive        = $letter
            Conversion   = [int]$conversion.ConversionStatus
            Protection   = [int]$protection.ProtectionStatus
            RecoveryKeys = @($keys.VolumeKeyProtectorID).Count
        }
    }
}

try {
    $knownIds = @('BITLOCKER_NOT_ENCRYPTED', 'BITLOCKER_NO_RECOVERY_KEY')
    $accepted = @("$env:usrAcceptedFindings".ToUpper() -split '[,\s]+' | Where-Object { $_ })
    foreach ($id in $accepted) {
        if ($knownIds -notcontains $id) {
            throw "usrAcceptedFindings names an unknown finding '$id'; the findings are: $($knownIds -join ', ')"
        }
    }

    $volumes = @(Get-FixedVolume)
    $findings = @(Get-VolumeFinding $volumes)

    $reported = @($findings | Where-Object { $accepted -notcontains $_.Id })
    $kept = @($findings | Where-Object { $accepted -contains $_.Id } | ForEach-Object { $_.Id })
    $suffix = if ($kept.Count -gt 0) { " (accepted: $($kept -join ', '))" } else { '' }

    if ($reported.Count -eq 0) {
        $healthyValue = if ($findings.Count -gt 0) {
            ''
        } elseif ($volumes.Count -eq 0) {
            ': no fixed drives'
        } else {
            ": $(@($volumes | ForEach-Object { $_.Drive }) -join ', ') fully encrypted, with a recovery key"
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
