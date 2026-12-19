#!/system/bin/sh
# Se ejecuta al desinstalar. La red tiene que quedar usable: el supervisor no
# debe volver a levantar el daemon y no deben quedar saltos a una cola sin
# handler. Los logs se conservan en /data/adb/nfqttl.
MODDIR=${0%/*}
LOGDIR=/data/adb/nfqttl

mkdir -p "$LOGDIR"
: > "$LOGDIR/.disable"

# PID guardado por el supervisor (y pkill -f como respaldo).
[ -f "$LOGDIR/supervisor.pid" ] && kill -9 "$(cat "$LOGDIR/supervisor.pid")" 2>/dev/null
pkill -9 -f "$MODDIR/supervisor.sh" 2>/dev/null
pkill -9 -f supervisor.sh 2>/dev/null
pkill -9 nfqttl 2>/dev/null
sleep 1

del_jumps() { # tool
    tt=$1
    for c in PREROUTING INPUT FORWARD OUTPUT POSTROUTING; do
        $tt -w 5 -t mangle -S "$c" 2>/dev/null | while read -r l; do
            case "$l" in
                "-A $c "*nfqttli*|"-A $c "*nfqttlo*)
                    $tt -w 5 -t mangle -D ${l#-A } 2>/dev/null
                    ;;
            esac
        done
    done
}

for t in iptables ip6tables; do
    command -v $t >/dev/null 2>&1 || continue
    del_jumps $t
    $t -w 5 -t mangle -F nfqttli 2>/dev/null
    $t -w 5 -t mangle -X nfqttli 2>/dev/null
    $t -w 5 -t mangle -F nfqttlo 2>/dev/null
    $t -w 5 -t mangle -X nfqttlo 2>/dev/null
done

# Restaurar el offload de tethering si lo cambiamos nosotros.
if [ -f "$LOGDIR/.offload.orig" ]; then
    orig=$(tr -d '[:space:]' < "$LOGDIR/.offload.orig" 2>/dev/null)
    if [ -z "$orig" ] || [ "$orig" = "null" ]; then
        settings delete global tether_offload_disabled 2>/dev/null
    else
        settings put global tether_offload_disabled "$orig" 2>/dev/null
    fi
    rm -f "$LOGDIR/.offload.orig"
fi
if [ -f "$LOGDIR/.bpf_override.orig" ]; then
    orig=$(tr -d '[:space:]' < "$LOGDIR/.bpf_override.orig" 2>/dev/null)
    if [ -z "$orig" ] || [ "$orig" = "null" ]; then
        device_config delete connectivity override_tether_enable_bpf_offload 2>/dev/null
    else
        device_config put connectivity override_tether_enable_bpf_offload "$orig" 2>/dev/null
    fi
    rm -f "$LOGDIR/.bpf_override.orig"
fi

echo "nfqttl: daemon y reglas eliminados (logs en $LOGDIR)"
