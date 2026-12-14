#!/bin/bash
# Plant a stand-in installer at /tmp/next-uos-installer: a real ELF program
# (sleep, so a step can run it), padded past the size an installer must have,
# owned by uosserver, mode 755. The server is put down with it, and the
# records of earlier runs are emptied.
set -e
T=/run/tc-test
rm -rf /tmp/next-uos-installer
cp "$(command -v sleep)" /tmp/next-uos-installer
truncate -s 2M /tmp/next-uos-installer
chown uosserver /tmp/next-uos-installer
chmod 755 /tmp/next-uos-installer
echo down >$T/state
echo "$(( $(date +%s) - 86400 ))" >$T/created
: >$T/calls; : >$T/journal; : >$T/socket.log; echo ack >$T/mode
echo "installer planted, server down, listener mode $(cat $T/mode)"
