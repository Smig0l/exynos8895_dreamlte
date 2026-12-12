# microSD card and the SD root

**Status: works since 2026-12-06** (patch 0004). The SD card is now the
optional fallback root: Debian normally runs from UFS (HANDOFF-UFS.md).
Card setup commands are in README step 8.

## Root cause: the card had no power

Card VDD (vmmc, 2.8 V) on dreamlte is a GPIO-switched supply enabled by
**gpb1-1** (`TFLASH_EN` in the vendor DT). gpb1 is in `pinctrl_peric0`:
GPB1CON 0x104d0080, GPB1DAT 0x104d0084. Mainline never drove the pin, so
the controller probed and card detect worked, but the card never answered
CMD0 (no answer at 400/300/200/100 kHz, no `mmcblk0`).

Confirmed live before any rebuild by driving the pin by hand and rebinding
dw_mmc; the card enumerated right away:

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
  `cap-sd-highspeed` are added. The I/O pad supply (vqmmc) is S2MPS17
  **LDO2**, and Linux has no driver for it, so it can't switch the pads to
  1.8 V. With UHS left on, the card came up at SDR104 but gave
  `Data timeout, state 3` during tuning.

Result:

```
mmc_host mmc0: Bus speed = 41640625Hz (req 50000000Hz, actual 41640625HZ div = 0)
mmc0: new high speed SDHC card at address 0001
mmcblk0: mmc0:0001 EB1QT 29.8 GiB
```

LDO2 is left on by S-Boot (uniLoader also enables LDO2 now, see README
"Other limits"). The originally planned uniLoader LDO2 voltage change (reg
`0x3E`, 3.3 V = 0xFC) was not needed.

## How the SD root boots

- `initramfs/init` boots the UFS root first. It falls back to SD p2
  (`mmcblk0p2`, waits up to 10 s, needs `/sbin/init`) when USERDATA has no
  Debian with the marker; `s8.root=sd` forces SD. Before `switch_root` it
  kills the ttyGS0 shell loop, udhcpd and telnetd and moves `/dev`, `/sys`,
  `/proc` into the new root. The USB gadget stays bound.
- With no usable root, init stays in busybox and writes logs to the first
  FAT/exFAT partition, folder `s8-logs/boot<N>/`.
- The SD root is `out/debian-rootfs.tar` from `scripts/build-rootfs.sh`
  unpacked as is, with fstab `mmcblk0p2` `/` ext4 noatime and `mmcblk0p1`
  `/mnt/sdlogs` vfat nofail.

Base rootfs settings (`build-rootfs.sh`, shared by the UFS image):
hostname `dreamlte`; root password `s8debian` (`ROOTPW=` to override);
systemd-networkd `50-usb0.network` with `172.16.42.1/24` and a DHCP server
that gives the PC `.2` (no DNS, no router); ssh with `PermitRootLogin yes`
(chosen when USB was the only link; change the root password once Wi-Fi
is set up), host keys generated on the first boot (drop-in
`ssh.service.d/hostkeys.conf`). Wi-Fi pieces: HANDOFF-WIFI.md.

## Card layout

| Part | Size | FS / label | Content |
|---|---|---|---|
| p1 | 1 GiB | FAT32 `SD` | known-good boot images for TWRP to flash without a PC; `s8-logs/` from the initramfs fallback |
| p2 | rest | ext4 `debian` | Debian rootfs |

The user's 29.8 GiB card (EB1QT) came as a FAT32 "superfloppy" (filesystem
on the whole disk, empty MBR), which is why mainline listed no partitions;
it was repartitioned with the commands in README step 8. To update only the
rootfs, run `mkfs.ext4` on p2 alone and unpack the tar again, or use apt on
the phone.

From WSL with a USB card reader: `usbipd attach --wsl --busid <BUSID>` in an
admin PowerShell. **Confirm the device before writing**: in `lsblk -o
NAME,SIZE,TRAN,MODEL,LABEL` it is about 29.8 G, `usb`, "Generic
Mass-Storage"; the WSL virtual disks are sda to sdd.

## Limits

- **Speed:** high speed only. The bus runs at 41.6 MHz instead of the
  requested 50 MHz (div 0, so it is the controller's input clock; not
  investigated): roughly 20 MB/s. UHS (SDR50/SDR104) needs vqmmc switching
  between 3.3 and 1.8 V, which needs an S2MPS17 regulator driver (Speedy
  bus, mainline has none). A fixed LDO2 voltage from uniLoader can't do the
  switch.
- **Card detect:** `cd-gpios = <&gpa1 5 GPIO_ACTIVE_LOW>` works for this
  board. The vendor sets `card-detect-invert` only on rev 08 boards
  (`*_eur_open_08.dts`). If another unit sees the card inverted, check there.
- **Hot-removing the card while running from it** crashes userspace
  (expected). With the UFS root it is safe.
- Harmless log noise: BPF LSM not enabled, no `modules.devname` (no
  modules), `exynos-clkout` probe -22 (pre-existing).
