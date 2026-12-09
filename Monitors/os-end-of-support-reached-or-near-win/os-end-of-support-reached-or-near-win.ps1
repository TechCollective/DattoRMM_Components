<#
.SYNOPSIS
    Datto RMM Monitor - OS - End Of Support Reached Or Near [Win]

.DESCRIPTION
    Alerts when the installed Windows version is past its end of support, or
    within the warning window of it. One finding at most:

      OS_END_OF_SUPPORT_REACHED   the support end date has passed
      OS_END_OF_SUPPORT_NEAR      the support end date is within usrWarningDays
      OS_SUPPORT_DATE_UNKNOWN     the version, or an ESU year, is not in the table below

      usrWarningDays        days before the end date the alert starts (default 90)
      usrAcceptedFindings   comma-separated finding IDs this site has agreed
                            to keep; they are not reported (default empty)

    The end dates are in the table below, updated by pull request. The monitor
    makes no network lookup. A device with an activated Extended Security
    Updates licence is supported until the end of the highest ESU year that is
    licensed on the device itself; the same warning window applies to that date.

    Not knowing is treated as a fault: bad input or an unreadable licence exits
    1 with "Check could not run". Exit 0 = healthy, Exit 1 = alert. Read-only.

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

function Get-Day { param([string]$Text) [datetime]::ParseExact($Text, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }

# The support table. Update it by pull request; the README says how.
#   Class  Standard = Home, Pro, Enterprise, Education; LTSC = Enterprise LTSB/LTSC; Server = any server edition
#   Build  Win32_OperatingSystem.BuildNumber
#   Std    end of support for Home and Pro (and for a row with no separate Enterprise date)
#   Ent    end of support for Enterprise and Education
#   Esu    end of each Extended Security Updates year, year 1 first; empty when none is offered
# Dates are from Microsoft's lifecycle pages as remembered on 2026-12-09, not re-read; the README says to check them.
function Get-Row {
    param([string]$Class, [int]$Build, [string]$Name, [string]$Std, [string]$Ent = '', [string[]]$Esu = @())
    if (-not $Ent) { $Ent = $Std }
    [pscustomobject]@{ Class = $Class; Build = $Build; Name = $Name; Std = (Get-Day $Std); Ent = (Get-Day $Ent); Esu = @($Esu | ForEach-Object { Get-Day $_ }) }
}
$win10Esu = @('2026-10-13', '2027-10-12', '2028-10-10')
$win2012Esu = @('2024-10-08', '2025-10-14', '2026-10-13')
$supportTable = @(
    Get-Row Standard 7601 'Windows 7' '2020-01-14'
    Get-Row Standard 9600 'Windows 8.1' '2023-01-10'
    Get-Row Standard 19044 'Windows 10 21H2' '2023-06-13' '2024-06-11'
    Get-Row Standard 19045 'Windows 10 22H2' '2025-10-14' -Esu $win10Esu
    Get-Row Standard 22000 'Windows 11 21H2' '2023-10-10' '2024-10-08'
    Get-Row Standard 22621 'Windows 11 22H2' '2024-10-08' '2025-10-14'
    Get-Row Standard 22631 'Windows 11 23H2' '2025-11-11' '2026-11-10'
    Get-Row Standard 26100 'Windows 11 24H2' '2026-10-13' '2027-10-12'
    Get-Row Standard 26200 'Windows 11 25H2' '2027-10-12' '2028-10-10'
    Get-Row LTSC 10240 'Windows 10 Enterprise 2015 LTSB' '2025-10-14'
    Get-Row LTSC 14393 'Windows 10 Enterprise 2016 LTSB' '2026-10-13'
    Get-Row LTSC 17763 'Windows 10 Enterprise 2019 LTSC' '2029-01-09'
    Get-Row LTSC 19044 'Windows 10 Enterprise 2021 LTSC' '2027-01-12'
    Get-Row LTSC 26100 'Windows 11 Enterprise 2024 LTSC' '2029-10-09'
    Get-Row Server 7601 'Windows Server 2008 R2' '2020-01-14'
    Get-Row Server 9200 'Windows Server 2012' '2023-10-10' -Esu $win2012Esu
    Get-Row Server 9600 'Windows Server 2012 R2' '2023-10-10' -Esu $win2012Esu
    Get-Row Server 14393 'Windows Server 2016' '2027-01-12'
    Get-Row Server 17763 'Windows Server 2019' '2029-01-09'
    Get-Row Server 20348 'Windows Server 2022' '2031-10-14'
    Get-Row Server 26100 'Windows Server 2025' '2034-10-10'
)

try {
    $knownIds = @('OS_END_OF_SUPPORT_REACHED', 'OS_END_OF_SUPPORT_NEAR', 'OS_SUPPORT_DATE_UNKNOWN')
    $accepted = @("$env:usrAcceptedFindings".ToUpper() -split '[,\s]+' | Where-Object { $_ })
    foreach ($id in $accepted) {
        if ($knownIds -notcontains $id) {
            throw "usrAcceptedFindings names an unknown finding '$id'; the findings are: $($knownIds -join ', ')"
        }
    }

    $warnText = "$env:usrWarningDays".Trim()
    if (-not $warnText) { $warnText = '90' }
    if ($warnText -notmatch '^\d{1,4}$' -or [int]$warnText -gt 3650) {
        throw "usrWarningDays must be a whole number of days from 0 to 3650, not '$warnText'"
    }
    $warnDays = [int]$warnText

    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $build = [int]$os.BuildNumber
    $edition = "$((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').EditionID)"
    $class = if ($os.ProductType -ne 1) { 'Server' } elseif ($edition -eq 'EnterpriseS') { 'LTSC' } else { 'Standard' }
    $row = @($supportTable | Where-Object { $_.Class -eq $class -and $_.Build -eq $build }) | Select-Object -First 1
    $today = (Get-Date).Date

    # Each finding: Id, Value (what was found, for the STATUS line), Detail (for the diagnostic block).
    $findings = @()
    $healthyValue = ''

    if (-not $row) {
        $findings += @{
            Id     = 'OS_SUPPORT_DATE_UNKNOWN'
            Value  = "$class build $build, edition $edition is not in the support table, baseline listed"
            Detail = "$class build $build (edition $edition) is not in the support table in the script, so its end of support is unknown. Add it to the table; the README says how."
        }
    } else {
        $end = if ($edition -match 'Enterprise|Education') { $row.Ent } else { $row.Std }
        $label = "$($row.Name) (build $build)"
        $via = ''
        $unknownEsu = ''

        # The ESU licence is read only when it can change the answer.
        if ($end.AddDays(-$warnDays) -le $today) {
            $years = @()
            foreach ($lic in @(Get-CimInstance -ClassName SoftwareLicensingProduct | Where-Object { $_.LicenseStatus -eq 1 -and "$($_.Name) $($_.Description)" -match 'ESU' })) {
                if ("$($lic.Name) $($lic.Description)" -notmatch 'Year\s*-?\s*(\d)') {
                    throw "an activated ESU licence was found but its year cannot be read from '$($lic.Name)'"
                }
                $years += [int]$Matches[1]
            }
            if ($years.Count -gt 0) {
                $year = ($years | Measure-Object -Maximum).Maximum
                if ($year -le $row.Esu.Count) {
                    $esuEnd = $row.Esu[$year - 1]
                    if ($esuEnd -gt $end) { $end = $esuEnd }
                    $via = " with ESU year $year"
                } else {
                    $unknownEsu = "ESU year $year is not in the support table for $label"
                }
            }
        }

        $endText = $end.ToString('yyyy-MM-dd')
        $days = ($end - $today).Days
        if ($unknownEsu) {
            $findings += @{
                Id     = 'OS_SUPPORT_DATE_UNKNOWN'
                Value  = "$unknownEsu, baseline listed"
                Detail = "$label has an activated ESU licence, but $unknownEsu. Add its end date to the table; the README says how."
            }
        } elseif ($days -lt 0) {
            $findings += @{
                Id     = 'OS_END_OF_SUPPORT_REACHED'
                Value  = "$label$via ended $endText, baseline supported"
                Detail = "$label$via left vendor support on $endText, $(-$days) days ago. It no longer gets security updates."
            }
        } elseif ($days -le $warnDays) {
            $findings += @{
                Id     = 'OS_END_OF_SUPPORT_NEAR'
                Value  = "$label$via ends $endText in $days days, baseline more than $warnDays days"
                Detail = "$label$via leaves vendor support on $endText, in $days days. The warning window is $warnDays days."
            }
        } else {
            $healthyValue = ": $label$via is supported until $endText"
        }
    }

    $reported = @($findings | Where-Object { $accepted -notcontains $_.Id })
    $kept = @($findings | Where-Object { $accepted -contains $_.Id } | ForEach-Object { $_.Id })
    $suffix = if ($kept.Count -gt 0) { " (accepted: $($kept -join ', '))" } else { '' }

    if ($reported.Count -eq 0) {
        Write-Result "0 findings$healthyValue$suffix" 0
    }
    $noun = if ($reported.Count -eq 1) { 'finding' } else { 'findings' }
    $list = @($reported | ForEach-Object { "$($_.Id) ($($_.Value))" }) -join ', '
    $diag = @($reported | ForEach-Object { "$($_.Id): $($_.Detail)" })
    Write-Result "$($reported.Count) ${noun}: $list$suffix" 1 $diag
} catch {
    Write-Result "Check could not run: $(($_.Exception.Message -replace '[\r\n]+', ' ').Trim())" 1
}
