#!/bin/sh
# Build static arm64 busybox (once). CONFIG_TC fails with new kernel headers.
set -e
P=$(cd "$(dirname "$0")/.." && pwd)
cd $P/busybox
export ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-
make defconfig
sed -i 's/^CONFIG_TC=y/# CONFIG_TC is not set/; s/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/' .config
make oldconfig </dev/null
make -j$(nproc) && make busybox.links
