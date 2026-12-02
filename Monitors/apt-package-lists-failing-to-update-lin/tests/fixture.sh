#!/bin/bash
# Fixtures for the test, one per argument:
#   setup              move the runner's APT sources aside, and leave one source:
#                      a local file: repository, so no run depends on a mirror.
#                      Shims for timeout and dpkg-query go first on the root PATH.
#   healthy            back to that one source, and no lock held
#   malformed-list     healthy, plus a .list line with no component (and a login whose password holds @ and /)
#   malformed-sources  healthy, plus a deb822 file whose 2nd stanza has no Components
#   unreachable        healthy, plus a repository on a reserved .invalid host
#   lock SECONDS       healthy, plus a process holding the package list lock
#   restore            undo setup: the runner's own sources back, shims removed
# The shims read the run's input variables:
#   tcTestTimeout=1     timeout reports the command timed out (124), running nothing
#   tcTestAptVersion=V  dpkg-query reports apt version V
# Everything it writes is under /var/tmp/tc-apt, /etc/apt and /usr/local/sbin.
set -u
D=/var/tmp/tc-apt
L=/etc/apt/sources.list.d

baseline() {
	[ -f "$D/holder.pid" ] && kill "$(cat "$D/holder.pid")" 2>/dev/null
	rm -f "$D/holder.pid" "$L"/tc-test-bad.list "$L"/tc-test-bad.sources
	echo "deb [trusted=yes] file:$D/repo ./" > "$L/tc-test.list"
}

case "${1:-}" in
setup)
	[ -e "$D" ] && { echo "$D exists: a run was not restored"; exit 1; }
	for t in timeout dpkg-query; do
		[ "$(command -v $t)" = "/usr/bin/$t" ] || { echo "$t is not /usr/bin/$t"; exit 1; }
	done
	mkdir -p "$D/repo" "$D/saved/sources.list.d" || exit 1
	[ -f /etc/apt/sources.list ] && mv /etc/apt/sources.list "$D/saved/"
	find "$L" -mindepth 1 -maxdepth 1 -exec mv {} "$D/saved/sources.list.d/" \;
	printf '%s\n' 'Package: tc-test' 'Version: 1.0' 'Architecture: all' 'Maintainer: Test <test@example.com>' \
		'Filename: ./tc-test_1.0_all.deb' 'Size: 0' 'Description: stands in for a package' > "$D/repo/Packages"
	cat > /usr/local/sbin/timeout <<'SHIM'
#!/bin/sh
# tc-test-shim
[ "${tcTestTimeout:-}" = 1 ] && exit 124
exec /usr/bin/timeout "$@"
SHIM
	cat > /usr/local/sbin/dpkg-query <<'SHIM'
#!/bin/sh
# tc-test-shim
[ -n "${tcTestAptVersion:-}" ] && [ "$*" = '-W -f=${Version} apt' ] && { printf '%s' "$tcTestAptVersion"; exit 0; }
exec /usr/bin/dpkg-query "$@"
SHIM
	chmod 755 /usr/local/sbin/timeout /usr/local/sbin/dpkg-query
	baseline
	echo "fixtures ready: $(find /etc/apt/sources.list /etc/apt/sources.list.d -type f 2>/dev/null | tr '\n' ' ')" ;;
healthy)
	baseline; echo "sources: tc-test.list only" ;;
malformed-list)
	baseline
	echo 'deb http://user:p@s/w@repo.example.com/ubuntu jammy-updates' > "$L/tc-test-bad.list"
	echo "added a .list line with no component" ;;
malformed-sources)
	baseline
	printf '%s\n' 'Types: deb' "URIs: file:$D/repo2" 'Suites: ./' 'Trusted: yes' '' \
		'Types: deb' 'URIs: http://repo.example.com/ubuntu' 'Suites: stable' > "$L/tc-test-bad.sources"
	echo "added a deb822 file whose second stanza has no Components" ;;
unreachable)
	baseline
	echo 'deb [trusted=yes] http://repo.invalid/ubuntu stable main' > "$L/tc-test-bad.list"
	echo "added a repository on repo.invalid" ;;
lock)
	baseline
	# APT locks with fcntl, so flock(1) would not block it.
	nohup python3 -c 'import fcntl, sys, time
f = open("/var/lib/apt/lists/lock", "w"); fcntl.lockf(f, fcntl.LOCK_EX)
open(sys.argv[1], "w").write("held"); time.sleep(int(sys.argv[2]))' "$D/held" "${2:-120}" >/dev/null 2>&1 &
	echo $! > "$D/holder.pid"
	for _ in $(seq 20); do [ -f "$D/held" ] && break; sleep 0.5; done
	[ -f "$D/held" ] || { echo "the lock was not taken"; exit 1; }
	rm -f "$D/held"
	echo "package list lock held for ${2:-120}s" ;;
restore)
	[ -d "$D/saved" ] || { echo "nothing to restore"; exit 1; }
	baseline; rm -f "$L/tc-test.list"
	[ -f "$D/saved/sources.list" ] && mv "$D/saved/sources.list" /etc/apt/sources.list
	find "$D/saved/sources.list.d" -mindepth 1 -maxdepth 1 -exec mv {} "$L/" \;
	rm -f /usr/local/sbin/timeout /usr/local/sbin/dpkg-query
	rm -rf "$D"
	echo "sources restored; shims left: $(grep -l tc-test-shim /usr/local/sbin/* 2>/dev/null | wc -l); test sources left: $(find "$L" -name 'tc-test*' | wc -l)" ;;
*)
	echo "unknown fixture: ${1:-}"; exit 1 ;;
esac
