#!/bin/bash
# Run the monitor as the harness does, with a docker that never answers first
# on its PATH, and send it TERM after 3 seconds. The harness checks result
# blocks only on runComponent steps, so this counts them itself.
m="$PWD/Monitors/docker-services-not-responding-lin/docker-services-not-responding-lin.sh"
test -f "$m" || { echo "cannot find $m"; exit 1; }
d=/var/tmp/tc-svc; mkdir -p "$d/shim"
printf '#!/bin/sh\n# tc-test-shim: never answers\nexec sleep 600\n' > "$d/shim/docker"; chmod 755 "$d/shim/docker"
out="$d/kill.out"
env -i PATH="$d/shim:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" HOME=/root /bin/bash "$m" >"$out" 2>&1 &
pid=$!
sleep 3
kill -TERM "$pid"
t0=$SECONDS; wait "$pid"
rc=$?; s=$((SECONDS - t0))
echo "exit status: $rc. Result $s seconds after TERM."
[ "$s" -le 5 ] && echo "result within 5 seconds of TERM"
cat "$out"
echo "start markers: $(grep -c '^<-Start Result->$' "$out"), end markers: $(grep -c '^<-End Result->$' "$out"), STATUS lines: $(grep -c '^STATUS=' "$out")"
pkill -f '^sleep 600$' || true
rm -f "$d/shim/docker"
