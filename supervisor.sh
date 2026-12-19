#!/system/bin/sh
# Nfqttl supervisor
#
# Why this layout:
#   The original module queued ALL traffic in mangle PREROUTING. When the
#   matching packet had to be forwarded (hotspot/tethering), the NFQUEUE
#   verdict re-entered ip_forward(), which calls skb_cow() ->
#   pskb_expand_head() -> BUG_ON(skb_shared) and panics the kernel
#   (net/core/skbuff.c:2098). See RCA.md.
#
#   Forwarded traffic is therefore queued in FORWARD (after ip_forward's
#   TTL decrement, so the rewrite still works). PREROUTING is not hooked at
#   all: a verdict there resumes before ip_forward() and re-enters that same
#   path, for locally *destined* packets too.
#
# Also: everything is logged to /data/adb/nfqttl and the panic dump is
# preserved on every boot, so a future reboot leaves evidence behind.

MODDIR=${0%/*}
LOGDIR=/data/adb/nfqttl
CONF=$LOGDIR/config
LOG=$LOGDIR/module.log
OUT=$LOGDIR/nfqttl.out
STATE=$LOGDIR/state.log
MAXLOG=2097152
MAX_RESTARTS=3
RESTART_WINDOW=600
# A run must stay healthy this long before it is "confirmed". If the phone
# dies before that, the next start refuses to touch the network (SAFEMODE).
CONFIRM_S=${NFQTTL_CONFIRM_S:-300}
SAFE=$LOGDIR/SAFEMODE
MARK=$LOGDIR/.starting

mkdir -p "$LOGDIR"

# Everything tunable lives in $CONF instead of being hardcoded in the
# argument list. NFQTTL_ARGS still overrides the file for one-off debugging.
T_TTL=64
T_TLLAN=65
SPLIT=1
QNUM=6464
WAN_FORCE=

[ -f "$CONF" ] || cat > "$CONF" <<'EOF'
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

while IFS='=' read -r k v; do
    v=${v%%#*}
    v=$(printf '%s' "$v" | tr -d ' \t\r')
    case "$k" in
        ttl)       T_TTL=$v ;;
        ttllan)    T_TLLAN=$v ;;
        split)     SPLIT=$v ;;
        queue)     QNUM=$v ;;
        interface) WAN_FORCE=$v ;;
    esac
done < "$CONF"

# A typo in the config must not take the network down.
case "$T_TTL"   in ''|*[!0-9]*) T_TTL=64 ;; esac
case "$T_TLLAN" in ''|*[!0-9]*) T_TLLAN=65 ;; esac
case "$QNUM"    in ''|*[!0-9]*) QNUM=6464 ;; esac
[ "$T_TTL"   -ge 1 ] && [ "$T_TTL"   -le 255 ] || T_TTL=64
[ "$T_TLLAN" -ge 1 ] && [ "$T_TLLAN" -le 255 ] || T_TLLAN=65
[ "$QNUM" -ge 1 ] && [ "$QNUM" -le 65535 ] || QNUM=6464
case "$SPLIT" in 0|1) ;; *) SPLIT=1 ;; esac

if [ -n "$NFQTTL_ARGS" ]; then
    ARGS=$NFQTTL_ARGS
    # Keep the OUTPUT-queue decision coherent with the override.
    SPLIT=0
    for a in $ARGS; do
        case "$a" in
            -s*|--split-tcp*) SPLIT=1 ;;
        esac
    done
else
    QNUM=${NFQTTL_QUEUE:-$QNUM}
    ARGS="-t $T_TTL --ttllan=$T_TLLAN -n $QNUM -u"
    [ "$SPLIT" -eq 1 ] && ARGS="$ARGS -s"
fi

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

# Some helpers (settings, ip) can block on a binder/routing reply during
# boot; never let that hang the supervisor for good.
bounded() { # seconds command...
    secs=$1
    shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$secs" "$@"
    else
        "$@"
    fi
}

# pidof is toybox on stock Android and busybox under some managers; keep a
# fallback so the watchdog works on both.
daemon_pid() {
    pidof nfqttl 2>/dev/null || ps -A -o PID,NAME 2>/dev/null | awk '$2=="nfqttl"{print $1; exit}'
}

# Android 10+ can offload tethering: forwarded packets are then handled
# outside netfilter, the FORWARD queue never sees them and the TTL is not
# rewritten (silently). The module is pointless with offload on, so disable
# it while installed and remember the original value for uninstall.sh.
clear_tc_offload() {
    # Android 15 sigue offloadeando por eBPF aunque tether_offload_disabled=1;
    # los filtros TC de ap0/ccmni0 se saltan iptables/FORWARD. Quitarlos en
    # caliente y desactivar el override de DeviceConfig (aplica al reiniciar).
    for i in $(ls /sys/class/net 2>/dev/null | grep -E '^(ap[0-9]+|softap[0-9]+|ccmni[0-9]+|rndis[0-9]+|bt-pan)$'); do
        tc filter del dev "$i" ingress 2>/dev/null && log "offload: TC ingress limpiado en $i" || true
    done
}

set_offload() {
    if command -v settings >/dev/null 2>&1; then
        cur=$(bounded 10 settings get global tether_offload_disabled 2>/dev/null)
        if [ "$cur" = "1" ]; then
            log "offload: tethering offload already disabled"
        else
            [ -f "$LOGDIR/.offload.orig" ] || echo "${cur:-null}" > "$LOGDIR/.offload.orig"
            if bounded 15 settings put global tether_offload_disabled 1 2>/dev/null; then
                log "offload: tether_offload_disabled=1 (was ${cur:-null})"
            else
                log "offload: WARNING could not set tether_offload_disabled"
            fi
        fi
    else
        log "offload: 'settings' not found, cannot check tethering offload"
    fi
    if command -v device_config >/dev/null 2>&1; then
        orig=$(bounded 10 device_config get connectivity override_tether_enable_bpf_offload 2>/dev/null)
        [ -f "$LOGDIR/.bpf_override.orig" ] || echo "${orig:-null}" > "$LOGDIR/.bpf_override.orig"
        if bounded 15 device_config put connectivity override_tether_enable_bpf_offload false 2>/dev/null; then
            log "offload: override_tether_enable_bpf_offload=false (was ${orig:-null})"
        else
            log "offload: WARNING could not set override_tether_enable_bpf_offload"
        fi
    fi
    clear_tc_offload
}

rotate() { # file maxsize
    [ -f "$1" ] || return 0
    s=$(wc -c < "$1" 2>/dev/null || echo 0)
    [ "${s:-0}" -gt "$2" ] && mv -f "$1" "$1.1"
}

save_pstore() {
    [ -d /sys/fs/pstore ] || return 0
    stamp=""
    for f in /sys/fs/pstore/*; do
        [ -f "$f" ] || continue
        case "$f" in
            */console-ramoops*|*/dmesg-ramoops*) ;;
            *) continue ;;
        esac
        s=$(stat -c '%s %Y' "$f" 2>/dev/null)
        [ -z "$s" ] && continue
        stamp="$stamp $s"
        old=$(cat "$LOGDIR/.pstore.stamp" 2>/dev/null)
        case "$old" in
            *"$s"*) continue ;;
        esac
        dst="$LOGDIR/panic-$(date +%F-%H%M%S)-$(basename "$f")"
        cp -f "$f" "$dst" 2>/dev/null && log "pstore saved: $dst"
    done
    [ -n "$stamp" ] && echo "$stamp" > "$LOGDIR/.pstore.stamp"
    return 0
}

del_jumps() { # tool: drop every jump to our chains, whatever its match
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

wan_iface() {
    # Android keeps the default route in a per-network table, so "ip route
    # show default" is not reliable there: ask the routing stack which device
    # a real destination would use instead.
    w=""
    [ -n "$WAN_FORCE" ] && w=$WAN_FORCE
    [ -n "$w" ] || w=$(ip route get 8.8.8.8 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p')
    [ -n "$w" ] || w=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    echo "$w"
}

flush_rules() {
    for t in iptables ip6tables; do
        command -v $t >/dev/null 2>&1 || continue
        del_jumps $t
        $t -w 5 -t mangle -F nfqttli 2>/dev/null
        $t -w 5 -t mangle -X nfqttli 2>/dev/null
        $t -w 5 -t mangle -F nfqttlo 2>/dev/null
        $t -w 5 -t mangle -X nfqttlo 2>/dev/null
    done
}

nfq_target() { # tool chain
    $1 -w 5 -t mangle -A "$2" -j NFQUEUE --queue-num "$QNUM" --queue-bypass 2>/dev/null && return 0
    $1 -w 5 -t mangle -A "$2" -j NFQUEUE --queue-num "$QNUM" 2>/dev/null
}

apply_rules() {
    flush_rules
    clear_tc_offload
    WAN=$(wan_iface)
    for t in iptables ip6tables; do
        command -v $t >/dev/null 2>&1 || { log "rules: $t not found"; continue; }
        $t -w 5 -t mangle -N nfqttli 2>/dev/null || { log "rules: cannot create nfqttli ($t)"; continue; }
        $t -w 5 -t mangle -N nfqttlo 2>/dev/null
        nfq_target $t nfqttli
        nfq_target $t nfqttlo

        # Forwarded traffic: FORWARD hook. The verdict resumes after
        # ip_forward(), so skb_cow()/pskb_expand_head() is never reached.
        # Only traffic that leaves or arrives through the WAN needs the
        # rewrite; LAN<->LAN forwarding is left alone.
        if [ -n "$WAN" ]; then
            $t -w 5 -t mangle -A FORWARD -o "$WAN" -j nfqttli || log "rules: FORWARD -o $WAN failed ($t)"
            $t -w 5 -t mangle -A FORWARD -i "$WAN" -j nfqttli || log "rules: FORWARD -i $WAN failed ($t)"
        else
            $t -w 5 -t mangle -A FORWARD -j nfqttli || log "rules: FORWARD failed ($t)"
            log "rules: no WAN route yet, FORWARD unrestricted ($t)"
        fi
        # Locally generated traffic: only worth queueing for the TCP split.
        if [ "$SPLIT" -eq 1 ]; then
            $t -w 5 -t mangle -A OUTPUT -j nfqttlo || log "rules: OUTPUT failed ($t)"
        else
            log "rules: OUTPUT queue skipped, split disabled ($t)"
        fi
        # PREROUTING is never hooked. A verdict for a PREROUTING packet
        # resumes *before* ip_forward(), which is exactly the sequence that
        # panics this kernel (nf_reinject -> ip_rcv_finish -> ip_forward ->
        # skb_cow -> pskb_expand_head -> BUG_ON(skb_shared)). The old
        # "-m addrtype --dst-type LOCAL" rule was skipped on this kernel
        # anyway, and FORWARD covers both directions of the WAN traffic.
        # Old installs may still carry the jump: del_jumps() removes it.
    done
    log "rules applied (queue $QNUM)"
}

start_daemon() {
    rotate "$OUT" "$MAXLOG"
    log "starting: nfqttl $ARGS"
    setsid sh -c "exec $MODDIR/nfqttl $ARGS >>'$OUT' 2>&1" >/dev/null 2>&1 &
    sleep 2
    pid=$(daemon_pid)
    if [ -n "$pid" ]; then
        log "nfqttl running pid=$pid"
        return 0
    fi
    log "nfqttl FAILED to start"
    return 1
}

snapshot() {
    {
        echo "### $(date '+%F %T') uptime=$(cut -d. -f1 /proc/uptime)"
        echo "nfqttl: $(daemon_pid)"
        echo "iptables:"
        iptables -w 5 -t mangle -L nfqttli -n -v 2>/dev/null | tail -2
        iptables -w 5 -t mangle -L nfqttlo -n -v 2>/dev/null | tail -2
        echo "mem: $(grep -E 'MemFree|MemAvailable' /proc/meminfo | tr '\n' ' ')"
        echo "load: $(cat /proc/loadavg)"
    } > "$STATE.tmp" 2>&1 && mv -f "$STATE.tmp" "$STATE"
    dmesg 2>/dev/null | tail -n 2000 > "$LOGDIR/dmesg.snap.tmp" 2>/dev/null \
        && mv -f "$LOGDIR/dmesg.snap.tmp" "$LOGDIR/dmesg.snap"
    # Heartbeat + fsync. A hard reset drops the last seconds of ext4 writes
    # (an entire boot's log was lost that way), so keep a tiny record of the
    # last known good state and flush it every cycle.
    echo "$(date '+%F %T') uptime=$(cut -d. -f1 /proc/uptime) pid=$(daemon_pid) restarts=$restarts confirmed=$confirmed" \
        > "$LOGDIR/heartbeat.tmp" 2>/dev/null \
        && mv -f "$LOGDIR/heartbeat.tmp" "$LOGDIR/heartbeat" && sync
}

save_pstore
echo $$ > "$LOGDIR/supervisor.pid"

# Safe mode. A run writes MARK before touching iptables and only clears it
# after CONFIRM_S of healthy operation. Finding MARK at startup means the
# previous run died inside that window (panic, hang, or a hard reset), so do
# nothing this boot: the phone keeps plain connectivity and the operator
# decides when to try again. Reinstalling the zip clears the flag.
if [ -f "$SAFE" ]; then
    flush_rules
    pkill -9 nfqttl 2>/dev/null
    log "SAFEMODE: flag present, rules NOT applied (remove $SAFE to retry)"
    exit 0
fi
if [ -f "$MARK" ]; then
    {
        echo "created $(date '+%F %T')"
        echo "previous run: $(tr '\n' ' ' < "$MARK")"
        echo "bootreason=$(getprop ro.boot.bootreason) kernel=$(uname -r)"
        echo "previous run never confirmed $CONFIRM_S seconds of healthy operation"
        echo "remove this file to let nfqttl start again"
    } > "$SAFE"
    rm -f "$MARK"
    flush_rules
    pkill -9 nfqttl 2>/dev/null
    sync
    log "SAFEMODE: previous run did not confirm, flag written to $SAFE"
    exit 0
fi
{
    echo "started $(date '+%F %T') pid=$$"
    echo "bootreason=$(getprop ro.boot.bootreason) kernel=$(uname -r)"
} > "$MARK"
sync

log "=== boot: reason=$(getprop ro.boot.bootreason) kernel=$(uname -r) args='$ARGS' ==="
log "config: ttl=$T_TTL ttllan=$T_TLLAN split=$SPLIT queue=$QNUM iface=${WAN_FORCE:-auto}"
log "env: android=$(getprop ro.build.version.release) sdk=$(getprop ro.build.version.sdk) abi=$(getprop ro.product.cpu.abi) boot_completed=$(getprop sys.boot_completed) iptables=$(iptables --version 2>/dev/null)"
case "$(iptables --version 2>/dev/null)" in
    *nf_tables*) log "WARNING: iptables backend is nftables; NFQUEUE on that backend is untested" ;;
esac
set_offload

pkill -9 nfqttl 2>/dev/null
flush_rules
start_daemon || { log "abort: daemon not running, rules NOT applied"; rm -f "$MARK"; exit 1; }
apply_rules

# WAN device detected by the last apply_rules (mobile data can come up
# after the module starts, or switch between ccmni0/usb/wlan).
WAN=

restarts=0
window=$(date +%s)
confirmed=0
confirm_left=$((CONFIRM_S / 15))
[ "$confirm_left" -lt 1 ] && confirm_left=1
while :; do
    sleep 15
    if [ -f "$LOGDIR/.disable" ]; then
        log "disable flag found, flushing rules and exiting"
        flush_rules
        pkill -9 nfqttl 2>/dev/null
        exit 0
    fi
    snapshot
    if [ "$confirmed" -eq 0 ]; then
        confirm_left=$((confirm_left - 1))
        if [ "$confirm_left" -le 0 ] && [ "$restarts" -eq 0 ] \
           && [ "$(dmesg 2>/dev/null | grep -c 'kernel BUG')" -eq 0 ] \
           && daemon_pid >/dev/null 2>&1; then
            rm -f "$MARK"
            echo "$(date '+%F %T') uptime=$(cut -d. -f1 /proc/uptime)" > "$LOGDIR/boot.ok"
            sync
            confirmed=1
            log "confirmed healthy after ${CONFIRM_S}s, safe-mode marker cleared"
        fi
    fi
    cur=$(wan_iface)
    if [ "$cur" != "$WAN" ]; then
        log "WAN changed: '$WAN' -> '$cur', reapplying rules"
        apply_rules
    fi
    if ! daemon_pid >/dev/null 2>&1; then
        now=$(date +%s)
        if [ $((now - window)) -gt $RESTART_WINDOW ]; then
            restarts=0
            window=$now
        fi
        restarts=$((restarts + 1))
        log "nfqttl died (restart $restarts/$MAX_RESTARTS)"
        if [ "$restarts" -gt "$MAX_RESTARTS" ]; then
            log "KILLSWITCH: too many restarts, flushing rules (network stays usable)"
            flush_rules
            exit 0
        fi
        start_daemon && apply_rules
    fi
done
