#!/system/bin/sh
# Nfqttl (fork) - installer
# Solo instala el binario y limpia lo que haya dejado una version anterior.
# El arranque (daemon + reglas + logs) lo hace service.sh -> supervisor.sh.

ui_print " "
ui_print " ********************************** "
ui_print " *    Nfqttl (fork) v3.3          * "
ui_print " *  NFQUEUE seguro + config       * "
ui_print " ********************************** "

APP_ABI=$(getprop ro.product.cpu.abi)
ui_print " ABI: $APP_ABI"
[ -n "$APP_ABI" ] || abort "ro.product.cpu.abi vacio"
[ -f "$MODPATH/libs/$APP_ABI/nfqttl" ] || abort "Falta el binario para $APP_ABI"

cp -af "$MODPATH/libs/$APP_ABI/nfqttl" "$MODPATH/nfqttl" || abort "No pude copiar el binario"

# Limpieza de restos de versiones anteriores (fuente, backups, libs).
rm -rf "$MODPATH/libs" "$MODPATH/src" "$MODPATH/nfqttl.v2.8.bak"

# Parar instancias/reglas viejas: la version 2.8 encolaba PREROUTING y podia
# dejar reglas apuntando a una cola sin handler.
pkill -9 nfqttl 2>/dev/null
for t in iptables ip6tables; do
    command -v $t >/dev/null 2>&1 || continue
    for c in PREROUTING INPUT FORWARD OUTPUT POSTROUTING; do
        while $t -w 5 -t mangle -D "$c" -j nfqttli 2>/dev/null; do :; done
        while $t -w 5 -t mangle -D "$c" -j nfqttlo 2>/dev/null; do :; done
    done
    $t -w 5 -t mangle -F nfqttli 2>/dev/null
    $t -w 5 -t mangle -X nfqttli 2>/dev/null
    $t -w 5 -t mangle -F nfqttlo 2>/dev/null
    $t -w 5 -t mangle -X nfqttlo 2>/dev/null
done

set_perm "$MODPATH/nfqttl" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/supervisor.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/control.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
mkdir -p /data/adb/nfqttl

# Instalar es un "reintentar" explicito: limpiar el modo seguro.
if [ -f /data/adb/nfqttl/SAFEMODE ]; then
    ui_print " Aviso: habia SAFEMODE activo; se limpia al instalar."
fi
rm -f /data/adb/nfqttl/SAFEMODE /data/adb/nfqttl/.starting

ui_print " "
ui_print " Instalado. Reinicia para activar."
ui_print " Config: /data/adb/nfqttl/config"
ui_print " Logs:   /data/adb/nfqttl/"
