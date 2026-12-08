#!/bin/bash
# Test setup, run as root on a CI runner with Docker, before the component is
# installed: a test registry over HTTPS with a test CA at tc-registry.test
# (127.0.0.1 on this runner), port 5055, from the same tests/registry.py the
# Newer Image Versions monitor's tests use, and the helper commands the steps use:
#   tc-test-reg start|stop           the registry (switch files in /tmp/tc-test-registry-5055)
#   tc-test-img NAME TAG [FLAVOUR]   build a tiny image and push it as NAME:TAG to the registry,
#                                    moving the tag when it is there. FLAVOUR: bad (the
#                                    service check fails: no /ok in the image), faildump (a
#                                    pg_dumpall that fails and says the password on stderr)
#   tc-test-up PROJECT               docker compose up -d of /srv/tc-test/PROJECT/compose.yaml
#   tc-test-win in|out|short|none|bad  the window file: now is inside it (it crosses midnight),
#                                    outside it, 10 minutes from its end, no file, garbage
#   tc-test-run [ARGS]               the updater as the timer starts it, clean environment,
#                                    output kept in /tmp/tc-test-all.log, then its exit code
#   tc-test-conf KEY VALUE           a setting in /etc/default/tc-docker-update
#   tc-test-img-id CONTAINER         the id of the image a container runs
#   tc-test-clean                    containers, rollback tags, projects, state, dumps, hooks gone
set -e
D="$PWD/Scripts/docker-configure-image-updates-lin/tests"
test -f "$D/registry.py"
cp "$D/registry.py" /usr/local/sbin/tc-test-registry
cat > /usr/local/bin/tc-test-reg <<'EOF'
#!/bin/bash
d=/tmp/tc-test-registry-5055
case "$1" in
start)
    mkdir -p "$d"; [ -s "$d.pid" ] && kill "$(cat "$d.pid")" 2>/dev/null; sleep 1
    setsid nohup python3 /usr/local/sbin/tc-test-registry 5055 "$d" /etc/tc-test-pki/registry.crt /etc/tc-test-pki/registry.key >"$d.log" 2>&1 </dev/null &
    echo $! > "$d.pid"
    for i in $(seq 20); do curl -fsS "https://tc-registry.test:5055/v2/" >/dev/null 2>&1 && break; sleep 1; done
    curl -fsS "https://tc-registry.test:5055/v2/" >/dev/null && echo "test registry answers on https://tc-registry.test:5055" ;;
stop)
    [ -s "$d.pid" ] && kill "$(cat "$d.pid")" 2>/dev/null; rm -f "$d.pid" ;;
esac
EOF
cat > /usr/local/bin/tc-test-img <<'EOF'
#!/bin/bash
# tc-test-img NAME TAG [bad|faildump]
name=$1; tag=$2; flavour=${3:-}
# pushed under a second name of the same registry, so building a newer image never moves the
# tag a running container's image has (and with it, its registry digest)
ref="tc-push.test:5055/$name:$tag"
r=$(mktemp -d); mkdir -p "$r/bin"; cp /bin/sleep "$r/bin/"
cp "$(readlink -f /bin/sh)" "$r/bin/sh"
for b in /bin/sleep "$(readlink -f /bin/sh)"; do
    for l in $(ldd "$b" | grep -oE '/[^ ]+'); do mkdir -p "$r$(dirname "$l")"; cp "$l" "$r$l"; done
done
[ "$flavour" = bad ] || echo ok > "$r/ok"
date +%s%N > "$r/build"
cat > "$r/bin/pg_isready" <<'X'
#!/bin/sh
exit 0
X
if [ "$flavour" = faildump ]; then
cat > "$r/bin/pg_dumpall" <<'X'
#!/bin/sh
echo "FAILING with the password $PGPASSWORD" >&2
exit 1
X
else
cat > "$r/bin/pg_dumpall" <<'X'
#!/bin/sh
# succeeds only when the password reached it from the container's own environment
[ -n "$PGPASSWORD" ] && [ "$PGPASSWORD" = "$POSTGRES_PASSWORD" ] || exit 1
echo "-- dump of every database"
X
fi
chmod 755 "$r/bin/pg_isready" "$r/bin/pg_dumpall"
tar -C "$r" -c . | docker import --change "LABEL tc.nonce=$(date +%s%N)" --change 'CMD ["/bin/sleep","86400"]' - "$ref" >/dev/null
rm -rf "$r"
docker push -q "$ref" >/dev/null || echo "PUSH FAILED: $ref"
docker image inspect -f "$ref {{json .RepoDigests}}" "$ref"
docker rmi "$ref" >/dev/null 2>&1
EOF
cat > /usr/local/bin/tc-test-up <<'EOF'
#!/bin/bash
cd "/srv/tc-test/$1" && docker compose -p "$1" up -d 2>&1 | tail -n 3
EOF
cat > /usr/local/bin/tc-test-win <<'EOF'
#!/bin/bash
f=/etc/tc-docker/update-window
all=Mon,Tue,Wed,Thu,Fri,Sat,Sun
case "$1" in
in)  # a zone where it is 23:xx or 00:xx now, and a window 23:00-01:00 across midnight
    for i in $(seq -12 14); do
        if [ "$i" -gt 0 ]; then z=Etc/GMT-$i; elif [ "$i" -lt 0 ]; then z=Etc/GMT+${i#-}; else z=Etc/GMT; fi
        h=$(TZ=$z date +%H)
        if [ "$h" = 23 ] || [ "$h" = 00 ]; then echo "$all 23:00-01:00 $z" > $f; break; fi
    done
    echo "window: $(cat $f)" ;;
out)  # every day but today (in UTC), all day
    today=$(date -u +%a)
    days=$(echo $all | tr ',' '\n' | grep -v "^$today$" | paste -sd,)
    echo "$days 00:00-23:59 UTC" > $f; echo "window: $(cat $f)" ;;
short)  # started 30 minutes ago, ends in 10
    echo "$all $(date -u -d '30 minutes ago' +%H:%M)-$(date -u -d '10 minutes' +%H:%M) UTC" > $f; echo "window: $(cat $f)" ;;
none) rm -f $f; echo "no window file" ;;
bad)  echo "Tue,Thu 25:00-07:00 UTC" > $f; echo "window: $(cat $f)" ;;
esac
EOF
cat > /usr/local/bin/tc-test-run <<'EOF'
#!/bin/bash
out=$(env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root /usr/local/sbin/tc-docker-update "$@" 2>&1); rc=$?
printf '%s\n' "$out" | tee -a /tmp/tc-test-all.log
echo "exit $rc"
EOF
cat > /usr/local/bin/tc-test-conf <<'EOF'
#!/bin/bash
sed -i "s/^$1=.*/$1=$2/" /etc/default/tc-docker-update
grep "^$1=" /etc/default/tc-docker-update
EOF
cat > /usr/local/bin/tc-test-img-id <<'EOF'
#!/bin/bash
docker inspect -f '{{.Image}}' "$1"
EOF
cat > /usr/local/bin/tc-test-clean <<'EOF'
#!/bin/bash
docker rm -f $(docker ps -aq) >/dev/null 2>&1 || true
for t in $(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep '^tc-rollback/'); do docker rmi "$t" >/dev/null 2>&1; done
for t in $(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep '^tc-registry.test:5055/'); do docker rmi -f "$t" >/dev/null 2>&1; done
rm -rf /srv/tc-test /var/backups/tc-docker /etc/tc-docker/hooks/* /var/lib/tc-docker/update-status /var/lib/tc-docker/update-image-digests.tsv
echo "clean"
EOF
chmod 755 /usr/local/sbin/tc-test-registry /usr/local/bin/tc-test-*
mkdir -p /etc/tc-test-pki; cd /etc/tc-test-pki
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=tc-test-ca -keyout ca.key -out ca.crt -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj /CN=tc-registry.test -keyout registry.key -out registry.csr 2>/dev/null
printf 'subjectAltName=DNS:tc-registry.test,DNS:tc-push.test\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' > ext
openssl x509 -req -in registry.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -out registry.crt -extfile ext 2>/dev/null
grep -q ' tc-registry.test$' /etc/hosts || echo '127.0.0.1 tc-registry.test' >> /etc/hosts
grep -q ' tc-push.test$' /etc/hosts || echo '127.0.0.1 tc-push.test' >> /etc/hosts
mkdir -p /etc/docker/certs.d/tc-registry.test:5055 && cp ca.crt /etc/docker/certs.d/tc-registry.test:5055/ca.crt
mkdir -p /etc/docker/certs.d/tc-push.test:5055 && cp ca.crt /etc/docker/certs.d/tc-push.test:5055/ca.crt
cp ca.crt /usr/local/share/ca-certificates/tc-test-ca.crt && update-ca-certificates >/dev/null 2>&1
cd /
docker ps -aq | xargs -r docker rm -f >/dev/null 2>&1 || true
rm -rf /var/lib/tc-docker /var/lib/tc-docker-monitor /tmp/tc-test-all.log
tc-test-reg start
echo "helpers installed"
