#!/bin/bash
# Stand-ins for a UniFi OS Server host, which no CI runner has: fake systemctl,
# podman, curl, journalctl and needrestart first on the root PATH
# (/usr/local/sbin), a fake uosserver CLI, a real uosserver user (so the
# component's own runuser is what runs podman), a needrestart conf.d file that
# excludes uosserver, and tests/listener.py on the updater's socket. They keep
# the host's state in /run/tc-test:
#   state        serving | down: what systemctl, podman and curl report
#   created      when the container was created (seconds since 1970)
#   calls        every "systemctl start" the component made
#   journal      what journalctl -u uosserver-updater prints
#   socket.log   every message the listener received
#   mode         how the listener answers (see listener.py)
#   updater.pid  the updater's MainPID
# and read the run's variables:
#   tcTestUnit   absent | disabled: uosserver.service is not there, or disabled
#   tcTestStart  works (default) | stuck | fails: what "systemctl start uosserver.service" does
set -e
T=/run/tc-test
for t in systemctl podman curl journalctl needrestart; do
	if [ -e "/usr/local/sbin/$t" ] && ! grep -q tc-test-shim "/usr/local/sbin/$t"; then
		echo "/usr/local/sbin/$t is there and is not a test shim"; exit 1
	fi
done
if [ -e /usr/local/bin/uosserver ] && ! grep -q tc-test-shim /usr/local/bin/uosserver; then
	echo "/usr/local/bin/uosserver is there and is not a test shim"; exit 1
fi
mkdir -p /usr/local/sbin /usr/local/bin /run/systemd/system /var/lib/dpkg "$T"
real_systemctl=$(PATH=/usr/sbin:/usr/bin:/sbin:/bin command -v systemctl || echo /bin/false)
real_journalctl=$(PATH=/usr/sbin:/usr/bin:/sbin:/bin command -v journalctl || echo /bin/false)

cat >/usr/local/sbin/systemctl <<SHIM
#!/bin/sh
# tc-test-shim: answers "show" and "start" for the two uosserver units; the real systemctl answers the rest
case "\$*" in *uosserver*) ;; *) exec $real_systemctl "\$@" ;; esac
T=$T
now=\$(date +%s)
state=\$(cat \$T/state)
case "\$1" in
start)
	echo "\$*" >>\$T/calls
	case "\$*" in *uosserver-updater*) exit 0 ;; esac
	case "\${tcTestStart:-works}" in
	works) echo serving >\$T/state ;;
	fails) echo "Job for uosserver.service failed because the control process exited with error code." >&2; exit 1 ;;
	esac ;;
show)
	case "\$*" in
	*uosserver-updater.service*)
		printf 'LoadState=loaded\nActiveState=active\nUnitFileState=enabled\nMainPID=%s\nActiveEnterTimestamp=@%s\nInactiveEnterTimestamp=\n' "\$(cat \$T/updater.pid)" "\$((now - 864000))" ;;
	*)
		case "\${tcTestUnit:-}/\$state" in
		absent/*)   printf 'LoadState=not-found\nActiveState=inactive\nUnitFileState=\n' ;;
		disabled/*) printf 'LoadState=loaded\nActiveState=inactive\nUnitFileState=disabled\n' ;;
		*/serving)  printf 'LoadState=loaded\nActiveState=active\nUnitFileState=enabled\nActiveEnterTimestamp=@%s\nInactiveEnterTimestamp=\n' "\$((now - 30))" ;;
		*)          printf 'LoadState=loaded\nActiveState=inactive\nUnitFileState=enabled\nActiveEnterTimestamp=@%s\nActiveExitTimestamp=@%s\nInactiveEnterTimestamp=@%s\n' "\$((now - 90000))" "\$((now - 7500))" "\$((now - 7500))" ;;
		esac ;;
	esac ;;
*) echo "the shim does not know systemctl \$*" >&2; exit 1 ;;
esac
SHIM

cat >/usr/local/sbin/podman <<'SHIM'
#!/bin/sh
# tc-test-shim: one container, uosserver. Refuses, as the real one in effect
# does, unless asked as the uosserver user from a directory that user can
# enter, with XDG_RUNTIME_DIR set.
[ "$(id -un)" = uosserver ] || { echo "Error: asked as $(id -un), not uosserver" >&2; exit 125; }
[ "${XDG_RUNTIME_DIR:-}" = "/run/user/$(id -u)" ] || { echo "Error: XDG_RUNTIME_DIR is '${XDG_RUNTIME_DIR:-}'" >&2; exit 125; }
[ "$(pwd)" = / ] || { echo "Error: cannot chdir to $(pwd)" >&2; exit 125; }
case "$1" in
ps)      echo 0123456789ab ;;
inspect) if [ "$(cat /run/tc-test/state)" = serving ]; then s='running|healthy'; else s='exited|unhealthy'; fi
	echo "$s|$(cat /run/tc-test/created)" ;;
*)       echo "Error: the shim does not know podman $*" >&2; exit 125 ;;
esac
SHIM

cat >/usr/local/sbin/curl <<'SHIM'
#!/bin/sh
# tc-test-shim: prints the HTTP code, as -w '%{http_code}' does
case "$*" in *"https://127.0.0.1:11443/api/ping"*) ;; *) printf 000; exit 7 ;; esac
[ "$(cat /run/tc-test/state)" = serving ] || { printf 000; exit 7; }
printf 200
SHIM

cat >/usr/local/sbin/journalctl <<SHIM
#!/bin/sh
# tc-test-shim: the updater's journal is /run/tc-test/journal
case "\$*" in
*uosserver-updater*) cat $T/journal ;;
*uosserver*) echo "-- No entries --" ;;
*) exec $real_journalctl "\$@" ;;
esac
SHIM

printf '#!/bin/sh\n# tc-test-shim\nexit 0\n' >/usr/local/sbin/needrestart
printf '#!/bin/sh\n# tc-test-shim\n[ "$1" = version ] && echo 6.0.24\n' >/usr/local/bin/uosserver
chmod 755 /usr/local/sbin/systemctl /usr/local/sbin/podman /usr/local/sbin/curl /usr/local/sbin/journalctl /usr/local/sbin/needrestart /usr/local/bin/uosserver
# Older than the container, so the CLI is not itself a mark of an update.
touch -d '10 days ago' /usr/local/bin/uosserver

id uosserver >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin uosserver
mkdir -p /etc/needrestart/conf.d
# shellcheck disable=SC2016  # Perl, written as it is: $nrconf must not expand
printf '# tc-test\n$nrconf{override_rc}{qr(^uosserver)} = 0;\n' >/etc/needrestart/conf.d/tc-test-uosserver.conf
rm -rf /var/lib/tc-unifi-os-server /tmp/next-uos-installer /tmp/tc-test-installer
touch /var/lib/dpkg/lock-frontend
echo serving >$T/state
echo "$(( $(date +%s) - 86400 ))" >$T/created
: >$T/calls; : >$T/journal; : >$T/socket.log; echo ack >$T/mode

listener="$PWD/Scripts/unifi-os-server-restart-or-finish-interrupted-update-lin/tests/listener.py"
cp "$listener" $T/listener.py
setsid python3 $T/listener.py >/dev/null 2>&1 </dev/null &
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -S /run/uosserver-updater.sock ] && break; sleep 0.5; done
[ -S /run/uosserver-updater.sock ] || { echo "the listener did not start"; exit 1; }
echo "stand-ins ready: $(grep -l tc-test-shim /usr/local/sbin/* | xargs -n1 basename | sort | tr '\n' ' ')"
