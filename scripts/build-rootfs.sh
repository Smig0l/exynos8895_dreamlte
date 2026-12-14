#!/bin/sh
# Build a Debian trixie arm64 rootfs tarball for the Galaxy S8 (SD card p2).
# Needs: mmdebstrap, qemu-user-static, binfmt-support (run with sudo).
# Output: out/debian-rootfs.tar (extract with tar --numeric-owner -xpf).
set -e
P=$(cd "$(dirname "$0")/.." && pwd)
OUT=$P/out/debian-rootfs.tar
ROOTPW=${ROOTPW:-s8debian}

# Power key / idle blanking daemon for the panel (static, no runtime deps)
mkdir -p $P/out
aarch64-linux-gnu-gcc -O2 -Wall -static -o $P/out/s8-displayd $P/scripts/rootfs-files/s8-displayd.c
# Notification LED daemon (battery state colours, like Android)
aarch64-linux-gnu-gcc -O2 -Wall -static -o $P/out/s8-ledd $P/scripts/rootfs-files/s8-ledd.c
# LD_PRELOAD for the kiosk's Chromium: LINEAR window buffers, so sway can
# scan them out directly (TESTPLAN-SCANOUT.md). Needs glibc >= 2.38 (trixie 2.41)
aarch64-linux-gnu-gcc -O2 -Wall -shared -fPIC -o $P/out/s8-gbm-linear.so $P/scripts/rootfs-files/s8-gbm-linear.c -ldl

# GPU userspace (HANDOFF-GPU.md §5): the Exynos8895 G71 reports product
# ID 0x60a0, which Mesa <= 25.2 (trixie has 25.0) does not match: take Mesa
# from trixie-backports. mesa-vulkan-drivers = PanVK (experimental on G71).
# libglx-mesa0 too: mesa-utils-bin pulls it in later, and the trixie one
# needs the trixie mesa-libgallium (apt then fails on the version clash).
MESA="libgl1-mesa-dri libegl-mesa0 libglx-mesa0 libgbm1 mesa-vulkan-drivers"

# Desktop (HANDOFF-GPU.md §6): sway on the zero-copy panel KMS driver
# (HANDOFF-DISPLAY.md, patch 0040; simpledrm if it is off), rendered by
# Panfrost. s8-desktop.service is enabled: sway starts on tty1 at boot.
# s8-settings (display/Wi-Fi/network applet) is Python + GTK3.
DESKTOP="sway swaybg foot seatd wvkbd grim wlr-randr fonts-dejavu-core vulkan-tools python3-gi gir1.2-gtk-3.0"

# Installed by hand on the phone during bring-up (2026-12-07): browser,
# GPU tests (HANDOFF-GPU.md) and debugging tools.
EXTRA="chromium wtype curl glmark2-es2-drm mesa-utils-bin vkmark evtest i2c-tools strace htop fastfetch"

mmdebstrap --arch=arm64 --variant=minbase \
	--include=systemd-sysv,udev,dbus,kmod,iproute2,iputils-ping,procps,openssh-server,nano,less,e2fsprogs,dosfstools,parted,ca-certificates,apt-utils,iw,wpasupplicant,pciutils,wireless-regdb,systemd-resolved,systemd-timesyncd \
	--customize-hook='echo dreamlte > "$1/etc/hostname"' \
	--customize-hook='printf "127.0.0.1\tlocalhost\n127.0.1.1\tdreamlte\n" > "$1/etc/hosts"' \
	--customize-hook='printf "/dev/mmcblk0p2\t/\text4\tdefaults,noatime\t0\t1\n/dev/mmcblk0p1\t/mnt/sdlogs\tvfat\tdefaults,nofail,noatime\t0\t2\n" > "$1/etc/fstab"; mkdir -p "$1/mnt/sdlogs"' \
	--customize-hook="echo root:$ROOTPW | chroot \"\$1\" chpasswd" \
	--customize-hook='mkdir -p "$1/etc/systemd/network" && printf "[Match]\nName=usb0\n\n[Network]\nAddress=172.16.42.1/24\nDHCPServer=yes\nConfigureWithoutCarrier=yes\n\n[DHCPServer]\nPoolOffset=2\nPoolSize=1\nEmitDNS=no\nEmitRouter=no\n" > "$1/etc/systemd/network/50-usb0.network"' \
	--customize-hook='chroot "$1" systemctl enable systemd-networkd ssh' \
	--customize-hook='mkdir -p "$1/etc/udev/rules.d" && echo "SUBSYSTEM==\"tty\", KERNEL==\"ttyGS0\", TAG+=\"systemd\", ENV{SYSTEMD_WANTS}+=\"serial-getty@ttyGS0.service\"" > "$1/etc/udev/rules.d/90-ttyGS0-getty.rules"' \
	--customize-hook='mkdir -p "$1/etc/ssh/sshd_config.d" && echo "PermitRootLogin yes" > "$1/etc/ssh/sshd_config.d/10-usb-root.conf"' \
	--customize-hook='rm -f "$1/etc/ssh/ssh_host_"*' \
	--customize-hook='mkdir -p "$1/etc/systemd/system/ssh.service.d" && printf "[Service]\nExecStartPre=\nExecStartPre=/usr/bin/ssh-keygen -A\nExecStartPre=/usr/sbin/sshd -t\n" > "$1/etc/systemd/system/ssh.service.d/hostkeys.conf"' \
	--customize-hook="cp $P/scripts/rootfs-files/60-ufs-readonly.rules \"\$1/etc/udev/rules.d/\"" \
	--customize-hook="cp $P/scripts/rootfs-files/brcmfmac-bind.service \"\$1/etc/systemd/system/\" && chroot \"\$1\" systemctl enable brcmfmac-bind.service" \
	--customize-hook='ln -sf ../run/systemd/resolve/stub-resolv.conf "$1/etc/resolv.conf"' \
	--customize-hook="install -m755 $P/out/s8-displayd \"\$1/usr/local/sbin/\" && cp $P/scripts/rootfs-files/s8-displayd.service \"\$1/etc/systemd/system/\" && chroot \"\$1\" systemctl enable s8-displayd.service" \
	--customize-hook="mkdir -p \"\$1/etc/systemd/logind.conf.d\" && cp $P/scripts/rootfs-files/10-s8-powerkey.conf \"\$1/etc/systemd/logind.conf.d/\"" \
	--customize-hook="install -Dm644 $P/scripts/rootfs-files/10-s8-watchdog.conf \"\$1/etc/systemd/system.conf.d/10-s8-watchdog.conf\" && install -d -m755 \"\$1/var/lib/systemd/pstore\" && chroot \"\$1\" systemctl enable systemd-pstore.service" \
	--customize-hook="install -m755 $P/out/s8-ledd \"\$1/usr/local/sbin/\" && cp $P/scripts/rootfs-files/s8-ledd.service \"\$1/etc/systemd/system/\" && chroot \"\$1\" systemctl enable s8-ledd.service" \
	--customize-hook="cp $P/scripts/rootfs-files/90-s8-charge-limit.rules $P/scripts/rootfs-files/90-s8-thermal.rules \"\$1/etc/udev/rules.d/\"" \
	--customize-hook="cp $P/scripts/rootfs-files/70-usb-ethernet.network \"\$1/etc/systemd/network/\"" \
	--customize-hook="install -m755 $P/scripts/rootfs-files/s8-kiosk $P/scripts/rootfs-files/s8-kiosk-login $P/scripts/rootfs-files/s8-panel-auto $P/scripts/rootfs-files/s8-dock-diag $P/scripts/rootfs-files/s8-sleep-test $P/scripts/rootfs-files/s8-crashlog \"\$1/usr/local/bin/\" && install -Dm755 $P/out/s8-gbm-linear.so \"\$1/usr/local/lib/s8-gbm-linear.so\" && install -d -m700 \"\$1/etc/s8-kiosk\" && printf \"URL=\\\\nEMAIL=\\\\nPASSWORD=\\\\n\" > \"\$1/etc/s8-kiosk/credentials\" && chmod 600 \"\$1/etc/s8-kiosk/credentials\" && install -Dm644 $P/scripts/rootfs-files/s8-kiosk.conf \"\$1/etc/s8/kiosk.conf\"" \
	--customize-hook="cp $P/scripts/rootfs-files/60-wlan.network \"\$1/etc/systemd/network/\" && install -m600 $P/scripts/rootfs-files/wpa_supplicant-wlp1s0.conf \"\$1/etc/wpa_supplicant/\" && chroot \"\$1\" systemctl enable wpa_supplicant@wlp1s0.service" \
	--customize-hook="chroot \"\$1\" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends -t trixie-backports $MESA" \
	--customize-hook="chroot \"\$1\" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $DESKTOP" \
	--customize-hook="chroot \"\$1\" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $EXTRA" \
	--customize-hook="install -m755 $P/scripts/rootfs-files/s8-desktop $P/scripts/rootfs-files/s8-bar $P/scripts/rootfs-files/s8-settings \"\$1/usr/local/bin/\" && install -Dm644 $P/scripts/rootfs-files/s8-sway.conf \"\$1/etc/s8/sway.conf\" && install -Dm644 $P/scripts/rootfs-files/s8-panvk.sh \"\$1/etc/profile.d/s8-panvk.sh\" && cp $P/scripts/rootfs-files/s8-desktop.service \"\$1/etc/systemd/system/\" && chroot \"\$1\" systemctl enable s8-desktop.service" \
	trixie "$OUT" "deb http://deb.debian.org/debian trixie main" \
	"deb http://deb.debian.org/debian trixie-backports main"

ls -la "$OUT"
