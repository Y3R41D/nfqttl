#!/system/bin/sh
# Nfqttl (fork) - entry point for the module manager.
# The real work (daemon + rules + logging + watchdog) lives in supervisor.sh
# so it can keep running detached from this script.
MODDIR=${0%/*}
setsid sh "$MODDIR/supervisor.sh" >/dev/null 2>&1 &
exit 0
