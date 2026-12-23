# Puts a stand-in Dropbox.exe, an empty assembly stamped with a file version, in
# a user's profile. There is no Dropbox in it.
$ErrorActionPreference = 'Stop'
$dll = Join-Path $env:TEMP 'tc-dropbox-fixture.dll'
Add-Type -OutputAssembly $dll -OutputType Library -TypeDefinition @'
[assembly: System.Reflection.AssemblyFileVersion("283.4.6250")]
public class TcDropboxFixture { }
'@
$folder = Join-Path $env:SystemDrive 'Users\Public\AppData\Local\Dropbox\Client'
New-Item -ItemType Directory -Path $folder -Force | Out-Null
Copy-Item -LiteralPath $dll -Destination (Join-Path $folder 'Dropbox.exe')
'PLANTED Dropbox'
