#!/usr/bin/env python3
# tc-test-registry PORT DIR [CERT KEY]: a minimal image registry (the Docker
# Registry HTTP API v2, enough for docker push, docker pull and a manifest
# lookup) on 127.0.0.1, so a test can give an image a real registry digest
# without the internet. With CERT and KEY it serves HTTPS. Files in DIR change
# how it answers, so a test can switch them on and off:
#   htpasswd   "user:password": every request needs that Basic login
#   ratelimit  manifest and tags/list requests get 429 Too Many Requests, as
#              Docker Hub's do
#   delay      manifest and tags/list requests wait this many seconds first
#   bearer     every request needs "Authorization: Bearer tc-token", which
#              GET /token hands out (the token handshake of Docker Hub)
#   notags     tags/list answers 403, as a registry that will not list tags
#   pagesize   tags/list pages hold this many tags, with a Link: rel="next"
# Every manifest and tags/list request is appended to DIR/requests.log.
import base64, hashlib, os, ssl, sys, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs
PORT, DIR = int(sys.argv[1]), sys.argv[2]
for sub in ("blobs", "uploads", "manifests"):
    os.makedirs(os.path.join(DIR, sub), exist_ok=True)
def safe(s): return s.replace("/", "_").replace(":", "_")
def sha(b): return "sha256:" + hashlib.sha256(b).hexdigest()
def flag(n):
    try: return open(os.path.join(DIR, n)).read().strip()
    except OSError: return None
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def send(self, code, body=b"", headers=None):
        self.send_response(code)
        for k, v in (headers or {}).items(): self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Docker-Distribution-API-Version", "registry/2.0")
        self.end_headers()
        if self.command != "HEAD": self.wfile.write(body)
    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n: return self.rfile.read(n)
        if self.headers.get("Transfer-Encoding", "").lower() != "chunked": return b""
        out = b""
        while True:
            size = int(self.rfile.readline().strip().split(b";")[0], 16)
            if size == 0: self.rfile.readline(); return out
            out += self.rfile.read(size); self.rfile.readline()
    def route(self):
        u = urlparse(self.path); p = u.path; q = parse_qs(u.query)
        login = flag("htpasswd")
        if login:
            want = "Basic " + base64.b64encode(login.encode()).decode()
            if self.headers.get("Authorization") != want:
                self.body()
                return self.send(401, b'{"errors":[{"code":"UNAUTHORIZED","message":"authentication required"}]}',
                                 {"WWW-Authenticate": 'Basic realm="tc-test-registry"', "Content-Type": "application/json"})
        if p == "/token": return self.send(200, b'{"token":"tc-token"}', {"Content-Type": "application/json"})
        if flag("bearer") is not None and self.headers.get("Authorization") != "Bearer tc-token":
            self.body()
            return self.send(401, b'{"errors":[{"code":"UNAUTHORIZED"}]}',
                             {"WWW-Authenticate": f'Bearer realm="https://{self.headers["Host"]}/token",service="tc-test-registry"', "Content-Type": "application/json"})
        if p in ("/v2", "/v2/"): return self.send(200, b"{}")
        if p.endswith("/tags/list"):
            name = p[4:-len("/tags/list")]
            with open(f"{DIR}/requests.log", "a") as log: log.write(f"{self.command} {p}\n")
            if flag("delay"): time.sleep(int(flag("delay")))
            if flag("ratelimit") is not None:
                return self.send(429, b'{"errors":[{"code":"TOOMANYREQUESTS"}]}', {"Content-Type": "application/json"})
            if flag("notags") is not None: return self.send(403, b'{"errors":[{"code":"DENIED"}]}', {"Content-Type": "application/json"})
            pre = safe(name) + "@"
            tags = sorted(f[len(pre):] for f in os.listdir(f"{DIR}/manifests") if f.startswith(pre) and not f.endswith(".type") and not f[len(pre):].startswith("sha256_"))
            if not tags: return self.send(404, b'{"errors":[{"code":"NAME_UNKNOWN"}]}', {"Content-Type": "application/json"})
            size = int(flag("pagesize") or 1000); last = q.get("last", [""])[0]
            tags = [t for t in tags if t > last]; page = tags[:size]; hdr = {"Content-Type": "application/json"}
            if len(tags) > size: hdr["Link"] = f'</v2/{name}/tags/list?last={page[-1]}&n={size}>; rel="next"'
            return self.send(200, ('{"name":"%s","tags":[%s]}' % (name, ",".join('"%s"' % t for t in page))).encode(), hdr)
        if "/blobs/uploads/" in p:
            name, rest = p[4:].split("/blobs/uploads/", 1)
            if self.command == "POST":
                uid = uuid.uuid4().hex
                open(f"{DIR}/uploads/{uid}", "wb").close()
                return self.send(202, headers={"Location": f"/v2/{name}/blobs/uploads/{uid}", "Range": "0-0", "Docker-Upload-UUID": uid})
            uid = rest.strip("/"); f = f"{DIR}/uploads/{uid}"
            with open(f, "ab") as fh: fh.write(self.body())
            if self.command == "PATCH":
                return self.send(202, headers={"Location": f"/v2/{name}/blobs/uploads/{uid}", "Range": f"0-{max(os.path.getsize(f) - 1, 0)}", "Docker-Upload-UUID": uid})
            d = q["digest"][0]
            if sha(open(f, "rb").read()) != d: return self.send(400, b'{"errors":[{"code":"DIGEST_INVALID"}]}')
            os.replace(f, f"{DIR}/blobs/{safe(d)}")
            return self.send(201, headers={"Location": f"/v2/{name}/blobs/{d}", "Docker-Content-Digest": d})
        if "/blobs/" in p:
            d = p.rsplit("/blobs/", 1)[1]; f = f"{DIR}/blobs/{safe(d)}"
            if not os.path.exists(f): return self.send(404, b'{"errors":[{"code":"BLOB_UNKNOWN"}]}')
            return self.send(200, open(f, "rb").read(), {"Docker-Content-Digest": d, "Content-Type": "application/octet-stream"})
        if "/manifests/" in p:
            name, ref = p[4:].rsplit("/manifests/", 1)
            if self.command == "PUT":
                data = self.body(); d = sha(data)
                for r in (ref, d):
                    open(f"{DIR}/manifests/{safe(name)}@{safe(r)}", "wb").write(data)
                    open(f"{DIR}/manifests/{safe(name)}@{safe(r)}.type", "w").write(self.headers.get("Content-Type", ""))
                return self.send(201, headers={"Location": f"/v2/{name}/manifests/{d}", "Docker-Content-Digest": d})
            with open(f"{DIR}/requests.log", "a") as log: log.write(f"{self.command} {p}\n")
            delay = flag("delay")
            if delay: time.sleep(int(delay))
            if flag("ratelimit") is not None:
                return self.send(429, b'{"errors":[{"code":"TOOMANYREQUESTS","message":"You have reached your pull rate limit."}]}', {"Content-Type": "application/json"})
            f = f"{DIR}/manifests/{safe(name)}@{safe(ref)}"
            if not os.path.exists(f): return self.send(404, b'{"errors":[{"code":"MANIFEST_UNKNOWN","message":"manifest unknown"}]}', {"Content-Type": "application/json"})
            data = open(f, "rb").read()
            return self.send(200, data, {"Docker-Content-Digest": sha(data), "Content-Type": open(f + ".type").read()})
        return self.send(404)
    do_GET = do_HEAD = do_POST = do_PATCH = do_PUT = route
srv = ThreadingHTTPServer(("127.0.0.1", PORT), H)
if len(sys.argv) > 4:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(sys.argv[3], sys.argv[4])
    srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
