#!/bin/bash
# Run the monitor as the harness does with the registry slow to answer, and send
# it TERM after 4 seconds (the request in progress ends by itself, within 20). The harness checks result blocks only on runComponent
# steps, so this counts them itself. Needs tests/setup.sh to have run, and one
# container on a version tag.
m="$PWD/Monitors/docker-newer-image-versions-available-lin/docker-newer-image-versions-available-lin.sh"
test -f "$m" || { echo "cannot find $m"; exit 1; }
out=$(mktemp)
echo 30 > /tmp/tc-test-registry-5055/delay
env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root usrTagCacheDays=0 /bin/bash "$m" >"$out" 2>&1 &
pid=$!
sleep 4
kill -TERM "$pid"
t0=$SECONDS; wait "$pid"
rc=$?; s=$((SECONDS - t0))
rm -f /tmp/tc-test-registry-5055/delay
echo "exit status: $rc. Result $s seconds after TERM."
# bash runs its TERM trap when the request in progress (curl, 20 seconds at most) ends
[ "$s" -le 25 ] && echo "result within 25 seconds of TERM"
cat "$out"
echo "start markers: $(grep -c '^<-Start Result->$' "$out"), end markers: $(grep -c '^<-End Result->$' "$out"), STATUS lines: $(grep -c '^STATUS=' "$out")"
rm -f "$out"
