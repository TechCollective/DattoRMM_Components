#!/bin/bash
# A host the install component has never run on: none of our three files.
set -eu
rm -rf /etc/apt/apt.conf.d/52techcollective-periodic \
	/etc/systemd/system/apt-daily.timer.d /etc/systemd/system/apt-daily-upgrade.timer.d
systemctl daemon-reload
echo removed
