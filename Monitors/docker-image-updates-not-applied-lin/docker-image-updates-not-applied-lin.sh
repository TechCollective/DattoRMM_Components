#!/bin/bash
# Docker - Image Updates Not Applied [Lin]
#
# Datto RMM custom monitor. Runs as root. Safe to assign to every Linux device.
# Reads the status file of the image updater installed by "Docker - Configure
# Image Updates [Lin]" (/var/lib/tc-docker/update-status) and alerts when the
# updater is not doing its job: no update window, a project whose last update
# was rolled back (or whose rollback failed), an update waiting through more
# than usrMaxWaitingWindows windows, its timer not active, or an updater older
# than usrMinUpdaterVersion. It only reads: it never runs the updater, never
# pulls and changes nothing on the host (nothing is written).
#
# Result: exit 0 healthy, exit 1 alert; one result block on every way out.
#   1  any finding above; a status file that is missing, not root-owned, a
#      symlink or not in the documented format while the updater is installed;
#      Docker not answering; an invalid input variable or a missing tool; the
#      script stopped unexpectedly
#   0  everything in order, the updater not installed, Docker not installed or
#      stopped (the updater runs only while Docker does)
#
# Every condition, input variable and the status file's format:
# https://github.com/TechCollective/DattoRMM_Components/tree/main/Monitors/docker-image-updates-not-applied-lin

set -u

# >>> tc-docker result: identical in the Containers, Health, Images, Services, Newer Image Versions and Image Updates Not Applied monitors; change them together.
# The one result a run prints, as Datto reads it: <-Start Result->, one STATUS=
# line, <-End Result->, on every way out. With an exit code that is not 0, and
# only then, the lines diag collected follow as the diagnostic block.
#   diag LINE         adds a line to the diagnostic
#   emit CODE STATUS  prints the result (and the diagnostic), then exits CODE
# The status is made one line (a CR, newline or tab becomes a space, a run of
# spaces one space) and is cut at STATUS_MAX characters, so what matters most
# goes first. A run that ends any other way (an unset variable under set -u, a
# signal) leaves through the EXIT trap, which prints the result itself and
# makes the exit non-zero: a monitor that exits non-zero with nothing printed
# is an alert with no text. Before it does, it calls tc_cleanup when the
# monitor has defined one (something to remove on every way out). Once the
# result is being printed, HUP, INT and TERM are ignored, so it is printed
# once and whole.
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
    if declare -F tc_cleanup >/dev/null; then tc_cleanup; fi
    if [ "$EMITTED" -eq 0 ]; then
        printf '<-Start Result->\nSTATUS=Check could not run: the monitor stopped unexpectedly (exit %s)\n<-End Result->\n' "$rc"
        exit 1
    fi
}
trap on_exit EXIT
# <<< tc-docker result

# A signal ends the run through the EXIT trap, with the usual 128+N status.
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM

# One PATH rule, whatever PATH the agent gives the script: the usual system
# directories are appended (never prepended).
PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"
export PATH

DOCKER_SOCK="/var/run/docker.sock"
# Every command that talks to the Docker daemon must have finished this many
# seconds after the monitor started; whatever is still running then is stopped.
DOCKER_TIMEOUT=40
UPDATE_BIN="/usr/local/sbin/tc-docker-update"
TIMER_UNIT="tc-docker-update.timer"
STATUS_NAME="update-status"

# ---------------------------------------------------------------- inputs

trim() { local v="$1"; v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"; printf '%s' "$v"; }
shown() { printf '%s' "$1" | tr -cd '[:print:]' | cut -c1-40; }

MAX_WAIT="$(trim "${usrMaxWaitingWindows-3}")";     [ -n "$MAX_WAIT" ] || MAX_WAIT=3
MIN_VERSION="$(trim "${usrMinUpdaterVersion-1}")";  [ -n "$MIN_VERSION" ] || MIN_VERSION=1
[[ "$MAX_WAIT" =~ ^[0-9]{1,3}$ ]] \
    || emit 1 "Check could not run: usrMaxWaitingWindows must be a whole number from 0 to 999 (got '$(shown "$MAX_WAIT")')"
[[ "$MIN_VERSION" =~ ^[0-9]{1,4}$ ]] && [ $((10#$MIN_VERSION)) -ge 1 ] \
    || emit 1 "Check could not run: usrMinUpdaterVersion must be a whole number from 1 to 9999 (got '$(shown "$MIN_VERSION")')"
MAX_WAIT=$((10#$MAX_WAIT)); MIN_VERSION=$((10#$MIN_VERSION))

for t in awk grep tr cut date stat timeout; do
    command -v "$t" >/dev/null 2>&1 || emit 1 "Check could not run: required tool '$t' is missing"
done

START="$(date +%s)"
[[ "$START" =~ ^[0-9]+$ ]] || emit 1 "Check could not run: date +%s does not give the time in seconds"
DOCKER_DEADLINE=$(( START + DOCKER_TIMEOUT ))

# ---------------------------------------------------------------- bounded docker

# >>> tc-docker bounded: identical in the Containers, Health, Images, Services, Newer Image Versions and Image Updates Not Applied monitors; change them together.
# Runs $1 (shell code) in a new bash under timeout(1), with the rest of the
# arguments as $1..., and returns its exit status: 124 or 137 when it was still
# running DOCKER_TIMEOUT seconds after the monitor started. timeout(1) puts the
# command in a process group of its own, whose id is timeout's own pid, and
# signals that group only (TERM; KILL 5 seconds later if its child is still
# there). Once it has timed out, whatever is left in that group (a docker client
# that ignored TERM after the bash above it died) is sent KILL here. Nothing
# else is ever signalled: not the monitor's own process group, not its parent.
# The caller sets DOCKER_DEADLINE (seconds since 1970) before the first call.
bounded() {
    local code=$1 left pid rc
    shift
    left=$(( DOCKER_DEADLINE - $(date +%s) ))
    [ "$left" -ge 1 ] || left=1
    timeout -k 5 "$left" "${BASH:-bash}" -c "$code" tc-docker-monitor "$@" &
    pid=$!
    wait "$pid"; rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
        kill -KILL -- "-$pid" 2>/dev/null
    fi
    return "$rc"
}
systemd_up() { [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; }
# docker.service is a unit systemd knows (a unit file, or generated from /etc/init.d/docker).
docker_unit_loaded() {
    systemd_up || return 1
    [ "$(timeout -k 2 10 systemctl show docker.service -p LoadState 2>/dev/null)" = "LoadState=loaded" ]
}
# <<< tc-docker bounded
docker_hung() {  # what was running
    diag "$1 had not finished $DOCKER_TIMEOUT seconds after this monitor started, so it was stopped: timeout(1) sent TERM to the process group of the docker commands this run started, then anything left in that group was sent KILL; nothing else was signalled."
    diag "A Docker daemon that accepts connections but does not answer is the usual cause. Look at dockerd: systemctl status docker; journalctl -u docker."
    emit 1 "Check could not run: Docker did not answer within $DOCKER_TIMEOUT seconds"
}

# >>> tc-docker running: identical in every tc-docker component; change them together.
# Whether the Docker daemon is running, found out without starting it. Where
# systemd manages docker.service, systemd is asked, and no docker command is run
# unless the service is active: on most installs docker.socket stays listening
# while the service is stopped, and any docker command (docker info, docker ps)
# would start Docker again, with every restart: always container. Elsewhere
# docker info is asked. Returns 0 running and answering; 1 stopped (systemd says
# docker.service is not active); 2 not answering (docker info failed). Sets
# DOCKER_STATE to a short reason when it returns 1 or 2. Plain systemctl
# options only, so systemd 219 understands them.
DOCKER_STATE=""
# shellcheck disable=SC2034  # the monitors read DOCKER_STATE in the bash that bounded starts, as text shellcheck cannot follow
tc_docker_running() {
    local load state
    DOCKER_STATE=""
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        load="$(systemctl show docker.service -p LoadState 2>/dev/null)"
        if [ "$load" = "LoadState=loaded" ] && ! systemctl is-active --quiet docker.service 2>/dev/null; then
            state="$(systemctl is-active docker.service 2>/dev/null)"
            DOCKER_STATE="docker.service is ${state:-not active}"
            return 1
        fi
    fi
    if ! "$DOCKER" info >/dev/null 2>&1; then
        DOCKER_STATE="docker info did not answer"
        return 2
    fi
    return 0
}
# <<< tc-docker running

# >>> tc-docker state: identical in the prune, the Containers, Health, Images, Services, Newer Image Versions and Image Updates Not Applied monitors and the image updater; change them together.
# The one directory the tc-docker components keep state in, and the one way a
# file in it is written. tc_state_write NAME CONTENT replaces
# $TC_STATE_DIR/NAME with CONTENT, exactly as given. The new file is made in
# the same directory (mode 0600), read back and compared (a full disk can
# leave a short file), then renamed over the old one, so a reader sees the old
# file or the new one and never part of one. The directory is created when it
# is missing, and made root:root 0700 when it is root's but is not that.
# Nothing is written, and it returns 1 with the reason in TC_STATE_WHY (and
# the failing command's own words, when it had any, in TC_STATE_ERR), when:
#   - the directory is a symlink, or is there and is not a directory;
#   - NAME is there as a symlink, or as anything but a regular file (a symlink
#     is never followed, written through or replaced);
#   - the directory cannot be created, is not owned by root, or cannot be made
#     root:root 0700;
#   - no file can be created in it, what was written does not read back the
#     same, or the rename fails.
# What a failure means is the caller's to say: the prune removes no container
# it could not record first. Needs GNU stat (-c), mktemp and mv (-T).
TC_STATE_DIR=/var/lib/tc-docker
TC_STATE_WHY=""
TC_STATE_ERR=""
# shellcheck disable=SC2034  # only the prune prints TC_STATE_ERR
tc_state_write() {  # name, content
    local d="$TC_STATE_DIR" f="$TC_STATE_DIR/$1" tmp="" err=""
    TC_STATE_WHY=""; TC_STATE_ERR=""
    if [ -L "$d" ] || { [ -e "$d" ] && [ ! -d "$d" ]; }; then
        TC_STATE_WHY="$d is not a directory"
    elif [ -L "$f" ] || { [ -e "$f" ] && [ ! -f "$f" ]; }; then
        TC_STATE_WHY="$f is not a regular file"
    elif ! err="$(mkdir -p -- "$d" 2>&1)"; then
        TC_STATE_WHY="$d cannot be created"
    elif [ "$(stat -c %u -- "$d" 2>/dev/null)" != "0" ]; then
        TC_STATE_WHY="$d is not owned by root"
    elif [ "$(stat -c '%u:%g:%a' -- "$d" 2>/dev/null)" != "0:0:700" ] \
         && ! err="$( { chown 0:0 -- "$d" && chmod 700 -- "$d"; } 2>&1)"; then
        TC_STATE_WHY="$d cannot be made root-only"
    elif ! tmp="$(mktemp -- "$d/.$1.XXXXXX" 2>&1)"; then
        err="$tmp"; tmp=""
        TC_STATE_WHY="no file can be created in $d"
    elif ! err="$( { printf '%s' "$2" >"$tmp"; } 2>&1)" || [ "$(cat -- "$tmp" 2>/dev/null; echo x)" != "${2}x" ] \
         || ! err="$(chmod 600 -- "$tmp" 2>&1)"; then
        TC_STATE_WHY="writing it failed"
    elif ! err="$(mv -fT -- "$tmp" "$f" 2>&1)"; then
        TC_STATE_WHY="the new file could not be renamed into place"
    else
        return 0
    fi
    [ -z "$tmp" ] || rm -f -- "$tmp"
    TC_STATE_ERR="$(printf '%s' "$err" | tr -cd '[:print:]' | cut -c1-200)"
    return 1
}
# <<< tc-docker state

# >>> tc-docker monitor state: identical in the Health, Images, Services, Newer Image Versions and Image Updates Not Applied monitors and the image updater; change them together.
# tc_state_read NAME prints state file NAME from $TC_STATE_DIR (the tc-docker
# state block), and only when it can be this monitor's own: the directory is a
# real directory (not a symlink) owned by root, and the file a regular file
# (not a symlink) owned by root. Otherwise it prints nothing, and the caller
# starts without saved state. The caller still keeps only the lines it can
# check.
# MOVED STATE. Until Health version 2 and Images version 4 these two monitors
# kept their state in /var/lib/tc-docker-monitor. While NAME is not in
# $TC_STATE_DIR at all, the file of that name in the old directory is printed
# instead, under the same rule. The run's tc_state_write then makes the new
# file, so the old one is read once. Nothing here changes or removes the old
# directory or what is in it. Remove this fallback (TC_STATE_OLD_DIR and the
# line that uses it) once no host has state only in the old directory.
# Needs GNU stat (-c).
TC_STATE_OLD_DIR=/var/lib/tc-docker-monitor
tc_state_read() {  # name
    local d="$TC_STATE_DIR"
    if [ ! -e "$d/$1" ] && [ ! -L "$d/$1" ]; then d="$TC_STATE_OLD_DIR"; fi
    [ -d "$d" ] && [ ! -L "$d" ] && [ "$(stat -c %u -- "$d" 2>/dev/null)" = "0" ] \
        && [ -f "$d/$1" ] && [ ! -L "$d/$1" ] && [ "$(stat -c %u -- "$d/$1" 2>/dev/null)" = "0" ] || return 0
    cat -- "$d/$1" 2>/dev/null
    return 0
}
# <<< tc-docker monitor state

# ------------------------------------------------------------------- pre-flight

# Not installed means no updater script and no timer unit: nothing to watch.
if [ ! -e "$UPDATE_BIN" ] && [ ! -L "$UPDATE_BIN" ] \
   && [ ! -e "/etc/systemd/system/$TIMER_UNIT" ] && [ ! -L "/etc/systemd/system/$TIMER_UNIT" ]; then
    emit 0 "The image updater is not installed on this host; nothing to check"
fi

DOCKER="$(command -v docker 2>/dev/null || true)"
if [ -z "$DOCKER" ]; then
    seen=""
    [ -S "$DOCKER_SOCK" ] && seen="$DOCKER_SOCK is a socket"
    docker_unit_loaded && seen="${seen:+$seen and }docker.service is loaded"
    if [ -n "$seen" ]; then
        diag "No docker command was found in $PATH, but $seen, so Docker looks installed here. Find where its client went (a package removed only the CLI, a snap or a custom path) and put docker on one of those directories."
        emit 1 "Docker appears to be installed but no docker command was found"
    fi
    emit 0 "Docker is not installed on this host; nothing to check"
fi

STATE="$(bounded "$(declare -f tc_docker_running)"$'\n''DOCKER=$1; tc_docker_running; rc=$?; printf "%s" "$DOCKER_STATE"; exit "$rc"' "$DOCKER")"
case $? in
    0) ;;
    1) emit 0 "Docker is stopped (${STATE:-docker.service is not active}); the updater runs only while it is running, nothing to check" ;;
    2)  if [ ! -S "$DOCKER_SOCK" ] && ! docker_unit_loaded; then
            emit 0 "Docker client installed ($DOCKER) but no Docker daemon on this host (no docker.service, no $DOCKER_SOCK); nothing to check"
        fi
        err="$(bounded '"$1" info 2>&1 >/dev/null' "$DOCKER")"
        case $? in 124|137) docker_hung "docker info" ;; esac
        diag "docker info said: $(printf '%s' "$err" | tail -n 2 | tr -cd '[:print:]\n' | cut -c1-300)"
        emit 1 "Check could not run: cannot talk to the Docker daemon" ;;
    124|137) docker_hung "docker info" ;;
    *) emit 1 "Check could not run: asking whether Docker is running failed unexpectedly" ;;
esac

# ------------------------------------------------------------------- findings

FINDINGS=()
add_finding() {  # status text, diagnostic line
    FINDINGS+=("$1"); diag "$2"
}

# The installed updater: a readable TC_UPDATE_VERSION whole number, at least MIN_VERSION.
line="$(grep -a -m 1 '^TC_UPDATE_VERSION=' "$UPDATE_BIN" 2>/dev/null)" || line=""
v="${line#TC_UPDATE_VERSION=}"
FIX="run Docker - Configure Image Updates [Lin] on this host"
if [ ! -f "$UPDATE_BIN" ] || [ -L "$UPDATE_BIN" ]; then
    add_finding "updater script $UPDATE_BIN is missing" "MISSING UPDATER  $UPDATE_BIN is not a regular file; $FIX"
    v=0
elif [[ ! "$v" =~ ^[0-9]{1,9}$ ]]; then
    add_finding "installed updater has no readable version" "OLD UPDATER  $UPDATE_BIN has no TC_UPDATE_VERSION whole number; $FIX"
    v=0
elif [ $((10#$v)) -lt "$MIN_VERSION" ]; then
    add_finding "installed updater is version $((10#$v)), older than $MIN_VERSION" "OLD UPDATER  $UPDATE_BIN is version $((10#$v)); this monitor wants $MIN_VERSION or newer; $FIX"
fi

# The timer.
if ! systemd_up || [ "$(timeout -k 2 10 systemctl is-active "$TIMER_UNIT" 2>/dev/null)" != "active" ]; then
    add_finding "$TIMER_UNIT is not active" "TIMER  $TIMER_UNIT is not active, so the updater never runs; $FIX, or look at: systemctl status $TIMER_UNIT"
fi

# The status file, under the rules of the other monitors' state files: a
# root-owned directory and a root-owned regular file, neither a symlink.
SF="$TC_STATE_DIR/$STATUS_NAME"
bad=""
if [ ! -e "$TC_STATE_DIR" ] && [ ! -L "$TC_STATE_DIR" ]; then bad="$TC_STATE_DIR does not exist (the updater has not run yet)"
elif [ -L "$TC_STATE_DIR" ] || [ ! -d "$TC_STATE_DIR" ]; then bad="$TC_STATE_DIR is not a directory"
elif [ "$(stat -c %u -- "$TC_STATE_DIR" 2>/dev/null)" != "0" ]; then bad="$TC_STATE_DIR is not owned by root"
elif [ -L "$SF" ]; then bad="$SF is a symlink"
elif [ ! -e "$SF" ]; then bad="$SF does not exist (the updater has not run yet, or could not write it)"
elif [ ! -f "$SF" ]; then bad="$SF is not a regular file"
elif [ "$(stat -c %u -- "$SF" 2>/dev/null)" != "0" ]; then bad="$SF is not owned by root"
elif [ ! -r "$SF" ]; then bad="$SF cannot be read"
fi

U_SEEN=0; U_WINDOW=""; NPROJ=0; NBAD=0
if [ -n "$bad" ]; then
    add_finding "status file not usable: $bad" "STATUS FILE  $bad"
else
    # updater<TAB>version<TAB>run epoch<TAB>window yes|no<TAB>outcome, then
    # project<TAB>name<TAB>checked epoch<TAB>result<TAB>reason<TAB>windows waiting<TAB>window id.
    # Only lines of exactly that shape are used; a '#' line and a blank one are skipped.
    while IFS=$'\t' read -r k a b c d e f x; do
        case "$k" in ''|'#'*) continue ;; esac
        if [ "$k" = updater ] && [ "$U_SEEN" -eq 0 ] && [ -n "$d" ] && [ -z "$e" ] \
           && [[ "$a" =~ ^[0-9]{1,9}$ ]] && [[ "$b" =~ ^[0-9]{1,12}$ ]] && [[ "$c" =~ ^(yes|no)$ ]] \
           && [[ "$d" =~ ^(no\ window\ configured|outside\ window|ran)$ ]]; then
            U_SEEN=1; U_WINDOW="$c"
        elif [ "$k" = project ] && [ -n "$f" ] && [ -z "$x" ] \
             && [[ "$a" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] && [[ "$b" =~ ^[0-9]{1,12}$ ]] \
             && [[ "$c" =~ ^(current|updated|skipped|rolled\ back|rollback\ failed)$ ]] \
             && [[ "$e" =~ ^[0-9]{1,4}$ ]] && [[ "$f" =~ ^(-|[0-9]{8}@[0-9]{1,3})$ ]]; then
            NPROJ=$((NPROJ + 1))
            why="$(printf '%s' "$d" | tr -cd '[:print:]' | cut -c1-150)"
            case "$c" in
                "rolled back"|"rollback failed") add_finding "project $a: $c ($why)" "PROJECT  $a: $c - $why" ;;
            esac
            if [ $((10#$e)) -gt "$MAX_WAIT" ]; then
                add_finding "project $a: update waiting through $((10#$e)) windows (more than $MAX_WAIT)" "WAITING  $a: $((10#$e)) windows without being updated; last result $c - $why"
            fi
        else
            NBAD=$((NBAD + 1))
        fi
    done <<< "$(tc_state_read "$STATUS_NAME")"
    if [ "$U_SEEN" -eq 0 ]; then
        add_finding "status file has no valid updater line (not in the documented format)" "STATUS FILE  $SF has no updater line of the documented format (see the README of Docker - Configure Image Updates [Lin])"
    elif [ "$NBAD" -gt 0 ]; then
        add_finding "status file has $NBAD line(s) not in the documented format" "STATUS FILE  $SF has $NBAD line(s) that are not in the documented format; they were ignored"
    fi
    if [ "$U_WINDOW" = no ]; then
        add_finding "no update window is configured" "NO WINDOW  the updater's last run found no valid /etc/tc-docker/update-window, so it updates nothing; set usrWindow in Docker - Configure Image Updates [Lin]"
    fi
fi

if [ "${#FINDINGS[@]}" -gt 0 ]; then
    msg=""; for f in "${FINDINGS[@]}"; do msg="${msg:+$msg; }$f"; done
    emit 1 "Image updates not applied: $msg"
fi
emit 0 "Image updater healthy: version $((10#$v)), timer active, window configured, $NPROJ project(s) in the last status"
