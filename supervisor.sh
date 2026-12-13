#!/sbin/sh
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
#   TTL decrement, so the rewrite still works) and PREROUTING only gets
#   packets addressed to this device (--dst-type LOCAL), which are never
#   forwarded and can never hit that path.
#
# Also: everything is logged to /data/adb/nfqttl and the panic dump is
# preserved on every boot, so a future reboot leaves evidence behind.

MODDIR=${0%/*}
LOGDIR=/data/adb/nfqttl
QNUM=${NFQTTL_QUEUE:-6464}
ARGS=${NFQTTL_ARGS:--s -u}

# The OUTPUT queue only exists to split the phone's own TCP connections: the
# TTL of locally generated traffic plays no part in tethering detection. In
# testing that queue carried ~98% of all packets (29.5k vs 667 forwarded in
# 13 min), so it is pure overhead when the split is disabled.
SPLIT=0
for a in $ARGS; do
    case "$a" in
        -s*|--split-tcp*) SPLIT=1 ;;
    esac
done
LOG=$LOGDIR/module.log
OUT=$LOGDIR/nfqttl.out
STATE=$LOGDIR/state.log
MAXLOG=2097152
MAX_RESTARTS=3
RESTART_WINDOW=600

mkdir -p "$LOGDIR"

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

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
        # Locally *destined* traffic only (never forwarded -> safe).
        $t -w 5 -t mangle -A PREROUTING -m addrtype --dst-type LOCAL -j nfqttli 2>/dev/null \
            || log "rules: PREROUTING/addrtype skipped ($t)"
    done
    log "rules applied (queue $QNUM)"
}

start_daemon() {
    rotate "$OUT" "$MAXLOG"
    log "starting: nfqttl $ARGS"
    setsid sh -c "exec $MODDIR/nfqttl $ARGS >>'$OUT' 2>&1" >/dev/null 2>&1 &
    sleep 2
    pid=$(pidof nfqttl)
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
        echo "nfqttl: $(pidof nfqttl)"
        echo "iptables:"
        iptables -w 5 -t mangle -L nfqttli -n -v 2>/dev/null | tail -2
        iptables -w 5 -t mangle -L nfqttlo -n -v 2>/dev/null | tail -2
        echo "mem: $(grep -E 'MemFree|MemAvailable' /proc/meminfo | tr '\n' ' ')"
        echo "load: $(cat /proc/loadavg)"
    } > "$STATE.tmp" 2>&1 && mv -f "$STATE.tmp" "$STATE"
    dmesg 2>/dev/null | tail -n 2000 > "$LOGDIR/dmesg.snap.tmp" 2>/dev/null \
        && mv -f "$LOGDIR/dmesg.snap.tmp" "$LOGDIR/dmesg.snap"
}

save_pstore
log "=== boot: reason=$(getprop ro.boot.bootreason) kernel=$(uname -r) args='$ARGS' ==="

pkill -9 nfqttl 2>/dev/null
flush_rules
start_daemon || { log "abort: daemon not running, rules NOT applied"; exit 1; }
apply_rules

# WAN device detected by the last apply_rules (mobile data can come up
# after the module starts, or switch between ccmni0/usb/wlan).
WAN=

restarts=0
window=$(date +%s)
while :; do
    sleep 15
    snapshot
    cur=$(wan_iface)
    if [ "$cur" != "$WAN" ]; then
        log "WAN changed: '$WAN' -> '$cur', reapplying rules"
        apply_rules
    fi
    if ! pidof nfqttl >/dev/null 2>&1; then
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
