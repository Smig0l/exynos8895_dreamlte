#!/bin/sh
# Copy the running Debian (booted from the SD card) onto the internal UFS
# USERDATA partition, so the initramfs boots it from UFS (SD stays fallback).
#
# Run ON THE PHONE as root, while booted from the SD card:
#   scp scripts/ufs-install-rootfs.sh scripts/rootfs-files/60-ufs-readonly.rules root@172.16.42.1:/root/
#   ssh root@172.16.42.1        # then, on the phone:
#   sh /root/ufs-install-rootfs.sh
#
# What it does:
#   1. Checks: root is on mmcblk0p2, USERDATA exists, is large, not mounted.
#   2. Backs up every small UFS partition (EFS, PARAM, ...) and the boot LUs
#      (sdb, sdc, sdd) to the SD card's FAT partition: s8-ufs-backup/.
#   3. Asks you to type a confirmation. Nothing is written to UFS before.
#   4. Installs the narrowed udev read-only rule (all UFS partitions stay
#      read-only except USERDATA), makes USERDATA writable.
#   5. mkfs.ext4 on USERDATA, copies /, fixes fstab, writes the marker
#      /etc/s8-ufs-root that the initramfs requires.
# Only USERDATA is written. Android's apps/data on it are lost.
set -eu

LABEL=debian-ufs
MNT=/mnt/ufsroot
die() { echo "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root"

# ---- 1. checks ----
ROOTSRC=$(findmnt -n -o SOURCE /)
[ "$ROOTSRC" = /dev/mmcblk0p2 ] || die "root is $ROOTSRC, expected /dev/mmcblk0p2 (boot from SD first)"

PART=
for u in /sys/class/block/sd*/uevent; do
	[ -e "$u" ] || continue
	if grep -qx "PARTNAME=USERDATA" "$u"; then
		[ -z "$PART" ] || die "more than one USERDATA partition"
		d=${u%/uevent}; PART=${d##*/}
	fi
done
[ -n "$PART" ] || die "no UFS partition named USERDATA (is the UFS driver up?)"
DEV=/dev/$PART
DISK=/dev/$(basename "$(readlink -f /sys/class/block/$PART/..)")
SIZE_GB=$(( $(cat /sys/class/block/$PART/size) * 512 / 1000000000 ))
[ "$SIZE_GB" -ge 40 ] || die "$DEV is only $SIZE_GB GB, expected ~58 GB"
if grep -q "^$DEV " /proc/mounts; then die "$DEV is mounted"; fi
[ ! -e /etc/s8-ufs-root ] || die "/etc/s8-ufs-root exists: this root already is the UFS copy?"
[ -f /root/60-ufs-readonly.rules ] || die "copy 60-ufs-readonly.rules to /root/ first"
command -v mkfs.ext4 >/dev/null || die "mkfs.ext4 missing (apt install e2fsprogs)"

echo "Root now:   $ROOTSRC"
echo "Target:     $DEV (GPT USERDATA, $SIZE_GB GB) on $DISK"
echo "Used on /:  $(df -h --output=used / | tail -n1 | tr -d ' ')"

# ---- 2. backup of the small partitions to the SD card's FAT partition ----
BK=
for m in /mnt/sdlogs /sd; do
	if findmnt -n "$m" >/dev/null 2>&1; then BK=$m/s8-ufs-backup; break; fi
done
if [ -z "$BK" ]; then
	mkdir -p /mnt/sdlogs
	mount /dev/mmcblk0p1 /mnt/sdlogs || die "cannot mount SD p1 for the backup"
	BK=/mnt/sdlogs/s8-ufs-backup
fi
mkdir -p "$BK"
echo "Backing up small UFS partitions to $BK ..."
for b in /sys/class/block/sd*; do
	n=${b##*/}
	[ "$n" = "$PART" ] && continue
	sz=$(( $(cat $b/size) * 512 ))
	[ "$sz" -le $((64 * 1024 * 1024)) ] || continue     # skip SYSTEM, CACHE, HIDDEN, USERDATA, sda
	name=$(sed -n 's/^PARTNAME=//p' $b/uevent)
	out="$BK/${n}${name:+-$name}.img"
	[ -s "$out" ] || dd if=/dev/$n of="$out" bs=1M status=none
	echo "  $n ${name:-(whole LU)} $((sz / 1024)) KiB"
done
(cd "$BK" && sha256sum *.img > SHA256SUMS)
sync
echo "Backup done. Copy it to the PC too:  scp -r root@172.16.42.1:$BK ."

# ---- 3. confirmation ----
echo
echo "About to ERASE $DEV (USERDATA, $SIZE_GB GB): Android's apps and data are lost."
echo "Nothing else on UFS is written. Type exactly: ERASE USERDATA"
read -r answer
[ "$answer" = "ERASE USERDATA" ] || die "not confirmed, nothing written"

# ---- 4. udev rule, make only USERDATA (and the whole-LU node) writable ----
install -m 644 /root/60-ufs-readonly.rules /etc/udev/rules.d/60-ufs-readonly.rules
udevadm control --reload
blockdev --setrw "$DISK" "$DEV"
[ "$(blockdev --getro "$DEV")" = 0 ] || die "$DEV is still read-only"

# ---- 5. filesystem and copy ----
mkfs.ext4 -F -L "$LABEL" -E nodiscard "$DEV"
mkdir -p "$MNT"
mount "$DEV" "$MNT"
echo "Copying / to $DEV (a few minutes) ..."
cp -ax / "$MNT"/
# fstab: root by label; keep the SD FAT partition (nofail) for logs/backup
sed -i "s|^/dev/mmcblk0p2[[:space:]]\+/[[:space:]]|LABEL=$LABEL\t/\t|" "$MNT/etc/fstab"
grep -q "^LABEL=$LABEL" "$MNT/etc/fstab" || die "fstab root entry not rewritten, check $MNT/etc/fstab"
echo "installed $(date -Is) from $ROOTSRC" > "$MNT/etc/s8-ufs-root"
sync
umount "$MNT"
echo
echo "Done. Flash the boot image with the UFS-first initramfs and reboot."
echo "Check afterwards: findmnt /   (should show $DEV)."
echo "Force the SD root with s8.root=sd on the kernel command line."
