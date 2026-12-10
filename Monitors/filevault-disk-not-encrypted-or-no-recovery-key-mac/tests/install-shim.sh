#!/bin/bash
# Put a fake fdesetup first on the root PATH (/usr/local/sbin). $tcTestFv
# reaches it through the monitor's environment: "on-key" (the default),
# "on-nokey", "off", "garbage" or "hang" (sleep 600).
set -e
mkdir -p /usr/local/sbin
cat > /usr/local/sbin/fdesetup <<'SHIM'
#!/bin/sh
[ "$tcTestFv" = hang ] && exec sleep 600
case "$1" in
    status)
        case "$tcTestFv" in
            off) echo "FileVault is Off." ;;
            garbage) echo "something else" ;;
            *) echo "FileVault is On." ;;
        esac ;;
    haspersonalrecoverykey)
        if [ "$tcTestFv" = on-nokey ]; then echo false; else echo true; fi ;;
    *) echo "fdesetup test shim: unexpected arguments: $*" >&2; exit 1 ;;
esac
SHIM
chmod 755 /usr/local/sbin/fdesetup
echo "shim installed: $(command -v fdesetup)"
