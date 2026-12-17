#!/usr/bin/env bash
# Ubuntu Unattended Upgrades [Lin]
# TechCollective application component, Debian family.
#
# ACTION=install    installs the unattended-upgrades package if it is missing,
#                   then puts our 12-hourly schedule in place: three files and
#                   a systemctl daemon-reload.
# ACTION=uninstall  removes the package and our three files, so the stock apt
#                   timers come back.
#
# Why the schedule: stock APT::Periodic runs unattended-upgrades only when 24
# hours have passed since the last run, so a daily timer that fires a few
# minutes early is skipped and the next run is 48 hours after the last. With
# "always" the systemd timers alone set the schedule, twice a day. The
# calendars are pinned to UTC because not every host's clock is.
#
# Safe to run again: a file is rewritten only when its contents differ.
# The monitor "Unattended Upgrades - Not Running [Lin]" checks for exactly
# these settings; change both together.
#
# Exit 0: done, or nothing to do. Exit 1: bad ACTION, no systemd or no apt
# timers (nothing is changed), a failed step, or settings written but not in
# effect.

set -u
export LC_ALL=C DEBIAN_FRONTEND=noninteractive

readonly PACKAGE=unattended-upgrades
readonly APT_FILE=/etc/apt/apt.conf.d/52techcollective-periodic
readonly APT_TEXT='// TechCollective: the systemd timers set the schedule; apt runs on every trigger
APT::Periodic::Update-Package-Lists "always";
APT::Periodic::Unattended-Upgrade "always";'
readonly DAILY_FILE=/etc/systemd/system/apt-daily.timer.d/techcollective.conf
readonly DAILY_TEXT='[Timer]
OnCalendar=
OnCalendar=*-*-* 11,23:30 UTC
RandomizedDelaySec=15m'
readonly DAILY_CAL='*-*-* 11,23:30:00 UTC'      # as systemctl show prints it
readonly UPGRADE_FILE=/etc/systemd/system/apt-daily-upgrade.timer.d/techcollective.conf
readonly UPGRADE_TEXT='[Timer]
OnCalendar=
OnCalendar=*-*-* 00,12:00 UTC
RandomizedDelaySec=30m'
readonly UPGRADE_CAL='*-*-* 00,12:00:00 UTC'

# Datto shows stdout and stderr on separate tabs; the reason goes to both.
die() { printf 'ERROR: %s\n' "$*" | tee /dev/stderr; exit 1; }

changed=0

# Checked before anything is changed.
require_apt_timers() {
  command -v apt-get >/dev/null 2>&1 || die "this is not an APT-based system (no apt-get). Nothing was changed."
  command -v systemctl >/dev/null 2>&1 || die "systemd is not present (no systemctl). Nothing was changed."
  local unit state
  for unit in apt-daily.timer apt-daily-upgrade.timer; do
    state=$(systemctl show "$unit" -p LoadState --value 2>/dev/null)
    if [ -z "$state" ] || [ "$state" = not-found ]; then
      die "${unit} not found (systemd is not running, or APT's timers are not installed). Nothing was changed."
    fi
  done
}

package_installed() {
  # shellcheck disable=SC2016  # ${db:Status-Status} is a dpkg-query format field, not a shell expansion
  [ "$(dpkg-query -W -f='${db:Status-Status}' "$PACKAGE" 2>/dev/null)" = installed ]
}

# Writes $2 to $1 unless the file already holds exactly that.
put_file() {
  # The x keeps the file's trailing newlines in the comparison.
  if [ -f "$1" ] && [ "$(cat "$1"; echo x)" = "$2"$'\n'x ]; then
    echo "unchanged: $1"
    return
  fi
  if ! { mkdir -p "$(dirname "$1")" && printf '%s\n' "$2" > "$1" && chmod 644 "$1"; }; then
    die "could not write $1"
  fi
  echo "written:   $1"
  changed=1
}

remove_file() {
  [ -e "$1" ] || return 0
  rm -f "$1" || die "could not remove $1"
  rmdir "$(dirname "$1")" 2>/dev/null   # the drop-in folder, when ours was its only file
  echo "removed:   $1"
  changed=1
}

calendar_of() {
  systemctl show "$1" -p TimersCalendar --value 2>/dev/null |
    sed -E 's/^\{ OnCalendar=(.*) ; next_elapse=.*$/\1/'
}

show_result() {
  echo
  echo "--- systemctl list-timers 'apt-daily*'"
  systemctl list-timers 'apt-daily*' --all --no-pager
  echo "--- apt-config dump | grep APT::Periodic"
  apt-config dump | grep 'APT::Periodic'
}

install_all() {
  require_apt_timers
  if package_installed; then
    echo "unchanged: ${PACKAGE} is already installed"
  else
    echo "Installing ${PACKAGE}."
    apt-get -y update || echo "apt-get update failed; trying the install with the package lists already here."
    apt-get -y install "$PACKAGE" || die "installing ${PACKAGE} failed; the schedule was not written."
    changed=1
  fi

  put_file "$APT_FILE" "$APT_TEXT"
  put_file "$DAILY_FILE" "$DAILY_TEXT"
  put_file "$UPGRADE_FILE" "$UPGRADE_TEXT"
  # Always: it costs nothing, and it repairs a host whose files are right but
  # were never loaded.
  systemctl daemon-reload || die "systemctl daemon-reload failed"

  show_result
  echo

  # Written is not the same as in effect: a later apt.conf.d file or another
  # timer drop-in can override ours.
  local wrong="" key got
  for key in APT::Periodic::Update-Package-Lists APT::Periodic::Unattended-Upgrade; do
    got=$(apt-config dump | sed -n "s/^${key} \(.*\);\$/\1/p" | tail -n 1)
    [ "$got" = '"always"' ] || wrong+=" ${key} is ${got:-not set}, expected \"always\"."
  done
  got=$(calendar_of apt-daily.timer)
  [ "$got" = "$DAILY_CAL" ] || wrong+=" apt-daily.timer runs on '${got//$'\n'/ and }', expected '${DAILY_CAL}'."
  got=$(calendar_of apt-daily-upgrade.timer)
  [ "$got" = "$UPGRADE_CAL" ] || wrong+=" apt-daily-upgrade.timer runs on '${got//$'\n'/ and }', expected '${UPGRADE_CAL}'."
  [ -z "$wrong" ] || die "the files are written but the schedule is not in effect:${wrong} Look for another file in /etc/apt/apt.conf.d or another drop-in for the timer that sets the same thing."

  if [ "$changed" -eq 1 ]; then
    echo "Done: ${PACKAGE} is installed and the 12-hourly schedule is in place."
  else
    echo "Nothing to change: ${PACKAGE} is installed and the 12-hourly schedule was already in place."
  fi
}

uninstall_all() {
  require_apt_timers
  if package_installed; then
    echo "Removing ${PACKAGE}."
    apt-get -y remove "$PACKAGE" || die "removing ${PACKAGE} failed; our schedule files were left in place."
    changed=1
  else
    echo "unchanged: ${PACKAGE} is not installed"
  fi

  remove_file "$APT_FILE"
  remove_file "$DAILY_FILE"
  remove_file "$UPGRADE_FILE"
  systemctl daemon-reload || die "systemctl daemon-reload failed"

  show_result
  echo
  if [ "$changed" -eq 1 ]; then
    echo "Done: ${PACKAGE} and our schedule are removed; the apt timers are back on their stock calendars."
  else
    echo "Nothing to remove: ${PACKAGE} is not installed and none of our schedule files are present."
  fi
}

action="${ACTION:-}"
echo "Action: ${action}"
case "$action" in
  install)   install_all ;;
  uninstall) uninstall_all ;;
  *) die "ACTION must be install or uninstall, got '${action}'. Nothing was changed." ;;
esac
exit 0
