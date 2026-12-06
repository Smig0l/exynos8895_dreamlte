# Handoff: built-in WiFi (BCM4361 on PCIe) on Galaxy S8 (SM-G950F) mainline

Read HANDOFF-USB.md (layout, build, repack, rules) and HANDOFF-SDCARD.md
(current boot: Debian trixie on SD p2, shell on ttyGS0 and ssh on
172.16.42.1) first. This file covers only WiFi. Bluetooth is a separate UART
part of the same combo chip and is out of scope.

## Goal

`wlan0` on mainline 7.4-rc5 that can scan and join a WPA2 network from Debian
(wpa_supplicant or iwd). Use mainline **brcmfmac**, not the vendor `bcmdhd`
driver: bcmdhd is about 200k lines of Android-only code.

## Rules (same as before)

- Kernel and uniLoader edits live **only** in `patches/*.patch` and
  `patches/uniloader/*.patch`. `linux/` and `uniLoader/` stay clean.
  `scripts/build-all.sh` applies the patches, builds, then unapplies them.
- No Signed-off-by from the AI. Add `Assisted-by:` tags.
- Use the vendor 4.4 tree in `vendor-kernel/` only as a reference for
  registers and sequences.
- Firmware blobs are Samsung/Broadcom proprietary. Copy them from the user's
  own phone. Never commit them or publish them.

## Hardware facts (vendor tree)

- **Chip:** Broadcom BCM4361 (chipcommon chip ID 0x4361, PCI device IDs
  0x441f dual band, 0x4420 2.4G, 0x4421 5G). Vendor driver
  `vendor-kernel/drivers/net/wireless/bcmdhd4361/` (`CONFIG_BCM4361`,
  `CONFIG_BCMDHD_PCIE`, OOB host wake). BCM4361 is a 4347-family chip, and
  bcmdhd treats 4347/4361 together (`bcmdevs.h`).
- **Bus:** PCIe channel 0, `pcie0@116A0000` in
  `vendor-kernel/arch/arm64/boot/dts/exynos/exynos8895.dtsi` (~line 3657),
  enabled in `exynos8895-dreamlte_common.dtsi:259`:
  - elbi 0x116A0000, PHY 0x116D0000, sysreg FSYS1 + 0x1044 (0x11421044),
    DBI 0x11700000, PHY PCS 0x116C0000, config 0x11BFF000.
  - irq GIC SPI 345. Non-prefetchable MEM 0x11800000 (+0x400000), 1 lane,
    Gen2, `use-msi = "false"` (legacy INTx through the ELBI irq), and
    `use-cache-coherency`. `ip-ver = 0x889500`.
  - PERST# = gpj1-2 (output). CLKREQ# = gpj1-0 (func 2). PCIE_WAKE = gpa3-3.
  - Channel 1 (`pcie1@116B0000`, PERST gpj1-6) is disabled on dreamlte.
- **WLAN_EN** = gpj1-3 (output, the chip's power/reg-on). **HOST_WAKE** =
  gpa0-7 (EINT, pull-down). Mainline already has the `cfg_wlanen` pinctrl
  (gpj1-3) in `exynos8895-pinctrl.dtsi`, plus `bt_en` gpj1-7 and
  `bt_btwake` gpj1-4.
- **Power-on sequence** (`bcmdhd4361/dhd_custom_exynos.c`): drive WLAN_EN high,
  wait `WIFI_TURNON_DELAY`, then `exynos_pcie_pm_resume(0)`, which is
  `exynos_pcie_poweron()` in `vendor-kernel/drivers/pci/host/pci-exynos.c`:
  PHY init, link training, then enumeration. The chip's supplies are VBAT
  and PMIC rails that S-Boot leaves on. Check that while testing.
- Vendor PCIe RC driver: `drivers/pci/host/pci-exynos.c` (2100 lines,
  DesignWare based) and **`pci-exynos8895_cal.c`** (290 lines, PHY/PCS
  register init for this SoC). That's the sequence to port.
- **Firmware** (from the Android build, normally on the vendor or system
  partition): `/etc/wifi/bcmdhd_sta.bin` (STA firmware, path from
  `CONFIG_BCMDHD_FW_PATH`), `/etc/wifi/nvram_net.txt` (board nvram), and
  possibly `bcmdhd_clm.blob`. dreamlte may have per-module variants
  (`SUPPORT_BCM4361_MIXED_MODULES`, `USE_CID_CHECK`), such as
  `nvram_net.txt_<module>` picked by the CID read from OTP. Copy all
  `/vendor/etc/wifi/*` and `/system/etc/wifi/*` files.

## What mainline has

- Kernel config (already done in `scripts/config-dreamlte.sh`): `PCI`,
  `PCI_MSI`, `PCIEPORTBUS`, `PCIE_DW_HOST`, `PCI_EXYNOS`,
  `PHY_EXYNOS_PCIE`, `CFG80211`, `RFKILL`, `BRCMFMAC` + `BRCMFMAC_PCIE`
  + `PROTO_MSGBUF`, and `BINFMT_MISC`. Everything is built in, with no
  modules. Firmware is loaded from the rootfs `/lib/firmware/brcm/` once the
  rootfs is mounted. brcmfmac's async firmware request waits for it.
- `drivers/pci/controller/dwc/pci-exynos.c`: **exynos5433 only**, with its
  own PHY (`phy-exynos-pcie.c`, `samsung,exynos5433-pcie-phy`). Both are
  DesignWare-based. Add an 8895 variant to both, or write
  `pcie-exynos8895` glue if the ELBI layout differs too much.
- brcmfmac: **no BCM4361/4347 entry.** `brcm_hw_ids.h` has no 0x4361 chip ID
  or 0x441f PCI ID, and the `brcmf_pcie_fwnames[]` table in `pcie.c` has no
  entry for it. Related chips that are supported (4355, 4359, 4364, 4377,
  4378, 4387) show what an entry looks like.

## Plan

1. **Copy the firmware first** (no kernel work needed). From TWRP: `adb shell`,
   mount system/vendor read-only, then
   `adb pull /vendor/etc/wifi` and `/system/etc/wifi`. Keep the files in
   `firmware/wifi/` locally, outside git and outside any published artifact.
   Note the exact file names, and check `nvram_net.txt` for `boardrev` /
   `boardtype`.

2. **PCIe host** (`patches/00NN-phy-exynos-pcie-add-exynos8895.patch`,
   `...-pci-exynos-add-exynos8895.patch`, DT patch):
   - PHY: port the `pci-exynos8895_cal.c` PHY/PCS writes (PHY base
     0x116D0000, PCS 0x116C0000, sysreg FSYS1 0x11421044 for
     PHY refclk / lane mux, PMU isolation) into a new compatible
     `samsung,exynos8895-pcie-phy`.
   - RC: add `samsung,exynos8895-pcie` to `pci-exynos.c`. Compare the ELBI
     register offsets (link state, LTSSM enable, IRQ status/enable, PERST
     control) between `vendor pci-exynos.h` and mainline. Start with INTx only,
     with MSI off like the vendor. Set `num-lanes = <1>` and
     `max-link-speed = <2>`.
   - Clocks: `cmu_fsys1` has `CLK_GOUT_FSYS1_PCIE_DBI_ACLK_0`,
     `PCIE_MSTR_ACLK_0`, `PCIE_SLV_ACLK_0`, `PCIE_PHY_REF_CLK_IN`,
     `PIPE2_DIGITAL_X2_WRAP` APB and `PCIE_SUB_CTRL_INST_0` APB. Map them onto the
     `pcie`/`pcie_bus` names the mainline driver uses, extending the binding if
     needed.
   - DT: `pcie0` node + `pcie0_phy` node, pinctrl clkreq/perst/wake (vendor
     pinctrl entries in `vendor .../exynos8895-pinctrl.dtsi` ~line 386),
     `reset-gpios = <&gpj1 2 GPIO_ACTIVE_LOW>` for PERST#.
   - WLAN_EN must be high **before** link training. Model it as a
     `regulator-fixed` on gpj1-3 used as `vpcie3v3-supply`, the way other
     DWC glue drivers handle a slot supply. As a quick test you can instead
     drive gpj1-3 high by devmem before the PCIe driver probes. Find the
     GPJ1CON/DAT offsets in pinctrl_fsys1 (0x11430000).
   - Success = `lspci` (add `pciutils` to the rootfs) shows `14e4:441f`.

3. **brcmfmac BCM4361** (`patches/00NN-wifi-brcmfmac-add-bcm4361.patch`):
   - Add `BRCM_CC_4361_CHIP_ID 0x4361` and `BRCM_PCIE_4361_DEVICE_ID 0x441f`,
     a `BRCMF_FW_DEF(4361, "brcmfmac4361-pcie")` entry, a `brcmf_pcie_fwnames`
     row and a PCI device table entry. Add chip specifics in `chip.c`: RAM
     base/size (from `bcmdhd4361` `dhd_pcie.c` / `siutils.c` for 0x4361;
     4347 family) and a `brcmf_chip_*` socram/tcm rev check.
   - Search lore.kernel.org / linux-wireless for earlier "brcmfmac 4361" or
     "4347" patches first. Others may have tried this already.
   - Firmware: try the Samsung `bcmdhd_sta.bin` as
     `/lib/firmware/brcm/brcmfmac4361-pcie.bin`, with nvram as
     `brcmfmac4361-pcie.samsung,dreamlte.txt` (brcmfmac tries the
     board-specific name from the DT root compatible first) and clm_blob
     if present. bcmdhd firmware for PCIe FullMAC chips usually uses the same
     msgbuf protocol as brcmfmac, but recent dhd firmware may need a newer
     shared-structure version. Watch for `brcmf_pcie_init_share_ram_info`
     version errors and compare with `dhd_pcie.c`'s `PCIE_SHARED_VERSION`.
   - OOB host wake (gpa0-7) is optional at first. brcmfmac works without it
     on PCIe; it only matters for runtime PM and suspend.

4. **Debian side:** put the firmware in `/lib/firmware/brcm/` on the SD
   rootfs. Install `iw`, `wpasupplicant` (or `iwd`) and `pciutils` into the
   rootfs. Either extend `scripts/build-rootfs.sh` `--include`, or `apt`
   once the phone has internet via the PC. Then `iw dev`,
   `iw dev wlan0 scan`, and a `systemd-networkd` `.network` file with DHCP for
   wlan0.

## Debug tips

- `cat /sys/kernel/debug/clk/clk_summary | grep -i pcie` before reading any
  PCIe/PHY register by devmem. A gated block can hang the bus.
- The DWC core LTSSM state is in the ELBI/DBI debug registers. Mainline
  `dw_pcie_wait_for_link` prints "Phy link never came up". Check the
  WLAN_EN level and PERST timing first.
- `dyndbg`: `echo 'module brcmfmac +p' > /sys/kernel/debug/dynamic_debug/control`
  needs `DYNAMIC_DEBUG`, which the config has off. Use `brcmfmac.debug=0x...`
  on the cmdline instead (needs `BRCMDBG`, also off, so enable it in the
  config while debugging).

## Device notes

SM-G950F, unlocked, TWRP. Flash boot images with TWRP: Install → Image → Boot.
Keep `new-boot-usb.img` and `new-boot-sd.img` (both also on the SD card p1)
as known-good. Recovery: Vol Up + Bixby + Power. Force restart: Vol Down +
Power for about 10 s.

## Status update (2026-12-06)

Done, built, **not yet tested on hardware**:

- `patches/0005-pci-dwc-add-exynos8895-host.patch`: new glue driver
  `drivers/pci/controller/dwc/pcie-exynos8895.c` (`CONFIG_PCIE_EXYNOS8895`),
  with the vendor PHY/ELBI sequence, INTx only, and no MSI. It also adds the
  SoC `pcie0` node, the clkreq/perst pins, and on dreamlte the `wlan_en`
  fixed regulator (gpj1-3, 200 ms startup) as `vpcie3v3-supply`. The PHY
  init lives inside the glue driver because it writes ELBI reset registers
  between PHY writes.
- BAR placement: channel 0 has only 4 MiB of outbound space, config space
  included. The driver adds PCI header fixups that copy the vendor trick:
  BAR2 (4 MiB TCM) at bus 0x11800000 with 3 MiB mapped, and BAR0 (32 KiB)
  at bus 0x11c00000 through a translated window at CPU 0x11b00000. The two
  windows come from DT `ranges`. Both BARs are IORESOURCE_PCI_FIXED, and the
  root port BARs are dropped.
- `patches/0006-wifi-brcmfmac-add-bcm4361.patch`: chip ID 0x4361, PCI IDs
  0x441f/0x4420/0x4421, firmware `brcmfmac4361-pcie`, RAM base 0x170000.
- Config: `PCIE_EXYNOS8895=y`, `PCI_EXYNOS`/`PHY_EXYNOS_PCIE` off, and
  `BRCMDBG=y` (so `brcmfmac.debug=` works). The rootfs `--include` now
  has iw, wpasupplicant, pciutils and wireless-regdb.
- Image: `repack/new-boot-wifi.img` (sha256 bfba68c5…), also copied
  to SD p1.

Next: flash it, then check `dmesg | grep -iE "pcie|brcm"`. Expected
outcomes:
- "D state … LTSSM … before link training" followed by a link-up or a
  timeout. On a timeout, `stop_link` prints the 32-entry LTSSM history.
- If the link comes up: `ls /sys/bus/pci/devices` shows 14e4:441f, the
  BAR fixup lines appear, and brcmfmac then asks for firmware in
  `/lib/firmware/brcm/` (still to be copied from Android, step 1).

## Status update 2 (2026-12-06): hardware test OK, scan works

- With `new-boot-wifi.img` the link comes up as Gen1 x1, the endpoint shows
  as `14e4:441f`, and both BAR fixups apply. brcmfmac finds BCM4361 rev 3.
  The firmware reports `13.38.63 (B0 Network/rsdb)`. The interface is
  `wlp1s0` with the real MAC from OTP. `iw dev wlp1s0 scan` lists networks.
- Firmware module: `/data/vendor/conn/.cid.info` = `semco_sem_r02j_e32_b0`
  → `bcmdhd_sta.bin_b0` + `nvram.txt_r02j_b0` (+ `bcmdhd_clm.blob`). On the
  rootfs they are `/lib/firmware/brcm/brcmfmac4361-pcie.bin`,
  `brcmfmac4361-pcie.samsung,dreamlte.txt` (`brcmfmac4361-pcie.txt` is a
  symlink to it) and `brcmfmac4361-pcie.clm_blob`. Local copy:
  `firmware/wifi/wifi/` (proprietary, do not commit or publish).
- Boot ordering: built-in brcmfmac asks for firmware at about 0.7 s,
  before the SD root is mounted, so the probe fails. The failure path
  prints a harmless upstream WARN in `brcmf_bus_cancel_reset_work`. Fix:
  `scripts/rootfs-files/brcmfmac-bind.service` binds the device again
  after local-fs. It is installed on the phone and in `build-rootfs.sh`.
  Fixing this in the kernel would mean putting the firmware in the
  initramfs, or building brcmfmac as a module.
- Seen once on the first load: AER CmpltAbrt for a write to bus
  0x11c0004c (BAR0+0x4c). Loading continued, and a rebind did not show it.
- iw/wpasupplicant debs were installed by hand on the current SD rootfs.
  The phone's clock is wrong (no RTC/NTP yet), which will matter for TLS
  and apt.

## Status update 3 (2026-12-06): WPA2 connect works — goal reached

The user set it up by hand on the phone and confirmed it works:

- `/etc/wpa_supplicant/wpa_supplicant-wlp1s0.conf` (mode 600):
  `ctrl_interface=DIR=/run/wpa_supplicant GROUP=netdev`, `update_config=1`,
  `country=IT`, plus a network block from `wpa_passphrase` (hashed `psk=`,
  with the plain-text `#psk=` comment deleted).
- `systemctl enable --now wpa_supplicant@wlp1s0`
- `/etc/systemd/network/60-wlan.network`: `[Match] Name=wlp1s0`,
  `[Network] DHCP=yes`, served by the systemd-networkd that already
  runs for usb0.
- Add more networks with `wpa_cli -i wlp1s0` (`add_network` /
  `set_network` / `enable_network` / `save_config`).
- DNS: networkd gets DNS from DHCP but only passes it to
  systemd-resolved, which minbase lacked, and `/etc/resolv.conf` was a
  stale copy from WSL (10.255.255.254). Done on the current SD rootfs: both
  packages were installed from the PC over USB with dpkg. resolv.conf now
  links to the stub, NTP is synced, and `apt-get update` works over WiFi. `build-rootfs.sh` now includes both and
  links `/etc/resolv.conf` to the resolved stub.
- The credentials live only on the phone. `build-rootfs.sh` deliberately
  does not create the wpa_supplicant config or the wlan .network file.

Open items, none of them blocking:
- 5 GHz is not checked (only 2.4 GHz BSSes seen in the first scan).
- The real WLAN MAC comes from OTP (30:07:4d:…). The nvram placeholder
  MAC is ignored, so nothing needed from /efs so far.
- `WLC_SET_ROAM_TRIGGER error (-52)` at ifup: the firmware doesn't
  support that iovar. Harmless.
- One-off AER CmpltAbrt at BAR0+0x4c on the first firmware load.
- No MSI, no L1 substates, no runtime PM or suspend handling in the PCIe
  driver. OOB host wake (gpa0-7) is not wired up.
- `max-link-speed = <1>` copies the vendor setting. Gen2 is untested.
- Firmware at boot relies on brcmfmac-bind.service. A kernel-side fix
  would be firmware in the initramfs (local only, proprietary) or
  brcmfmac as a module.
- Bluetooth (same chip, UART) is out of scope.

## WLAN firmware: how to get and install it (repeatable)

The BCM4361 firmware is not in Debian or linux-firmware. It ships only in
the phone's Android system image (proprietary: never commit or publish
it). Get it from the phone itself.

Prerequisites:
- TWRP on the phone, and `adb` on the PC (WSL: attach the phone with
  usbipd).
- An Android system partition that is still intact (the S8 has no
  separate vendor partition, so `/vendor` is `/system/vendor`).
- Optional but best: a readable `/data` (not encrypted) for the module ID
  in `/data/vendor/conn/.cid.info`. Without it, pick the nvram by hand
  (the chip rev is printed by brcmfmac: `BCM4361/3` = b0).

Steps:
1. TWRP → Mount → tick System (read-only is fine). Then on the PC:
   `adb pull /system/vendor/etc/wifi firmware/wifi/`
   `adb shell cat /data/vendor/conn/.cid.info` (here: `semco_sem_r02j_e32_b0`)
2. Install into the rootfs:
   - SD p2 mounted on the PC, or a rootfs tree:
     `sh scripts/install-wifi-firmware.sh firmware/wifi/wifi <cid> <rootfs>`
   - live phone over ssh: install into a scratch dir, then
     `tar -C <scratch> -cf - lib | ssh root@172.16.42.1 tar -C / -xf -`
   - from TWRP: `mount -t ext4 /dev/block/mmcblk0p2 /tmp/deb`, then
     `adb push` the files as named below.
3. Resulting names: `/lib/firmware/brcm/brcmfmac4361-pcie.bin`
   (bcmdhd_sta.bin_<rev>), `brcmfmac4361-pcie.samsung,dreamlte.txt`
   (nvram, plus a `brcmfmac4361-pcie.txt` symlink),
   `brcmfmac4361-pcie.clm_blob` (bcmdhd_clm.blob).
4. Load: reboot, or `systemctl start brcmfmac-bind` if the device is
   unbound.
