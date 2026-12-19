#!/system/bin/sh
# nfqttl control.sh - control temporal y configuracion del fix de tethering.
# Uso:
#   sh control.sh on|off|restart
#   sh control.sh status|logs
#   sh control.sh config <ttl> <ttllan> <split> <queue> [interface]
#   sh control.sh autostart on|off
# No toca el estado del modulo (disable) salvo en 'autostart'.
MODDIR=/data/adb/modules/nfqttl
LOGDIR=/data/adb/nfqttl

ensure_dirs() { mkdir -p "$LOGDIR"; }

# Crea config por defecto (valores que funcionan con el hook FORWARD actual).
write_default_config() {
    cat > "$LOGDIR/config" <<'EOF'
# nfqttl: configuracion (se lee en cada arranque; reinicia para aplicar)
# ttl        TTL final de los paquetes que salen por la WAN (ej. 64)  (1-255)
# ttllan     se conserva por compatibilidad (no se usa en FORWARD)    (1-255)
# split      1 = partir secuencias TCP (anti-DPI), 0 = apagado
# queue      numero de cola NFQUEUE (1-65535)
# interface  fuerza la interfaz WAN; vacio = detectarla sola
ttl=64
ttllan=65
split=1
queue=6464
interface=
EOF
}

ensure_config() {
    ensure_dirs
    [ -f "$LOGDIR/config" ] || write_default_config
}

stop_all() {
    if [ -f "$LOGDIR/supervisor.pid" ]; then
        kill -9 "$(cat "$LOGDIR/supervisor.pid")" 2>/dev/null || true
    fi
    for p in $(ps -A -o PID,ARGS 2>/dev/null | awk '$2=="sh" && $3=="/data/adb/modules/nfqttl/supervisor.sh" {print $1}'); do
        [ "$p" = "$$" ] && continue
        kill -9 "$p" 2>/dev/null || true
    done
    for p in $(pidof nfqttl 2>/dev/null); do
        kill -9 "$p" 2>/dev/null || true
    done
    sleep 1
}

flush_rules() {
    for t in iptables ip6tables; do
        command -v "$t" >/dev/null 2>&1 || continue
        for c in PREROUTING INPUT FORWARD OUTPUT POSTROUTING; do
            "$t" -w 5 -t mangle -S "$c" 2>/dev/null | while read -r l; do
                case "$l" in
                    "-A $c "*nfqttli*|"-A $c "*nfqttlo*)
                        "$t" -w 5 -t mangle -D ${l#-A } 2>/dev/null || true
                        ;;
                esac
            done
        done
        "$t" -w 5 -t mangle -F nfqttli 2>/dev/null || true
        "$t" -w 5 -t mangle -X nfqttli 2>/dev/null || true
        "$t" -w 5 -t mangle -F nfqttlo 2>/dev/null || true
        "$t" -w 5 -t mangle -X nfqttlo 2>/dev/null || true
    done
}

clear_tc_offload() {
    for i in $(ls /sys/class/net 2>/dev/null | grep -E '^(ap[0-9]+|softap[0-9]+|ccmni[0-9]+|rndis[0-9]+|bt-pan)$'); do
        tc filter del dev "$i" ingress 2>/dev/null || true
    done
}

enable_bpf_workaround() {
    ensure_dirs
    if command -v settings >/dev/null 2>&1; then
        if [ ! -f "$LOGDIR/.offload.orig" ]; then
            cur=$(settings get global tether_offload_disabled 2>/dev/null)
            echo "${cur:-null}" > "$LOGDIR/.offload.orig"
        fi
        settings put global tether_offload_disabled 1 2>/dev/null || true
    fi
    if command -v device_config >/dev/null 2>&1; then
        if [ ! -f "$LOGDIR/.bpf_override.orig" ]; then
            cur=$(device_config get connectivity override_tether_enable_bpf_offload 2>/dev/null)
            echo "${cur:-null}" > "$LOGDIR/.bpf_override.orig"
        fi
        device_config put connectivity override_tether_enable_bpf_offload false 2>/dev/null || true
    fi
    clear_tc_offload
}

restore_bpf_settings() {
    if [ -f "$LOGDIR/.offload.orig" ]; then
        orig=$(tr -d '[:space:]' < "$LOGDIR/.offload.orig" 2>/dev/null)
        if [ -z "$orig" ] || [ "$orig" = "null" ]; then
            settings delete global tether_offload_disabled 2>/dev/null || true
        else
            settings put global tether_offload_disabled "$orig" 2>/dev/null || true
        fi
        rm -f "$LOGDIR/.offload.orig"
    else
        settings delete global tether_offload_disabled 2>/dev/null || true
    fi
    if [ -f "$LOGDIR/.bpf_override.orig" ]; then
        orig=$(tr -d '[:space:]' < "$LOGDIR/.bpf_override.orig" 2>/dev/null)
        if [ -z "$orig" ] || [ "$orig" = "null" ]; then
            device_config delete connectivity override_tether_enable_bpf_offload 2>/dev/null || true
        else
            device_config put connectivity override_tether_enable_bpf_offload "$orig" 2>/dev/null || true
        fi
        rm -f "$LOGDIR/.bpf_override.orig"
    else
        device_config delete connectivity override_tether_enable_bpf_offload 2>/dev/null || true
    fi
}

start_supervisor() {
    ensure_config
    [ -f "$MODDIR/supervisor.sh" ] || { echo "ERROR: falta $MODDIR/supervisor.sh" >&2; return 1; }
    enable_bpf_workaround
    stop_all
    flush_rules
    rm -f "$LOGDIR/.disable" "$LOGDIR/.starting" "$LOGDIR/SAFEMODE"
    setsid sh "$MODDIR/supervisor.sh" >/dev/null 2>&1 &
    ok=0
    for n in $(seq 1 30); do
        sleep 0.5
        if pidof nfqttl >/dev/null 2>&1 && iptables -w 5 -t mangle -S FORWARD 2>/dev/null | grep -q nfqttli; then
            ok=1
            break
        fi
    done
    if [ "$ok" -ne 1 ]; then
        echo "ERROR: nfqttl no arranco o no aplico reglas. Revisa $LOGDIR/module.log" >&2
        return 1
    fi
    return 0
}

do_on() {
    start_supervisor || return 1
    echo "OK: fix temporal activo (directo, sin proxy)"
}

do_off() {
    ensure_dirs
    stop_all
    flush_rules
    restore_bpf_settings
    rm -f "$LOGDIR/.disable" "$LOGDIR/.starting" "$LOGDIR/SAFEMODE"
    echo "OK: fix temporal desactivado"
}

do_status() {
    ensure_dirs
    pid=$(pidof nfqttl 2>/dev/null || true)
    running=0; [ -n "$pid" ] && running=1
    rules=0; iptables -w 5 -t mangle -S FORWARD 2>/dev/null | grep -q nfqttli && rules=1
    dis=0; [ -f "$MODDIR/disable" ] && dis=1
    bpf=$(device_config get connectivity override_tether_enable_bpf_offload 2>/dev/null || echo null)
    offload=$(settings get global tether_offload_disabled 2>/dev/null || echo null)
    cfg_ttl=$(sed -n 's/^ttl=//p' "$LOGDIR/config" 2>/dev/null | tail -1)
    cfg_ttllan=$(sed -n 's/^ttllan=//p' "$LOGDIR/config" 2>/dev/null | tail -1)
    cfg_split=$(sed -n 's/^split=//p' "$LOGDIR/config" 2>/dev/null | tail -1)
    cfg_queue=$(sed -n 's/^queue=//p' "$LOGDIR/config" 2>/dev/null | tail -1)
    cfg_iface=$(sed -n 's/^interface=//p' "$LOGDIR/config" 2>/dev/null | tail -1)
    echo "running=$running"
    echo "pid=${pid:-none}"
    echo "rules=$rules"
    echo "module_disabled=$dis"
    echo "bpf_override=${bpf:-null}"
    echo "tether_offload_disabled=${offload:-null}"
    echo "ttl=${cfg_ttl:-}"
    echo "ttllan=${cfg_ttllan:-}"
    echo "split=${cfg_split:-}"
    echo "queue=${cfg_queue:-}"
    echo "interface=${cfg_iface:-}"
}

valid_uint() { # value min max
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

do_config() {
    t=$1; l=$2; s=$3; q=$4; iface=${5:-}
    valid_uint "$t" 1 255 || { echo "ERROR: ttl invalido" >&2; return 1; }
    valid_uint "$l" 1 255 || { echo "ERROR: ttllan invalido" >&2; return 1; }
    case "$s" in 0|1) ;; *) echo "ERROR: split debe ser 0 o 1" >&2; return 1 ;; esac
    valid_uint "$q" 1 65535 || { echo "ERROR: queue invalido" >&2; return 1; }
    case "$iface" in *[!A-Za-z0-9_.-]*) echo "ERROR: interface invalida" >&2; return 1 ;; esac
    ensure_dirs
    cat > "$LOGDIR/config" <<EOF
# nfqttl: configuracion (se lee en cada arranque; reinicia para aplicar)
# ttl        TTL final de los paquetes que salen por la WAN (ej. 64)  (1-255)
# ttllan     se conserva por compatibilidad (no se usa en FORWARD)    (1-255)
# split      1 = partir secuencias TCP (anti-DPI), 0 = apagado
# queue      numero de cola NFQUEUE (1-65535)
# interface  fuerza la interfaz WAN; vacio = detectarla sola
ttl=$t
ttllan=$l
split=$s
queue=$q
interface=$iface
EOF
    echo "OK: config guardada"
    if pidof nfqttl >/dev/null 2>&1 || iptables -w 5 -t mangle -S FORWARD 2>/dev/null | grep -q nfqttli; then
        echo "Reiniciando fix con la nueva config..."
        start_supervisor || return 1
    fi
}

case "${1:-status}" in
    on) do_on ;;
    off) do_off ;;
    restart) do_off >/dev/null 2>&1; do_on ;;
    status) do_status ;;
    logs)
        ensure_dirs
        echo "===== module.log ====="
        tail -n 30 "$LOGDIR/module.log" 2>/dev/null || true
        echo
        echo "===== nfqttl.out ====="
        tail -n 20 "$LOGDIR/nfqttl.out" 2>/dev/null || true
        ;;
    config) shift; do_config "$@" ;;
    autostart)
        case "$2" in
            on)
                rm -f "$MODDIR/disable"
                echo "OK: autoarranque ACTIVADO (el modulo arrancara al reiniciar)"
                ;;
            off)
                touch "$MODDIR/disable"
                echo "OK: autoarranque DESACTIVADO (el modulo no arranca al reiniciar)"
                ;;
            *)
                echo "Uso: control.sh autostart on|off" >&2
                exit 2
                ;;
        esac
        ;;
    *)
        echo "Uso: control.sh on|off|restart|status|logs|autostart on|off|config <ttl> <ttllan> <split> <queue> [interface]" >&2
        exit 2
        ;;
esac
