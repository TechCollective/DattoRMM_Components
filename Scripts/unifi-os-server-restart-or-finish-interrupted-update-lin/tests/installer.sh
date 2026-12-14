#!/bin/bash
# Plant a stand-in installer at /tmp/next-uos-installer: a real ELF program
# (python3, so a step can run it; the runner's sleep is a multi-call binary
# that will not run under another name), at least the size an installer must be,
# owned by uosserver, mode 755. The server is put down with it, and the
# records of earlier runs are emptied.
set -e
T=/run/tc-test
rm -rf /tmp/next-uos-installer
cp "$(readlink -f "$(command -v python3)")" /tmp/next-uos-installer
truncate -s '>2M' /tmp/next-uos-installer
chown uosserver /tmp/next-uos-installer
chmod 755 /tmp/next-uos-installer
echo down >$T/state
echo "$(( $(date +%s) - 86400 ))" >$T/created
: >$T/calls; : >$T/journal; : >$T/socket.log; echo ack >$T/mode
echo "installer planted, server down, listener mode $(cat $T/mode)"
