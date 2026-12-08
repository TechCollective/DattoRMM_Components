#!/bin/bash
# Docker - Newer Image Versions Available [Lin]
#
# Datto RMM custom monitor. Runs as root. Safe to assign to every Linux device.
# For every running container whose image reference is a version tag (3.5,
# v7.6.0, 16-alpine) or a digest, it asks the registry which newer versions of
# the same shape exist, and reports the newest patch, minor and major. By
# default it only reports; usrNewerVersionAction can make it alert. It never
# pulls and never changes a tag.
#
# Changes on the host: one file, its cache of registry tag lists,
# /var/lib/tc-docker/image-tags.tsv (the directory is created root-only when
# missing), and a scratch directory from mktemp -d, removed on every way out.
# Its only network calls are HTTPS requests to the image registries (curl, with
# the host's own docker login), cached for usrTagCacheDays.
#
# Result: exit 0 healthy, exit 1 alert; one result block on every way out.
#   1  usrNewerVersionAction is Alert and a newer version at or above
#      usrNewerVersionAlertOn exists; Docker unreachable, not answering within
#      DOCKER_TIMEOUT seconds or not returning its container list; an invalid
#      input variable or a missing tool; the script stopped unexpectedly
#   0  everything else (Docker not installed or stopped, nothing newer, images
#      not comparable, curl missing, registry rate limited), named in the status
#
# Every outcome, the input variables, the labels, the cache file's format and
# how registry load is kept low:
# https://github.com/TechCollective/DattoRMM_Components/tree/main/Monitors/docker-newer-image-versions-available-lin

# shellcheck disable=SC2034  # the tc-docker shared block names files this monitor does not read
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

# The scratch directory of a run, made further down and removed on every way
# out. Set here, before anything can exit, and under a name of its own.
SCRATCH=""
tc_cleanup() { [ -z "$SCRATCH" ] || rm -rf -- "$SCRATCH" 2>/dev/null; return 0; }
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
# No registry request starts later than this many seconds after the start, and
# each ends within CURL_MAX seconds, so the result is out inside 100 seconds on
# every path. The component's Datto timeout is 120.
RUN_LIMIT=75
CURL_MAX=20
STATE_NAME="image-tags.tsv"
# A cached tag list is used in place of a failed lookup only while it is younger
# than this many days.
STALE_USE_DAYS=30

# ---------------------------------------------------------------- inputs

trim() { local v="$1"; v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"; printf '%s' "$v"; }

ACTION="$(trim "${usrNewerVersionAction-Warn}")";      [ -n "$ACTION" ] || ACTION=Warn
ALERT_ON="$(trim "${usrNewerVersionAlertOn-Minor}")";  [ -n "$ALERT_ON" ] || ALERT_ON=Minor
CACHE_DAYS="$(trim "${usrTagCacheDays-7}")";           [ -n "$CACHE_DAYS" ] || CACHE_DAYS=7

shown() { printf '%s' "$1" | tr -cd '[:print:]' | cut -c1-40; }
case "${ACTION,,}" in warn|alert|ignore) ACTION="${ACTION,,}" ;; *) emit 1 "Check could not run: usrNewerVersionAction must be Warn, Alert or Ignore (got '$(shown "$ACTION")')" ;; esac
case "${ALERT_ON,,}" in major) ALERT_RANK=3 ;; minor) ALERT_RANK=2 ;; patch) ALERT_RANK=1 ;;
    *) emit 1 "Check could not run: usrNewerVersionAlertOn must be Major, Minor or Patch (got '$(shown "$ALERT_ON")')" ;; esac
[[ "$CACHE_DAYS" =~ ^[0-9]{1,2}$ ]] && [ $((10#$CACHE_DAYS)) -le 30 ] \
    || emit 1 "Check could not run: usrTagCacheDays must be a whole number from 0 to 30 (got '$(shown "$CACHE_DAYS")')"
CACHE_DAYS=$((10#$CACHE_DAYS))

[ "$ACTION" != ignore ] || emit 0 "Newer image versions are not checked (usrNewerVersionAction is Ignore)"

for t in awk grep sed sort cut tr date mktemp stat timeout xargs cksum; do
    command -v "$t" >/dev/null 2>&1 || emit 1 "Check could not run: required tool '$t' is missing"
done

START="$(date +%s)"
[[ "$START" =~ ^[0-9]+$ ]] || emit 1 "Check could not run: date +%s does not give the time in seconds"
NOW="$START"
DOCKER_DEADLINE=$(( START + DOCKER_TIMEOUT ))
RUN_DEADLINE=$(( START + RUN_LIMIT ))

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

# The host's key for a container and its ignore list, as the other Docker
# components work them out. The block is carried whole; this monitor reads only
# the ignore file.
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

# ------------------------------------------------------------------- pre-flight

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
    1) emit 0 "Docker is stopped (${STATE:-docker.service is not active}); nothing to check" ;;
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

SCRATCH="$(mktemp -d)" || emit 1 "Check could not run: cannot create a temporary directory"
BREAKER="${SCRATCH}/rate-limited"
BODY="${SCRATCH}/body"; HDR="${SCRATCH}/hdr"

# ------------------------------------------------------- gather local state

# One line per running container, in docker ps order, tab separated:
#   "<id>"  "<name>"  "<image reference>"  then, when the container has them,
#   I"<tc.version.ignore>"  M"<tc.version.max>"  V"<org.opencontainers.image.version>"
# Every value is JSON-encoded, so nothing in a name, reference or label can add
# a row or a field; the caller keeps only values of a plain shape. The template
# names struct fields and ranges over the labels, never addresses a map key (on
# Docker 29 that can fail the whole call). A container removed between docker
# ps and docker inspect fails the call, so it is retried, three tries one
# second apart. Exits 3 when no try succeeds: "Docker did not answer" is never
# "no containers". Run under bounded(), in a bash of its own.
gather() {
    local try ids
    for try in 1 2 3; do
        [ "$try" -gt 1 ] && sleep 1
        ids="$("$DOCKER" ps -q --no-trunc 2>/dev/null)" || continue
        [ -n "$ids" ] || exit 0
        printf '%s\n' "$ids" | xargs "$DOCKER" inspect --type container -f \
'{{json .Id}}{{"\t"}}{{json .Name}}{{"\t"}}{{json .Config.Image}}{{range $k, $v := .Config.Labels}}{{if eq $k "tc.version.ignore"}}{{"\t"}}I{{json $v}}{{end}}{{if eq $k "tc.version.max"}}{{"\t"}}M{{json $v}}{{end}}{{if eq $k "org.opencontainers.image.version"}}{{"\t"}}V{{json $v}}{{end}}{{end}}' 2>/dev/null \
            && exit 0
    done
    exit 3
}

ROWS="$(bounded "$(declare -f gather)"$'\n''DOCKER=$1; gather' "$DOCKER")"
case $? in
    0) ;;
    3)  diag "docker ps or docker inspect failed on three tries, one second apart. A container removed between docker ps and docker inspect fails one try; three in a row is Docker not answering properly."
        emit 1 "Check could not run: Docker did not return its container list" ;;
    124|137) docker_hung "Listing the containers (docker ps, docker inspect)" ;;
    *) emit 1 "Check could not run: listing the containers failed unexpectedly" ;;
esac

[ -z "${ROWS//[[:space:]]/}" ] && emit 0 "Docker is installed but no containers are running"

if ! command -v curl >/dev/null 2>&1; then
    emit 0 "curl is missing on this host, so newer image versions were not checked; install the curl package"
fi

# ------------------------------------------------------------ read the containers

# A version tag: an optional v, 1 to 4 numbers of up to 6 digits, an optional
# -suffix. Anything else (latest, stable, a date, a hash) is not a version.
VER_RE='^(v?)([0-9]{1,6}(\.[0-9]{1,6}){0,3})(-[A-Za-z0-9._-]+)?$'
NAME_RE='^"/?([a-zA-Z0-9][a-zA-Z0-9_.-]*)"$'
REF_RE='^"([a-zA-Z0-9][a-zA-Z0-9._/:@-]*)"$'
LABEL_RE='^([IMV])"([A-Za-z0-9][A-Za-z0-9._-]*)"$'

NAMES=(); REFS=(); IGN=(); MAXP=(); OCIV=(); IDS=()
while IFS=$'\t' read -r -a fl; do
    [ "${#fl[@]}" -ge 3 ] && [[ "${fl[0]}" =~ ^\"([0-9a-f]{64})\"$ ]] || continue
    id="${BASH_REMATCH[1]}"
    if [[ "${fl[1]}" =~ $NAME_RE ]]; then cname="${BASH_REMATCH[1]}"; else cname="${id:0:12}"; fi
    if [[ "${fl[2]}" =~ $REF_RE ]]; then ref="${BASH_REMATCH[1]}"; else ref=""; fi
    ign=0; maxp=""; ociv=""
    for ((n = 3; n < ${#fl[@]}; n++)); do
        [[ "${fl[$n]}" =~ $LABEL_RE ]] || { [ "${fl[$n]:0:1}" = M ] && maxp="?"; continue; }
        case "${BASH_REMATCH[1]}" in
            I) [ "${BASH_REMATCH[2],,}" = true ] && ign=1 ;;
            M) maxp="${BASH_REMATCH[2]}" ;;
            V) ociv="${BASH_REMATCH[2]}" ;;
        esac
    done
    IDS+=("$id"); NAMES+=("$cname"); REFS+=("$ref"); IGN+=("$ign"); MAXP+=("$maxp"); OCIV+=("$ociv")
done <<< "$ROWS"
N=${#NAMES[@]}

# Each container's key (name:<name> or compose:<project>/<service>) and the
# host's ignore file, /etc/tc-docker/ignore, read only when it is a regular file
# (not a symlink) owned by root. A container whose key matches is left out. When
# the keys cannot be listed, or the file is not read, nothing is left out by it.
declare -A C_KEY=()
KEY_ROWS="$(bounded "$(declare -f tc_containers)"$'\n''DOCKER=$1; tc_containers' "$DOCKER")"
case $? in
    0) while IFS=$'\t' read -r k_id k_key _; do [ -z "$k_id" ] || C_KEY["$k_id"]="$k_key"; done <<< "$KEY_ROWS" ;;
    124|137) docker_hung "Listing the containers' keys (docker ps, docker inspect)" ;;
    *) diag "The containers' keys could not be listed, so the host's ignore list was not applied." ;;
esac
IGNORE_ON=0
if [ -f "$IGNORE_FILE" ] && [ ! -L "$IGNORE_FILE" ] && [ "$(stat -c %u -- "$IGNORE_FILE" 2>/dev/null)" = "0" ]; then IGNORE_ON=1; fi

# ---------------------------------------------------------------------- state

# One cache line per registry answer, tab separated: key, seconds since 1970 it
# was got, value. Key HOST/REPO: the value is the repository's version-shaped
# tags, space separated. Key HOST/REPO@sha256:DIGEST: the value is the tag that
# carries that digest, or - when none was found.
declare -A C_AT=() C_VAL=()
VAL_RE='^[A-Za-z0-9._ -]*$'
while IFS=$'\t' read -r k at val; do
    [[ "$k" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/:@-]*$ ]] || continue
    [[ "$at" =~ ^[0-9]{1,12}$ ]] && [ "$at" -le $((NOW + 3600)) ] || continue
    [[ "${val:-}" =~ $VAL_RE ]] || continue
    [ -z "${C_AT[$k]+x}" ] || continue                       # first line per key wins
    C_AT[$k]="$at"; C_VAL[$k]="${val:-}"
done < <(tc_state_read "$STATE_NAME")

# A long TTL means every host refreshes in one burst; shave a stable per-host
# slice of up to 10% off it, so hosts built from one image do not all ask the
# registry at once.
JITTER=0
if [ "$CACHE_DAYS" -ge 1 ]; then
    JITTER=$(( $( (hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo host) | cksum | cut -d' ' -f1 ) % (CACHE_DAYS * 8640) ))
fi
TTL=$(( CACHE_DAYS * 86400 - JITTER ))
fresh() { [ -n "${C_AT[$1]+x}" ] && [ $(( NOW - C_AT[$1] )) -lt "$TTL" ]; }
usable_stale() { [ -n "${C_AT[$1]+x}" ] && [ $(( NOW - C_AT[$1] )) -lt $(( STALE_USE_DAYS * 86400 )) ]; }

declare -A USED=()
STATE_NOTE=""
save_state() {
    local k out=""
    for k in "${!USED[@]}"; do
        [ -n "${C_AT[$k]+x}" ] || continue
        out="${out}${k}"$'\t'"${C_AT[$k]}"$'\t'"${C_VAL[$k]}"$'\n'
    done
    tc_state_write "$STATE_NAME" "$out" \
        || STATE_NOTE="; state not saved ($TC_STATE_WHY), so tag lists are fetched on every run"
}

# ------------------------------------------------------------------- registry

# Time left for one more request, or nothing when too little is left.
lookup_secs() {
    local left=$(( RUN_DEADLINE - $(date +%s) ))
    [ "$left" -ge 5 ] || return 1
    [ "$left" -gt "$CURL_MAX" ] && left="$CURL_MAX"
    printf '%s' "$left"
}

# The base64 login docker login stored for a registry, if it is in config.json
# itself (a credential helper's logins cannot be read here: anonymous then).
cfg_auth() {  # registry host
    local f="${DOCKER_CONFIG:-${HOME:-/root}/.docker}/config.json" key="$1"
    [ -f "$f" ] || return 0
    [ "$key" != registry-1.docker.io ] || key='https://index.docker.io/v1/'
    tr -d '\n' < "$f" | grep -oE "\"$key\"[[:space:]]*:[[:space:]]*\{[^}]*\"auth\"[[:space:]]*:[[:space:]]*\"[A-Za-z0-9+/=]+\"" \
        | grep -oE '"[A-Za-z0-9+/=]+"$' | tr -d '"'
}

# GET or HEAD one registry URL over HTTPS; headers in $HDR, body in $BODY. The
# first 401 is answered the way docker does it: a Bearer challenge by asking
# its realm for a pull token (with the host's login when it has one), a Basic
# challenge with the host's login. Returns 0 on 200; otherwise 1 with FAIL
# ratelimit, timelimit, refused, notfound or other. A 429 trips the breaker, so
# nothing more is asked this run. Credentials go to curl on stdin, never in
# its arguments, and are never printed.
declare -A AUTH=()
FAIL=""
reg_get() {  # method url host repo accept
    local m="$1" url="$2" host="$3" repo="$4" accept="$5" secs try code wa realm svc tok basic
    local -a fl=()
    [ "$m" != HEAD ] || fl=(-I)
    FAIL=""
    for try in 1 2; do
        [ ! -e "$BREAKER" ] || { FAIL=ratelimit; return 1; }
        secs="$(lookup_secs)" || { FAIL=timelimit; return 1; }
        code="$( { printf 'header = "Accept: %s"\n' "$accept"
                   [ -z "${AUTH[$host/$repo]:-}" ] || printf 'header = "Authorization: %s"\n' "${AUTH[$host/$repo]}"
                 } | curl -sS -K - ${fl[@]+"${fl[@]}"} --max-time "$secs" --proto '=https' \
                       -o "$BODY" -D "$HDR" -w '%{http_code}' "$url" 2>/dev/null )"
        case "$code" in
            200) return 0 ;;
            429) : > "$BREAKER"; FAIL=ratelimit; return 1 ;;
            403) FAIL=refused; return 1 ;;
            404) FAIL=notfound; return 1 ;;
            401) [ "$try" -eq 1 ] || { FAIL=refused; return 1; }
                 wa="$(grep -i '^www-authenticate:' "$HDR" | head -1 | tr -d '\r')"
                 basic="$(cfg_auth "$host")"
                 if printf '%s' "$wa" | grep -qi 'bearer'; then
                     realm="$(printf '%s' "$wa" | sed -n 's/.*[Rr]ealm="\([^"]*\)".*/\1/p')"
                     svc="$(printf '%s' "$wa" | sed -n 's/.*[Ss]ervice="\([^"]*\)".*/\1/p')"
                     [[ "$realm" =~ ^https://[A-Za-z0-9._:/-]+$ ]] && [[ "$svc" =~ ^[A-Za-z0-9._:-]*$ ]] || { FAIL=refused; return 1; }
                     tok="$( { [ -z "$basic" ] || printf 'header = "Authorization: Basic %s"\n' "$basic"; } \
                             | curl -sS -K - -G --max-time "$secs" --proto '=https' "$realm" \
                                    --data-urlencode "service=$svc" --data-urlencode "scope=repository:$repo:pull" 2>/dev/null \
                             | tr -d '\n' | grep -oE '"(access_)?token"[[:space:]]*:[[:space:]]*"[^"]+"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')"
                     [[ "$tok" =~ ^[A-Za-z0-9._~+/=-]+$ ]] || { FAIL=refused; return 1; }
                     AUTH[$host/$repo]="Bearer $tok"
                 elif [ -n "$basic" ] && printf '%s' "$wa" | grep -qi 'basic'; then
                     AUTH[$host/$repo]="Basic $basic"
                 else
                     FAIL=refused; return 1
                 fi ;;
            *) FAIL=other; return 1 ;;
        esac
    done
    FAIL=other; return 1
}

# The repository's version-shaped tags, in LIST_NEW (space separated), from the
# registry's tags/list endpoint, following its Link: rel="next" pages (a page
# is up to 1000 tags). More than 30 pages is FAIL=toolong: a partial list would
# hide the newest versions, and a guess is never made.
LIST_NEW=""
TAG_RE='^v?[0-9]{1,6}(\.[0-9]{1,6}){0,3}(-[A-Za-z0-9._-]+)?$'
fetch_list() {  # host repo
    local host="$1" repo="$2" url page=0 all="" next
    url="https://$host/v2/$repo/tags/list?n=1000"
    while :; do
        page=$((page + 1))
        [ "$page" -le 30 ] || { FAIL=toolong; return 1; }
        reg_get GET "$url" "$host" "$repo" application/json || return 1
        all="${all}"$'\n'"$(tr -d '\n' < "$BODY" | sed -n 's/.*"tags"[[:space:]]*:[[:space:]]*\[\([^]]*\)\].*/\1/p' \
                           | tr -d ' "' | tr ',' '\n' | grep -E "$TAG_RE")"
        next="$(grep -i '^link:' "$HDR" | head -1 | sed -n 's/.*<\([^>]*\)>;[[:space:]]*rel="next".*/\1/p')"
        [ -n "$next" ] || break
        case "$next" in /*) url="https://$host$next" ;; *) url="$next" ;; esac
        [[ "$url" =~ ^https://[A-Za-z0-9._:-]+/[A-Za-z0-9._:/?=\&%~+-]*$ ]] && [ "${url#https://"$host"/}" != "$url" ] \
            || { FAIL=other; return 1; }
    done
    LIST_NEW="$(printf '%s\n' "$all" | grep -v '^$' | sort -u | tr '\n' ' ')"
    return 0
}

# Which tag carries this digest, when the image's own version label names it: the
# label's value (as is, with a v, or without one) is asked for by HEAD, and the
# tag whose Docker-Content-Digest is the digest wins. DIG_TAG is that tag, or
# empty when none does. Returns 1 only when a request failed (FAIL says why).
DIG_TAG=""
resolve_digest() {  # host repo digest label
    local c seen="" got
    DIG_TAG=""
    for c in "$4" "v$4" "${4#v}"; do
        case " $seen " in *" $c "*) continue ;; esac
        seen="$seen $c"
        [[ "$c" =~ $TAG_RE ]] || continue
        if reg_get HEAD "https://$1/v2/$2/manifests/$c" "$1" "$2" \
            'application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'; then
            got="$(grep -i '^docker-content-digest:' "$HDR" | head -1 | tr -d '\r ' | cut -d: -f2- | tr 'A-F' 'a-f')"
            [ "$got" != "$3" ] || { DIG_TAG="$c"; return 0; }
        elif [ "$FAIL" != notfound ]; then
            return 1
        fi
    done
    return 0
}

fail_text() {
    case "$1" in
        ratelimit) echo "registry rate limit, not asked again this run" ;;
        timelimit) echo "not asked this run, the time limit was close" ;;
        refused) echo "registry refused the lookup (login needed or access denied)" ;;
        notfound) echo "registry has no such repository" ;;
        toolong) echo "tag list too long to read whole" ;;
        *) echo "registry did not answer" ;;
    esac
}

# ------------------------------------------------------------ plan the lookups

# Per container: RES_KIND (ignored, current, newer, nc) and RES_TXT. CTAG is the
# tag to compare, CKEY the registry key (host/repository), CDIG a digest pin.
declare -A KH=() KR=()
CTAG=(); CKEY=(); CDIG=(); BYDIG=()
RES_KIND=(); RES_TXT=()
NEEDED=()
declare -A NEED_SEEN=()
nc() { RES_KIND[i]=nc; RES_TXT[i]="$1"; }   # for container i
for ((i = 0; i < N; i++)); do
    CTAG[i]=""; CKEY[i]=""; CDIG[i]=""; BYDIG[i]=0; RES_KIND[i]=""; RES_TXT[i]=""
    if [ "${IGN[$i]}" = 1 ]; then RES_KIND[i]=ignored; RES_TXT[i]="tc.version.ignore"; continue; fi
    k="${C_KEY[${IDS[$i]}]:-}"
    if [ "$IGNORE_ON" -eq 1 ] && [[ "$k" =~ $KEY_RE ]] && tc_ignored "$k"; then RES_KIND[i]=ignored; RES_TXT[i]="host ignore list"; continue; fi
    if [ -z "${REFS[$i]}" ] || [[ "${REFS[$i]}" =~ ^(sha256:)?[0-9a-f]{12,}$ ]]; then nc "run by image id, no tag"; continue; fi
    if [ "${MAXP[$i]}" = "?" ] || { [ -n "${MAXP[$i]}" ] && [[ ! "${MAXP[$i]#v}" =~ ^[0-9]{1,6}(\.[0-9]{1,6}){0,3}$ ]]; }; then
        nc "tc.version.max is not a version prefix"; continue
    fi
    ref="${REFS[$i]}"; dig=""; tag=""
    case "$ref" in *@*) dig="${ref#*@}"; ref="${ref%%@*}" ;; esac
    case "${ref##*/}" in *:*) tag="${ref##*:}"; ref="${ref%:*}" ;; esac
    first="${ref%%/*}"
    if [ "$first" != "$ref" ] && { [[ "$first" == *.* ]] || [[ "$first" == *:* ]] || [ "$first" = localhost ]; }; then
        host="$first"; repo="${ref#*/}"
    else
        host=docker.io; repo="$ref"
        [ "$first" != "$ref" ] || repo="library/$ref"
    fi
    case "$host" in docker.io|index.docker.io) host=registry-1.docker.io ;; esac
    [[ "$host" =~ ^[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]] && [[ "$repo" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]*$ ]] \
        || { nc "registry or repository name not readable"; continue; }
    if [ -n "$dig" ] && [[ ! "$dig" =~ ^sha256:[0-9a-f]{64}$ ]]; then nc "digest not readable"; continue; fi
    if [ -z "$tag" ]; then
        if [ -z "$dig" ]; then nc "no tag (latest is not a version)"; continue; fi
        if [ -z "${OCIV[$i]}" ]; then nc "digest pin, and the image has no org.opencontainers.image.version label to name its tag"; continue; fi
    elif [[ ! "$tag" =~ $VER_RE ]]; then
        nc "tag $tag is not a version"; continue
    fi
    key="$host/$repo"
    CTAG[i]="$tag"; CKEY[i]="$key"; CDIG[i]="$dig"; KH[$key]="$host"; KR[$key]="$repo"
    [ -n "${NEED_SEEN[$key]+x}" ] || { NEED_SEEN[$key]=1; NEEDED+=("$key"); }
done

# -------------------------------------------------------------- tag lists

declare -A LIST=() LSTAT=()
CACHED=0; FETCHED=0; STALE=0; TIMED_OUT=0
for key in ${NEEDED[@]+"${NEEDED[@]}"}; do
    USED[$key]=1
    if fresh "$key"; then
        LIST[$key]="${C_VAL[$key]}"; LSTAT[$key]=ok; CACHED=$((CACHED + 1)); continue
    fi
    if fetch_list "${KH[$key]}" "${KR[$key]}"; then
        LIST[$key]="$LIST_NEW"; LSTAT[$key]=ok; FETCHED=$((FETCHED + 1))
        C_AT[$key]="$NOW"; C_VAL[$key]="$LIST_NEW"
    else
        [ "$FAIL" != timelimit ] || TIMED_OUT=1
        if usable_stale "$key"; then
            LIST[$key]="${C_VAL[$key]}"; LSTAT[$key]=ok; STALE=$((STALE + 1))
        else
            LSTAT[$key]="$FAIL"
        fi
    fi
done

# ------------------------------------------------------- digest pins to tags

for ((i = 0; i < N; i++)); do
    [ -z "${RES_KIND[$i]}" ] && [ -n "${CDIG[$i]}" ] && [ -z "${CTAG[$i]}" ] || continue
    key="${CKEY[$i]}"
    case "${LSTAT[$key]:-}" in ok) ;; *) continue ;; esac     # classified below with the list's failure
    dk="$key@${CDIG[$i]}"; USED[$dk]=1
    if fresh "$dk"; then
        tag="${C_VAL[$dk]}"
    elif resolve_digest "${KH[$key]}" "${KR[$key]}" "${CDIG[$i]}" "${OCIV[$i]}"; then
        tag="${DIG_TAG:--}"; C_AT[$dk]="$NOW"; C_VAL[$dk]="$tag"
    else
        [ "$FAIL" != timelimit ] || TIMED_OUT=1
        RES_KIND[i]=nc; RES_TXT[i]="digest pin, $(fail_text "$FAIL")"; continue
    fi
    if [ "$tag" = - ]; then RES_KIND[i]=nc; RES_TXT[i]="digest pin, no tag carries it"; continue; fi
    CTAG[i]="$tag"; BYDIG[i]=1
done

save_state

# ------------------------------------------------------------------ compare

# 24 digits: up to four numbers, each padded to 6, so two keys compare as text.
KEY=""
ver_key() {  # dotted numbers
    local -a p
    IFS=. read -r -a p <<< "$1"
    printf -v KEY '%06d%06d%06d%06d' "$((10#${p[0]}))" "$((10#${p[1]:-0}))" "$((10#${p[2]:-0}))" "$((10#${p[3]:-0}))"
}

# The newest tag of the same shape (the v, the number of parts, the suffix) in
# each band, in B_MAJOR, B_MINOR and B_PATCH (empty when none): a greater major;
# the same major and a greater minor; the same major.minor and anything greater.
# MAX, when given, keeps only versions that start with that prefix.
B_MAJOR=""; B_MINOR=""; B_PATCH=""
compare() {  # tag list max
    local t cn ck rk pfx num suf dots maj="" min="" pat=""
    B_MAJOR=""; B_MINOR=""; B_PATCH=""
    [[ "$1" =~ $VER_RE ]] || return 1
    pfx="${BASH_REMATCH[1]}"; num="${BASH_REMATCH[2]}"; suf="${BASH_REMATCH[4]}"; dots="${num//[^.]/}"
    ver_key "$num"; rk="$KEY"
    for t in $2; do
        [[ "$t" =~ $VER_RE ]] || continue
        [ "${BASH_REMATCH[1]}" = "$pfx" ] && [ "${BASH_REMATCH[4]}" = "$suf" ] || continue
        cn="${BASH_REMATCH[2]}"
        [ "${cn//[^.]/}" = "$dots" ] || continue
        if [ -n "$3" ]; then [ "$cn" = "${3#v}" ] || [[ "$cn" == "${3#v}".* ]] || continue; fi
        ver_key "$cn"; ck="$KEY"
        [[ "$ck" > "$rk" ]] || continue
        if [ "${ck:0:6}" != "${rk:0:6}" ]; then
            [[ "$ck" > "${maj:-0}" ]] && { maj="$ck"; B_MAJOR="$t"; }
        elif [ "${ck:6:6}" != "${rk:6:6}" ]; then
            [[ "$ck" > "${min:-0}" ]] && { min="$ck"; B_MINOR="$t"; }
        else
            [[ "$ck" > "${pat:-0}" ]] && { pat="$ck"; B_PATCH="$t"; }
        fi
    done
    return 0
}

NEWER=()
TOP=0
for ((i = 0; i < N; i++)); do
    [ -z "${RES_KIND[$i]}" ] || continue
    key="${CKEY[$i]}"; tag="${CTAG[$i]}"
    if [ "${LSTAT[$key]:-}" != ok ]; then RES_KIND[i]=nc; RES_TXT[i]="$(fail_text "${LSTAT[$key]:-other}")"; continue; fi
    case " ${LIST[$key]} " in *" $tag "*) ;; *) RES_KIND[i]=nc; RES_TXT[i]="tag $tag is not in the registry's tag list"; continue ;; esac
    compare "$tag" "${LIST[$key]}" "${MAXP[$i]}"
    bands=""; rank=0
    [ -z "$B_PATCH" ] || { bands="patch $B_PATCH"; rank=1; }
    [ -z "$B_MINOR" ] || { bands="minor $B_MINOR${bands:+, $bands}"; rank=2; }
    [ -z "$B_MAJOR" ] || { bands="major $B_MAJOR${bands:+, $bands}"; rank=3; }
    if [ "$rank" -eq 0 ]; then RES_KIND[i]=current; RES_TXT[i]="no newer version"; continue; fi
    RES_KIND[i]=newer; RES_TXT[i]="$bands"
    [ "$rank" -le "$TOP" ] || TOP="$rank"
    pin=""; [ "${BYDIG[$i]}" != 1 ] || pin=" [digest pin]"
    NEWER+=("$rank"$'\t'"${NAMES[$i]} $tag$pin ($bands)")
done

# ---------------------------------------------------------------------- verdict

NCOUNT=0; CCOUNT=0; ICOUNT=0
NCLIST=()
for ((i = 0; i < N; i++)); do
    case "${RES_KIND[$i]}" in
        current) CCOUNT=$((CCOUNT + 1)) ;;
        ignored) ICOUNT=$((ICOUNT + 1)) ;;
        nc) NCOUNT=$((NCOUNT + 1)); NCLIST+=("${NAMES[$i]} (${RES_TXT[$i]})") ;;
    esac
    diag "${NAMES[$i]}  ${REFS[$i]:-no image reference}  ${RES_KIND[$i]}: ${RES_TXT[$i]}"
done
diag ""
diag "newer = a newer version of the same shape (v, number of parts, suffix) exists; nc = not comparable, never an alert. Nothing was pulled or changed."

join() {  # separator, items...
    local sep="$1" out="$2" i
    shift 2
    for i in "$@"; do out="${out}${sep}${i}"; done
    printf '%s' "$out"
}

STATUS="$(printf '%d container(s) checked for newer versions: %d with newer versions, %d current, %d not comparable' \
    "$N" "${#NEWER[@]}" "$CCOUNT" "$NCOUNT")"
[ "$ICOUNT" -eq 0 ] || STATUS="${STATUS}, $ICOUNT ignored"
STATUS="${STATUS} [$CACHED tag list(s) cached, $FETCHED fetched"
[ "$STALE" -eq 0 ] || STATUS="${STATUS}, $STALE from old cache"
[ ! -e "$BREAKER" ] || STATUS="${STATUS}, rate limited"
[ "$TIMED_OUT" -eq 0 ] || STATUS="${STATUS}, time limit reached"
STATUS="${STATUS}]${STATE_NOTE}"
if [ "${#NEWER[@]}" -gt 0 ]; then
    mapfile -t SORTED < <(printf '%s\n' "${NEWER[@]}" | sort -t$'\t' -k1,1nr -k2,2 | cut -f2-)
    STATUS="${STATUS}; newer versions exist for ${#NEWER[@]} pinned image(s): $(join '; ' "${SORTED[@]}")"
fi
[ "$NCOUNT" -eq 0 ] || STATUS="${STATUS}; not comparable: $(join ', ' "${NCLIST[@]}")"

if [ "$ACTION" = alert ] && [ "$TOP" -ge "$ALERT_RANK" ]; then
    emit 1 "$STATUS"
fi
emit 0 "$STATUS"
