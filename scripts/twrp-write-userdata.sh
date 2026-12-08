#!/bin/sh
# Write out/userdata.img to USERDATA from TWRP over adb, in 256 MiB chunks,
# each checked with sha256 on the phone. Works with a broken screen (no
# TWRP menus) and resumes after a dropped connection.
#
# Usage: sh scripts/twrp-write-userdata.sh [first chunk]
# Env:
#   ADB=...   adb binary. From WSL use the Windows one (usbipd drops long
#             transfers), e.g. ADB=/mnt/c/.../platform-tools/adb.exe, with
#             the phone unbound from usbipd.
#   IMG=...   sparse image (default out/userdata.img); converted to raw once
#             (out/userdata-raw.img, the SIZE of make-ufs-image.sh)
#   BOOT=...  also write this boot image (e.g. out/new-boot.img) to BOOT
#
# Each chunk goes with `adb push` (adb exec-in drops the end of the stream
# with TWRP's adbd) to TWRP's /tmp (RAM), then dd writes it into place.
set -e
P=$(cd "$(dirname "$0")/.." && pwd)
ADB=${ADB:-adb}
IMG=${IMG:-$P/out/userdata.img}
RAW=${IMG%.img}-raw.img
CH=256                 # MiB per chunk
i=${1:-0}

command -v simg2img >/dev/null || { echo "missing tool: simg2img"; exit 1; }
[ -f "$IMG" ] || { echo "$IMG missing: run scripts/make-ufs-image.sh"; exit 1; }
[ "$RAW" -nt "$IMG" ] || simg2img "$IMG" "$RAW"
N=$(( ($(stat -c %s "$RAW") + CH*1024*1024 - 1) / (CH*1024*1024) ))

$ADB get-state | grep -q recovery || { echo "phone not in TWRP (adb get-state)"; exit 1; }
part() { # <PARTNAME> → /dev/block/sdXN on the phone
	$ADB shell "for b in /sys/class/block/sd*; do grep -q '^PARTNAME=$1\$' \$b/uevent && echo /dev/block/\${b##*/}; done" | tr -d '\r'
}
DEV=$(part USERDATA)
[ -n "$DEV" ] || { echo "no USERDATA partition found"; exit 1; }
if $ADB shell "grep -q '^$DEV ' /proc/mounts" ; then
	$ADB shell umount /data || { echo "$DEV is mounted and umount failed"; exit 1; }
fi
echo "writing $RAW to $DEV in $N chunks of $CH MiB"

# adb.exe needs a Windows path for the file it pushes
case $ADB in
*.exe)	T=$(wslpath "$(cmd.exe /c echo %TEMP% 2>/dev/null | tr -d '\r')")/s8chunk.bin
	TP=$(wslpath -w "$T") ;;
*)	T=$P/out/s8chunk.bin; TP=$T ;;
esac
trap 'rm -f "$T"' EXIT

bs=$((4*1024*1024)); cnt=$((CH/4))
while [ $i -lt $N ]; do
	s=$((i*cnt))
	dd if="$RAW" of="$T" bs=$bs skip=$s count=$cnt 2>/dev/null
	len=$(stat -c %s "$T")     # the last chunk can be shorter
	want=$(sha256sum "$T" | cut -d' ' -f1)
	$ADB push "$TP" /tmp/chunk.bin >/dev/null || { echo "chunk $i: push failed; resume: $0 $i"; exit 1; }
	got=$($ADB shell "dd if=/tmp/chunk.bin of=$DEV bs=$bs seek=$s 2>/dev/null && rm /tmp/chunk.bin && sync && dd if=$DEV bs=$bs skip=$s count=$cnt 2>/dev/null | head -c $len | sha256sum" | cut -d' ' -f1)
	[ "$want" = "$got" ] || { echo "chunk $i: sha256 mismatch; resume: $0 $i"; exit 1; }
	i=$((i+1)); echo "chunk $i/$N OK"
done
echo "USERDATA written"

if [ -n "$BOOT" ]; then
	BDEV=$(part BOOT)
	[ -n "$BDEV" ] || { echo "no BOOT partition found"; exit 1; }
	cp "$BOOT" "$T"
	want=$(sha256sum "$T" | cut -d' ' -f1); len=$(stat -c %s "$T")
	$ADB push "$TP" /tmp/boot.img >/dev/null
	got=$($ADB shell "dd if=/tmp/boot.img of=$BDEV bs=$bs 2>/dev/null && rm /tmp/boot.img && sync && head -c $len $BDEV | sha256sum" | cut -d' ' -f1)
	[ "$want" = "$got" ] || { echo "BOOT: sha256 mismatch"; exit 1; }
	echo "$(basename "$BOOT") written to BOOT ($BDEV)"
fi
echo "done: reboot with '$ADB reboot'"
