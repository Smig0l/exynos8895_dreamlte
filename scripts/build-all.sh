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
		git apply "$p" && echo "applied $(basename $p) to $(basename $1)"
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
