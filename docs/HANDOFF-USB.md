# USB gadget: PHY, dwc3, PHY supplies, NCM/ACM

**Status: works since 2026-12-06** (patches 0001–0003,
`patches/uniloader/0001-dreamlte-enable-usb-phy-ldos.patch`). The phone is
a USB gadget with CDC NCM (always on) and optional CDC ACM serial. Host
mode, OTG and the Type-C role switching came later: HANDOFF-USBC.md.
Workspace layout, build and repack flow are in the README.

## Patches

1. `0001-phy-exynos5-usbdrd-add-exynos8895.patch`: variant
   `samsung,exynos8895-usbdrd-phy` in `drivers/phy/samsung/phy-exynos5-usbdrd.c`,
   modelled on the 7870 variant (own phy_ops, one UTMI phy instance).
   `exynos8895_usbdrd_utmi_init()` follows vendor CAL
   `samsung_exynos_cal_usb3phy_enable()` + `tune_dev()` for version 0x0111,
   port 0, non-MUX (USB_MUX_UTMI_ENABLE is not defined in the vendor build).
   Extra reg windows are mapped lazily in `exynos8895_usbdrd_map()`:
   index 1 = port 1 (0x10e10000), index 2 = refclk select (0x10e50070;
   vendor sets bit 24 at +0xc). It logs the version register and the final
   CLKRST/UTMI/LINKSYS/TEST values.
2. `0002-usb-dwc3-exynos-add-exynos8895.patch`: glue
   `samsung,exynos8895-dwusb3`, clocks bus_early/ref/susp_clk.
3. `0003-arm64-dts-exynos8895-add-usb.patch`: dtsi `usbdrd: usb@10c00000`
   (child `usbdrd_dwc3: usb@0`, SPI 337, dis_u2/u3_susphy quirks,
   usb2-gadget-lpm-disable) and `usbdrd_phy: phy@10e00000`. dreamlte: both
   enabled (now dual role, see HANDOFF-USBC.md).
4. uniLoader `0001-dreamlte-enable-usb-phy-ldos.patch`: in
   `board/samsung/board-dreamlte.c` (`s2mps17_setup`, Speedy slave 1)
   read-modify-write L6CTRL/L10CTRL, set enable bits 0xC0 keeping S-Boot's
   voltage, falling back to 3.3 V / 0.85 V if the vsel is outside the vendor
   DT range (LDO6 1.7–3.35 V, LDO10 0.70–0.95 V). Stores `<before after>` as
   u32 pairs in `/chosen/uniloader,s2mps17-l6ctrl` / `-l10ctrl` via a weak
   `board_patch_dtb()` hook in `drivers/ramdisk-handler.c`.
   `build-all.sh` applies/unapplies `patches/uniloader/*.patch` in
   `uniLoader/`.

## Hardware facts (from vendor-kernel/)

- Vendor DT: `arch/arm64/boot/dts/exynos/exynos8895.dtsi` lines ~3328-3371
  (udc + usbdrd_phy0); board: `exynos8895-dreamlte_common.dtsi` ~1011-1034.
- PHY code: `drivers/phy/phy-exynos-usbdrd.c` (8895 type, tune tables),
  `drivers/phy/phy-samsung-usb3-cal.c` (+ `.h` for register bits).
  Register offsets match mainline EXYNOS5_DRD_* (LINKSYSTEM 0x04 … LINKPORT
  0x44, PHYSELECTION 0x6c), **but on this IP every register is at +4**:
  register 0x0 is a version register. Confirmed on hardware:
  `USBCON version 0x00010000, registers shifted`.
- refsel = CLKCORE (2), refclk = DIFF_26MHZ (0x82): FSEL field (bits 10:5) = 2,
  MPLL multiplier 0x60, SSC_REFCLKSEL written as 0x108 by vendor, which
  overflows into bit 31 (EN_UTMISUSPEND). The patch reproduces that on purpose.
- Device-mode HS tune: TXVREF 0xc, TXRISE 1, TXRES 3, PREEMP 3, HSXV 3,
  FSLS 3, SQRX 4, OTG 3, COMPDIS 2. SS: PHYPARAM1 swing 0x7f / deemph 0x16,
  PHYPARAM2 vboost 6 / los_bias 5, PHYPCSVAL 0x104. (Host-mode values:
  HANDOFF-USBC.md.)
- Skipped: `samsung_exynos_cal_usb3phy_late_enable()` CR-port writes
  (0x1010=0x80, 0x1002=0, 0x15=0xA409, 0x12=6<<13). SuperSpeed only; mainline
  has crport helpers if needed. SuperSpeed host links at 5 Gbit/s in one
  plug orientation without them (HANDOFF-USBC.md).
- PMU isolation: PMU 0x704 bit 0 (EXYNOS5_USBDRD_PHY_CONTROL), same as mainline.
- Type-C orientation GPIO is gpi1-7 (`phy,gpio_phy_port`). USB 2.0 always
  uses port 0.
- **PHY supplies:** vendor usb_notifier enables `vdd_ldo6` (HS) and
  `vdd_ldo10` (SS) of the **S2MPS17** PMIC only while a cable is attached.
  Registers: L6CTRL 0x42 (range MIN3 1.8 V, step 25 mV), L10CTRL 0x47 (MIN2
  0.4 V, step 12.5 mV); enable bits 0xC0 (bits 7:6); voltage bits 5:0. The
  vendor kernel never sets their voltage. Measured at boot:
  - L6CTRL 0x74 → 0xf4: S-Boot left mode 01 (on only in standby), vsel
    52 = 3.10 V.
  - L10CTRL 0x4c → 0xe4: S-Boot left vsel 12 = 0.55 V, below the vendor
    range, so the fallback sets 0.85 V.
- dwc3 vdd33/vdd10 use dummy regulators (harmless).
- Clocks: `drivers/clk/samsung/clk-exynos8895.c` CMU_FSYS0 has the USB gates.
  Bus gates on the USB path (LHM_AXI_D_USBTV, US_D_FSYS0_USB,
  AXI2AHB_USB_FSYS0) are **not** CLK_IGNORE_UNUSED, so `clk_disable_unused`
  may cut the bus: `clk_ignore_unused` stays on the command line.

## Gadget setup (`initramfs/init`)

Gadget `g1` in configfs: VID 0x1d6b PID 0x0104, device class 0xEF/2/1
(IAD), function `ncm.usb0`, and with serial on `acm.usb0`; bound to the
first entry of `/sys/class/udc`. Then `usb0` 172.16.42.1/24, busybox
`udhcpd` handing out 172.16.42.2, and `telnetd -l /bin/sh`. The idle loop
prints UDC state changes. Before `switch_root` init kills the shell loop,
udhcpd and telnetd; the gadget stays bound and Debian's systemd-networkd
takes over `usb0` (DHCP server for the PC).

On the PC: Windows shows a UsbNcm network adapter (and a COM port with
serial on); Linux gets `cdc_ncm` → `enx025338000002` (and `cdc_acm` →
`/dev/ttyACM0`). WSL2 needs usbipd and sets the address by hand (README
"USB network").

### USB serial (optional, off by default)

- Build time: `USB_SERIAL=1 sh scripts/build-all.sh`. `make-initramfs.sh`
  writes `USB_SERIAL=0|1` to `/etc/s8-usb.conf` in the ramdisk; init
  sources it.
- Or kernel cmdline `s8.usbserial=1` (overrides the file). The cmdline comes
  from CONFIG_CMDLINE in `scripts/config-dreamlte.sh`, so that needs a
  config rebuild (`rm linux/out/.config`).

With serial off, init doesn't create `functions/acm.usb0` or start the
ttyGS0 shell loop (configuration string "NCM"). The device class stays
0xEF/2/1; f_ncm has its own IAD. With it on, a shell runs on `/dev/ttyGS0`
in a respawn loop (`setsid sh -c 'exec sh </dev/ttyGS0 >/dev/ttyGS0 2>&1'`).

Debian side: `serial-getty@ttyGS0` is not enabled statically (it would wait
~90 s for a missing device). `/etc/udev/rules.d/90-ttyGS0-getty.rules`
starts it only when ttyGS0 appears. On an old rootfs, by hand:

```sh
systemctl disable serial-getty@ttyGS0.service
echo 'SUBSYSTEM=="tty", KERNEL=="ttyGS0", TAG+="systemd", ENV{SYSTEMD_WANTS}+="serial-getty@ttyGS0.service"' \
  > /etc/udev/rules.d/90-ttyGS0-getty.rules
```

## If USB stops working

- No `USBCON version` line: the PHY didn't probe (deferred? check clocks/PMU).
- dwc3 "core soft reset failed" or a hang: PHY clock or LDO6/LDO10 off, or
  the bus clocks off (`clk_ignore_unused` must be on the cmdline). The LDO
  values uniLoader set are in `/proc/device-tree/chosen/uniloader,*`.
- UDC bound but the PC sees nothing or "device descriptor failed": PHY
  tuning, VBUS force bits, or the +4 register shift.
- No logs survive a reboot (TWRP runs the vendor kernel, which doesn't read
  mainline's ramoops at 0x92000000): use the USB network, netconsole, or the
  initramfs fallback that writes to SD p1 `s8-logs/`.
