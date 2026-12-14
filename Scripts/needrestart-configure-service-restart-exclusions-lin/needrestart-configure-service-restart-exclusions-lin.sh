#!/bin/bash
# needrestart - Configure Service Restart Exclusions [Lin]
#
# Datto RMM script component. Runs as root. On Debian and Ubuntu, needrestart
# restarts services after a library upgrade, including an unattended one. For
# some services a restart at an arbitrary moment kills work in progress (an
# updater in the middle of an update) or takes down what they host (a
# container runtime). This writes one needrestart configuration file that
# tells it to leave the services in usrServices alone.
#
# Changes on the host: one file, /etc/needrestart/conf.d/50-tc-no-auto-restart.conf.
# It changes no other setting, restarts nothing and makes no network call. A
# host without needrestart is left untouched.
#
# The first line of output is the summary, the last is STATUS=<keyword>:
#   0  APPLIED        the file was written or replaced
#   0  UNCHANGED      the file already says this
#   0  REPORT         usrMode Report: what Apply would do; nothing changed
#   0  REMOVED        usrMode Remove: the file was deleted, or was not there
#   0  NOT_INSTALLED  needrestart is not on this host; nothing done
#   1  REFUSED        an invalid input variable, or the file is not this component's
#   1  FAILED         the file could not be written, or did not parse
#
# https://github.com/TechCollective/DattoRMM_Components/tree/main/Scripts/needrestart-configure-service-restart-exclusions-lin

set -u

DONE=0
finish() {  # exit code, STATUS keyword, summary
    DONE=1
    printf '%s\n' "$3"
    [ -z "${DETAIL:-}" ] || printf '\n%s\n' "$DETAIL"
    echo "STATUS=$2"
    exit "$1"
}
TMP=""
on_exit() {
    local rc=$?
    [ -z "$TMP" ] || rm -f -- "$TMP"
    [ "$DONE" -eq 0 ] || return
    echo "The script stopped before it finished (exit ${rc}). Check $FILE."
    echo "STATUS=FAILED"
    exit 1
}
trap on_exit EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

DIR=/etc/needrestart/conf.d
FILE="$DIR/50-tc-no-auto-restart.conf"
MARK="# Managed by the Datto RMM component \"needrestart - Configure Service Restart Exclusions [Lin]\"."
DETAIL=""

refuse() { finish 1 REFUSED "Refused, nothing was changed: $1"; }

MODE="${usrMode:-apply}"; MODE="${MODE//[[:space:]]/}"; MODE="${MODE,,}"
case "$MODE" in
    apply|report|remove) ;;
    *) refuse "usrMode must be apply, report or remove, got '${usrMode:-}'" ;;
esac

# Service name prefixes, separated by spaces or commas. Only what a unit name
# can hold and Perl's qr() takes as plain text once . and @ are escaped.
RAW="${usrServices-uosserver docker containerd podman cagent wg-quick@}"
read -r -a NAMES <<<"${RAW//,/ }"
[ "${#NAMES[@]}" -gt 0 ] || refuse "usrServices is empty; name at least one service"
[ "${#NAMES[@]}" -le 50 ] || refuse "usrServices names more than 50 services"
for n in "${NAMES[@]}"; do
    [[ "$n" =~ ^[A-Za-z0-9][A-Za-z0-9@_.:-]{0,99}$ ]] \
        || refuse "usrServices: '${n:0:60}' is not a service name (letters, digits and @ _ . : - only)"
done

[ "$(id -u)" = 0 ] || refuse "this component is not running as root"

if ! command -v needrestart >/dev/null 2>&1 && [ ! -d /etc/needrestart ]; then
    finish 0 NOT_INSTALLED "needrestart is not installed on this host; nothing to do."
fi

# Someone else's file at this path is not replaced or removed.
if [ -e "$FILE" ] || [ -L "$FILE" ]; then
    if [ -L "$FILE" ] || [ ! -f "$FILE" ] || ! grep -qxF -- "$MARK" "$FILE"; then
        refuse "$FILE exists and was not written by this component"
    fi
fi

if [ "$MODE" = remove ]; then
    [ -e "$FILE" ] || finish 0 REMOVED "$FILE is not there; nothing to remove."
    rm -f -- "$FILE" || finish 1 FAILED "$FILE could not be removed."
    finish 0 REMOVED "Removed $FILE. needrestart may again restart the services it named."
fi

WANT="$MARK
# Do not edit: the next run replaces this file. To change the list, change
# the component's usrServices. needrestart does not restart these services
# on its own after a library upgrade; restart them yourself at a quiet time."
for n in "${NAMES[@]}"; do
    e="${n//./\\.}"; e="${e//@/\\@}"
    WANT="$WANT
\$nrconf{override_rc}{qr(^$e)} = 0;"
done
DETAIL="Services needrestart will not restart on its own (names starting with): ${NAMES[*]}
After a library security upgrade these keep the old library until they are next restarted."

if [ -f "$FILE" ] && [ "$(cat -- "$FILE")" = "$WANT" ]; then
    finish 0 UNCHANGED "$FILE already excludes these ${#NAMES[@]} service prefix(es); nothing changed."
fi
ACTION="write"; DID="wrote"
if [ -f "$FILE" ]; then ACTION="replace"; DID="replaced"; fi
if [ "$MODE" = report ]; then
    finish 0 REPORT "Report only, nothing changed: Apply would $ACTION $FILE."
fi

command -v perl >/dev/null 2>&1 || finish 1 FAILED "perl is not present, so the file could not be checked; nothing was written."
mkdir -p -- "$DIR" || finish 1 FAILED "$DIR could not be created."
# The temporary name does not end in .conf, so needrestart never reads it.
TMP="$(mktemp -- "$DIR/.tc-no-auto-restart.XXXXXX")" || finish 1 FAILED "No file could be created in $DIR."
printf '%s\n' "$WANT" >"$TMP" && chmod 644 -- "$TMP" && chown 0:0 -- "$TMP" \
    || finish 1 FAILED "The new file could not be written; $FILE is as it was."
# A file that does not parse would break needrestart and the apt hook that runs it.
OUT="$(perl -c -- "$TMP" 2>&1)" \
    || finish 1 FAILED "The new file did not pass perl -c, so $FILE is as it was: ${OUT:0:300}"
mv -fT -- "$TMP" "$FILE" || finish 1 FAILED "The new file could not be moved into place; $FILE is as it was."
TMP=""
finish 0 APPLIED "needrestart will leave ${#NAMES[@]} service prefix(es) alone: $DID $FILE."
