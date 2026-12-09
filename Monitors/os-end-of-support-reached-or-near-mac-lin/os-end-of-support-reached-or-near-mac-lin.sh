#!/bin/bash
# Datto RMM Monitor - OS - End Of Support Reached Or Near [Mac] [Lin]
#
# Alerts when the installed macOS, Ubuntu or Debian is past the end of vendor
# support, or ends it within the warning window. A security baseline monitor:
# the alert format and usrAcceptedFindings are described in
# Monitors/ntlm-ntlmv1-allowed-win/README.md.
#
#   OS_SUPPORT_ENDED     the OS is past its end-of-support date
#   OS_SUPPORT_ENDING    the end-of-support date is inside the warning window
#   OS_SUPPORT_UNKNOWN   the distribution or version is not in the table below
#
# Input variables:
#   usrWarningDays        days before end of support to start alerting, 1-365 (default 90)
#   usrAcceptedFindings   comma- or space-separated finding IDs this site keeps (default empty)
#
# Dates are in the tables below and are updated by pull request. No network
# lookup. Ubuntu: the extended-maintenance date counts only while Ubuntu Pro is
# attached with esm-infra enabled. Debian: the long-term-support date; paid
# extensions do not count.
#
# Read-only. Exit 0 healthy, 1 alert or could not check.

# shellcheck disable=SC2154  # the input variables arrive from Datto as environment variables
set -u
export LC_ALL=C
PATH="${PATH:-}:/usr/local/sbin:/usr/sbin:/sbin:/usr/local/bin:/usr/bin:/bin"

# ---------------------------------------------------------------- the tables
# Each line: version, last supported day (YYYY-MM-DD)[, extended maintenance end].
# Checked against the vendors' pages on 2026-12-09; see the README for sources.
# Where a vendor gives only a month, the last day of that month.
# macOS: Apple publishes no end date. A major is supported until the release
# three majors later ships (the current release and the two before it). A line
# ending in "est" is an estimate: nothing from Apple gives its date.
MAC_TABLE='10 2022-09-12 est
11 2023-09-26 est
12 2024-09-16
13 2025-09-15
14 2026-09-14
15 2027-09-15 est
26 2028-09-15 est'
# Ubuntu: standard support end, then the Ubuntu Pro extended-maintenance end (LTS only).
UBUNTU_TABLE='16.04 2021-04-30 2026-05-31
18.04 2023-05-31 2028-05-31
20.04 2025-05-31 2030-05-31
22.04 2027-05-31 2032-05-31
24.04 2029-05-31 2034-05-31
25.04 2026-01-15
25.10 2026-07-09
26.04 2031-05-31 2036-05-31'
# Debian: end of long-term support.
DEBIAN_TABLE='9 2022-06-30
10 2024-06-30
11 2026-08-31
12 2028-06-30
13 2030-06-30'
strAllIds="OS_SUPPORT_ENDED OS_SUPPORT_ENDING OS_SUPPORT_UNKNOWN"

# ------------------------------------------------------------------ output
blnEmitted=0
emit_result() {
	printf '%s\n' '<-Start Result->' "STATUS=${1//$'\n'/ }" '<-End Result->'
	blnEmitted=1
}
# One result block on every path, and never healthy, if the script dies first.
on_exit() {
	local code=$?
	if [ "$blnEmitted" -eq 0 ]; then
		local why="shell exit ${code}"
		[ "$code" -eq 0 ] && why="stopped by a signal"
		printf '%s\n' '<-Start Result->' "STATUS=Check failed before it could decide (${why}); see the component's raw job output for the error" '<-End Result->'
		exit 1
	fi
	exit "$code"
}
trap on_exit EXIT
refuse() { emit_result "Check could not run: $1"; exit 1; }

# ------------------------------------------------------------------- inputs
intWarn="${usrWarningDays:-90}"
intWarn="${intWarn//[[:space:]]/}"
case "$intWarn" in
	'' | *[!0-9]*) refuse "usrWarningDays must be a whole number 1-365 (given: '${intWarn}')" ;;
esac
if [ "${#intWarn}" -gt 3 ] || [ "$intWarn" -lt 1 ] || [ "$intWarn" -gt 365 ]; then
	refuse "usrWarningDays must be between 1 and 365 (given: ${intWarn})"
fi

arrAccepted=$(printf '%s' "${usrAcceptedFindings:-}" | tr '[:lower:],' '[:upper:] ')
for strId in $arrAccepted; do
	case " $strAllIds " in
		*" $strId "*) ;;
		*) refuse "usrAcceptedFindings names an unknown finding '${strId}'; the findings are: ${strAllIds// /, }" ;;
	esac
done

# ------------------------------------------------------------------- dates
# Days since 1970-01-01 for YYYY-MM-DD, in plain arithmetic: BSD and GNU date differ.
day_number() {
	local y=$((10#${1%%-*})) rest=${1#*-} m d
	m=$((10#${rest%%-*})); d=$((10#${rest#*-}))
	[ "$m" -le 2 ] && y=$((y - 1))
	if [ "$m" -gt 2 ]; then m=$((m - 3)); else m=$((m + 9)); fi
	local era=$((y / 400)) yoe=$((y % 400))
	local doy=$(((153 * m + 2) / 5 + d - 1))
	echo $((era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468))
}
strToday="${tcTestToday:-$(date -u +%Y-%m-%d)}"
intToday=$(day_number "$strToday")

# table_row TABLE KEY -> the rest of the matching line, empty if none
table_row() {
	local k r
	while read -r k r; do
		if [ "$k" = "$2" ]; then printf '%s' "$r"; return 0; fi
	done <<EOF_TABLE
$1
EOF_TABLE
	return 0
}

# ------------------------------------------------------------- what is here
# The tc* variables exist for the Tier 1 test: they stand in for the machine.
if [ -n "${tcTestMacVersion:-}" ] || { [ -z "${tcTestOsRelease:-}" ] && [ "$(uname -s)" = "Darwin" ]; }; then
	strVersion="${tcTestMacVersion:-$(sw_vers -productVersion 2>/dev/null)}"
	[ -n "$strVersion" ] || refuse "sw_vers did not report a macOS version"
	strName="macOS $strVersion"
	strRow=$(table_row "$MAC_TABLE" "${strVersion%%.*}")
else
	strRelease="${tcTestOsRelease:-/etc/os-release}"
	[ -r "$strRelease" ] || refuse "$strRelease cannot be read"
	# Read, not sourced: the file is data. Values may be quoted.
	strOsId=$(sed -n 's/^ID=//p' "$strRelease" | head -n 1 | tr -d "\"'")
	strVersion=$(sed -n 's/^VERSION_ID=//p' "$strRelease" | head -n 1 | tr -d "\"'")
	[ -n "$strOsId" ] || refuse "$strRelease has no ID"
	case "$strOsId" in
		ubuntu) strName="Ubuntu $strVersion"; strRow=$(table_row "$UBUNTU_TABLE" "$strVersion") ;;
		debian) strName="Debian $strVersion"; strRow=$(table_row "$DEBIAN_TABLE" "${strVersion%%.*}") ;;
		*) strName="$strOsId $strVersion"; strRow="" ;;
	esac
fi

# Ubuntu Pro: 0 esm-infra enabled, 1 not, 2 could not be read.
ubuntu_esm_enabled() {
	local out cmd=pro
	command -v pro >/dev/null 2>&1 || cmd=ua
	command -v "$cmd" >/dev/null 2>&1 || return 1   # no Pro client: not attached
	out=$(timeout 20 "$cmd" status --format json 2>/dev/null) || return 2
	out=$(printf '%s' "$out" | python3 -c 'import json,sys
d=json.load(sys.stdin)
print("yes" if d.get("attached") and any(s.get("name")=="esm-infra" and s.get("status")=="enabled" for s in d.get("services",[])) else "no")' 2>/dev/null) || return 2
	[ "$out" = "yes" ]
}

# ---------------------------------------------------------------- the verdict
strId="" strValue="" strDiag="" strHealthy=""
strDate=$(printf '%s' "$strRow" | cut -d' ' -f1)
if [ -z "$strDate" ]; then
	strId=OS_SUPPORT_UNKNOWN
	strValue="$strName is not in the support table"
	strDiag="Add it to the tables in the monitor's script with its end-of-support date."
else
	strWhat="support"
	strEsm=$(printf '%s' "$strRow" | cut -s -d' ' -f2)
	if [ -n "$strEsm" ] && [ "$strEsm" != "est" ] && [ "$(day_number "$strDate")" -le $((intToday + intWarn)) ]; then
		ubuntu_esm_enabled; intPro=$?
		[ "$intPro" -eq 2 ] && refuse "$strName is near the end of standard support and Ubuntu Pro status could not be read"
		if [ "$intPro" -eq 0 ]; then strDate="$strEsm"; strWhat="extended maintenance"; fi
	fi
	intDays=$(($(day_number "$strDate") - intToday))
	if [ "$intDays" -lt 0 ]; then
		strId=OS_SUPPORT_ENDED
		strValue="$strName $strWhat ended $strDate"
		strDiag="$strName $strWhat ended $strDate, $((-intDays)) days ago. Upgrade to a supported release."
	elif [ "$intDays" -le "$intWarn" ]; then
		strId=OS_SUPPORT_ENDING
		strValue="$strName $strWhat ends $strDate, in $intDays days, warning window $intWarn days"
		strDiag="$strName $strWhat ends $strDate, in $intDays days. Plan the upgrade."
	else
		strHealthy="$strName $strWhat until $strDate ($intDays days)"
	fi
fi

# --------------------------------------------------------------------- report
if [ -z "$strId" ]; then
	emit_result "0 findings: $strHealthy"
	exit 0
fi
case " $arrAccepted " in
	*" $strId "*) emit_result "0 findings (accepted: $strId)"; exit 0 ;;
esac
emit_result "1 finding: $strId ($strValue)"
printf '%s\n' '<-Start Diagnostic->' "$strId: $strDiag" '<-End Diagnostic->'
exit 1
