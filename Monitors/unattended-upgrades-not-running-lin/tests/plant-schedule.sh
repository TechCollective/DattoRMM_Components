#!/bin/bash
# Puts the 12-hourly schedule in place, as "Ubuntu Unattended Upgrades [LIN]"
# (install) does, and takes away the override tests/override-calendar.sh adds.
# tests/restore.sh removes it all.
set -eu
mkdir -p /etc/systemd/system/apt-daily.timer.d /etc/systemd/system/apt-daily-upgrade.timer.d
rm -f /etc/systemd/system/apt-daily-upgrade.timer.d/zz-test.conf
cat > /etc/apt/apt.conf.d/52techcollective-periodic <<'CONF'
// TechCollective: the systemd timers set the schedule; apt runs on every trigger
APT::Periodic::Update-Package-Lists "always";
APT::Periodic::Unattended-Upgrade "always";
CONF
cat > /etc/systemd/system/apt-daily.timer.d/techcollective.conf <<'CONF'
[Timer]
OnCalendar=
OnCalendar=*-*-* 11,23:30 UTC
RandomizedDelaySec=15m
CONF
cat > /etc/systemd/system/apt-daily-upgrade.timer.d/techcollective.conf <<'CONF'
[Timer]
OnCalendar=
OnCalendar=*-*-* 00,12:00 UTC
RandomizedDelaySec=30m
CONF
systemctl daemon-reload
systemctl show apt-daily.timer apt-daily-upgrade.timer -p TimersCalendar
apt-config dump | grep '^APT::Periodic::'
echo planted
