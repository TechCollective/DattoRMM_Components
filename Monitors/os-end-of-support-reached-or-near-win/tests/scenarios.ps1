# Runs the monitor body once per scenario against a made-up device, with the date fixed at 2026-12-09.
# The body is run (a child scope sees the functions) after three cmdlets are shadowed by functions of the same name: Get-Date,
# Get-CimInstance (Win32_OperatingSystem, SoftwareLicensingProduct) and Get-ItemProperty (EditionID).
# It prints each scenario's name, the monitor's output and its exit code, for the step's outputContains.
$ErrorActionPreference = 'Stop'
$body = Get-ChildItem -Path $PSScriptRoot -Recurse -Filter 'os-end-of-support-reached-or-near-win.ps1' | Select-Object -First 1
if (-not $body) { throw 'The monitor body is not under the work folder; run the component once before this step.' }

function Get-Esu { param([string]$Name, [int]$Status = 1) @{ Name = $Name; Description = ''; Status = $Status } }
$year1 = Get-Esu 'Windows(R) Operating System, ESU-Year1 add-on for Windows 10'
$year2 = Get-Esu 'Windows(R) Operating System, ESU-Year2 add-on for Windows 10'
$year4 = Get-Esu 'Windows(R) Operating System, ESU-Year4 add-on for Windows 10'
$noYear = Get-Esu 'Windows(R) Operating System, ESU add-on'

# Build, ProductType (1 client, 3 server), EditionID, ESU licences, environment variables.
$scenarios = @(
    @{ Name = 'win11-24h2-pro-ended';        Build = 26100; Type = 1; Edition = 'Professional'; Licences = @() }
    @{ Name = 'win11-24h2-enterprise-ok';    Build = 26100; Type = 1; Edition = 'Enterprise'; Licences = @() }
    @{ Name = 'win11-24h2-enterprise-near';  Build = 26100; Type = 1; Edition = 'Enterprise'; Licences = @(); Env = @{ usrWarningDays = '400' } }
    @{ Name = 'win11-24h2-ltsc-ok';          Build = 26100; Type = 1; Edition = 'EnterpriseS'; Licences = @() }
    @{ Name = 'win10-22h2-no-esu';           Build = 19045; Type = 1; Edition = 'Professional'; Licences = @() }
    @{ Name = 'win10-22h2-no-esu-accepted';  Build = 19045; Type = 1; Edition = 'Professional'; Licences = @(); Env = @{ usrAcceptedFindings = 'os_end_of_support_reached' } }
    @{ Name = 'win10-esu-year1-ended';       Build = 19045; Type = 1; Edition = 'Professional'; Licences = @($year1) }
    @{ Name = 'win10-esu-year2-inactive';    Build = 19045; Type = 1; Edition = 'Professional'; Licences = @($year1, (Get-Esu $year2.Name 0)) }
    @{ Name = 'win10-esu-year1-and-2-ok';    Build = 19045; Type = 1; Edition = 'Professional'; Licences = @($year1, $year2) }
    @{ Name = 'win10-esu-year2-near';        Build = 19045; Type = 1; Edition = 'Professional'; Licences = @($year2); Env = @{ usrWarningDays = '400' } }
    @{ Name = 'win10-esu-year4-unknown';     Build = 19045; Type = 1; Edition = 'Professional'; Licences = @($year4) }
    @{ Name = 'win10-esu-year-unreadable';   Build = 19045; Type = 1; Edition = 'Professional'; Licences = @($noYear) }
    @{ Name = 'win11-24h2-esu-no-dates';     Build = 26100; Type = 1; Edition = 'Professional'; Licences = @($year1) }
    @{ Name = 'server-2019-ok';              Build = 17763; Type = 3; Edition = 'ServerStandard'; Licences = @() }
    @{ Name = 'unknown-build';               Build = 12345; Type = 1; Edition = 'Professional'; Licences = @() }
    @{ Name = 'unknown-build-accepted';      Build = 12345; Type = 1; Edition = 'Professional'; Licences = @(); Env = @{ usrAcceptedFindings = 'OS_SUPPORT_DATE_UNKNOWN' } }
)

foreach ($s in $scenarios) {
    $lics = ($s.Licences | ForEach-Object { "[pscustomobject]@{ Name = '$($_.Name)'; Description = '$($_.Description)'; LicenseStatus = $($_.Status) }" }) -join ', '
    $envLines = if ($s.Env) { ($s.Env.Keys | ForEach-Object { "`$env:$_ = '$($s.Env[$_])'" }) -join "`n" } else { '' }
    $wrapper = @"
function Get-Date { [datetime]'2026-12-09' }
function Get-ItemProperty { [pscustomobject]@{ EditionID = '$($s.Edition)' } }
function Get-CimInstance {
    param([string]`$ClassName)
    if (`$ClassName -eq 'Win32_OperatingSystem') { [pscustomobject]@{ BuildNumber = '$($s['Build'])'; ProductType = $($s.Type) } }
    else { @($lics) }
}
$envLines
& '$($body.FullName)'
exit `$LASTEXITCODE
"@
    $file = Join-Path $PSScriptRoot "scenario-$($s.Name).ps1"
    Set-Content -Path $file -Value $wrapper
    "=== $($s.Name)"
    & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file
    "$($s.Name): exit=$LASTEXITCODE"
}
