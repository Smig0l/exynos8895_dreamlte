# Handoff: internal UFS storage on Galaxy S8 (SM-G950F) mainline

> **Current state (2026-12-06):** UFS works at HS-G3 x2 (patches 0007–0010)
> and Debian runs from USERDATA (sda24), SD card as fallback. The sections
> below are the plan and bring-up history in order; see the last status
> update for the current setup.

Read HANDOFF-USB.md (layout, build, repack, rules) and HANDOFF-SDCARD.md
(current boot: Debian trixie on SD p2, shell on ttyGS0 and ssh on
172.16.42.1) first. This file covers only the internal UFS.

## Goal

Bring up the embedded UFS 2.1 device (UFS_EMBD, 0x11120000) on mainline
7.4-rc5 so its LUNs show up as `/dev/sd*`. Read-only access to the Android
partitions comes first. Writing anything to UFS comes much later and needs
explicit user approval: it holds the bootloader, EFS (IMEI/calibration), and
Android.

## Rules (same as before)

- Kernel and uniLoader edits live **only** in `patches/*.patch` and
  `patches/uniloader/*.patch`. `linux/` and `uniLoader/` stay clean.
  `scripts/build-all.sh` applies the patches, builds, then unapplies them.
- No Signed-off-by from the AI. Add `Assisted-by:` tags.
- Use the vendor 4.4 tree in `vendor-kernel/` only as a reference for
  registers and sequences. Write new code against mainline frameworks.
- **Safety: never write to UFS.** Until the driver has been proven on
  hardware, mount everything `ro`. Don't run fsck, mkfs or `blockdev --rereadpt`
  tricks, and don't touch UFS write-protect or provisioning descriptors.
  Don't use `sg_*` write commands or `ufs-utils` writes. Before testing,
  advise the user to back up EFS from TWRP (`dd` of the EFS partition to the
  SD card / PC).

## Kernel config: already done

`scripts/config-dreamlte.sh` now enables `SCSI`, `BLK_DEV_SD`,
`SCSI_UFSHCD`, `SCSI_UFSHCD_PLATFORM`, `SCSI_UFS_EXYNOS`, `PHY_SAMSUNG_UFS`,
`PARTITION_ADVANCED` and `EFI_PARTITION`. Android uses GPT, so the
partitions appear as `sdaN`. Nothing binds yet because there is no DT node.

## What mainline already has

- `cmu_fsys0` (0x11000000) with `CLK_GOUT_FSYS0_UFS_EMBD_I_ACLK`,
  `..._I_CLK_UNIPRO` and `..._I_FMP_CLK` (`dt-bindings/clock/samsung,exynos8895.h`).
  `cmu_top` has `CLK_MOUT/DOUT/GOUT_CMU_FSYS0_UFS_EMBD`.
- Pins `ufs_rst_n` (gpi0-1) and `ufs_refclk_out` (gpi0-0) in
  `&pinctrl_fsys0` (`exynos8895-pinctrl.dtsi`).
- `pmu_system_controller` @ 0x16480000.
- `drivers/ufs/host/ufs-exynos.c` has variants for exynos7, exynosauto v9/v920,
  gs101 and fsd. **No exynos8895.** `drivers/phy/samsung/phy-samsung-ufs.c`
  has the matching PHY drivers (exynos7, gs101, ...).
- **Missing:** a SYSREG FSYS0 syscon node (0x11020000) and the UFS + UFS PHY
  nodes.

## Vendor reference (where to read)

- DT node: `vendor-kernel/arch/arm64/boot/dts/exynos/exynos8895.dtsi`, the
  `ufs@0x11120000` node near line 843:
  - reg: HCI 0x11120000 (0x200), vendor-specific 0x11121100 (0x200),
    UNIPRO 0x11110000 (0x8000), UFS protector (FMP/UFSP) 0x11130000 (0x100).
    PHY 0x11124000 (0x800).
  - irq: GIC SPI 334.
  - `dma-coherent`. The IO-coherency bits are in SYSREG FSYS0 + 0x700, mask
    BIT8|BIT9, set both.
  - TCXO select: SYSREG FSYS0 + 0x1150, BIT0 = 1 ("use alternative").
  - PHY isolation: PMU + 0x724 (`ufs-phy-sys` 0x16480724), bit0 = enable.
  - Mode: HS, gear 3, 2 lanes, rate B.
  - `vcc-supply = <&ufs_fixed_vcc>`: regulator-fixed on **gpg0-0**,
    active high, `regulator-boot-on`. gpg0 is in `&pinctrl_peric1` in
    mainline. VCCQ/VCCQ2 come from the PMIC, which S-Boot leaves on.
  - `phy-init`, `post-phy-init`, `calib-of-pwm`, `calib-of-hs-rate-a/b`,
    `post-calib-of-hs-rate-b`, `pre-clk-off`/`post-clk-on`: tables of
    `<offset value lane-mode block>`. These are the PHY/UniPro tuning values
    you need to port. Block names map to the regions above. PHY_PMA_* is the PHY
    at 0x11124000; PHY_PCS_* and UNIPRO_* go through the UniPro/DME window.
    PMD_* flags select the mode. Their meanings are in
    `vendor-kernel/drivers/scsi/ufs/ufs-exynos.h` / `mphy.h`.
- Driver: `vendor-kernel/drivers/scsi/ufs/ufs-exynos.c` (2400 lines, how
  the tables are applied, the hibern8 and clock gating handling), plus
  `ufs-exynos.h`, `mphy.h` and `unipro.h`.
- `UFS_VER_0004` (`hw-rev`) is the 8895 IP revision. Compare with mainline's
  exynos7 settings: 8895 is close to exynos7/8890 generation, newer than
  7420, much older than gs101.

## Plan

1. **Look at what S-Boot leaves set up** (no rebuild, read-only devmem from
   Debian). First check that the clocks are on:
   `cat /sys/kernel/debug/clk/clk_summary | grep -i ufs`. If the gates are
   off, reading the HCI can hang the bus, so skip the reads below. With the
   clocks running:
   - `devmem 0x11120000 32` (HCI CAP), `0x11120008` (VER, expect 0x210),
     `0x11120034` (HCS, link state).
   - `devmem 0x16480724 32` (PHY isolation), `0x11020700`, `0x11021150`
     (SYSREG bits).
   - GPG0 config and data in peric1 (pinctrl@10980000). Find the bank offset
     in `drivers/pinctrl/samsung/pinctrl-exynos-arm64.c`, exynos8895 peric1
     banks.
   S-Boot loads boot.img from UFS, so the controller and link were active.
   Linux has to re-init anyway (HCE reset), but it tells you which
   power, clock and regulator pieces are already on.

2. **DT patch** (`patches/0005-arm64-dts-exynos8895-add-ufs.patch`):
   - `syscon_fsys0: syscon@11020000` (`samsung,exynos8895-fsys0-sysreg`,
     "syscon", clock `CLK_GOUT_FSYS0_SYSREG_FSYS0_PCLK`). The compatible needs a
     binding entry.
   - `ufs_0_phy: phy@11124000` with a new `samsung,exynos8895-ufs-phy`
     compatible. Use `samsung,pmu-syscon = <&pmu_system_controller 0x724>`,
     the same format as the exynos7 PHY binding (check
     `Documentation/devicetree/bindings/phy/samsung,ufs-phy.yaml`). The DT
     offset can override the driver default; exynos7 uses 0x720 and 8895
     uses 0x724.
   - `ufs_0: ufs@11120000` with `samsung,exynos8895-ufs`. reg-names
     follow the mainline binding (`hci`, `vs_hci`, `unipro`, `ufsp`). Clocks
     are `core_clk` (UFS_EMBD_I_ACLK) and `sclk_unipro_main` (UFS_EMBD_I_CLK_UNIPRO).
     Also `freq-table-hz`, `phys`/`phy-names = "ufs-phy"`,
     `samsung,sysreg = <&syscon_fsys0 0x700>` (iocc), `dma-coherent`,
     pinctrl `ufs_rst_n` + `ufs_refclk_out`, interrupt SPI 334.
   - dreamlte: `ufs_vcc: regulator-ufs-vcc` (regulator-fixed, gpg0-0,
     boot-on), `vcc-supply`, `status = "okay"`.
   - Make sure the `cmu_top` assigned-clocks rate for UFS_EMBD matches the
     vendor `pclk-freq-avail-range` (70-166 MHz). The UniPro clock in the
     vendor tree is `UFS_EMBD`.

3. **Driver patch** (`patches/0006-scsi-ufs-exynos-add-exynos8895.patch` and
   `0007-phy-samsung-ufs-add-exynos8895.patch`):
   - Start from `exynos_ufs_drvs` (exynos7) and `exynos7_ufs_phy`. Add
     `exynos8895_ufs_drvs` with `uic_attr`/opts tuned from the vendor
     `phy-init` / `post-phy-init` / calib tables. Add a TCXO select
     (SYSREG + 0x1150 BIT0) in `drv_init` if S-Boot doesn't already set it.
   - The PHY driver takes the PMA tables (`PHY_PMA_COMN`/`PHY_PMA_TRSV`
     entries, lane offsets 0x110/0x250 etc.), split into PWM and HS gear
     tables.
   - FMP/UFSP (0x11130000): mainline exynos has `EXYNOS_UFS_OPT_UFSPR_SECURE`
     for gs101. Check whether the 8895 protector blocks DMA by default.
     Vendor `ufs-exynos.c` sets it up in `exynos_ufs_config_smu` or similar.
     If it does block DMA, either program the bypass from Linux (non-secure
     registers) or call the EL3 SMC like the vendor tree does. That SMC may
     not be reachable after uniLoader. Check what uniLoader leaves EL3 as.
   - First try HS-G1, 1 lane, by forcing the PWM/HS params, before going up
     to G3 x2.

4. **Test (read-only):** `dmesg | grep -i ufs`, `lsblk`, `ls /dev/disk/by-partlabel`.
   Expect sda (LU0, the big GPT with SYSTEM, USERDATA, ...), sdb/sdc (boot
   LUs), sdd... Then `mount -o ro /dev/sdaN /mnt` for SYSTEM (ext4) to check.
   Add `ro` to all mounts, and disable systemd auto-mount of these
   partitions (they are not in fstab, so nothing should mount them).

5. Later, and **only with the user's approval**: give Debian its own
   partition, or reuse USERDATA, then move rootfs from SD to UFS.

## Useful side effect

With UFS readable, the WiFi firmware and nvram files
(`/vendor/etc/wifi/bcmdhd_sta.bin`, `nvram_net.txt` and friends) can be
copied from the Android SYSTEM/VENDOR partition instead of pulled through
TWRP. See HANDOFF-WIFI.md.

## Device notes

SM-G950F, unlocked, TWRP. Flash boot images with TWRP: Install → Image → Boot.
Keep `new-boot-usb.img` and `new-boot-sd.img` (both also on the SD card p1)
as known-good. Recovery: Vol Up + Bixby + Power. Force restart: Vol Down +
Power for about 10 s.

## Status update (2026-12-06): driver written and built, not yet tested on hardware

Patches (the 0005/0006 names suggested above were already taken):

| Patch | Content |
|---|---|
| `0007-phy-samsung-ufs-add-exynos8895.patch` | `phy-exynos8895-ufs.c`: PMA init table, HS G1/G2/G3 tables, 200 us wait after init, CDR lock wait (TRSV 0x7f bit0, lane 0). Lane 1 TRSV = lane 0 + 0x50 regs (0x140 bytes). Adds an opt-in `match_pwr_mode` to the common code so per-gear entries are filtered (mainline used to write every entry). |
| `0008-scsi-ufs-exynos-add-exynos8895.patch` | `exynos8895_ufs_drvs` in `ufs-exynos.c`, modelled on FSD (same IP generation: FSD's pre/post_link are almost the vendor phy-init/post-phy-init tables). Module params `ufs_exynos.max_hs_gear` (0 = stay PWM) and `ufs_exynos.max_lanes`. |
| `0009-arm64-dts-exynos8895-add-ufs.patch` | `ufs_0` + `ufs_0_phy` in the dtsi, bindings compatibles, dreamlte `ufs_vcc` (gpg0-0, boot-on, always-on). |

Corrections to the notes above: `cmu_fsys0` and `syscon_fsys0` (0x11020000)
**already exist** in mainline; no syscon patch was needed.

Choices made (check these first if it fails):

- **Protector (UFSP/FMP):** vendor never touches 0x11130000 from Linux; it
  calls EL3: `SMC 0xC2001810 (FMP_SECURITY, 0, 0, DESCTYPE_0)` and
  `SMC 0xC2001830 (SMU, INIT, 0, 0)`. The driver does the same in
  `drv_init` and only warns on failure (`SMC ... failed`). It sets
  `OPT_UFSPR_SECURE` so the mainline non-secure UFSP writes are skipped.
  `SCSI_UFS_CRYPTO` is now off (with UFSPR_SECURE it would use gs101 SMC
  numbers, which differ). `SCSI_UFS_BSG` is off too (no userspace UFS
  descriptor/attribute writes).
- **Clocks:** `core_clk` = UFS_EMBD_I_ACLK (FSYS0 bus), `sclk_unipro_main` =
  UFS_EMBD_I_CLK_UNIPRO. Mainline checks the core clock rate is within
  70–267 MHz (`not available pclk range` in dmesg if not). Like the vendor
  driver, the PHY/timer periods use the UniPro clock. The FMP clock gate is
  not listed in the DT (binding allows 2 clocks): it relies on
  `clk_ignore_unused`.
- **Not ported (yet):** vendor quirk `GET_UPMCRS_DIRECT/GET_GENERRCODE_DIRECT`
  (reads PMC/hibern8 results from UniPro registers 0x78xx instead of HCS). If
  the power mode change fails with a strange status, port this first.
  Also not ported: lane-1 squelch-off for 1-lane mode, PWM calibration
  table, clock gating / hibern8 SQ tables (no CLK_GATING cap is set).
- **First test runs at HS-G1:** `CONFIG_CMDLINE` now contains
  `ufs_exynos.max_hs_gear=1`. Once that works, remove it in
  `scripts/config-dreamlte.sh` (then `rm linux/out/.config`) for G3 x2.

Built image: `repack/new-boot-ufs.img` (checked: KERNEL_FMT raw,
EXTRA_SZ 468992, payload identical to out/uniLoader).

### Test procedure (read-only)

1. In TWRP: back up **EFS** (and Boot) to the SD card / PC, if not done yet.
2. From the current Debian (old kernel), add a udev rule so every UFS block
   device is set read-only as soon as it appears:
   ```sh
   echo 'SUBSYSTEM=="block", KERNEL=="sd*", ACTION=="add|change", RUN+="/usr/sbin/blockdev --setro /dev/%k"' \
     > /etc/udev/rules.d/60-ufs-readonly.rules
   ```
   (The SD card is `mmcblk*`, so it is not affected.)
3. Flash `new-boot-ufs.img` (TWRP → Install → Image → Boot). Keep
   `new-boot-wifi.img` / `new-boot-sd.img` as fallback.
4. Check:
   ```sh
   dmesg | grep -iE 'ufs|scsi|sd[a-z]|smc'
   cat /sys/kernel/debug/clk/clk_summary | grep -iE 'ufs|fsys0'
   lsblk; ls /dev/disk/by-partlabel/
   blockdev --getro /dev/sda      # must print 1
   ```
   Expect `Power mode changed to : FAST series_B G_1 L_2`, then sda..sdd
   (LU0 = main GPT with SYSTEM, USERDATA, EFS, ...).
5. Only then: `mount -o ro /dev/disk/by-partlabel/SYSTEM /mnt`.

If the boot hangs before USB networking comes up (nothing on 172.16.42.1),
flash the previous image back: the probe runs early, and a bus hang on an
unclocked register would freeze the kernel.

## Status update 2 (2026-12-06): first boot froze, debug image built

`new-boot-ufs.img` froze the system right after the brcmfmac messages (the
UFS probe runs at the same time). Nothing reachable over USB, no log.

Added `0010-scsi-ufs-exynos-8895-bringup-debug.patch` (temporary, drop
when UFS works): `ufs_exynos.probe_enable` (0644, now `=0` in
`CONFIG_CMDLINE`), `ufs_exynos.skip_smc` (0644), and `8895dbg:` markers
before every risky step. Netconsole (dynamic, configfs) is enabled in the
config. Image: `repack/new-boot-ufsdbg.img`. It boots without touching
UFS; the probe is started by hand, and a hang only needs a force restart
(no reflash), because the next boot again skips the probe.

On the PC (WSL, after the usual `ip addr add 172.16.42.2/24 ...`):
```sh
nc -kul 6666 | tee ufs-netconsole.log
```
On the phone (ssh):
```sh
grep -iE 'ufs|fsys0' /sys/kernel/debug/clk/clk_summary
mkdir /sys/kernel/config/netconsole/pc && cd /sys/kernel/config/netconsole/pc
echo usb0 > dev_name; echo 172.16.42.2 > remote_ip; echo 6666 > remote_port
echo 1 > enabled; dmesg -n 8
# optional: echo 1 > /sys/module/ufs_exynos/parameters/skip_smc
echo 1 > /sys/module/ufs_exynos/parameters/probe_enable
echo 11120000.ufs > /sys/bus/platform/drivers/exynos-ufshc/bind
```
The last `8895dbg:` line in ufs-netconsole.log shows where it stops.

## Status update 3 (2026-12-06): link up, PMC result fix

Manual bind with `new-boot-ufsdbg.img` (photo of the console):
- SMC FMP_SECURITY / SMU_INIT return fine; HCI reads VER 0x210, CAP
  0x1303ff0f; HCE ok; PHY init ok; **link startup ok**; post_link ok
  (peer TActivate 2, Hibern8Time 2); clocks 166.5 MHz (core and UniPro).
- Power mode change to HS-G1 x2 rate B failed:
  `dme-set attr-id 0x9540 ... failed` + `0x321` (generic sync pattern
  mask; this host has no PA_DBG_OV_TM), then
  `pwr ctrl cmd 0x2 ... failed, host upmcrs:0x0`. The error handler then
  broke the link and the system went down.

Fix: `0010-scsi-ufs-exynos8895-upmcrs-from-unipro.patch` = the vendor
`GET_UPMCRS_DIRECT` quirk: new core variant op `get_upmcrs()`, exynos
reads `DME_PWR_IND_RESULT` (UniPro 0x78ec) / hibern8 IND results; and
skips the sync pattern mask on 8895. The debug patch is now
`0011-scsi-ufs-exynos-8895-bringup-debug.patch` (also logs the raw
UniPro result and HCS in get_upmcrs).

Image: `repack/new-boot-ufsdbg2.img` (still probe_enable=0, max_hs_gear=1).
Same manual bind as in update 2. Netconsole caught nothing last time
(listener: `python3 -I udplisten.py ufs-netconsole.log` on UDP 6666 as
nc is not installed in WSL); a photo of the console works too.

## Status update 4 (2026-12-06): UFS reads work at HS-G1 x2

`new-boot-ufsdbg2.img` + manual bind: UniPro PWR_IND_RESULT = 1,
`Power mode changed to : FAST series_B G_1 L_2`. Device Samsung
KLUCG4J1ED-B0C1 (64 GB). LUNs: sda 59.6 GiB (24 GPT partitions: BOTA0, NA,
EFS=sda3, PARAM, UP_PARAM, BOTA2, BOOT=sda7, RECOVERY=sda8, BOTA1, RADIO,
TOMBSTONES, DNT, PERSISTENT, MISC, STEADY, KEYREFUGE, SYSTEM=sda17 4.2G,
CACHE=sda18, HIDDEN=sda19, OMR, CP_DEBUG, NAD_FW, NAD_REFER,
USERDATA=sda24 54.4G), sdb/sdc/sdd 4–8 MiB boot LUs (device write protect
on). "Alternate GPT is invalid, using primary GPT" is normal: never let a
tool "repair" it. udev setro rule works (RO=1). `dd` read 254 MB/s.
SYSTEM mounted ro fine, no errors. Netconsole worked this time.

Next image: `repack/new-boot-ufsg3.img` (no gear cap, still
probe_enable=0) to test G3 x2. Then: probe at boot (drop probe_enable=0)
and remove patch 0011.

## Status update 5 (2026-12-06): HS-G3 x2 works, probe at boot

`new-boot-ufsg3.img` + manual bind: `Power mode changed to : FAST
series_B G_3 L_2`, same clean LUN/GPT scan. Finalized:
- `ufs_exynos.probe_enable=0` removed from CONFIG_CMDLINE (UFS probes at
  boot); the debug patch moved to `patches/debug/` (not applied by
  build-all; re-add to `patches/` for bring-up work).
- Image: `repack/new-boot-ufs-final.img` (patches 0001–0010).
- The udev read-only rule on the rootfs stays until a deliberate decision
  to write to UFS (Debian on USERDATA).

## Status update 6 (2026-12-06): Debian runs from UFS

Decision (user): Debian root on **USERDATA (sda24)**, as a copy of the
running SD root, booted **UFS first with SD fallback**.

- `initramfs/init`: finds the GPT partition named USERDATA through
  `/sys/class/block/sd*/uevent` (`PARTNAME=`), waits up to 5 s for the
  async LUN scan, mounts it ro, requires the marker `/etc/s8-ufs-root` and
  `/sbin/init`, remounts rw and switches root. Otherwise SD p2 as before.
  `s8.root=sd` on the kernel command line forces SD.
- `scripts/rootfs-files/60-ufs-readonly.rules` replaces the manual rule:
  `blockdev --setro` on every `sda[0-9]*` except `PARTNAME=USERDATA` and
  on `sd[b-z]*`. The whole `sda` is no longer set read-only, because since
  Linux 5.12 a read-only whole disk makes every partition read-only too.
  `build-rootfs.sh` installs it.
- `scripts/ufs-install-rootfs.sh` (run on the phone, booted from SD):
  checks (root on mmcblk0p2, single USERDATA ≥ 40 GB, not mounted), backs
  up all UFS block devices ≤ 64 MiB (EFS, PARAM, BOTA*, boot LUs sdb–sdd,
  …) to SD p1 `s8-ufs-backup/` + SHA256SUMS, asks for `ERASE USERDATA`,
  installs the udev rule, `blockdev --setrw` sda + sda24,
  `mkfs.ext4 -L debian-ufs -E nodiscard`, `cp -ax /`, fstab root
  `LABEL=debian-ufs`, writes the marker.
- Image `repack/new-boot-ufsroot.img`. The user ran the script, rebooted:
  Debian boots correctly from sda24.

Notes for later:
- TWRP "Format Data" / "Wipe Data" would erase the Debian root. TWRP Boot
  and EFS backup/restore are fine. The SD card is only the fallback root.
- Not done yet: `fstrim` (the filesystem was created with nodiscard; UNMAP
  has not been tested on this driver), suspend/runtime PM and hibern8/clock
  gating for UFS (no CLK_GATING cap set), FMP inline encryption.
- The netconsole listener used during bring-up: a UDP listener on port 6666
  on the PC (`nc -kul 6666`, or a Python one), phone side via
  `/sys/kernel/config/netconsole/` (see Status update 2).
