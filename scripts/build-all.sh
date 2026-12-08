#!/bin/sh
# Build kernel + initramfs + uniLoader for the Galaxy S8 into out/
set -e
P=$(cd "$(dirname "$0")/.." && pwd)
export ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-
J=${J:-$(nproc)}

# Patches live in patches/ (kernel) and patches/uniloader/ only: apply them
# for the build, remove them after (also on failure), so linux/ and
# uniLoader/ always stay clean upstream source.
APPLIED=""
unapply() {
	for e in $APPLIED; do
		d=${e%%:*}; p=${e#*:}
		(cd $d && git apply -R "$p" && echo "removed $(basename $p) from $(basename $d)")
	done
}
trap unapply EXIT
apply_dir() { # <tree> <patch dir>
	cd $1
	[ -z "$(git status --porcelain --untracked-files=no)" ] || { echo "$1 has local changes; move them to patches/ first"; exit 1; }
	for p in $2/*.patch; do
		[ -e "$p" ] || continue
		git apply "$p" || exit 1
		echo "applied $(basename $p) to $(basename $1)"
		APPLIED="$1:$p $APPLIED"
	done
}
for d in linux uniLoader busybox; do
	[ -d $P/$d/.git ] || { echo "$d/ missing: run scripts/fetch-sources.sh first"; exit 1; }
done
[ -x $P/busybox/busybox ] || sh $P/scripts/build-busybox.sh
mkdir -p $P/out

apply_dir $P/linux $P/patches
apply_dir $P/uniLoader $P/patches/uniloader

# Test-only kernel patches on top of the series, e.g.
# EXTRA_PATCHES="patches/debug/0042-DEBUG-acpm-debugfs-pmic-rw.patch"
# (paths relative to the project root). Removed again on exit like the rest.
for p in $EXTRA_PATCHES; do
	case $p in /*) ;; *) p=$P/$p ;; esac
	(cd $P/linux && git apply "$p") || exit 1
	echo "applied extra $(basename $p) to linux"
	APPLIED="$P/linux:$p $APPLIED"
done

# ACPM DVFS plugin, built into the kernel (CONFIG_EXTRA_FIRMWARE): the APM
# firmware only scales CPU clocks once Linux loads it (HANDOFF-CPU.md §0.3).
# It ships in Samsung's kernel source as Intel hex.
FW=$P/out/firmware/exynos8895_acpm_dvfs.fw
IHEX=$P/vendor-kernel/firmware/exynos8895_acpm_dvfs.fw.ihex
if [ ! -f $FW ]; then
	[ -f $IHEX ] || { echo "$IHEX missing: run scripts/fetch-sources.sh --with-vendor"; exit 1; }
	mkdir -p $P/out/firmware
	${CROSS_COMPILE}objcopy -I ihex -O binary $IHEX $FW
fi
echo "6b9c7bb8f0eff924d71a151d1562ea31  $FW" | md5sum -c - >/dev/null || { echo "$FW: unexpected checksum"; rm -f $FW; exit 1; }

cd $P/linux
[ -f out/.config ] || sh $P/scripts/config-dreamlte.sh
make O=out -j$J Image dtbs

sh $P/scripts/make-initramfs.sh

cd $P/uniLoader
cp $P/linux/out/arch/arm64/boot/Image blob/Image
cp $P/linux/out/arch/arm64/boot/dts/exynos/exynos8895-dreamlte.dtb blob/dtb
cp $P/out/ramdisk.cpio.gz blob/ramdisk
make ARCH=aarch64 CROSS_COMPILE=aarch64-linux-gnu- dreamlte_defconfig
make ARCH=aarch64 CROSS_COMPILE=aarch64-linux-gnu- -j$J
cp uniLoader $P/out/uniLoader
ls -la $P/out/
