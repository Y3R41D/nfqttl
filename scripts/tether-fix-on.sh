#!/usr/bin/env bash
# tether-fix-on.sh - aplica el fix de tethering AHORA MISMO via adb+su.
# Es temporal: no habilita el modulo para el proximo reinicio.
# Uso: ./tether-fix-on.sh [serial]
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CONTROL="$HERE/../control.sh"
ADB_BIN="${ADB:-adb}"
DEV="${1:-}"
if [ -n "$DEV" ]; then
    ADB=("$ADB_BIN" -s "$DEV")
else
    ADB=("$ADB_BIN")
fi

if [ ! -f "$CONTROL" ]; then
    echo "ERROR: no encuentro $CONTROL" >&2
    exit 1
fi
if ! "${ADB[@]}" get-state >/dev/null 2>&1; then
    echo "ERROR: no hay dispositivo adb conectado (adb devices)" >&2
    exit 1
fi

"${ADB[@]}" push "$CONTROL" /data/local/tmp/nfqttl-control.sh >/dev/null
"${ADB[@]}" shell "su -c 'sh /data/local/tmp/nfqttl-control.sh on'"
"${ADB[@]}" shell "su -c 'sh /data/local/tmp/nfqttl-control.sh status'"
