#!/bin/bash
# Undoes tests/hide-timers.sh: the unit files back, and the timers started
# again if they were running.
set -eu
state=/var/tmp/tc-uu-app-test
for u in apt-daily.timer apt-daily-upgrade.timer; do
	mv "$state/$u" "$(cat "$state/$u.path")"
done
systemctl daemon-reload
for u in apt-daily.timer apt-daily-upgrade.timer; do
	if [ -e "$state/$u.active" ]; then systemctl start "$u"; fi
done
systemctl show apt-daily.timer apt-daily-upgrade.timer -p LoadState -p TimersCalendar
