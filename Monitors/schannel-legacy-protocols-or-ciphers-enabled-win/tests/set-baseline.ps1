# Sets the runner to the baseline: SSL 3.0, TLS 1.0 and TLS 1.1 off for client and server,
# no RC4 or 3DES cipher suite enabled, and no SCHANNEL\Ciphers key left from an earlier step.
# The suites are set in the policy list, which is the one Get-TlsCipherSuite returns when it
# exists (the runner image has one): Enable-TlsCipherSuite changes the local list under it.
$ErrorActionPreference = 'Stop'
$schannel = 'SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL'
foreach ($protocol in 'SSL 3.0', 'TLS 1.0', 'TLS 1.1') {
    foreach ($side in 'Client', 'Server') {
        $key = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey("$schannel\Protocols\$protocol\$side")
        $key.SetValue('Enabled', 0, 'DWord')
        $key.Close()
    }
}
$policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Cryptography\Configuration\SSL\00010002'
$modern = @(Get-TlsCipherSuite | ForEach-Object { $_.Name } | Where-Object { $_ -notmatch '_RC4_|_3DES_' })
New-Item $policy -Force | Out-Null
Set-ItemProperty $policy -Name Functions -Value ($modern -join ',')
foreach ($cipher in 'RC4 128/128', 'RC4 64/128', 'RC4 56/128', 'RC4 40/128', 'Triple DES 168') {
    [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree("$schannel\Ciphers\$cipher", $false)
}
'baseline set'
