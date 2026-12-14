#!/bin/bash
# UniFi OS Server - Restart or Finish Interrupted Update [Lin]
#
# Datto RMM script component. Runs as root. The heal for the monitor
# "UniFi OS Server - Service Down or Update Unfinished [Lin]": it looks at the
# same things (is uosserver.service active; is the container uosserver running
# and healthy, asked as the uosserver user; does
# https://127.0.0.1:<usrPingPort>/api/ping answer below HTTP 500; are there
# marks of an interrupted update) and then does at most one of two things:
#
#   Fix 1  not serving, no mark of an update: systemctl start uosserver.service
#   Fix 2  not serving, an update looks unfinished: asks UniFi's own updater
#          to run the installer it was given again, by writing
#          update:/tmp/next-uos-installer to /run/uosserver-updater.sock
#
# and waits up to usrWaitMinutes for the server to serve again. Anything else
# is handed to a person: "Not healed: a technician needs to log in."
#
# It never runs the installer itself or passes it arguments, never removes a
# container, an image or a volume, never restarts or reboots anything, and
# sends the socket no other command. Fix 2 makes the updater run, as root,
# whatever is at /tmp/next-uos-installer; the README's security section says
# what limits that.
#
# Writes: /var/lib/tc-unifi-os-server/heal.lock (so two runs never overlap)
# and /var/lib/tc-unifi-os-server/heal-update-sent (when Fix 2 was last sent,
# for the cooldown).
#
# The first line of output is the summary, the last is STATUS=<keyword>:
#   0  SERVING          serving; nothing done
#   0  NOT_INSTALLED    no uosserver.service on this host; nothing done
#   0  DISABLED         the service is disabled and not running; not started
#   0  RESTARTED        Fix 1 worked
#   0  UPDATE_FINISHED  Fix 2 worked
#   1  NOT_HEALED       neither fix worked or was allowed
#   1  TRY_LATER        an apt or dpkg run is in progress; nothing done
#   1  LOCKED           another heal is running; nothing done
#   1  REFUSED          an input variable is invalid, or a tool is missing
#
# https://github.com/TechCollective/DattoRMM_Components/tree/main/Scripts/unifi-os-server-restart-or-finish-interrupted-update-lin

set -u

# The summary goes first and is only known at the end, so details are kept
# and printed after it. A run that ends any other way (Datto's timeout, an
# unset variable) leaves through the EXIT trap, which prints what it has.
LOG=""
DONE=0
SENT=0
say() { LOG="${LOG}${1}"$'\n'; }
finish() {  # exit code, STATUS keyword, summary
    DONE=1
    printf '%s\n' "$3"
    [ -z "$LOG" ] || printf '\n%s' "$LOG"
    echo "STATUS=$2"
    exit "$1"
}
on_exit() {
    local rc=$?
    [ "$DONE" -eq 0 ] || return
    echo "Not healed: a technician needs to log in. The script stopped before it finished (exit ${rc})."
    [ "$SENT" -eq 0 ] || echo "The update had been handed to the UniFi updater, which carries on without this script: check the server before doing anything else."
    [ -z "$LOG" ] || printf '\n%s' "$LOG"
    echo "STATUS=NOT_HEALED"
    exit 1
}
trap on_exit EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

# The usual system directories are appended (never prepended, so what the
# agent's PATH finds first still wins).
PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

UNIT=uosserver.service
UPDATER=uosserver-updater.service
CONTAINER=uosserver
RUN_AS=uosserver
CLI=/usr/local/bin/uosserver
INSTALLER=/tmp/next-uos-installer
SOCK=/run/uosserver-updater.sock
# A real installer is hundreds of megabytes; anything under this is not one.
INSTALLER_MIN_BYTES=1048576
SYSTEMCTL_TIMEOUT=10
PODMAN_TIMEOUT=15
PROBE_TIMEOUT=5
ACK_WAIT=30
STATE_DIR=/var/lib/tc-unifi-os-server
STATE_NAME=heal-update-sent

refuse() { finish 1 REFUSED "Refused, nothing was changed: $1"; }

for tool in date timeout stat mktemp id flock head od tr grep; do
    command -v "$tool" >/dev/null 2>&1 || refuse "required tool '$tool' is not present on this host"
done

# --------------------------------------------------------------------------
# Input variables - a bad value is refused, never replaced by a default
# --------------------------------------------------------------------------

NUM=0
num_in() {  # variable name, its value, lowest, highest: sets NUM, or refuses
    local v="${2//[[:space:]]/}"
    case "$v" in
        ''|*[!0-9]*|??????*) refuse "$1 must be a whole number from $3 to $4, got '$2'" ;;
    esac
    NUM="$((10#$v))"
    [ "$NUM" -ge "$3" ] && [ "$NUM" -le "$4" ] || refuse "$1 must be a whole number from $3 to $4, got '$2'"
}
num_in usrWaitMinutes "${usrWaitMinutes:-20}" 2 60;     WAIT_MIN="$NUM"
num_in usrCooldownHours "${usrCooldownHours:-6}" 0 48;  COOLDOWN_H="$NUM"
num_in usrPingPort "${usrPingPort:-11443}" 1 65535;     PING_PORT="$NUM"
ALLOW="${usrAllowFinishUpdate:-yes}"
ALLOW="${ALLOW//[[:space:]]/}"; ALLOW="${ALLOW,,}"
case "$ALLOW" in
    yes|no) ;;
    *) refuse "usrAllowFinishUpdate must be yes or no, got '${usrAllowFinishUpdate:-}'" ;;
esac

START="$(date +%s)"
case "$START" in ''|*[!0-9]*) refuse "date +%s does not give the time in seconds" ;; esac

span() {  # seconds: prints them as "45 s", "40 min", "3 h 5 min" or "2 d 4 h"
    local s="$1"
    [ "$s" -ge 0 ] || s=0
    if [ "$s" -lt 120 ]; then printf '%s s' "$s"
    elif [ "$s" -lt 3600 ]; then printf '%s min' "$((s / 60))"
    elif [ "$s" -lt 172800 ]; then printf '%s h %s min' "$((s / 3600))" "$((s % 3600 / 60))"
    else printf '%s d %s h' "$((s / 86400))" "$((s % 86400 / 3600))"
    fi
}
join() {  # prints its arguments with "; " between them
    local out
    out="$(printf '; %s' "$@")"
    printf '%s' "${out#; }"
}

# --------------------------------------------------------------------------
# The same questions the monitor asks (copied from it, so the two agree)
# --------------------------------------------------------------------------

# Prints a unit's properties, one KEY=value a line, times as @seconds-since-1970.
# --timestamp=unix needs systemd 247; an older systemctl is asked again without.
unit_show() {  # unit
    local out rc
    set -- "$1" -p LoadState -p ActiveState -p UnitFileState -p MainPID -p ActiveEnterTimestamp -p ActiveExitTimestamp -p InactiveEnterTimestamp
    out="$(timeout -k 2 "$SYSTEMCTL_TIMEOUT" systemctl show --timestamp=unix "$@" 2>/dev/null)"; rc=$?
    case "$rc" in
        0|124|137) ;;
        *) out="$(timeout -k 2 "$SYSTEMCTL_TIMEOUT" systemctl show "$@" 2>/dev/null)"; rc=$? ;;
    esac
    printf '%s\n' "$out"
    return "$rc"
}
prop() {  # the output of unit_show, key: prints the value
    local line
    while IFS= read -r line; do
        case "$line" in "$2="*) printf '%s' "${line#*=}"; return 0 ;; esac
    done <<<"$1"
}
epoch_of() {  # an @seconds value: prints the seconds, or nothing when it is not one
    [[ "$1" =~ ^@([0-9]{1,12})$ ]] && printf '%s' "${BASH_REMATCH[1]}"
}

# podman as the container's owner, from a directory that user can enter
# (from root's own, podman prints "cannot chdir" and answers nothing).
pm() { ( cd / && timeout -k 5 "$PODMAN_TIMEOUT" runuser -u "$RUN_AS" -- env XDG_RUNTIME_DIR="/run/user/$RUN_UID" podman "$@" ) 2>/dev/null; }

URL="https://127.0.0.1:${PING_PORT}/api/ping"

# Sets FAILS (why it is not serving; empty when it is), CLUES (marks of an
# interrupted update), C_CREATED (when the container was created) and
# LOOK_ERR (set when systemctl or podman could not be asked) and UNIT_ACTIVE.
look() {
    local now svc active rc c_id facts c_status c_health code f m newer list upd upd_since down_since=""
    FAILS=(); CLUES=(); C_CREATED=""; LOOK_ERR=""; UNIT_ACTIVE=0
    now="$(date +%s)"

    svc="$(unit_show "$UNIT")" || LOOK_ERR="systemctl could not be asked about $UNIT"
    active="$(prop "$svc" ActiveState)"
    [ "$active" = active ] && UNIT_ACTIVE=1
    if [ "$active" != active ]; then
        down_since="$(epoch_of "$(prop "$svc" InactiveEnterTimestamp)")"
        [ -n "$down_since" ] || down_since="$(epoch_of "$(prop "$svc" ActiveExitTimestamp)")"
        if [ -n "$down_since" ]; then
            FAILS+=("$UNIT is ${active:-in an unknown state}, for $(span "$((now - down_since))")")
        else
            FAILS+=("$UNIT is ${active:-in an unknown state}")
        fi
    fi

    # ps exits 0 and prints nothing when there is no such container.
    c_id="$(pm ps -a --filter "name=^${CONTAINER}\$" --format '{{.ID}}')"; rc=$?
    if [ "$rc" -eq 0 ] && [ -n "$c_id" ]; then
        facts="$(pm inspect --type container --format '{{.State.Status}}|{{.State.Health.Status}}|{{.Created.Unix}}' "$CONTAINER")"; rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        LOOK_ERR="podman could not be asked about the container as the $RUN_AS user (exit $rc)"
        FAILS+=("$LOOK_ERR")
    elif [ -z "$c_id" ]; then
        FAILS+=("container $CONTAINER does not exist")
    else
        IFS='|' read -r c_status c_health C_CREATED _ <<<"$facts"
        [[ "${C_CREATED:-}" =~ ^[0-9]{1,12}$ ]] || C_CREATED=""
        if [ "${c_status:-}" != running ]; then
            FAILS+=("container $CONTAINER is ${c_status:-in an unknown state}")
        elif [ "${c_health:-}" != healthy ]; then
            FAILS+=("container $CONTAINER is running but its health is ${c_health:-not reported}")
        fi
    fi

    # -k: the server's certificate is its own, and the question is only whether it answers.
    code="$(timeout -k 2 "$((PROBE_TIMEOUT + 3))" curl -k -s -o /dev/null -w '%{http_code}' --max-time "$PROBE_TIMEOUT" "$URL" 2>/dev/null)"; rc=$?
    case "$code" in
        [1-4][0-9][0-9]) ;;
        5[0-9][0-9]) FAILS+=("$URL answered HTTP $code") ;;
        *) FAILS+=("$URL gave no answer (curl exit $rc)") ;;
    esac

    if [ -n "$C_CREATED" ]; then
        newer=()
        for f in "$CLI" /var/lib/uosserver/bin/* /etc/systemd/system/uosserver*.service; do
            [ -e "$f" ] || continue
            m="$(stat -c %Y -- "$f" 2>/dev/null)" || continue
            [ "$m" -gt "$C_CREATED" ] && newer+=("$f")
        done
        if [ "${#newer[@]}" -gt 0 ]; then
            list="$(printf ', %s' "${newer[@]:0:8}")"
            CLUES+=("${#newer[@]} host file(s) are newer than the container, which was created $(span "$((now - C_CREATED))") ago: ${list#, }")
        fi
    fi
    if [ -e "$INSTALLER" ] || [ -L "$INSTALLER" ]; then
        m="$(stat -c %Y -- "$INSTALLER" 2>/dev/null)" || m="$now"
        CLUES+=("$INSTALLER is present, $(span "$((now - m))") old")
    fi
    if [ -n "$down_since" ] && upd="$(unit_show "$UPDATER")"; then
        upd_since="$(epoch_of "$(prop "$upd" ActiveEnterTimestamp)")"
        if [ "$(prop "$upd" ActiveState)" = active ] && [ -n "$upd_since" ] && [ "$upd_since" -gt "$down_since" ]; then
            CLUES+=("$UPDATER became active $(span "$((now - upd_since))") ago, after $UNIT stopped: the updater was restarted during the outage")
        fi
    fi
}

# A reading of the text, not of Perl: true when a line that is not a comment,
# in a file needrestart reads, names uosserver without setting it to 1, or
# sets restart to list-only ('l').
NR_ON='=>?[[:space:]]*1[[:space:]]*[;,]?[[:space:]]*$'
NR_LIST_ONLY='^\$nrconf\{restart\}[[:space:]]*=[[:space:]]*.l.[[:space:]]*;'
nr_excluded() {
    local f line
    for f in /etc/needrestart/needrestart.conf /etc/needrestart/conf.d/*.conf; do
        [ -f "$f" ] && [ -r "$f" ] || continue
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line#"${line%%[![:space:]]*}"}"
            case "$line" in
                '#'*) ;;
                *uosserver*) [[ "$line" =~ $NR_ON ]] || return 0 ;;
                *) [[ "$line" =~ $NR_LIST_ONLY ]] && return 0 ;;
            esac
        done <"$f"
    done
    return 1
}

# --------------------------------------------------------------------------
# State - written as the monitor writes its own: a new root-only file in a
# root-only directory, read back, then renamed into place; never through a
# symlink.
# --------------------------------------------------------------------------

STATE_WHY=""
state_dir() {  # makes the directory root-only; sets STATE_WHY when it cannot
    local d="$STATE_DIR"
    STATE_WHY=""
    if [ -L "$d" ] || { [ -e "$d" ] && [ ! -d "$d" ]; }; then
        STATE_WHY="$d is not a directory"
    elif ! mkdir -p -- "$d" 2>/dev/null; then
        STATE_WHY="$d cannot be created"
    elif [ "$(stat -c %u -- "$d" 2>/dev/null)" != "0" ]; then
        STATE_WHY="$d is not owned by root"
    elif [ "$(stat -c '%u:%g:%a' -- "$d" 2>/dev/null)" != "0:0:700" ] \
         && ! { chown 0:0 -- "$d" && chmod 700 -- "$d"; } 2>/dev/null; then
        STATE_WHY="$d cannot be made root-only"
    else
        return 0
    fi
    return 1
}
state_write() {  # content
    local f="$STATE_DIR/$STATE_NAME" tmp=""
    state_dir || return 1
    if [ -L "$f" ] || { [ -e "$f" ] && [ ! -f "$f" ]; }; then
        STATE_WHY="$f is not a regular file"
    elif ! tmp="$(mktemp -- "$STATE_DIR/.$STATE_NAME.XXXXXX" 2>/dev/null)"; then
        tmp=""
        STATE_WHY="no file can be created in $STATE_DIR"
    elif ! { printf '%s' "$1" >"$tmp"; } 2>/dev/null || [ "$(cat -- "$tmp" 2>/dev/null; echo x)" != "${1}x" ] \
         || ! chmod 600 -- "$tmp" 2>/dev/null; then
        STATE_WHY="writing it failed"
    elif ! mv -fT -- "$tmp" "$f" 2>/dev/null; then
        STATE_WHY="the new file could not be renamed into place"
    else
        return 0
    fi
    [ -z "$tmp" ] || rm -f -- "$tmp"
    return 1
}
state_read() {  # prints the file only when it can be this component's own
    local d="$STATE_DIR" f="$STATE_DIR/$STATE_NAME"
    [ -d "$d" ] && [ ! -L "$d" ] && [ "$(stat -c %u -- "$d" 2>/dev/null)" = "0" ] \
        && [ -f "$f" ] && [ ! -L "$f" ] && [ "$(stat -c %u -- "$f" 2>/dev/null)" = "0" ] || return 0
    cat -- "$f" 2>/dev/null
    return 0
}

# --------------------------------------------------------------------------
# The hand-off
# --------------------------------------------------------------------------

TRIED=""
journal() {  # unit, since (seconds since 1970)
    say ""
    say "--- $1: the last 40 journal lines since $(date -d "@$2" '+%Y-%m-%d %H:%M:%S' 2>/dev/null) ---"
    if command -v journalctl >/dev/null 2>&1; then
        say "$(timeout -k 2 20 journalctl -u "$1" --since "@$2" --no-pager -n 40 2>&1)"
    else
        say "(journalctl is not present on this host)"
    fi
}
seen() {
    local f
    say "Seen:"
    if [ "${#FAILS[@]}" -eq 0 ]; then
        say "  - $UNIT is active, container $CONTAINER is running and healthy, $URL answers"
    fi
    for f in ${FAILS[@]+"${FAILS[@]}"}; do say "  - $f"; done
    if [ "${#CLUES[@]}" -gt 0 ]; then
        say "An update looks unfinished:"
        for f in "${CLUES[@]}"; do say "  - $f"; done
    else
        say "No mark of an unfinished update."
    fi
}
handoff() {  # why, in one sentence
    local since="$START"
    [ -n "$TRIED" ] || since="$((START - 1800))"
    say "Tried: ${TRIED:-neither fix}"
    seen
    journal "$UPDATER" "$since"
    journal "$UNIT" "$since"
    finish 1 NOT_HEALED "Not healed: a technician needs to log in. $1"
}

# --------------------------------------------------------------------------
# Is there anything to heal?
# --------------------------------------------------------------------------

if [ ! -d /run/systemd/system ] || ! command -v systemctl >/dev/null 2>&1; then
    finish 0 NOT_INSTALLED "UniFi OS Server is not installed on this host (the host does not run systemd); nothing to do."
fi
SVC="$(unit_show "$UNIT")" || refuse "systemctl could not be asked about $UNIT"
case "$(prop "$SVC" LoadState)/$(prop "$SVC" UnitFileState)/$(prop "$SVC" ActiveState)" in
    not-found/*) finish 0 NOT_INSTALLED "UniFi OS Server is not installed on this host; nothing to do." ;;
    */active) ;;
    masked/*|*/masked/*|*/disabled/*)
        finish 0 DISABLED "UniFi OS Server is installed but $UNIT is disabled or masked and not running: turned off on purpose, so it was not started." ;;
esac

[ "$(id -u)" = 0 ] || refuse "this component is not running as root"
for tool in runuser podman curl; do
    command -v "$tool" >/dev/null 2>&1 || refuse "required tool '$tool' is not present on this host"
done
RUN_UID="$(id -u "$RUN_AS" 2>/dev/null)" || refuse "the user $RUN_AS does not exist, so its container cannot be asked about"

# One heal at a time. The lock is released when this script ends.
state_dir || refuse "the lock cannot be taken ($STATE_WHY)"
exec 9>"$STATE_DIR/heal.lock" || refuse "the lock file $STATE_DIR/heal.lock cannot be opened"
flock -n 9 || finish 1 LOCKED "Another heal is running on this host; this run changed nothing."

if command -v needrestart >/dev/null 2>&1 && ! nr_excluded; then
    say "WARNING: needrestart is installed and nothing under /etc/needrestart stops it restarting uosserver services."
    say "WARNING: an unattended library upgrade can then restart the updater in the middle of an update, which is how this server was left down. This component does not change that setting; the monitor's README has the one-file fix."
    say ""
fi

look
if [ "${#FAILS[@]}" -eq 0 ]; then
    finish 0 SERVING "UniFi OS Server is serving ($UNIT is active, container $CONTAINER is running and healthy, $URL answers); nothing to do."
fi
[ -z "$LOOK_ERR" ] || handoff "Neither fix was tried, because the state could not be read: $LOOK_ERR."

# Waits up to usrWaitMinutes for it to serve; with $1, also for a container
# created at or after that time.
wait_serving() {
    local deadline="$(( $(date +%s) + WAIT_MIN * 60 ))"
    while :; do
        look
        if [ "${#FAILS[@]}" -eq 0 ]; then
            [ -z "${1:-}" ] && return 0
            [ -n "$C_CREATED" ] && [ "$C_CREATED" -ge "$1" ] && return 0
        fi
        [ "$(date +%s)" -ge "$deadline" ] && return 1
        sleep 5
    done
}

# --------------------------------------------------------------------------
# Fix 1 - no mark of an update: start the service, the documented way
# --------------------------------------------------------------------------

if [ "${#CLUES[@]}" -eq 0 ]; then
    WAS="$(join "${FAILS[@]}")"
    WAS_ACTIVE="$UNIT_ACTIVE"
    TRIED="Fix 1, a plain start: systemctl start $UNIT"
    OUT="$(timeout -k 5 120 systemctl start "$UNIT" 2>&1)"; rc=$?
    case "$rc" in
        0|124|137) ;;
        *)  say "systemctl start $UNIT failed (exit $rc): ${OUT:0:400}"
            look
            handoff "systemctl start $UNIT failed." ;;
    esac
    if wait_serving; then
        say "Before: $WAS"
        # Starting an active unit does nothing, so that recovery is not this component's.
        if [ "$WAS_ACTIVE" -eq 1 ]; then
            say "$UNIT was already active, so systemctl start changed nothing: the server came back by itself while this waited."
            finish 0 SERVING "UniFi OS Server was not serving, with $UNIT already active; it is serving again after $(span "$(( $(date +%s) - START ))") without anything being changed."
        fi
        say "No mark of an unfinished update was found, so the service was started: systemctl start $UNIT"
        finish 0 RESTARTED "UniFi OS Server was not serving; $UNIT was started and it is serving again after $(span "$(( $(date +%s) - START ))")."
    fi
    handoff "$UNIT was started, but the server was still not serving after $WAIT_MIN minutes."
fi

# --------------------------------------------------------------------------
# Fix 2 - an update looks unfinished: ask UniFi's updater to run it again
# --------------------------------------------------------------------------

# Sets BUSY when a process is running the installer, or is a child of the
# updater service (the installer runs as one).
install_running() {
    local p k v main
    BUSY=""
    main="$(prop "$(unit_show "$UPDATER")" MainPID)"
    [[ "$main" =~ ^[0-9]+$ ]] && [ "$main" -gt 1 ] || main=""
    for p in /proc/[0-9]*; do
        if [ "$p/exe" -ef "$INSTALLER" ]; then
            BUSY="process ${p#/proc/} is running $INSTALLER"; return 0
        fi
        [ -n "$main" ] || continue
        { while read -r k v _; do
            [ "$k" = PPid: ] || continue
            [ "$v" = "$main" ] && { BUSY="the updater (process $main) has a child process, ${p#/proc/}"; return 0; }
            break
        done <"$p/status"; } 2>/dev/null
    done
    return 1
}
# Sets BUSY when apt or dpkg is at work: a process holds a dpkg lock file
# open, or is apt, apt-get, dpkg or unattended-upgrade.
apt_running() {
    local p fd n a
    BUSY=""
    for p in /proc/[0-9]*; do
        a=()
        { mapfile -d '' -t a <"$p/cmdline"; } 2>/dev/null
        n="${a[0]:-}"; n="${n##*/}"
        # A script shows as its interpreter; its own name is the next word.
        case "$n" in python*|sh|bash|dash|perl) n="${a[1]:-}"; n="${n##*/}" ;; esac
        case "$n" in
            apt|apt-get|dpkg|unattended-upgrade|unattended-upgrades) BUSY="$n is running (process ${p#/proc/})"; return 0 ;;
        esac
        for fd in "$p"/fd/*; do
            if [ "$fd" -ef /var/lib/dpkg/lock-frontend ] || [ "$fd" -ef /var/lib/dpkg/lock ]; then
                BUSY="process ${p#/proc/} holds a dpkg lock file open"; return 0
            fi
        done
    done
    return 1
}
# Sets WHY when the installer is not a file this may ask the updater to run.
installer_ok() {
    local uid mode size
    WHY=""
    if [ -L "$INSTALLER" ]; then WHY="$INSTALLER is a symbolic link"
    elif [ ! -e "$INSTALLER" ]; then WHY="$INSTALLER is not there, so there is no installer to run again"
    elif [ ! -f "$INSTALLER" ]; then WHY="$INSTALLER is not a regular file"
    elif ! read -r uid mode size < <(stat -c '%u %a %s' -- "$INSTALLER" 2>/dev/null) || [ -z "${size:-}" ]; then
        WHY="$INSTALLER cannot be read"
    elif [ "$uid" != 0 ] && [ "$uid" != "$RUN_UID" ]; then WHY="$INSTALLER is owned by user id $uid, not by $RUN_AS or root"
    elif (( 8#$mode & 8#022 )); then WHY="$INSTALLER can be written by its group or by anyone (mode $mode)"
    elif [ "$(head -c 4 -- "$INSTALLER" 2>/dev/null | od -An -tx1 | tr -d ' \n')" != 7f454c46 ]; then WHY="$INSTALLER is not an ELF program"
    elif [ "$size" -lt "$INSTALLER_MIN_BYTES" ]; then WHY="$INSTALLER is only $size bytes, too small to be an installer"
    fi
    [ -z "$WHY" ]
}
# Writes its argument to the updater's socket and closes. The socket's kind
# and whether it answers are not known, so both kinds are tried and an answer
# is waited for only briefly.
send() {
    if command -v python3 >/dev/null 2>&1; then
        printf '%s' "$1" | timeout -k 2 20 python3 -c '
import errno, socket, sys
data = sys.stdin.buffer.read()
for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
    s = socket.socket(socket.AF_UNIX, kind)
    s.settimeout(5)
    try:
        s.connect(sys.argv[1])
    except OSError as e:
        s.close()
        if kind == socket.SOCK_STREAM and e.errno == errno.EPROTOTYPE:
            continue
        raise
    s.sendall(data)
    if kind == socket.SOCK_STREAM:
        s.shutdown(socket.SHUT_WR)
        try:
            s.recv(4096)
        except OSError:
            pass
    s.close()
    break
' "$SOCK" 2>&1
    else
        printf '%s' "$1" | timeout -k 2 20 socat -t 2 - "UNIX-CLIENT:$SOCK" 2>&1
    fi
}
acked() {  # true once the updater's journal shows it took the message
    local end="$(( $(date +%s) + ACK_WAIT ))"
    until timeout -k 2 15 journalctl -u "$UPDATER" --since "@$T0" --no-pager -o cat 2>/dev/null \
            | grep -qF "Socket incoming: \"update:$INSTALLER"; do
        [ "$(date +%s)" -ge "$end" ] && return 1
        sleep 2
    done
}

MSG="update:$INSTALLER"
no_fix2() { handoff "An update looks unfinished, so the service was not simply started, and the update was not run again: $1."; }

[ "$ALLOW" = yes ] || no_fix2 "usrAllowFinishUpdate is No"
LAST="$(state_read)"; LAST="${LAST//[[:space:]]/}"
if [ "$COOLDOWN_H" -gt 0 ] && [[ "$LAST" =~ ^[0-9]{1,12}$ ]]; then
    AGO="$((START - LAST))"
    if [ "$AGO" -ge 0 ] && [ "$AGO" -lt "$((COOLDOWN_H * 3600))" ]; then
        no_fix2 "this component already asked the updater to run it $(span "$AGO") ago, inside the cooldown of $COOLDOWN_H hours, and the server is still down"
    fi
fi
installer_ok || no_fix2 "$WHY"
install_running && no_fix2 "an install may be running now ($BUSY); leave it to finish"
if apt_running; then
    say "An update looks unfinished:"
    for f in "${CLUES[@]}"; do say "  - $f"; done
    finish 1 TRY_LATER "Not healed yet: an update looks unfinished, but an apt or dpkg run is in progress ($BUSY), and running the update beside one is what broke it. Nothing was changed; try again later."
fi
command -v journalctl >/dev/null 2>&1 || no_fix2 "journalctl is not present, so the updater could not be seen to take the request"
command -v python3 >/dev/null 2>&1 || command -v socat >/dev/null 2>&1 || no_fix2 "neither python3 nor socat is present to write to the updater's socket"

if [ "$(prop "$(unit_show "$UPDATER")" ActiveState)" != active ]; then
    TRIED="systemctl start $UPDATER (it was not active)"
    OUT="$(timeout -k 5 60 systemctl start "$UPDATER" 2>&1)" || say "systemctl start $UPDATER: exit $?: ${OUT:0:400}"
    END="$(( $(date +%s) + 30 ))"
    until [ -S "$SOCK" ] || [ "$(date +%s)" -ge "$END" ]; do sleep 2; done
fi
[ -S "$SOCK" ] || no_fix2 "the updater's socket $SOCK is not there"

# The cooldown is a safety rail: without a record of this send there is none.
T0="$(date +%s)"
state_write "$T0"$'\n' || no_fix2 "the time of the request could not be recorded ($STATE_WHY), so the cooldown could not hold"
TRIED="Fix 2: wrote $MSG to $SOCK, so UniFi's updater runs its installer again"
SENT=1
OUT="$(send "$MSG")" || say "Writing to $SOCK: exit $?: ${OUT:0:400}"
if ! acked; then
    # Sent again only when nothing shows the first was taken: two installers at once would be worse.
    look
    install_running && handoff "The updater's journal did not show the request, but an install seems to be running ($BUSY). It was not sent again; watch it."
    say "The updater's journal did not show the request within $ACK_WAIT seconds; sent once more, with a newline."
    # T0 stays the first send: if that one was taken late, its container still counts.
    OUT="$(send "$MSG"$'\n')" || say "Writing to $SOCK: exit $?: ${OUT:0:400}"
    if ! acked; then
        look
        handoff "The updater did not acknowledge the request to run the update again, with or without a newline."
    fi
fi

if wait_serving "$T0"; then
    VER="$(timeout -k 2 10 "$CLI" version 2>/dev/null | head -n 1)"
    say "The updater took the request (its journal shows it) and the container was created again after it."
    journal "$UPDATER" "$T0"
    finish 0 UPDATE_FINISHED "The interrupted update was finished through the UniFi updater: UniFi OS Server is serving again on a new container, version ${VER:-not reported}, after $(span "$(( $(date +%s) - T0 ))")."
fi
if [ "${#FAILS[@]}" -eq 0 ]; then
    handoff "The updater took the request and the server is serving, but its container was not created again within $WAIT_MIN minutes, so the update cannot be said to have finished."
fi
handoff "The updater took the request, but the server was still not serving after $WAIT_MIN minutes. The installer runs under the updater, not this script, and may still be working: check before doing anything else."
