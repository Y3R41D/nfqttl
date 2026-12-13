#!/system/bin/sh
# Boton "Accion" del gestor de modulos (KernelSU/Magisk): estado y logs.
# Solo lee; no toca reglas ni reinicia nada.
MODDIR=${0%/*}
LOGDIR=/data/adb/nfqttl

echo "=== nfqttl ==="
pid=$(pidof nfqttl 2>/dev/null)
if [ -n "$pid" ]; then
    echo "daemon: pid $pid"
else
    echo "daemon: NO esta corriendo"
fi
echo "uptime: $(cut -d. -f1 /proc/uptime)s"
echo "config: $(grep -v '^[[:space:]]*#' "$LOGDIR/config" 2>/dev/null | grep . | tr '\n' ' ')"
echo
echo "=== reglas ==="
iptables -w 5 -t mangle -S 2>/dev/null | grep -E 'nfqttl|NFQUEUE'
echo
echo "=== ultimos eventos (module.log) ==="
tail -n 15 "$LOGDIR/module.log" 2>/dev/null
echo
echo "=== ultimas lineas del daemon (nfqttl.out) ==="
tail -n 8 "$LOGDIR/nfqttl.out" 2>/dev/null
