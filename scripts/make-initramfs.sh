#!/bin/sh
# Pack busybox + initramfs/init into out/ramdisk.cpio.gz
# Needs a built busybox/busybox and busybox/busybox.links (make busybox.links).
set -e
command -v cpio >/dev/null || { echo "cpio missing (apt install cpio)"; exit 1; }
P=$(cd "$(dirname "$0")/.." && pwd)
R=$(mktemp -d)
mkdir -p $R/bin $R/sbin $R/proc $R/sys $R/dev $R/newroot $R/tmp
cp $P/busybox/busybox $R/bin/busybox
# Host cannot run the arm64 binary, so create the applet links from the build's list.
for a in $(sed 's#.*/##' $P/busybox/busybox.links); do ln -sf busybox $R/bin/$a; done
install -m 755 $P/initramfs/init $R/init
# USB serial (CDC ACM, /dev/ttyGS0) is optional: USB_SERIAL=1 to include it.
mkdir -p $R/etc
echo "USB_SERIAL=${USB_SERIAL:-0}" > $R/etc/s8-usb.conf
echo "initramfs: USB_SERIAL=${USB_SERIAL:-0}"
mkdir -p $P/out
(cd $R && find . | cpio -o -H newc --owner=0:0 2>/dev/null | gzip -9) > $P/out/ramdisk.cpio.gz
rm -rf $R
ls -la $P/out/ramdisk.cpio.gz
