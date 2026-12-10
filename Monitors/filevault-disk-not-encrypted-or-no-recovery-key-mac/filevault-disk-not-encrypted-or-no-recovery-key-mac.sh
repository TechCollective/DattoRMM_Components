#!/bin/bash
# shellcheck disable=SC2154  # the input variables arrive from Datto as environment variables
# Datto RMM Monitor - FileVault - Disk Not Encrypted Or No Recovery Key [Mac]
#
# Alerts when FileVault is off, or on with no personal recovery key. Two
# findings, each accepted on its own:
#
#   FILEVAULT_OFF             fdesetup status says FileVault is off
#   NO_PERSONAL_RECOVERY_KEY  FileVault is on and fdesetup haspersonalrecoverykey says false
#
#   usrAcceptedFindings   comma- or space-separated finding IDs this site has
#                         agreed to keep; they are not reported (default empty)
#   fdesetupTimeout       seconds allowed per fdesetup call (default 20)
#
# Read-only: it never runs a command that shows or creates a recovery key, so
# none can reach the output. Not knowing is a fault: it exits 1 with "Check
# could not run". Exit 0 = healthy, exit 1 = alert.
# A security baseline monitor: the alert format is described in
# Monitors/ntlm-ntlmv1-allowed-win/README.md.

set -u

EMITTED=0
emit() {
    printf '<-Start Result->\nSTATUS=%s\n<-End Result->\n' "$(printf '%s' "$1" | tr '\n\r' '  ')"
    EMITTED=1
}
# One result block on every path. On a signal $? is 0 and bash still exits 128+n.
on_exit() {
    code=$?
    if [ "$EMITTED" -eq 0 ]; then
        why="shell exit $code"; [ "$code" -eq 0 ] && why="stopped by a signal"
        emit "Check could not run: stopped before it could read FileVault ($why)"
        exit 1
    fi
    exit "$code"
}
trap on_exit EXIT
bail() { emit "Check could not run: $1"; exit 1; }

TMO="${fdesetupTimeout:-20}"
case "$TMO" in '' | *[!0-9]*) bail "fdesetupTimeout '$TMO' is not a whole number of seconds" ;; esac

KNOWN="FILEVAULT_OFF NO_PERSONAL_RECOVERY_KEY"
ACCEPTED=$(printf '%s' "${usrAcceptedFindings:-}" | tr '[:lower:]' '[:upper:]' | tr ',' ' ')
for id in $ACCEPTED; do
    case " $KNOWN " in
        *" $id "*) ;;
        *) bail "usrAcceptedFindings names an unknown finding '$id'; the findings are: ${KNOWN// /, }" ;;
    esac
done

# macOS has no timeout(1) but ships perl. Bash 3.2 holds a TERM until the
# running command returns, so a hung fdesetup would also hold back the fallback block.
fdesetup_limited() {
    perl -e 'alarm shift; exec @ARGV or exit 127' "$TMO" fdesetup "$@"
}

command -v fdesetup >/dev/null 2>&1 || bail "fdesetup is not installed"
command -v perl >/dev/null 2>&1 || bail "perl is not installed, so fdesetup cannot be time-limited"

STATUS_OUT=$(fdesetup_limited status 2>&1)
rc=$?
[ "$rc" -eq 142 ] && bail "fdesetup status did not answer within ${TMO}s"
LINE=$(printf '%s\n' "$STATUS_OUT" | head -n 1)

FINDINGS=""   # "ID|value|detail", one per line
case "$LINE" in
    "FileVault is On"*)
        KEY_OUT=$(fdesetup_limited haspersonalrecoverykey 2>&1)
        rc=$?
        [ "$rc" -eq 142 ] && bail "fdesetup haspersonalrecoverykey did not answer within ${TMO}s"
        case "$KEY_OUT" in
            true) ;;
            false) FINDINGS="NO_PERSONAL_RECOVERY_KEY|fdesetup haspersonalrecoverykey is false, baseline true|FileVault is on and fdesetup haspersonalrecoverykey says false: no personal recovery key is set." ;;
            *) bail "fdesetup haspersonalrecoverykey did not say true or false (exit $rc)" ;;
        esac ;;
    "FileVault is Off"*)
        FINDINGS="FILEVAULT_OFF|fdesetup status says '$LINE', baseline FileVault is On|fdesetup status says '$LINE'. The disk is not encrypted." ;;
    *) bail "fdesetup status gave no answer this monitor knows (exit $rc)" ;;
esac

REPORTED=0; LIST=""; DIAG=""; KEPT=""
while IFS='|' read -r id value detail; do
    [ -n "$id" ] || continue
    case " $ACCEPTED " in
        *" $id "*) KEPT="${KEPT}${KEPT:+, }$id" ;;
        *) REPORTED=$((REPORTED + 1)); LIST="${LIST}${LIST:+, }$id ($value)"
           DIAG="${DIAG}${DIAG:+
}$id: $detail" ;;
    esac
done <<FINDINGS_END
$FINDINGS
FINDINGS_END
SUFFIX=""; [ -n "$KEPT" ] && SUFFIX=" (accepted: $KEPT)"

if [ "$REPORTED" -eq 0 ]; then
    if [ -n "$KEPT" ]; then emit "0 findings$SUFFIX"
    else emit "0 findings: FileVault is on and a personal recovery key is set"; fi
    exit 0
fi
noun=findings; [ "$REPORTED" -eq 1 ] && noun=finding
emit "$REPORTED ${noun}: $LIST$SUFFIX"
printf '<-Start Diagnostic->\n%s\n<-End Diagnostic->\n' "$DIAG"
exit 1
