#!/bin/bash
# APT - Package Lists Failing to Update [Lin]
# TechCollective custom monitor.
#
# Alerts when this host cannot refresh its APT package lists, which means it is
# silently not getting patches. Two checks, in order:
#   1. The sources (sources.list, sources.list.d/*.list and *.sources) parse.
#      Offline, no lock, no network. Catches malformed entries such as a
#      "deb <uri> <suite>" line with no components.
#   2. apt-get update succeeds, with fetch failures counted as failures.
#      Plain apt-get update exits 0 when a repository cannot be reached or its
#      signature cannot be checked; this check does not.
#
# A failed update is sorted by apt's own E: and W: lines (patterns below):
#   persistent    will not clear by itself (missing key, no Release file, 404):
#                 alerts on this run, no retry
#   transient     a network blip, a mirror mid-sync, the list lock held: the
#   unclassified  update is tried once more after RetryDelaySeconds, and a run
#                 that still fails only counts toward the thresholds
# The alert for those comes when the streak of failed runs has reached
# FailureRunThreshold AND has lasted FailureHoursThreshold, measured from the
# first failure of the streak. The streak is kept in STATE_FILE.
#
# Input variables:
#   FailureHoursThreshold  hours a streak must last before it alerts (default 4; 0 = no hours test)
#   FailureRunThreshold    failed runs in a row before it alerts (default 2; 0 = no run test)
#   RetryDelaySeconds      pause before the one retry inside a run, 0-180 (default 90)
#   usrLockWaitSeconds     how long to wait for another APT process (unattended-
#                          upgrades, a management agent) to release the package
#                          list lock, 0-600 (default 300); a lock still held
#                          then is a transient failure
#
# Not read-only: step 2 refreshes /var/lib/apt/lists, exactly as apt-get update
# does, and contacts every configured repository. It installs nothing.
#
# Unknown outcomes: a host with no apt-get reports healthy with a status that
# says so. Bad input, a state file that cannot be written during a failure, or
# anything else that stops the check alerts.

set -u
export LC_ALL=C

#------------------------------------------------ error patterns: extend here
# Extended regular expressions, case ignored, tested against each E: and W:
# line apt-get update prints. Order: IGNORE, then PERSISTENT, then TRANSIENT.
# A line that matches none is "unclassified": it goes through the thresholds
# like a transient one, and is shown as apt wrote it.

# Will not clear by itself: alert on the first run.
PERSISTENT_PATTERNS=(
	'NO_PUBKEY'
	'EXPKEYSIG'
	'KEYEXPIRED'
	'BADSIG'
	'signatures were invalid'
	'is not signed'
	'is no longer signed'
	'does not have a Release file'
	'no longer has a Release file'
	'404 +Not Found'
	'File not found'
	'(401 +Unauthorized|403 +Forbidden)'
	'is not valid yet'                        # clock skew
	'Release file .* is expired'
	'Malformed (entry|line|stanza)'
	'Conflicting values set for option Signed-By'
	'changed its .* value'                    # needs --allow-releaseinfo-change
	'Certificate verification failed'
)

# Usually gone by the next run: retry, then count toward the thresholds.
TRANSIENT_PATTERNS=(
	'Connection failed'
	'Could not connect'
	'Unable to connect'
	'Connection (refused|reset|timed out)'
	'Network is unreachable'
	'Temporary failure resolving'
	'Could not resolve'
	'timed out'
	'Timeout'
	'did not finish within'                   # this script's own time limit
	' 5[0-9][0-9] +[a-z]'                     # HTTP 5xx, as "503  Service Unavailable"
	'Hash Sum mismatch'
	'File has unexpected size'
	'Mirror sync in progress'
	'Could not get lock'
	'Unable to lock directory'
)

# Summary lines that say nothing new.
IGNORE_PATTERNS=(
	'Some index files failed to download'
)

# Hosts of the distribution's own archive; any other repository is third-party.
OFFICIAL_HOST_PATTERNS=(
	'ubuntu\.com'
	'debian\.org'
)

#------------------------------------------------------------------ constants

readonly STATE_DIR=/var/lib/tc-apt-update-monitor
readonly STATE_FILE="${STATE_DIR}/state"
readonly STATUS_MAX=900
# Worst case: LOCK_WAIT_MAX + 2 x (UPDATE_TIMEOUT + 10) + RETRY_DELAY_MAX = 1760s,
# inside the 1800s Datto timeout.
readonly UPDATE_TIMEOUT=480     # seconds; one apt-get update, all repositories
readonly LOCK_POLL=15           # seconds between lock retries
readonly LOCK_WAIT_MAX=600      # shared by both attempts of a run
readonly RETRY_DELAY_MAX=180
readonly DIAG_LINES=40

join_re() { local IFS='|'; printf '%s' "$*"; }
RE_PERSISTENT=$(join_re "${PERSISTENT_PATTERNS[@]}")
RE_TRANSIENT=$(join_re "${TRANSIENT_PATTERNS[@]}")
RE_IGNORE=$(join_re "${IGNORE_PATTERNS[@]}")
RE_OFFICIAL="://([a-z0-9.-]+\\.)?($(join_re "${OFFICIAL_HOST_PATTERNS[@]}"))(:[0-9]+)?(/|\$)"
readonly RE_PERSISTENT RE_TRANSIENT RE_IGNORE RE_OFFICIAL

#--------------------------------------------------------------------- helpers

blnResultEmitted=0

# A sources line can carry a login (https://user:password@host/...). apt hides
# it in its own messages; this hides it in the lines quoted from the files.
# Everything from :// to the last @ of the word goes, since a password may
# itself hold / or @. A URI with an @ in its path loses its host too.
redact() {
	sed -E 's#://[^[:space:]]*@#://<redacted>@#g'
}

emit_result() {
	local msg="$1"
	msg="${msg//$'\n'/ }"
	msg="${msg//$'\r'/ }"
	msg="${msg//$'\t'/ }"
	msg="$(printf '%s' "$msg" | redact)"
	[ "${#msg}" -gt "$STATUS_MAX" ] && msg="${msg:0:$((STATUS_MAX - 3))}..."
	[ -n "$msg" ] || msg="Check produced no status text"
	printf '%s\n' '<-Start Result->'
	printf 'STATUS=%s\n' "$msg"
	printf '%s\n' '<-End Result->'
	blnResultEmitted=1
}

emit_diagnostic() {
	printf '%s\n' '<-Start Diagnostic->'
	printf '%s\n' "$1" | redact
	printf '%s\n' '<-End Diagnostic->'
}

# Exactly one result block on every path, and never a green one by accident.
on_exit() {
	local code=$?
	if [ "$blnResultEmitted" -eq 0 ]; then
		# On a signal $? is 0 and bash exits with the signal's code whatever this says.
		local why="shell exit ${code}"
		[ "$code" -eq 0 ] && why="stopped by a signal"
		printf '%s\n' '<-Start Result->'
		printf 'STATUS=%s\n' "Check failed before it could decide (${why}); see the component's raw job output for the error"
		printf '%s\n' '<-End Result->'
		exit 1
	fi
	exit "$code"
}
trap on_exit EXIT

# The apt lines worth a technician's time: errors, failed fetches, warnings,
# de-duplicated in order. apt puts the reason for an Err: on the next line,
# indented; this joins it on.
apt_problems() {
	printf '%s\n' "$1" | awk '
		held != "" { if (/^  /) { sub(/^ +/, ""); print held "  " $0; held = ""; next } print held; held = "" }
		/^Err:/ { held = $0; next }
		/^(E|W):/
		END { if (held != "") print held }' | awk '!seen[$0]++'
}

# Sorts the E: and W: lines of $1 into persistent, transient and unclassified.
# Err: lines are left out: apt prints one for a fetch it then retries
# successfully, and every real failure is repeated as an E: or W: line.
classify() {
	local lines rest
	lines=$(printf '%s\n' "$1" | grep -E '^(E|W):' | grep -viE -- "$RE_IGNORE")
	persistent=$(printf '%s\n' "$lines" | grep -iE -- "$RE_PERSISTENT")
	rest=$(printf '%s\n' "$lines" | grep -viE -- "$RE_PERSISTENT")
	transient=$(printf '%s\n' "$rest" | grep -iE -- "$RE_TRANSIENT")
	unclassified=$(printf '%s\n' "$rest" | grep -viE -- "$RE_TRANSIENT" | grep .)
}

# The repositories named in the lines of $1, one per line, five at most.
failing_repos() {
	printf '%s\n' "$1" | grep -oE "[a-z][a-z0-9+.-]*:/[^ ']+" |
		sed -E 's#/dists/.*##; s#/+$##' | awk '!seen[$0]++' | head -n 5
}

# apt-get update fails when one source fails. Say whether the distribution's
# own archive is affected, when the failing repositories ($1) are known.
scope_text() {
	[ -n "$1" ] || return 0
	# shellcheck disable=SC2016  # $(SITE) is an apt format field, not a shell expansion
	if printf '%s\n' "$1" | grep -qiE -- "$RE_OFFICIAL"; then
		printf '%s' "the distribution's own archive is among the failing repositories"
	elif apt-get indextargets --format '$(SITE)' 2>/dev/null | grep -qiE -- "$RE_OFFICIAL"; then
		printf '%s' "only third-party repositories are failing; the distribution's own archive updated"
	fi
}

#---------------------------------------------------------------------- state

# A missing file is a new host; an unreadable one starts a new streak.
load_state() {
	failures=0 firstFailure=0 lastSuccess=0 stateNote="" stateSaved=1
	[ -e "$STATE_FILE" ] || return 0
	local f s l re='^[0-9]{1,12}$'
	f=$(sed -n 's/^failures=//p' "$STATE_FILE" 2>/dev/null)
	s=$(sed -n 's/^first_failure=//p' "$STATE_FILE" 2>/dev/null)
	l=$(sed -n 's/^last_success=//p' "$STATE_FILE" 2>/dev/null)
	if [[ "$f" =~ $re && "$s" =~ $re && "$l" =~ $re ]] && [ "$((10#$s))" -le "$(date +%s)" ]; then
		failures=$((10#$f)) firstFailure=$((10#$s)) lastSuccess=$((10#$l))
	else
		stateNote="State file ${STATE_FILE} could not be read; a new streak was started."
	fi
}

# Temp file and mv, so a killed run never leaves half a file.
save_state() {
	local tmp
	install -d -m 700 "$STATE_DIR" 2>/dev/null &&
		tmp=$(mktemp "${STATE_DIR}/state.XXXXXX" 2>/dev/null) &&
		printf 'failures=%s\nfirst_failure=%s\nlast_success=%s\n' "$failures" "$firstFailure" "$lastSuccess" > "$tmp" &&
		mv -f "$tmp" "$STATE_FILE" && return 0
	stateSaved=0
}

# Counts this run as failed. The streak is timed from its first failure, not
# from the last success, so a host that was off for days starts at zero.
record_failure() {
	local now
	now=$(date +%s)
	failures=$((failures + 1))
	if [ "$failures" -eq 1 ] || [ "$firstFailure" -eq 0 ]; then
		firstFailure=$now
	fi
	save_state
	elapsed=$((now - firstFailure))
	streak="failed run ${failures}, failing for $((elapsed / 3600))h$((elapsed % 3600 / 60))m"
}

first_line_of() {
	printf '%s\n' "$1" | grep -m1 -E "$2"
}

# When apt names a malformed line, show it and when its file last changed, so a
# rewrite by something else on the host (a policy agent) is visible in the alert.
describe_malformed() {
	local errs="$1" re line n kind f out=""
	re='.*Malformed entry ([0-9]+) in (list|sources) file ([^ ]+).*'
	while IFS= read -r line; do
		n=$(printf '%s\n' "$line" | sed -nE "s/${re}/\1/p")
		kind=$(printf '%s\n' "$line" | sed -nE "s/${re}/\2/p")
		f=$(printf '%s\n' "$line" | sed -nE "s/${re}/\3/p")
		if [ -z "$n" ] || [ ! -r "$f" ]; then
			continue
		fi
		if [ "$kind" = "sources" ]; then
			# deb822: apt counts stanzas (blank-line separated), not lines.
			out+="${f} stanza ${n}:"$'\n'
			out+="$(awk -v n="$n" 'BEGIN { RS = "" } NR == n { print; exit }' "$f" | grep -v '^#' | head -n 15 | cut -c1-300)"$'\n'
		else
			out+="${f} line ${n}: $(sed -n "${n}p" "$f" | cut -c1-300)"$'\n'
		fi
		out+="${f} last modified: $(stat -c '%y' "$f" 2>/dev/null)"$'\n'
	done < <(printf '%s\n' "$errs" | grep 'Malformed entry' | awk '!seen[$0]++' | head -n 5)
	printf '%s' "$out"
}

# Diagnostic body: the malformed-entry detail when there is any, then the
# command's own problem lines. No leading blank line when there is no detail.
diagnostic_body() {
	local detail
	detail=$(describe_malformed "$1")
	[ -n "$detail" ] && printf '%s\n' "$detail"
	printf '%s\n%s' "$2" "$(apt_problems "$1" | head -n "$DIAG_LINES")"
}

#--------------------------------------------------------------------- inputs

lockWait="${usrLockWaitSeconds:-300}"
if ! [[ "$lockWait" =~ ^[0-9]{1,4}$ ]] || [ "$lockWait" -gt "$LOCK_WAIT_MAX" ]; then
	emit_result "Check could not run: usrLockWaitSeconds must be a whole number of seconds from 0 to ${LOCK_WAIT_MAX}, got '${lockWait}'"
	exit 1
fi
lockWait=$((10#$lockWait))   # 010 is ten, not octal eight

hoursThr="${FailureHoursThreshold:-4}"
if ! [[ "$hoursThr" =~ ^[0-9]{1,6}$ ]]; then
	emit_result "Check could not run: FailureHoursThreshold must be a whole number of hours, 0 or more (0 = no hours test), got '${hoursThr}'"
	exit 1
fi
hoursThr=$((10#$hoursThr))

runThr="${FailureRunThreshold:-2}"
if ! [[ "$runThr" =~ ^[0-9]{1,6}$ ]]; then
	emit_result "Check could not run: FailureRunThreshold must be a whole number of runs, 0 or more (0 = no run test), got '${runThr}'"
	exit 1
fi
runThr=$((10#$runThr))

retryDelay="${RetryDelaySeconds:-90}"
if ! [[ "$retryDelay" =~ ^[0-9]{1,4}$ ]] || [ "$retryDelay" -gt "$RETRY_DELAY_MAX" ]; then
	emit_result "Check could not run: RetryDelaySeconds must be a whole number of seconds from 0 to ${RETRY_DELAY_MAX}, got '${retryDelay}'"
	exit 1
fi
retryDelay=$((10#$retryDelay))
thresholds="${runThr} run(s) and ${hoursThr}h"

#--------------------------------------------------------------------- checks

if ! command -v apt-get >/dev/null 2>&1; then
	emit_result "Not an APT-based system; nothing to check"
	exit 0
fi

load_state

# 1. Do the sources parse? Offline, takes no lock. A malformed entry stays
# malformed until someone edits it: persistent.
parseOut=$(apt-get indextargets 2>&1 >/dev/null)
parseRc=$?
if [ "$parseRc" -ne 0 ]; then
	record_failure
	first=$(first_line_of "$parseOut" '^E:')
	emit_result "APT sources cannot be read, so this host gets no updates: ${first:-apt-get indextargets exited ${parseRc}} (persistent error; ${streak})"
	emit_diagnostic "$(diagnostic_body "$parseOut" "apt-get indextargets exited ${parseRc}:")"
	exit 1
fi

# 2. Does a refresh succeed? Fetch failures count, where apt can say so.
aptVersion=$(dpkg-query -W -f='${Version}' apt 2>/dev/null)
strictArgs=()
if [ -n "$aptVersion" ] && dpkg --compare-versions "$aptVersion" ge 2.1.16; then
	strictArgs=(--error-on=any)
fi

# One apt-get update. Sets updOut, updRc, problems and the three classes.
# apt has no lock timeout for update (measured on 2.8.4: DPkg::Lock::Timeout
# is ignored), so the wait for the list lock is done here.
waited=0
attempts=0
attempt_update() {
	local pause
	attempts=$((attempts + 1))
	while :; do
		# ${a[@]+...} form: an empty array under set -u is an error on bash < 4.4.
		updOut=$(timeout -k 10 "$UPDATE_TIMEOUT" apt-get -q ${strictArgs[@]+"${strictArgs[@]}"} -o Acquire::Retries=2 update 2>&1)
		updRc=$?
		if [ "$updRc" -ne 0 ] && [ "$waited" -lt "$lockWait" ] && printf '%s\n' "$updOut" | grep -q 'Could not get lock'; then
			pause=$((lockWait - waited))
			[ "$pause" -gt "$LOCK_POLL" ] && pause=$LOCK_POLL
			sleep "$pause"
			waited=$((waited + pause))
			continue
		fi
		break
	done
	problems=$(apt_problems "$updOut")
	# 124: timeout stopped it. 137: it ignored TERM and got KILL 10 seconds later.
	if [ "$updRc" -eq 124 ] || [ "$updRc" -eq 137 ]; then
		problems+=$'\n'"E: apt-get update did not finish within ${UPDATE_TIMEOUT}s; a repository is hanging"
	fi
	# Old apt (no --error-on) exits 0 on a failed fetch and says so only in these
	# two warnings.
	if [ "$updRc" -eq 0 ] && [ "${#strictArgs[@]}" -eq 0 ] &&
		printf '%s\n' "$problems" | grep -qE '^W: (Failed to fetch|Some index files failed)'; then
		updRc=100
	fi
	persistent="" transient="" unclassified=""
	[ "$updRc" -eq 0 ] && return 0
	classify "$problems"
	if [ -z "${persistent}${transient}${unclassified}" ]; then
		unclassified="E: apt-get update exited ${updRc} without an E: or W: line"
	fi
	return 1
}

attempt_update
if [ "$updRc" -ne 0 ] && [ -z "$persistent" ]; then
	sleep "$retryDelay"
	attempt_update
fi

if [ "$updRc" -eq 0 ]; then
	failures=0 firstFailure=0 lastSuccess=$(date +%s)
	save_state
	warnCount=$(printf '%s\n' "$problems" | grep -c '^W:')
	# shellcheck disable=SC2016  # $(SITE) is an apt format field, not a shell expansion
	targets=$(apt-get indextargets --format '$(SITE)' 2>/dev/null | sort -u | grep -c .)
	msg="APT sources parse and package lists updated from ${targets} repository host(s)"
	[ "$attempts" -gt 1 ] && msg+="; the first attempt failed and the retry succeeded"
	[ "$warnCount" -gt 0 ] && msg+="; ${warnCount} non-fatal warning(s): $(first_line_of "$problems" '^W:')"
	emit_result "$msg"
	exit 0
fi

record_failure
tag() { [ -n "$2" ] && printf '%s\n' "$2" | sed "s/^/[$1] /"; }
repos=$(failing_repos "${persistent}"$'\n'"${transient}"$'\n'"${unclassified}")
scope=$(scope_text "$repos")
repoList=$(printf '%s' "$repos" | tr '\n' ' ' | sed 's/ $//; s/ /, /g')
lastOk="never recorded"
[ "$lastSuccess" -gt 0 ] && lastOk=$(date -d "@${lastSuccess}" '+%Y-%m-%d %H:%M %Z' 2>/dev/null)
diag=$(
	detail=$(describe_malformed "$updOut")
	[ -n "$detail" ] && printf '%s\n' "$detail"
	printf 'Streak: %s. Alert thresholds: %s (0 = not tested). Last successful update: %s.\n' "$streak" "$thresholds" "$lastOk"
	[ -n "$stateNote" ] && printf '%s\n' "$stateNote"
	printf 'apt-get update exited %s (apt %s), attempt %s of 2, waited %ss for the list lock:\n' "$updRc" "${aptVersion:-unknown}" "$attempts" "$waited"
	{
		tag persistent "$persistent"
		tag transient "$transient"
		tag unclassified "$unclassified"
		printf '%s\n' "$problems" | grep '^Err:'
	} | head -n "$DIAG_LINES"
)
what="${repoList:+${repoList}: }"
tail="${scope:+; ${scope}}"

if [ -n "$persistent" ]; then
	emit_result "APT package lists failing to update, persistent error that will not clear by itself (${streak}): ${what}$(printf '%s\n' "$persistent" | head -n 1)${tail}"
	emit_diagnostic "$diag"
	exit 1
fi

# Transient lines explain the failure when there are any; an unclassified line
# is always quoted as apt wrote it.
why=$(printf '%s\n' "$transient" | head -n 1)
if [ -n "$unclassified" ]; then
	why+="${why:+ | }unclassified: $(printf '%s\n' "$unclassified" | head -n 3 | tr '\n' '|' | sed 's/|$//; s/|/ | /g')"
fi

if [ "$stateSaved" -eq 0 ]; then
	emit_result "APT package list update failed and the failure streak cannot be counted, ${STATE_FILE} is not writable: ${what}${why}${tail}"
	emit_diagnostic "$diag"
	exit 1
fi

reached=1
[ "$runThr" -gt 0 ] && [ "$failures" -lt "$runThr" ] && reached=0
[ "$hoursThr" -gt 0 ] && [ "$elapsed" -lt "$((hoursThr * 3600))" ] && reached=0

if [ "$reached" -eq 1 ]; then
	emit_result "APT package lists failing to update, threshold reached (${streak}; thresholds ${thresholds}): ${what}${why}${tail}"
	emit_diagnostic "$diag"
	exit 1
fi

# Not an alert yet. The diagnostic is printed all the same, so the suppressed
# failure can be read in the job output.
emit_result "OK for now: apt-get update failed, below the alert thresholds (${streak}; thresholds ${thresholds}): ${what}${why}${tail}"
emit_diagnostic "$diag"
exit 0
