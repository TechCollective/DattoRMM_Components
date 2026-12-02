#!/bin/bash
# APT - Package Lists Failing to Update [Lin]
# TechCollective custom monitor. Replaces "apt update Monitor [Lin]", which
# could never alert: its first line was not a valid assignment, so it ran an
# empty command and reported Healthy on every run.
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
# Input variables:
#   usrLockWaitSeconds  how long to wait for another APT process (unattended-
#                       upgrades, a management agent) to release the package
#                       list lock before skipping this run, 0-600 (default 300)
#
# Not read-only: step 2 refreshes /var/lib/apt/lists, exactly as apt-get update
# does, and contacts every configured repository. It installs nothing.
#
# Unknown outcomes: a host with no apt-get, or a run that could not get the
# lock in time, reports healthy with a status that says so. Anything else that
# stops the check alerts.

set -u
export LC_ALL=C

readonly STATUS_MAX=900
readonly UPDATE_TIMEOUT=900     # seconds; one apt-get update, all repositories
readonly LOCK_POLL=15           # seconds between lock retries
readonly LOCK_WAIT_MAX=600      # with UPDATE_TIMEOUT, stays inside the 1800s Datto timeout
readonly DIAG_LINES=40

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

# The apt lines worth a technician's time: errors, failed fetches, warnings.
# De-duplicated in order, capped, never the whole transcript.
apt_problems() {
	printf '%s\n' "$1" | grep -E '^(E:|W:|Err:)' | awk '!seen[$0]++' | head -n "$DIAG_LINES"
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
	printf '%s\n%s' "$2" "$(apt_problems "$1")"
}

#--------------------------------------------------------------------- inputs

lockWait="${usrLockWaitSeconds:-300}"
if ! [[ "$lockWait" =~ ^[0-9]{1,4}$ ]] || [ "$lockWait" -gt "$LOCK_WAIT_MAX" ]; then
	emit_result "Check could not run: usrLockWaitSeconds must be a whole number of seconds from 0 to ${LOCK_WAIT_MAX}, got '${lockWait}'"
	exit 1
fi
lockWait=$((10#$lockWait))   # 010 is ten, not octal eight

#--------------------------------------------------------------------- checks

if ! command -v apt-get >/dev/null 2>&1; then
	emit_result "Not an APT-based system; nothing to check"
	exit 0
fi

# 1. Do the sources parse? Offline, takes no lock.
parseOut=$(apt-get indextargets 2>&1 >/dev/null)
parseRc=$?
if [ "$parseRc" -ne 0 ]; then
	first=$(first_line_of "$parseOut" '^E:')
	emit_result "APT sources cannot be read, so this host gets no updates: ${first:-apt-get indextargets exited ${parseRc}}"
	emit_diagnostic "$(diagnostic_body "$parseOut" "apt-get indextargets exited ${parseRc}:")"
	exit 1
fi

# 2. Does a refresh succeed? Fetch failures count, where apt can say so.
aptVersion=$(dpkg-query -W -f='${Version}' apt 2>/dev/null)
strictArgs=()
if [ -n "$aptVersion" ] && dpkg --compare-versions "$aptVersion" ge 2.1.16; then
	strictArgs=(--error-on=any)
fi

waited=0
while :; do
	# ${a[@]+...} form: an empty array under set -u is an error on bash < 4.4.
	updOut=$(timeout -k 10 "$UPDATE_TIMEOUT" apt-get -q ${strictArgs[@]+"${strictArgs[@]}"} -o Acquire::Retries=2 update 2>&1)
	updRc=$?
	if [ "$updRc" -ne 0 ] && printf '%s\n' "$updOut" | grep -q 'Could not get lock'; then
		if [ "$waited" -lt "$lockWait" ]; then
			pause=$((lockWait - waited))
			[ "$pause" -gt "$LOCK_POLL" ] && pause=$LOCK_POLL
			sleep "$pause"
			waited=$((waited + pause))
			continue
		fi
		holder=$(first_line_of "$updOut" 'Could not get lock' | sed -nE 's/.*(held by process [0-9]+( \([^)]*\))?).*/\1/p')
		emit_result "Skipped: another APT process held the package list lock for ${waited}s${holder:+ (${holder})}; will check again next run"
		exit 0
	fi
	break
done

# 124: timeout stopped it. 137: it ignored TERM and got KILL 10 seconds later.
if [ "$updRc" -eq 124 ] || [ "$updRc" -eq 137 ]; then
	emit_result "APT package list update did not finish within ${UPDATE_TIMEOUT}s; a repository is hanging"
	emit_diagnostic "$(printf '%s\n%s' "apt-get update was stopped after ${UPDATE_TIMEOUT}s (apt ${aptVersion:-unknown}):" "$(apt_problems "$updOut")")"
	exit 1
fi

problems=$(apt_problems "$updOut")
# Old apt (no --error-on) exits 0 on a failed fetch and says so only in these
# two warnings. A bare Err: line is not enough: apt prints one for a fetch it
# then retries successfully, and --error-on=any does not fail on that either.
if [ "$updRc" -eq 0 ] && [ "${#strictArgs[@]}" -eq 0 ] &&
	printf '%s\n' "$problems" | grep -qE '^W: (Failed to fetch|Some index files failed)'; then
	updRc=100
fi

if [ "$updRc" -ne 0 ]; then
	first=$(first_line_of "$problems" '^E:')
	[ -n "$first" ] || first=$(first_line_of "$problems" '^W: Failed to fetch')
	[ -n "$first" ] || first=$(first_line_of "$problems" '^Err:')
	emit_result "APT package list update failed, so this host may not be getting updates: ${first:-apt-get update exited ${updRc}}"
	emit_diagnostic "$(diagnostic_body "$updOut" "apt-get update exited ${updRc} (apt ${aptVersion:-unknown}):")"
	exit 1
fi

warnCount=$(printf '%s\n' "$problems" | grep -c '^W:')
# shellcheck disable=SC2016  # $(SITE) is an apt format field, not a shell expansion
targets=$(apt-get indextargets --format '$(SITE)' 2>/dev/null | sort -u | grep -c .)
msg="APT sources parse and package lists updated from ${targets} repository host(s)"
[ "$warnCount" -gt 0 ] && msg+="; ${warnCount} non-fatal warning(s): $(first_line_of "$problems" '^W:')"
emit_result "$msg"
exit 0
