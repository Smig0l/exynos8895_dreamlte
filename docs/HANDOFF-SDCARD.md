# Handoff: microSD card on Galaxy S8 (SM-G950F) mainline → Debian rootfs

**Status: DONE (2026-12-06).** The microSD slot works on mainline 7.4-rc5, and
Debian trixie boots from `/dev/mmcblk0p2` with 0 failed units. Login works on
USB serial (`ttyGS0`) and ssh at 172.16.42.1.

Read HANDOFF-USB.md for project layout, build and repack flow, and rules.
The follow-up work is in HANDOFF-UFS.md (internal storage) and
HANDOFF-WIFI.md (BCM4361).

## Rules (same as before)

- Kernel and uniLoader edits live **only** as `patches/*.patch` (kernel) and
  `patches/uniloader/*.patch`. `linux/` and `uniLoader/` stay clean.
  `scripts/build-all.sh` applies the patches, builds, and unapplies them.
- No Signed-off-by from the AI. Add `Assisted-by:` tags.
- The vendor 4.4 tree in `vendor-kernel/` is only a register and sequence
  reference.

## What fixed it

**Root cause: the card had no power.** Card VDD (vmmc, 2.8 V) on dreamlte is
a GPIO-switched supply enabled by **gpb1-1** (`TFLASH_EN` in the vendor DT).
gpb1 is in `pinctrl_peric0`: GPB1CON 0x104d0080, GPB1DAT 0x104d0084. Mainline
never drove the pin, so the controller probed and card detect worked, but the
card never answered CMD0.

We confirmed this live, before any rebuild, by driving the pin by hand and
rebinding dw_mmc. The card enumerated right away:
```sh
c=$(devmem 0x104d0080 32); devmem 0x104d0080 32 $(( (c & ~0xf0) | 0x10 ))
d=$(devmem 0x104d0084 8);  devmem 0x104d0084 8  $(( d | 0x02 ))
echo 11500000.mmc > /sys/bus/platform/drivers/dwmmc_exynos/unbind
echo 11500000.mmc > /sys/bus/platform/drivers/dwmmc_exynos/bind
```

**Fix: `patches/0004-arm64-dts-exynos8895-dreamlte-sd-power.patch`.**
- `vmmc_sd`: a `regulator-fixed` on gpb1-1 (active high, 10 ms startup
  delay), with pinctrl `sd2_pwr_en` in `&pinctrl_peric0`. `&mmc` uses it as
  `vmmc-supply`.
- `sd-uhs-sdr50` and `sd-uhs-sdr104` are removed, and `no-1-8-v` +
  `cap-sd-highspeed` are added. The reason: the I/O pad supply (vqmmc) is
  S2MPS17 **LDO2**, and Linux has no driver for it, so it can't switch the
  pads to 1.8 V. With UHS left on, the card did come up at SDR104 but gave
  `Data timeout, state 3` during tuning.

Result on hardware:
```
mmc_host mmc0: Bus speed = 41640625Hz (req 50000000Hz, actual 41640625HZ div = 0)
mmc0: new high speed SDHC card at address 0001
mmcblk0: mmc0:0001 EB1QT 29.8 GiB
```
LDO2 is evidently left on by S-Boot. The planned uniLoader LDO2 change
(reg `0x3E`, 3.3 V = 0xFC) was **not needed** and was not done.

## Pieces that make up the SD boot

| Piece | Where | Notes |
|---|---|---|
| SD power DT patch | `patches/0004-...-sd-power.patch` | See above |
| initramfs switch_root | `initramfs/init` | Waits 10 s for `mmcblk0p2`, mounts it rw, and needs `/sbin/init`. Before `switch_root` it kills the ttyGS0 shell loop, udhcpd and telnetd, and moves `/dev`, `/sys`, `/proc` into the new root. The USB gadget stays bound in configfs. |
| Rootfs builder | `scripts/build-rootfs.sh` | `sudo sh scripts/build-rootfs.sh` → `out/debian-rootfs.tar` (mmdebstrap trixie arm64 minbase, about 4 min). Needs `mmdebstrap qemu-user-static binfmt-support` on the PC (installed in WSL). |
| Boot image | `repack/new-boot-sd.img` | Known-good image for SD boot. A copy is also on card p1. |

Rootfs settings (from `build-rootfs.sh`):
- hostname `dreamlte`, root password `s8debian` (`ROOTPW=` to override; the
  user should change it).
- `serial-getty@ttyGS0` enabled.
- systemd-networkd `50-usb0.network`: `172.16.42.1/24` with a DHCP server that
  gives the PC `.2` (no DNS, no router).
- ssh with `PermitRootLogin yes`, which is acceptable only because the link
  is point-to-point USB. Host keys are generated on the first boot (drop-in
  `ssh.service.d/hostkeys.conf`).
- fstab: `mmcblk0p2` `/` ext4 noatime, and `mmcblk0p1` `/mnt/sdlogs` vfat with
  nofail.
- Later additions for WiFi (`iw`, `wpasupplicant`, `pciutils`,
  `wireless-regdb`, resolved/timesyncd, `brcmfmac-bind.service`) are covered
  in HANDOFF-WIFI.md.

## Card layout (the user's 29.8 GiB card, EB1QT)

The card was a FAT32 "superfloppy" (filesystem on the whole disk, empty MBR),
which is why mainline listed no partitions. The user chose to erase it, and
it was repartitioned from WSL with a USB card reader (usbipd):

| Part | Size | FS / label | Content |
|---|---|---|---|
| p1 | 1 GiB | FAT32 `SD` | `new-boot-usb.img`, `new-boot-sd.img`. The initramfs fallback writes `s8-logs/` here. |
| p2 | 28.8 GiB | ext4 `debian` | Debian rootfs |

### Re-creating or updating the card from the PC

Card reader in WSL: `usbipd attach --wsl --busid <BUSID>` in admin
PowerShell. **Always confirm the device with the user before writing.**
Check `lsblk -o NAME,SIZE,TRAN,MODEL,LABEL`: it should be about 29.8 G, `usb`,
"Generic Mass-Storage". The WSL virtual disks are sda to sdd.
```sh
D=/dev/sdX   # confirmed with the user
sudo wipefs -a $D
printf 'label: dos\n,1GiB,c\n,,83\n' | sudo sfdisk $D
sudo mkfs.vfat -F 32 -n SD ${D}1 && sudo mkfs.ext4 -L debian ${D}2
sudo mount ${D}2 /mnt && sudo tar --numeric-owner -xpf out/debian-rootfs.tar -C /mnt && sudo umount /mnt
```
To update only the rootfs, skip the partitioning and run `mkfs.ext4` on
`${D}2` alone. Or update in place on the phone with apt once it has network.

## Known limits / possible follow-ups

- **Speed:** high-speed mode only. The bus runs at 41.6 MHz instead of the
  requested 50 MHz (div 0, so it is the controller's input clock; not
  investigated), so expect roughly 20 MB/s. UHS (SDR50/SDR104) needs vqmmc switching
  between 3.3 and 1.8 V, which needs an S2MPS17 regulator driver (Speedy
  bus, mainline has none). An interim option is fixing LDO2 in uniLoader,
  but a fixed voltage can't do the 3.3 V → 1.8 V switch UHS needs, so a
  real driver is the only route.
- **No RTC:** the clock starts at systemd's built-in epoch until
  timesyncd has network.
- **Harmless log noise:** BPF LSM not enabled, no `modules.devname` (no
  modules), and `exynos-clkout` probe -22 (pre-existing).
- **Card detect:** `cd-gpios = <&gpa1 5 GPIO_ACTIVE_LOW>` works for this
  board. The vendor sets `card-detect-invert` only on rev 08 boards
  (`*_eur_open_08.dts`). If another unit sees the card inverted, check there.
- **Hot-removing the card while running from it** will crash userspace.
  That's expected.

## Device notes

SM-G950F, unlocked, TWRP. Flash with TWRP: Install → Image → Boot. Keep
`new-boot-usb.img` (initramfs shell only) and `new-boot-sd.img` (Debian from
SD) as known-good. Both are on card p1, so TWRP can flash them without a PC.
Recovery: Vol Up + Bixby + Power. Force restart: Vol Down + Power for about
10 s.
