#!/usr/bin/env bash
# Docker - Configure Image Updates [Lin]
#
# Datto RMM Scripts component. Runs as root. Installs an hourly updater that
# applies newer builds of the tags a Docker Compose project already uses, inside
# a maintenance window, checks each project afterwards with the service checks,
# and rolls back what it made worse. Never edits a tag or a Compose file, and
# never starts a stopped Docker.
#
# Changes on the host (usrMode Report changes nothing):
#   /usr/local/sbin/tc-docker-update    the updater (the text in UPDATE_SCRIPT
#                                       below) and /etc/default/tc-docker-update
#                                       (its settings)
#   /etc/systemd/system/tc-docker-update.service and .timer   hourly, and only
#                                       while Docker is running
#   /etc/tc-docker/update-window        the window, written from usrWindow and
#                                       left alone when usrWindow is blank
#   /etc/tc-docker/hooks/               created empty, root-only
#   and, with usrRunNow, a run of the updater now, which may update projects.
# The updater keeps /var/lib/tc-docker/update-status, rollback tags named
# tc-rollback/..., and database dumps in /var/backups/tc-docker.
#
# Exit codes:
#   0  done, or nothing to do (also: Docker is not installed)
#   1  unexpected failure (a write, a systemctl call or the updater failed)
#   2  an input variable is invalid; nothing was changed
#   3  one part could not be done safely and was left as it was (Docker stopped
#      or not answering for usrRunNow, no systemd, the snap package)
#
# Every input variable, the status file, the hooks and the limits:
# https://github.com/TechCollective/DattoRMM_Components/tree/main/Scripts/docker-configure-image-updates-lin

set -u
umask 022

UNIT_DIR="/etc/systemd/system"
UNIT_NAME="tc-docker-update"
UPDATE_BIN="/usr/local/sbin/tc-docker-update"
UPDATE_CONF="/etc/default/tc-docker-update"
RESULT=1

finish() {
    local rc=$?
    if [ "$RESULT" -ne 0 ] && [ "$rc" -eq 0 ]; then rc=$RESULT; fi
    if [ "$rc" -ne 0 ]; then
        echo "Finished with exit code $rc."
    fi
    exit "$rc"
}
trap finish EXIT

say()  { echo "$*"; }
fail() { local code=$1; shift; echo "ERROR: $*"; RESULT=$code; exit "$code"; }

# >>> tc-docker window: identical in the image updater and its installer; change them together.
# The update window: lines of "DAYS HH:MM-HH:MM TIMEZONE". DAYS are three-letter
# day names separated by commas (Mon,Tue,Wed,Thu,Fri,Sat,Sun). A window whose
# end is before its start crosses midnight, and belongs to the day it starts on.
# TIMEZONE is a tz database name that exists in /usr/share/zoneinfo.
# tc_window_now LINES (one window per line) returns 1 when LINES is empty or any
# line does not parse, and otherwise returns 0 and sets
#   WIN_IN    1 when now is inside a window, else 0
#   WIN_LEFT  the minutes left in the window now inside (the longest, if several)
#   WIN_ID    that window's identity, YYYYMMDD@N: the date it started, and its line
# Needs GNU date.
WIN_IN=0; WIN_LEFT=0; WIN_ID=""
tc_window_now() {
    local lines="$1" line n=0 days range tz extra s e d dl idx dow hh mm ymd m yd left start=""
    local -a day
    WIN_IN=0; WIN_LEFT=0; WIN_ID=""
    [ -n "$lines" ] || return 1
    while IFS= read -r line; do
        n=$((n + 1))
        read -r days range tz extra <<<"$line"
        [ -n "${tz:-}" ] && [ -z "${extra:-}" ] || return 1
        [[ "$days" =~ ^[A-Za-z]{3}(,[A-Za-z]{3}){0,6}$ ]] || return 1
        [[ "$range" =~ ^([01][0-9]|2[0-3]):([0-5][0-9])-([01][0-9]|2[0-3]):([0-5][0-9])$ ]] || return 1
        s=$((10#${BASH_REMATCH[1]} * 60 + 10#${BASH_REMATCH[2]}))
        e=$((10#${BASH_REMATCH[3]} * 60 + 10#${BASH_REMATCH[4]}))
        [ "$s" -ne "$e" ] || return 1
        [[ "$tz" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+){0,2}$ ]] && [ -f "/usr/share/zoneinfo/$tz" ] \
            && [ "$(head -c 4 "/usr/share/zoneinfo/$tz" 2>/dev/null)" = TZif ] || return 1
        dl=","
        IFS=, read -ra day <<<"$days"
        for d in "${day[@]}"; do
            case "${d,,}" in
                sun) idx=0 ;; mon) idx=1 ;; tue) idx=2 ;; wed) idx=3 ;; thu) idx=4 ;; fri) idx=5 ;; sat) idx=6 ;;
                *) return 1 ;;
            esac
            dl="$dl$idx,"
        done
        read -r dow hh mm ymd <<<"$(TZ="$tz" date '+%w %H %M %Y%m%d')"
        m=$((10#$hh * 60 + 10#$mm)); yd=$(( (dow + 6) % 7 ))
        left=""
        case "$dl" in *",$dow,"*)
            if [ "$s" -lt "$e" ]; then
                if [ "$m" -ge "$s" ] && [ "$m" -lt "$e" ]; then left=$((e - m)); start="$ymd"; fi
            elif [ "$m" -ge "$s" ]; then
                left=$((1440 - m + e)); start="$ymd"
            fi ;;
        esac
        if [ -z "$left" ] && [ "$s" -gt "$e" ] && [ "$m" -lt "$e" ]; then
            case "$dl" in *",$yd,"*) left=$((e - m)); start="$(TZ="$tz" date -d yesterday +%Y%m%d)" ;; esac
        fi
        if [ -n "$left" ] && [ "$left" -gt "$WIN_LEFT" ]; then WIN_IN=1; WIN_LEFT="$left"; WIN_ID="$start@$n"; fi
    done <<<"$lines"
    return 0
}
# <<< tc-docker window

# ---------------------------------------------------------------- inputs

usrMode="${usrMode:-apply}"
usrWindow="${usrWindow-}"
usrMinAgeDays="${usrMinAgeDays:-7}"
usrRollbackKeepDays="${usrRollbackKeepDays:-7}"
usrDumpsKept="${usrDumpsKept:-3}"
usrMarginMinutes="${usrMarginMinutes:-20}"
usrSettleSeconds="${usrSettleSeconds:-30}"
usrRunNow="${usrRunNow:-no}"

# Trim surrounding whitespace a pasted value tends to carry.
trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }
for v in usrMode usrWindow usrMinAgeDays usrRollbackKeepDays usrDumpsKept usrMarginMinutes usrSettleSeconds usrRunNow; do
    printf -v "$v" '%s' "$(trim "${!v}")"
done
usrMode="${usrMode,,}"; usrRunNow="${usrRunNow,,}"

case "$usrMode" in apply|report) ;; *) fail 2 "usrMode must be apply or report (got '$usrMode')." ;; esac
case "$usrRunNow" in no|dryrun|yes) ;; *) fail 2 "usrRunNow must be no, dryrun or yes (got '$usrRunNow')." ;; esac
check_num() {  # name, min, max: a plain decimal number in range, rewritten without leading zeros
    local v="${!1}"
    [[ "$v" =~ ^[0-9]{1,5}$ ]] && [ $((10#$v)) -ge "$2" ] && [ $((10#$v)) -le "$3" ] \
        || fail 2 "$1 must be a whole number from $2 to $3 (got '$v')."
    printf -v "$1" '%s' "$((10#$v))"
}
check_num usrMinAgeDays 0 365
check_num usrRollbackKeepDays 1 90
check_num usrDumpsKept 1 30
check_num usrMarginMinutes 0 240
check_num usrSettleSeconds 1 600

# One window per ";" in the variable, one per line in the file.
WINDOW_LINES=""
if [ -n "$usrWindow" ]; then
    WINDOW_LINES="$(printf '%s' "$usrWindow" | tr ';' '\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$')"
    tc_window_now "$WINDOW_LINES" \
        || fail 2 "usrWindow must be one or more windows separated by ';', each DAYS HH:MM-HH:MM TIMEZONE (for example Tue,Thu 05:00-07:00 America/New_York); something here does not parse or names no known time zone."
fi

[ -z "$WINDOW_LINES" ] || say "usrWindow: valid. Now is $([ "$WIN_IN" -eq 1 ] && echo "inside its window $WIN_ID, $WIN_LEFT minutes left" || echo "outside it")."

# ---------------------------------------------------------------- is Docker here?

DOCKER_BIN="$(command -v docker 2>/dev/null || true)"
if [ -z "$DOCKER_BIN" ]; then
    say "Docker is not installed on this host; nothing to do."
    RESULT=0; exit 0
fi
case "$DOCKER_BIN" in
    /snap/*)
        fail 3 "Docker here is the snap package ($DOCKER_BIN). Its lifecycle is managed by snap; this component does not handle it." ;;
esac
DOCKER="$DOCKER_BIN"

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

ENGINE_VER="$(dockerd --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1)"
say "Docker: $DOCKER_BIN, engine ${ENGINE_VER:-unknown}. Mode: $usrMode."

# ---------------------------------------------------------------- the updater

read -r -d '' UPDATE_SCRIPT <<'EOS'
#!/bin/bash
# tc-docker-update -- installed by the Datto RMM component
# "Docker - Configure Image Updates [Lin]". Do not edit here; re-run the
# component. Settings: /etc/default/tc-docker-update, read as text and never run.
TC_UPDATE_VERSION=2
# The line above is the version of the component that installed this script, and
# the first thing a run prints is that version. Keep it the only line starting
# TC_UPDATE_VERSION=, equal to "version" in component.json.
#
# Applies newer builds of the tags a Compose project already uses, one project
# at a time, only inside the window in /etc/tc-docker/update-window, checks the
# result with the service checks and rolls back when it is worse than before.
# It never edits a tag or a Compose file, and it never starts a stopped Docker.
#   tc-docker-update              the timer's run: only inside the window
#   tc-docker-update --run-now    a run now, whatever the window says
#   tc-docker-update --dry-run    what a run now would do and why not; changes nothing
# Exit: 0 done (also: Docker stopped, outside the window, another run going);
# 1 a project failed or was rolled back, or the run itself failed.
# Every rule, setting, the status file and the hooks:
# https://github.com/TechCollective/DattoRMM_Components/tree/main/Scripts/docker-configure-image-updates-lin
set -u
umask 022

RUN_NOW=0; DRY=0
echo "tc-docker-update version $TC_UPDATE_VERSION"
for a in "$@"; do
    case "$a" in
        --run-now) RUN_NOW=1 ;;
        --dry-run) RUN_NOW=1; DRY=1 ;;
        *) echo "usage: tc-docker-update [--run-now | --dry-run]"; exit 2 ;;
    esac
done

CONF=/etc/default/tc-docker-update
HOOKS_DIR=/etc/tc-docker/hooks
DUMP_ROOT=/var/backups/tc-docker
LOCK=/run/tc-docker-update.lock
STATUS_NAME="update-status"
HOOK_SECONDS=600; DUMP_SECONDS=1800; PULL_SECONDS=1800; UP_SECONDS=900
TAB=$'\t'
SCRATCH=""
trap '[ -z "$SCRATCH" ] || rm -rf -- "$SCRATCH"' EXIT

# Printable, short: for echoing a value from the settings file.
shown() { printf '%s' "$1" | tr -cd 'a-zA-Z0-9._ -' | cut -c1-20; }
# The settings file is read as text and never run. A setting is a line
# NAME=value; the last such line for a name is used, with the default when
# there is none. Every other line is ignored, so nothing in the file can run a
# command or set any other variable here. Each value is checked before use.
setting() {  # name, default
    local line=""
    if [ -f "$CONF" ] && [ -r "$CONF" ]; then
        line="$(sed -n -e 's/[[:space:]]*$//' -e "s/^[[:space:]]*\\($1=\\)/\\1/p" "$CONF" 2>/dev/null | tail -n 1 | tr -d '\000')"
    fi
    if [ -n "$line" ]; then printf '%s' "${line#*=}"; else printf '%s' "$2"; fi
}
BAD=0
num_setting() {  # name, default, min, max: sets the variable of that name
    local v; v="$(setting "$1" "$2")"
    if [[ "$v" =~ ^[0-9]{1,5}$ ]] && [ $((10#$v)) -ge "$3" ] && [ $((10#$v)) -le "$4" ]; then
        printf -v "$1" '%s' "$((10#$v))"
    else
        echo "ERROR: $1 in $CONF must be a whole number from $3 to $4 (it is '$(shown "$v")'). Nothing was done."; BAD=1
    fi
}
num_setting MIN_AGE_DAYS 7 0 365
num_setting ROLLBACK_KEEP_DAYS 7 1 90
num_setting DUMPS_KEPT 3 1 30
num_setting MARGIN_MINUTES 20 0 240
num_setting SETTLE_SECONDS 30 1 600
[ "$BAD" -eq 0 ] || exit 1

DOCKER="$(command -v docker)" || { echo "ERROR: docker not found"; exit 1; }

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

# Before any docker command: a stopped Docker stays stopped. Someone stopped it
# on purpose, and any docker command would start it again through docker.socket.
tc_docker_running; up=$?
if [ "$up" -eq 1 ]; then
    echo "Docker is not running ($DOCKER_STATE): nothing was updated, and Docker was left stopped."
    exit 0
fi
[ "$up" -eq 0 ] || { echo "ERROR: the Docker daemon is not reachable"; exit 1; }

# One run at a time. The lock is held by this shell and by everything it starts.
command -v flock >/dev/null 2>&1 || { echo "ERROR: flock (util-linux) is not installed, so runs cannot be kept from overlapping. Nothing was updated."; exit 1; }
exec 9>"$LOCK" || { echo "ERROR: cannot open $LOCK"; exit 1; }
if ! flock -n 9; then
    echo "Another run is in progress; this one did nothing."
    exit 0
fi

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

# >>> tc-docker window: identical in the image updater and its installer; change them together.
# The update window: lines of "DAYS HH:MM-HH:MM TIMEZONE". DAYS are three-letter
# day names separated by commas (Mon,Tue,Wed,Thu,Fri,Sat,Sun). A window whose
# end is before its start crosses midnight, and belongs to the day it starts on.
# TIMEZONE is a tz database name that exists in /usr/share/zoneinfo.
# tc_window_now LINES (one window per line) returns 1 when LINES is empty or any
# line does not parse, and otherwise returns 0 and sets
#   WIN_IN    1 when now is inside a window, else 0
#   WIN_LEFT  the minutes left in the window now inside (the longest, if several)
#   WIN_ID    that window's identity, YYYYMMDD@N: the date it started, and its line
# Needs GNU date.
WIN_IN=0; WIN_LEFT=0; WIN_ID=""
tc_window_now() {
    local lines="$1" line n=0 days range tz extra s e d dl idx dow hh mm ymd m yd left start=""
    local -a day
    WIN_IN=0; WIN_LEFT=0; WIN_ID=""
    [ -n "$lines" ] || return 1
    while IFS= read -r line; do
        n=$((n + 1))
        read -r days range tz extra <<<"$line"
        [ -n "${tz:-}" ] && [ -z "${extra:-}" ] || return 1
        [[ "$days" =~ ^[A-Za-z]{3}(,[A-Za-z]{3}){0,6}$ ]] || return 1
        [[ "$range" =~ ^([01][0-9]|2[0-3]):([0-5][0-9])-([01][0-9]|2[0-3]):([0-5][0-9])$ ]] || return 1
        s=$((10#${BASH_REMATCH[1]} * 60 + 10#${BASH_REMATCH[2]}))
        e=$((10#${BASH_REMATCH[3]} * 60 + 10#${BASH_REMATCH[4]}))
        [ "$s" -ne "$e" ] || return 1
        [[ "$tz" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+){0,2}$ ]] && [ -f "/usr/share/zoneinfo/$tz" ] \
            && [ "$(head -c 4 "/usr/share/zoneinfo/$tz" 2>/dev/null)" = TZif ] || return 1
        dl=","
        IFS=, read -ra day <<<"$days"
        for d in "${day[@]}"; do
            case "${d,,}" in
                sun) idx=0 ;; mon) idx=1 ;; tue) idx=2 ;; wed) idx=3 ;; thu) idx=4 ;; fri) idx=5 ;; sat) idx=6 ;;
                *) return 1 ;;
            esac
            dl="$dl$idx,"
        done
        read -r dow hh mm ymd <<<"$(TZ="$tz" date '+%w %H %M %Y%m%d')"
        m=$((10#$hh * 60 + 10#$mm)); yd=$(( (dow + 6) % 7 ))
        left=""
        case "$dl" in *",$dow,"*)
            if [ "$s" -lt "$e" ]; then
                if [ "$m" -ge "$s" ] && [ "$m" -lt "$e" ]; then left=$((e - m)); start="$ymd"; fi
            elif [ "$m" -ge "$s" ]; then
                left=$((1440 - m + e)); start="$ymd"
            fi ;;
        esac
        if [ -z "$left" ] && [ "$s" -gt "$e" ] && [ "$m" -lt "$e" ]; then
            case "$dl" in *",$yd,"*) left=$((e - m)); start="$(TZ="$tz" date -d yesterday +%Y%m%d)" ;; esac
        fi
        if [ -n "$left" ] && [ "$left" -gt "$WIN_LEFT" ]; then WIN_IN=1; WIN_LEFT="$left"; WIN_ID="$start@$n"; fi
    done <<<"$lines"
    return 0
}
# <<< tc-docker window

# >>> tc-docker registry: for a script that has to know whether an image is behind its tag; change every copy together.
# Whether the image a container runs is behind the image its tag now points to
# in the registry, and whether the newer build is old enough to count. Read-only:
# the only network calls are docker buildx imagetools inspect lookups, cached,
# and stopped at the first rate-limit answer. It prints no result and never
# exits; the caller says what the answers mean.
# The caller sets, before the first call: DOCKER, NOW, SCRATCH (a directory the
# caller removes), RUN_DEADLINE (seconds since 1970; no lookup starts after it),
# MIN_AGE (days a newer build must be before it counts), TIMEOUT (seconds per
# lookup), MAXPAR (concurrent lookups), CACHE_HOURS (how long an answer is
# reused), STATE_NAME (the cache file in $TC_STATE_DIR: the caller's own, so two
# callers never share one) and STATE_KEEP_DAYS (an entry for a reference nothing
# uses is dropped after this many days). It needs tc_state_read and
# tc_state_write (the tc-docker state and monitor state blocks), GNU timeout
# (-k), cksum, xargs and sort.
#   reg_load                  reads the cache; call once, first
#   REFS=(...) LOCALS=(...)   image references, and the digest each one runs
#   reg_lookup                answers for REFS, from the cache or the registry,
#                             then saves the cache (STATE_NOTE says when it could not)
#   reg_classify REF LOCAL    sets REG_RESULT to one of
#     current    the registry digest is the one in use
#     pinned     the same, for a reference that names its digest (name@sha256:...)
#     behind     a newer build, MIN_AGE days old or more, or of unknown age
#     pending    a newer build younger than MIN_AGE days
#     unchecked  no answer; REG_WHY is ratelimit, deferred (the time limit was
#                reached) or the error kind: refused, notfound, timeout, other
#   and REG_AGE to that newer build's age in days, when it is known.
# R_DIG, R_CRE, R_SRC, R_MSG, ATTEMPT and the S_* arrays hold the answers and the
# cache; BREAKER exists once a registry has rate limited this run.
BREAKER="${SCRATCH}/rate-limited"
declare -A S_DIG=() S_CRE=() S_OK=() S_ERR=() S_SINCE=()
declare -A IN_USE=() R_DIG=() R_CRE=() R_SRC=() R_MSG=() ATTEMPT=()
S_ORDER=(); UNIQ=()
STATE_NOTE=""
CACHED=0; QUERIED=0; TIMED_OUT_RUN=0; STALE=0
REG_RESULT=""; REG_WHY=""; REG_AGE=""

reg_load() {
    local f n r
    while IFS=$'\t' read -r -a f; do
        n=${#f[@]}
        r="${f[0]:-}"
        [[ "$r" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/:@-]*$ ]] || continue
        [ -z "${S_OK[$r]+x}" ] || continue                       # first line per ref wins
        # Six fields, or the line is dropped: a version 1 line (3 or 4 fields) too.
        [ "$n" -eq 6 ] || continue
        [[ "${f[1]}" =~ ^(sha256:[0-9a-f]{64}|-)$ ]] || continue
        [[ "${f[2]}" =~ ^(-|[0-9][0-9TZ:.+-]{0,39})$ ]] || continue
        [[ "${f[3]}" =~ ^[0-9]{1,12}$ ]] && [[ "${f[5]}" =~ ^[0-9]{1,12}$ ]] || continue
        [ "${f[3]}" -le $((NOW + 3600)) ] && [ "${f[5]}" -le $((NOW + 3600)) ] || continue
        case "${f[4]}" in none|ratelimited|refused|notfound|timeout|other) ;; *) continue ;; esac
        [ "${f[4]}" = none ] && f[5]=0
        S_DIG[$r]="${f[1]}"; S_CRE[$r]="${f[2]}"; S_OK[$r]="${f[3]}"; S_ERR[$r]="${f[4]}"; S_SINCE[$r]="${f[5]}"
        S_ORDER+=("$r")
    done < <(tc_state_read "$STATE_NAME")
}

# Never fatal: a run that cannot save its state says so in STATE_NOTE.
reg_save() {
    local r newest out=""
    declare -A wrote=()
    for r in ${UNIQ[@]+"${UNIQ[@]}"} ${S_ORDER[@]+"${S_ORDER[@]}"}; do
        [ -n "$r" ] && [ -n "${S_OK[$r]+x}" ] && [ -z "${wrote[$r]+x}" ] || continue
        wrote[$r]=1
        if [ -z "${IN_USE[$r]+x}" ]; then
            newest="${S_OK[$r]}"; [ "${S_SINCE[$r]:-0}" -gt "$newest" ] && newest="${S_SINCE[$r]:-0}"
            [ $(( NOW - newest )) -lt $(( STATE_KEEP_DAYS * 86400 )) ] || continue
        fi
        out="${out}${r}"$'\t'"${S_DIG[$r]:--}"$'\t'"${S_CRE[$r]:--}"$'\t'"${S_OK[$r]}"$'\t'"${S_ERR[$r]:-none}"$'\t'"${S_SINCE[$r]:-0}"$'\n'
    done
    tc_state_write "$STATE_NAME" "$out" \
        || STATE_NOTE="; state not saved ($TC_STATE_WHY), so nothing is cached and lookup failures are not tracked over time"
}

# Runs one registry lookup with its own time limit (the smaller of
# usrInspectTimeout and what is left of RUN_LIMIT), in a process group of its
# own that is killed if the lookup times out. Prints its output; returns its
# exit status (124 or 137: timed out).
reg_inspect() {  # seconds, format, ref
    local pid rc
    timeout -k 5 "$1" "$DOCKER" buildx imagetools inspect --format "$2" "$3" </dev/null 2>&1 &
    pid=$!
    wait "$pid"; rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then kill -KILL -- "-$pid" 2>/dev/null; fi
    return "$rc"
}
# Kind of a failed lookup: ratelimited, refused, notfound, timeout or other.
# Only the registry's rate-limit words count as a rate limit, not the digits
# 429 anywhere in the text (a port, an address, a digest).
err_kind() {  # rc, output
    if [ "$1" -eq 124 ] || [ "$1" -eq 137 ]; then echo timeout
    elif printf '%s\n' "$2" | grep -qiF -e '429 Too Many Requests' -e 'toomanyrequests'; then echo ratelimited
    elif printf '%s\n' "$2" | grep -qiE '401 Unauthorized|403 Forbidden|unauthorized|denied|no basic auth credentials|authentication required'; then echo refused
    elif printf '%s\n' "$2" | grep -qiE 'manifest unknown|no such manifest|name unknown|404 Not Found|: not found'; then echo notfound
    else echo other
    fi
}
last_line() { printf '%s\n' "$1" | grep -v '^[[:space:]]*$' | tail -n 1 | tr -cd '[:print:]' | cut -c1-160; }

# Digest only. This is a single HEAD against the manifest -- asking for the
# image config here is what makes a sweep expensive, so it is deferred.
lookup_digest() {  # ref, out file, seconds
    local ref="$1" out="$2" raw rc digest kind
    [ -e "$BREAKER" ] && { printf '%s\tSKIP\n' "$ref" > "$out"; return; }
    raw="$(reg_inspect "$3" '{{.Manifest.Digest}}' "$ref")"; rc=$?
    digest="$(printf '%s' "$raw" | grep -oE 'sha256:[0-9a-f]{64}' | head -1)"
    if [ "$rc" -eq 0 ] && [ -n "$digest" ]; then
        printf '%s\t%s\n' "$ref" "$digest" > "$out"; return
    fi
    kind="$(err_kind "$rc" "$raw")"
    [ "$kind" = ratelimited ] && : > "$BREAKER"
    printf '%s\tERR\t%s\t%s\n' "$ref" "$kind" "$(last_line "$raw")" > "$out"
}

# Time left for one more lookup, or nothing when too little is left.
lookup_secs() {
    local left=$(( RUN_DEADLINE - $(date +%s) ))
    [ "$left" -ge 5 ] || return 1
    [ "$left" -gt "$TIMEOUT" ] && left="$TIMEOUT"
    printf '%s' "$left"
}

lookup_created() {  # ref, out file, seconds
    local ref="$1" out="$2" raw rc created
    [ -e "$BREAKER" ] && { : > "$out"; return; }
    raw="$(reg_inspect "$3" '{{json .Image}}' "$ref")"; rc=$?
    if [ "$rc" -ne 0 ]; then
        [ "$(err_kind "$rc" "$raw")" = ratelimited ] && : > "$BREAKER"
        : > "$out"; return
    fi
    # .Image is a map keyed by platform on multi-arch images and a bare config
    # on single-arch ones; the first "created" is right in both shapes.
    created="$(printf '%s' "$raw" | grep -oE '"created"[[:space:]]*:[[:space:]]*"[^"]+"' \
              | head -1 | sed 's/.*"\([^"]*\)"$/\1/')"
    [[ "$created" =~ ^[0-9][0-9TZ:.+-]{0,39}$ ]] || created=""
    printf '%s\t%s\n' "$ref" "$created" > "$out"
}

reg_lookup() {
    local r i n m a secs what kind msg c
    local TO_QUERY MOVERS JITTER TTL
    # A long TTL means every host refreshes in one burst. Hosts built from the same
    # image would then all refresh together and hammer the site's shared NAT address,
    # so shave a stable per-host slice of up to 10% off the TTL. Stable, not random:
    # a fresh roll each run would expire entries early at random.
    JITTER=0
    if [ "$CACHE_HOURS" -ge 24 ]; then
        JITTER=$(( $( (hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo host) \
                      | cksum | cut -d' ' -f1 ) % (CACHE_HOURS * 360) ))
    fi
    TTL=$(( CACHE_HOURS * 3600 - JITTER ))

    mapfile -t UNIQ < <(printf '%s\n' ${REFS[@]+"${REFS[@]}"} | sort -u)
    for r in ${UNIQ[@]+"${UNIQ[@]}"}; do IN_USE[$r]=1; done
    # R_DIG: the digest used for this run's comparison; R_SRC: where it came from
    # (cached, queried, stale) or why there is none (ratelimit, deferred, err).

    TO_QUERY=()
    for r in ${UNIQ[@]+"${UNIQ[@]}"}; do
        if [[ "${S_DIG[$r]:-}" == sha256:* ]] && [ "${S_ERR[$r]:-}" = none ] && [ $(( NOW - ${S_OK[$r]:-0} )) -lt "$TTL" ]; then
            R_DIG[$r]="${S_DIG[$r]}"; R_CRE[$r]="${S_CRE[$r]:--}"; R_SRC[$r]=cached
            CACHED=$((CACHED + 1))
        else
            TO_QUERY+=("$r")
        fi
    done
    n=0
    for r in ${TO_QUERY[@]+"${TO_QUERY[@]}"}; do
        [ -e "$BREAKER" ] && break
        while [ "$(jobs -rp | wc -l)" -ge "$MAXPAR" ]; do sleep 0.2; done
        [ -e "$BREAKER" ] && break
        secs="$(lookup_secs)" || { TIMED_OUT_RUN=1; break; }
        n=$((n + 1)); QUERIED=$((QUERIED + 1))
        lookup_digest "$r" "${SCRATCH}/d${n}" "$secs" &
    done
    wait
    for ((i = 1; i <= n; i++)); do
        IFS=$'\t' read -r r what kind msg < "${SCRATCH}/d${i}" 2>/dev/null || continue
        [ -n "$r" ] || continue
        case "$what" in
            sha256:*)
                ATTEMPT[$r]=ok; R_DIG[$r]="$what"; R_SRC[$r]=queried
                [ "${S_DIG[$r]:-}" = "$what" ] && [ "${S_CRE[$r]:--}" != "-" ] && R_CRE[$r]="${S_CRE[$r]}"
                S_DIG[$r]="$what"; S_OK[$r]="$NOW"; S_ERR[$r]=none; S_SINCE[$r]=0
                [ -n "${R_CRE[$r]:-}" ] || S_CRE[$r]="-"
                ;;
            ERR)
                ATTEMPT[$r]="$kind"; R_MSG[$r]="$msg"
                if [ -z "${S_OK[$r]+x}" ]; then S_DIG[$r]="-"; S_CRE[$r]="-"; S_OK[$r]=0; S_ERR[$r]=none; S_SINCE[$r]=0; fi
                if [ "${S_ERR[$r]:-none}" = none ]; then S_SINCE[$r]="$NOW"; fi
                S_ERR[$r]="$kind"
                ;;
        esac
    done

    # No answer this run (rate limited, cut short by the breaker or the time limit):
    # a stale answer beats no answer, so fall back to whatever we knew before. A
    # lookup that failed for another reason is a real failure: unreadable, as before.
    STALE=0
    for r in ${UNIQ[@]+"${UNIQ[@]}"}; do
        [ -n "${R_SRC[$r]:-}" ] && continue
        a="${ATTEMPT[$r]:-}"
        if [ -n "$a" ] && [ "$a" != ratelimited ]; then R_SRC[$r]=err; continue; fi
        if [[ "${S_DIG[$r]:-}" == sha256:* ]]; then
            R_DIG[$r]="${S_DIG[$r]}"; R_CRE[$r]="${S_CRE[$r]:--}"; R_SRC[$r]=stale
            STALE=$((STALE + 1))
        elif [ "$a" = ratelimited ] || [ -e "$BREAKER" ]; then
            R_SRC[$r]=ratelimit
        else
            R_SRC[$r]=deferred
        fi
    done
    MOVERS=()
    for r in ${UNIQ[@]+"${UNIQ[@]}"}; do
        [ -n "${R_DIG[$r]:-}" ] || continue
        [ "${R_CRE[$r]:--}" = "-" ] || continue          # created date already known
        for ((i = 0; i < ${#REFS[@]}; i++)); do
            if [ "${REFS[$i]}" = "$r" ] && [ "${LOCALS[$i]}" != "${R_DIG[$r]}" ]; then
                MOVERS+=("$r"); break
            fi
        done
    done
    m=0
    for r in ${MOVERS[@]+"${MOVERS[@]}"}; do
        [ -e "$BREAKER" ] && break
        while [ "$(jobs -rp | wc -l)" -ge "$MAXPAR" ]; do sleep 0.2; done
        [ -e "$BREAKER" ] && break
        secs="$(lookup_secs)" || { TIMED_OUT_RUN=1; break; }
        m=$((m + 1))
        lookup_created "$r" "${SCRATCH}/c${m}" "$secs" &
    done
    wait
    for ((i = 1; i <= m; i++)); do
        IFS=$'\t' read -r r c < "${SCRATCH}/c${i}" 2>/dev/null || continue
        [ -n "$r" ] && [ -n "$c" ] || continue
        R_CRE[$r]="$c"
        [ "${S_DIG[$r]:-}" = "${R_DIG[$r]:-}" ] && S_CRE[$r]="$c"
    done
    reg_save
}

reg_classify() {  # reference, the digest in use
    local ref="$1" loc="$2" remote created built
    REG_RESULT=""; REG_WHY=""; REG_AGE=""
    remote="${R_DIG[$ref]:-}"; created="${R_CRE[$ref]:-}"; [ "$created" = "-" ] && created=""
    case "${R_SRC[$ref]:-}" in
        ratelimit) REG_RESULT=unchecked; REG_WHY=ratelimit; return 0 ;;
        deferred)  REG_RESULT=unchecked; REG_WHY=deferred; return 0 ;;
        err)       REG_RESULT=unchecked; REG_WHY="${ATTEMPT[$ref]:-other}"; return 0 ;;
    esac
    if [ "$remote" = "$loc" ]; then
        case "$ref" in *@*) REG_RESULT=pinned ;; *) REG_RESULT=current ;; esac
        return 0
    fi
    if [ -n "$created" ]; then
        built="$(date -d "$created" +%s 2>/dev/null)"
        [ -n "$built" ] && [ "$built" -gt 0 ] && REG_AGE=$(( (NOW - built) / 86400 ))
    fi
    # Unknown or nonsensical build date fails open: report rather than hide.
    REG_RESULT=behind
    [ -n "$REG_AGE" ] && [ "$REG_AGE" -lt "$MIN_AGE" ] && REG_RESULT=pending
    return 0
}
# <<< tc-docker registry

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

NOW="$(date +%s)"
NL=$'\n'
FAILED=0
say() { printf '%s\n' "$*"; }

# ---------------------------------------------------------------- status file

# The status file is the contract with the monitor that reads it. Tab separated:
#   updater  version  run-epoch  window(yes|no)  outcome
#   project  name  checked-epoch  result  reason  waiting-windows  window-id
# Every field is non-empty ("-" for none) and has no tab or newline.
declare -A PREV_LINE=() PREV_WAIT=() PREV_WID=()
PREV_NAMES=()
while IFS=$'\t' read -r t_kind t_name t_epoch t_res t_why t_wait t_wid t_extra; do
    [ "${t_kind:-}" = project ] && [ -n "${t_wid:-}" ] && [ -z "${t_extra:-}" ] || continue
    [[ "$t_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] && [[ "$t_epoch" =~ ^[0-9]{1,12}$ ]] || continue
    case "$t_res" in current|updated|skipped|"rolled back"|"rollback failed") ;; *) continue ;; esac
    [[ "$t_wait" =~ ^[0-9]{1,4}$ ]] && [[ "$t_wid" =~ ^(-|[0-9]{8}@[0-9]{1,3})$ ]] || continue
    [ -z "${PREV_LINE[$t_name]+x}" ] || continue
    PREV_LINE[$t_name]="$t_kind$TAB$t_name$TAB$t_epoch$TAB$t_res$TAB$t_why$TAB$t_wait$TAB$t_wid"
    PREV_NAMES+=("$t_name"); PREV_WAIT[$t_name]=$((10#$t_wait)); PREV_WID[$t_name]="$t_wid"
done < <(tc_state_read "$STATUS_NAME")

WINDOW_FILE="$TC_DIR/update-window"
WINDOW_OK=0; WIN_LINES=""
if [ -f "$WINDOW_FILE" ] && [ ! -L "$WINDOW_FILE" ] && [ -r "$WINDOW_FILE" ]; then
    WIN_LINES="$(tc_list "$WINDOW_FILE")"
    tc_window_now "$WIN_LINES" && WINDOW_OK=1
fi

# write_status OUTCOME PROJECT-LINES (each ending in a newline)
write_status() {
    [ "$DRY" -eq 0 ] || return 0
    local plines="$2"
    [ -z "$plines" ] || plines="${plines%"$NL"}$NL"   # a $(...) caller loses the last newline, and the reader drops an unterminated line
    if ! tc_state_write "$STATUS_NAME" "# Written by tc-docker-update; do not edit. One updater line, then one project line each.
# updater<TAB>version<TAB>run epoch<TAB>window configured (yes or no)<TAB>outcome of the run
# project<TAB>name<TAB>checked epoch<TAB>result<TAB>reason<TAB>windows waiting<TAB>window id of the last one counted
updater${TAB}${TC_UPDATE_VERSION}${TAB}${NOW}${TAB}$([ "$WINDOW_OK" -eq 1 ] && echo yes || echo no)${TAB}$1
$plines"; then
        echo "ERROR: could not write the status file: $TC_STATE_WHY${TC_STATE_ERR:+ ($TC_STATE_ERR)}"
        FAILED=1
    fi
}
prev_project_lines() {
    local k out=""
    for k in ${PREV_NAMES[@]+"${PREV_NAMES[@]}"}; do out="$out${PREV_LINE[$k]}$NL"; done
    printf '%s' "$out"
}

WIN_RUN_ID=""
if [ "$RUN_NOW" -eq 0 ]; then
    if [ "$WINDOW_OK" -eq 0 ]; then
        write_status "no window configured" "$(prev_project_lines)"
        [ "$FAILED" -eq 0 ] || exit 1
        echo "No window configured in $WINDOW_FILE (missing, unreadable or not valid): nothing was updated."
        exit 0
    fi
    if [ "$WIN_IN" -eq 0 ]; then
        write_status "outside window" "$(prev_project_lines)"
        exit "$FAILED"
    fi
    WIN_RUN_ID="$WIN_ID"
    echo "Inside the update window, $WIN_LEFT minutes left."
elif [ "$WINDOW_OK" -eq 0 ]; then
    echo "Manual run, the window is ignored. No valid window is configured in $WINDOW_FILE."
else
    echo "Manual run, the window is ignored (now: $([ "$WIN_IN" -eq 1 ] && echo "inside, $WIN_LEFT minutes left" || echo outside))."
fi
[ "$DRY" -eq 0 ] || echo "Dry run: nothing is changed, written or recorded."

# A new project may start only with MARGIN_MINUTES of the window left.
WHY_WINDOW=""
# A manual run has no window, but the component that starts it is stopped after
# 3600 seconds: no new project starts once less than START_RESERVE seconds are left.
RUN_BUDGET=3600; START_RESERVE=1200
window_ok_to_start() {
    if [ "$RUN_NOW" -eq 1 ]; then
        [ $(( $(date +%s) - NOW )) -le $((RUN_BUDGET - START_RESERVE)) ] && return 0
        WHY_WINDOW="not started: this manual run has used over $((RUN_BUDGET - START_RESERVE)) of the $RUN_BUDGET seconds the component is given"
        return 1
    fi
    tc_window_now "$WIN_LINES" && [ "$WIN_IN" -eq 1 ] || { WHY_WINDOW="the window has ended"; return 1; }
    [ "$WIN_LEFT" -ge "$MARGIN_MINUTES" ] || { WHY_WINDOW="less than $MARGIN_MINUTES minutes of the window are left ($WIN_LEFT)"; return 1; }
    return 0
}

# ---------------------------------------------------------------- what is running

image_tag() {  # reference: its tag, latest when it has none
    local r="${1%%@*}"
    case "${r##*/}" in *:*) printf '%s' "${r##*:}" ;; *) printf 'latest' ;; esac
}
image_base() {  # reference: the last part of the image name, lower case
    local r="${1%%@*}"; r="${r##*/}"; r="${r%%:*}"; printf '%s' "${r,,}"
}
# The databases the Services monitor recognises, by image name: pg, my, mongo
# (dumped before an update) and redis (nothing to dump).
db_kind() {
    case "$1" in
        postgres|postgresql|postgis|timescaledb|pgvector|pg-gvm) echo pg ;;
        mysql|mariadb|percona|percona-server) echo my ;;
        mongo|mongodb|mongodb-community-server) echo mongo ;;
        redis|valkey|keydb) echo redis ;;
    esac
}
# A tag that names a version (1.25, v3.7, 16-alpine); anything else is a moving name.
versionish() { [[ "$1" =~ ^[vV]?[0-9][A-Za-z0-9._-]*$ ]]; }
is_proxy() {
    case "$1" in traefik|caddy|nginx-proxy|nginx-proxy-manager) return 0 ;; esac
    return 1
}

if ! ROWS="$(tc_containers)"; then
    echo "ERROR: Docker did not return its container list (docker ps or docker inspect failed 3 times). Nothing was updated."
    exit 1
fi
declare -A K_NAME=() K_SVC=() K_PROJ=() K_REF=() K_IMG=() K_LOC=() K_RES=() K_WHY=()
declare -A P_IDS=() P_DIR=() P_FILES=() P_ENV=() P_AUTO=() P_MANUAL=() P_MINAGE=() P_BAD=()
PROJECTS=(); NONCOMPOSE=(); ALLIDS=()
while IFS=$'\t' read -r id key name running _ _ _ _ transient; do
    [ -n "$id" ] && [ "$running" = true ] || continue
    case "$key" in
        compose:*)
            [ "$transient" = n ] || continue
            proj="${key#compose:}"; proj="${proj%%/*}"
            [ -n "${P_IDS[$proj]+x}" ] || PROJECTS+=("$proj")
            P_IDS[$proj]="${P_IDS[$proj]:-} $id"
            K_SVC[$id]="${key#*/}"; K_PROJ[$id]="$proj"; K_NAME[$id]="$name"; ALLIDS+=("$id") ;;
        unreadable:*) NONCOMPOSE+=("$name (its Compose labels are not plain names)") ;;
        *) NONCOMPOSE+=("$name") ;;
    esac
done <<<"$ROWS"
if [ "${#NONCOMPOSE[@]}" -gt 0 ]; then
    say "Not part of a Compose project, never touched: $(printf '%s, ' "${NONCOMPOSE[@]}" | sed 's/, $//')"
fi

# Labels are untrusted (a container inherits them from its image): each value is
# read JSON-encoded and kept only when it is plain.
UP_FMT='C{{"\t"}}{{.Id}}{{"\t"}}{{json .Config.Image}}{{"\t"}}{{json .Image}}{{"\n"}}{{range $k, $v := .Config.Labels}}L{{"\t"}}{{$.Id}}{{"\t"}}{{json $k}}{{"\t"}}{{json $v}}{{"\n"}}{{end}}'
re_ref='^"([a-zA-Z0-9][a-zA-Z0-9._/:@-]*)"$'
re_img='^"(sha256:[0-9a-f]{64})"$'
re_dir='^"(/[A-Za-z0-9_./ +@:=%-]*)"$'
re_files='^"(/[A-Za-z0-9_./ +@:=%,-]*)"$'
re_days='^"([0-9]{1,3})"$'
if [ "${#ALLIDS[@]}" -gt 0 ]; then
    if ! FACTS="$("$DOCKER" inspect --format "$UP_FMT" "${ALLIDS[@]}" 2>/dev/null)"; then
        echo "ERROR: Docker did not answer docker inspect. Nothing was updated."
        exit 1
    fi
    while IFS=$'\t' read -r t id a b; do
        [ -n "$id" ] && [ -n "${K_SVC[$id]+x}" ] || continue
        proj="${K_PROJ[$id]}"
        case "$t" in
            C)  [[ "$a" =~ $re_ref ]] && K_REF[$id]="${BASH_REMATCH[1]}"
                [[ "$b" =~ $re_img ]] && K_IMG[$id]="${BASH_REMATCH[1]}" ;;
            L)  case "$a" in
                    '"com.docker.compose.project.working_dir"')
                        [[ "$b" =~ $re_dir ]] && P_DIR[$proj]="${BASH_REMATCH[1]}" ;;
                    '"com.docker.compose.project.config_files"')
                        [[ "$b" =~ $re_files ]] && P_FILES[$proj]="${BASH_REMATCH[1]}" ;;
                    '"com.docker.compose.project.environment_file"')
                        [[ "$b" =~ $re_files ]] && P_ENV[$proj]="${BASH_REMATCH[1]}" || P_ENV[$proj]="?" ;;
                    '"tc.update"')
                        case "$b" in
                            '"auto"') P_AUTO[$proj]=1 ;;
                            '"manual"') P_MANUAL[$proj]=1 ;;
                            *) P_BAD[$proj]="the tc.update label is neither auto nor manual" ;;
                        esac ;;
                    '"tc.update.min-age-days"')
                        if [[ "$b" =~ $re_days ]] && [ $((10#${BASH_REMATCH[1]})) -le 365 ]; then
                            [ "$((10#${BASH_REMATCH[1]}))" -gt "${P_MINAGE[$proj]:--1}" ] && P_MINAGE[$proj]=$((10#${BASH_REMATCH[1]}))
                        else
                            P_BAD[$proj]="the tc.update.min-age-days label is not a number from 0 to 365"
                        fi ;;
                esac ;;
        esac
    done <<<"$FACTS"
fi

# The digest each container's image has from its registry, as the Images monitor reads it.
declare -A IMG_DIGS=()
if [ "${#ALLIDS[@]}" -gt 0 ]; then
    uimgs="$(for id in "${ALLIDS[@]}"; do printf '%s\n' "${K_IMG[$id]:-}"; done | grep -v '^$' | sort -u)"
    if [ -n "$uimgs" ]; then
        # shellcheck disable=SC2086  # one image id per word
        IOUT="$("$DOCKER" image inspect -f '{{json .Id}}{{"\t"}}{{json .RepoDigests}}' $uimgs 2>/dev/null)" || IOUT=""
        while IFS=$'\t' read -r a b; do
            [[ "$a" =~ $re_img ]] || continue
            IMG_DIGS[${BASH_REMATCH[1]}]="$(printf '%s' "$b" | sed -e 's/^\[//' -e 's/\]$//' -e 's/","/\n/g' -e 's/"//g')"
        done <<<"$IOUT"
    fi
fi

REFS=(); LOCALS=()
for id in ${ALLIDS[@]+"${ALLIDS[@]}"}; do
    ref="${K_REF[$id]:-}"
    case "$ref" in
        "") K_RES[$id]=local; continue ;;
        *@sha256:*) K_RES[$id]=pinned; continue ;;
    esac
    r="${ref%%@*}"
    case "${r##*/}" in *:*) repo="${r%:*}" ;; *) repo="$r" ;; esac
    loc=""
    while IFS= read -r d; do
        [[ "$d" == *"${repo}@"* ]] || continue
        loc="${d#*@}"; loc="${loc%%@*}"; break
    done <<<"${IMG_DIGS[${K_IMG[$id]:-none}]:-}"
    if [[ ! "$loc" =~ ^sha256:[0-9a-f]{64}$ ]]; then K_RES[$id]=local; continue; fi
    K_LOC[$id]="$loc"; REFS+=("$ref"); LOCALS+=("$loc")
done

BUILDX=1
timeout -k 2 10 "$DOCKER" buildx version >/dev/null 2>&1 || BUILDX=0
COMPOSE_OK=1
timeout -k 2 10 "$DOCKER" compose version >/dev/null 2>&1 || COMPOSE_OK=0

if [ "${#REFS[@]}" -gt 0 ] && [ "$BUILDX" -eq 1 ]; then
    SCRATCH="$(mktemp -d)" || { echo "ERROR: cannot create a temporary directory"; exit 1; }
    BREAKER="${SCRATCH}/rate-limited"   # the registry block set it before SCRATCH existed
    RUN_DEADLINE=$(( NOW + 600 )); TIMEOUT=30; MAXPAR=4; CACHE_HOURS=1
    STATE_NAME="update-image-digests.tsv"; STATE_KEEP_DAYS=30
    MIN_AGE="$MIN_AGE_DAYS"
    reg_load
    reg_lookup
fi
for id in ${ALLIDS[@]+"${ALLIDS[@]}"}; do
    [ -z "${K_RES[$id]:-}" ] || continue
    if [ "$BUILDX" -eq 0 ]; then K_RES[$id]=unchecked; K_WHY[$id]="docker buildx is missing"; continue; fi
    MIN_AGE="${P_MINAGE[${K_PROJ[$id]}]:-$MIN_AGE_DAYS}"
    reg_classify "${K_REF[$id]}" "${K_LOC[$id]}"
    case "$REG_RESULT" in
        unchecked) K_RES[$id]=unchecked; K_WHY[$id]="$REG_WHY" ;;
        pinned) K_RES[$id]=pinned ;;
        *) K_RES[$id]="$REG_RESULT" ;;
    esac
done

# ---------------------------------------------------------------- hooks

# hook_check FILE: 0 usable, 1 there is none, 2 refused (HOOK_WHY says why). A
# hook runs only when it and every directory above it is owned by root and not
# writable by group or others.
HOOK_WHY=""
hook_check() {
    local f="$1" p real mode
    { [ -e "$f" ] || [ -L "$f" ]; } || return 1
    if [ -L "$f" ]; then HOOK_WHY="it is a symlink"; return 2; fi
    if [ ! -f "$f" ]; then HOOK_WHY="it is not a regular file"; return 2; fi
    real="$(readlink -f -- "$f")" || { HOOK_WHY="it cannot be resolved"; return 2; }
    p="$real"
    while :; do
        mode="$(stat -c %a -- "$p" 2>/dev/null)"
        if [ "$(stat -c %u -- "$p" 2>/dev/null)" != 0 ]; then HOOK_WHY="$p is not owned by root"; return 2; fi
        if [ -z "$mode" ] || [ $(( 8#$mode & 8#022 )) -ne 0 ]; then HOOK_WHY="$p can be written by group or others"; return 2; fi
        [ "$p" != / ] || break
        p="$(dirname -- "$p")"
    done
    [ -x "$f" ] || { HOOK_WHY="it is not executable"; return 2; }
    return 0
}
# run_hook PROJECT NAME SERVICES: runs the hook with a time limit and a clean
# environment; its output is not shown (it may hold anything). Returns its exit status.
run_hook() {
    local real
    real="$(readlink -f -- "$HOOKS_DIR/$1/$2")" || return 1
    ( cd "${P_DIR[$1]}" && env -i PATH="$PATH" HOME=/root TC_UPDATE_PROJECT="$1" TC_UPDATE_WORKDIR="${P_DIR[$1]}" \
        TC_UPDATE_SERVICES="$3" timeout -k 10 "$HOOK_SECONDS" "$real" </dev/null >/dev/null 2>&1 )
}

# ---------------------------------------------------------------- the plan

# plan_project PROJECT sets PL_KIND (current, skip or update), PL_WHY, PL_BEHIND
# (the services whose image is behind) and PL_WAIT (1 when something is behind
# and old enough to count).
PL_KIND=""; PL_WHY=""; PL_BEHIND=""; PL_WAIT=0
plan_project() {
    local P="$1" id svc res behind="" pend="" unch="" loc="" pinned="" tag base kind f h rc
    local -a fl
    PL_KIND=current; PL_WHY="up to date"; PL_BEHIND=""; PL_WAIT=0
    for id in ${P_IDS[$P]}; do
        svc="${K_SVC[$id]}"; res="${K_RES[$id]:-local}"
        case "$res" in
            behind) behind="$behind $svc" ;;
            pending) pend="$pend $svc" ;;
            unchecked) unch="$unch $svc (${K_WHY[$id]:-unknown})" ;;
            local) loc="$loc $svc" ;;
            pinned) pinned="$pinned $svc" ;;
        esac
    done
    if [ -z "$behind" ]; then
        if [ -n "$unch" ]; then PL_KIND=skip; PL_WHY="the registry could not be asked about:${unch}"
        elif [ -n "$pend" ]; then PL_WHY="a newer build exists but is not ${P_MINAGE[$P]:-$MIN_AGE_DAYS} days old yet"; fi
        [ -z "$pinned" ] || PL_WHY="$PL_WHY; pinned by digest, nothing to do:$pinned"
        return 0
    fi
    PL_BEHIND="$(printf '%s\n' $behind | sort -u | tr '\n' ' ' | sed 's/ $//')"
    PL_WAIT=1; PL_KIND=skip
    if [ -n "${P_MANUAL[$P]:-}" ]; then PL_WHY="a container is labelled tc.update=manual"; return 0; fi
    if [ -n "${P_BAD[$P]:-}" ]; then PL_WHY="${P_BAD[$P]}"; return 0; fi
    if [ -n "$loc" ]; then PL_WHY="not from a registry, so it cannot be pulled:$loc"; return 0; fi
    # A pull and up act on the whole project: a service that is not behind and allowed holds it back.
    if [ -n "$pend" ]; then PL_WHY="the project moves together, and a newer build of${pend} is not ${P_MINAGE[$P]:-$MIN_AGE_DAYS} days old yet"; return 0; fi
    if [ -n "$unch" ]; then PL_WHY="the project moves together, and the registry could not be asked about:${unch}"; return 0; fi
    for id in ${P_IDS[$P]}; do
        [ "${K_RES[$id]:-}" = behind ] || continue
        tag="$(image_tag "${K_REF[$id]}")"; base="$(image_base "${K_REF[$id]}")"; kind="$(db_kind "$base")"
        versionish "$tag" && continue
        if [ -n "$kind" ]; then
            PL_WHY="${K_SVC[$id]} is a database ($base) on the moving tag $tag, which is never updated automatically"; return 0
        fi
        if [ -z "${P_AUTO[$P]:-}" ]; then
            PL_WHY="${K_SVC[$id]} is on the moving tag $tag; label a container of the project tc.update=auto to allow it"; return 0
        fi
    done
    if [ "$COMPOSE_OK" -eq 0 ]; then PL_WHY="docker compose is not available on this host"; return 0; fi
    if [ -z "${P_DIR[$P]:-}" ] || [ ! -d "${P_DIR[$P]}" ]; then PL_WHY="the project's working directory is not readable from its labels or is gone"; return 0; fi
    if [ -z "${P_FILES[$P]:-}" ]; then PL_WHY="the project's Compose file is not named plainly in its labels"; return 0; fi
    IFS=, read -ra fl <<<"${P_FILES[$P]}"
    for f in "${fl[@]}"; do
        [ -f "$f" ] || { PL_WHY="a Compose file named in the project's labels is gone"; return 0; }
    done
    if [ -n "${P_ENV[$P]:-}" ]; then
        IFS=, read -ra fl <<<"${P_ENV[$P]}"
        for f in "${fl[@]}"; do
            [ -f "$f" ] || { PL_WHY="an env file named in the project's labels is not plain or is gone"; return 0; }
        done
    fi
    for h in pre-update update post-update; do
        hook_check "$HOOKS_DIR/$P/$h"; rc=$?
        if [ "$rc" -eq 2 ]; then PL_WHY="the $h hook is refused: $HOOK_WHY"; return 0; fi
    done
    PL_KIND=update; PL_WHY="services behind: $PL_BEHIND"
    return 0
}

# ---------------------------------------------------------------- recording

declare -A R_STATE=() R_WHY=() R_WAIT=() R_WID=()
# record PROJECT STATE REASON WAITING(0 or 1)
record() {
    local p="$1" w=0 id="-" prevw="${PREV_WAIT[$1]:-0}" previd="${PREV_WID[$1]:--}"
    if [ "$4" -eq 1 ]; then
        w="$prevw"; id="$previd"
        if [ -n "$WIN_RUN_ID" ] && [ "$previd" != "$WIN_RUN_ID" ]; then w=$((prevw + 1)); id="$WIN_RUN_ID"; fi
        [ "$w" -le 9999 ] || w=9999
    fi
    R_STATE[$p]="$2"; R_WAIT[$p]="$w"; R_WID[$p]="$id"
    R_WHY[$p]="$(printf '%s' "$3" | tr -cd '[:print:]' | cut -c1-300)"
    case "$2" in "rolled back"|"rollback failed") FAILED=1 ;; esac
    say "project $p: $2 - ${R_WHY[$p]}"
}

# ---------------------------------------------------------------- the service checks

PROBE_TIMEOUT=5; CHECK_PORTS=yes; CHECK_ROUTES=yes; CHECK_SOFTWARE=yes
tc_svc_left_out() { return 1; }
declare -A PROJ_NAME=() SNAP_PASS=() SNAP_FAIL=() SNAP_DESC=()
SNAP_KEYS=""
# svc_snapshot: runs every service check that applies to PROJ_NAME's containers
# (built from every running container, so a reverse proxy elsewhere still
# answers for a route). SNAP_KEYS names the checks that passed.
svc_snapshot() {
    local -a ids; local raw i key nm rc
    SNAP_PASS=(); SNAP_FAIL=(); SNAP_DESC=(); SNAP_KEYS=""
    mapfile -t ids < <("$DOCKER" ps -q --no-trunc 2>/dev/null)
    [ "${#ids[@]}" -gt 0 ] || return 0
    raw="$(timeout -k 5 60 "$DOCKER" inspect --format "$INSPECT_FMT" "${ids[@]}" 2>/dev/null)" || return 1
    tc_svc_load "$(tc_svc_facts "$raw")"
    tc_svc_entry
    tc_svc_build
    for ((i = 0; i < ${#CK_KEY[@]}; i++)); do
        key="${CK_KEY[$i]}"; nm="${key%%|*}"
        [ -n "${PROJ_NAME[$nm]+x}" ] || continue
        tc_svc_run "$i"; rc=$?
        if [ "$rc" -eq 1 ]; then sleep 1; tc_svc_run "$i"; rc=$?; fi
        SNAP_DESC[$key]="${CK_DESC[$i]}"
        case "$rc" in
            0) SNAP_PASS[$key]=1; SNAP_KEYS="$SNAP_KEYS$key$NL" ;;
            1) SNAP_FAIL[$key]="$PROBE_DETAIL" ;;
        esac
    done
    return 0
}

# ---------------------------------------------------------------- verification

declare -A BEFORE_RUN=() NEW_IMG=() BEFORE_RC=() BEFORE_UNH=()
BEFORE_SVCS=""
BEFORE_KEYS=""
VERIFY_WHY=""
# verify_state PROJECT [before]: with "before" it only records each container's
# restart count (by id) and each service's unhealthy state, to judge by later.
verify_state() {
    local P="$1" rows id key running tr svc out sid status exitc restarting count health img s fmt_a fmt_b
    local -a ids=(); local -A idsvc=() seen=()
    VERIFY_WHY=""; NEW_IMG=()
    if ! rows="$(tc_containers)"; then VERIFY_WHY="Docker did not return its container list"; return 1; fi
    while IFS=$'\t' read -r id key _ running _ _ _ _ tr; do
        [ -n "$id" ] && [ "$tr" = n ] || continue
        case "$key" in "compose:$P/"*) ;; *) continue ;; esac
        ids+=("$id"); idsvc[$id]="${key#*/}"
    done <<<"$rows"
    if [ "${#ids[@]}" -gt 0 ]; then
        # Newer docker formats inspect output as a map, where a missing .State.Health is an
        # error; older ones format a struct, where index is an error. The map form first.
        fmt_b='{{.Id}}{{"\t"}}{{.State.Status}}{{"\t"}}{{.State.ExitCode}}{{"\t"}}{{.State.Restarting}}{{"\t"}}{{.RestartCount}}{{"\t"}}'
        fmt_a="$fmt_b"'{{with index .State "Health"}}{{.Status}}{{else}}none{{end}}{{"\t"}}{{.Image}}'
        fmt_b="$fmt_b"'{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}{{"\t"}}{{.Image}}'
        out="$("$DOCKER" inspect -f "$fmt_a" "${ids[@]}" 2>&1)" \
            || out="$("$DOCKER" inspect -f "$fmt_b" "${ids[@]}" 2>&1)" \
            || { VERIFY_WHY="Docker did not answer docker inspect: $(last_line "$out")"; return 1; }
        while IFS=$'\t' read -r sid status exitc restarting count health img; do
            [ -n "$sid" ] && [ -n "${idsvc[$sid]+x}" ] || continue
            svc="${idsvc[$sid]}"
            [[ "$exitc" =~ ^[0-9]+$ ]] && [[ "$count" =~ ^[0-9]+$ ]] || continue
            if [ "${2:-}" = before ]; then
                BEFORE_RC[$sid]="$count"; [ "$health" != unhealthy ] || BEFORE_UNH[$svc]=1
                continue
            fi
            if [ "$status" = running ]; then
                seen[$svc]=1; NEW_IMG[$svc]="$img"
                [ "$restarting" != true ] && [ $((count - ${BEFORE_RC[$sid]:-0})) -lt 3 ] || { VERIFY_WHY="$svc is restart-looping"; return 1; }
                case "$health" in
                    unhealthy) [ -n "${BEFORE_UNH[$svc]+x}" ] || { VERIFY_WHY="$svc reports unhealthy"; return 1; } ;;
                    starting) VERIFY_WHY="$svc is still starting"; return 1 ;;
                esac
            elif [ "$status" = restarting ]; then
                VERIFY_WHY="$svc is restart-looping"; return 1
            elif [ -n "${BEFORE_RUN[$svc]+x}" ] && [ -z "${seen[$svc]+x}" ]; then
                :  # judged below, once every container of the service has been seen
            elif [ "$exitc" -ne 0 ]; then
                VERIFY_WHY="$svc exited with code $exitc"; return 1
            fi
        done <<<"$out"
    fi
    [ "${2:-}" != before ] || return 0
    for s in $BEFORE_SVCS; do
        [ -n "${seen[$s]+x}" ] || { VERIFY_WHY="$s was running before and is not running now"; return 1; }
    done
    return 0
}
verify_checks() {
    local key
    svc_snapshot || { VERIFY_WHY="the service checks could not be made"; return 1; }
    while IFS= read -r key; do
        [ -n "$key" ] || continue
        if [ -z "${SNAP_PASS[$key]+x}" ]; then
            VERIFY_WHY="a service check that passed before fails: ${BEFORE_DESC[$key]:-$key} (${SNAP_FAIL[$key]:-not made})"
            return 1
        fi
    done <<<"$BEFORE_KEYS"
    return 0
}
declare -A BEFORE_DESC=()
# verify_loop PROJECT: up to three tries, SETTLE_SECONDS apart.
verify_loop() {
    local try
    for try in 1 2 3; do
        sleep "$SETTLE_SECONDS"
        if verify_state "$1" && verify_checks; then return 0; fi
    done
    return 1
}

# ---------------------------------------------------------------- dumps

# dump_project PROJECT: a dump of every recognised database in the project, in
# $DUMP_ROOT/PROJECT, root-only. The credentials are read inside the container,
# from its own environment, and never leave it; the dump tool's own messages are
# not shown. Returns 1, with DUMP_WHY, when one fails.
DUMP_WHY=""; DUMP_FILES=""
dump_project() {
    local P="$1" id svc kind cmd ext dir out tmp rc base rest f n=0
    local -a old
    DUMP_WHY=""; DUMP_FILES=""
    for id in ${P_IDS[$P]}; do
        kind="$(db_kind "$(image_base "${K_REF[$id]}")")"
        case "$kind" in
            pg) ext=sql.gz
                cmd='PGPASSWORD="${POSTGRES_PASSWORD:-}"; export PGPASSWORD; pg_dumpall -U "${POSTGRES_USER:-postgres}"' ;;
            my) ext=sql.gz
                cmd='MYSQL_PWD="${MARIADB_ROOT_PASSWORD:-${MYSQL_ROOT_PASSWORD:-}}"; export MYSQL_PWD; if command -v mariadb-dump >/dev/null 2>&1; then mariadb-dump -uroot --all-databases --single-transaction; else mysqldump -uroot --all-databases --single-transaction; fi' ;;
            mongo) ext=archive.gz
                cmd='if [ -n "${MONGO_INITDB_ROOT_USERNAME:-}" ]; then mongodump --archive --username "$MONGO_INITDB_ROOT_USERNAME" --password "${MONGO_INITDB_ROOT_PASSWORD:-}" --authenticationDatabase admin; else mongodump --archive; fi' ;;
            *) continue ;;
        esac
        svc="${K_SVC[$id]}"; dir="$DUMP_ROOT/$P"
        install -d -m 700 "$DUMP_ROOT" "$dir" || { DUMP_WHY="$dir cannot be created"; return 1; }
        out="$dir/$svc-$NOW.$ext"; tmp="$out.tmp"
        ( umask 077; set -o pipefail
          timeout -k 30 "$DUMP_SECONDS" "$DOCKER" exec "$id" sh -c "$cmd" </dev/null 2>/dev/null | gzip -c >"$tmp" ); rc=$?
        if [ "$rc" -ne 0 ] || [ "$(gzip -dc "$tmp" 2>/dev/null | head -c 1 | wc -c)" -eq 0 ]; then
            rm -f -- "$tmp"; DUMP_WHY="the database dump of $svc failed (exit $rc)"; return 1
        fi
        mv -f -- "$tmp" "$out" || { rm -f -- "$tmp"; DUMP_WHY="the dump of $svc could not be saved"; return 1; }
        DUMP_FILES="$DUMP_FILES $out"
        # Keep the newest DUMPS_KEPT of this service's dumps.
        old=()
        for f in "$dir/$svc"-*; do
            base="${f##*/}"; rest="${base#"$svc"-}"
            [[ "$rest" =~ ^([0-9]+)\.[a-z]+\.gz$ ]] && old+=("${BASH_REMATCH[1]} $f")
        done
        n=0
        while IFS=' ' read -r _ f; do
            n=$((n + 1)); [ "$n" -gt "$DUMPS_KEPT" ] && rm -f -- "$f"
        done < <(printf '%s\n' ${old[@]+"${old[@]}"} | sort -rn)
    done
    return 0
}

# ---------------------------------------------------------------- updating one project

COMPOSE_ARGS=()
# compose SECONDS ARGS...: output in COMPOSE_OUT, status returned
COMPOSE_OUT=""
compose() {
    local secs="$1"; shift
    COMPOSE_OUT="$(cd "$WORKDIR" && timeout -k 30 "$secs" "$DOCKER" "${COMPOSE_ARGS[@]}" "$@" </dev/null 2>&1)"
}
RB_IMG=(); RB_REF=()

# rollback PROJECT: every original reference points back at the image it had,
# and the project is brought up again without pulling.
rollback() {
    local i
    for ((i = 0; i < ${#RB_IMG[@]}; i++)); do
        [ -n "${RB_REF[$i]}" ] && "$DOCKER" tag "${RB_IMG[$i]}" "${RB_REF[$i]}" >/dev/null 2>&1
    done
    compose "$UP_SECONDS" up -d || { VERIFY_WHY="docker compose up failed: $(last_line "$COMPOSE_OUT")"; return 1; }
    verify_loop "$1"
}

update_project() {
    local P="$1" id svc img i rc hrc hook_changed why dbnote="" k
    local -a fl
    WORKDIR="${P_DIR[$P]}"
    COMPOSE_ARGS=(compose --project-name "$P" --project-directory "$WORKDIR")
    IFS=, read -ra fl <<<"${P_FILES[$P]}"
    if [ -n "${P_ENV[$P]:-}" ]; then
        IFS=, read -ra fl <<<"${P_ENV[$P]}"
        for i in "${fl[@]}"; do COMPOSE_ARGS+=(--env-file "$i"); done
        IFS=, read -ra fl <<<"${P_FILES[$P]}"
    fi
    for i in "${fl[@]}"; do COMPOSE_ARGS+=(-f "$i"); done
    PROJ_NAME=(); BEFORE_RUN=(); BEFORE_SVCS=""; RB_IMG=(); RB_REF=()
    for id in ${P_IDS[$P]}; do
        PROJ_NAME[${K_NAME[$id]}]=1
        BEFORE_RUN[${K_SVC[$id]}]=1; BEFORE_SVCS="$BEFORE_SVCS ${K_SVC[$id]}"
        case "$(db_kind "$(image_base "${K_REF[$id]}")")" in pg|my|mongo) dbnote=1 ;; esac
    done

    hook_check "$HOOKS_DIR/$P/pre-update"; rc=$?
    if [ "$rc" -eq 2 ]; then record "$P" skipped "the pre-update hook is refused: $HOOK_WHY, so nothing was changed" 1; return 0; fi
    if [ "$rc" -eq 0 ]; then
        run_hook "$P" pre-update "$PL_BEHIND"; rc=$?
        if [ "$rc" -ne 0 ]; then record "$P" skipped "the pre-update hook exited with $rc (124 is its time limit), so nothing was changed" 1; return 0; fi
    fi

    BEFORE_RC=(); BEFORE_UNH=()
    if ! verify_state "$P" before; then record "$P" skipped "the state of the project could not be read ($VERIFY_WHY), so nothing was changed" 1; return 0; fi
    if ! svc_snapshot; then record "$P" skipped "the service checks could not be made, so nothing was changed" 1; return 0; fi
    BEFORE_KEYS="$SNAP_KEYS"; BEFORE_DESC=()
    while IFS= read -r k; do [ -z "$k" ] || BEFORE_DESC[$k]="${SNAP_DESC[$k]}"; done <<<"$BEFORE_KEYS"

    if ! dump_project "$P"; then record "$P" skipped "$DUMP_WHY, so nothing was changed" 1; return 0; fi

    # Rollback tags: each service's current image, kept under a name of ours.
    for id in ${P_IDS[$P]}; do
        svc="${K_SVC[$id]}"; img="${K_IMG[$id]:-}"
        [ -n "$img" ] || continue
        if ! "$DOCKER" tag "$img" "tc-rollback/${P,,}-${svc,,}:$NOW" >/dev/null 2>&1; then
            record "$P" skipped "the rollback tag for $svc could not be made, so nothing was changed" 1; return 0
        fi
        RB_IMG+=("$img"); RB_REF+=("${K_REF[$id]:-}")
    done

    # A hook refused now (it was usable when planned) skips the project, as when planning.
    hook_check "$HOOKS_DIR/$P/update"; hrc=$?
    if [ "$hrc" -eq 2 ]; then record "$P" skipped "the update hook is refused: $HOOK_WHY, so nothing was changed" 1; return 0; fi

    # From here on the project changes; a failure is rolled back.
    why=""
    if [ "$hrc" -eq 0 ]; then
        run_hook "$P" update "$PL_BEHIND"; rc=$?
        [ "$rc" -eq 0 ] || why="the update hook exited with $rc (124 is its time limit)"
    else
        compose "$PULL_SECONDS" pull; rc=$?
        if [ "$rc" -ne 0 ]; then why="docker compose pull failed (exit $rc): $(last_line "$COMPOSE_OUT")"
        else
            compose "$UP_SECONDS" up -d; rc=$?
            [ "$rc" -eq 0 ] || why="docker compose up failed (exit $rc): $(last_line "$COMPOSE_OUT")"
        fi
    fi
    if [ -z "$why" ]; then
        verify_loop "$P" || why="$VERIFY_WHY"
    fi
    hook_changed=""
    if [ -z "$why" ]; then
        for id in ${P_IDS[$P]}; do
            svc="${K_SVC[$id]}"
            [ "${NEW_IMG[$svc]:-}" = "${K_IMG[$id]:-}" ] || case " $hook_changed " in *" $svc "*) ;; *) hook_changed="$hook_changed $svc" ;; esac
        done
        hook_changed="${hook_changed# }"
        hook_check "$HOOKS_DIR/$P/post-update"; rc=$?
        if [ "$rc" -eq 2 ]; then
            why="the post-update hook is refused: $HOOK_WHY"   # the project has changed by now: a failed verification
        elif [ "$rc" -eq 0 ]; then
            run_hook "$P" post-update "$hook_changed"; rc=$?
            [ "$rc" -eq 0 ] || why="the post-update hook exited with $rc (124 is its time limit)"
        fi
    fi
    if [ -z "$why" ]; then
        record "$P" updated "services changed: ${hook_changed:-none}" 0
        return 0
    fi
    if rollback "$P"; then
        record "$P" "rolled back" "$why; the old images are running again${dbnote:+; the project has a database, restore its dump if the new version changed data: ${DUMP_FILES# }}" 1
    else
        record "$P" "rollback failed" "$why; rolling back also failed ($VERIFY_WHY); a person must look at it${dbnote:+; dump: ${DUMP_FILES# }}" 1
    fi
    return 0
}

# ---------------------------------------------------------------- run

# The project with the reverse proxy goes last, so a broken proxy does not make
# every other project's checks fail.
ORDER_P=(); LAST_P=()
for P in ${PROJECTS[@]+"${PROJECTS[@]}"}; do
    px=0
    for id in ${P_IDS[$P]}; do is_proxy "$(image_base "${K_REF[$id]:-}")" && px=1; done
    if [ "$px" -eq 1 ]; then LAST_P+=("$P"); else ORDER_P+=("$P"); fi
done
ORDER_P+=(${LAST_P[@]+"${LAST_P[@]}"})

STOP=0
for P in ${ORDER_P[@]+"${ORDER_P[@]}"}; do
    if ! [[ "$P" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then continue; fi
    plan_project "$P"
    case "$PL_KIND" in
        current) record "$P" current "$PL_WHY" 0 ;;
        skip) record "$P" skipped "$PL_WHY" "$PL_WAIT" ;;
        update)
            if [ "$DRY" -eq 1 ]; then
                say "project $P: would update - $PL_WHY"
            elif [ "$STOP" -eq 1 ]; then
                record "$P" skipped "not attempted: an earlier project failed in this run" 1
            elif ! window_ok_to_start; then
                record "$P" skipped "$WHY_WINDOW" 1
            else
                say "project $P: updating ($PL_WHY)"
                update_project "$P"
                case "${R_STATE[$P]:-}" in "rolled back"|"rollback failed") STOP=1 ;; esac
            fi ;;
    esac
done

# Rollback tags older than ROLLBACK_KEEP_DAYS go; the prune never removes a tagged image.
if [ "$DRY" -eq 0 ]; then
    n=0
    while IFS= read -r ref; do
        [[ "$ref" =~ ^tc-rollback/[a-z0-9._/-]+:([0-9]{1,12})$ ]] || continue
        [ $((NOW - 10#${BASH_REMATCH[1]})) -gt $((ROLLBACK_KEEP_DAYS * 86400)) ] || continue
        "$DOCKER" rmi "$ref" >/dev/null 2>&1 && n=$((n + 1))
    done < <("$DOCKER" image ls --format '{{.Repository}}:{{.Tag}}' 2>/dev/null)
    [ "$n" -eq 0 ] || say "Rollback tags removed (older than $ROLLBACK_KEEP_DAYS days): $n"
fi

lines=""
for P in ${ORDER_P[@]+"${ORDER_P[@]}"}; do
    [ -n "${R_STATE[$P]+x}" ] || continue
    lines="${lines}project${TAB}$P${TAB}$NOW${TAB}${R_STATE[$P]}${TAB}${R_WHY[$P]}${TAB}${R_WAIT[$P]}${TAB}${R_WID[$P]}$NL"
done
write_status ran "$lines"
exit "$FAILED"
EOS

# Writes $2 to $1 (mode $3) if it differs. Sets WROTE=1 when it did, or would.
WROTE=0
put_file() {
    local path="$1" content="$2" mode="$3"
    if [ -f "$path" ] && [ "$(cat "$path")" = "${content%$'\n'}" ]; then
        return 0
    fi
    WROTE=1
    [ "$usrMode" = "apply" ] || return 0
    mkdir -p "$(dirname "$path")" || return 1
    printf '%s\n' "${content%$'\n'}" >"$path.tmp" && chmod "$mode" "$path.tmp" \
        && mv -f "$path.tmp" "$path" || return 1
}
# put_file, and one line saying what happened.
step_file() {  # path content mode
    WROTE=0
    put_file "$1" "$2" "$3" || return 1
    if [ "$WROTE" -eq 0 ]; then say "$1: already as it should be."
    elif [ "$usrMode" = "report" ]; then say "$1: REPORT MODE, would write it."
    else say "$1: written."; fi
}

# ---------------------------------------------------------------- files and timer

install_section() {
    if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
        say "Updater: this host is not running systemd; nothing was installed."
        return 3
    fi
    # Requisite, not Requires: the updater runs only while Docker is already
    # running, and starting it never starts Docker. Without a docker.service
    # unit the lines are left out and the updater checks Docker itself.
    local svc timer conf win deps="" changed=0
    if [ "$(systemctl show docker.service -p LoadState 2>/dev/null)" = "LoadState=loaded" ]; then
        deps="
Requisite=docker.service
After=docker.service"
    else
        say "Updater: this host has no docker.service unit, so the service is written without a dependency on it; the updater checks for itself whether Docker is running."
    fi
    svc="[Unit]
Description=Apply Docker image updates inside the maintenance window (TechCollective)
Documentation=https://github.com/TechCollective/DattoRMM_Components/tree/main/Scripts/docker-configure-image-updates-lin$deps

[Service]
Type=oneshot
TimeoutStartSec=3h
ExecStart=$UPDATE_BIN"
    timer="[Unit]
Description=Hourly check for a Docker image update window (TechCollective)

[Timer]
OnCalendar=hourly
RandomizedDelaySec=10min
FixedRandomDelay=true

[Install]
WantedBy=timers.target"
    conf="# Written by the Datto RMM component \"Docker - Configure Image Updates [Lin]\".
# Re-run the component to change these; edits here are overwritten.
MIN_AGE_DAYS=$usrMinAgeDays
ROLLBACK_KEEP_DAYS=$usrRollbackKeepDays
DUMPS_KEPT=$usrDumpsKept
MARGIN_MINUTES=$usrMarginMinutes
SETTLE_SECONDS=$usrSettleSeconds"

    if [ "$usrMode" = "apply" ]; then
        mkdir -p /etc/tc-docker && chmod 755 /etc/tc-docker || return 1
        install -d -m 700 -o root -g root /etc/tc-docker/hooks || return 1
    fi
    [ -d /etc/tc-docker/hooks ] && say "/etc/tc-docker/hooks: there (root-only), holds a folder per project name." \
        || say "/etc/tc-docker/hooks: REPORT MODE, would be created empty, root-only."

    step_file "$UPDATE_BIN" "$UPDATE_SCRIPT" 755 || return 1
    step_file "$UPDATE_CONF" "$conf" 644 || return 1
    WROTE=0
    put_file "$UNIT_DIR/$UNIT_NAME.service" "$svc" 644 || return 1
    changed=$WROTE
    put_file "$UNIT_DIR/$UNIT_NAME.timer" "$timer" 644 || return 1
    changed=$(( changed | WROTE ))
    if [ "$changed" -eq 1 ]; then
        [ "$usrMode" = "report" ] && say "Timer: REPORT MODE, would install or update $UNIT_NAME.service and .timer (hourly, only while Docker is running)." \
            || say "Timer: installed $UNIT_NAME.service and .timer (hourly, only while Docker is running)."
    else
        say "Timer: already installed."
    fi

    # The window: only ever written from usrWindow, never invented.
    if [ -n "$WINDOW_LINES" ]; then
        win="# Update window: DAYS HH:MM-HH:MM TIMEZONE, one per line. Written by the Datto RMM
# component \"Docker - Configure Image Updates [Lin]\" from its usrWindow variable.
$WINDOW_LINES"
        step_file "$TC_DIR/update-window" "$win" 644 || return 1
    elif [ -s "$TC_DIR/update-window" ] && tc_window_now "$(sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$TC_DIR/update-window" | grep -v '^$')"; then
        say "Window: usrWindow is blank; the existing $TC_DIR/update-window is kept:"
        sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$TC_DIR/update-window" | grep -v '^$' | sed 's/^/  /'
    else
        say "WARNING: no window is configured (usrWindow is blank and $TC_DIR/update-window is missing or not valid). The updater will change nothing, and records that no window is configured, until usrWindow is set."
    fi

    if [ "$usrMode" = "report" ]; then return 0; fi
    if [ "$changed" -eq 1 ]; then systemctl daemon-reload || return 1; fi
    if ! systemctl is-enabled --quiet "$UNIT_NAME.timer" 2>/dev/null; then
        systemctl enable "$UNIT_NAME.timer" >/dev/null 2>&1 || return 1
    fi
    if ! systemctl is-active --quiet "$UNIT_NAME.timer" 2>/dev/null; then
        systemctl start "$UNIT_NAME.timer" || return 1
    fi
    return 0
}

# ---------------------------------------------------------------- run now

run_now() {
    [ "$usrRunNow" != "no" ] || return 0
    if [ "$usrMode" = "report" ]; then
        say "Run now: REPORT MODE, skipped."
        return 0
    fi
    local up out rc flag="--run-now"
    [ "$usrRunNow" = "dryrun" ] && flag="--dry-run"
    tc_docker_running; up=$?
    if [ "$up" -eq 1 ]; then
        say "Run now: Docker is not running ($DOCKER_STATE); not run, and Docker was left stopped."
        return 3
    elif [ "$up" -ne 0 ]; then
        say "Run now: the Docker daemon is not reachable; not run."
        return 3
    fi
    say "Run now ($flag):"
    out="$("$UPDATE_BIN" "$flag" 2>&1)"; rc=$?
    printf '%s\n' "$out" | sed 's/^/  /'
    [ "$rc" -eq 0 ] && return 0
    return 1
}

# ---------------------------------------------------------------- run

TC_DIR="/etc/tc-docker"
worst=0
install_section; rc=$?; [ $rc -gt $worst ] && worst=$rc
if [ $worst -eq 0 ]; then
    run_now; rc=$?; [ $rc -gt $worst ] && worst=$rc
fi

RESULT=$worst
if [ $worst -eq 0 ]; then say "Docker image updates: done."; fi
exit $worst
