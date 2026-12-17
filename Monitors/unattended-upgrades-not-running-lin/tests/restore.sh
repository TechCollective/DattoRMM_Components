#!/bin/bash
# Undoes the other test scripts: the runner's own log directory, /etc/os-release
# and apt timers back, our schedule files gone, and the package removed again if
# the test installed it.
set -eu
state=/var/tmp/tc-uu-test
log_dir=/var/log/unattended-upgrades
if [ -e "$state/os-release" ] || [ -L "$state/os-release" ]; then
    rm -f /etc/os-release
    mv "$state/os-release" /etc/os-release
fi
for u in apt-daily.timer apt-daily-upgrade.timer; do
    if [ -e "$state/$u" ]; then mv "$state/$u" "$(cat "$state/$u.path")"; fi
done
rm -rf /etc/apt/apt.conf.d/52techcollective-periodic \
    /etc/systemd/system/apt-daily.timer.d /etc/systemd/system/apt-daily-upgrade.timer.d
systemctl daemon-reload
for u in apt-daily.timer apt-daily-upgrade.timer; do
    if [ -e "$state/$u.active" ]; then systemctl start "$u"; fi
done
rm -rf "$log_dir"
if [ -e "$state/log-dir" ]; then mv "$state/log-dir" "$log_dir"; fi
if [ -e "$state/installed-by-test" ]; then
    DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq unattended-upgrades >/dev/null
fi
rm -rf "$state"
echo restored
