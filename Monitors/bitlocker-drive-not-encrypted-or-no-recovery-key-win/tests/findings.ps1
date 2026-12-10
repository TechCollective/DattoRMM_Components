# Runs the monitor's finding logic on made-up drives. The component's own copy is not beside this
# script, so the body is read from the checkout (CI sets GITHUB_WORKSPACE) and only two functions are loaded.
$ErrorActionPreference = 'Stop'
$body = Join-Path $env:GITHUB_WORKSPACE 'Monitors\bitlocker-drive-not-encrypted-or-no-recovery-key-win\bitlocker-drive-not-encrypted-or-no-recovery-key-win.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($body, [ref]$null, [ref]$null)
foreach ($fn in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    if ($fn.Name -in 'Get-DriveState', 'Get-VolumeFinding') { . ([scriptblock]::Create($fn.Extent.Text)) }
}

function Vol($Drive, $Conversion, $Protection, $Keys) { @{ Drive = $Drive; Conversion = $Conversion; Protection = $Protection; RecoveryKeys = $Keys } }
$failed = 0
function Check($Name, $Volumes, [string[]]$WantIds, [string]$WantText) {
    $found = @(Get-VolumeFinding $Volumes)
    $ids = ($found | ForEach-Object { $_.Id }) -join ','
    $text = ($found | ForEach-Object { $_.Value }) -join ' | '
    if ($ids -ne ($WantIds -join ',') -or ($WantText -and $text -notlike "*$WantText*")) {
        $script:failed++
        "FAIL $Name : got [$ids] '$text'"
    } else {
        "ok   $Name"
    }
}

Check 'encrypted, protected, key' @(Vol 'C:' 1 1 1) @()
Check 'decrypted drive' @(Vol 'C:' 0 0 0) @('BITLOCKER_NOT_ENCRYPTED') 'C: fully decrypted'
Check 'suspended, still has a key' @(Vol 'C:' 1 0 1) @('BITLOCKER_NOT_ENCRYPTED') 'C: fully encrypted, protection suspended'
Check 'protection unknown' @(Vol 'C:' 1 2 1) @('BITLOCKER_NOT_ENCRYPTED') 'protection status unknown'
Check 'encryption in progress' @(Vol 'C:' 2 1 1) @('BITLOCKER_NOT_ENCRYPTED') 'C: encryption in progress'
Check 'encrypted, no key' @(Vol 'C:' 1 1 0) @('BITLOCKER_NO_RECOVERY_KEY') 'no recovery key protector on C:'
Check 'decrypted drive with no key is not a key finding' @(Vol 'C:' 0 0 0) @('BITLOCKER_NOT_ENCRYPTED')
Check 'both findings, in check order, on different drives' @((Vol 'C:' 0 0 0), (Vol 'D:' 1 1 0)) @('BITLOCKER_NOT_ENCRYPTED', 'BITLOCKER_NO_RECOVERY_KEY') 'on D:'
Check 'one finding lists every drive' @((Vol 'C:' 0 0 0), (Vol 'D:' 0 0 0), (Vol 'E:' 1 1 1)) @('BITLOCKER_NOT_ENCRYPTED') 'C: fully decrypted, D: fully decrypted'
Check 'suspended and no key' @(Vol 'C:' 1 0 0) @('BITLOCKER_NOT_ENCRYPTED', 'BITLOCKER_NO_RECOVERY_KEY')
Check 'no drives' @() @()
if ($failed) { exit 1 }
'all findings checks passed'
