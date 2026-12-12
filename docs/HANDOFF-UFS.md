# Internal UFS storage, and Debian on USERDATA

**Status: works since 2026-12-06** (patches 0007–0010, 0015): the embedded
UFS 2.1 runs at HS-G3 x2, probes at boot, and Debian's root is USERDATA
(sda24), with the SD card as fallback. Every other UFS partition is kept
read-only. Install routes are README steps 6 and 8; the user-facing rules
are in README "Internal UFS".

## Device and layout

Samsung KLUCG4J1ED-B0C1, 64 GB. HCI VER 0x210, CAP 0x1303ff0f.

- `sda` 59.6 GiB, LU0, 24 GPT partitions: BOTA0, NA, EFS=sda3, PARAM,
  UP_PARAM, BOTA2, BOOT=sda7, RECOVERY=sda8, BOTA1, RADIO, TOMBSTONES, DNT,
  PERSISTENT, MISC, STEADY, KEYREFUGE, SYSTEM=sda17 (4.2 G), CACHE=sda18,
  HIDDEN=sda19, OMR, CP_DEBUG, NAD_FW, NAD_REFER, USERDATA=sda24 (54.4 G).
- `sdb`/`sdc`/`sdd`: 4–8 MiB boot LUs, write-protected by the device.
- "Alternate GPT is invalid, using primary GPT" is normal on Samsung:
  never let a tool "repair" it.
- `dd` read speed at HS-G1 x2: 254 MB/s (G3 not measured).

## Hardware (vendor DT `exynos8895.dtsi`, `ufs@0x11120000` ~line 843)

- reg: HCI 0x11120000 (0x200), vendor-specific 0x11121100 (0x200),
  UNIPRO 0x11110000 (0x8000), UFS protector (FMP/UFSP) 0x11130000 (0x100),
  PHY 0x11124000 (0x800). IRQ GIC SPI 334. `dma-coherent`.
- SYSREG FSYS0 (0x11020000, already in mainline as `syscon_fsys0`):
  IO-coherency bits at +0x700, mask BIT8|BIT9, both set; TCXO select at
  +0x1150, BIT0 = 1 ("use alternative").
- PHY isolation: PMU + 0x724 (`ufs-phy-sys` 0x16480724), bit0 = enable
  (exynos7 uses 0x720).
- Mode: HS, gear 3, 2 lanes, rate B. IP revision `UFS_VER_0004` (`hw-rev`),
  close to the exynos7/8890 generation and FSD.
- `vcc-supply`: regulator-fixed on **gpg0-0** (`&pinctrl_peric1`), active
  high, boot-on. VCCQ/VCCQ2 come from the PMIC, which S-Boot leaves on.
- Pins `ufs_rst_n` (gpi0-1), `ufs_refclk_out` (gpi0-0) in `&pinctrl_fsys0`.
- Clocks: `cmu_fsys0` (0x11000000, in mainline) `CLK_GOUT_FSYS0_UFS_EMBD_I_ACLK`,
  `..._I_CLK_UNIPRO`, `..._I_FMP_CLK`; `cmu_top` `CLK_MOUT/DOUT/GOUT_CMU_FSYS0_UFS_EMBD`
  (vendor `pclk-freq-avail-range` 70–166 MHz). Both run at 166.5 MHz.
- Vendor tables `phy-init`, `post-phy-init`, `calib-of-pwm`,
  `calib-of-hs-rate-a/b`, `post-calib-of-hs-rate-b`, `pre-clk-off`/`post-clk-on`:
  `<offset value lane-mode block>` entries. PHY_PMA_* is the PHY at
  0x11124000; PHY_PCS_* and UNIPRO_* go through the UniPro/DME window; PMD_*
  flags select the mode (meanings in `ufs-exynos.h` / `mphy.h`).
- Vendor driver: `vendor-kernel/drivers/scsi/ufs/ufs-exynos.c` (2400 lines:
  how the tables are applied, hibern8 and clock gating), `ufs-exynos.h`,
  `mphy.h`, `unipro.h`.

## Kernel

| Patch | Content |
|---|---|
| `0007-phy-samsung-ufs-add-exynos8895.patch` | `phy-exynos8895-ufs.c`: PMA init table, HS G1/G2/G3 tables, 200 us wait after init, CDR lock wait (TRSV 0x7f bit0, lane 0). Lane 1 TRSV = lane 0 + 0x50 regs (0x140 bytes). Adds an opt-in `match_pwr_mode` to the common code so per-gear entries are filtered (mainline used to write every entry) |
| `0008-scsi-ufs-exynos-add-exynos8895.patch` | `exynos8895_ufs_drvs` in `ufs-exynos.c`, modelled on FSD (FSD's pre/post_link are almost the vendor phy-init/post-phy-init tables). Module params `ufs_exynos.max_hs_gear` (0 = stay PWM) and `ufs_exynos.max_lanes` |
| `0009-arm64-dts-exynos8895-add-ufs.patch` | `ufs_0` + `ufs_0_phy` in the dtsi, binding compatibles, dreamlte `ufs_vcc` (gpg0-0, boot-on, always-on) |
| `0010-scsi-ufs-exynos8895-upmcrs-from-unipro.patch` | The vendor `GET_UPMCRS_DIRECT` quirk: new core variant op `get_upmcrs()`; exynos reads `DME_PWR_IND_RESULT` (UniPro 0x78ec) / hibern8 IND results, because the 8895 doesn't update HCS.UPMCRS. Also skips the generic sync pattern mask (0x321) on 8895 |
| `0015-scsi-ufs-exynos8895-keep-core-clk-on-for-hci-gating.patch` | Fixes an oops at shutdown (HANDOFF-DISPLAY.md "UFS oops on power off") |
| `debug/0011-…-bringup-debug.patch` | Not applied by the build. `ufs_exynos.probe_enable` (0 = skip the probe at boot, bind by hand later), `ufs_exynos.skip_smc`, `8895dbg:` markers before every risky step, raw UniPro result and HCS in get_upmcrs |

Choices:

- **Protector (UFSP/FMP):** the vendor never touches 0x11130000 from Linux;
  it calls EL3: `SMC 0xC2001810 (FMP_SECURITY, 0, 0, DESCTYPE_0)` and
  `SMC 0xC2001830 (SMU, INIT, 0, 0)`. The driver does the same in
  `drv_init` (both return fine after uniLoader) and only warns on failure.
  It sets `OPT_UFSPR_SECURE` so mainline's non-secure UFSP writes are
  skipped. `SCSI_UFS_CRYPTO` is off (with UFSPR_SECURE it would use gs101
  SMC numbers, which differ). `SCSI_UFS_BSG` is off (no userspace
  descriptor/attribute writes).
- **Clocks:** `core_clk` = UFS_EMBD_I_ACLK (the HCI bus clock),
  `sclk_unipro_main` = UFS_EMBD_I_CLK_UNIPRO. Mainline checks the core rate
  is within 70–267 MHz (`not available pclk range` otherwise). Like the
  vendor, the PHY/timer periods use the UniPro clock. The FMP gate is not in
  the DT (the binding allows 2 clocks): it relies on `clk_ignore_unused`.
- Link parameters seen at startup: peer TActivate 2, Hibern8Time 2.
- **Not ported:** `GET_GENERRCODE_DIRECT`, lane-1 squelch-off for 1-lane
  mode, the PWM calibration table, clock gating / hibern8 SQ tables (no
  CLK_GATING cap is set).
- Config: `SCSI`, `BLK_DEV_SD`, `SCSI_UFSHCD`, `SCSI_UFSHCD_PLATFORM`,
  `SCSI_UFS_EXYNOS`, `PHY_SAMSUNG_UFS`, `PARTITION_ADVANCED`,
  `EFI_PARTITION`.

## Bring-up history (what failed and why)

1. First image (probe at boot, HS-G1 cap) **froze** the system right after
   the brcmfmac messages, no log. → debug patch with `probe_enable=0`, so
   the kernel boots without touching UFS and a hang after a manual bind
   needs only a force restart, not a reflash.
2. Manual bind: SMCs, HCE, PHY init, **link startup** and post_link OK; the
   power mode change to HS-G1 x2 failed: `dme-set attr-id 0x9540 ...
   failed` + `0x321` (generic sync pattern mask; this host has no
   PA_DBG_OV_TM), then `pwr ctrl cmd 0x2 ... failed, host upmcrs:0x0`, the
   error handler broke the link and the system went down. → patch 0010.
3. With 0010: UniPro PWR_IND_RESULT = 1, `Power mode changed to : FAST
   series_B G_1 L_2`, clean LUN/GPT scan; SYSTEM mounted ro fine.
4. No gear cap: `FAST series_B G_3 L_2`. Probe at boot re-enabled, debug
   patch moved to `patches/debug/`.

If a board misbehaves: `ufs_exynos.max_hs_gear=N` / `ufs_exynos.max_lanes=N`
on the command line, or re-add the debug patch
(`EXTRA_PATCHES="patches/debug/0011-....patch" sh scripts/build-all.sh`) and
bind by hand while capturing netconsole over USB:

```sh
# PC: UDP listener on port 6666 (nc -kul 6666 | tee ufs.log, or a small Python one)
# phone:
grep -iE 'ufs|fsys0' /sys/kernel/debug/clk/clk_summary
mkdir /sys/kernel/config/netconsole/pc && cd /sys/kernel/config/netconsole/pc
echo usb0 > dev_name; echo 172.16.42.2 > remote_ip; echo 6666 > remote_port
echo 1 > enabled; dmesg -n 8
# optional: echo 1 > /sys/module/ufs_exynos/parameters/skip_smc
echo 1 > /sys/module/ufs_exynos/parameters/probe_enable
echo 11120000.ufs > /sys/bus/platform/drivers/exynos-ufshc/bind
```

The last `8895dbg:` line shows where it stops. Before reading UFS registers
with devmem, check the clocks are on (`clk_summary`): reading an unclocked
HCI can hang the bus.

## Debian on USERDATA

- `initramfs/init` finds the GPT partition named USERDATA through
  `/sys/class/block/sd*/uevent` (`PARTNAME=`), waits up to 5 s for the async
  LUN scan, mounts it ro, requires the marker `/etc/s8-ufs-root` and
  `/sbin/init`, remounts rw and switches root. Otherwise SD p2.
  `s8.root=sd` on the kernel command line forces SD.
- `scripts/rootfs-files/60-ufs-readonly.rules`: `blockdev --setro` on every
  `sda[0-9]*` except `PARTNAME=USERDATA`, and on `sd[b-z]*`. Never the whole
  `sda`: since Linux 5.12 a read-only whole disk makes every partition
  read-only too. `build-rootfs.sh` installs it. (USB sticks and card readers
  on a hub also show up as `sd[b-z]*` and are read-only under this rule.)
- Install from images: `scripts/make-ufs-image.sh` → `out/userdata.img`
  (label `debian-ufs`, fstab by `PARTLABEL=USERDATA`, marker, Wi-Fi
  firmware, `s8-growfs.service` to grow to the whole partition on first
  boot), written by `scripts/twrp-write-userdata.sh` (README step 6).
- Install from a running SD root: `scripts/ufs-install-rootfs.sh` (README
  step 8). It checks root on mmcblk0p2, a single USERDATA ≥ 40 GB, not
  mounted; backs up all UFS block devices ≤ 64 MiB (EFS, PARAM, BOTA*, boot
  LUs sdb–sdd, …) to SD p1 `s8-ufs-backup/` + SHA256SUMS; asks for
  `ERASE USERDATA`; installs the udev rule; `blockdev --setrw` sda + sda24;
  `mkfs.ext4 -L debian-ufs -E nodiscard`; `cp -ax /`; fstab root
  `LABEL=debian-ufs`; writes the marker.
- TWRP "Format Data" / "Wipe Data" would erase the Debian root. TWRP Boot
  and EFS backup/restore are fine.

## Open items

- `fstrim`: the filesystem was created with nodiscard and UNMAP has not
  been tested on this driver.
- Suspend/runtime PM, hibern8 and clock gating (no CLK_GATING cap).
- FMP inline encryption.
