#!/bin/sh
# Build a Debian trixie arm64 rootfs tarball for the Galaxy S8 (SD card p2).
# Needs: mmdebstrap, qemu-user-static, binfmt-support (run with sudo).
# Output: out/debian-rootfs.tar (extract with tar --numeric-owner -xpf).
set -e
P=$(cd "$(dirname "$0")/.." && pwd)
OUT=$P/out/debian-rootfs.tar
ROOTPW=${ROOTPW:-s8debian}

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
	trixie "$OUT" http://deb.debian.org/debian

ls -la "$OUT"
