#!/bin/bash
# Docker - Services Not Responding [Lin]
#
# Datto RMM custom monitor. Runs as root. For every running container it works
# out, from what Docker itself says, which checks apply, and makes them: the
# ports the container publishes, the hostnames a Traefik router label gives
# it, and a readiness probe for software it recognises by image name
# (PostgreSQL, MySQL/MariaDB, Redis/Valkey, MongoDB, InfluxDB, Grafana).
# tc.check.* labels on a container add, change or turn off its checks.
#
# A container whose key matches the host's ignore file, /etc/tc-docker/ignore,
# is left out (usrUseIgnoreList). A container no check applies to is named in
# the status for its first usrNoCheckNameDays days, then only counted.
#
# Changes on the host: one file, its own state,
# /var/lib/tc-docker/service-checks.tsv (the directory is created root-only
# when missing). It reads /etc/tc-docker/ignore. It changes no container,
# image or daemon setting and never starts a stopped Docker. Its network calls
# go to this host's own containers and to the local Traefik only. A software
# probe, and a tc.check.exec label, runs one command inside the container with
# docker exec.
#
# Result: exit 0 healthy, exit 1 alert; one result block on every way out.
#   1  a check failed on usrConsecutive runs in a row; Docker installed but
#      unreachable, or not answering within DOCKER_TIMEOUT seconds; an invalid
#      input variable or a missing tool; the script stopped unexpectedly
#   0  everything else (Docker not installed or stopped, no containers, every
#      check passed, a check failing for fewer runs than usrConsecutive), with
#      what was found named in the status
#
# Every check, label, input variable and exit, and the state file:
# https://github.com/TechCollective/DattoRMM_Components/tree/main/Monitors/docker-services-not-responding-lin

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

# One PATH rule, whatever PATH the agent gives the script: the usual system
# directories are appended (never prepended, so what the agent's PATH finds
# first still wins).
PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"
export PATH

DOCKER_SOCK="/var/run/docker.sock"
# Every docker command that lists containers must have finished this many
# seconds after the monitor started; whatever is still running then is stopped.
DOCKER_TIMEOUT=40
# No check starts later than this many seconds after the monitor started. A
# check has its own limit, usrProbeTimeout (10 at most) and is tried twice, so
# the last one ends inside 80 seconds. What was not reached is counted as
# deferred, never as failed.
PROBE_WINDOW=55
# Saved failure streaks older than this are not continued: a streak with hours
# between its runs is not consecutive.
BASELINE_MAX_AGE=21600
STATE_NAME="service-checks.tsv"
# The first-seen time of a container with no check is dropped once the
# container has not been seen for this long, as the Images monitor's cache is.
SEEN_KEEP_DAYS=90

die_cannot_run() { emit 1 "Check could not run: $1"; }

# --------------------------------------------------------------------------
# Dependencies - checked FIRST, so a missing tool is never misreported as a
# bad input variable
# --------------------------------------------------------------------------

for tool in awk grep sed date timeout stat mktemp tr; do
    command -v "$tool" >/dev/null 2>&1 || die_cannot_run "required tool '$tool' is not present on this host"
done
timeout -k 1 10 true >/dev/null 2>&1 \
    || die_cannot_run "this host's timeout command does not take -k (GNU coreutils timeout is needed)"

# --------------------------------------------------------------------------
# Input variables
# --------------------------------------------------------------------------

CONSECUTIVE="${usrConsecutive:-2}"
PROBE_TIMEOUT="${usrProbeTimeout:-5}"
CHECK_PORTS="${usrCheckPorts:-yes}"
CHECK_ROUTES="${usrCheckRoutes:-yes}"
CHECK_SOFTWARE="${usrCheckSoftware:-yes}"
EXCLUDE_PATTERN="${usrExclude:-}"
USE_IGNORE="${usrUseIgnoreList:-yes}"
NAME_DAYS="${usrNoCheckNameDays:-7}"

CONSECUTIVE="${CONSECUTIVE//[[:space:]]/}"
PROBE_TIMEOUT="${PROBE_TIMEOUT//[[:space:]]/}"
case "$CONSECUTIVE" in ''|*[!0-9]*) die_cannot_run "usrConsecutive must be a whole number from 1 to 10, got '${usrConsecutive:-}'" ;; esac
case "$PROBE_TIMEOUT" in ''|*[!0-9]*) die_cannot_run "usrProbeTimeout must be a whole number of seconds from 1 to 10, got '${usrProbeTimeout:-}'" ;; esac
[ "${#CONSECUTIVE}" -le 3 ] && [ "$((10#$CONSECUTIVE))" -ge 1 ] && [ "$((10#$CONSECUTIVE))" -le 10 ] \
    || die_cannot_run "usrConsecutive must be a whole number from 1 to 10, got '${usrConsecutive:-}'"
[ "${#PROBE_TIMEOUT}" -le 3 ] && [ "$((10#$PROBE_TIMEOUT))" -ge 1 ] && [ "$((10#$PROBE_TIMEOUT))" -le 10 ] \
    || die_cannot_run "usrProbeTimeout must be a whole number of seconds from 1 to 10, got '${usrProbeTimeout:-}'"
NAME_DAYS="${NAME_DAYS//[[:space:]]/}"
case "$NAME_DAYS" in ''|*[!0-9]*) die_cannot_run "usrNoCheckNameDays must be a whole number of days from 0 to 365, got '${usrNoCheckNameDays:-}'" ;; esac
[ "${#NAME_DAYS}" -le 4 ] && [ "$((10#$NAME_DAYS))" -le 365 ] \
    || die_cannot_run "usrNoCheckNameDays must be a whole number of days from 0 to 365, got '${usrNoCheckNameDays:-}'"
NAME_DAYS="$((10#$NAME_DAYS))"
CONSECUTIVE="$((10#$CONSECUTIVE))"
PROBE_TIMEOUT="$((10#$PROBE_TIMEOUT))"

yes_no() {  # variable name, value: prints yes or no, or refuses
    local v="${2//[[:space:]]/}"
    v="${v,,}"
    case "$v" in
        yes|no) printf '%s' "$v" ;;
        *) return 1 ;;
    esac
}
CHECK_PORTS="$(yes_no usrCheckPorts "$CHECK_PORTS")" || die_cannot_run "usrCheckPorts must be yes or no, got '${usrCheckPorts:-}'"
CHECK_ROUTES="$(yes_no usrCheckRoutes "$CHECK_ROUTES")" || die_cannot_run "usrCheckRoutes must be yes or no, got '${usrCheckRoutes:-}'"
CHECK_SOFTWARE="$(yes_no usrCheckSoftware "$CHECK_SOFTWARE")" || die_cannot_run "usrCheckSoftware must be yes or no, got '${usrCheckSoftware:-}'"
USE_IGNORE="$(yes_no usrUseIgnoreList "$USE_IGNORE")" || die_cannot_run "usrUseIgnoreList must be yes or no, got '${usrUseIgnoreList:-}'"

if [ -n "$EXCLUDE_PATTERN" ]; then
    printf 'x' | grep -Eq -- "$EXCLUDE_PATTERN" 2>/dev/null
    grep_rc=$?
    # 0 = matched, 1 = no match, 2+ = the pattern itself is invalid
    if [ "$grep_rc" -gt 1 ]; then
        die_cannot_run "usrExclude is not a valid extended regular expression: '$EXCLUDE_PATTERN'"
    fi
fi

# --------------------------------------------------------------------------
# Docker - found, asked whether it is running without starting it, and every
# listing command bounded by one deadline
# --------------------------------------------------------------------------

START_EPOCH="$(date +%s)"
case "$START_EPOCH" in ''|*[!0-9]*) die_cannot_run "date +%s does not give the time in seconds" ;; esac
DOCKER_DEADLINE=$(( START_EPOCH + DOCKER_TIMEOUT ))
PROBE_DEADLINE=$(( START_EPOCH + PROBE_WINDOW ))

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
# A docker command with the run's deadline: dk SUBCOMMAND ARGS...
dk() { bounded '"$@"' "$DOCKER" "$@"; }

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

DOCKER="$(command -v docker 2>/dev/null || true)"
if [ -z "$DOCKER" ]; then
    seen=""
    [ -S "$DOCKER_SOCK" ] && seen="$DOCKER_SOCK is a socket"
    docker_unit_loaded && seen="${seen:+$seen and }docker.service is loaded"
    if [ -n "$seen" ]; then
        diag "No docker command was found in $PATH, but $seen, so Docker looks installed here. Find where its client went (a package removed only the CLI, a snap or a custom path) and put docker on one of those directories."
        emit 1 "Docker appears to be installed but no docker command was found"
    fi
    # Docker absent is a normal state on a broadly-assigned monitor, not a fault.
    emit 0 "Docker is not installed on this host; nothing to check"
fi

DSTATE="$(bounded "$(declare -f tc_docker_running)"$'\n''DOCKER=$1; tc_docker_running; rc=$?; printf "%s" "$DOCKER_STATE"; exit "$rc"' "$DOCKER")"
case $? in
    0) ;;
    1)  emit 0 "Docker is stopped (${DSTATE:-docker.service is not active}); nothing to check" ;;
    2)  if [ ! -S "$DOCKER_SOCK" ] && ! docker_unit_loaded; then
            emit 0 "Docker client installed ($DOCKER) but no Docker daemon on this host (no docker.service, no $DOCKER_SOCK); nothing to check"
        fi
        DOCKER_INFO_OUT="$(dk info 2>&1)"
        case $? in 124|137) docker_hung "docker info" ;; esac
        DOCKER_ERR="$(printf '%s' "$DOCKER_INFO_OUT" | grep -iE 'cannot connect|permission denied|daemon running|dial unix|timed out|failed to connect' | head -1 | tr -cd '[:print:]' | cut -c1-300)"
        [ -n "$DOCKER_ERR" ] || DOCKER_ERR="docker info failed with no recognisable error line"
        emit 1 "Docker is installed but the daemon is not reachable: ${DOCKER_ERR}" ;;
    124|137) docker_hung "docker info" ;;
    *) die_cannot_run "asking whether Docker is running failed unexpectedly" ;;
esac

# --------------------------------------------------------------------------
# The host's lists - a container's key and the ignore file, as the other
# Docker components work them out
# --------------------------------------------------------------------------

# >>> tc-docker shared: identical in every tc-docker component; change them together.
TC_DIR="/etc/tc-docker"
EXPECTED_FILE="$TC_DIR/expected-containers"
IGNORE_FILE="$TC_DIR/ignore"
# Written by "Docker - Update Expected Containers [Lin]" (Confirm reviewed). Until it
# exists, the prune removes no containers and no images on this host.
REVIEWED_FILE="$TC_DIR/reviewed"
# shellcheck disable=SC2034  # not every component uses every name
KEY_RE='^(name:[a-zA-Z0-9][a-zA-Z0-9_.-]*|compose:[a-zA-Z0-9][a-zA-Z0-9_.-]*/[a-zA-Z0-9][a-zA-Z0-9_.-]*)$'

# One line per container, tab separated, every field non-empty:
#   id  key  name  running  restart-policy  created  started  tc.keep(y/n)  transient(y/n)
# key is compose:<project>/<service> for a Compose service, otherwise name:<name>.
# Labels are untrusted (a container inherits them from its image), so they are
# read JSON-encoded, one line each: a tab or newline in a label cannot add a
# field or a row. A container whose Compose labels are set but are not plain
# names gets the key unreadable:<first 12 characters of its id>, which matches
# no list entry and never carries the label. A row with the wrong field count,
# or an id that is not 64 hex characters, is dropped.
# transient is y for Compose one-offs (compose run) and --rm containers.
# Returns 1, printing nothing, when docker ps or docker inspect fails three
# times (a container removed between the two is normal; the whole listing is
# retried). Capture the output, rows="$(tc_containers)", and check the status:
# a pipe or < <(...) hides it, and "Docker did not answer" is not "no containers".
tc_containers() {
    local try ids out
    for try in 1 2 3; do
        [ "$try" -gt 1 ] && sleep 1
        ids="$("$DOCKER" ps -aq --no-trunc 2>/dev/null)" || continue
        [ -n "$ids" ] || return 0
        out="$(printf '%s\n' "$ids" | xargs "$DOCKER" inspect -f \
'{{.Id}}{{"\t"}}{{.Name}}{{"\t"}}{{json (index .Config.Labels "com.docker.compose.project")}}{{"\t"}}{{json (index .Config.Labels "com.docker.compose.service")}}{{"\t"}}{{json (index .Config.Labels "com.docker.compose.oneoff")}}{{"\t"}}{{.HostConfig.AutoRemove}}{{"\t"}}{{.State.Running}}{{"\t"}}{{.HostConfig.RestartPolicy.Name}}{{"\t"}}{{.Created}}{{"\t"}}{{.State.StartedAt}}{{"\t"}}{{range $k, $v := .Config.Labels}}{{if eq $k "tc.keep"}}y{{end}}{{end}}' 2>/dev/null)" || continue
        printf '%s\n' "$out" | awk -F'\t' -v OFS='\t' '
            function absent(v) { return v == "null" || v == "\"\"" }
            function plain(v)  { return v ~ /^"[a-zA-Z0-9][a-zA-Z0-9_.-]*"$/ }
            function unq(v)    { return substr(v, 2, length(v) - 2) }
            NF != 11 || length($1) != 64 || $1 ~ /[^0-9a-f]/ { next }
            $7 != "true" && $7 != "false" || $9 == "" || $10 == "" { next }
            {
                name = $2; sub(/^\//, "", name)
                if (name !~ /^[a-zA-Z0-9][a-zA-Z0-9_.-]*$/) next
                if (!(absent($3) || plain($3)) || !(absent($4) || plain($4))) key = "unreadable:" substr($1, 1, 12)
                else if (plain($3) && plain($4)) key = "compose:" unq($3) "/" unq($4)
                else key = "name:" name
                print $1, key, name, $7, ($8 == "" ? "no" : $8), $9, $10, ($11 == "y" ? "y" : "n"), (($5 == "\"True\"" || $6 == "true") ? "y" : "n")
            }'
        return 0
    done
    return 1
}

# The entries of a list file: comments and blank lines dropped.
tc_list() {
    [ -r "$1" ] || return 0
    sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$1" | grep -v '^$'
    return 0
}

# Succeeds if key $1 matches any pattern in the ignore file.
tc_ignored() {
    local p
    while IFS= read -r p; do
        printf '%s\n' "$1" | grep -qE -- "$p" 2>/dev/null && return 0
    done < <(tc_list "$IGNORE_FILE")
    return 1
}
# Succeeds once a person has confirmed this host's expected list.
tc_reviewed() { [ -s "$REVIEWED_FILE" ]; }

# The well-formed lines of pending-removal file $1 (the stopped containers
# tc-docker-prune has recorded and will remove), tab separated:
#   id  key  name  first-recorded
# first-recorded is seconds since 1970, printed without leading zeros. Then,
# when the file has any other line, one last line:
#   BAD  n  line-numbers
# n is how many lines are not well formed, line-numbers which ones (", "
# between them). Comment lines (#) and blank lines are neither. The file is
# untrusted: a line is well formed only when it is exactly four fields, a 64
# hex character id, a key, a plain name and a number of at most 10 digits; an
# id may appear on more than one line, and the caller decides which one counts.
# Prints nothing when $1 is missing or is not a regular file (a symlink is not
# one) that can be read.
tc_pending_lines() {
    { [ -f "$1" ] && [ ! -L "$1" ] && [ -r "$1" ]; } || return 0
    awk -F'\t' -v OFS='\t' -v keyre="$KEY_RE" '
        /^#/ || /^[ \t]*$/ { next }
        NF == 4 && length($1) == 64 && $1 !~ /[^0-9a-f]/ && $2 ~ keyre && $3 ~ /^[a-zA-Z0-9][a-zA-Z0-9_.-]*$/ && $4 ~ /^[0-9]+$/ && length($4) <= 10 {
            sub(/^0+/, "", $4); if ($4 == "") $4 = "0"
            print; next
        }
        { bad++; where = where (bad > 1 ? ", " : "") NR }
        END { if (bad) print "BAD", bad, where }' "$1"
}
# <<< tc-docker shared
# The block is carried whole; this monitor has no use for the expected list.
: "$EXPECTED_FILE"

# --------------------------------------------------------------------------
# State file - how many runs in a row each check has failed, and when each
# container with no check was first seen
# --------------------------------------------------------------------------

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

# >>> tc-docker service checks: identical in the Services monitor and the image updater; change them together.
# Builds the checks that apply to a set of containers, and makes one. It prints no result, exits
# nowhere and reads no state: it fills the arrays below and returns codes.
# What the caller gives it:
#   variables   DOCKER (the docker binary), PROBE_TIMEOUT (seconds, one probe), CHECK_PORTS,
#               CHECK_ROUTES and CHECK_SOFTWARE (yes or no)
#   function    tc_svc_left_out ID NAME: returns 0 to leave a container out of the checks (the
#               caller counts it); a caller with nothing to leave out defines it as "return 1"
#   the caller  keeps its own deadline: it calls tc_svc_run for one check at a time
# Use, for any set of containers (a subset is the same call with only those ids):
#   INSPECT_RAW=$(docker inspect --format "$INSPECT_FMT" ID...); tc_svc_load "$(tc_svc_facts "$INSPECT_RAW")"
#   tc_svc_entry; tc_svc_build; then for each index i of CK_KEY: tc_svc_run i
# Results: ORDER (the containers kept) and the C_* arrays by id; CK_KEY, CK_DESC, CK_CLASS, CK_KIND,
# CK_A, CK_B, CK_C (one entry per check); HAS_CHECK by id (1, or skip); notes in BAD_LABELS,
# skipped_count, routes_no_curl, routes_no_entry and ports_no_address; ENTRY_* name the local Traefik.
# tc_svc_run sets PROBE_DETAIL and returns 0 passed, 1 failed, 2 could not be made.

# One record per line, tab-separated, every value JSON-encoded by Docker so
# that nothing in a name, label or address can add a line or a field:
#   C id name image network-mode     L id label-key label-value
#   P id container-port host-ip host-port     N id ip-address
# The template ranges over maps and never addresses a map key.
INSPECT_FMT='C{{"\t"}}{{.Id}}{{"\t"}}{{json .Name}}{{"\t"}}{{json .Config.Image}}{{"\t"}}{{json .HostConfig.NetworkMode}}{{"\n"}}{{range $k, $v := .Config.Labels}}L{{"\t"}}{{$.Id}}{{"\t"}}{{json $k}}{{"\t"}}{{json $v}}{{"\n"}}{{end}}{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}P{{"\t"}}{{$.Id}}{{"\t"}}{{json $p}}{{"\t"}}{{json .HostIp}}{{"\t"}}{{json .HostPort}}{{"\n"}}{{end}}{{end}}{{range $n, $c := .NetworkSettings.Networks}}N{{"\t"}}{{$.Id}}{{"\t"}}{{json $c.IPAddress}}{{"\n"}}{{end}}'

# Decodes and checks every value; a value that is not plain is dropped.
tc_svc_facts() {  # the docker inspect output
    printf '%s\n' "$1" | awk -F '\t' '
    function dec(s,   t) {
        if (s !~ /^".*"$/) return BAD
        t = substr(s, 2, length(s) - 2)
        gsub(/\\u0026/, "\\&", t); gsub(/\\u003c/, "<", t); gsub(/\\u003e/, ">", t)
        gsub(/\\\\/, "\002", t); gsub(/\\"/, "\"", t)
        if (index(t, "\\")) return BAD
        gsub(/\002/, "\\\\", t)
        if (t ~ /[\001-\037]/) return BAD
        return t
    }
    BEGIN { OFS = "\t"; BAD = "\001" }
    $2 !~ /^[0-9a-f]+$/ { next }
    $1 == "C" && NF == 5 {
        name = dec($3); sub(/^\//, "", name)
        if (name !~ /^[a-zA-Z0-9][a-zA-Z0-9_.-]*$/) name = substr($2, 1, 12)
        img = dec($4); if (img == BAD) img = ""
        sub(/@.*/, "", img); n = split(img, a, "/"); b = (n > 0) ? a[n] : ""; sub(/:.*/, "", b); b = tolower(b)
        if (b !~ /^[a-z0-9][a-z0-9_.-]*$/) b = "-"
        print "C", $2, name, b, (dec($5) == "host") ? "host" : "other"
        next
    }
    $1 == "L" && NF == 4 {
        k = dec($3)
        if (k !~ /^(traefik\.enable|traefik\.http\.routers\.[A-Za-z0-9_@-]+\.rule|tc\.check\.(skip|ports|routes|software|http|tcp|exec))$/) next
        v = dec($4); if (v == BAD) v = "\001"
        print "L", $2, k, v
        next
    }
    $1 == "P" && NF == 5 {
        p = dec($3); hip = dec($4); hp = dec($5)
        if (p !~ /^[0-9]+\/tcp$/ || hp !~ /^[0-9]+$/) next
        sub(/\/tcp$/, "", p)
        if (hip !~ /^[0-9a-fA-F.:]*$/) hip = ""
        print "P", $2, p, (hip == "") ? "-" : hip, hp
        next
    }
    $1 == "N" && NF == 3 {
        ip = dec($3)
        if (ip ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print "N", $2, ip
    }'
}

ORDER=()
declare -A C_NAME=() C_IMG=() C_NET=() C_IP=() C_PORTS=() C_PUB=() C_HOSTS=() C_RPATH=()
declare -A C_SKIP=() C_OFF_PORTS=() C_OFF_ROUTES=() C_OFF_SOFTWARE=() C_L_HTTP=() C_L_TCP=() C_L_EXEC=()
BAD_LABELS=""
skipped_count=0

note_bad_label() {  # container name, label key
    case "$BAD_LABELS" in
        *"$1 $2"*) ;;
        *) BAD_LABELS="${BAD_LABELS:+$BAD_LABELS, }$1 $2" ;;
    esac
}
# prints true or false for a label value, or returns 1
label_bool() {
    case "${1,,}" in
        true|yes|1) printf 'true' ;;
        false|no|0) printf 'false' ;;
        *) return 1 ;;
    esac
}
HOST_RE='^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$'
PATH_RE='^/[A-Za-z0-9._~/%?=&+:@,-]{0,200}$'

tc_svc_load() {  # the output of tc_svc_facts
    local f_type f_id f_a f_b f_c l_name l_v r_host r_path
    ORDER=()
    C_NAME=(); C_IMG=(); C_NET=(); C_IP=(); C_PORTS=(); C_PUB=(); C_HOSTS=(); C_RPATH=()
    C_SKIP=(); C_OFF_PORTS=(); C_OFF_ROUTES=(); C_OFF_SOFTWARE=(); C_L_HTTP=(); C_L_TCP=(); C_L_EXEC=()
    BAD_LABELS=""
    while IFS=$'\t' read -r f_type f_id f_a f_b f_c; do
        case "$f_type" in
            C)  tc_svc_left_out "$f_id" "$f_a" && continue
                ORDER+=("$f_id")
                C_NAME["$f_id"]="$f_a"; C_IMG["$f_id"]="$f_b"; C_NET["$f_id"]="$f_c"
                ;;
            N)  [ -n "${C_NAME[$f_id]:-}" ] && [ -z "${C_IP[$f_id]:-}" ] && C_IP["$f_id"]="$f_a" ;;
            P)  [ -n "${C_NAME[$f_id]:-}" ] || continue
                case " ${C_PORTS[$f_id]:-} " in *" $f_a "*) ;; *) C_PORTS["$f_id"]="${C_PORTS[$f_id]:-} $f_a" ;; esac
                C_PUB["$f_id"]="${C_PUB[$f_id]:-} $f_a,$f_b,$f_c"
                ;;
            L)  [ -n "${C_NAME[$f_id]:-}" ] || continue
                l_name="${C_NAME[$f_id]}"
                if [ "$f_b" = $'\001' ]; then note_bad_label "$l_name" "$f_a"; continue; fi
                case "$f_a" in
                    tc.check.skip)
                        l_v="$(label_bool "$f_b")" || { note_bad_label "$l_name" "$f_a"; continue; }
                        [ "$l_v" = true ] && C_SKIP["$f_id"]=1 ;;
                    tc.check.ports|tc.check.routes|tc.check.software)
                        l_v="$(label_bool "$f_b")" || { note_bad_label "$l_name" "$f_a"; continue; }
                        if [ "$l_v" = false ]; then
                            case "$f_a" in
                                tc.check.ports) C_OFF_PORTS["$f_id"]=1 ;;
                                tc.check.routes) C_OFF_ROUTES["$f_id"]=1 ;;
                                *) C_OFF_SOFTWARE["$f_id"]=1 ;;
                            esac
                        fi ;;
                    traefik.enable)
                        [ "${f_b,,}" = false ] && C_OFF_ROUTES["$f_id"]=1 ;;
                    tc.check.http)
                        if [[ "$f_b" =~ $PATH_RE ]] || { [[ "$f_b" =~ ^[0-9]{1,5}/ ]] && [[ "/${f_b#*/}" =~ $PATH_RE ]]; }; then
                            C_L_HTTP["$f_id"]="$f_b"
                        else
                            note_bad_label "$l_name" "$f_a"
                        fi ;;
                    tc.check.tcp)
                        if [[ "${f_b// /}" =~ ^[0-9]{1,5}(,[0-9]{1,5}){0,9}$ ]]; then
                            C_L_TCP["$f_id"]="${f_b// /}"
                        else
                            note_bad_label "$l_name" "$f_a"
                        fi ;;
                    tc.check.exec)
                        if [ -n "$f_b" ] && [ "${#f_b}" -le 500 ]; then
                            C_L_EXEC["$f_id"]="$f_b"
                        else
                            note_bad_label "$l_name" "$f_a"
                        fi ;;
                    traefik.http.routers.*.rule)
                        # Host(`a`) and Host(`a`, `b`); HostRegexp is not a name to ask for.
                        while IFS= read -r r_host; do
                            [[ "$r_host" =~ $HOST_RE ]] || continue
                            case " ${C_HOSTS[$f_id]:-} " in *" $r_host "*) ;; *) C_HOSTS["$f_id"]="${C_HOSTS[$f_id]:-} $r_host" ;; esac
                        done < <(printf '%s\n' "$f_b" | grep -oE 'Host\([^)]*\)' | grep -oE '[`"][^`"]+[`"]' | tr -d '`"')
                        if [ -z "${C_RPATH[$f_id]:-}" ]; then
                            r_path="$(printf '%s\n' "$f_b" | grep -oE 'Path(Prefix)?\([`"][^`"]+[`"]' | head -1 | sed -E 's/^Path(Prefix)?\([`"]//; s/[`"]$//')"
                            [[ "$r_path" =~ $PATH_RE ]] && C_RPATH["$f_id"]="$r_path"
                        fi ;;
                esac ;;
        esac
    done <<< "$1"
}

PROBE_DETAIL=""
CURL="$(command -v curl 2>/dev/null || true)"

tcp_probe() {  # address, port
    timeout -k 1 "$PROBE_TIMEOUT" "${BASH:-bash}" -c 'exec 3<>"/dev/tcp/$1/$2"' tc-probe "$1" "$2" >/dev/null 2>&1
    case $? in
        0) PROBE_DETAIL="accepted a connection"; return 0 ;;
        124|137) PROBE_DETAIL="no answer on $1:$2 within $PROBE_TIMEOUT seconds"; return 1 ;;
        *) PROBE_DETAIL="nothing accepts connections on $1:$2"; return 1 ;;
    esac
}
http_probe() {  # url, host:port:address for --resolve or empty, lenient|strict
    local code rc
    if [ -n "$2" ]; then
        code="$(timeout -k 2 "$((PROBE_TIMEOUT + 2))" "$CURL" -sS -k -o /dev/null -w '%{http_code}' --max-time "$PROBE_TIMEOUT" --resolve "$2" "$1" 2>/dev/null)"; rc=$?
    else
        code="$(timeout -k 2 "$((PROBE_TIMEOUT + 2))" "$CURL" -sS -k -o /dev/null -w '%{http_code}' --max-time "$PROBE_TIMEOUT" "$1" 2>/dev/null)"; rc=$?
    fi
    [[ "$code" =~ ^[0-9]{3}$ ]] || code=000
    if [ "$rc" -ne 0 ] || [ "$code" = 000 ]; then
        PROBE_DETAIL="no HTTP answer within $PROBE_TIMEOUT seconds"
        [ "$rc" -eq 7 ] && PROBE_DETAIL="connection refused"
        return 1
    fi
    PROBE_DETAIL="HTTP $code"
    [ "$code" -ge 500 ] && return 1
    [ "$3" = strict ] && [ "$code" -ge 400 ] && return 1
    return 0
}
exec_probe() {  # container id, shell command, known|label
    local rc
    timeout -k 2 "$PROBE_TIMEOUT" "$DOCKER" exec "$1" sh -c "$2" </dev/null >/dev/null 2>&1
    rc=$?
    case "$rc" in
        0) PROBE_DETAIL="exit 0"; return 0 ;;
        124|137) PROBE_DETAIL="no answer within $PROBE_TIMEOUT seconds"; return 1 ;;
        126|127)
            PROBE_DETAIL="the command could not be run in the container"
            [ "$3" = known ] && return 2
            return 1 ;;
        *) PROBE_DETAIL="the command failed (exit $rc)"; return 1 ;;
    esac
}


ENTRY_SCHEME=""; ENTRY_ADDR=""; ENTRY_PORT=""; ENTRY_FROM=""
tc_svc_entry() {  # the local Traefik, where a router's hostname is asked for
    local c_id e_https e_http pub p_c p_hip p_hp
    ENTRY_SCHEME=""; ENTRY_ADDR=""; ENTRY_PORT=""; ENTRY_FROM=""
    for c_id in ${ORDER[@]+"${ORDER[@]}"}; do
        [ "${C_IMG[$c_id]}" = traefik ] || continue
        e_https=""; e_http=""
        for pub in ${C_PUB[$c_id]:-}; do
            IFS=, read -r p_c p_hip p_hp <<< "$pub"
            case "$p_hip" in -|0.0.0.0|::|'') p_hip=127.0.0.1 ;; *:*) continue ;; esac
            if [ "$p_hp" = 443 ] || { [ "$p_c" = 443 ] && [ -z "$e_https" ]; }; then e_https="$p_hip $p_hp"; fi
            if [ "$p_hp" = 80 ] || { [ "$p_c" = 80 ] && [ -z "$e_http" ]; }; then e_http="$p_hip $p_hp"; fi
        done
        if [ -z "$e_https$e_http" ] && [ "${C_NET[$c_id]}" = host ]; then
            if tcp_probe 127.0.0.1 443; then e_https="127.0.0.1 443"
            elif tcp_probe 127.0.0.1 80; then e_http="127.0.0.1 80"; fi
        fi
        if [ -n "$e_https" ]; then ENTRY_SCHEME=https; read -r ENTRY_ADDR ENTRY_PORT <<< "$e_https"
        elif [ -n "$e_http" ]; then ENTRY_SCHEME=http; read -r ENTRY_ADDR ENTRY_PORT <<< "$e_http"
        else continue; fi
        ENTRY_FROM="${C_NAME[$c_id]}"
        break
    done
}

CK_KEY=(); CK_DESC=(); CK_CLASS=(); CK_KIND=(); CK_A=(); CK_B=(); CK_C=()
declare -A HAS_CHECK=()
routes_no_curl=0
routes_no_entry=0
ports_no_address=0

add_check() {  # container id, class, kind, short description, a, b, c
    local key="${C_NAME[$1]}|$2:$4"
    key="${key//[^A-Za-z0-9_.:\/|-]/_}"
    CK_KEY+=("${key:0:250}"); CK_DESC+=("${C_NAME[$1]} $4"); CK_CLASS+=("$2"); CK_KIND+=("$3")
    CK_A+=("$5"); CK_B+=("$6"); CK_C+=("$7")
    HAS_CHECK["$1"]=1
}

tc_svc_build() {  # which checks apply to which container
    local c_id c_ip c_port r_host r_path
    CK_KEY=(); CK_DESC=(); CK_CLASS=(); CK_KIND=(); CK_A=(); CK_B=(); CK_C=()
    HAS_CHECK=(); skipped_count=0; routes_no_curl=0; routes_no_entry=0; ports_no_address=0
    for c_id in ${ORDER[@]+"${ORDER[@]}"}; do
        if [ -n "${C_SKIP[$c_id]:-}" ]; then skipped_count=$((skipped_count + 1)); HAS_CHECK["$c_id"]=skip; continue; fi
        c_ip="${C_IP[$c_id]:-}"

        # Published ports, asked on the container's own address: Docker's port
        # forwarder accepts a connection on the host side whatever the container does.
        if [ "$CHECK_PORTS" = yes ] && [ -z "${C_OFF_PORTS[$c_id]:-}" ]; then
            for c_port in ${C_PORTS[$c_id]:-}; do
                if [ -n "$c_ip" ]; then
                    add_check "$c_id" port tcp "port $c_port" "$c_ip" "$c_port" ""
                else
                    ports_no_address=$((ports_no_address + 1))
                fi
            done
        fi

        # Traefik routes, asked through the local Traefik by hostname.
        if [ "$CHECK_ROUTES" = yes ] && [ -z "${C_OFF_ROUTES[$c_id]:-}" ] && [ -n "${C_HOSTS[$c_id]:-}" ]; then
            r_path="${C_RPATH[$c_id]:-/}"
            case "${C_L_HTTP[$c_id]:-}" in /*) r_path="${C_L_HTTP[$c_id]}" ;; esac
            for r_host in ${C_HOSTS[$c_id]}; do
                if [ -z "$CURL" ]; then routes_no_curl=$((routes_no_curl + 1))
                elif [ -z "$ENTRY_SCHEME" ]; then routes_no_entry=$((routes_no_entry + 1))
                else
                    add_check "$c_id" route http "route $r_host$r_path" \
                        "$ENTRY_SCHEME://$r_host:$ENTRY_PORT$r_path" "$r_host:$ENTRY_PORT:$ENTRY_ADDR" lenient
                fi
            done
        fi

        # Software recognised by the last part of the image name.
        if [ "$CHECK_SOFTWARE" = yes ] && [ -z "${C_OFF_SOFTWARE[$c_id]:-}" ]; then
            case "${C_IMG[$c_id]}" in
                postgres|postgresql|postgis|timescaledb|pgvector|pg-gvm)
                    add_check "$c_id" software exec "PostgreSQL (pg_isready)" "$c_id" 'pg_isready -q' known ;;
                mysql|mariadb|percona|percona-server)
                    add_check "$c_id" software exec "MySQL/MariaDB (ping)" "$c_id" \
                        'if command -v mariadb-admin >/dev/null 2>&1; then mariadb-admin ping; elif command -v mysqladmin >/dev/null 2>&1; then mysqladmin ping; else exit 127; fi' known ;;
                redis|valkey|keydb)
                    add_check "$c_id" software exec "Redis (ping)" "$c_id" \
                        'for c in redis-cli valkey-cli keydb-cli; do if command -v "$c" >/dev/null 2>&1; then case "$("$c" ping 2>&1)" in *PONG*|*NOAUTH*) exit 0 ;; *) exit 1 ;; esac; fi; done; exit 127' known ;;
                mongo|mongodb|mongodb-community-server)
                    add_check "$c_id" software exec "MongoDB (ping)" "$c_id" \
                        'for c in mongosh mongo; do if command -v "$c" >/dev/null 2>&1; then exec "$c" --quiet --eval "quit(db.adminCommand({ping:1}).ok ? 0 : 1)"; fi; done; exit 127' known ;;
                influxdb)
                    if [ -n "$CURL" ] && [ -n "$c_ip" ]; then
                        add_check "$c_id" software http "InfluxDB (/ping)" "http://$c_ip:8086/ping" "" strict
                    fi ;;
                grafana|grafana-oss|grafana-enterprise)
                    if [ -n "$CURL" ] && [ -n "$c_ip" ]; then
                        add_check "$c_id" software http "Grafana (/api/health)" "http://$c_ip:3000/api/health" "" strict
                    fi ;;
            esac
        fi

        # Checks a tc.check.* label asks for.
        if [ -n "${C_L_TCP[$c_id]:-}" ]; then
            if [ -n "$c_ip" ]; then
                for c_port in ${C_L_TCP[$c_id]//,/ }; do
                    add_check "$c_id" label tcp "tcp $c_port" "$c_ip" "$c_port" ""
                done
            else
                note_bad_label "${C_NAME[$c_id]}" "tc.check.tcp (the container has no address of its own)"
            fi
        fi
        case "${C_L_HTTP[$c_id]:-}" in
            [0-9]*)
                if [ -z "$CURL" ]; then routes_no_curl=$((routes_no_curl + 1))
                elif [ -n "$c_ip" ]; then
                    add_check "$c_id" label http "http ${C_L_HTTP[$c_id]}" "http://$c_ip:${C_L_HTTP[$c_id]%%/*}/${C_L_HTTP[$c_id]#*/}" "" lenient
                else
                    note_bad_label "${C_NAME[$c_id]}" "tc.check.http (the container has no address of its own)"
                fi ;;
        esac
        if [ -n "${C_L_EXEC[$c_id]:-}" ]; then
            add_check "$c_id" label exec "exec" "$c_id" "${C_L_EXEC[$c_id]}" label
        fi
    done
}

tc_svc_run() {  # index
    case "${CK_KIND[$1]}" in
        tcp) tcp_probe "${CK_A[$1]}" "${CK_B[$1]}" ;;
        http) http_probe "${CK_A[$1]}" "${CK_B[$1]}" "${CK_C[$1]}" ;;
        exec) exec_probe "${CK_A[$1]}" "${CK_B[$1]}" "${CK_C[$1]}" ;;
        *) PROBE_DETAIL="unknown check"; return 2 ;;
    esac
}
# <<< tc-docker service checks

NOW_EPOCH="$(date +%s)"

declare -A PREV_STREAK=() SEEN_FIRST=() SEEN_LAST=()
STATE_NOTE=""

# Only well-formed lines are trusted. Two kinds, told apart by field count:
#   check key, streak, epoch                    (all version 2 wrote)
#   "seen", container key, first seen, last seen
prev_epoch=0
while IFS=$'\t' read -r s_key s_streak s_epoch s_extra; do
    if [ "${s_key:-}" = seen ] && [ -n "${s_extra:-}" ]; then
        [[ "${s_streak:-}" =~ $KEY_RE ]] && [[ "${s_epoch:-}" =~ ^[0-9]{1,12}$ ]] && [[ "$s_extra" =~ ^[0-9]{1,12}$ ]] || continue
        [ -z "${SEEN_FIRST[$s_streak]+x}" ] || continue
        SEEN_FIRST["$s_streak"]="$((10#$s_epoch))"; SEEN_LAST["$s_streak"]="$((10#$s_extra))"
        continue
    fi
    [ -z "${s_extra:-}" ] || continue
    [[ "${s_key:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_.:/|-]{0,250}$ ]] || continue
    [[ "${s_streak:-}" =~ ^[0-9]{1,4}$ ]] && [[ "${s_epoch:-}" =~ ^[0-9]{1,12}$ ]] || continue
    [ -z "${PREV_STREAK[$s_key]+x}" ] || continue
    PREV_STREAK["$s_key"]="$((10#$s_streak))"
    [ "$((10#$s_epoch))" -gt "$prev_epoch" ] && prev_epoch="$((10#$s_epoch))"
done < <(tc_state_read "$STATE_NAME")

# A previous run long ago (or a clock that went backwards) is not continued.
if [ "${#PREV_STREAK[@]}" -gt 0 ]; then
    prev_age=$(( NOW_EPOCH - prev_epoch ))
    if [ "$prev_age" -gt "$BASELINE_MAX_AGE" ] || [ "$prev_age" -lt -3600 ]; then
        STATE_NOTE="; failure counts start again (the previous run was not within the last $(( BASELINE_MAX_AGE / 3600 )) h)"
        PREV_STREAK=()
    fi
fi

# Saves the failure streaks given, and the first-seen times of every container
# seen in the last SEEN_KEEP_DAYS days. Returns 1, with the reason in
# TC_STATE_WHY, when they could not be saved.
save_state() {  # the streak lines
    local k out="$1"
    if [ "${#SEEN_FIRST[@]}" -gt 0 ]; then
        for k in "${!SEEN_FIRST[@]}"; do
            [ "$(( NOW_EPOCH - ${SEEN_LAST[$k]} ))" -le "$(( SEEN_KEEP_DAYS * 86400 ))" ] || continue
            out="${out}seen"$'\t'"${k}"$'\t'"${SEEN_FIRST[$k]}"$'\t'"${SEEN_LAST[$k]}"$'\n'
        done
    fi
    tc_state_write "$STATE_NAME" "$out"
}

# --------------------------------------------------------------------------
# The running containers, in two docker commands whatever their number
# --------------------------------------------------------------------------

IDS_RAW="$(dk ps -q --no-trunc 2>/dev/null)"
case $? in
    0) ;;
    124|137) docker_hung "docker ps" ;;
    *) die_cannot_run "Docker did not return its container list (docker ps failed)" ;;
esac
IDS=()
while IFS= read -r one_id; do
    [[ "$one_id" =~ ^[0-9a-f]{12,64}$ ]] && IDS+=("$one_id")
done <<< "$IDS_RAW"

if [ "${#IDS[@]}" -eq 0 ]; then
    save_state "" || STATE_NOTE="${STATE_NOTE}; state not saved ($TC_STATE_WHY)"
    emit 0 "No containers running; nothing to check${STATE_NOTE}"
fi


INSPECT_RAW=""
inspect_ok=0
for _ in 1 2 3; do
    INSPECT_RAW="$(dk inspect --format "$INSPECT_FMT" "${IDS[@]}" 2>/dev/null)"
    case $? in
        0) inspect_ok=1; break ;;
        124|137) docker_hung "docker inspect" ;;
    esac
    # A container removed since docker ps fails the whole call: list again.
    sleep 1
    IDS_RAW="$(dk ps -q --no-trunc 2>/dev/null)"
    case $? in 124|137) docker_hung "docker ps" ;; esac
    IDS=()
    while IFS= read -r one_id; do
        [[ "$one_id" =~ ^[0-9a-f]{12,64}$ ]] && IDS+=("$one_id")
    done <<< "$IDS_RAW"
    if [ "${#IDS[@]}" -eq 0 ]; then
        save_state "" || STATE_NOTE="${STATE_NOTE}; state not saved ($TC_STATE_WHY)"
        emit 0 "No containers running; nothing to check${STATE_NOTE}"
    fi
done
[ "$inspect_ok" -eq 1 ] || die_cannot_run "Docker did not return its container list (docker inspect failed on three tries)"

# Each container's key, worked out the way the other Docker components do.
# Without the keys the checks are still made: no container matches the ignore
# file, and every container with no check is new.
KEY_NOTE=""
KEY_ROWS="$(bounded "$(declare -f tc_containers)"$'\n''DOCKER=$1; tc_containers' "$DOCKER")"
case $? in
    0) ;;
    124|137) docker_hung "Listing the containers' keys (docker ps, docker inspect)" ;;
    *)  KEY_ROWS=""
        KEY_NOTE="; the containers' keys could not be listed, so none is left out by the host's ignore list and every one with no check is named" ;;
esac
declare -A C_KEY=()
while IFS=$'\t' read -r k_id k_key _; do
    [ -n "$k_id" ] && C_KEY["$k_id"]="$k_key"
done <<< "$KEY_ROWS"

# The ignore file is read only when it is a regular file (not a symlink) owned
# by root. Otherwise the run carries on without it and the status says so.
IGNORE_ON=0; IGNORE_NOTE=""
if [ "$USE_IGNORE" = yes ] && { [ -e "$IGNORE_FILE" ] || [ -L "$IGNORE_FILE" ]; }; then
    if [ -f "$IGNORE_FILE" ] && [ ! -L "$IGNORE_FILE" ] && [ "$(stat -c %u -- "$IGNORE_FILE" 2>/dev/null)" = "0" ]; then
        IGNORE_ON=1
    else
        IGNORE_NOTE="; $IGNORE_FILE not read (it is not a regular file owned by root), so no container is left out by it"
    fi
fi

FACTS="$(tc_svc_facts "$INSPECT_RAW")"

excluded_count=0
ignored_count=0

# Leaves out a container usrExclude or the host's ignore list names; counts it.
tc_svc_left_out() {  # id, name
    if [ -n "$EXCLUDE_PATTERN" ] && printf '%s' "$2" | grep -Eq -- "$EXCLUDE_PATTERN" 2>/dev/null; then
        excluded_count=$((excluded_count + 1))
        return 0
    fi
    # An unreadable key is matched against nothing, as in the Containers monitor.
    if [ "$IGNORE_ON" -eq 1 ] && [[ "${C_KEY[$1]:-}" =~ $KEY_RE ]] && tc_ignored "${C_KEY[$1]}"; then
        ignored_count=$((ignored_count + 1))
        return 0
    fi
    return 1
}

tc_svc_load "$FACTS"
tc_svc_entry

# --------------------------------------------------------------------------
# Which checks apply to which container
# --------------------------------------------------------------------------

tc_svc_build

# --------------------------------------------------------------------------
# Make the checks. A failure is tried once more before it counts.
# --------------------------------------------------------------------------

total="${#CK_KEY[@]}"
passed=0; deferred=0
n_port=0; n_route=0; n_software=0; n_label=0
UNAVAILABLE=""
NEW_STATE=""
FAIL_IDX=(); FAIL_DETAIL=(); FAIL_STREAK=()

i=0
while [ "$i" -lt "$total" ]; do
    key="${CK_KEY[$i]}"
    prev="${PREV_STREAK[$key]:-0}"
    if [ "$(date +%s)" -ge "$PROBE_DEADLINE" ]; then
        deferred=$((deferred + 1))
        [ "$prev" -gt 0 ] && NEW_STATE="${NEW_STATE}${key}"$'\t'"${prev}"$'\t'"${NOW_EPOCH}"$'\n'
        i=$((i + 1)); continue
    fi
    tc_svc_run "$i"; rc=$?
    if [ "$rc" -eq 1 ] && [ "$(date +%s)" -lt "$PROBE_DEADLINE" ]; then
        sleep 1
        tc_svc_run "$i"; rc=$?
    fi
    case "$rc" in
        0)  passed=$((passed + 1))
            case "${CK_CLASS[$i]}" in
                port) n_port=$((n_port + 1)) ;; route) n_route=$((n_route + 1)) ;;
                software) n_software=$((n_software + 1)) ;; *) n_label=$((n_label + 1)) ;;
            esac ;;
        2)  UNAVAILABLE="${UNAVAILABLE:+$UNAVAILABLE, }${CK_DESC[$i]}" ;;
        *)  streak=$((prev + 1)); [ "$streak" -gt 9999 ] && streak=9999
            FAIL_IDX+=("$i"); FAIL_DETAIL+=("$PROBE_DETAIL"); FAIL_STREAK+=("$streak")
            NEW_STATE="${NEW_STATE}${key}"$'\t'"${streak}"$'\t'"${NOW_EPOCH}"$'\n' ;;
    esac
    i=$((i + 1))
done

# The containers no check applies to. One is new, and named in the status, for
# NAME_DAYS days after its key was first seen (a recreated container keeps its
# key). One whose key is not plain is always new.
NOCHECK=(); NOCHECK_NEW=()
for c_id in ${ORDER[@]+"${ORDER[@]}"}; do
    [ -z "${HAS_CHECK[$c_id]:-}" ] || continue
    NOCHECK+=("${C_NAME[$c_id]}")
    c_key="${C_KEY[$c_id]:-}"
    if [[ "$c_key" =~ $KEY_RE ]]; then
        [ -n "${SEEN_FIRST[$c_key]:-}" ] || SEEN_FIRST["$c_key"]="$NOW_EPOCH"
        SEEN_LAST["$c_key"]="$NOW_EPOCH"
        [ "$(( NOW_EPOCH - ${SEEN_FIRST[$c_key]} ))" -lt "$(( NAME_DAYS * 86400 ))" ] || continue
    fi
    NOCHECK_NEW+=("${C_NAME[$c_id]}")
done

# Without saved state a failure could never be seen twice in a row, so every
# failure counts at once; and no container could ever stop being new, so they
# are all named, as with usrNoCheckNameDays 0.
NEED="$CONSECUTIVE"
if ! save_state "$NEW_STATE"; then
    STATE_NOTE="${STATE_NOTE}; state not saved ($TC_STATE_WHY), so a failing check alerts on its first run"
    [ "$NAME_DAYS" -gt 0 ] && STATE_NOTE="${STATE_NOTE} and every container with no check is named"
    NEED=1; NAME_DAYS=0
fi

# --------------------------------------------------------------------------
# Result
# --------------------------------------------------------------------------

join_some() {  # prints up to 6 of its arguments, "; " between them, then how many more
    local out="" n=0 a
    for a in "$@"; do
        n=$((n + 1))
        [ "$n" -le 6 ] && out="${out:+$out; }$a"
    done
    [ "$n" -gt 6 ] && out="$out; and $((n - 6)) more"
    printf '%s' "$out"
}

ALERTING=(); PENDING=()
j=0
while [ "$j" -lt "${#FAIL_IDX[@]}" ]; do
    line="${CK_DESC[${FAIL_IDX[$j]}]}: ${FAIL_DETAIL[$j]}"
    if [ "${FAIL_STREAK[$j]}" -ge "$NEED" ]; then
        ALERTING+=("$line")
        diag "FAILING      $line (failed ${FAIL_STREAK[$j]} run(s) in a row)"
    else
        PENDING+=("$line")
        diag "not yet      $line (failed ${FAIL_STREAK[$j]} of the $NEED run(s) in a row that alert)"
    fi
    j=$((j + 1))
done

NOTES=""
[ "$deferred" -gt 0 ] && NOTES="${NOTES}; $deferred check(s) not reached inside $PROBE_WINDOW seconds, left for the next run"
[ -n "$UNAVAILABLE" ] && NOTES="${NOTES}; could not be made, its tool is not in the container: $UNAVAILABLE"
[ "$routes_no_entry" -gt 0 ] && NOTES="${NOTES}; $routes_no_entry route(s) not checked, no running Traefik container with a published port 443 or 80 was found"
[ "$routes_no_curl" -gt 0 ] && NOTES="${NOTES}; $routes_no_curl HTTP check(s) not made, curl is not installed on this host"
[ "$ports_no_address" -gt 0 ] && NOTES="${NOTES}; $ports_no_address published port(s) not checked, the container has no address of its own"
[ -n "$BAD_LABELS" ] && NOTES="${NOTES}; label not understood and ignored: $BAD_LABELS"
left_out=$((excluded_count + ignored_count + skipped_count))
if [ "$left_out" -gt 0 ]; then
    left_how=""
    [ "$excluded_count" -gt 0 ] && left_how="$excluded_count by usrExclude"
    [ "$ignored_count" -gt 0 ] && left_how="${left_how:+$left_how, }$ignored_count by the host's ignore list"
    [ "$skipped_count" -gt 0 ] && left_how="${left_how:+$left_how, }$skipped_count by tc.check.skip"
    NOTES="${NOTES}; $left_out container(s) left out ($left_how)"
fi
NOTES="${NOTES}${KEY_NOTE}${IGNORE_NOTE}${STATE_NOTE}"
# Last: a healthy run prints no diagnostic, so this is the only place the names
# show. If the list is long, the status limit cuts it, not the notes above.
if [ "${#NOCHECK[@]}" -gt 0 ]; then
    NOTES="${NOTES}; no check applies to ${#NOCHECK[@]} container(s)"
    if [ "$NAME_DAYS" -eq 0 ]; then
        nocheck_list="$(printf '; %s' "${NOCHECK[@]}")"
        NOTES="${NOTES}: ${nocheck_list#; }"
    elif [ "${#NOCHECK_NEW[@]}" -gt 0 ]; then
        nocheck_list="$(printf '; %s' "${NOCHECK_NEW[@]}")"
        NOTES="${NOTES} (${#NOCHECK_NEW[@]} new: ${nocheck_list#; })"
    fi
fi

COUNTS="$n_port port, $n_route route, $n_software software, $n_label label"

if [ "${#ALERTING[@]}" -gt 0 ]; then
    diag ""
    diag "Checks made: $total on ${#ORDER[@]} running container(s); $passed passed ($COUNTS). A failure alerts after $NEED run(s) in a row; each check is tried twice a run, $PROBE_TIMEOUT seconds a try."
    if [ -n "$ENTRY_SCHEME" ]; then
        diag "Routes are asked through Traefik container '$ENTRY_FROM' at $ENTRY_SCHEME://$ENTRY_ADDR:$ENTRY_PORT, by hostname. A route fails on no answer or an HTTP 5xx."
    fi
    diag "A published port is asked on the container's own address, not the host's. A software probe runs inside the container with docker exec."
    diag "To change one container's checks, set labels on it: tc.check.skip=true, tc.check.ports=false, tc.check.routes=false, tc.check.software=false, tc.check.http=/path, tc.check.tcp=PORT, tc.check.exec=COMMAND."
    msg="${#ALERTING[@]} service check(s) failing: $(join_some "${ALERTING[@]}")"
    [ "${#PENDING[@]}" -gt 0 ] && msg="$msg; failing, not yet alerting: $(join_some "${PENDING[@]}")"
    emit 1 "$msg; $passed of $total passed${NOTES}"
fi

if [ "$total" -eq 0 ]; then
    emit 0 "No service check applies to the ${#ORDER[@]} running container(s)${NOTES}"
fi
if [ "${#PENDING[@]}" -gt 0 ]; then
    emit 0 "$passed of $total service check(s) passed ($COUNTS); failing, not yet alerting (alerts after $NEED runs in a row): $(join_some "${PENDING[@]}")${NOTES}"
fi
emit 0 "All $passed service check(s) passed on ${#ORDER[@]} container(s) ($COUNTS)${NOTES}"
