# Handoff: Galaxy S8 (dreamlte) mainline — USB gadget bring-up

Start a new Claude Code session in the project root and ask it to continue
from "Remaining work" below. Read this whole file first.

## Goal of this thread

Get a shell on the phone over USB, from the Windows PC, using a composite
gadget: **CDC ACM** (serial; Windows shows a COM port, open with PuTTY) plus
**CDC NCM** (network; telnet/ssh, file and log copy). No adb.

## Where the project stands (2026-12-06)

- Mainline 7.4.0-rc5 boots on the phone through uniLoader, repacked into the
  user's own `boot.img` with magiskboot. Screen (simpledrm), touchscreen
  (s6sy761), gpio-keys, 8 CPUs and 4 GB RAM all work. The initramfs runs.
- SD card: `dwmmc_exynos 11500000.mmc` probes, card-detect reports a card,
  but there is no answer at 400/300/200/100 kHz, so no `mmcblk0`. Not
  investigated further (either CD polarity, or the card's main supply is off).
  The user said to ignore the SD card for now.
- No logs survive a reboot: TWRP runs the vendor kernel, which doesn't read
  mainline's ramoops at 0x92000000. Logs only come from screen photos until
  USB works.
- Build host: Debian 13 on WSL2, 8 cores. Full kernel build takes about 6 min.

## Workspace layout

```
linux/          torvalds/linux, kept as CLEAN upstream (git checkout -- . to reset)
uniLoader/      ivoszbg/uniLoader 667b769 (also keep clean)
busybox/        1_36_stable, static arm64 build (scripts/build-busybox.sh)
vendor-kernel/  8890q/android_kernel_samsung_universal8895, lineage-20.0 (reference only)
patches/        our kernel patches (*.patch), applied only during the build
scripts/        config-dreamlte.sh, build-all.sh, make-initramfs.sh, build-busybox.sh
initramfs/init  init script
repack/         user's stock boot.img + built images (git-ignored, never committed)
out/            uniLoader, ramdisk.cpio.gz, new-boot.img, tools/magiskboot
```

`scripts/build-all.sh` applies `patches/*.patch` to `linux/`, builds, then
reverse-applies them (trap on EXIT). It refuses to run if `linux/` has local
changes. **Rule from the user: kernel changes live only in `patches/`, never
left in the `linux/` tree.** Do the same for uniLoader (see below).

Repack after a build (the user's boot.img header has to be kept):
```
sh scripts/repack.sh repack/boot.img            # → out/new-boot.img
```
The script fetches magiskboot (Magisk v21.4, sha256-checked) on first use and
checks the result: `KERNEL_FMT [raw]`, `EXTRA_SZ [468992]` kept, and
`cat kernel kernel_dtb` equals `out/uniLoader` (magiskboot splits off the
dtb embedded in uniLoader; that's harmless). Flash from TWRP:
Install > Install Image > Boot. Restore: TWRP Restore > Boot backup.

## Done in this thread (compile-tested, NOT hardware-tested)

All three patches apply to clean `linux/`. Built with W=1 in a scratch O= dir
with USB enabled: no warnings, and the dtb contains the nodes.
Patch headers have `Assisted-by: Claude (Anthropic)` and no Signed-off-by
(per linux/Documentation/process/coding-assistants.rst, only the human adds that).

1. `patches/0001-phy-exynos5-usbdrd-add-exynos8895.patch`
   New variant `samsung,exynos8895-usbdrd-phy` in
   `drivers/phy/samsung/phy-exynos5-usbdrd.c`, modelled on the 7870 variant
   (own phy_ops, one UTMI phy instance). `exynos8895_usbdrd_utmi_init()`
   follows vendor CAL `samsung_exynos_cal_usb3phy_enable()` + `tune_dev()`
   for version 0x0111, port 0, non-MUX (USB_MUX_UTMI_ENABLE is not defined in
   the vendor build). Extra reg windows are mapped lazily in
   `exynos8895_usbdrd_map()`: index 1 = port 1 (0x10e10000), index 2 = refclk
   select (0x10e50070; vendor sets bit 24 at +0xc). It logs the version
   register and the final CLKRST/UTMI/LINKSYS/TEST values with dev_info.
2. `patches/0002-usb-dwc3-exynos-add-exynos8895.patch`
   Glue `samsung,exynos8895-dwusb3`, clocks bus_early/ref/susp_clk.
3. `patches/0003-arm64-dts-exynos8895-add-usb.patch`
   dtsi: `usbdrd: usb@10c00000` (child `usbdrd_dwc3: usb@0`, SPI 337,
   dis_u2/u3_susphy quirks, usb2-gadget-lpm-disable) and
   `usbdrd_phy: phy@10e00000`. dreamlte dts: both enabled, dr_mode peripheral,
   maximum-speed high-speed.

## Hardware facts gathered (from vendor-kernel/)

- Vendor DT: `arch/arm64/boot/dts/exynos/exynos8895.dtsi` lines ~3328-3371
  (udc + usbdrd_phy0); board: `exynos8895-dreamlte_common.dtsi` ~1011-1034.
- PHY code: `drivers/phy/phy-exynos-usbdrd.c` (8895 type, tune tables),
  `drivers/phy/phy-samsung-usb3-cal.c` (+ `.h` for register bits).
  Register offsets match mainline EXYNOS5_DRD_* (LINKSYSTEM 0x04 … LINKPORT
  0x44, PHYSELECTION 0x6c). **If register 0x0 is non-zero (version reg), every
  register is at +4.** Unknown on real hardware; the driver detects and logs it.
- refsel = CLKCORE (2), refclk = DIFF_26MHZ (0x82): FSEL field (bits 10:5) = 2,
  MPLL multiplier 0x60, SSC_REFCLKSEL written as 0x108 by vendor, which
  overflows into bit 31 (EN_UTMISUSPEND). The patch reproduces that on purpose.
- Device-mode HS tune: TXVREF 0xc, TXRISE 1, TXRES 3, PREEMP 3, HSXV 3,
  FSLS 3, SQRX 4, OTG 3, COMPDIS 2. SS: PHYPARAM1 swing 0x7f / deemph 0x16,
  PHYPARAM2 vboost 6 / los_bias 5, PHYPCSVAL 0x104.
- Skipped: `samsung_exynos_cal_usb3phy_late_enable()` CR-port writes
  (0x1010=0x80, 0x1002=0, 0x15=0xA409, 0x12=6<<13). SuperSpeed only; mainline
  has crport helpers if needed later.
- PMU isolation: PMU 0x704 bit 0 (EXYNOS5_USBDRD_PHY_CONTROL), same as mainline.
- Type-C orientation GPIO is gpi1-7 (`phy,gpio_phy_port`). USB 2.0 always uses port 0.
- **PHY supplies:** vendor usb_notifier enables `vdd_ldo6` (HS) and `vdd_ldo10`
  (SS) of the **S2MPS17** PMIC only while a cable is attached. Registers:
  L6CTRL 0x42 (range MIN3 1.8 V, step 25 mV), L10CTRL 0x47 (MIN2 0.4 V,
  step 12.5 mV); enable bits 0xC0 (bits 7:6); voltage bits 5:0. The vendor
  kernel never sets their voltage, so keep whatever S-Boot left.
- Clocks: `drivers/clk/samsung/clk-exynos8895.c` CMU_FSYS0 has the USB gates.
  Bus gates on the USB path (LHM_AXI_D_USBTV, US_D_FSYS0_USB,
  AXI2AHB_USB_FSYS0) are **not** CLK_IGNORE_UNUSED, so `clk_disable_unused`
  may cut the bus. Use `clk_ignore_unused` on the cmdline for the first test.

## Status update (2026-12-06, second session)

Steps 1-4 below are DONE (compile-tested, image built, NOT hardware-tested):
- `patches/uniloader/0001-dreamlte-enable-usb-phy-ldos.patch`: reads L6CTRL/
  L10CTRL, sets enable bits 0xC0 keeping S-Boot's voltage (falls back to
  3.3 V / 0.85 V if the vsel is outside the vendor DT range: LDO6 1.7-3.35 V,
  LDO10 0.70-0.95 V), stores `<before after>` as u32 pairs in
  `/chosen/uniloader,s2mps17-l6ctrl` / `-l10ctrl` via a weak
  `board_patch_dtb()` hook in `drivers/ramdisk-handler.c`.
- `build-all.sh` applies/unapplies `patches/uniloader/*.patch` in `uniLoader/`.
- Config: gadget-only (CONFIG_USB off, no host stack), DWC3 gadget, configfs
  ACM/NCM/ECM/RNDIS, DEVMEM, cmdline + `clk_ignore_unused pd_ignore_unused`,
  extra trims (IPVS, 9P, IPMI, FPGA, VFIO, squashfs, GNSS, EDAC, netfilter...).
- initramfs/init: gadget g1 set up before the SD wait; ttyGS0 shell loop,
  usb0 172.16.42.1, udhcpd (PC gets .2), telnetd; screen report with console
  loglevel lowered to 1 (`dmesg -n 1`); PHY devmem dump only if the PHY
  driver bound; the idle loop prints UDC state changes.
- `repack/new-boot-usb.img` built and verified (raw kernel, EXTRA_SZ kept,
  kernel+kernel_dtb == out/uniLoader).

Next: user flashes it and reports (photo of the USB report).

## Remaining work (in order)

1. **uniLoader: enable LDO6 + LDO10.** In `uniLoader/board/samsung/board-dreamlte.c`
   (`s2mps17_setup`, slave 1, `speedy_read`/`speedy_write` exist):
   read-modify-write regs 0x42 and 0x47, OR 0xC0, keep bits 5:0. Record the
   before/after values for Linux, e.g. as `/chosen` properties
   (`uniloader,s2mps17-l6ctrl` …). uniLoader patches the dtb in
   `drivers/ramdisk-handler.c` (`ramdisk_handler_patch_dtb`); add a weak board
   hook called from there. Keep this as `patches/uniloader/*.patch` and teach
   `build-all.sh` to apply/unapply it in `uniLoader/` the same way.
2. **Kernel config** (`scripts/config-dreamlte.sh`, currently USB_SUPPORT and
   NETDEVICES are disabled by the trim section): enable USB_SUPPORT, USB,
   USB_GADGET, USB_DWC3, USB_DWC3_GADGET, USB_DWC3_EXYNOS, PHY_EXYNOS5_USBDRD,
   NETDEVICES, USB_CONFIGFS, USB_CONFIGFS_ACM, USB_CONFIGFS_NCM (+ ECM for
   Linux hosts), CONFIGFS_FS. Optionally USB_CONFIGFS_RNDIS if NCM fails on
   Windows (check it still exists in 7.4). Set CMDLINE to add
   `clk_ignore_unused pd_ignore_unused`. Also trim more of what's still built:
   IPVS, 9P, IPMI, FPGA, VFIO, squashfs, GNSS, EDAC (seen in boot log).
   Rebuild config with `rm linux/out/.config` before build-all, or apply with
   scripts/config + olddefconfig.
3. **initramfs/init:** mount configfs; create gadget g1 (VID 0x1d6b PID 0x0104,
   bDeviceClass 0xEF/2/1 for IAD, strings), functions acm.usb0 + ncm.usb0, one
   config, bind first entry of /sys/class/udc. Then: a shell on /dev/ttyGS0
   in a respawn loop (`setsid sh -c 'exec sh </dev/ttyGS0 >/dev/ttyGS0 2>&1'`),
   `ip addr add 172.16.42.1/24 dev usb0`, busybox `udhcpd` handing out
   172.16.42.2, and `telnetd -l /bin/sh`. Print on screen: the UDC name,
   dmesg lines for dwc3/phy/usb, the uniLoader LDO values from
   /proc/device-tree/chosen, and a `devmem` dump of PHY regs (0x10e00000..0x70)
   so a photo shows the PHY state even if enumeration fails.
4. Build, repack (`new-boot-usb.img`), verify the repacked image as described
   above, and hand it to the user with flashing steps.
5. Windows side: Device Manager should show a COM port (usbser) and a network
   adapter (UsbNcm). PuTTY serial at that COM port; or `telnet 172.16.42.1`.
   WSL2 can't see the USB device without usbipd, so use Windows tools.

## If it fails, what to look at (from a screen photo)

- No `USBCON version` line: PHY didn't probe (deferred? check clocks/pmu).
- dwc3 "core soft reset failed" or a hang: PHY clock or LDO6/LDO10 off, or
  the bus clocks off (`clk_ignore_unused` must be on the cmdline).
- UDC bound but Windows sees nothing or "device descriptor failed": PHY
  tuning, VBUS force bits, or the +4 register shift guessed wrong.

## Device notes

Samsung SM-G950F, Exynos 8895, unlocked, TWRP, LineageOS + Magisk. S-Boot can't
be replaced. Recovery combo: Vol Up + Bixby + Power. Force restart: Vol Down +
Power ~10 s. Approach: new code against mainline frameworks, vendor 4.4 source
only as a register/sequence reference.

## First hardware test (2026-12-06): USB WORKS

new-boot-usb.img enumerated first try (tested via usbipd into WSL2):
cdc_acm -> /dev/ttyACM0 (shell works with picocom), cdc_ncm -> enx025338000002.
- PHY: `USBCON version 0x00010000, registers shifted` (the +4 case is real).
- L6CTRL 0x74 -> 0xf4: was mode 01 (on only in standby), vsel 52 = 3.10 V.
- L10CTRL 0x4c -> 0xe4: S-Boot left vsel 12 = 0.55 V (below the vendor
  range 0.70-0.95 V), so the fallback set 0.85 V. Vendor driver confirms
  LDO10 = MIN2 0.4 V / 12.5 mV, LDO6 = MIN3 1.8 V / 25 mV.
- dwc3 vdd33/vdd10 use dummy regulators (harmless).

## USB serial is now optional (2026-12-06)

Wi-Fi works (see HANDOFF-WIFI.md), so the CDC ACM function is **off by
default**. The gadget always has CDC NCM (usb0, phone 172.16.42.1, PC gets
172.16.42.2; telnet in the initramfs, ssh in Debian).

Turn the serial (/dev/ttyGS0, Windows COM port, `/dev/ttyACM0` in WSL) back on:
- build time: `USB_SERIAL=1 sh scripts/build-all.sh`. make-initramfs.sh
  writes `USB_SERIAL=0|1` to `/etc/s8-usb.conf` in the ramdisk; init sources it.
- or kernel cmdline `s8.usbserial=1` (overrides the file). The cmdline comes
  from CONFIG_CMDLINE in scripts/config-dreamlte.sh, so that needs a config
  rebuild (`rm linux/out/.config`).

With serial off, init doesn't create functions/acm.usb0 or start the ttyGS0
shell loop (configuration string "NCM"). The device class stays 0xEF/2/1;
f_ncm has its own IAD.

Debian side: `scripts/build-rootfs.sh` no longer enables
`serial-getty@ttyGS0` statically (it would wait ~90 s for a missing device).
A udev rule `/etc/udev/rules.d/90-ttyGS0-getty.rules` starts the getty only
when ttyGS0 appears. On a rootfs that was already built, do the same by hand:
```
systemctl disable serial-getty@ttyGS0.service
echo 'SUBSYSTEM=="tty", KERNEL=="ttyGS0", TAG+="systemd", ENV{SYSTEMD_WANTS}+="serial-getty@ttyGS0.service"' \
  > /etc/udev/rules.d/90-ttyGS0-getty.rules
```

Image: `repack/new-boot-wifi-noserial.img` (sha256 cd05ed3d51fcd4ed…), same
kernel/patches as new-boot-wifi.img, ramdisk with USB_SERIAL=0. Verified as
usual (raw kernel, EXTRA_SZ 468992, kernel+kernel_dtb == out/uniLoader).
Not hardware-tested yet.
