#!/bin/bash
# Give the test user three authorized keys: a 1024-bit RSA key and a good
# ed25519 key with options in authorized_keys, a DSA key in authorized_keys2.
set -e
h=$(getent passwd tctest | cut -d: -f6)
install -d -m 700 -o tctest "$h/.ssh"
{
	echo '# tc-test'
	cat /root/tc-test-keys/rsa1024.pub
	echo "from=\"192.0.2.*\",no-pty $(cat /root/tc-test-keys/ed25519.pub)"
} >"$h/.ssh/authorized_keys"
cat /root/tc-test-keys/dsa.pub >"$h/.ssh/authorized_keys2"
echo "keys planted: $(cat "$h/.ssh/authorized_keys" "$h/.ssh/authorized_keys2" | grep -c AAAA)"
