#!/usr/bin/env python3
"""Stand-in for UniFi's updater: listens on /run/uosserver-updater.sock.

Appends repr() of each message to /run/tc-test/socket.log. When the message is
the update request it writes the lines the real updater logs to
/run/tc-test/journal (the fake journalctl prints that file) and, 3 seconds
later, makes the fake server serve from a container created just now.
/run/tc-test/mode: ack (default; the request without a newline), newline (only
with one), deaf (takes everything, logs nothing).
"""
import os
import socket
import time

T = "/run/tc-test"
SOCK = "/run/uosserver-updater.sock"
WANT = "update:/tmp/next-uos-installer"


def put(name, text, how="w"):
    with open(os.path.join(T, name), how) as f:
        f.write(text)


if os.path.exists(SOCK):
    os.unlink(SOCK)
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(SOCK)
os.chmod(SOCK, 0o770)
s.listen(4)
put("updater.pid", str(os.getpid()))
while True:
    c, _ = s.accept()
    c.settimeout(3)
    data = b""
    try:
        while chunk := c.recv(4096):
            data += chunk
    except OSError:
        pass
    c.close()
    msg = data.decode(errors="replace")
    put("socket.log", repr(msg) + "\n", "a")
    try:
        mode = open(os.path.join(T, "mode")).read().strip()
    except OSError:
        mode = "ack"
    if (mode == "ack" and msg == WANT) or (mode == "newline" and msg == WANT + "\n"):
        put("journal", f'Socket incoming: "{WANT}"\nSetting execute permissions on /tmp/next-uos-installer\nRunning new installer\n', "a")
        time.sleep(3)
        put("created", str(int(time.time())))
        put("state", "serving")
