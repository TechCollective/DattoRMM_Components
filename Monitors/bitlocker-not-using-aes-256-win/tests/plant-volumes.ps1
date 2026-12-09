# Plants two small BitLocker-encrypted VHD drives on the runner: X: XTS-AES-128 and Y: XTS-AES-256.
$ErrorActionPreference = 'Stop'
if (-not (Get-Command Enable-BitLocker -ErrorAction SilentlyContinue)) {
    Install-WindowsFeature BitLocker | Out-Null
}
foreach ($drive in @(@{ Letter = 'X'; Method = 'XtsAes128' }, @{ Letter = 'Y'; Method = 'XtsAes256' })) {
    $vhd = Join-Path $env:TEMP "bitlocker-test-$($drive.Letter).vhd"
    $script = Join-Path $env:TEMP "bitlocker-test-$($drive.Letter).txt"
    @(
        "create vdisk file=`"$vhd`" maximum=64 type=expandable"
        'attach vdisk'
        'create partition primary'
        "format quick fs=ntfs label=BLTEST$($drive.Letter)"
        "assign letter=$($drive.Letter)"
    ) | Set-Content $script
    diskpart /s $script | Out-Null
    if (-not (Test-Path "$($drive.Letter):\")) { throw "$($drive.Letter): was not created" }
    Enable-BitLocker -MountPoint "$($drive.Letter):" -EncryptionMethod $drive.Method -RecoveryPasswordProtector -UsedSpaceOnly -SkipHardwareTest | Out-Null
}
'volumes planted'
