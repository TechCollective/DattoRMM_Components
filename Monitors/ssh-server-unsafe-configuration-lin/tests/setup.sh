#!/bin/bash
# The fixture every later step starts from, on a throwaway Ubuntu 24.04 runner:
# a real OpenSSH server with Ubuntu's stock sshd_config and one hardening
# drop-in, fresh host keys, throwaway user keys, and three helpers.
#   /usr/local/sbin/sshd       shim: hangs when tcTestHang=1, otherwise the real sshd
#   tc-test-conf               writes stdin to the drop-in the scenarios use (no stdin: removes it)
#   tc-test-run [--bash42] [VAR=value...]   runs the monitor as the harness does, timed
set -e
export DEBIAN_FRONTEND=noninteractive
M="$PWD/Monitors/ssh-server-unsafe-configuration-lin/ssh-server-unsafe-configuration-lin.sh"
test -f "$M"
test -x /usr/sbin/sshd || { apt-get update -qq >/dev/null; apt-get install -y -qq openssh-server >/dev/null; }
mkdir -p /run/sshd

# Ubuntu's stock sshd_config, whatever the runner image did to it. Stock still
# offers passwords and SHA-1 and 64-bit MACs, so "hardened" is this one drop-in.
# It sorts after 40-tc-test.conf and 50-cloud-init.conf: the first value wins.
cp /usr/share/openssh/sshd_config /etc/ssh/sshd_config
rm -f /etc/ssh/sshd_config.d/*.conf /etc/ssh/ssh_host_*
ssh-keygen -A >/dev/null
cat >/etc/ssh/sshd_config.d/60-tc-test-hardened.conf <<'CONF'
PasswordAuthentication no
KbdInteractiveAuthentication no
MACs hmac-sha2-256-etm@openssh.com,hmac-sha2-512-etm@openssh.com,umac-128-etm@openssh.com
CONF

# Throwaway keys, generated here and never used to log in anywhere.
rm -rf /root/tc-test-keys && mkdir -m 700 /root/tc-test-keys
ssh-keygen -q -t rsa -b 1024 -N '' -C 'tc-test old key' -f /root/tc-test-keys/rsa1024
ssh-keygen -q -t dsa -N '' -C 'tc-test dsa key' -f /root/tc-test-keys/dsa
ssh-keygen -q -t ed25519 -N '' -C 'tc-test good key' -f /root/tc-test-keys/ed25519

cat >/usr/local/sbin/sshd <<'SHIM'
#!/bin/sh
# tc-test-shim
[ "${tcTestHang:-}" = 1 ] && exec sleep 600
exec /usr/sbin/sshd "$@"
SHIM
cat >/usr/local/bin/tc-test-conf <<'SHIM'
#!/bin/bash
f=/etc/ssh/sshd_config.d/40-tc-test.conf
if [ -t 0 ] || [ "${1:-}" = --remove ]; then rm -f "$f"; echo "drop-in removed"; else cat >"$f"; echo "drop-in written"; fi
SHIM
cat >/usr/local/bin/tc-test-run <<'SHIM'
#!/bin/bash
b=/bin/bash; if [ "${1:-}" = --bash42 ]; then b=/opt/tc-bash42/bin/bash; shift; fi
t0=$(date +%s)
env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root "$@" "$b" "@MONITOR@"
rc=$?
secs=$(( $(date +%s) - t0 ))
echo "exit $rc after $secs seconds, under $("$b" -c 'echo "bash $BASH_VERSION"')"
[ "$secs" -lt 60 ] && echo "result inside 60 seconds"
exit 0
SHIM
sed -i "s|@MONITOR@|$M|" /usr/local/bin/tc-test-run
chmod 755 /usr/local/sbin/sshd /usr/local/bin/tc-test-conf /usr/local/bin/tc-test-run

# A running server: the runner's own service if it has one, otherwise a daemon on loopback.
pgrep -x sshd >/dev/null || /usr/sbin/sshd -p 2222 -o ListenAddress=127.0.0.1
pgrep -x sshd >/dev/null
/usr/sbin/sshd -T >/dev/null
echo "fixture ready: $(/usr/sbin/sshd -V 2>&1 | head -n 1)"
