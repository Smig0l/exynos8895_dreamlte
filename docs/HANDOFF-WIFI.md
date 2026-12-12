# Wi-Fi: BCM4361 on PCIe (brcmfmac)

**Status: works since 2026-12-06** (patches 0005–0006): scan, WPA2, DHCP,
DNS, NTP, apt over `wlp1s0`. Mainline **brcmfmac**, not the vendor `bcmdhd`
(about 200k lines of Android-only code). Bluetooth (UART side of the same
combo chip) is not started. User setup and the known quirks are in README
"Wi-Fi" and "Wi-Fi quirks".

## Hardware facts (vendor tree)

- **Chip:** Broadcom BCM4361 (chipcommon chip ID 0x4361, PCI device IDs
  0x441f dual band, 0x4420 2.4G, 0x4421 5G), a 4347-family chip (bcmdhd
  treats 4347/4361 together, `bcmdevs.h`). Vendor driver
  `vendor-kernel/drivers/net/wireless/bcmdhd4361/` (`CONFIG_BCM4361`,
  `CONFIG_BCMDHD_PCIE`, OOB host wake). On hardware: BCM4361 rev 3 (b0),
  firmware `13.38.63 (B0 Network/rsdb)`, real MAC from OTP (30:07:4d:…; the
  nvram placeholder MAC is ignored, nothing needed from /efs).
- **Bus:** PCIe channel 0, `pcie0@116A0000` in
  `vendor-kernel/arch/arm64/boot/dts/exynos/exynos8895.dtsi` (~line 3657),
  enabled in `exynos8895-dreamlte_common.dtsi:259`:
  - elbi 0x116A0000, PHY 0x116D0000, sysreg FSYS1 + 0x1044 (0x11421044),
    DBI 0x11700000, PHY PCS 0x116C0000, config 0x11BFF000.
  - irq GIC SPI 345. Non-prefetchable MEM 0x11800000 (+0x400000), 1 lane,
    `use-msi = "false"` (legacy INTx through the ELBI irq),
    `use-cache-coherency`, `ip-ver = 0x889500`. The vendor DT says Gen2 but
    the vendor setting copied here is `max-link-speed = <1>`; the link comes
    up Gen1 x1.
  - PERST# = gpj1-2 (output). CLKREQ# = gpj1-0 (func 2). PCIE_WAKE = gpa3-3.
    Vendor pinctrl entries in `exynos8895-pinctrl.dtsi` ~line 386.
  - Channel 1 (`pcie1@116B0000`, PERST gpj1-6) is disabled on dreamlte.
- **WLAN_EN** = gpj1-3 (the chip's power/reg-on). **HOST_WAKE** = gpa0-7
  (EINT, pull-down). Mainline has the `cfg_wlanen` pinctrl (gpj1-3), plus
  `bt_en` gpj1-7 and `bt_btwake` gpj1-4.
- **Power-on sequence** (`bcmdhd4361/dhd_custom_exynos.c`): WLAN_EN high,
  wait `WIFI_TURNON_DELAY`, then `exynos_pcie_pm_resume(0)` =
  `exynos_pcie_poweron()` in `vendor-kernel/drivers/pci/host/pci-exynos.c`:
  PHY init, link training, enumeration. The chip's other supplies are VBAT
  and PMIC rails that S-Boot leaves on.
- Vendor PCIe RC: `drivers/pci/host/pci-exynos.c` (2100 lines, DesignWare)
  and `pci-exynos8895_cal.c` (290 lines, PHY/PCS register init).
- Clocks in `cmu_fsys1`: `CLK_GOUT_FSYS1_PCIE_DBI_ACLK_0`,
  `PCIE_MSTR_ACLK_0`, `PCIE_SLV_ACLK_0`, `PCIE_PHY_REF_CLK_IN`,
  `PIPE2_DIGITAL_X2_WRAP` APB, `PCIE_SUB_CTRL_INST_0` APB.

## Kernel

Mainline's `pci-exynos.c` is exynos5433 only, with its own PHY driver, and
brcmfmac had no 4361 entry.

- `0005-pci-dwc-add-exynos8895-host.patch`: new DWC glue driver
  `drivers/pci/controller/dwc/pcie-exynos8895.c` (`CONFIG_PCIE_EXYNOS8895`)
  with the vendor PHY/ELBI sequence, INTx only, no MSI. The PHY init lives
  inside the glue driver because it writes ELBI reset registers between PHY
  writes. Also the SoC `pcie0` node, clkreq/perst pins, and on dreamlte the
  `wlan_en` fixed regulator (gpj1-3, 200 ms startup) as `vpcie3v3-supply`
  (WLAN_EN must be high before link training). On a link timeout
  `stop_link` prints the 32-entry LTSSM history.
- **BAR placement:** channel 0 has only 4 MiB of outbound space, config
  space included. PCI header fixups copy the vendor trick: BAR2 (4 MiB TCM)
  at bus 0x11800000 with 3 MiB mapped, and BAR0 (32 KiB) at bus 0x11c00000
  through a translated window at CPU 0x11b00000. The two windows come from
  DT `ranges`. Both BARs are IORESOURCE_PCI_FIXED; the root port BARs are
  dropped.
- `0006-wifi-brcmfmac-add-bcm4361.patch`: chip ID 0x4361, PCI IDs
  0x441f/0x4420/0x4421, firmware `brcmfmac4361-pcie`, RAM base 0x170000.
  Samsung's bcmdhd firmware speaks brcmfmac's msgbuf protocol as is.
- Config: `PCIE_EXYNOS8895=y` (`PCI_EXYNOS`/`PHY_EXYNOS_PCIE` off),
  `CFG80211`, `RFKILL`, `BRCMFMAC` + `BRCMFMAC_PCIE` + `PROTO_MSGBUF`, and
  `BRCMDBG=y` so `brcmfmac.debug=0x...` works on the cmdline
  (`DYNAMIC_DEBUG` is off). All built in, no modules.

## Firmware (proprietary: from your own phone, never commit or publish)

Samsung ships several firmware/nvram pairs; Android picks one by the module
CID that it writes to `/data/vendor/conn/.cid.info`. Both phones tested so
far: `semco_sem_r02j_e32_b0` → `bcmdhd_sta.bin_b0` + `nvram.txt_r02j_b0`
(+ `bcmdhd_clm.blob`). Without the CID, pick the nvram by hand (brcmfmac
prints the chip rev: `BCM4361/3` = b0) and check signal levels, since a
wrong nvram can load without errors.

Sources, any of:
- official firmware: `scripts/fetch-stock-fw.sh` (README "Inputs from the
  official firmware"); the CID is not in it;
- TWRP: Mount → System, then `adb pull /system/vendor/etc/wifi firmware/wifi/`
  and `adb shell cat /data/vendor/conn/.cid.info` (the S8 has no separate
  vendor partition; `/data` must be readable for the CID);
- the phone's own SYSTEM partition from Debian:
  `mount -o ro /dev/disk/by-partlabel/SYSTEM /mnt`, then `/mnt/vendor/etc/wifi`.

Installed names in `/lib/firmware/brcm/`: `brcmfmac4361-pcie.bin`
(bcmdhd_sta.bin_<rev>), `brcmfmac4361-pcie.samsung,dreamlte.txt` (nvram;
brcmfmac tries the board-specific name from the DT compatible first, plus a
`brcmfmac4361-pcie.txt` symlink), `brcmfmac4361-pcie.clm_blob`.
`make-ufs-image.sh` installs them (`CID=` / `NVRAM=`); otherwise
`scripts/install-wifi-firmware.sh firmware/wifi/wifi <cid> <rootfs>`:
- into a mounted SD p2 or a rootfs tree directly;
- live phone over ssh: install into a scratch dir, then
  `tar -C <scratch> -cf - lib | ssh root@172.16.42.1 tar -C / -xf -`;
- from TWRP: mount the root (e.g. `mount -t ext4 /dev/block/mmcblk0p2 /tmp/deb`)
  and `adb push` the files under the names above.

Load: reboot, or `systemctl start brcmfmac-bind`.

## Userspace

- **Firmware load timing:** built-in brcmfmac asks for firmware at about
  0.7 s, before the root is mounted, so the first probe fails (with a
  harmless upstream WARN in `brcmf_bus_cancel_reset_work`).
  `scripts/rootfs-files/brcmfmac-bind.service` binds the device again after
  `local-fs.target`. A kernel-side fix would be firmware in the initramfs
  (local only, proprietary) or brcmfmac as a module.
- `build-rootfs.sh` includes iw, wpasupplicant, pciutils, wireless-regdb,
  systemd-resolved and systemd-timesyncd, and links `/etc/resolv.conf` to
  the resolved stub. (networkd passes DHCP DNS only to resolved, which
  minbase lacked; the first rootfs also had a stale resolv.conf from WSL.)
- The rootfs ships `/etc/wpa_supplicant/wpa_supplicant-wlp1s0.conf` (mode
  600: `ctrl_interface=DIR=/run/wpa_supplicant GROUP=netdev`,
  `update_config=1`, `country=IT`, no networks), `wpa_supplicant@wlp1s0`
  enabled and `/etc/systemd/network/60-wlan.network` (DHCP). Credentials are
  only ever added on the phone (`s8-settings` or `wpa_cli`, README "Wi-Fi").
- No RTC: TLS and apt need the clock from NTP first.

## Open items

- 5 GHz not checked (only 2.4 GHz networks seen so far).
- No MSI, no L1 substates, no runtime PM or suspend handling in the PCIe
  driver; OOB host wake (gpa0-7) not wired up (only needed for runtime PM
  and suspend).
- Gen2 untested (`max-link-speed = <1>`).
- Log noise: `WLC_SET_ROAM_TRIGGER error (-52)` at ifup (iovar not
  supported by this firmware); a one-off AER CmpltAbrt for a write to bus
  0x11c0004c (BAR0+0x4c) on the first firmware load (loading continues, not
  seen after a rebind).
- Bluetooth not started.

## Debug tips

- `cat /sys/kernel/debug/clk/clk_summary | grep -i pcie` before reading any
  PCIe/PHY register by devmem: a gated block can hang the bus.
- Link problems: check the WLAN_EN level and PERST timing first; the DWC
  LTSSM state is in the ELBI/DBI debug registers.
- `brcmfmac.debug=0x...` on the cmdline for driver logs.
