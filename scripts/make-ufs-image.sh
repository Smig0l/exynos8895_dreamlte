#!/bin/sh
# Turn out/debian-rootfs.tar into a Debian root for the internal UFS
# USERDATA partition, with no SD card and no script on the phone:
#   out/userdata.img          sparse ext4 image: write it from TWRP with
#                             scripts/twrp-write-userdata.sh  [route A]
#                             (Download mode failed so far)    [route B]
#   out/debian-ufs-rootfs.tar the same tree as a tar: unpack it into /data
#                             from TWRP                        [route C]
#
# Usage: sh scripts/make-ufs-image.sh
# Env:
#   SIZE=4G        filesystem size in the image; grown to the whole USERDATA
#                  on first boot by s8-growfs.service
#   WIFI=dir       Wi-Fi blobs (default firmware/wifi/wifi if it exists),
#   CID=... or NVRAM=...   installed with install-wifi-firmware.sh; without
#                  CID/NVRAM the Wi-Fi firmware is left out (warning)
#   ODIN=1         also write out/AP_debian.tar (boot.img + userdata.img)
#                  for Odin's AP slot; needs out/new-boot.img
#
# No root needed: mke2fs (e2fsprogs >= 1.47.1) builds the filesystem straight
# from the tar, owners and xattrs included. Output contains proprietary
# firmware if WIFI is used: never publish it.
set -e
P=$(cd "$(dirname "$0")/.." && pwd)
BASE=$P/out/debian-rootfs.tar
TAR=$P/out/debian-ufs-rootfs.tar
IMG=$P/out/userdata.img
SIZE=${SIZE:-4G}
LABEL=debian-ufs
[ -f "$BASE" ] || { echo "$BASE missing: run sudo sh scripts/build-rootfs.sh"; exit 1; }
for t in mke2fs e2fsck img2simg python3; do
	command -v $t >/dev/null || { echo "missing tool: $t"; exit 1; }
done

W=$(mktemp -d "$P/out/ufsimg.XXXXXX")
trap 'rm -rf "$W"' EXIT
S=$W/stage
mkdir -p "$S/etc/systemd/system/multi-user.target.wants"

# ---- files that differ from the SD root ----
printf 'PARTLABEL=USERDATA\t/\text4\tdefaults,noatime\t0\t1\n/dev/mmcblk0p1\t/mnt/sdlogs\tvfat\tdefaults,nofail,noatime\t0\t2\n' > "$S/etc/fstab"
echo "image built $(date -Is) by make-ufs-image.sh" > "$S/etc/s8-ufs-root"
: > "$S/etc/s8-growfs"
cp "$P/scripts/rootfs-files/s8-growfs.service" "$S/etc/systemd/system/"
ln -s /etc/systemd/system/s8-growfs.service \
	"$S/etc/systemd/system/multi-user.target.wants/s8-growfs.service"

WIFI=${WIFI:-$P/firmware/wifi/wifi}
if [ -d "$WIFI" ] && { [ -n "$CID" ] || [ -n "$NVRAM" ]; }; then
	NVRAM=$NVRAM sh "$P/scripts/install-wifi-firmware.sh" "$WIFI" "${CID:--}" "$S"
else
	echo "WARNING: no Wi-Fi firmware in the image (set WIFI= and CID= or NVRAM=)"
fi

# ---- merge: base tar + stage → $TAR (stage wins; lib/ → usr/lib/, merged /usr) ----
python3 -I - "$BASE" "$S" "$TAR" <<'EOF'
import os, sys, tarfile
base, stage, out = sys.argv[1:]
def norm(n):
    n = n.rstrip('/')
    return n[2:] if n.startswith('./') else n
extra = {}
for d, dirs, files in os.walk(stage):
    for e in dirs + files:
        p = os.path.join(d, e)
        n = os.path.relpath(p, stage)
        if n == 'lib':
            continue                   # /lib is the base's symlink to usr/lib
        if n.startswith('lib/'):
            n = 'usr/' + n             # merged /usr
        extra[n] = p
src = tarfile.open(base)
dst = tarfile.open(out, 'w', format=tarfile.PAX_FORMAT)
have = set()
for ti in src:
    n = norm(ti.name)
    have.add(n)
    if n in extra and not ti.isdir():
        continue                       # replaced below
    dst.addfile(ti, src.extractfile(ti) if ti.isreg() else None)
for n in sorted(extra):                # sorted: parents before children
    p = extra[n]
    if n in have and os.path.isdir(p) and not os.path.islink(p):
        continue                       # keep the base tree's directory
    ti = dst.gettarinfo(p, './' + n)
    ti.uid = ti.gid = 0
    ti.uname = ti.gname = 'root'
    if ti.isreg():
        with open(p, 'rb') as f: dst.addfile(ti, f)
    else:
        dst.addfile(ti)
dst.close()
EOF

# ---- filesystem image ----
rm -f "$IMG"
mke2fs -q -t ext4 -L "$LABEL" -d "$TAR" "$W/raw.img" "$SIZE"
e2fsck -fn "$W/raw.img" >/dev/null
img2simg "$W/raw.img" "$IMG"
ls -la "$TAR" "$IMG"

if [ "$ODIN" = 1 ]; then
	[ -f "$P/out/new-boot.img" ] || { echo "out/new-boot.img missing: run repack.sh"; exit 1; }
	ln -s "$P/out/new-boot.img" "$W/boot.img"
	ln -s "$IMG" "$W/userdata.img"
	tar -H ustar -h -C "$W" -cf "$P/out/AP_debian.tar" boot.img userdata.img
	ls -la "$P/out/AP_debian.tar"
fi
