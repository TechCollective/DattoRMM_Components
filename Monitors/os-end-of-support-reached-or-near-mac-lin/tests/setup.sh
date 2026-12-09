#!/bin/bash
# The machines the scenarios stand in for: os-release files for each distribution
# (the monitor reads them through tcTestOsRelease), and on Linux a `pro` shim
# whose answer tcTestPro picks. No tcTestPro: Ubuntu Pro is not attached.
set -e
d=/tmp/tc-os
mkdir -p "$d"
printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$d/ubuntu-24.04"
printf 'ID=ubuntu\nVERSION_ID="22.04"\n' >"$d/ubuntu-22.04"
printf 'ID=ubuntu\nVERSION_ID="20.04"\n' >"$d/ubuntu-20.04"
printf 'ID=ubuntu\nVERSION_ID="25.04"\n' >"$d/ubuntu-25.04"
printf 'ID=ubuntu\nVERSION_ID="99.04"\n' >"$d/ubuntu-99.04"
printf 'ID=debian\nVERSION_ID="12"\n' >"$d/debian-12"
printf 'ID=debian\nVERSION_ID="11"\n' >"$d/debian-11"
printf 'ID=fedora\nVERSION_ID="41"\n' >"$d/fedora-41"
echo "os-release files planted in $d"
[ "$(uname -s)" = Linux ] || exit 0
cat >/usr/local/sbin/pro <<'SHIM'
#!/bin/bash
svc() { printf '{"attached": %s, "services": [{"name": "esm-infra", "status": "%s"}, {"name": "livepatch", "status": "enabled"}]}\n' "$1" "$2"; }
case "${tcTestPro:-}" in
	enabled) svc true enabled ;;
	disabled) svc true disabled ;;
	hang) exec sleep 600 ;;
	garbage) echo 'not json' ;;
	error) exit 1 ;;
	*) svc false n/a ;;
esac
SHIM
chmod 755 /usr/local/sbin/pro
echo "pro shim installed: /usr/local/sbin/pro"
