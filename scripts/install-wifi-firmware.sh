#!/bin/sh
# Install the BCM4361 WLAN firmware (copied from the phone's own Android
# system partition) under the names brcmfmac looks for.
#
# Usage: install-wifi-firmware.sh <src-dir> <cid> <rootfs-dir>
#   src-dir     the pulled /system/vendor/etc/wifi folder
#               (e.g. firmware/wifi/wifi)
#   cid         contents of /data/vendor/conn/.cid.info
#               (e.g. semco_sem_r02j_e32_b0), or "-" with NVRAM set
#   rootfs-dir  root of the Debian tree to install into (a mounted SD p2,
#               or a scratch dir to tar over ssh)
#
# Unknown cid (e.g. blobs from the official firmware, Android data gone):
#   NVRAM=nvram.txt_r02j_b0 install-wifi-firmware.sh <src-dir> - <rootfs-dir>
# picks that nvram and bcmdhd_sta.bin_<chiprev> from its suffix.
#
# The blobs are proprietary: never commit or publish them.
set -e
[ $# -eq 3 ] || { sed -n '2,19p' "$0"; exit 1; }
SRC=$1 CID=$2 DST=$3

# cid: <vendor>_..._r<board>_e<xx>_<chiprev>, e.g. semco_sem_r02j_e32_b0.
# The vendor bcmdhd naming table maps it to nvram.txt[_murata]_r<board>_<chiprev>
# and bcmdhd_sta.bin_<chiprev>.
BOARD=$(echo "$CID" | tr '_' '\n' | grep -E '^r[0-9a-z]{3}$' | head -1)
CHIPREV=$(echo "$CID" | tr '_' '\n' | tail -1)
case $CID in *murata*) PFX=murata_ ;; *) PFX= ;; esac

if [ -n "$NVRAM" ]; then
	CHIPREV=${NVRAM##*_}
	NV=$SRC/$NVRAM
else
	NV=$SRC/nvram.txt_$PFX${BOARD}_$CHIPREV
fi
FW=$SRC/bcmdhd_sta.bin_$CHIPREV
CLM=$SRC/bcmdhd_clm.blob
[ -f "$FW" ] || { echo "missing $FW"; exit 1; }
[ -f "$NV" ] || { echo "missing $NV (cid $CID); pick the nvram by hand"; exit 1; }

D=$DST/lib/firmware/brcm
install -d -m 755 "$D"
install -m 644 "$FW" "$D/brcmfmac4361-pcie.bin"
install -m 644 "$NV" "$D/brcmfmac4361-pcie.samsung,dreamlte.txt"
ln -sf brcmfmac4361-pcie.samsung,dreamlte.txt "$D/brcmfmac4361-pcie.txt"
[ -f "$CLM" ] && install -m 644 "$CLM" "$D/brcmfmac4361-pcie.clm_blob"
echo "installed $(basename "$FW") + $(basename "$NV") into $D"
