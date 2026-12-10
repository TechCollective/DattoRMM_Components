#!/usr/bin/env bash
# Ubuntu Pro - Attach Subscription [Lin]
#
# Datto RMM script component. Runs as root.
#
# Attaches an Ubuntu LTS server (16.04 or later) to an Ubuntu Pro subscription
# with esm-infra and esm-apps enabled, and Livepatch when usrEnableLivepatch is
# "true". The token is read from the site variable UbuntuProToken and is never
# printed or put on a command line.
#
# Changes on the host: installs or upgrades ubuntu-advantage-tools (the Pro
# client), attaches the machine, enables the services above. It installs no
# other updates: patching belongs to patch management.
#
# Exit codes:
#   0  attached, and every requested service is enabled
#   1  unexpected error (not root, Pro status unreadable, stopped mid-run)
#   2  UbuntuProToken is missing, empty or not shaped like a token
#   3  not Ubuntu, or not an LTS release from 16.04 onwards
#   4  apt failure: no Pro client that supports --attach-config is present
#   5  the attach failed
#   6  attached, but a requested service is not enabled
#
# https://github.com/TechCollective/DattoRMM_Components/tree/main/Scripts/ubuntu-pro-attach-subscription-lin

set -uo pipefail

LOCK_WAIT_SEC=300
cfg=''
trap 'rm -f "$cfg"' EXIT
trap 'exit 1' TERM INT HUP

die() { # die CODE MESSAGE
    echo "ERROR: $2"
    exit "$1"
}

# --- 1. Ubuntu LTS, 16.04 or later ------------------------------------------
os_id=$(. /etc/os-release 2>/dev/null && echo "${ID:-}")
os_version=$(. /etc/os-release 2>/dev/null && echo "${VERSION:-}")
os_major=$(. /etc/os-release 2>/dev/null && echo "${VERSION_ID:-}" | cut -d. -f1)

[ "$os_id" = "ubuntu" ] || die 3 "this is not Ubuntu (os-release ID is '${os_id:-unknown}'). Nothing changed."
case "$os_version" in
    *LTS*) ;;
    *) die 3 "Ubuntu $os_version is an interim release, which Ubuntu Pro does not extend. The fix is a release upgrade to an LTS, not Pro. Nothing changed." ;;
esac
case "$os_major" in
    '' | *[!0-9]*) die 3 "could not read the Ubuntu version from /etc/os-release. Nothing changed." ;;
esac
[ "$os_major" -ge 16 ] || die 3 "Ubuntu $os_version is older than 16.04, which this component does not handle. Nothing changed."
echo "Ubuntu $os_version"

# --- 2. The token -----------------------------------------------------------
token=${UbuntuProToken:-}
token=${token//[[:space:]]/}
[ -n "$token" ] || die 2 "the site variable UbuntuProToken is missing or empty. Nothing changed."
# The token goes into a YAML file, so anything that is not a plain token is refused.
case "$token" in
    *[!A-Za-z0-9_-]*) die 2 "UbuntuProToken holds characters a Pro token never has. Nothing changed." ;;
esac

[ "$(id -u)" = "0" ] || die 1 "this component must run as root."

wanted="esm-infra esm-apps"
[ "${usrEnableLivepatch:-false}" = "true" ] && wanted="$wanted livepatch"
echo "Requested services: $wanted"

# --- 3. The Pro client ------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive

# apt_run ARGS...: apt-get, waiting up to LOCK_WAIT_SEC while another process
# (often unattended-upgrades) holds the apt or dpkg lock. Older apt has no lock
# timeout of its own, so this retries on the lock message.
apt_run() {
    local deadline=$((SECONDS + LOCK_WAIT_SEC)) out rc
    while :; do
        out=$(apt-get -q -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@" 2>&1)
        rc=$?
        [ "$rc" -eq 0 ] && return 0
        if echo "$out" | grep -qiE 'could not get lock|unable to (acquire|lock)' && [ "$SECONDS" -lt "$deadline" ]; then
            echo "apt is locked by another process; waiting (up to ${LOCK_WAIT_SEC}s)."
            sleep 10
            continue
        fi
        echo "$out" | tail -n 15
        return "$rc"
    done
}

apt_run update || echo "WARNING: apt-get update failed (see above); carrying on with the package lists this host has."
# ca-certificates: the Pro client cannot reach Canonical without it, and a minimal install may lack it.
apt_run install ubuntu-advantage-tools ca-certificates || echo "WARNING: could not install or upgrade ubuntu-advantage-tools (see above)."

{ command -v pro >/dev/null 2>&1 && pro attach --help 2>&1 | grep -q -- '--attach-config'; } ||
    die 4 "no Pro client that supports --attach-config is installed, and apt could not install one. Not attached."
echo "Pro client: $(pro version 2>/dev/null)"

# --- 4. Attach, or top up an existing attachment ----------------------------
# pro_state: "attached" or "unattached", then one "<service> <status>" line each.
pro_state() {
    pro status --all --format json 2>/dev/null | PYTHONIOENCODING=utf-8 python3 -c '
import json, sys
d = json.load(sys.stdin)
if d.get("errors"):
    sys.exit("pro status: " + str(d["errors"][0].get("message")))
print("attached" if d.get("attached") else "unattached")
for s in d.get("services", []):
    print(s.get("name"), s.get("status"))
'
}
service_status() { echo "$state" | awk -v s="$1" '$1 == s { print $2 }'; }

state=$(pro_state) || die 1 "could not read 'pro status'. Nothing changed."

if [ "$(echo "$state" | head -n 1)" = "attached" ]; then
    echo "Already attached to an Ubuntu Pro subscription; not attaching again."
    for s in $wanted; do
        if [ "$(service_status "$s")" != "enabled" ]; then
            echo "Enabling $s (it was $(service_status "$s"))."
            pro enable "$s" --assume-yes 2>&1 | tail -n 5
        fi
    done
else
    # umask only here: a wider one would leave apt's files unreadable to others.
    cfg=$(umask 077 && mktemp) || die 1 "could not create a temporary file."
    {
        echo "token: $token"
        echo "enable_services:"
        for s in $wanted; do echo "- $s"; done
    } >"$cfg"
    out=$(pro attach --attach-config "$cfg" 2>&1)
    rc=$?
    rm -f "$cfg"
    echo "${out//"$token"/[token removed]}" | tail -n 15
    state=$(pro_state) || die 1 "could not read 'pro status' after the attach."
    if [ "$(echo "$state" | head -n 1)" != "attached" ]; then
        die 5 "the attach failed (pro attach exit $rc). The Pro client's reason is on the line above. 'Invalid token' means Canonical's server was reached and refused the token."
    fi
fi

# --- 5. Summary -------------------------------------------------------------
state=$(pro_state) || die 1 "could not read 'pro status'."
echo "Ubuntu Pro: attached"
missing=''
for s in $wanted; do
    st=$(service_status "$s")
    echo "  $s: ${st:-unknown}"
    [ "$st" = "enabled" ] || missing="$missing $s"
done
[ -z "$missing" ] || die 6 "attached, but not enabled:$missing. See 'pro status' on the host."

echo "ESM is enabled. This component installed no updates: they are installed by patch management."
exit 0
