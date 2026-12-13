#!/bin/sh
# Recompila libs/<abi>/nfqttl desde src/nfqttl.c + las libs vendoreadas,
# sin NDK: zig trae su propio toolchain y libc (musl, static).
#
#   git clone https://github.com/Y3R41D/nfqttl-src ../nfqttl-src
#   mise use -g zig
#   ./build.sh [ruta-a-nfqttl-src]
set -eu

ROOT=$(cd "$(dirname "$0")" && pwd)
SRC=${1:-$ROOT/../nfqttl-src}
ZIG=${ZIG:-zig}
OUT_ABI=${ABI:-arm64-v8a}

command -v "$ZIG" >/dev/null 2>&1 || {
    echo "error: falta 'zig' (mise use -g zig)" >&2
    exit 1
}

[ -d "$SRC/lib/libnetfilter_queue" ] || {
    echo "error: no encuentro las fuentes en $SRC" >&2
    echo "       git clone https://github.com/Y3R41D/nfqttl-src \"$SRC\"" >&2
    exit 1
}

cp -f "$ROOT/src/nfqttl.c" "$SRC/nfqttl.c"

cd "$SRC"
"$ZIG" cc -target aarch64-linux-musl -O2 -s -static -std=gnu11 -D_GNU_SOURCE \
    -D_UAPI_LINUX_TCP_H -D__USE_BSD -D_UAPI_NFNETLINK_H -DHAVE_LIBMNL \
    -I. -Ilib/libnetlink/include/uapi -Ilib/libnetlink/include \
    -Ilib/libmnl/include -Ilib/libnetfilter_queue/include \
    -Ilib/libnetfilter_queue -Ilib/libnetfilter_queue/src \
    -Ilib/libnfnetlink/include -Iinclude \
    nfqttl.c \
    lib/libnetlink/libnetlink.c \
    lib/libnfnetlink/src/iftable.c \
    lib/libnfnetlink/src/rtnl.c \
    lib/libnfnetlink/src/libnfnetlink.c \
    lib/libmnl/src/attr.c \
    lib/libmnl/src/socket.c \
    lib/libmnl/src/nlmsg.c \
    lib/libmnl/src/callback.c \
    lib/libnetfilter_queue/src/libnetfilter_queue.c \
    lib/libnetfilter_queue/src/nlmsg.c \
    lib/libnetfilter_queue/src/extra/ipv4.c \
    lib/libnetfilter_queue/src/extra/ipv6.c \
    lib/libnetfilter_queue/src/extra/tcp.c \
    lib/libnetfilter_queue/src/extra/pktbuff.c \
    lib/libnetfilter_queue/src/extra/checksum.c \
    -o nfqttl

cp -f "$SRC/nfqttl" "$ROOT/libs/$OUT_ABI/nfqttl"
echo "OK: $ROOT/libs/$OUT_ABI/nfqttl ($(wc -c < "$ROOT/libs/$OUT_ABI/nfqttl") bytes)"
