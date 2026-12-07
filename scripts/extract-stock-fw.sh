#!/bin/sh
# UNTESTED on a real package: get the two phone-specific inputs from Samsung's
# official SM-G950F firmware instead of from the phone (TWRP backup + adb):
#   - boot.img      → <outroot>/repack/boot.img        (template for repack.sh)
#   - Wi-Fi blobs   → <outroot>/firmware/wifi/wifi/    (for install-wifi-firmware.sh)
#
# Usage: sh scripts/extract-stock-fw.sh <AP_*.tar.md5> [outroot]
#   AP_*.tar.md5  the AP file of an official SM-G950F firmware package
#                 (scripts/fetch-stock-fw.sh downloads it with samloader)
#   outroot       where repack/ and firmware/ are created (default: the repo)
#
# An output that already exists is skipped, never overwritten.
# Needs: tar, lz4, simg2img (android-sdk-libsparse-utils), debugfs (e2fsprogs).
# No root needed: files are read out of system.img with debugfs, not mounted.
# About 5 GB of free space in out/ for the unpacked system.img.
# The blobs are proprietary: never commit or publish them.
set -e
P=$(cd "$(dirname "$0")/.." && pwd)
[ $# -ge 1 ] || { sed -n '2,16p' "$0"; exit 1; }
AP=$(realpath "$1")
O=$(realpath -m "${2:-$P}")
[ -f "$AP" ] || { echo "no such file: $AP"; exit 1; }
for t in tar lz4 simg2img debugfs md5sum; do
	command -v $t >/dev/null || { echo "missing tool: $t"; exit 1; }
done

BOOT=$O/repack/boot.img
WIFI=$O/firmware/wifi/wifi

# .tar.md5 = tar archive + one trailing "<md5>  <name>" line. Check it.
# The tar's zero padding has no newline, so strip NULs before taking the line.
LAST=$(tail -c 512 "$AP" | tr -d '\000' | tail -n 1)
case $LAST in
[0-9a-f][0-9a-f]*\ \ *)
	SZ=$(stat -c %s "$AP")
	LEN=$((${#LAST} + 1))
	SUM=$(head -c $((SZ - LEN)) "$AP" | md5sum | cut -d' ' -f1)
	[ "$SUM" = "${LAST%% *}" ] || { echo "md5 mismatch: $AP is damaged"; exit 1; }
	echo "md5 OK"
	;;
*) echo "no md5 trailer (plain .tar?), not checked" ;;
esac

mkdir -p "$P/out"
W=$(mktemp -d "$P/out/stockfw.XXXXXX")
trap 'rm -rf "$W"' EXIT
LIST=$(tar -tf "$AP" 2>/dev/null)

# Extract one member (name with or without .lz4) to $W/<name>, decompressed.
get() {
	m=$(echo "$LIST" | grep -xE "$1(\.lz4)?" | head -1)
	[ -n "$m" ] || { echo "$1 not found in $AP"; return 1; }
	tar -xf "$AP" -C "$W" "$m" 2>/dev/null
	case $m in *.lz4) lz4 -dq --rm "$W/$m" "$W/$1" ;; esac
}

# --- boot.img: used only as header + DTBH template by repack.sh ---
if [ -e "$BOOT" ]; then
	echo "skip: $BOOT exists"
else
	get boot.img
	head -c 8 "$W/boot.img" | grep -q 'ANDROID!' || { echo "boot.img: not an Android boot image"; exit 1; }
	install -D -m 644 "$W/boot.img" "$BOOT"
	rm -f "$W/boot.img"
	echo "wrote $BOOT"
fi

# --- Wi-Fi blobs from system.img ---
if [ -e "$WIFI" ]; then
	echo "skip: $WIFI exists"
else
	get system.img
	IMG=$W/system.img
	# Android sparse image magic 0xed26ff3a (little endian: 3a ff 26 ed)
	if [ "$(od -An -tx1 -N4 "$IMG" | tr -d ' ')" = "3aff26ed" ]; then
		simg2img "$IMG" "$W/system.raw"
		rm -f "$IMG"
		IMG=$W/system.raw
	fi
	# Stock Pie keeps the vendor files inside SYSTEM; the path depends on
	# whether the image is system-as-root. Try the known places.
	SRC=
	for d in /vendor/etc/wifi /system/vendor/etc/wifi /etc/wifi /system/etc/wifi; do
		if debugfs -R "ls -p $d" "$IMG" 2>/dev/null | grep -q '/bcmdhd_sta\.bin'; then
			SRC=$d; break
		fi
	done
	[ -n "$SRC" ] || { echo "no bcmdhd_sta.bin* found in system.img"; exit 1; }
	mkdir -p "$W/rd"
	debugfs -R "rdump $SRC $W/rd" "$IMG" >/dev/null 2>&1
	install -d "$WIFI"
	cp -pr "$W/rd/wifi/." "$WIFI/"
	echo "wrote $WIFI (from $SRC):"
	ls "$WIFI" | sed 's/^/  /'
fi

cat <<EOF

Next:
  sh scripts/repack.sh $BOOT
  sudo sh scripts/install-wifi-firmware.sh $WIFI <cid> <rootfs-dir>
The <cid> cannot come from the firmware package (see README, "Inputs from
the official firmware"): use your recorded one, or NVRAM=<file> to pick one.
EOF
