#!/bin/bash
# Remove what setup.sh and the steps put on the runner.
pkill -f '^python3 /run/tc-test/listener.py$' || true
pkill -f '^sleep 30[0-9]$' || true
pkill -f '^/tmp/next-uos-installer ' || true
for t in systemctl podman curl journalctl needrestart; do
	if grep -qs tc-test-shim "/usr/local/sbin/$t"; then rm -f "/usr/local/sbin/$t"; fi
done
if grep -qs tc-test-shim /usr/local/bin/uosserver; then rm -f /usr/local/bin/uosserver; fi
rm -rf /run/tc-test /run/uosserver-updater.sock /etc/needrestart/conf.d/tc-test-uosserver.conf /var/lib/tc-unifi-os-server /tmp/next-uos-installer /tmp/tc-test-installer
echo "cleaned up"
