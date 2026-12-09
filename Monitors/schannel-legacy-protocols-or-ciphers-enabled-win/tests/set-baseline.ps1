# Sets the runner to the baseline: SSL 3.0, TLS 1.0 and TLS 1.1 off for client and server,
# no RC4 or 3DES cipher suite enabled, and no SCHANNEL\Ciphers key left from an earlier step.
$ErrorActionPreference = 'Stop'
$schannel = 'SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL'
foreach ($protocol in 'SSL 3.0', 'TLS 1.0', 'TLS 1.1') {
    foreach ($side in 'Client', 'Server') {
        $key = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey("$schannel\Protocols\$protocol\$side")
        $key.SetValue('Enabled', 0, 'DWord')
        $key.Close()
    }
}
Get-TlsCipherSuite | Where-Object { $_.Name -match '_RC4_|_3DES_' } | ForEach-Object { Disable-TlsCipherSuite -Name $_.Name }
foreach ($cipher in 'RC4 128/128', 'RC4 64/128', 'RC4 56/128', 'RC4 40/128', 'Triple DES 168') {
    [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKeyTree("$schannel\Ciphers\$cipher", $false)
}
'baseline set'
