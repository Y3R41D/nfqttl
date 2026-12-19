# Nfqttl (fork)

* Módulo para modificar el TTL/seq de los paquetes en tethering.
* Normaliza el TTL de los paquetes reenviados: tras `ip_forward()` llegan con
  63/127 (cliente 64/128) y salen por la WAN con 64 (`ttl=64`).
* Parte secuencias TCP (anti-DPI / anti-detección de tethering) en puertos 80/443.
* Desactiva el BPF/hardware offload del tethering (override de DeviceConfig +
  limpieza de filtros TC) para que el tráfico pase por `FORWARD`/NFQUEUE.
* Devuelve a TTL 64 los paquetes entrantes con TTL 1.
* IPv6: reescribe el hop-limit igual que IPv4 (en 2.8 el IPv6 de salida se
  descartaba, lo que dejaba sin internet a los clientes en operadores v6-only).

> **Fork con fixes críticos.** La versión 2.8 podía tirar un **kernel panic**
> (`kernel BUG at net/core/skbuff.c:2098`, `ip_forward` -> `skb_cow` ->
> `pskb_expand_head`) al usar el hotspot, porque encolaba en
> `mangle PREROUTING` paquetes que después había que reenviar.
> Detalle completo en [RCA.md](RCA.md).

## Cómo usar

1. Instalar el zip desde el gestor de módulos (KernelSU / Magisk / APatch).
2. Reiniciar.
3. El módulo arranca solo (service.sh -> supervisor.sh).

## WebUI / control temporal

El módulo incluye `webroot/index.html`: desde el gestor (KernelSU / APatch)
pulsa **Abrir** en la tarjeta del módulo. La WebUI permite:

* Ver estado (daemon, reglas FORWARD, BPF offload, autoarranque).
* **Activar ahora** / **Desactivar ahora** el fix de forma temporal (root).
* Editar `ttl`, `ttllan`, `split`, `queue`, `interface` y aplicar.
* Activar/desactivar el autoarranque del módulo al iniciar.
* Ver los últimos logs.

Lo mismo se puede hacer por shell root con `control.sh`:

```sh
su -c 'sh /data/adb/modules/nfqttl/control.sh status'
su -c 'sh /data/adb/modules/nfqttl/control.sh on'
su -c 'sh /data/adb/modules/nfqttl/control.sh off'
su -c 'sh /data/adb/modules/nfqttl/control.sh autostart off'
```

En la PC, con adb: `scripts/tether-fix-on.sh` y `scripts/tether-fix-off.sh`
aplican/quitan el fix temporalmente sin tocar el autoarranque del módulo.

## Configuración

Al primer arranque se crea `/data/adb/nfqttl/config`:

```ini
ttl=64          # TTL final de los paquetes que salen por la WAN (lo que ve el operador)
ttllan=65       # se conserva por compatibilidad (no se usa en el hook FORWARD)
split=1         # 1 = partir secuencias TCP (anti-DPI), 0 = apagado
queue=6464      # numero de cola NFQUEUE
interface=      # interfaz WAN forzada; vacio = detectarla sola
```

Se lee en cada arranque: edita el archivo y reinicia. Los valores fuera de
rango se corrigen solos. `NFQTTL_ARGS` (p. ej.
`NFQTTL_ARGS="-t 64 --ttllan=65 -n 6464 -s"`) tiene prioridad sobre el
archivo para pruebas puntuales.

## Modo seguro (anti-cuelgue)

Antes de tocar iptables el módulo escribe `/data/adb/nfqttl/.starting` y solo
lo borra tras **5 minutos sanos** (daemon vivo, sin `kernel BUG`). Si el
teléfono se cae dentro de esa ventana (panic, cuelgue o apagado a la fuerza),
en el arranque siguiente el módulo **no aplica reglas**: escribe
`/data/adb/nfqttl/SAFEMODE` y sale, dejando el teléfono con red normal.

Para reintentar: `rm /data/adb/nfqttl/SAFEMODE` o reinstalar el zip (el
instalador lo limpia). El botón **Acción** muestra el estado y el contenido
del flag.

Cada 15 s se escribe `/data/adb/nfqttl/heartbeat` (uptime, pid, reinicios) y
se hace `sync`: un cuelgue ya no se lleva los últimos logs a cero (ext4
descarta las escrituras sin sincronizar al apagar a la fuerza).

## Qué cambia respecto de 2.8

* Tráfico **reenviado** encolado en `mangle FORWARD` (no en PREROUTING): el
  veredicto no vuelve a entrar a `ip_forward()`, que es donde el kernel
  hacía `BUG_ON(skb_shared)`.
* `NFQUEUE --queue-bypass` + `NFQA_CFG_F_FAIL_OPEN`: si el handler muere,
  la red sigue funcionando (antes se caía todo).
* **PREROUTING no se engancha nunca** y no se usa GSO: los dos son caminos
  que reinyectan paquetes antes de `ip_forward()`/`skb_cow()`, que es
  justo donde este kernel hace `BUG_ON(skb_shared)`.
* Si un paquete llega truncado (`tot_len` mayor que lo recibido) se acepta
  sin tocarlo.
* `service.sh` espera a que Android termine de arrancar
  (`sys.boot_completed`): un fallo del módulo no puede confundirse con un
  bootloop.
* Arreglado el mark de `SO_MARK` (pasaba 8 bytes en vez de 4) y corte de
  bucle para los paquetes reinyectados.
* Chequeos de payload/bounds y buffer estático en vez de VLA.
* **Logs persistentes** en `/data/adb/nfqttl/`:
  * `module.log` — arranque, reglas, muertes y reinicios del handler.
  * `nfqttl.out` — stdout/stderr del binario.
  * `state.log` — snapshot cada 15 s (uptime, contadores, memoria, load).
  * `dmesg.snap` — snapshot del dmesg cada 15 s.
  * `panic-*` — dump de `/sys/fs/pstore` guardado en cada arranque nuevo.
* Watchdog con kill-switch: si el handler muere >3 veces en 10 min, se vacían
  las reglas para no dejar la red muerta.
* **Acción** en el gestor (`action.sh`): muestra estado, config, reglas y los
  últimos logs sin tocar nada.
* `uninstall.sh`: al desinstalar mata el supervisor (para que no reviva el
  daemon) y borra las reglas; los logs quedan en `/data/adb/nfqttl/`.

## Compilar

El binario es aarch64 **static** (musl). Con zig, sin NDK:

```sh
git clone https://github.com/Y3R41D/nfqttl-src ../nfqttl-src
mise use -g zig
./build.sh
```

`build.sh` copia `src/nfqttl.c` al repo de fuentes, compila aarch64 static con
zig y deja el binario en `libs/arm64-v8a/nfqttl`. El comando `zig cc` completo
está en el script y en `BUILD.md` del [repo de fuentes](https://github.com/Y3R41D/nfqttl-src).

## Compatibilidad

* KernelSU / Magisk / APatch (KernelSU probado). Los scripts usan
  `#!/system/bin/sh` y no dependen de `/sbin/sh`, que no existe en Android
  reciente.
* Android 10+ **offload de tethering**: el módulo pone
  `tether_offload_disabled=1` al arrancar (si está en 0 los paquetes
  reenviados pueden saltarse netfilter y el TTL no se reescribe, en silencio).
  `uninstall.sh` restaura el valor original.
* Kernel con NFQUEUE. iptables **legacy** es el camino probado; si el backend
  es nftables el módulo lo avisa en `module.log` (sin probar).
* Detección de la interfaz WAN con `ip route get` (funciona con `ccmni*`,
  `rmnet*`, `wwan*`, `v4-*`/CLAT y USB), no con el nombre hardcodeado.
* Probado en moto g15 (lamu), **Android 15 / SDK 35**, kernel 6.6.82 MTK,
  iptables 1.8.10 legacy.

## Licencia

[GNU GPLv3](LICENSE). Original: [cyborg-one/nfqttl](https://github.com/cyborg-one/nfqttl) y
[cyborg-one/nfqttl-src](https://github.com/cyborg-one/nfqttl-src).
