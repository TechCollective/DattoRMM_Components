#!/bin/bash
# Fixtures for the test: one small base image, tagged under three more names so
# that the monitor's image-name rules see a "traefik", a "postgres" and a
# "pg-gvm" (used by a later step), and
# four running containers:
#   tc-svc-web      answers on port 80 (published), with a Traefik router label
#   tc-svc-traefik  image named traefik, port 80 published: answers every
#                   hostname, and 502 for bad.example.com
#   tc-svc-pg       image named postgres, with a stand-in pg_isready that exits 0
#   tc-svc-plain    nothing to check
# Everything it writes is under /var/tmp/tc-svc.
set -u
BASE=python:3.12-alpine
D=/var/tmp/tc-svc
# shellcheck disable=SC2046  # the names are meant to split
docker rm -f $(docker ps -aq --filter name=tc-svc-) >/dev/null 2>&1
rm -rf "$D"; mkdir -p "$D/pgbin" "$D/shim" || exit 1
docker image inspect "$BASE" >/dev/null 2>&1 || docker pull -q "$BASE" >/dev/null || { echo "cannot get $BASE"; exit 1; }
docker tag "$BASE" tc-test/traefik:1 && docker tag "$BASE" tc-test/postgres:1 && docker tag "$BASE" tc-test/pg-gvm:1 || exit 1
cat > "$D/server.py" <<'PY'
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        host = (self.headers.get("Host") or "").split(":")[0]
        code = 502 if host == "bad.example.com" else 200
        self.send_response(code); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"ok")
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("0.0.0.0", 80), H).serve_forever()
PY
printf '#!/bin/sh\nexit 0\n' > "$D/pgbin/pg_isready"; chmod 755 "$D/pgbin/pg_isready"
V="$D/server.py:/server.py:ro"
docker run -d --name tc-svc-web -v "$V" -p 127.0.0.1:18080:80 \
    -l 'traefik.http.routers.web.rule=Host(`app.example.com`)' "$BASE" python3 /server.py >/dev/null || exit 1
docker run -d --name tc-svc-traefik -v "$V" -p 127.0.0.1:18081:80 tc-test/traefik:1 python3 /server.py >/dev/null || exit 1
docker run -d --name tc-svc-pg -v "$D/pgbin:/usr/local/sbin:ro" tc-test/postgres:1 sleep 3600 >/dev/null || exit 1
docker run -d --name tc-svc-plain "$BASE" sleep 3600 >/dev/null || exit 1
# Wait until both servers answer, so the first run is not a race.
for _ in $(seq 30); do
    if docker exec tc-svc-web python3 -c 'import socket; socket.create_connection(("127.0.0.1", 80), 1)' 2>/dev/null \
        && docker exec tc-svc-traefik python3 -c 'import socket; socket.create_connection(("127.0.0.1", 80), 1)' 2>/dev/null; then
        echo "fixtures ready: $(docker ps --filter name=tc-svc- --format '{{.Names}}' | sort | tr '\n' ' ')"
        exit 0
    fi
    sleep 1
done
echo "the test servers did not start"; docker logs tc-svc-web 2>&1 | tail -5
exit 1
