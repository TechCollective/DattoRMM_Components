#!/bin/bash
# Test setup, run as root on a CI runner with Docker: the helper commands the
# steps use and two test registries over HTTPS with a test CA at tc-registry.test
# (127.0.0.1 on this runner), ports 5055 (answers) and 4290 (refuses tags/list).
#   tc-test-reg start|stop PORT   a registry; its switch files are in /tmp/tc-test-registry-PORT
#   tc-test-tags PORT REPO TAG... put tags in a registry (a manifest each; no image behind them)
#   tc-test-ctr NAME REF [OPTS]   run a container tc-NAME from REF (a tiny image tagged as REF)
#   tc-test-clean                 remove every container
#   tc-test-state                 the cache directory and file
set -e
D="$PWD/Monitors/docker-newer-image-versions-available-lin/tests"
test -f "$D/registry.py"
cp "$D/registry.py" /usr/local/sbin/tc-test-registry
cat > /usr/local/bin/tc-test-reg <<'EOF'
#!/bin/bash
d=/tmp/tc-test-registry-$2
case "$1" in
start)
    mkdir -p "$d"; [ -s "$d.pid" ] && kill "$(cat "$d.pid")" 2>/dev/null; sleep 1
    setsid nohup python3 /usr/local/sbin/tc-test-registry "$2" "$d" /etc/tc-test-pki/registry.crt /etc/tc-test-pki/registry.key >"$d.log" 2>&1 </dev/null &
    echo $! > "$d.pid"
    for i in $(seq 20); do curl -fsS "https://tc-registry.test:$2/v2/" >/dev/null 2>&1 && break; sleep 1; done
    curl -fsS "https://tc-registry.test:$2/v2/" >/dev/null && echo "test registry answers on https://tc-registry.test:$2" ;;
stop)
    [ -s "$d.pid" ] && kill "$(cat "$d.pid")" 2>/dev/null; rm -f "$d.pid" ;;
esac
EOF
cat > /usr/local/bin/tc-test-tags <<'EOF'
#!/bin/bash
port=$1; repo=$2; shift 2
for t in "$@"; do
    curl -fsS -X PUT -H 'Content-Type: application/vnd.oci.image.manifest.v1+json' --data "{\"tag\":\"$t\"}" \
        "https://tc-registry.test:$port/v2/$repo/manifests/$t" -o /dev/null || echo "PUT FAILED: $repo:$t"
done
echo "$port/$repo: $*"
EOF
cat > /usr/local/bin/tc-test-ctr <<'EOF'
#!/bin/bash
name=$1; ref=$2; shift 2
case "$ref" in *@*) ;; *) docker tag tc-test-base "$ref" ;; esac
docker rm -f "tc-$name" >/dev/null 2>&1
docker run -d --name "tc-$name" "$@" "$ref" >/dev/null && echo "running tc-$name from $ref"
EOF
cat > /usr/local/bin/tc-test-clean <<'EOF'
#!/bin/bash
docker rm -f $(docker ps -aq) >/dev/null 2>&1 || true
echo "no containers"
EOF
cat > /usr/local/bin/tc-test-state <<'EOF'
#!/bin/bash
d=/var/lib/tc-docker; f=$d/image-tags.tsv
ls -lad "$d" 2>&1
if [ -f "$f" ] && [ ! -L "$f" ]; then echo "--- $f (now $(date +%s)):"; ls -la "$f"; cut -c1-60 "$f"; else echo "(no cache file)"; fi
EOF
chmod 755 /usr/local/sbin/tc-test-registry /usr/local/bin/tc-test-reg /usr/local/bin/tc-test-tags /usr/local/bin/tc-test-ctr /usr/local/bin/tc-test-clean /usr/local/bin/tc-test-state
mkdir -p /etc/tc-test-pki; cd /etc/tc-test-pki
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=tc-test-ca -keyout ca.key -out ca.crt -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj /CN=tc-registry.test -keyout registry.key -out registry.csr 2>/dev/null
printf 'subjectAltName=DNS:tc-registry.test\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' > ext
openssl x509 -req -in registry.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -out registry.crt -extfile ext 2>/dev/null
grep -q ' tc-registry.test$' /etc/hosts || echo '127.0.0.1 tc-registry.test' >> /etc/hosts
for p in 5055 4290; do mkdir -p /etc/docker/certs.d/tc-registry.test:$p && cp ca.crt /etc/docker/certs.d/tc-registry.test:$p/ca.crt; done
cp ca.crt /usr/local/share/ca-certificates/tc-test-ca.crt && update-ca-certificates >/dev/null 2>&1
cd /
tc-test-clean >/dev/null
rm -rf /var/lib/tc-docker /var/lib/tc-docker-monitor
tc-test-reg start 5055
tc-test-reg start 4290
touch /tmp/tc-test-registry-4290/notags
# One tiny image (sleep and its libraries), kept as tc-test-base; every container
# in the tests is this image under another name.
r=$(mktemp -d); mkdir -p "$r/bin"; cp /bin/sleep "$r/bin/"
for l in $(ldd /bin/sleep | grep -oE '/[^ ]+'); do mkdir -p "$r$(dirname "$l")"; cp "$l" "$r$l"; done
tar -C "$r" -c . | docker import --change 'CMD ["/bin/sleep","86400"]' - tc-test-base >/dev/null
rm -rf "$r"
# The image a digest pin names: pushed once as pin:2.4.1, its registry digest kept.
docker tag tc-test-base tc-registry.test:5055/pin:2.4.1
docker push -q tc-registry.test:5055/pin:2.4.1 >/dev/null
docker image inspect -f '{{index .RepoDigests 0}}' tc-registry.test:5055/pin:2.4.1 | cut -d@ -f2 > /tmp/tc-test-pin-digest
echo "pin digest: $(cat /tmp/tc-test-pin-digest)"
# The tags the scenarios compare against.
tc-test-tags 5055 app 3.5.1 3.5.2 3.6.0 3.9.4 4.0.0 4.1.0 3.6 3.7.0-rc1 3.8.0-alpine v3.8.0 4.2.0-rc1 5.0.0-rc1 5.1.0-rc1 latest
tc-test-tags 5055 db 12.2 12.22 12.30.1 13.0 18.0 v19.0 19.0-alpine
tc-test-tags 5055 alp 16-alpine 17-alpine 17 17-bookworm 16.1-alpine
tc-test-tags 5055 vv v7.6.0 v7.7.0 7.8.0
tc-test-tags 5055 pat 1.0.0 1.0.5
tc-test-tags 5055 pin 2.5.0 3.0.0
tc-test-tags 4290 closed 1.0
echo "helpers installed"
