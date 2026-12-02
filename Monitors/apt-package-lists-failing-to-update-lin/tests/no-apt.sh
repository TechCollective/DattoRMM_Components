#!/bin/bash
# Run the monitor as the harness does, on a PATH that holds everything in
# /usr/bin and /usr/sbin except apt-get: a host that is not APT-based. The
# harness checks result blocks only on runComponent steps, so this counts them
# itself.
m="$PWD/Monitors/apt-package-lists-failing-to-update-lin/apt-package-lists-failing-to-update-lin.sh"
test -f "$m" || { echo "cannot find $m"; exit 1; }
d=$(mktemp -d)
for f in /usr/sbin/* /usr/bin/*; do
	[ "${f##*/}" = apt-get ] || ln -sf "$f" "$d/"
done
out=$(env -i PATH="$d" HOME=/root /bin/bash "$m" 2>&1)
echo "exit status: $?."
printf '%s\n' "$out"
echo "start markers: $(printf '%s\n' "$out" | grep -c '^<-Start Result->$'), end markers: $(printf '%s\n' "$out" | grep -c '^<-End Result->$'), STATUS lines: $(printf '%s\n' "$out" | grep -c '^STATUS=')"
rm -rf "$d"
