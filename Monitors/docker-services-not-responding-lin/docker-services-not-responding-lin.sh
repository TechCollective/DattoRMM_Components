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
# Changes on the host: one file, its own state,
# /var/lib/tc-docker/service-checks.tsv (the directory is created root-only
# when missing). It changes no container, image or daemon setting and never
# starts a stopped Docker. Its network calls go to this host's own containers
# and to the local Traefik only. A software probe, and a tc.check.exec label,
# runs one command inside the container with docker exec.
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

# >>> tc-docker result: identical in the Containers, Health, Images and Services monitors; change them together.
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

CONSECUTIVE="${CONSECUTIVE//[[:space:]]/}"
PROBE_TIMEOUT="${PROBE_TIMEOUT//[[:space:]]/}"
case "$CONSECUTIVE" in ''|*[!0-9]*) die_cannot_run "usrConsecutive must be a whole number from 1 to 10, got '${usrConsecutive:-}'" ;; esac
case "$PROBE_TIMEOUT" in ''|*[!0-9]*) die_cannot_run "usrProbeTimeout must be a whole number of seconds from 1 to 10, got '${usrProbeTimeout:-}'" ;; esac
[ "${#CONSECUTIVE}" -le 3 ] && [ "$((10#$CONSECUTIVE))" -ge 1 ] && [ "$((10#$CONSECUTIVE))" -le 10 ] \
    || die_cannot_run "usrConsecutive must be a whole number from 1 to 10, got '${usrConsecutive:-}'"
[ "${#PROBE_TIMEOUT}" -le 3 ] && [ "$((10#$PROBE_TIMEOUT))" -ge 1 ] && [ "$((10#$PROBE_TIMEOUT))" -le 10 ] \
    || die_cannot_run "usrProbeTimeout must be a whole number of seconds from 1 to 10, got '${usrProbeTimeout:-}'"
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

# >>> tc-docker bounded: identical in the Containers, Health, Images and Services monitors; change them together.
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
# State file - how many runs in a row each check has failed
# --------------------------------------------------------------------------

# >>> tc-docker state: identical in the prune and in the Containers, Health, Images and Services monitors; change them together.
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

# >>> tc-docker monitor state: identical in the Health, Images and Services monitors; change them together.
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

NOW_EPOCH="$(date +%s)"

declare -A PREV_STREAK=()
STATE_NOTE=""

# Only well-formed lines are trusted: check key, streak, epoch.
prev_epoch=0
while IFS=$'\t' read -r s_key s_streak s_epoch s_extra; do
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

# Saves the failure streaks. Returns 1, with the reason in TC_STATE_WHY, when
# they could not be saved.
save_state() {  # content
    tc_state_write "$STATE_NAME" "$1"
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

# One record per line, tab-separated, every value JSON-encoded by Docker so
# that nothing in a name, label or address can add a line or a field:
#   C id name image network-mode     L id label-key label-value
#   P id container-port host-ip host-port     N id ip-address
# The template ranges over maps and never addresses a map key.
INSPECT_FMT='C{{"\t"}}{{.Id}}{{"\t"}}{{json .Name}}{{"\t"}}{{json .Config.Image}}{{"\t"}}{{json .HostConfig.NetworkMode}}{{"\n"}}{{range $k, $v := .Config.Labels}}L{{"\t"}}{{$.Id}}{{"\t"}}{{json $k}}{{"\t"}}{{json $v}}{{"\n"}}{{end}}{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}P{{"\t"}}{{$.Id}}{{"\t"}}{{json $p}}{{"\t"}}{{json .HostIp}}{{"\t"}}{{json .HostPort}}{{"\n"}}{{end}}{{end}}{{range $n, $c := .NetworkSettings.Networks}}N{{"\t"}}{{$.Id}}{{"\t"}}{{json $c.IPAddress}}{{"\n"}}{{end}}'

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

# Decodes and checks every value; a value that is not plain is dropped.
FACTS="$(printf '%s\n' "$INSPECT_RAW" | awk -F '\t' '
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
    }')"

ORDER=()
declare -A C_NAME=() C_IMG=() C_NET=() C_IP=() C_PORTS=() C_PUB=() C_HOSTS=() C_RPATH=()
declare -A C_SKIP=() C_OFF_PORTS=() C_OFF_ROUTES=() C_OFF_SOFTWARE=() C_L_HTTP=() C_L_TCP=() C_L_EXEC=()
BAD_LABELS=""
excluded_count=0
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

while IFS=$'\t' read -r f_type f_id f_a f_b f_c; do
    case "$f_type" in
        C)  if [ -n "$EXCLUDE_PATTERN" ] && printf '%s' "$f_a" | grep -Eq -- "$EXCLUDE_PATTERN" 2>/dev/null; then
                excluded_count=$((excluded_count + 1))
                continue
            fi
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
done <<< "$FACTS"

# --------------------------------------------------------------------------
# The probes. Each sets PROBE_DETAIL and returns 0 passed, 1 failed, 2 could
# not be made (the tool it needs is not in the container).
# --------------------------------------------------------------------------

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

# --------------------------------------------------------------------------
# The local Traefik: where a router's hostname is asked for
# --------------------------------------------------------------------------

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

# --------------------------------------------------------------------------
# Which checks apply to which container
# --------------------------------------------------------------------------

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

# --------------------------------------------------------------------------
# Make the checks. A failure is tried once more before it counts.
# --------------------------------------------------------------------------

run_check() {  # index
    case "${CK_KIND[$1]}" in
        tcp) tcp_probe "${CK_A[$1]}" "${CK_B[$1]}" ;;
        http) http_probe "${CK_A[$1]}" "${CK_B[$1]}" "${CK_C[$1]}" ;;
        exec) exec_probe "${CK_A[$1]}" "${CK_B[$1]}" "${CK_C[$1]}" ;;
        *) PROBE_DETAIL="unknown check"; return 2 ;;
    esac
}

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
    run_check "$i"; rc=$?
    if [ "$rc" -eq 1 ] && [ "$(date +%s)" -lt "$PROBE_DEADLINE" ]; then
        sleep 1
        run_check "$i"; rc=$?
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

# Without saved state a failure could never be seen twice in a row, so every
# failure counts at once.
NEED="$CONSECUTIVE"
if ! save_state "$NEW_STATE"; then
    STATE_NOTE="${STATE_NOTE}; state not saved ($TC_STATE_WHY), so a failing check alerts on its first run"
    NEED=1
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

NOCHECK=()
for c_id in ${ORDER[@]+"${ORDER[@]}"}; do
    [ -n "${HAS_CHECK[$c_id]:-}" ] || NOCHECK+=("${C_NAME[$c_id]}")
done

NOTES=""
[ "$deferred" -gt 0 ] && NOTES="${NOTES}; $deferred check(s) not reached inside $PROBE_WINDOW seconds, left for the next run"
[ -n "$UNAVAILABLE" ] && NOTES="${NOTES}; could not be made, its tool is not in the container: $UNAVAILABLE"
[ "$routes_no_entry" -gt 0 ] && NOTES="${NOTES}; $routes_no_entry route(s) not checked, no running Traefik container with a published port 443 or 80 was found"
[ "$routes_no_curl" -gt 0 ] && NOTES="${NOTES}; $routes_no_curl HTTP check(s) not made, curl is not installed on this host"
[ "$ports_no_address" -gt 0 ] && NOTES="${NOTES}; $ports_no_address published port(s) not checked, the container has no address of its own"
[ -n "$BAD_LABELS" ] && NOTES="${NOTES}; label not understood and ignored: $BAD_LABELS"
[ "$((excluded_count + skipped_count))" -gt 0 ] && NOTES="${NOTES}; $((excluded_count + skipped_count)) container(s) left out by usrExclude or tc.check.skip"
NOTES="${NOTES}${STATE_NOTE}"
# Last, and every name: a healthy run prints no diagnostic, so this is the only
# place the list shows. If it is long, the status limit cuts it, not the notes above.
if [ "${#NOCHECK[@]}" -gt 0 ]; then
    nocheck_list="$(printf '; %s' "${NOCHECK[@]}")"
    NOTES="${NOTES}; no check applies to ${#NOCHECK[@]} container(s): ${nocheck_list#; }"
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
