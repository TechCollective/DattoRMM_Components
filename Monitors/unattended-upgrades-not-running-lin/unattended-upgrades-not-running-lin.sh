#!/usr/bin/env bash
# Unattended Upgrades - Not Running [Lin]
# TechCollective custom monitor, Debian family only.
#
# Two checks:
#   1. Our 12-hourly schedule is in place: the three files the component
#      "Ubuntu Unattended Upgrades [LIN]" (install) writes hold the expected
#      settings, apt-config shows both APT::Periodic settings as "always", and
#      both apt timers run on the expected calendars.
#      Stock APT::Periodic runs unattended-upgrades only when 24 hours have
#      passed since the last run, so a daily timer that fires a few minutes
#      early is skipped and the next run is 48 hours after the last. "always"
#      and two timer runs a day take that away.
#   2. unattended-upgrades ran within usrMaxAgeHours, by the newest line of
#      its log. With "always" the download-only pass in apt-daily logs too;
#      either pass counts as a run.
#
# Input variable:
#   usrMaxAgeHours  whole hours, 1-9999 (default 26). Alert when the last run
#                   is this old or older.
#
# Read-only. No network call.
#
# Unknown outcomes: a host that is not Debian-based, or has no apt timers,
# reports healthy with a status that says so. Bad input, or anything else that
# stops the check, alerts.

set -u
export LC_ALL=C

readonly FIX='run Ubuntu Unattended Upgrades [LIN] (install)'
readonly LOG_FILE=/var/log/unattended-upgrades/unattended-upgrades.log
readonly RE_STAMP='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}'

# The schedule. Keep in step with what the install component writes: files are
# compared with comments, blank lines and indentation left out.
readonly APT_FILE=/etc/apt/apt.conf.d/52techcollective-periodic
readonly APT_WANT='APT::Periodic::Update-Package-Lists "always";
APT::Periodic::Unattended-Upgrade "always";'
readonly DAILY_FILE=/etc/systemd/system/apt-daily.timer.d/techcollective.conf
readonly DAILY_WANT='[Timer]
OnCalendar=
OnCalendar=*-*-* 11,23:30 UTC
RandomizedDelaySec=15m'
readonly DAILY_CAL='*-*-* 11,23:30:00 UTC'      # as systemctl show prints it
readonly UPGRADE_FILE=/etc/systemd/system/apt-daily-upgrade.timer.d/techcollective.conf
readonly UPGRADE_WANT='[Timer]
OnCalendar=
OnCalendar=*-*-* 00,12:00 UTC
RandomizedDelaySec=30m'
readonly UPGRADE_CAL='*-*-* 00,12:00:00 UTC'

#--------------------------------------------------------------------- helpers

emitted=0

emit_result() {
  local msg="$1"
  msg="${msg//$'\n'/ }"
  printf '%s\n' '<-Start Result->' "STATUS=${msg}" '<-End Result->'
  emitted=1
}

emit_diagnostic() {
  printf '%s\n' '<-Start Diagnostic->' "$1" '<-End Diagnostic->'
}

# Exactly one result block on every path, and never a green one by accident.
on_exit() {
  local code=$?
  if [ "$emitted" -eq 0 ]; then
    # On a signal $? is 0 and bash exits with the signal's code whatever this says.
    local why="shell exit ${code}"
    [ "$code" -eq 0 ] && why="stopped by a signal"
    printf '%s\n' '<-Start Result->' \
      "STATUS=Check failed before it could decide (${why}); see the component's raw job output for the error" \
      '<-End Result->'
    exit 1
  fi
  exit "$code"
}
trap on_exit EXIT

# A config file's lines that mean something: no comments, blanks or indentation.
settings_of() {
  sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; /^(\/\/|#|;|$)/d' "$1" 2>/dev/null
}

problems=()

check_file() {
  if [ ! -e "$1" ]; then
    problems+=("$1 is missing")
  elif [ "$(settings_of "$1")" != "$2" ]; then
    problems+=("$1 does not hold the expected settings")
  fi
}

check_calendar() {
  local got
  got=$(timeout 10 systemctl show "$1" -p TimersCalendar --value 2>/dev/null |
    sed -E 's/^\{ OnCalendar=(.*) ; next_elapse=.*$/\1/')
  if [ "$got" != "$2" ]; then
    problems+=("$1 runs on '${got//$'\n'/ and }', expected '$2'")
  fi
}

hours_ago() {
  if [ "$1" -lt 1 ]; then printf 'less than an hour ago'
  elif [ "$1" -eq 1 ]; then printf '1 hour ago'
  else printf '%s hours ago' "$1"; fi
}

#---------------------------------------------------------------------- inputs

maxAge="${usrMaxAgeHours:-26}"
if ! [[ "$maxAge" =~ ^[0-9]{1,4}$ ]] || [ "$((10#$maxAge))" -lt 1 ]; then
  emit_result "Check could not run: usrMaxAgeHours must be a whole number of hours from 1 to 9999, got '${maxAge}'. Fix the monitor's variable."
  exit 1
fi
maxAge=$((10#$maxAge))   # 026 is twenty-six, not octal

#------------------------------------------------- is there anything to check?

family=other; pretty=unknown
if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091  # the host's own file, not part of this repository
  . /etc/os-release
  pretty=${PRETTY_NAME:-${NAME:-unknown}}
  case "${ID_LIKE:-}${ID:-}" in
    *debian*|*ubuntu*|*linuxmint*) family=debian ;;
  esac
fi
if [ "$family" != debian ]; then
  emit_result "OK: not a Debian-based system (${pretty}); nothing to check"
  exit 0
fi

for unit in apt-daily.timer apt-daily-upgrade.timer; do
  state=$(timeout 10 systemctl show "$unit" -p LoadState --value 2>/dev/null)
  if [ -z "$state" ] || [ "$state" = not-found ]; then
    emit_result "OK: this host has no ${unit} (no systemd, or APT's timers are not installed); nothing to check"
    exit 0
  fi
done

#---------------------------------------------------------------- the schedule

haveUU=1
if ! command -v unattended-upgrade >/dev/null 2>&1; then
  haveUU=0
  problems+=("the unattended-upgrades package is not installed")
fi

check_file "$APT_FILE" "$APT_WANT"
check_file "$DAILY_FILE" "$DAILY_WANT"
check_file "$UPGRADE_FILE" "$UPGRADE_WANT"

aptDump=$(timeout 20 apt-config dump 2>/dev/null)
for key in APT::Periodic::Update-Package-Lists APT::Periodic::Unattended-Upgrade; do
  got=$(printf '%s\n' "$aptDump" | sed -n "s/^${key} \(.*\);\$/\1/p" | tail -n 1)
  [ "$got" = '"always"' ] || problems+=("${key} is ${got:-not set}, expected \"always\"")
done

check_calendar apt-daily.timer "$DAILY_CAL"
check_calendar apt-daily-upgrade.timer "$UPGRADE_CAL"

#----------------------------------------------------------------- the last run

# stale: empty when the last run is recent enough, else the sentence about it.
stale=""; lastText=""
if [ "$haveUU" -eq 1 ]; then
  lastRun=""
  if [ -r "$LOG_FILE" ]; then
    # The newest timestamped line; just after rotation the log is empty and
    # the last run is in the newest rotated file, .1.gz.
    line=$(tac "$LOG_FILE" | grep -m1 -E "$RE_STAMP")
    if [ -z "$line" ]; then
      # shellcheck disable=SC2012  # ls -v for version order; logrotate's names hold no odd characters
      rotated=$(ls -1v "$LOG_FILE".*.gz 2>/dev/null | head -n 1)
      [ -n "$rotated" ] && line=$(zgrep -h -E "$RE_STAMP" "$rotated" | tail -n 1)
    fi
    [ -n "$line" ] && lastRun=$(date -d "${line%%,*}" +%s 2>/dev/null)
    # shortcut: with no readable line the file's mtime stands in, which
    # logrotate can refresh; upgrade if a dead service is ever seen as fresh.
    [ -n "$lastRun" ] || lastRun=$(stat -c %Y "$LOG_FILE" 2>/dev/null)
  fi
  if [ -z "$lastRun" ]; then
    stale="unattended-upgrades has never logged a run on this host (no readable ${LOG_FILE})"
  else
    ageHours=$(( ($(date +%s) - lastRun) / 3600 ))
    lastText="last ran $(hours_ago "$ageHours") ($(date -d "@${lastRun}" '+%F %H:%M %Z'))"
    [ "$ageHours" -lt "$maxAge" ] || stale="unattended-upgrades ${lastText}, over the ${maxAge}-hour limit"
  fi
fi

#---------------------------------------------------------------------- verdict

if [ "${#problems[@]}" -eq 0 ] && [ -z "$stale" ]; then
  emit_result "OK: unattended-upgrades ${lastText} (limit ${maxAge} hours) and the 12-hourly schedule is in place"
  exit 0
fi

evidence=$(
  [ -n "$lastText" ] && printf 'unattended-upgrades %s. Limit: %s hours.\n' "$lastText" "$maxAge"
  echo "--- systemctl list-timers 'apt-daily*'"
  timeout 10 systemctl list-timers 'apt-daily*' --all --no-pager 2>&1 | head -n 6
  echo "--- apt-config dump | grep APT::Periodic"
  printf '%s\n' "$aptDump" | grep '^APT::Periodic::'
  if [ -n "$stale" ]; then
    echo "--- systemctl status apt-daily-upgrade.service"
    timeout 10 systemctl status apt-daily-upgrade.service --no-pager -n 5 2>&1 | head -n 15
    echo "--- last lines of ${LOG_FILE}"
    tail -n 5 "$LOG_FILE" 2>&1
  fi
)

if [ "${#problems[@]}" -gt 0 ]; then
  list=$(printf '%s; ' "${problems[@]}")
  msg="The 12-hourly unattended-upgrades schedule is not in place: ${list%; }. To fix: ${FIX}."
  [ -n "$stale" ] && msg+=" Also, ${stale}; that should clear within 12 hours of the install."
  emit_result "$msg"
  emit_diagnostic "What is not in place:
$(printf -- '- %s\n' "${problems[@]}")
To fix: ${FIX}.
${evidence}"
  exit 1
fi

todo="On the host, run: systemctl status apt-daily-upgrade.service, and read ${LOG_FILE} for the error."
[ -n "$lastText" ] || todo="If the install ran within the last 12 hours the first run is still due; otherwise, on the host, run: systemctl status apt-daily-upgrade.service."
emit_result "${stale}, although the 12-hourly schedule is in place. ${todo}"
emit_diagnostic "$evidence"
exit 1
