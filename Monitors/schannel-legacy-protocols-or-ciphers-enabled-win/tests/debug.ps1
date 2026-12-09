# TEMPORARY: what the runner's cipher suite configuration looks like. Removed before merge.
$n = 'TLS_RSA_WITH_3DES_EDE_CBC_SHA'
"build: $((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuildNumber)"
"suites before: $(@(Get-TlsCipherSuite).Count); legacy: $(@(Get-TlsCipherSuite | Where-Object { $_.Name -match '_RC4_|_3DES_' } | ForEach-Object { $_.Name }) -join ' ')"
foreach ($k in 'HKLM:\SOFTWARE\Policies\Microsoft\Cryptography\Configuration\SSL\00010002', 'HKLM:\SYSTEM\CurrentControlSet\Control\Cryptography\Configuration\Local\SSL\00010002') {
    $f = (Get-ItemProperty $k -ErrorAction SilentlyContinue).Functions
    "$k Functions: count $(@($f).Count); legacy: $(@($f | Where-Object { $_ -match '_RC4_|_3DES_' }) -join ' ')"
}
try { Enable-TlsCipherSuite -Name $n -ErrorAction Stop; 'enable: no error' } catch { "enable error: $($_.Exception.Message)" }
"by name after: $(@(Get-TlsCipherSuite -Name $n | ForEach-Object { $_.Name }) -join ' ')"
"legacy after: $(@(Get-TlsCipherSuite | Where-Object { $_.Name -match '_RC4_|_3DES_' } | ForEach-Object { $_.Name }) -join ' ')"
$f = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Cryptography\Configuration\Local\SSL\00010002').Functions
"local Functions after: legacy: $(@($f | Where-Object { $_ -match '_RC4_|_3DES_' }) -join ' ')"
"providers: $((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Cryptography\Providers\Microsoft SSL Protocol Provider\UM\00010002' -ErrorAction SilentlyContinue | Out-String).Trim().Length)"
"all suites: $(@(Get-TlsCipherSuite | ForEach-Object { $_.Name }) -join ' ')"
try { Disable-TlsCipherSuite -Name $n -ErrorAction Stop; 'disable: no error' } catch { "disable error: $($_.Exception.Message)" }
'debug done'
