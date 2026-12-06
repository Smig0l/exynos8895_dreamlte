#!/bin/sh
# Copy every small UFS partition (EFS, PARAM, ...) and the boot LUs from the
# running phone to the PC, read-only, over the USB network.
#
# Usage (on the PC): sh scripts/backup-ufs-partitions.sh [user@host] [dir]
#   default host: root@172.16.42.1   default dir: repack/ufs-backup-<date>
#
# EFS holds the IMEI and radio calibration: keep the backup private, never
# commit it (repack/ is git-ignored).
set -e
P=$(cd "$(dirname "$0")/.." && pwd)
H=${1:-root@172.16.42.1}
D=${2:-$P/repack/ufs-backup-$(date +%F)}
mkdir -p "$D"

# On the phone: list "<dev> <partname> <bytes>" for every block device of
# at most 64 MiB on the UFS (sd*); SYSTEM, CACHE, USERDATA etc. are larger.
ssh "$H" 'for b in /sys/class/block/sd*; do
	n=${b##*/}; sz=$(( $(cat $b/size) * 512 ))
	[ "$sz" -le $((64 * 1024 * 1024)) ] || continue
	name=$(sed -n "s/^PARTNAME=//p" $b/uevent)
	echo "$n ${name:--} $sz"
done' > "$D/LIST"

while read -r n name sz; do
	if [ "$name" = - ]; then f=$D/$n.img; else f=$D/$n-$name.img; fi
	[ -s "$f" ] || ssh -n "$H" "dd if=/dev/$n bs=1M status=none" > "$f"
	[ "$(stat -c %s "$f")" = "$sz" ] || { echo "size mismatch: $f"; exit 1; }
	echo "  $(basename "$f") $((sz / 1024)) KiB"
done < "$D/LIST"
(cd "$D" && sha256sum *.img > SHA256SUMS)
echo "backup in $D"
