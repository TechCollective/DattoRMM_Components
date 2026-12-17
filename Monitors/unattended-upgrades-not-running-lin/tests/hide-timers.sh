#!/bin/bash
# A host with no apt timers: both unit files are set aside for tests/restore.sh.
set -eu
state=/var/tmp/tc-uu-test
for u in apt-daily.timer apt-daily-upgrade.timer; do
	f=$(systemctl show "$u" -p FragmentPath --value)
	# A masked unit's path is /dev/null: never move that.
	if [ ! -f "$f" ]; then echo "$u has no unit file of its own ($f)"; exit 1; fi
	if systemctl is-active -q "$u"; then touch "$state/$u.active"; systemctl stop "$u"; fi
	printf '%s\n' "$f" > "$state/$u.path"
	mv "$f" "$state/$u"
done
systemctl daemon-reload
systemctl show apt-daily.timer apt-daily-upgrade.timer -p LoadState
