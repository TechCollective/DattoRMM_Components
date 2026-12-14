#!/bin/bash
# Stand-ins for a UniFi OS Server host, which no CI runner has: fake systemctl,
# podman, curl and needrestart first on the root PATH (/usr/local/sbin), a
# real uosserver user (so the monitor's own runuser is what runs podman), and
# a needrestart conf.d file that excludes uosserver. They read the run's
# variables:
#   tcTestUnit       active (default) | inactive | disabled | absent | hang
#   tcTestSystemd    old: systemctl refuses --timestamp, as before systemd 247
#   tcTestUpdater    restarted: uosserver-updater.service became active a
#                    minute ago; otherwise ten days ago
#   tcTestContainer  healthy (default) | unhealthy | exited | missing | hang
#   tcTestPing       the HTTP code curl reports (default 200), or refused
#   tcTestPort       the port that answers (default 11443)
set -e
for t in systemctl podman curl needrestart; do
	if [ -e "/usr/local/sbin/$t" ] && ! grep -q tc-test-shim "/usr/local/sbin/$t"; then
		echo "/usr/local/sbin/$t is there and is not a test shim"; exit 1
	fi
done
mkdir -p /usr/local/sbin /run/systemd/system
real_systemctl=$(PATH=/usr/sbin:/usr/bin:/sbin:/bin command -v systemctl || echo /bin/false)

cat >/usr/local/sbin/systemctl <<SHIM
#!/bin/sh
# tc-test-shim: answers "show" for the two uosserver units; the real systemctl answers the rest
case "\$*" in *uosserver*) ;; *) exec $real_systemctl "\$@" ;; esac
[ "\${tcTestUnit:-}" = hang ] && exec sleep 600
# Without --timestamp=unix the times are dates, as the real one prints them.
case "\$*" in *--timestamp=unix*) ;; *) tcTestSystemd='' "\$0" --timestamp=unix "\$@" | sed 's/=@[0-9]*\$/=Mon 2026-01-05 10:00:00 UTC/'; exit ;; esac
case "\${tcTestSystemd:-}/\$*" in old/*--timestamp*) echo "systemctl: unrecognized option '--timestamp=unix'" >&2; exit 1 ;; esac
now=\$(date +%s)
case "\$*" in
*uosserver-updater.service*)
	since=\$((now - 864000)); [ "\${tcTestUpdater:-}" = restarted ] && since=\$((now - 60))
	printf 'LoadState=loaded\nActiveState=active\nUnitFileState=enabled\nActiveEnterTimestamp=@%s\nInactiveEnterTimestamp=\n' "\$since" ;;
*)
	case "\${tcTestUnit:-active}" in
	absent)   printf 'LoadState=not-found\nActiveState=inactive\nUnitFileState=\nActiveEnterTimestamp=\nInactiveEnterTimestamp=\n' ;;
	inactive) printf 'LoadState=loaded\nActiveState=inactive\nUnitFileState=enabled\nActiveEnterTimestamp=@%s\nActiveExitTimestamp=@%s\nInactiveEnterTimestamp=@%s\n' "\$((now - 90000))" "\$((now - 7500))" "\$((now - 7500))" ;;
	disabled) printf 'LoadState=loaded\nActiveState=inactive\nUnitFileState=disabled\nActiveEnterTimestamp=\nInactiveEnterTimestamp=\n' ;;
	*)        printf 'LoadState=loaded\nActiveState=active\nUnitFileState=enabled\nActiveEnterTimestamp=@%s\nInactiveEnterTimestamp=\n' "\$((now - 90000))" ;;
	esac ;;
esac
SHIM

cat >/usr/local/sbin/podman <<'SHIM'
#!/bin/sh
# tc-test-shim: one container, uosserver, created a day ago. Refuses, as the
# real one in effect does, unless asked as the uosserver user from a
# directory that user can enter, with XDG_RUNTIME_DIR set.
[ "$(id -un)" = uosserver ] || { echo "Error: asked as $(id -un), not uosserver" >&2; exit 125; }
[ "${XDG_RUNTIME_DIR:-}" = "/run/user/$(id -u)" ] || { echo "Error: XDG_RUNTIME_DIR is '${XDG_RUNTIME_DIR:-}'" >&2; exit 125; }
[ "$(pwd)" = / ] || { echo "Error: cannot chdir to $(pwd)" >&2; exit 125; }
c="${tcTestContainer:-healthy}"
[ "$c" = hang ] && exec sleep 600
[ "$c" = missing ] && { [ "$1" = ps ] && exit 0; echo 'Error: no such container uosserver' >&2; exit 125; }
case "$1" in
ps)      echo 0123456789ab ;;
inspect) created=$(( $(date +%s) - 86400 ))
	case "$c" in
	exited)    echo "exited|unhealthy|$created" ;;
	unhealthy) echo "running|unhealthy|$created" ;;
	*)         echo "running|healthy|$created" ;;
	esac ;;
*)       echo "Error: the shim does not know podman $*" >&2; exit 125 ;;
esac
SHIM

cat >/usr/local/sbin/curl <<'SHIM'
#!/bin/sh
# tc-test-shim: prints the HTTP code, as -w '%{http_code}' does. Only
# https://127.0.0.1:<tcTestPort>/api/ping answers.
case "$*" in
*"https://127.0.0.1:${tcTestPort:-11443}/api/ping"*) ;;
*) printf 000; exit 7 ;;
esac
[ "${tcTestPing:-200}" = refused ] && { printf 000; exit 7; }
printf '%s' "${tcTestPing:-200}"
SHIM

printf '#!/bin/sh\n# tc-test-shim\nexit 0\n' >/usr/local/sbin/needrestart
chmod 755 /usr/local/sbin/systemctl /usr/local/sbin/podman /usr/local/sbin/curl /usr/local/sbin/needrestart

id uosserver >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin uosserver
mkdir -p /etc/needrestart/conf.d
# shellcheck disable=SC2016  # Perl, written as it is: $nrconf must not expand
printf '# tc-test\n$nrconf{override_rc}{qr(^uosserver)} = 0;\n' >/etc/needrestart/conf.d/tc-test-uosserver.conf
rm -rf /var/lib/tc-unifi-os-server /tmp/next-uos-installer /usr/local/bin/uosserver /etc/systemd/system/uosserver-tc-test.service
echo "stand-ins ready: $(grep -l tc-test-shim /usr/local/sbin/* | xargs -n1 basename | sort | tr '\n' ' ')"
