#!/bin/bash
# The package back, if the runner had it before the test.
set -eu
state=/var/tmp/tc-uu-app-test
if [ -e "$state/was-installed" ]; then
	DEBIAN_FRONTEND=noninteractive apt-get install -y -qq unattended-upgrades >/dev/null
fi
rm -rf "$state"
echo restored
