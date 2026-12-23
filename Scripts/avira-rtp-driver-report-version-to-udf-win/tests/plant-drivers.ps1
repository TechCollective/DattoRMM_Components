# Registers two stopped kernel drivers named rtp1 and rtp2 whose files are empty
# assemblies stamped with a file version. They are never started. One path is
# given as \SystemRoot\... and one as \??\C:\..., the two forms to normalise.
$ErrorActionPreference = 'Stop'
$dll = Join-Path $env:TEMP 'tc-rtp-fixture.dll'
Add-Type -OutputAssembly $dll -OutputType Library -TypeDefinition @'
[assembly: System.Reflection.AssemblyFileVersion("1.1.2611.10207")]
public class TcRtpFixture { }
'@
$drivers = Join-Path $env:SystemRoot 'System32\drivers'
$paths = @{ rtp1 = '\SystemRoot\System32\drivers\rtp1.sys'; rtp2 = "\??\$drivers\rtp2.sys" }
foreach ($name in 'rtp1', 'rtp2') {
    $file = Join-Path $drivers "$name.sys"
    Copy-Item -LiteralPath $dll -Destination $file
    (Get-Item -LiteralPath $file).LastWriteTime = [datetime]'2026-01-31T12:00:00'
    & sc.exe create $name type= kernel start= demand binPath= $paths[$name]
    if ($LASTEXITCODE -ne 0) { throw "sc.exe create $name failed with $LASTEXITCODE" }
}
Get-CimInstance Win32_SystemDriver | Where-Object { $_.Name -like 'rtp*' } | ForEach-Object { "PLANTED $($_.Name) $($_.PathName)" }
