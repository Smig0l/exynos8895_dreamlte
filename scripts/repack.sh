#!/bin/sh
# Repack out/uniLoader into your phone's own stock boot.img (its header and
# "extra" section are kept) and check the result.
#
# Usage: sh scripts/repack.sh <stock-boot.img> [output.img]
#   default output: out/new-boot.img
#
# The stock boot.img is your own phone's backup (TWRP → Backup → Boot);
# it is never committed. magiskboot comes from the Magisk v21.4 release zip,
# downloaded once into out/tools/ and checked against a known sha256.
set -e
P=$(cd "$(dirname "$0")/.." && pwd)
[ $# -ge 1 ] || { sed -n '2,10p' "$0"; exit 1; }
STOCK=$(realpath "$1")
OUTIMG=$(realpath -m "${2:-$P/out/new-boot.img}")
[ -f "$STOCK" ] || { echo "no such file: $STOCK"; exit 1; }
[ -f "$P/out/uniLoader" ] || { echo "out/uniLoader missing: run scripts/build-all.sh first"; exit 1; }

MAGISK_URL=https://github.com/topjohnwu/Magisk/releases/download/v21.4/Magisk-v21.4.zip
MAGISK_SHA=35369e23bc565888e8d8ec62294edaaae98ef4e15ba81349274cd74f8eb3c214
T=$P/out/tools
MB=$T/magiskboot
if [ ! -x "$MB" ]; then
	mkdir -p "$T"
	[ -f "$T/Magisk-v21.4.zip" ] || curl -fsSL -o "$T/Magisk-v21.4.zip" "$MAGISK_URL"
	echo "$MAGISK_SHA  $T/Magisk-v21.4.zip" | sha256sum -c -
	# x86/magiskboot is a static i386 binary; runs on x86_64 hosts with
	# 32-bit emulation (default on Debian/Ubuntu kernels and WSL2).
	unzip -p "$T/Magisk-v21.4.zip" x86/magiskboot > "$MB"
	chmod +x "$MB"
fi

W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
cd "$W"
"$MB" unpack "$STOCK" >/dev/null 2>&1
cp "$P/out/uniLoader" kernel
"$MB" repack "$STOCK" "$OUTIMG"

# Check: the new image must hold uniLoader byte for byte (magiskboot splits
# the dtb it finds inside uniLoader into kernel_dtb; that is harmless).
mkdir check && cd check
"$MB" unpack "$OUTIMG" 2>&1 | grep -E "KERNEL_FMT|EXTRA_SZ" || true
cat kernel kernel_dtb 2>/dev/null | cmp - "$P/out/uniLoader" \
	&& echo "OK: $OUTIMG contains out/uniLoader" \
	|| { echo "ERROR: kernel in $OUTIMG differs from out/uniLoader"; exit 1; }
