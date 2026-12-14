#!/bin/bash
# UniFi OS Server - Service Down or Update Unfinished [Lin]
#
# Datto RMM custom monitor. Runs as root. UniFi OS Server for Linux is a
# rootless podman container, uosserver, owned by the uosserver user and
# started by uosserver.service. This asks, in order: is the service active;
# is the container running and healthy (asked as the uosserver user, never as
# root, whose podman cannot see a rootless store); does
# https://127.0.0.1:<usrPingPort>/api/ping answer below HTTP 500. When any of
# those fails it also looks for the marks an interrupted update leaves, and
# says so: a restart is then the wrong fix.
#
# Changes on the host: one file, its own state,
# /var/lib/tc-unifi-os-server/failures (the directory is created root-only
# when missing), and only on a host that has UniFi OS Server. It never starts,
# stops or restarts a service or a container, and never runs the updater or
# an installer. Its one network call goes to this host's own loopback address.
#
# Result: exit 0 healthy, exit 1 alert; one result block on every way out.
#   1  not serving on usrConsecutive runs in a row; needrestart able to
#      restart uosserver services with usrNeedrestartAction alert; podman or
#      systemctl not answering in time; an invalid input variable or a missing
#      tool; the script stopped unexpectedly
#   0  everything else (not installed, the service disabled, serving, not
#      serving for fewer runs than usrConsecutive), with what was found named
#      in the status
#
# Every check, input variable and exit, and what to do about an unfinished
# update:
# https://github.com/TechCollective/DattoRMM_Components/tree/main/Monitors/unifi-os-server-service-down-or-update-unfinished-lin

set -u

# The result, as the Docker monitors print it (their "tc-docker result" block,
# copied: this is not a tc-docker component, so it is not a marked copy).
# <-Start Result->, one STATUS= line, <-End Result->, on every way out; with an
# exit code that is not 0, and only then, the lines diag collected follow as
# the diagnostic block. The status is made one line and cut at STATUS_MAX
# characters. A run that ends any other way (an unset variable under set -u, a
# signal) leaves through the EXIT trap, which prints the result itself and
# makes the exit non-zero.
STATUS_MAX=900
EMITTED=0
DIAG=""
diag() { DIAG="${DIAG}${1}"$'\n'; }
emit() {  # exit code, status
    local msg="$2"
    trap '' HUP INT TERM
    msg="${msg//$'\r'/ }"; msg="${msg//$'\n'/ }"; msg="${msg//$'\t'/ }"
    while [ "$msg" != "${msg//  / }" ]; do msg="${msg//  / }"; done
    msg="${msg# }"; msg="${msg% }"
    [ -n "$msg" ] || msg="Check produced no status text"
    [ "${#msg}" -gt "$STATUS_MAX" ] && msg="${msg:0:$((STATUS_MAX - 3))}..."
    printf '<-Start Result->\nSTATUS=%s\n<-End Result->\n' "$msg"
    EMITTED=1
    if [ "$1" -ne 0 ] && [ -n "$DIAG" ]; then
        printf '<-Start Diagnostic->\n%s<-End Diagnostic->\n' "$DIAG"
    fi
    exit "$1"
}
on_exit() {
    local rc=$?
    trap '' HUP INT TERM
    if [ "$EMITTED" -eq 0 ]; then
        printf '<-Start Result->\nSTATUS=Check could not run: the monitor stopped unexpectedly (exit %s)\n<-End Result->\n' "$rc"
        exit 1
    fi
}
trap on_exit EXIT

# The usual system directories are appended (never prepended, so what the
# agent's PATH finds first still wins).
PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

README="https://github.com/TechCollective/DattoRMM_Components/tree/main/Monitors/unifi-os-server-service-down-or-update-unfinished-lin"
UNIT=uosserver.service
UPDATER=uosserver-updater.service
CONTAINER=uosserver
RUN_AS=uosserver
# Seconds one systemctl call and one podman call may take. With two of each
# (four systemctl calls on a systemd older than 247) and a ping of at most
# usrProbeTimeout + 3 (13) seconds, and the seconds timeout -k allows a command
# that ignores TERM, the slowest run ends inside 105 seconds.
SYSTEMCTL_TIMEOUT=10
PODMAN_TIMEOUT=15
# A saved failure count older than this is not continued: runs with hours
# between them are not consecutive.
BASELINE_MAX_AGE=21600
STATE_DIR=/var/lib/tc-unifi-os-server
STATE_NAME=failures

die_cannot_run() { emit 1 "Check could not run: $1"; }

# --------------------------------------------------------------------------
# Dependencies - checked first, so a missing tool is never misreported as a
# bad input variable. What only a UniFi OS Server host needs is checked once
# the host is known to be one.
# --------------------------------------------------------------------------

for tool in date timeout stat mktemp id; do
    command -v "$tool" >/dev/null 2>&1 || die_cannot_run "required tool '$tool' is not present on this host"
done
timeout -k 1 10 true >/dev/null 2>&1 \
    || die_cannot_run "this host's timeout command does not take -k (GNU coreutils timeout is needed)"

# --------------------------------------------------------------------------
# Input variables - a bad value is refused, never replaced by a default
# --------------------------------------------------------------------------

NUM=0
num_in() {  # variable name, its value, lowest, highest: sets NUM, or refuses
    local v="${2//[[:space:]]/}"
    case "$v" in
        ''|*[!0-9]*|??????*) die_cannot_run "$1 must be a whole number from $3 to $4, got '$2'" ;;
    esac
    NUM="$((10#$v))"
    [ "$NUM" -ge "$3" ] && [ "$NUM" -le "$4" ] || die_cannot_run "$1 must be a whole number from $3 to $4, got '$2'"
}
num_in usrConsecutive "${usrConsecutive:-2}" 1 10;    CONSECUTIVE="$NUM"
num_in usrPingPort "${usrPingPort:-11443}" 1 65535;   PING_PORT="$NUM"
num_in usrProbeTimeout "${usrProbeTimeout:-5}" 1 10;  PROBE_TIMEOUT="$NUM"
NR_ACTION="${usrNeedrestartAction:-warn}"
NR_ACTION="${NR_ACTION//[[:space:]]/}"; NR_ACTION="${NR_ACTION,,}"
case "$NR_ACTION" in
    warn|alert|ignore) ;;
    *) die_cannot_run "usrNeedrestartAction must be warn, alert or ignore, got '${usrNeedrestartAction:-}'" ;;
esac

NOW="$(date +%s)"
case "$NOW" in ''|*[!0-9]*) die_cannot_run "date +%s does not give the time in seconds" ;; esac

span() {  # seconds: prints them as "40 min", "3 h 5 min" or "2 d 4 h"
    local s="$1"
    [ "$s" -ge 0 ] || s=0
    if [ "$s" -lt 3600 ]; then printf '%s min' "$((s / 60))"
    elif [ "$s" -lt 172800 ]; then printf '%s h %s min' "$((s / 3600))" "$((s % 3600 / 60))"
    else printf '%s d %s h' "$((s / 86400))" "$((s % 86400 / 3600))"
    fi
}

# --------------------------------------------------------------------------
# 1. Is this a UniFi OS Server host? 2. Is its service active?
# --------------------------------------------------------------------------

if [ ! -d /run/systemd/system ] || ! command -v systemctl >/dev/null 2>&1; then
    emit 0 "UniFi OS Server is not installed on this host (the host does not run systemd); nothing to check"
fi

# Prints a unit's properties, one KEY=value a line, times as @seconds-since-1970.
# --timestamp=unix needs systemd 247 (Ubuntu 22.04). An older systemctl refuses
# it and is asked again without: the times then cannot be read and are left
# out, and a host that old still learns it has no UniFi OS Server.
unit_show() {  # unit
    local out rc
    set -- "$1" -p LoadState -p ActiveState -p UnitFileState -p ActiveEnterTimestamp -p ActiveExitTimestamp -p InactiveEnterTimestamp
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

SVC="$(unit_show "$UNIT")"; rc=$?
case "$rc" in
    0) ;;
    124|137) die_cannot_run "systemctl did not answer about $UNIT within $SYSTEMCTL_TIMEOUT seconds" ;;
    *) die_cannot_run "systemctl could not be asked about $UNIT (exit $rc)" ;;
esac
SVC_LOAD="$(prop "$SVC" LoadState)"
SVC_ACTIVE="$(prop "$SVC" ActiveState)"
SVC_ENABLED="$(prop "$SVC" UnitFileState)"
case "$SVC_LOAD" in
    not-found) emit 0 "UniFi OS Server is not installed on this host; nothing to check" ;;
    '') die_cannot_run "systemctl gave no LoadState for $UNIT" ;;
esac
# Turned off on purpose is not a failure. Disabled but running is checked.
if [ "$SVC_ACTIVE" != active ]; then
    case "$SVC_LOAD/$SVC_ENABLED" in
        masked/*|*/masked|*/disabled)
            [ "$SVC_LOAD" = masked ] && SVC_ENABLED=masked
            emit 0 "UniFi OS Server is installed but $UNIT is $SVC_ENABLED and not running; nothing to check" ;;
    esac
fi

# From here the host has UniFi OS Server, and not knowing is an alert.
[ "$(id -u)" = 0 ] || die_cannot_run "the monitor is not running as root"
for tool in runuser podman curl; do
    command -v "$tool" >/dev/null 2>&1 || die_cannot_run "required tool '$tool' is not present on this host"
done
RUN_UID="$(id -u "$RUN_AS" 2>/dev/null)" || die_cannot_run "the user $RUN_AS does not exist, so its container cannot be asked about"

FAILS=()
DOWN_SINCE=""
if [ "$SVC_ACTIVE" != active ]; then
    DOWN_SINCE="$(epoch_of "$(prop "$SVC" InactiveEnterTimestamp)")"
    [ -n "$DOWN_SINCE" ] || DOWN_SINCE="$(epoch_of "$(prop "$SVC" ActiveExitTimestamp)")"
    if [ -n "$DOWN_SINCE" ]; then
        FAILS+=("$UNIT is ${SVC_ACTIVE:-in an unknown state}, for $(span "$((NOW - DOWN_SINCE))")")
    else
        FAILS+=("$UNIT is ${SVC_ACTIVE:-in an unknown state}")
    fi
fi

# --------------------------------------------------------------------------
# 3. The container: there, running, and healthy by its own healthcheck
# --------------------------------------------------------------------------

# podman as the container's owner, from a directory that user can enter
# (from root's own, podman prints "cannot chdir" and answers nothing).
pm() { ( cd / && timeout -k 5 "$PODMAN_TIMEOUT" runuser -u "$RUN_AS" -- env XDG_RUNTIME_DIR="/run/user/$RUN_UID" podman "$@" ) 2>/dev/null; }
pm_or_die() {  # exit code of pm
    case "$1" in
        0) ;;
        124|137) die_cannot_run "podman did not answer within $PODMAN_TIMEOUT seconds" ;;
        *) die_cannot_run "podman could not be asked about the container as the $RUN_AS user (exit $1)" ;;
    esac
}

# ps exits 0 and prints nothing when there is no such container, so "missing"
# is never confused with "podman failed". The name filter is a regex.
C_ID="$(pm ps -a --filter "name=^${CONTAINER}\$" --format '{{.ID}}')"; pm_or_die $?
C_CREATED=""
if [ -z "$C_ID" ]; then
    FAILS+=("container $CONTAINER does not exist")
else
    # .State.Health is the field in podman 4 and 5 (Ubuntu 24.04 ships 4.9).
    C_FACTS="$(pm inspect --type container --format '{{.State.Status}}|{{.State.Health.Status}}|{{.Created.Unix}}' "$CONTAINER")"; pm_or_die $?
    IFS='|' read -r C_STATUS C_HEALTH C_CREATED _ <<<"$C_FACTS"
    [[ "${C_CREATED:-}" =~ ^[0-9]{1,12}$ ]] || C_CREATED=""
    if [ "${C_STATUS:-}" != running ]; then
        FAILS+=("container $CONTAINER is ${C_STATUS:-in an unknown state}")
    elif [ "${C_HEALTH:-}" != healthy ]; then
        FAILS+=("container $CONTAINER is running but its health is ${C_HEALTH:-not reported}")
    fi
fi

# --------------------------------------------------------------------------
# 4. Does it answer on the network?
# --------------------------------------------------------------------------

URL="https://127.0.0.1:${PING_PORT}/api/ping"
# -k: the server's certificate is its own, and the question is only whether it answers.
PING_CODE="$(timeout -k 2 "$((PROBE_TIMEOUT + 3))" curl -k -s -o /dev/null -w '%{http_code}' --max-time "$PROBE_TIMEOUT" "$URL" 2>/dev/null)"; rc=$?
case "$PING_CODE" in
    [1-4][0-9][0-9]) ;;
    5[0-9][0-9]) FAILS+=("$URL answered HTTP $PING_CODE") ;;
    *) FAILS+=("$URL gave no answer (curl exit $rc)") ;;
esac

# --------------------------------------------------------------------------
# 5. When something failed: the marks an interrupted update leaves
# --------------------------------------------------------------------------

CLUES=()
if [ "${#FAILS[@]}" -gt 0 ]; then
    if [ -n "$C_CREATED" ]; then
        newer=()
        for f in /usr/local/bin/uosserver /var/lib/uosserver/bin/* /etc/systemd/system/uosserver*.service; do
            [ -e "$f" ] || continue
            m="$(stat -c %Y -- "$f" 2>/dev/null)" || continue
            [ "$m" -gt "$C_CREATED" ] && newer+=("$f")
        done
        if [ "${#newer[@]}" -gt 0 ]; then
            list="$(printf ', %s' "${newer[@]:0:8}")"
            CLUES+=("${#newer[@]} host file(s) are newer than the container, which was created $(span "$((NOW - C_CREATED))") ago: ${list#, }")
        fi
    fi
    if [ -e /tmp/next-uos-installer ] || [ -L /tmp/next-uos-installer ]; then
        m="$(stat -c %Y -- /tmp/next-uos-installer 2>/dev/null)" || m="$NOW"
        CLUES+=("/tmp/next-uos-installer is present, $(span "$((NOW - m))") old")
    fi
    if [ -n "$DOWN_SINCE" ] && UPD="$(unit_show "$UPDATER")"; then
        upd_since="$(epoch_of "$(prop "$UPD" ActiveEnterTimestamp)")"
        if [ "$(prop "$UPD" ActiveState)" = active ] && [ -n "$upd_since" ] && [ "$upd_since" -gt "$DOWN_SINCE" ]; then
            CLUES+=("$UPDATER became active $(span "$((NOW - upd_since))") ago, after $UNIT stopped: the updater was restarted during the outage")
        fi
    fi
fi

# --------------------------------------------------------------------------
# 6. Prevention: can needrestart restart these services mid-update?
# --------------------------------------------------------------------------

# A reading of the text, not of Perl: true when a line that is not a comment,
# in a file needrestart reads, names uosserver without setting it to 1 (an
# override_rc or blacklist_rc entry), or sets restart to list-only ('l').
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
NR_NOTE=""
if [ "$NR_ACTION" != ignore ] && command -v needrestart >/dev/null 2>&1 && ! nr_excluded; then
    NR_NOTE="needrestart is installed and nothing under /etc/needrestart stops it restarting uosserver services"
fi

# --------------------------------------------------------------------------
# State - how many runs in a row it has not been serving. Written as the
# Docker monitors write theirs (their "tc-docker state" block, copied): a new
# root-only file in a root-only directory, read back, then renamed into place;
# never through a symlink.
# --------------------------------------------------------------------------

STATE_WHY=""
state_write() {  # content
    local d="$STATE_DIR" f="$STATE_DIR/$STATE_NAME" tmp=""
    STATE_WHY=""
    if [ -L "$d" ] || { [ -e "$d" ] && [ ! -d "$d" ]; }; then
        STATE_WHY="$d is not a directory"
    elif [ -L "$f" ] || { [ -e "$f" ] && [ ! -f "$f" ]; }; then
        STATE_WHY="$f is not a regular file"
    elif ! mkdir -p -- "$d" 2>/dev/null; then
        STATE_WHY="$d cannot be created"
    elif [ "$(stat -c %u -- "$d" 2>/dev/null)" != "0" ]; then
        STATE_WHY="$d is not owned by root"
    elif [ "$(stat -c '%u:%g:%a' -- "$d" 2>/dev/null)" != "0:0:700" ] \
         && ! { chown 0:0 -- "$d" && chmod 700 -- "$d"; } 2>/dev/null; then
        STATE_WHY="$d cannot be made root-only"
    elif ! tmp="$(mktemp -- "$d/.$STATE_NAME.XXXXXX" 2>/dev/null)"; then
        tmp=""
        STATE_WHY="no file can be created in $d"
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
state_read() {  # prints the file only when it can be this monitor's own
    local d="$STATE_DIR" f="$STATE_DIR/$STATE_NAME"
    [ -d "$d" ] && [ ! -L "$d" ] && [ "$(stat -c %u -- "$d" 2>/dev/null)" = "0" ] \
        && [ -f "$f" ] && [ ! -L "$f" ] && [ "$(stat -c %u -- "$f" 2>/dev/null)" = "0" ] || return 0
    cat -- "$f" 2>/dev/null
    return 0
}

# One line: the count, a tab, when it was saved. Anything else is not trusted.
prev=0
STATE_NOTE=""
IFS=$'\t' read -r s_streak s_epoch s_extra < <(state_read)
if [[ "${s_streak:-}" =~ ^[0-9]{1,4}$ ]] && [[ "${s_epoch:-}" =~ ^[0-9]{1,12}$ ]] && [ -z "${s_extra:-}" ]; then
    prev="$((10#$s_streak))"
    prev_age="$((NOW - 10#$s_epoch))"
    # A previous run long ago (or a clock that went backwards) is not continued.
    if [ "$prev" -gt 0 ] && { [ "$prev_age" -gt "$BASELINE_MAX_AGE" ] || [ "$prev_age" -lt -3600 ]; }; then
        STATE_NOTE="; failure counts start again (the previous run was not within the last $((BASELINE_MAX_AGE / 3600)) h)"
        prev=0
    fi
fi
streak=0
if [ "${#FAILS[@]}" -gt 0 ]; then
    streak="$((prev + 1))"
    [ "$streak" -gt 9999 ] && streak=9999
fi
# Without saved state a failure could never be seen twice in a row, so every
# failure counts at once.
NEED="$CONSECUTIVE"
if ! state_write "${streak}"$'\t'"${NOW}"$'\n'; then
    STATE_NOTE="${STATE_NOTE}; state not saved ($STATE_WHY), so a failure alerts on its first run"
    NEED=1
fi

# --------------------------------------------------------------------------
# The result
# --------------------------------------------------------------------------

join() {  # prints its arguments with "; " between them
    local out
    out="$(printf '; %s' "$@")"
    printf '%s' "${out#; }"
}

NR_ALERT=0
if [ -n "$NR_NOTE" ] && [ "$NR_ACTION" = alert ]; then NR_ALERT=1; fi
nr_diag() {
    diag "$NR_NOTE."
    diag "An unattended library upgrade can then restart the updater in the middle of an update, which leaves the server down. The fix is one file under /etc/needrestart/conf.d/; the README has it."
}

if [ "${#FAILS[@]}" -eq 0 ]; then
    ok="UniFi OS Server is serving: $UNIT is active, container $CONTAINER is running and healthy, $URL answered HTTP $PING_CODE"
    if [ "$NR_ALERT" -eq 1 ]; then
        nr_diag
        diag "README: $README"
        emit 1 "${NR_NOTE}; ${ok}${STATE_NOTE}"
    fi
    emit 0 "${ok}${NR_NOTE:+; $NR_NOTE}${STATE_NOTE}"
fi

what="$(join "${FAILS[@]}")"
unfinished=""
[ "${#CLUES[@]}" -gt 0 ] && unfinished="; an update looks unfinished: do not just restart the service ($(join "${CLUES[@]}"))"
NOTES="${NR_NOTE:+; $NR_NOTE}${STATE_NOTE}"

if [ "$streak" -lt "$NEED" ] && [ "$NR_ALERT" -eq 0 ]; then
    emit 0 "UniFi OS Server is not serving (failing run $streak of $NEED, not yet alerting): ${what}${unfinished}${NOTES}"
fi

runs="$streak runs"; [ "$streak" -eq 1 ] && runs="1 run"
if [ "$streak" -lt "$NEED" ]; then
    # Only needrestart alerts; the failure itself is still inside its count.
    nr_diag
    diag ""
    diag "UniFi OS Server is also not serving (failing run $streak of $NEED, not yet alerting on its own):"
else
    diag "UniFi OS Server is not serving: failing for $runs in a row. A failure alerts after $NEED run(s) in a row."
fi
for f in "${FAILS[@]}"; do diag "  - $f"; done
if [ "${#CLUES[@]}" -gt 0 ]; then
    diag ""
    diag "An update looks unfinished: do not just restart the service; see the README."
    for f in "${CLUES[@]}"; do diag "  - $f"; done
fi
if [ -n "$NR_NOTE" ] && [ "$streak" -ge "$NEED" ]; then diag ""; nr_diag; fi
diag ""
diag "This monitor changed nothing on the host. README: $README"
if [ "$streak" -lt "$NEED" ]; then
    emit 1 "${NR_NOTE}; UniFi OS Server is not serving (failing run $streak of $NEED): ${what}${unfinished}${STATE_NOTE}"
fi
emit 1 "UniFi OS Server is not serving, $runs in a row: ${what}${unfinished}${NOTES}"
