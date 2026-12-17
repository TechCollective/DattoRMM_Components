#!/bin/bash
# Our three files stay right, but a later drop-in moves apt-daily-upgrade.timer
# back to once a day: only the calendar the timer really runs on shows it.
set -eu
printf '%s\n' '[Timer]' 'OnCalendar=' 'OnCalendar=daily' > /etc/systemd/system/apt-daily-upgrade.timer.d/zz-test.conf
systemctl daemon-reload
systemctl show apt-daily-upgrade.timer -p TimersCalendar
