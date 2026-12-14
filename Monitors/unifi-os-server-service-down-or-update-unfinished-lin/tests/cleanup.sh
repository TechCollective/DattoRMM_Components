#!/bin/bash
# Remove what setup.sh and the steps put on the runner.
for t in systemctl podman curl needrestart; do
	if grep -qs tc-test-shim "/usr/local/sbin/$t"; then rm -f "/usr/local/sbin/$t"; fi
done
rm -rf /etc/needrestart/conf.d/tc-test-uosserver.conf /var/lib/tc-unifi-os-server /tmp/next-uos-installer /usr/local/bin/uosserver /etc/systemd/system/uosserver-tc-test.service
pkill -f '^sleep 600$' || true
echo "cleaned up"
