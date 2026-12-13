#!/system/bin/sh
# Nfqttl (fork) - entry point for the module manager.
#
# The supervisor is started only after Android reports boot completed:
#   - a problem in the module can never look like a bootloop (the managers
#     disable modules after a few failed boots, and a hard reset in the
#     middle of boot leaves no evidence at all), and
#   - we do not fight netd over the xtables lock while it configures
#     tethering and the per-network routing rules at boot.
# If boot_completed never shows up (unusual ROMs), start anyway after ~2 min.
MODDIR=${0%/*}

setsid sh -c '
    M=$1
    i=0
    while [ "$(getprop sys.boot_completed)" != "1" ]; do
        i=$((i + 1))
        [ "$i" -gt 120 ] && break
        sleep 1
    done
    exec sh "$M/supervisor.sh"
' nfqttl-start "$MODDIR" >/dev/null 2>&1 &
exit 0
