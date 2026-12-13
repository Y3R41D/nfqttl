# RCA: reinicio del teléfono con nfqttl activo

## Síntoma

Con el módulo activo y el hotspot en uso, el teléfono se reinicia solo
(no es un soft reboot: es un **kernel panic**, el bootloader reporta
`ro.boot.bootreason=kernel_panic`).

## Evidencia

- `/sys/fs/pstore/console-ramoops-0` y `/data/system/dropbox/KERNEL_PANIC@*`
  del 2026-12-12 y del 2026-12-13.
- Tres panics en 8 minutos en la reproducción (2026-12-13), siempre a
  ~100-260 s de uptime.

Traza (idéntica en todas las reproducciones):

```
[ 260.720397][ T3274] kernel BUG at net/core/skbuff.c:2098!
[ 260.745606][ T3274] CPU: 2 PID: 3274 Comm: nfqttl
[ 260.745860][ T3274]  pskb_expand_head+0x434/0x460
[ 260.745870][ T3274]  skb_cow+0x64/0x78
[ 260.745879][ T3274]  ip_forward+0x2e8/0x3c4
[ 260.745898][ T3274]  nf_reinject+0x1e0/0x208
[ 260.745907][ T3274]  nfqnl_recv_verdict+0x510/0x534
```

`net/core/skbuff.c:2098` es `BUG_ON(skb_shared(skb))` dentro de
`pskb_expand_head()`: el kernel aborta si intenta expandir la cabecera de
un skb compartido.

## Causa

1. El módulo encolaba **todo** el tráfico en `mangle PREROUTING`
   (NFQUEUE 6464).
2. Los paquetes **reenviados** (hotspot/tethering) también se encolaban ahí.
3. Al devolver el veredicto con el paquete modificado, `nf_reinject()`
   retoma el paquete en `ip_rcv_finish()` y, como el destino no es local,
   entra a `ip_forward()`.
4. `ip_forward()` llama `skb_cow()` sobre un skb compartido ->
   `pskb_expand_head()` -> `BUG_ON(skb_shared)` -> panic.

El bug es del kernel (GKI 6.6.82 + MTK, sin `CONFIG_NF_TABLES` ni
`xt_TTL`), pero el módulo lo provoca: sin NFQUEUE en PREROUTING sobre
tráfico reenviado, ese camino no se ejecuta.

## Fix aplicado

- El tráfico **reenviado** se encola en `mangle FORWARD` en vez de
  PREROUTING. El veredicto se reanuda después de `ip_forward()` (que ya
  decrementó el TTL), así que `skb_cow()`/`pskb_expand_head()` nunca se
  alcanza y el rewrite de TTL sigue funcionando.
- **PREROUTING no se engancha nunca**: el veredicto de un paquete encolado
  ahí se reanuda *antes* de `ip_forward()`, así que también reentra el mismo
  camino (por eso la regla vieja de `-m addrtype --dst-type LOCAL` era un
  riesgo, no una excepción). `FORWARD` cubre las dos direcciones del tráfico
  de la WAN.
- `NFQUEUE --queue-bypass` + `NFQA_CFG_F_FAIL_OPEN`: si el handler muere o
  la cola se llena, el kernel acepta los paquetes en vez de tirar toda la
  red.
- `nfq_set_queue_maxlen(1024)`.

## Bugs adicionales corregidos en el C

- `setsockopt(SO_MARK)` pasaba `sizeof(mark)` (8, tamaño del puntero) en
  vez de `sizeof(*mark)` (4): el mark **nunca** se aplicaba, por lo que no
  había protección contra el bucle de reinyección del split.
- Mark por defecto `0x10000064` y corte explícito: los paquetes
  reinyectados se aceptan sin volver a partirlos.
- `nfq_get_payload() <= 0` o `newdata == NULL` -> accept sin tocar nada.
- VLA de tamaño de paquete en la pila -> buffer estático de 64 KB con
  chequeo de tamaño.
- Chequeos de `doff`, `len_payload` y `allhdrl` antes de partir.
- `checkhost()` ya no lee más allá del payload.
- `capget/capset` vía `syscall()` (compatible con musl/static).
- stdout line-buffered: los logs llegan al archivo antes de un panic.

## Segundo incidente: GSO (v3.1, descartado)

En v3.1 se probó a limitar la copia a 32 KB y activar `NFQA_CFG_F_GSO` para
bajar CPU. El teléfono se **colgó** (no panic: el pstore quedó en cero y hubo
que apagarlo a la fuerza). El riesgo concreto: con GSO el kernel entrega skbs
sin segmentar y la copia los trunca; un paquete GSO de exactamente el tamaño
del límite no lo detecta el chequeo `len > sizepacket`, así que se
reinyectaba **truncado** por el mismo camino de skb que ya había hecho panic.

Se revirtió (copia completa `0xffff`, sin GSO) y se agregó un invariante:
si `iphdr->tot_len` (o `ip6_plen + 40`) dice más bytes de los que llegaron,
el paquete se acepta **sin tocarlo**. Es decir, cualquier truncamiento futuro
falla de forma segura.

Además, `service.sh` ahora espera a `sys.boot_completed=1`: un fallo del
módulo no puede parecer un bootloop (los gestores desactivan el módulo
después de varios arranques fallidos) y no compite con netd por el lock de
xtables durante el arranque.

## Modo seguro

El módulo escribe `.starting` antes de tocar iptables y lo borra recién tras
5 minutos sanos. Si el arranque siguiente encuentra la marca (el anterior
murió dentro de la ventana), escribe `SAFEMODE` y no aplica reglas: el
teléfono queda con red normal y sin ciclo de cuelgues. Se limpia borrando
`/data/adb/nfqttl/SAFEMODE` o reinstalando el zip.

## Logs persistentes

`service.sh` lanza `supervisor.sh`, que:

- guarda el dump de `/sys/fs/pstore` en `/data/adb/nfqttl/panic-*` en cada
  arranque nuevo;
- escribe `module.log` (arranque, reglas, muertes y reinicios del handler);
- captura stdout/stderr del binario en `nfqttl.out`;
- hace snapshots cada 15 s (`state.log`, `dmesg.snap`) con uptime,
  contadores de las cadenas, memoria y load;
- watchdog: reinicia el handler y, si muere más de 3 veces en 10 min,
  hace *kill-switch* (vacía las reglas para no dejar la red muerta).
